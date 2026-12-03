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
  """

  defmodule Parser do
    @moduledoc false

    import Tightbeam.Description,
      only: [only_fields: 3, required_fields: 3, strings: 2, optional: 5, short_name?: 1]

    @version 1
    @resource_fields ~w(itemName aliases d1Read)
    @d1_fields ~w(key route filters order)

    def parse(text) when is_binary(text) do
      with {:ok, document} <- Tightbeam.Description.decode(text), do: document(document)
    end

    defp document(%{"version" => @version, "resources" => resources} = document)
         when is_map(resources) do
      with :ok <- only_fields(document, ~w(version resources), "document"),
           {:ok, parsed} <- resources(resources),
           :ok <- distinct(parsed, & &1.aliases, "an alias"),
           :ok <- distinct(parsed, &d1_key/1, "a d1Read key"),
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
           {:ok, d1} <- d1_read(Map.get(spec, "d1Read"), "#{name}.d1Read") do
        {:ok, %{name: name, item_name: spec["itemName"], aliases: aliases, d1_read: d1}}
      end
    end

    defp resource(name, _spec), do: {:error, "#{name}: expected an object"}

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

  @doc "The read model's alias table: each alias to the item name it spells."
  @spec item_resource_aliases(map()) :: %{String.t() => String.t()}
  def item_resource_aliases(resources \\ @resources) do
    for %{item_name: item, aliases: aliases} <- Map.values(resources),
        alias <- aliases,
        into: %{},
        do: {alias, item}
  end
end
