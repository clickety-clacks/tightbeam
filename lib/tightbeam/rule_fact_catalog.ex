defmodule Tightbeam.RuleFactCatalog do
  @moduledoc """
  The one register of rule-visible facts, read from `priv/rule_facts.json` at
  compile time.

  Each fact is declared once, as one descriptor in an ordered list, and the
  lists that rule validation and evaluation use are derived from it rather than
  kept by hand. The computation of each fact stays hand-written
  (`Tightbeam.Rules`' `compute_fact` clauses, the wait context, the row-reaction
  snapshot).

  This is the same pattern as the wire command description and the state
  resource declaration: a checked-in JSON file with a `version`, a strict
  reader that refuses and names anything it does not understand (so an invalid
  file fails the build), and small functions returning each derived list.

  Every descriptor has a `path` (the stable public name) and a `family`:

    * `rule`: a public rule fact. It also names its `eventKind` (the logical
      kind of thing it describes, independent of storage), `type` (`string`,
      `bool`, `int` or `{"list": "string"}`), `presence` (`always`, or
      `when_available` when it can be absent), `source` (`compute` or
      `wait_context`), `audience` (the existing scope it is evaluated against)
      and `provenance` (`computed`, `row_commit` or `wait_context`). A
      `row_commit` fact names the row-commit `domains` that change it. It may
      carry a `transition` contract (`kind`, `domains`, optional `binding`),
      `tags` naming the existing subsets it belongs to, and
      `compatibilityNames`.
    * `row_reaction`: a top-level root of the row-reaction snapshot that a
      reaction expression may name.
    * `memento`: a fixed memento fact (one that needs no configured memento
      name), its `type` and the `provider` that computes it.

  `providers` documents each provider by a description and the name patterns
  it resolves. The memento provider also resolves names built from a
  configured memento declaration; those are resolved from the declaration and
  are not enumerated here.
    * `reminder`: a fact a reminder may name, with the `events` (assignment,
      work_item) whose snapshot carries it and optional `tags` (`list`,
      `people`).

  A path is unique within its family; the same path may appear in several
  families, keeping each consumer's existing membership.
  """

  defmodule Parser do
    @moduledoc false

    import Tightbeam.Description,
      only: [only_fields: 3, required_fields: 3, strings: 2, short_name?: 1]

    @version 1
    @families ~w(rule row_reaction reminder memento)
    @rule_fields ~w(path family eventKind type presence source audience provenance domains transition tags compatibilityNames capture)
    @rule_required ~w(path family eventKind type presence source audience provenance)
    @types %{"string" => :string, "bool" => :bool, "int" => :int}
    @presences ~w(always when_available)
    @sources ~w(compute wait_context)
    @provenances ~w(computed row_commit wait_context)
    @rule_tags ~w(verdict linked_review artifact archetype)
    @transition_kinds %{
      "row" => :row,
      "artifact" => :artifact,
      "condition_fact" => :condition_fact
    }
    @reminder_events ~w(assignment work_item)
    @reminder_tags ~w(list people)

    def parse(text) when is_binary(text) do
      with {:ok, document} <- Tightbeam.Description.decode(text), do: document(document)
    end

    defp document(%{"version" => @version, "facts" => facts} = document) when is_list(facts) do
      with :ok <- only_fields(document, ~w(version providers facts), "document"),
           {:ok, providers} <- providers(Map.get(document, "providers", %{})),
           {:ok, parsed} <- each_fact(facts),
           :ok <- unique_paths(parsed),
           :ok <- known_providers(parsed, providers) do
        {:ok, parsed}
      end
    end

    defp document(%{"version" => version}) when version != @version,
      do: {:error, "unsupported version #{inspect(version)}"}

    defp document(_), do: {:error, "expected an object with version and facts"}

    defp each_fact(facts) do
      facts
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {spec, index}, {:ok, acc} ->
        case fact(spec, "facts[#{index}]") do
          {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> then(fn
        {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
        error -> error
      end)
    end

    defp fact(%{"family" => "rule"} = spec, path) do
      with :ok <- only_fields(spec, @rule_fields, path),
           :ok <- required_fields(spec, @rule_required, path),
           :ok <- fact_path(spec["path"], path),
           path = "#{path} #{spec["path"]}",
           :ok <- word(spec["eventKind"], "#{path}.eventKind"),
           {:ok, type} <- type(spec["type"], "#{path}.type"),
           :ok <- one_of(spec["presence"], @presences, "#{path}.presence"),
           :ok <- one_of(spec["source"], @sources, "#{path}.source"),
           :ok <- word(spec["audience"], "#{path}.audience"),
           :ok <- one_of(spec["provenance"], @provenances, "#{path}.provenance"),
           {:ok, domains} <- domains(spec, path),
           {:ok, transition} <- transition(Map.get(spec, "transition"), "#{path}.transition"),
           {:ok, capture} <- capture(Map.get(spec, "capture"), type, "#{path}.capture"),
           {:ok, tags} <- tags(Map.get(spec, "tags", []), @rule_tags, "#{path}.tags"),
           {:ok, names} <- compatibility_names(spec, path) do
        {:ok,
         %{
           path: spec["path"],
           family: :rule,
           event_kind: spec["eventKind"],
           type: type,
           presence: spec["presence"],
           source: spec["source"],
           audience: spec["audience"],
           provenance: spec["provenance"],
           domains: domains,
           transition: transition,
           capture: capture,
           tags: tags,
           compatibility_names: names
         }}
      end
    end

    defp fact(%{"family" => "row_reaction"} = spec, path) do
      with :ok <- only_fields(spec, ~w(path family), path),
           :ok <- required_fields(spec, ~w(path family), path),
           :ok <- word(spec["path"], "#{path}.path") do
        {:ok, %{path: spec["path"], family: :row_reaction}}
      end
    end

    defp fact(%{"family" => "reminder"} = spec, path) do
      with :ok <- only_fields(spec, ~w(path family events tags), path),
           :ok <- required_fields(spec, ~w(path family events), path),
           :ok <- reminder_path(spec["path"], path),
           path = "#{path} #{spec["path"]}",
           {:ok, events} <- strings(spec["events"], "#{path}.events"),
           :ok <- each(events, &one_of(&1, @reminder_events, "#{path}.events")),
           {:ok, tags} <- tags(Map.get(spec, "tags", []), @reminder_tags, "#{path}.tags") do
        {:ok, %{path: spec["path"], family: :reminder, events: events, tags: tags}}
      end
    end

    defp fact(%{"family" => "memento"} = spec, path) do
      with :ok <- only_fields(spec, ~w(path family type provider), path),
           :ok <- required_fields(spec, ~w(path family type provider), path),
           :ok <- fact_path(spec["path"], path),
           {:ok, type} <- type(spec["type"], "#{path} #{spec["path"]}.type"),
           :ok <- word(spec["provider"], "#{path} #{spec["path"]}.provider") do
        {:ok, %{path: spec["path"], family: :memento, type: type, provider: spec["provider"]}}
      end
    end

    defp fact(%{"family" => family}, path),
      do: {:error, "#{path}.family: #{inspect(family)} is not one of #{inspect(@families)}"}

    defp fact(spec, path) when is_map(spec), do: {:error, "#{path}: missing field(s) family"}
    defp fact(_spec, path), do: {:error, "#{path}: expected an object"}

    # A provider resolves names the catalog does not enumerate; it is documented
    # by a description and the name patterns it resolves.
    defp providers(providers) when is_map(providers) do
      providers
      |> Enum.sort()
      |> Enum.reduce_while({:ok, MapSet.new()}, fn {name, spec}, {:ok, acc} ->
        case provider(name, spec, "providers.#{name}") do
          :ok -> {:cont, {:ok, MapSet.put(acc, name)}}
          error -> {:halt, error}
        end
      end)
    end

    defp providers(_providers), do: {:error, "providers: expected an object"}

    defp provider(name, spec, path) when is_map(spec) do
      with :ok <- word(name, path),
           :ok <- only_fields(spec, ~w(description patterns), path),
           :ok <- required_fields(spec, ~w(description patterns), path),
           :ok <-
             if(is_binary(spec["description"]) and String.trim(spec["description"]) != "",
               do: :ok,
               else: {:error, "#{path}.description: expected prose"}
             ),
           {:ok, patterns} <- strings(spec["patterns"], "#{path}.patterns") do
        if patterns == [], do: {:error, "#{path}.patterns: name at least one"}, else: :ok
      end
    end

    defp provider(_name, _spec, path), do: {:error, "#{path}: expected an object"}

    defp known_providers(parsed, providers) do
      case for(
             %{provider: name} = fact <- parsed,
             not MapSet.member?(providers, name),
             do: fact.path
           ) do
        [] -> :ok
        unknown -> {:error, "#{Enum.join(unknown, ", ")}: provider is not declared"}
      end
    end

    defp unique_paths(parsed) do
      repeated =
        parsed
        |> Enum.frequencies_by(&{&1.family, &1.path})
        |> Enum.filter(fn {_key, count} -> count > 1 end)
        |> Enum.map(fn {{family, fact}, _count} -> "#{family} #{fact}" end)
        |> Enum.sort()

      case repeated do
        [] -> :ok
        repeated -> {:error, "declared more than once: #{Enum.join(repeated, ", ")}"}
      end
    end

    defp type(%{"list" => "string"} = type, _path) when map_size(type) == 1,
      do: {:ok, {:list, :string}}

    defp type(type, path) do
      case Map.fetch(@types, type) do
        {:ok, atom} -> {:ok, atom}
        :error -> {:error, "#{path}: #{inspect(type)} is not a fact type"}
      end
    end

    defp domains(%{"provenance" => "row_commit", "domains" => domains}, path) do
      with {:ok, domains} <- strings(domains, "#{path}.domains"),
           :ok <- if(domains == [], do: {:error, "#{path}.domains: name at least one"}, else: :ok),
           :ok <- each(domains, &word(&1, "#{path}.domains")) do
        {:ok, domains}
      end
    end

    defp domains(%{"provenance" => "row_commit"}, path),
      do: {:error, "#{path}: a row_commit fact names its domains"}

    defp domains(%{"domains" => _}, path),
      do: {:error, "#{path}.domains: only a row_commit fact has domains"}

    defp domains(_spec, _path), do: {:ok, nil}

    defp transition(nil, _path), do: {:ok, nil}

    defp transition(spec, path) when is_map(spec) do
      with :ok <- only_fields(spec, ~w(kind domains binding), path),
           :ok <- required_fields(spec, ~w(kind domains), path),
           {:ok, kind} <- transition_kind(spec["kind"], "#{path}.kind"),
           {:ok, domains} <- strings(spec["domains"], "#{path}.domains"),
           :ok <- each(domains, &word(&1, "#{path}.domains")),
           :ok <- binding(Map.fetch(spec, "binding"), "#{path}.binding") do
        contract = %{kind: kind, domains: domains}

        {:ok,
         if(Map.has_key?(spec, "binding"),
           do: Map.put(contract, :binding, spec["binding"]),
           else: contract
         )}
      end
    end

    defp transition(_spec, path), do: {:error, "#{path}: expected an object"}

    defp capture(nil, _type, _path), do: {:ok, nil}

    defp capture(spec, fact_type, path) when is_map(spec) do
      with :ok <- only_fields(spec, ~w(table keyParts before after privateValue), path),
           :ok <- required_fields(spec, ~w(table keyParts before after privateValue), path),
           :ok <- word(spec["table"], "#{path}.table"),
           {:ok, key_parts} <- strings(spec["keyParts"], "#{path}.keyParts"),
           :ok <-
             if(key_parts == [], do: {:error, "#{path}.keyParts: name at least one"}, else: :ok),
           :ok <- each(key_parts, &word(&1, "#{path}.keyParts")),
           :ok <- projection(spec["before"], fact_type, "#{path}.before"),
           :ok <- projection(spec["after"], fact_type, "#{path}.after"),
           :ok <- one_of(spec["privateValue"], ~w(plain presence), "#{path}.privateValue") do
        {:ok,
         %{
           table: spec["table"],
           key_parts: key_parts,
           before: spec["before"]["column"],
           after: spec["after"]["column"],
           private_value: spec["privateValue"]
         }}
      end
    end

    defp capture(_spec, _type, path), do: {:error, "#{path}: expected an object"}

    defp projection(spec, fact_type, path) when is_map(spec) do
      with :ok <- only_fields(spec, ~w(column type), path),
           :ok <- required_fields(spec, ~w(column type), path),
           :ok <- word(spec["column"], "#{path}.column"),
           {:ok, ^fact_type} <- type(spec["type"], "#{path}.type") do
        :ok
      else
        {:ok, other} -> {:error, "#{path}.type: #{inspect(other)} differs from fact type"}
        error -> error
      end
    end

    defp projection(_spec, _fact_type, path), do: {:error, "#{path}: expected an object"}

    defp transition_kind(kind, path) do
      case Map.fetch(@transition_kinds, kind) do
        {:ok, atom} -> {:ok, atom}
        :error -> {:error, "#{path}: #{inspect(kind)} is not a transition kind"}
      end
    end

    defp binding(:error, _path), do: :ok

    defp binding({:ok, binding}, path) do
      if short_name?(binding) and binding =~ ~r/\A[a-z][A-Za-z0-9]*\z/,
        do: :ok,
        else: {:error, "#{path}: #{inspect(binding)} is not a binding name"}
    end

    defp tags(values, allowed, path) do
      with {:ok, tags} <- strings(values, path),
           :ok <- each(tags, &one_of(&1, allowed, path)) do
        {:ok, tags}
      end
    end

    defp compatibility_names(spec, path) do
      with {:ok, names} <-
             strings(Map.get(spec, "compatibilityNames", []), "#{path}.compatibilityNames"),
           :ok <- each(names, &fact_path(&1, "#{path}.compatibilityNames")) do
        {:ok, names}
      end
    end

    defp one_of(value, allowed, path) do
      if value in allowed,
        do: :ok,
        else: {:error, "#{path}: #{inspect(value)} is not one of #{inspect(allowed)}"}
    end

    defp each(values, check) do
      Enum.reduce_while(values, :ok, fn value, :ok ->
        case check.(value) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end

    # A rule fact path is dotted lowercase segments, as rule source spells it.
    defp fact_path(path, at) do
      if short_name?(path) and path =~ ~r/\A[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+\z/,
        do: :ok,
        else: {:error, "#{at}: #{inspect(path)} is not a fact path"}
    end

    defp reminder_path(path, at) do
      if short_name?(path) and path =~ ~r/\A[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)*\z/,
        do: :ok,
        else: {:error, "#{at}: #{inspect(path)} is not a fact path"}
    end

    defp word(value, at) do
      if short_name?(value) and value =~ ~r/\A[a-z][a-z0-9_]*\z/,
        do: :ok,
        else: {:error, "#{at}: #{inspect(value)} is not a lowercase name"}
    end
  end

  @path Path.expand("../../priv/rule_facts.json", __DIR__)
  @external_resource @path

  @facts (case Parser.parse(File.read!(@path)) do
            {:ok, facts} ->
              facts

            {:error, reason} ->
              raise CompileError, description: "priv/rule_facts.json: #{reason}"
          end)

  @doc "Read a catalog document; used by the tests of the reader."
  @spec parse(String.t()) :: {:ok, [map()]} | {:error, String.t()}
  defdelegate parse(text), to: Parser

  @doc "The packaged catalog, in declaration order."
  @spec facts() :: [map()]
  def facts, do: @facts

  @doc "The row-backed capture descriptors, in catalog order."
  def capture_descriptors(facts \\ @facts),
    do: for(%{family: :rule, capture: %{} = capture} = fact <- facts, do: {fact.path, capture})

  @doc "`Tightbeam.Rules`' public facts: each rule fact path to its type."
  @spec rule_fact_types([map()]) :: %{String.t() => atom() | {:list, :string}}
  def rule_fact_types(facts \\ @facts),
    do: for(%{family: :rule} = fact <- facts, into: %{}, do: {fact.path, fact.type})

  @doc "The rule facts carrying `tag`, in declaration order."
  @spec tagged(String.t(), [map()]) :: [String.t()]
  def tagged(tag, facts \\ @facts),
    do: for(%{family: :rule, tags: tags} = fact <- facts, tag in tags, do: fact.path)

  @doc "The rule facts whose value comes from `source`, in declaration order."
  @spec sourced(String.t(), [map()]) :: [String.t()]
  def sourced(source, facts \\ @facts),
    do: for(%{family: :rule, source: ^source} = fact <- facts, do: fact.path)

  @doc "`Tightbeam.RuleRuntime`'s row-commit domains: each row_commit fact to its domains."
  @spec row_commit_domains([map()]) :: %{String.t() => [String.t()]}
  def row_commit_domains(facts \\ @facts) do
    for %{family: :rule, provenance: "row_commit"} = fact <- facts,
        into: %{},
        do: {fact.path, fact.domains}
  end

  @doc "`Tightbeam.RuleRuntime`'s transition contracts, by fact path."
  @spec transition_contracts([map()]) :: %{String.t() => map()}
  def transition_contracts(facts \\ @facts) do
    for %{family: :rule, transition: %{} = transition} = fact <- facts,
        into: %{},
        do: {fact.path, transition}
  end

  @doc "`Tightbeam.MementoFacts`' fixed facts: each memento path to its type."
  @spec memento_types([map()]) :: %{String.t() => atom() | {:list, :string}}
  def memento_types(facts \\ @facts),
    do: for(%{family: :memento} = fact <- facts, into: %{}, do: {fact.path, fact.type})

  @doc "The row-reaction snapshot roots, in declaration order."
  @spec row_reaction_roots([map()]) :: [String.t()]
  def row_reaction_roots(facts \\ @facts),
    do: for(%{family: :row_reaction} = fact <- facts, do: fact.path)

  @doc "The reminder facts an event of `kind` (assignment or work_item) carries, in order."
  @spec reminder_facts(String.t(), [map()]) :: [String.t()]
  def reminder_facts(kind, facts \\ @facts),
    do: for(%{family: :reminder, events: events} = fact <- facts, kind in events, do: fact.path)

  @doc "The reminder facts carrying `tag` (list or people), in order."
  @spec reminder_tagged(String.t(), [map()]) :: [String.t()]
  def reminder_tagged(tag, facts \\ @facts),
    do: for(%{family: :reminder, tags: tags} = fact <- facts, tag in tags, do: fact.path)
end
