defmodule Tightbeam.StateResourceContract.ItemNameCheck do
  @moduledoc """
  Holds the state resource declaration to the item names its readers use.

  A reader names a public item by a literal string: `StateResources`' own
  serializers and field helpers (`exact!("hosts", ...)`,
  `conditional_fields!("turns", ...)`, `closed_projection(row, "roles")`) and
  callers of
  `StateResources.encode_item("work items", ...)`. `use` this module in a
  reader: when the reader compiles, every such literal in its compiled
  functions must name an item the declaration gives a field order, so renaming
  an item in `priv/state_resources.json` alone fails the build instead of
  leaving a reader without a field order. `__item_names__/0` lists the names
  found.
  """

  # Local item helpers whose first argument is an item name, and those whose
  # second argument is (closed_projection/2 is usually piped into).
  @first_argument [:exact!, :item_fields, :conditional_fields!, :encode_item_field, :encode_item]
  @second_argument [:detail_selection, :closed_projection]
  # The module whose encode_item/3 other readers call; built from its name so
  # this check does not depend on it.
  @state_resources Module.concat(["Tightbeam", "StateResources"])

  defmacro __using__(_opts) do
    quote do
      @before_compile Tightbeam.StateResourceContract.ItemNameCheck
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    names = item_names(env.module)

    case check(names, Map.keys(Tightbeam.StateResourceContract.item_field_order())) do
      :ok ->
        quote do
          @doc false
          def __item_names__, do: unquote(names)
        end

      {:error, reason} ->
        raise CompileError,
          file: env.file,
          description: "#{inspect(env.module)}: #{reason} in priv/state_resources.json"
    end
  end

  @doc "Refuse a reader's item name that the declaration gives no field order."
  @spec check([String.t()], [String.t()]) :: :ok | {:error, String.t()}
  def check(names, declared) do
    case names -- declared do
      [] -> :ok
      missing -> {:error, "#{Enum.join(Enum.map(missing, &inspect/1), ", ")} has no field order"}
    end
  end

  defp item_names(module) do
    module
    |> Module.definitions_in()
    |> Enum.flat_map(fn {name, _arity} = definition ->
      {:v1, _kind, _meta, clauses} = Module.get_definition(module, definition)

      Enum.flat_map(clauses, fn {_meta, args, _guards, body} ->
        head(name, args) ++ calls(body)
      end)
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A helper clause that matches a literal item name, e.g.
  # conditional_fields!("turns", fields, item).
  defp head(name, [resource | _]) when name in @first_argument and is_binary(resource),
    do: [resource]

  defp head(_name, _args), do: []

  defp calls(body) do
    {_body, names} =
      Macro.prewalk(body, [], fn
        {name, _meta, [resource | _]} = node, names
        when name in @first_argument and is_binary(resource) ->
          {node, [resource | names]}

        {name, _meta, [_source, resource | _]} = node, names
        when name in @second_argument and is_binary(resource) ->
          {node, [resource | names]}

        {{:., _, [module, :encode_item]}, _meta, [resource | _]} = node, names
        when module == @state_resources and is_binary(resource) ->
          {node, [resource | names]}

        node, names ->
          {node, names}
      end)

    names
  end
end
