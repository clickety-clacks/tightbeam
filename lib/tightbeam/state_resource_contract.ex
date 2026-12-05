defmodule Tightbeam.StateResourceContract do
  @moduledoc """
  The state resource declaration, read from `priv/state_resources.json` at
  compile time.

  A resource is declared once, keyed by the name the change stream uses for it,
  and the lists that register it are derived from the declaration rather than
  kept by hand. Serializers, queries and field orders stay hand-written; only
  the lists that register them come from here.

  This is the same pattern as the wire command description
  (`Tightbeam.Wire.CommandContract`): a checked-in JSON file with a `version`, a
  strict reader that refuses and names anything it does not understand (so an
  invalid file fails the build), and small functions returning each derived
  list. The two readers share their strict-reading helpers
  (`Tightbeam.Description`).

  Fields of one resource:

    * `itemName` (required): the resource's name in the state read model.
    * `aliases`: other spellings a reader may use for it, such as the URL form
      `work-items` for `work items`.
    * `d1Read`: a maintenance-line D1 collection: its `key` (an atom in
      `Tightbeam.D1Read`), `route` name, and the `filters` and `order` fields.
    * `classes`: the change-stream classes its rows are published under, each
      with its `op` (`upsert` or `delete`), and optionally: `verbs`, the
      dispatch verbs whose accepted result publishes the class; `direct`, the
      runtime emits the class itself rather than through a verb's declared
      effects; `snapshotOnly`, the class is represented by the subscribe
      snapshot; and its own `rebuild`.
      A resource with `classes` also names its `serializer` (a
      `Tightbeam.StateResources` function of one argument) and `primaryRefs`,
      and may name the `primaryRef` its notices are keyed by when that is not
      the first of them.
    * `admin`: the resource's change-stream classes are admin resources, whose
      visibility a non-admin gets from the resource's own predicate in
      `Tightbeam.StateVisibility`.
    * `rebuild`: for a resource whose rows can be rebuilt, the `query`
      (`Tightbeam.StateResources`), `visibility` (`Tightbeam.StateVisibility`)
      and `versionSource` (where the durable version comes from). A class
      carries its own `rebuild` only when its resource has none, because the
      resource's classes differ.

  `change_rows/0` derives `Tightbeam.Firehose.Registry`'s row for each class.
  """

  defmodule Parser do
    @moduledoc false

    import Tightbeam.Description,
      only: [only_fields: 3, required_fields: 3, strings: 2, optional: 5, short_name?: 1]

    @version 1
    @resource_fields ~w(itemName aliases admin fields wireCategories serializer primaryRefs primaryRef rebuild classes d1Read)
    @wire_categories ~w(strings integers booleans nullable)
    @d1_fields ~w(key route filters order)
    @class_fields ~w(op verbs direct snapshotOnly rebuild)
    @rebuild_fields ~w(query visibility versionSource)
    @ops ~w(upsert delete)

    def parse(text) when is_binary(text) do
      with {:ok, document} <- Tightbeam.Description.decode(text), do: document(document)
    end

    defp document(%{"version" => @version, "resources" => resources} = document)
         when is_map(resources) do
      with :ok <- only_fields(document, ~w(version resources), "document"),
           {:ok, parsed} <- resources(resources),
           :ok <- distinct(parsed, & &1.aliases, "an alias"),
           :ok <- distinct(parsed, &d1_key/1, "a d1Read key"),
           :ok <- distinct(parsed, &Map.keys(&1.classes), "a change-stream class"),
           :ok <- distinct(parsed, &class_verbs/1, "a publishing verb"),
           :ok <- aliases_name_no_item(parsed) do
        {:ok, parsed}
      end
    end

    defp document(%{"version" => version}) when version != @version,
      do: {:error, "unsupported version #{inspect(version)}"}

    defp document(_), do: {:error, "expected an object with version and resources"}

    defp resources(resources) do
      resources
      |> Enum.sort()
      |> Enum.reduce_while({:ok, %{}}, fn {name, spec}, {:ok, acc} ->
        case resource(name, spec) do
          {:ok, parsed} -> {:cont, {:ok, Map.put(acc, name, parsed)}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end

    defp resource(name, spec) when is_map(spec) do
      with :ok <- resource_name(name, inspect(name)),
           :ok <- only_fields(spec, @resource_fields, name),
           :ok <- required_fields(spec, ~w(itemName), name),
           :ok <- resource_name(spec["itemName"], "#{name}.itemName"),
           {:ok, aliases} <- aliases(Map.get(spec, "aliases", []), "#{name}.aliases"),
           {:ok, d1} <- d1_read(Map.get(spec, "d1Read"), "#{name}.d1Read"),
           {:ok, change} <- change(spec, name),
           {:ok, admin} <- admin(Map.fetch(spec, "admin"), change, name),
           {:ok, fields, categories} <- wire_shape(spec, name) do
        {:ok,
         Map.merge(change, %{
           name: name,
           item_name: spec["itemName"],
           aliases: aliases,
           admin: admin,
           fields: fields,
           wire_categories: categories,
           d1_read: d1
         })}
      end
    end

    defp resource(name, _spec), do: {:error, "#{name}: expected an object"}

    # A resource's public item shape: its field order on the wire and the JSON
    # type categories of its fields, declared together or not at all.
    defp wire_shape(%{"fields" => fields, "wireCategories" => categories}, name) do
      with {:ok, fields} <- strings(fields, "#{name}.fields"),
           :ok <- if(fields == [], do: {:error, "#{name}.fields: name at least one"}, else: :ok),
           :ok <- each(fields, &field_name(&1, "#{name}.fields")),
           {:ok, categories} <- wire_categories(categories, "#{name}.wireCategories") do
        {:ok, fields, categories}
      end
    end

    defp wire_shape(%{"fields" => _}, name),
      do: {:error, "#{name}: fields without wireCategories"}

    defp wire_shape(%{"wireCategories" => _}, name),
      do: {:error, "#{name}: wireCategories without fields"}

    defp wire_shape(_spec, _name), do: {:ok, nil, nil}

    defp wire_categories(spec, path) when is_map(spec) do
      with :ok <- only_fields(spec, @wire_categories, path),
           :ok <- required_fields(spec, @wire_categories, path),
           {:ok, parsed} <- wire_category_lists(spec, path),
           :ok <- typed_once(parsed, path) do
        {:ok, parsed}
      end
    end

    defp wire_categories(_spec, path), do: {:error, "#{path}: expected an object"}

    defp wire_category_lists(spec, path) do
      Enum.reduce_while(@wire_categories, {:ok, %{}}, fn category, {:ok, acc} ->
        category_path = "#{path}.#{category}"

        with {:ok, names} <- strings(spec[category], category_path),
             :ok <- each(names, &field_name(&1, category_path)) do
          {:cont, {:ok, Map.put(acc, String.to_atom(category), names)}}
        else
          error -> {:halt, error}
        end
      end)
    end

    # A field has at most one JSON type.
    defp typed_once(%{strings: strings, integers: integers, booleans: booleans}, path) do
      case (strings ++ integers ++ booleans) -- Enum.uniq(strings ++ integers ++ booleans) do
        [] -> :ok
        repeated -> {:error, "#{path}: #{Enum.join(Enum.uniq(repeated), ", ")} has two types"}
      end
    end

    # Only true is written, and only on a resource published on the change stream.
    defp admin(:error, _change, _name), do: {:ok, false}

    defp admin({:ok, true}, %{classes: classes}, name) when classes == %{},
      do: {:error, "#{name}.admin: only a resource with classes has admin visibility"}

    # A non-admin sees an admin class through its resource's visibility
    # predicate, so every admin class names one.
    defp admin({:ok, true}, %{classes: classes}, name) do
      case for({class, %{rebuild: nil}} <- Enum.sort(classes), do: class) do
        [] ->
          {:ok, true}

        missing ->
          {:error, "#{name}.admin: #{Enum.join(missing, ", ")} has no rebuild visibility"}
      end
    end

    defp admin({:ok, _value}, _change, name),
      do: {:error, "#{name}.admin: expected true, or omit it"}

    defp aliases(values, path) do
      with {:ok, aliases} <- strings(values, path),
           :ok <- each(aliases, &resource_name(&1, path)) do
        {:ok, aliases}
      end
    end

    defp d1_read(nil, _path), do: {:ok, nil}

    defp d1_read(spec, path) when is_map(spec) do
      with :ok <- only_fields(spec, @d1_fields, path),
           :ok <- required_fields(spec, @d1_fields, path),
           {:ok, key} <- optional(spec, "key", &atom_name?/1, "an underscored name", path),
           {:ok, route} <- optional(spec, "route", &route_name?/1, "a dotted name", path),
           {:ok, filters} <- strings(spec["filters"], "#{path}.filters"),
           {:ok, order} <- strings(spec["order"], "#{path}.order"),
           :ok <- cursor_order(order, path),
           :ok <- each(filters ++ order, &field_name(&1, path)) do
        {:ok, %{key: String.to_atom(key), route: route, filters: filters, order: order}}
      end
    end

    defp d1_read(_spec, path), do: {:error, "#{path}: expected an object"}

    # The order fields are the page cursor; with none, every item has the same
    # cursor and a truncated page cannot say whether more rows follow.
    defp cursor_order([], path), do: {:error, "#{path}.order: name at least one cursor field"}
    defp cursor_order(_order, _path), do: :ok

    # A resource published on the change stream names its classes, serializer
    # and primary refs together; one without classes names none of them.
    defp change(%{"classes" => classes} = spec, name) when is_map(classes) and classes != %{} do
      with :ok <- required_fields(spec, ~w(serializer primaryRefs), name),
           :ok <- function_name(spec["serializer"], "#{name}.serializer"),
           {:ok, refs} <- strings(spec["primaryRefs"], "#{name}.primaryRefs"),
           :ok <-
             if(refs == [], do: {:error, "#{name}.primaryRefs: name at least one"}, else: :ok),
           :ok <- each(refs, &field_name(&1, "#{name}.primaryRefs")),
           {:ok, ref} <- primary_ref(Map.get(spec, "primaryRef", hd(refs)), refs, name),
           {:ok, rebuild} <- rebuild(Map.get(spec, "rebuild"), "#{name}.rebuild"),
           {:ok, classes} <- classes(classes, rebuild, name) do
        {:ok,
         %{
           serializer: String.to_atom(spec["serializer"]),
           primary_refs: refs,
           primary_ref: ref,
           rebuild: rebuild,
           classes: classes
         }}
      end
    end

    defp change(%{"classes" => _}, name),
      do: {:error, "#{name}.classes: expected a non-empty object"}

    defp change(spec, name) do
      case Enum.filter(~w(serializer primaryRefs primaryRef rebuild), &Map.has_key?(spec, &1)) do
        [] ->
          {:ok,
           %{serializer: nil, primary_refs: [], primary_ref: nil, rebuild: nil, classes: %{}}}

        fields ->
          {:error, "#{name}: #{Enum.join(fields, ", ")} without classes"}
      end
    end

    defp primary_ref(ref, refs, name) do
      if ref in refs,
        do: {:ok, ref},
        else: {:error, "#{name}.primaryRef: #{inspect(ref)} is not one of its primaryRefs"}
    end

    defp classes(classes, resource_rebuild, name) do
      classes
      |> Enum.sort()
      |> Enum.reduce_while({:ok, %{}}, fn {class, spec}, {:ok, acc} ->
        case class(class, spec, resource_rebuild, "#{name}.classes.#{class}") do
          {:ok, parsed} -> {:cont, {:ok, Map.put(acc, class, parsed)}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end

    defp class(class, spec, resource_rebuild, path) when is_map(spec) do
      with :ok <- class_name(class, path),
           :ok <- only_fields(spec, @class_fields, path),
           :ok <- required_fields(spec, ~w(op), path),
           :ok <-
             if(spec["op"] in @ops,
               do: :ok,
               else: {:error, "#{path}.op: expected one of #{inspect(@ops)}"}
             ),
           :ok <- snapshot_only(Map.fetch(spec, "snapshotOnly"), path),
           {:ok, verbs} <- strings(Map.get(spec, "verbs", []), "#{path}.verbs"),
           :ok <- each(verbs, &verb_name(&1, "#{path}.verbs")),
           :ok <- direct(Map.fetch(spec, "direct"), path),
           {:ok, rebuild} <- rebuild(Map.get(spec, "rebuild"), "#{path}.rebuild"),
           :ok <- one_rebuild(resource_rebuild, rebuild, path) do
        {:ok,
         %{
           op: spec["op"],
           snapshot_only: Map.has_key?(spec, "snapshotOnly"),
           verbs: verbs,
           direct: Map.has_key?(spec, "direct"),
           rebuild: rebuild || resource_rebuild
         }}
      end
    end

    defp class(_class, _spec, _resource_rebuild, path),
      do: {:error, "#{path}: expected an object"}

    # Only true is written; a class that is not snapshot-only omits the field.
    defp snapshot_only(:error, _path), do: :ok
    defp snapshot_only({:ok, true}, _path), do: :ok

    defp snapshot_only({:ok, _value}, path),
      do: {:error, "#{path}.snapshotOnly: expected true, or omit it"}

    # Only true is written; a class the runtime does not emit itself omits it.
    defp direct(:error, _path), do: :ok
    defp direct({:ok, true}, _path), do: :ok
    defp direct({:ok, _value}, path), do: {:error, "#{path}.direct: expected true, or omit it"}

    defp class_verbs(%{classes: classes}),
      do: Enum.flat_map(Map.values(classes), & &1.verbs)

    defp verb_name(verb, path) do
      if short_name?(verb) and verb =~ ~r/\A[a-z][a-z0-9]*(?:-[a-z0-9]+)*\z/,
        do: :ok,
        else: {:error, "#{path}: #{inspect(verb)} is not a dispatch verb name"}
    end

    defp one_rebuild(%{}, %{}, path),
      do: {:error, "#{path}.rebuild: its resource already declares rebuild"}

    defp one_rebuild(_resource_rebuild, _rebuild, _path), do: :ok

    defp rebuild(nil, _path), do: {:ok, nil}

    defp rebuild(spec, path) when is_map(spec) do
      with :ok <- only_fields(spec, @rebuild_fields, path),
           :ok <- required_fields(spec, @rebuild_fields, path),
           :ok <- function_name(spec["query"], "#{path}.query"),
           :ok <- function_name(spec["visibility"], "#{path}.visibility"),
           :ok <- version_source(spec["versionSource"], "#{path}.versionSource") do
        {:ok,
         %{
           query: String.to_atom(spec["query"]),
           visibility: String.to_atom(spec["visibility"]),
           version_source: spec["versionSource"]
         }}
      end
    end

    defp rebuild(_spec, path), do: {:error, "#{path}: expected an object"}

    defp class_name(class, path) do
      if short_name?(class) and class =~ ~r/\A[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+\z/,
        do: :ok,
        else: {:error, "#{path}: not a change-stream class name"}
    end

    defp function_name(name, path) do
      if short_name?(name) and name =~ ~r/\A[a-z][a-z0-9_]*\??\z/,
        do: :ok,
        else: {:error, "#{path}: #{inspect(name)} is not a function name"}
    end

    defp version_source(source, path) do
      if short_name?(source) and source =~ ~r/\A[a-z][A-Za-z0-9_]*(?:[.+][a-z][A-Za-z0-9_]*)*\z/,
        do: :ok,
        else: {:error, "#{path}: #{inspect(source)} is not a version source name"}
    end

    defp d1_key(%{d1_read: nil}), do: []
    defp d1_key(%{d1_read: %{key: key}}), do: [key]

    defp distinct(parsed, values, what) do
      repeated =
        parsed
        |> Map.values()
        |> Enum.flat_map(values)
        |> Enum.frequencies()
        |> Enum.filter(fn {_value, count} -> count > 1 end)
        |> Enum.map(&elem(&1, 0))

      case repeated do
        [] -> :ok
        repeated -> {:error, "#{inspect(Enum.sort(repeated))} used as #{what} more than once"}
      end
    end

    # An alias is another spelling of one resource; it must not be another
    # resource's item name, or a reader could not tell which was meant.
    defp aliases_name_no_item(parsed) do
      items = parsed |> Map.values() |> MapSet.new(& &1.item_name)

      clashes =
        for %{name: name, aliases: aliases, item_name: own} <- Map.values(parsed),
            alias <- aliases,
            alias != own and MapSet.member?(items, alias),
            do: "#{name}: alias #{inspect(alias)}"

      case clashes do
        [] -> :ok
        clashes -> {:error, "#{Enum.join(clashes, "; ")} is another resource's itemName"}
      end
    end

    defp each(values, check) do
      Enum.reduce_while(values, :ok, fn value, :ok ->
        case check.(value) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end

    # Resource and item names are lowercase words joined by a space or a hyphen,
    # as the read model and change stream already spell them.
    defp resource_name(name, path) do
      if short_name?(name) and name =~ ~r/\A[a-z][a-z0-9]*(?:[ -][a-z0-9]+)*\z/,
        do: :ok,
        else: {:error, "#{path}: #{inspect(name)} is not a resource name"}
    end

    defp field_name(name, path) do
      if short_name?(name) and name =~ ~r/\A[a-z][a-z0-9]*(?:[A-Z][a-z0-9]+)*\z/,
        do: :ok,
        else: {:error, "#{path}: #{inspect(name)} is not a lowerCamelCase field"}
    end

    defp atom_name?(name), do: short_name?(name) and name =~ ~r/\A[a-z][a-z0-9_]*\z/

    defp route_name?(name),
      do: short_name?(name) and name =~ ~r/\A[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+\z/
  end

  @path Path.expand("../../priv/state_resources.json", __DIR__)
  @external_resource @path

  @resources (case Parser.parse(File.read!(@path)) do
                {:ok, resources} ->
                  resources

                {:error, reason} ->
                  raise CompileError, description: "priv/state_resources.json: #{reason}"
              end)

  @doc "Read a declaration document; used by the tests of the reader."
  @spec parse(String.t()) :: {:ok, map()} | {:error, String.t()}
  defdelegate parse(text), to: Parser

  @doc "The packaged declaration, keyed by resource name."
  @spec resources() :: map()
  def resources, do: @resources

  @doc """
  `Tightbeam.D1Read`'s collection catalog: each `d1Read` resource by its key,
  with its resource name, route name, filters and order.
  """
  @spec d1_resources(map()) :: %{atom() => map()}
  def d1_resources(resources \\ @resources) do
    for %{name: name, d1_read: %{} = d1} <- Map.values(resources), into: %{} do
      {d1.key, %{resource: name, route: d1.route, filters: d1.filters, order: d1.order}}
    end
  end

  @doc """
  Check the declaration against the read model's complete set of canonical item
  names: each resource's `itemName` (the target of its aliases) must be one, and
  no alias may be one, or a reader would get another resource's fields.
  `Tightbeam.StateResources` runs this at compile time with its field-order
  names.
  """
  @spec check_item_names(map(), [String.t()]) :: :ok | {:error, String.t()}
  def check_item_names(resources \\ @resources, canonical) do
    canonical = MapSet.new(canonical)

    problems =
      for %{name: name, item_name: item, aliases: aliases} <- Enum.sort(Map.values(resources)),
          problem <-
            [
              unless(MapSet.member?(canonical, item),
                do: "#{name}: itemName #{inspect(item)} is not a read-model item name"
              )
            ] ++
              for(
                alias <- aliases,
                MapSet.member?(canonical, alias),
                do: "#{name}: alias #{inspect(alias)} is itself a read-model item name"
              ),
          problem != nil,
          do: problem

    case problems do
      [] -> :ok
      problems -> {:error, Enum.join(problems, "; ")}
    end
  end

  @doc """
  `Tightbeam.Firehose.Registry`'s state rows: each change-stream class to its
  resource, op, primary refs, serializer and, where it can be rebuilt, its
  query, visibility and version source.
  """
  @spec change_rows(map()) :: %{String.t() => map()}
  def change_rows(resources \\ @resources) do
    for %{name: name, classes: classes} = resource <- Map.values(resources),
        {class, spec} <- classes,
        into: %{} do
      row =
        %{
          class: class,
          resource: name,
          op: spec.op,
          primary_ref: resource.primary_ref,
          primary_refs: resource.primary_refs,
          serializer: resource.serializer
        }
        |> then(&if(spec.snapshot_only, do: Map.put(&1, :snapshot_only, true), else: &1))
        |> then(fn row ->
          case spec.rebuild do
            nil -> row
            rebuild -> Map.merge(row, Map.put(rebuild, :rebuild, true))
          end
        end)

      {class, row}
    end
  end

  @doc """
  `Tightbeam.Firehose.Publisher`'s verb table: each publishing verb to its
  class and the name of its resource's serializer (a `Tightbeam.StateResources`
  function of one argument).
  """
  @spec state_verbs(map()) :: %{String.t() => {String.t(), atom()}}
  def state_verbs(resources \\ @resources) do
    for %{classes: classes, serializer: serializer} <- Map.values(resources),
        {class, %{verbs: verbs}} <- classes,
        verb <- verbs,
        into: %{},
        do: {verb, {class, serializer}}
  end

  @doc "The classes the runtime emits itself, outside any verb's declared effects, sorted."
  @spec direct_state_classes(map()) :: [String.t()]
  def direct_state_classes(resources \\ @resources) do
    classes =
      for %{classes: classes} <- Map.values(resources),
          {class, %{direct: true}} <- classes,
          do: class

    Enum.sort(classes)
  end

  @doc """
  Refuse a command effect that names no declared change-stream class. The
  wire command description calls this when it compiles.
  """
  @spec check_effects(%{String.t() => %{effects: [String.t()]}}, map()) ::
          :ok | {:error, String.t()}
  def check_effects(commands, resources \\ @resources) do
    declared = resources |> change_rows() |> Map.keys() |> MapSet.new()

    unknown =
      for {verb, %{effects: effects}} <- Enum.sort(commands),
          effect <- effects,
          not MapSet.member?(declared, effect),
          do: "#{verb}: effect #{inspect(effect)}"

    case unknown do
      [] -> :ok
      unknown -> {:error, "#{Enum.join(unknown, "; ")} is not a declared change-stream class"}
    end
  end

  @doc """
  `Tightbeam.StateVisibility`'s admin dispatch: each class of an `admin`
  resource to the visibility predicate (of one argument, `is_admin`) its
  rebuild names.
  """
  @spec admin_visibility(map()) :: %{String.t() => atom()}
  def admin_visibility(resources \\ @resources) do
    for %{admin: true, classes: classes} <- Map.values(resources),
        {class, %{rebuild: %{visibility: visibility}}} <- classes,
        into: %{},
        do: {class, visibility}
  end

  @doc "The change-stream classes of the `admin` resources, sorted."
  @spec admin_classes(map()) :: [String.t()]
  def admin_classes(resources \\ @resources),
    do: resources |> admin_visibility() |> Map.keys() |> Enum.sort()

  @doc "The change-stream classes of one declared resource, sorted."
  @spec resource_classes(String.t(), map()) :: [String.t()]
  def resource_classes(resource, resources \\ @resources) do
    resources |> Map.fetch!(resource) |> Map.fetch!(:classes) |> Map.keys() |> Enum.sort()
  end

  @doc """
  `Tightbeam.StateResources`' field order: each declared item name to its
  public fields in wire order.
  """
  @spec item_field_order(map()) :: %{String.t() => [String.t()]}
  def item_field_order(resources \\ @resources) do
    for %{item_name: item, fields: [_ | _] = fields} <- Map.values(resources),
        into: %{},
        do: {item, fields}
  end

  @doc "The field order of the `admin` resources, by item name."
  @spec admin_field_order(map()) :: %{String.t() => [String.t()]}
  def admin_field_order(resources \\ @resources) do
    for %{admin: true, item_name: item, fields: [_ | _] = fields} <- Map.values(resources),
        into: %{},
        do: {item, fields}
  end

  @doc """
  `Tightbeam.StateResources`' wire categories: each declared item name to its
  `strings`, `integers`, `booleans` and `nullable` field lists.
  """
  @spec item_wire_categories(map()) :: %{String.t() => map()}
  def item_wire_categories(resources \\ @resources) do
    for %{item_name: item, wire_categories: %{} = categories} <- Map.values(resources),
        into: %{},
        do: {item, categories}
  end

  @doc "The read model's alias table: each alias to the item name it spells."
  @spec item_resource_aliases(map()) :: %{String.t() => String.t()}
  def item_resource_aliases(resources \\ @resources) do
    for %{item_name: item, aliases: aliases} <- Map.values(resources),
        alias <- aliases,
        into: %{},
        do: {alias, item}
  end
end
