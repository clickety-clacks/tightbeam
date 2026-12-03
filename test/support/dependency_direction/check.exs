defmodule Tightbeam.DependencyDirectionCheck do
  @directory "test/support/dependency_direction"
  @layers ~w(kernel core coordination policy edges wire composition)

  def baseline_path, do: Path.join(@directory, "baseline.txt")

  def read_baseline(contents), do: contents |> String.split("\n", trim: true) |> MapSet.new()

  def upward_edges do
    layers =
      for line <- File.stream!(Path.join(@directory, "layers.txt")),
          [layer, module] <- [String.split(line)],
          into: %{} do
        {module, Enum.find_index(@layers, &(&1 == layer)) || raise("Unknown layer #{layer}")}
      end

    {modules, references} =
      Enum.reduce(
        ["lib/tightbeam.ex" | Path.wildcard("lib/tightbeam/**/*.ex")],
        {MapSet.new(), MapSet.new()},
        fn
          path, graph ->
            ast = path |> File.read!() |> Code.string_to_quoted!(file: path)
            {_scope, graph} = visit(ast, {nil, %{}}, graph)
            graph
        end
      )

    for {source, target} <- references,
        MapSet.member?(modules, target),
        layer(source, layers) < layer(target, layers),
        into: MapSet.new() do
      "#{inspect(source)} -> #{inspect(target)}"
    end
  end

  # New descendants inherit their namespace's placement. Other new modules
  # start in core unless the map assigns them to a different layer.
  defp layer(module, layers), do: find_layer(Module.split(module), layers)
  defp find_layer([], _layers), do: 1

  defp find_layer(parts, layers) do
    case Map.fetch(layers, Enum.join(parts, ".")) do
      {:ok, rank} -> rank
      :error -> find_layer(Enum.drop(parts, -1), layers)
    end
  end

  defp visit({:__block__, _, forms}, scope, graph) do
    Enum.reduce(forms, {scope, graph}, fn form, {scope, graph} -> visit(form, scope, graph) end)
  end

  defp visit({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, {parent, aliases}, graph)
       when is_atom(hd(parts)) do
    module =
      case {parent, parts} do
        {_, [:"Elixir" | rest]} -> Module.concat(rest)
        {nil, parts} -> Module.concat(parts)
        {parent, parts} -> Module.concat([parent | parts])
      end

    {modules, references} = graph

    {_body_scope, graph} =
      visit(body, {module, aliases}, {MapSet.put(modules, module), references})

    case {parent, parts} do
      {nil, _} -> {{parent, aliases}, graph}
      {_, [:"Elixir" | _]} -> {{parent, aliases}, graph}
      {_, [first | _]} -> {{parent, Map.put(aliases, first, Module.concat(parent, first))}, graph}
    end
  end

  defp visit({kind, _, [target | options]}, {source, aliases}, graph)
       when kind in [:alias, :import, :require] do
    {prefix, targets} =
      case target do
        {{:., _, [prefix, :{}]}, _, targets} -> {resolve(prefix, source, aliases), targets}
        target -> {nil, [target]}
      end

    Enum.reduce(targets, {{source, aliases}, graph}, fn target, {{source, updated}, graph} ->
      module =
        case {prefix, target} do
          {nil, target} -> resolve(target, source, aliases)
          {prefix, {:__aliases__, _, parts}} -> Module.concat([prefix | parts])
        end

      case module do
        nil ->
          {{source, updated}, graph}

        module ->
          name =
            case options do
              [opts] when is_list(opts) -> alias_name(kind, module, Keyword.get(opts, :as))
              [] -> alias_name(kind, module, nil)
              _ -> nil
            end

          updated = if name, do: Map.put(updated, name, module), else: updated
          {{source, updated}, add_reference(graph, source, module)}
      end
    end)
  end

  defp visit({:__aliases__, _, _} = alias_ast, {source, aliases} = scope, graph) do
    {scope, add_reference(graph, source, resolve(alias_ast, source, aliases))}
  end

  defp visit(module, {source, _aliases} = scope, graph) when is_atom(module) do
    case Atom.to_string(module) do
      "Elixir.Tightbeam." <> _ -> {scope, add_reference(graph, source, module)}
      _ -> {scope, graph}
    end
  end

  defp visit({form, _, args}, scope, graph), do: visit_children([form, args], scope, graph)
  defp visit({left, right}, scope, graph), do: visit_children([left, right], scope, graph)

  defp visit(children, scope, graph) when is_list(children),
    do: visit_children(children, scope, graph)

  defp visit(_other, scope, graph), do: {scope, graph}

  defp visit_children(children, scope, graph) do
    # Only a block shares lexical directives with the next expression.
    graph =
      Enum.reduce(children, graph, fn child, graph -> elem(visit(child, scope, graph), 1) end)

    {scope, graph}
  end

  defp alias_name(_kind, _module, {:__aliases__, _, [name]}), do: name

  defp alias_name(:alias, module, nil) do
    case Atom.to_string(module) do
      "Elixir." <> name -> name |> String.split(".") |> List.last() |> String.to_atom()
      _ -> nil
    end
  end

  defp alias_name(_kind, _module, _as), do: nil

  defp resolve({:__aliases__, _, [:"Elixir" | parts]}, _source, _aliases),
    do: Module.concat(parts)

  defp resolve({:__aliases__, _, [{:__MODULE__, _, _} | parts]}, source, _aliases)
       when not is_nil(source),
       do: Module.concat([source | parts])

  defp resolve({:__aliases__, _, [first | rest]}, _source, aliases) when is_atom(first),
    do: Module.concat([Map.get(aliases, first, first) | rest])

  defp resolve({:__MODULE__, _, _}, source, _aliases), do: source
  defp resolve(module, _source, _aliases) when is_atom(module), do: module
  defp resolve(_other, _source, _aliases), do: nil

  defp add_reference(graph, nil, _target), do: graph
  defp add_reference(graph, _source, nil), do: graph

  defp add_reference({modules, references}, source, target) do
    {modules, MapSet.put(references, {source, target})}
  end
end
