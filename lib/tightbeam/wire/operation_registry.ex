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
  the router's own pipeline function). So when the router compiles, every route
  Plug compiled (one `do_match/4` clause per route, however it was declared) is
  paired with the route a method macro registered on the same line, whose name
  that clause sets on the connection. A clause left unpaired is refused (reading
  or copying the operation key does not register a route), so declare the route
  with a method macro instead. The one exception is a single
  unconstrained catch-all `match _ do` (any method, any path, any host, no
  guard), which answers requests that matched no route. Its name,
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
      Module.register_attribute(__MODULE__, :http_route_lines, accumulate: true)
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
      @http_route_lines {unquote(caller.line), unquote(operation)}
      Plug.Router.unquote(method)(unquote(path), unquote(options), unquote(contents))
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    case unregistered_routes(env.module) do
      [] ->
        :ok

      unnamed ->
        raise CompileError,
          file: env.file,
          description:
            "#{inspect(env.module)} has routes without an operation name, " <>
              "declared at #{Enum.join(unnamed, ", ")}: declare each with a method macro and " <>
              ~s[operation: "http.<area>.<action>". Only the unconstrained catch-all match _ is allowed.]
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

  # The routes Plug compiled that no method macro registered, by declaring line.
  # Plug.Router compiles each route, whatever macro declared it, into one
  # do_match(conn, method, path, host) clause. Each registered route is paired
  # with exactly one clause: the one declared on its line that merges its
  # operation name into conn.private. A clause left unpaired is refused, except
  # one unconstrained catch-all. Mentioning the operation key is not enough.
  defp unregistered_routes(module) do
    {:v1, _kind, _meta, clauses} = Module.get_definition(module, {:do_match, 4})
    rows = Module.get_attribute(module, :http_route_lines)

    {unpaired, unpaired_rows} =
      Enum.reduce(clauses, {[], rows}, fn {meta, _args, _guards, body} = clause,
                                          {unpaired, rows} ->
        case Enum.find_index(rows, &registers?(&1, meta[:line], body)) do
          nil -> {[clause | unpaired], rows}
          index -> {unpaired, List.delete_at(rows, index)}
        end
      end)

    unpaired =
      case Enum.split_with(Enum.reverse(unpaired), fn {_meta, args, guards, _body} ->
             catch_all?(args, guards)
           end) do
        {[_fallback | extra_fallbacks], others} -> others ++ extra_fallbacks
        {[], others} -> others
      end

    Enum.map(unpaired, fn {meta, _args, _guards, _body} -> "line #{meta[:line]}" end) ++
      Enum.map(unpaired_rows, fn {line, _operation} -> "line #{line}" end)
  end

  defp registers?({line, operation}, line, body) do
    {_body, found} =
      Macro.prewalk(body, false, fn
        {:tightbeam_operation, ^operation} = node, _found -> {node, true}
        node, found -> {node, found}
      end)

    found
  end

  defp registers?(_row, _line, _body), do: false

  defp catch_all?([_conn, method, path, host], guards),
    do: variable?(method) and variable?(path) and variable?(host) and guards in [[], [true]]

  defp catch_all?(_args, _guards), do: false

  defp variable?({name, _meta, context}) when is_atom(name) and is_atom(context), do: true
  defp variable?(_ast), do: false

  defp refuse(caller, description) do
    raise CompileError, file: caller.file, line: caller.line, description: description
  end
end
