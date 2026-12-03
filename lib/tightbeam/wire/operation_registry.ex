defmodule Tightbeam.Wire.OperationRegistry do
  @moduledoc """
  The operation name logged for each HTTP route, declared on the route itself.

  The router names every route where it declares it:

      get "/api/sessions", operation: "http.api_sessions.list" do

  `use Tightbeam.Wire.OperationRegistry`, after `use Plug.Router`, replaces the
  method route macros (`get`, `post`, `put`, `patch`, `delete`, `head`,
  `options`) with ones that refuse a route without a well-formed `operation:`,
  carry the name on the matched connection, and record it. So a route cannot
  exist without a name, and a name cannot exist without its route. The
  router's `http_operations/0` lists them in declaration order.

  Plug's `match` and `forward` cannot carry a name this way (`match/2` is also
  the router's own pipeline function), so when the router compiles its source is
  parsed and a concrete `match` or `forward` route, in any spelling, is refused:
  declare it with a method macro instead. The one exception is the catch-all
  `match _ do`, which answers requests that matched no route. Its name,
  `http.not_found`, is reserved: no declared route may use it.

  `http/1` reads the name from the connection; a request that matched no route
  is `http.not_found`. Names are chosen for an operator reading a log (for
  example the overload warning and the terminal-response diagnostic), not
  derived from the URL, and concrete URLs never become names.

  CLI command identity and allowed paths are implemented separately in Rust.
  """

  # The same form `Tightbeam.DB` requires of a DB operation: dotted lowercase
  # segments, so a route cannot smuggle free text into an operator's record.
  @operation_form ~r/\A[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+\z/
  @methods [:get, :head, :post, :put, :patch, :delete, :options]
  @route_macros for method <- @methods, arity <- [2, 3], do: {method, arity}
  @unmatched "http.not_found"

  @type key :: {String.t(), String.t()}
  @type finding :: {:duplicate_route, key()} | {:duplicate_operation, String.t()}

  defmacro __using__(_opts) do
    quote do
      import Plug.Router, except: unquote(@route_macros)
      import Tightbeam.Wire.OperationRegistry, only: unquote(@route_macros)
      Module.register_attribute(__MODULE__, :http_operations, accumulate: true)
      @before_compile Tightbeam.Wire.OperationRegistry
    end
  end

  for method <- @methods do
    @doc false
    defmacro unquote(method)(path, options, contents \\ []) do
      Tightbeam.Wire.OperationRegistry.__route__(
        unquote(method),
        path,
        options,
        contents,
        __CALLER__
      )
    end
  end

  @doc false
  def __route__(method, path, options, contents, caller) do
    http_method = method |> Atom.to_string() |> String.upcase()
    route = "#{http_method} #{Macro.to_string(path)}"

    unless is_binary(path), do: refuse(caller, "#{route}: give the route a literal path")

    {operation, options} =
      if Keyword.keyword?(options), do: Keyword.pop(options, :operation), else: {nil, options}

    unless is_binary(operation) and Regex.match?(@operation_form, operation) do
      refuse(
        caller,
        "#{route} must name the operation its log lines use, " <>
          ~s[for example operation: "http.api_example.list"; got #{Macro.to_string(operation)}]
      )
    end

    if operation == @unmatched do
      refuse(caller, "#{route}: #{@unmatched} is reserved for requests that matched no route")
    end

    if Keyword.has_key?(options, :private) do
      refuse(caller, "#{route}: private: is reserved for the operation name")
    end

    options = Keyword.put(options, :private, Macro.escape(%{tightbeam_operation: operation}))

    quote do
      @http_operations {{unquote(http_method), unquote(path)}, unquote(operation)}
      Plug.Router.unquote(method)(unquote(path), unquote(options), unquote(contents))
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    case unnamed_routes(env.file) do
      [] ->
        :ok

      unnamed ->
        raise CompileError,
          file: env.file,
          description:
            "#{inspect(env.module)} declares #{Enum.join(unnamed, ", ")}: a match or " <>
              "forward route cannot carry an operation name; declare it with a method " <>
              ~s[macro and operation: "http.<area>.<action>". Only the catch-all match _ is allowed.]
    end

    operations = env.module |> Module.get_attribute(:http_operations) |> Enum.reverse()

    case check(operations) do
      :ok ->
        quote do
          @doc "Each declared route and its operation name, in declaration order."
          @spec http_operations() :: [{Tightbeam.Wire.OperationRegistry.key(), String.t()}]
          def http_operations, do: unquote(Macro.escape(operations))
        end

      {:error, findings} ->
        raise CompileError,
          file: env.file,
          description: "#{inspect(env.module)} routes disagree: #{inspect(findings)}"
    end
  end

  @doc """
  Refuse a route declared twice, or a name used for two routes (it would make
  their log lines indistinguishable).
  """
  @spec check([{key(), String.t()}]) :: :ok | {:error, [finding()]}
  def check(operations) when is_list(operations) do
    duplicates = fn values, tag ->
      values
      |> Enum.frequencies()
      |> Enum.filter(fn {_value, count} -> count > 1 end)
      |> Enum.map(fn {value, _count} -> {tag, value} end)
    end

    findings =
      duplicates.(Enum.map(operations, &elem(&1, 0)), :duplicate_route) ++
        duplicates.(Enum.map(operations, &elem(&1, 1)), :duplicate_operation)

    case findings do
      [] -> :ok
      findings -> {:error, Enum.sort(findings)}
    end
  end

  @doc "The operation name of the route a connection matched, or `http.not_found`."
  @spec http(Plug.Conn.t()) :: String.t()
  def http(%Plug.Conn{private: %{tightbeam_operation: operation}}), do: operation
  def http(%Plug.Conn{}), do: @unmatched

  # Concrete match and forward routes in the router's source. Parsed, not
  # pattern-matched as text, so every spelling (spacing, parentheses, options)
  # reads the same.
  defp unnamed_routes(file) do
    {:ok, ast} = file |> File.read!() |> Code.string_to_quoted()

    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:match, _meta, [{:_, _, context} | _]} = node, found when is_atom(context) ->
          {node, found}

        {macro, meta, [path | _]} = node, found when macro in [:match, :forward] ->
          {node, ["#{macro} #{Macro.to_string(path)} (line #{meta[:line]})" | found]}

        node, found ->
          {node, found}
      end)

    Enum.reverse(found)
  end

  defp refuse(caller, description) do
    raise CompileError, file: caller.file, line: caller.line, description: description
  end
end
