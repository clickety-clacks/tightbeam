defmodule Tightbeam.Wire.CommandContract do
  @moduledoc """
  The wire command description, read from `priv/wire_commands.json`.

  One file describes a dispatch verb for both the server and the CLI: who may call
  it, whether it takes a typed target, the state classes its handler emits, and its
  parameters with types and CLI spellings. The CLI embeds the same file
  (`cli/src/command_contract.rs`). Authorisation is not described here; it stays in
  the handler.

  The file is read and validated at compile time. Anything this reader does not
  understand (an unknown version, field, type or caller) refuses compilation and
  names what it found.
  """

  @path Application.app_dir(:tightbeam, "priv/wire_commands.json")
  @external_resource @path

  @type param :: %{
          wire: String.t(),
          type: :string | :boolean | :integer | :object | :array,
          flag: String.t() | nil,
          positional: pos_integer() | nil,
          required: boolean(),
          handler: atom(),
          substrate_only: boolean()
        }

  @type command :: %{
          verb: String.t(),
          surface: :cli | :server_only,
          callers: [:session | :organization | :device],
          target: :none | %{kinds: [String.t()], required: boolean()},
          effects: [String.t()],
          params: %{String.t() => param()},
          exactly_one: [[String.t()]],
          strict: boolean()
        }

  defmodule Parser do
    @moduledoc false

    @version 1
    @surfaces %{"cli" => :cli, "server-only" => :server_only}
    @callers %{"session" => :session, "organization" => :organization, "device" => :device}
    @target_kinds ~w(sessionKey role userId)
    @types %{
      "string" => :string,
      "boolean" => :boolean,
      "integer" => :integer,
      "object" => :object,
      "array" => :array
    }
    @command_fields ~w(surface callers target effects params exactlyOne strict)
    @required_command_fields ~w(surface callers target effects params)
    @param_fields ~w(type flag positional required handler substrateOnly)
    @max_name_length 64
    @max_positional 99

    def parse(text) when is_binary(text) do
      case JSON.decode(text) do
        {:ok, document} -> document(document)
        {:error, error} -> {:error, "not JSON: #{inspect(error)}"}
      end
    end

    def router_key(wire), do: Macro.underscore(wire)

    defp document(%{"version" => @version, "commands" => commands} = document)
         when is_map(commands) do
      with :ok <- only_fields(document, ~w(version commands), "document") do
        commands
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.reduce_while({:ok, %{}}, fn {verb, spec}, {:ok, acc} ->
          case command(verb, spec) do
            {:ok, command} -> {:cont, {:ok, Map.put(acc, verb, command)}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
      end
    end

    defp document(%{"version" => version}) when version != @version,
      do: {:error, "unsupported version #{inspect(version)}; this reader understands #{@version}"}

    defp document(_), do: {:error, "expected an object with version and commands"}

    defp command(verb, spec) when is_map(spec) do
      with :ok <- verb_name(verb),
           :ok <- only_fields(spec, @command_fields, verb),
           :ok <- required_fields(spec, @required_command_fields, verb),
           {:ok, surface} <- enum(spec["surface"], @surfaces, "#{verb}.surface"),
           {:ok, callers} <- callers(spec["callers"], verb),
           {:ok, target} <- target(spec["target"], verb),
           {:ok, effects} <- strings(spec["effects"], "#{verb}.effects"),
           {:ok, params} <- params(spec["params"], surface, verb),
           {:ok, exactly_one} <- exactly_one(Map.get(spec, "exactlyOne", []), params, verb),
           {:ok, strict} <- strict(Map.get(spec, "strict", false), verb) do
        {:ok,
         %{
           verb: verb,
           surface: surface,
           callers: callers,
           target: target,
           effects: effects,
           params: params,
           exactly_one: exactly_one,
           strict: strict
         }}
      end
    end

    defp command(verb, _spec), do: {:error, "#{verb}: expected an object"}

    defp strict(strict, _verb) when is_boolean(strict), do: {:ok, strict}
    defp strict(_strict, verb), do: {:error, "#{verb}.strict: expected a boolean"}

    defp verb_name(verb) do
      if short_name?(verb) and verb =~ ~r/\A[a-z][a-z0-9_-]*\z/,
        do: :ok,
        else: {:error, "#{inspect(verb)}: not a wire verb name"}
    end

    defp only_fields(map, allowed, path) do
      case Map.keys(map) -- allowed do
        [] -> :ok
        unknown -> {:error, "#{path}: unknown field(s) #{Enum.join(Enum.sort(unknown), ", ")}"}
      end
    end

    defp required_fields(map, required, path) do
      case Enum.reject(required, &Map.has_key?(map, &1)) do
        [] -> :ok
        missing -> {:error, "#{path}: missing field(s) #{Enum.join(missing, ", ")}"}
      end
    end

    defp enum(value, allowed, path) do
      case Map.fetch(allowed, value) do
        {:ok, atom} ->
          {:ok, atom}

        :error ->
          {:error, "#{path}: #{inspect(value)} is not one of #{inspect(Map.keys(allowed))}"}
      end
    end

    defp callers(values, verb) when is_list(values) and values != [] do
      path = "#{verb}.callers"

      with :ok <- unique(values, path) do
        Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
          case enum(value, @callers, path) do
            {:ok, caller} -> {:cont, {:ok, acc ++ [caller]}}
            error -> {:halt, error}
          end
        end)
      end
    end

    defp callers(_values, verb), do: {:error, "#{verb}.callers: expected a non-empty list"}

    defp target("none", _verb), do: {:ok, :none}

    defp target(%{} = target, verb) do
      path = "#{verb}.target"

      with :ok <- only_fields(target, ~w(kinds required), path),
           :ok <- required_fields(target, ~w(kinds required), path),
           kinds when is_list(kinds) and kinds != [] <- target["kinds"],
           :ok <- unique(kinds, "#{path}.kinds"),
           [] <- kinds -- @target_kinds,
           required when is_boolean(required) <- target["required"] do
        {:ok, %{kinds: kinds, required: required}}
      else
        {:error, _} = error ->
          error

        _ ->
          {:error,
           "#{path}: expected kinds (a non-empty list of #{Enum.join(@target_kinds, ", ")}) " <>
             "and required (a boolean)"}
      end
    end

    defp target(value, verb),
      do: {:error, "#{verb}.target: expected \"none\" or an object, got #{inspect(value)}"}

    defp strings(values, path) when is_list(values) do
      if Enum.all?(values, &is_binary/1),
        do: with(:ok <- unique(values, path), do: {:ok, values}),
        else: {:error, "#{path}: expected a list of strings"}
    end

    defp strings(_values, path), do: {:error, "#{path}: expected a list of strings"}

    defp unique(values, path) do
      if Enum.uniq(values) == values,
        do: :ok,
        else: {:error, "#{path}: repeated value"}
    end

    defp params(params, surface, verb) when is_map(params) do
      with {:ok, parsed} <-
             params
             |> Enum.sort_by(&elem(&1, 0))
             |> Enum.reduce_while({:ok, %{}}, fn {wire, spec}, {:ok, acc} ->
               case param(wire, spec, surface, "#{verb}.params.#{wire}") do
                 {:ok, param} -> {:cont, {:ok, Map.put(acc, wire, param)}}
                 error -> {:halt, error}
               end
             end),
           :ok <- distinct(parsed, :flag, "#{verb}.params: flag"),
           :ok <- distinct(parsed, :positional, "#{verb}.params: positional"),
           :ok <- positions(parsed, verb),
           :ok <- distinct(parsed, :router_key, "#{verb}.params: underscored name") do
        {:ok, Map.new(parsed, fn {wire, param} -> {wire, Map.delete(param, :router_key)} end)}
      end
    end

    defp params(_params, _surface, verb), do: {:error, "#{verb}.params: expected an object"}

    defp param(wire, spec, surface, path) when is_map(spec) do
      substrate_only = Map.get(spec, "substrateOnly", false)
      cli_spelling? = Map.has_key?(spec, "flag") or Map.has_key?(spec, "positional")

      with :ok <- wire_name(wire, path),
           :ok <- only_fields(spec, @param_fields, path),
           :ok <- required_fields(spec, ~w(type), path),
           {:ok, type} <- enum(spec["type"], @types, "#{path}.type"),
           {:ok, flag} <- optional(spec, "flag", &flag_name?/1, "a kebab-case flag", path),
           {:ok, positional} <-
             optional(
               spec,
               "positional",
               &(is_integer(&1) and &1 in 1..@max_positional),
               "an integer from 1 to #{@max_positional}",
               path
             ),
           {:ok, required} <- optional(spec, "required", &is_boolean/1, "a boolean", path),
           {:ok, handler} <-
             optional(spec, "handler", &handler_name?/1, "an underscored name", path),
           true <-
             is_boolean(substrate_only) || {:error, "#{path}.substrateOnly: expected a boolean"},
           true <-
             not (flag != nil and positional != nil) ||
               {:error, "#{path}: flag and positional are exclusive"},
           true <-
             not (type == :boolean and positional != nil) ||
               {:error, "#{path}: a boolean is a flag, never a position"},
           true <-
             not (substrate_only and (cli_spelling? or required == true)) ||
               {:error,
                "#{path}: a substrate-only parameter has no CLI spelling and is never required"},
           true <-
             not (surface == :server_only and cli_spelling?) ||
               {:error, "#{path}: a server-only command has no CLI spelling"} do
        router_key = router_key(wire)

        {:ok,
         %{
           wire: wire,
           type: type,
           flag: cli_flag(flag, positional, substrate_only, surface, router_key),
           positional: positional,
           required: required == true,
           handler: String.to_atom(handler || router_key),
           substrate_only: substrate_only,
           router_key: router_key
         }}
      end
    end

    defp param(_wire, _spec, _surface, path), do: {:error, "#{path}: expected an object"}

    # A CLI command spells each caller parameter as a flag unless it is positional;
    # the default flag is the kebab-case wire name.
    defp cli_flag(nil, nil, false, :cli, router_key), do: String.replace(router_key, "_", "-")
    defp cli_flag(flag, _positional, _substrate_only, _surface, _router_key), do: flag

    defp optional(spec, field, valid?, expected, path) do
      case Map.fetch(spec, field) do
        :error ->
          {:ok, nil}

        {:ok, value} ->
          if valid?.(value),
            do: {:ok, value},
            else: {:error, "#{path}.#{field}: expected #{expected}"}
      end
    end

    defp wire_name(wire, path) do
      if short_name?(wire) and wire =~ ~r/\A[a-z][a-z0-9]*(?:[A-Z][a-z0-9]+)*[A-Z]?\z/,
        do: :ok,
        else: {:error, "#{path}: wire names are lowerCamelCase, no two capitals together"}
    end

    defp flag_name?(flag),
      do: short_name?(flag) and flag =~ ~r/\A[a-z][a-z0-9]*(-[a-z0-9]+)*\z/

    defp handler_name?(name), do: short_name?(name) and name =~ ~r/\A[a-z][a-z0-9_]*\z/

    # Every name becomes an atom or a CLI word; both readers cap it the same way.
    defp short_name?(name), do: is_binary(name) and byte_size(name) <= @max_name_length

    # Positions run 1, 2, 3 with no gap, and a required one never follows an optional
    # one, so the CLI can tell which positional word is which.
    defp positions(params, verb) do
      positional =
        params |> Map.values() |> Enum.filter(& &1.positional) |> Enum.sort_by(& &1.positional)

      positional
      |> Enum.with_index(1)
      |> Enum.reduce_while(:ok, fn {param, index}, :ok ->
        previous = if index > 1, do: Enum.at(positional, index - 2)

        cond do
          param.positional != index ->
            {:halt, {:error, "#{verb}.params: positions must run 1, 2, 3 with no gap"}}

          param.required == true and previous != nil and previous.required != true ->
            {:halt, {:error, "#{verb}.params: a required position cannot follow an optional one"}}

          true ->
            {:cont, :ok}
        end
      end)
    end

    defp distinct(params, field, path) do
      values = params |> Map.values() |> Enum.map(& &1[field]) |> Enum.reject(&is_nil/1)

      case values -- Enum.uniq(values) do
        [] -> :ok
        [repeated | _] -> {:error, "#{path} #{inspect(repeated)} is used twice"}
      end
    end

    defp exactly_one(groups, params, verb) when is_list(groups) do
      path = "#{verb}.exactlyOne"

      Enum.reduce_while(groups, {:ok, []}, fn
        group, {:ok, acc} when is_list(group) and length(group) >= 2 ->
          cond do
            Enum.uniq(group) != group ->
              {:halt, {:error, "#{path}: repeated value"}}

            Enum.any?(group, &(not Map.has_key?(params, &1))) ->
              {:halt, {:error, "#{path}: names an undeclared parameter"}}

            Enum.any?(group, &(params[&1].substrate_only or params[&1].required)) ->
              {:halt, {:error, "#{path}: members must be optional caller parameters"}}

            true ->
              {:cont, {:ok, acc ++ [group]}}
          end

        _group, _acc ->
          {:halt, {:error, "#{path}: expected lists of at least two parameter names"}}
      end)
    end

    defp exactly_one(_groups, _params, verb),
      do: {:error, "#{verb}.exactlyOne: expected a list of groups"}
  end

  @commands (case Parser.parse(File.read!(@path)) do
               {:ok, commands} ->
                 commands

               {:error, reason} ->
                 raise CompileError,
                   description: "priv/wire_commands.json is invalid: #{reason}"
             end)

  @doc "Parse and validate a description document."
  @spec parse(String.t()) :: {:ok, %{String.t() => command()}} | {:error, String.t()}
  defdelegate parse(text), to: Parser

  @doc "Every described command, by wire verb."
  @spec commands() :: %{String.t() => command()}
  def commands, do: @commands

  @doc "The described command for a wire verb."
  @spec fetch(String.t()) :: {:ok, command()} | :error
  def fetch(verb), do: Map.fetch(@commands, verb)

  @doc """
  What the router takes from the description: the verbs each credential set
  admits, the untargeted verbs, each verb's parameter keys, aliases and
  substrate-only keys, and the verbs that refuse unknown parameters.

  A shape the router cannot enforce yet is refused, so a description never
  promises more than the router does: callers must be session and organization
  (the agent allow-list) or organization and device (read markers), and a typed
  target must be the router's generic one, an optional sessionKey, role or userId.
  """
  @spec router_entries(%{String.t() => command()}) :: {:ok, map()} | {:error, String.t()}
  def router_entries(commands \\ @commands) do
    empty = %{
      verbs: [],
      agent_verbs: [],
      read_marker_verbs: [],
      non_target_verbs: [],
      strict_verbs: [],
      param_keys: %{},
      param_aliases: %{},
      substrate_only_params: %{}
    }

    commands
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, empty}, fn {verb, command}, {:ok, acc} ->
      with {:ok, allow_list} <- router_allow_list(command),
           :ok <- router_target(command) do
        {:cont, {:ok, add_router_entry(acc, verb, command, allow_list)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  One router table with described verbs taken from the description alone: a
  hand-written entry for a described verb is dropped, so a stale declaration
  cannot keep a removed parameter or an old caller set alive. Entries for
  undescribed verbs are kept as written.
  """
  @spec override(list() | map(), map(), atom()) :: list() | map()
  def override(hand, entries, table) when is_list(hand),
    do: (hand -- entries.verbs) ++ Map.fetch!(entries, table)

  def override(hand, entries, table) when is_map(hand),
    do: hand |> Map.drop(entries.verbs) |> Map.merge(Map.fetch!(entries, table))

  defp router_allow_list(%{callers: callers, verb: verb}) do
    case Enum.sort(callers) do
      [:organization, :session] ->
        {:ok, :agent_verbs}

      [:device, :organization] ->
        {:ok, :read_marker_verbs}

      _ ->
        {:error,
         "#{verb}: the router admits session and organization, or organization and device"}
    end
  end

  defp router_target(%{target: :none}), do: :ok

  defp router_target(%{target: %{kinds: kinds, required: false}}) when length(kinds) == 3,
    do: :ok

  defp router_target(%{verb: verb}),
    do:
      {:error,
       "#{verb}: the router enforces a typed target only as an optional sessionKey, role or userId"}

  defp add_router_entry(acc, verb, command, allow_list) do
    {substrate, callable} = command.params |> Map.values() |> Enum.split_with(& &1.substrate_only)
    router_atom = &String.to_atom(router_key(&1.wire))

    aliases =
      for param <- callable,
          router_atom.(param) != param.handler,
          into: %{},
          do: {router_atom.(param), param.handler}

    acc
    |> Map.update!(:verbs, &(&1 ++ [verb]))
    |> Map.update!(allow_list, &(&1 ++ [verb]))
    |> Map.update!(:non_target_verbs, &if(command.target == :none, do: &1 ++ [verb], else: &1))
    |> Map.update!(:strict_verbs, &if(command.strict, do: &1 ++ [verb], else: &1))
    |> put_in([:param_keys, verb], callable |> Enum.map(router_atom) |> Enum.sort())
    |> put_nonempty(:param_aliases, verb, aliases)
    |> put_nonempty(
      :substrate_only_params,
      verb,
      substrate |> Enum.map(router_atom) |> Enum.sort()
    )
  end

  defp put_nonempty(acc, _field, _verb, empty) when empty == %{} or empty == [], do: acc
  defp put_nonempty(acc, field, verb, value), do: put_in(acc, [field, verb], value)

  @doc """
  The router-facing name of a wire parameter: the underscored wire name, the key the
  router's per-verb parameter list is indexed by.
  """
  @spec router_key(String.t()) :: String.t()
  defdelegate router_key(wire), to: Parser
end
