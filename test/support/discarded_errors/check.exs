defmodule Tightbeam.DiscardedErrorCheck do
  @moduledoc false

  @root Path.expand("../../..", __DIR__)

  # The list may only shrink. Compare entry counts, not keys: keys carry the
  # file, function and (for Rust) source line, so moving or renaming a listed
  # site changes its key without adding a discard.
  def grew?(base_count, count), do: count > base_count

  def sites do
    elixir =
      @root
      |> Path.join("lib/**/*.{ex,exs}")
      |> Path.wildcard(match_dot: false)
      |> Enum.flat_map(&elixir_sites/1)

    rust =
      @root
      |> Path.join("cli/src/**/*.rs")
      |> Path.wildcard(match_dot: false)
      |> Enum.flat_map(&rust_sites/1)

    (elixir ++ rust)
    |> Enum.frequencies()
    |> Enum.flat_map(fn {site, count} ->
      for occurrence <- 1..count, do: "#{site} ##{occurrence}"
    end)
    |> MapSet.new()
  end

  defp elixir_sites(file) do
    path = Path.relative_to(file, @root)
    ast = Code.string_to_quoted!(File.read!(file), file: path)

    {_, sites} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head, clauses]} = definition, sites
        when kind in [:def, :defp, :defmacro, :defmacrop] and is_list(clauses) ->
          name = function_name(head)

          {_, found} =
            Macro.prewalk(clauses, [], fn
              {section, branches} = node, found
              when section in [:rescue, :catch] and is_list(branches) ->
                {node, exception_sites(section, branches, found)}

              {:->, _, [[pattern], _body]} = node, found ->
                if ignored_error_pattern?(pattern),
                  do: {node, [site("error tuple", pattern) | found]},
                  else: {node, found}

              node, found ->
                {node, found}
            end)

          # Pinned one-off: refusal_diagnostic/2's catch-all clause returns nil
          # and drops the wrapper's stderr. A nil-returning clause is not one of
          # the mechanical patterns above, so this reviewed site is named here
          # to keep it on the list.
          found =
            if path == "lib/tightbeam/rail_script.ex" and name == "refusal_diagnostic/2" and
                 Keyword.fetch(clauses, :do) == {:ok, nil} do
              ["ignored wrapper stderr" | found]
            else
              found
            end

          {definition, Enum.map(found, &"#{path} #{name} #{&1}") ++ sites}

        node, sites ->
          {node, sites}
      end)

    sites
  end

  defp function_name({:when, _, [head | _]}), do: function_name(head)

  defp function_name({name, _, args}) do
    name = if is_atom(name), do: Atom.to_string(name), else: Macro.to_string(name)
    "#{name}/#{length(args || [])}"
  end

  defp exception_sites(section, branches, found) do
    Enum.reduce(branches, found, fn
      {:->, _, [patterns, body]}, acc ->
        if drops_exception?(section, patterns, body),
          do: [site(Atom.to_string(section), patterns) | acc],
          else: acc

      _, acc ->
        acc
    end)
  end

  defp drops_exception?(:rescue, [pattern], body) do
    case pattern do
      {:in, _, [binding, _type]} -> ignored_binding?(binding, body)
      {:__aliases__, _, _} -> true
      binding -> ignored_binding?(binding, body)
    end
  end

  defp drops_exception?(:catch, patterns, body) do
    case List.last(patterns) do
      {:when, _, guarded} -> ignored_binding?(Enum.at(guarded, -2), body)
      pattern -> ignored_binding?(pattern, body)
    end
  end

  defp drops_exception?(_, _, _), do: false

  defp ignored_binding?({name, _, context}, body)
       when is_atom(name) and is_atom(context) do
    {_, used?} =
      Macro.prewalk(body, false, fn
        {^name, _, ^context} = variable, _ -> {variable, true}
        node, used? -> {node, used?}
      end)

    not used?
  end

  defp ignored_binding?(_, _), do: false

  defp ignored_error_pattern?({:when, _, [pattern | _]}), do: ignored_error_pattern?(pattern)

  defp ignored_error_pattern?({:error, {name, _, context}})
       when is_atom(name) and is_atom(context),
       do: String.starts_with?(Atom.to_string(name), "_")

  defp ignored_error_pattern?(_), do: false

  defp site(kind, pattern), do: "#{kind} #{Macro.to_string(pattern)}"

  defp rust_sites(file) do
    path = Path.relative_to(file, @root)

    # These forms explicitly drop a Result error. Broad defaults and ignored
    # bindings remain in the manual inventory because they also accept Options
    # or ordinary values.
    {_, _, sites} =
      file
      |> File.stream!()
      |> Enum.reduce({"<module>", "", []}, fn line, {function, previous, sites} ->
        line =
          line
          |> String.replace(~r/"(?:\\.|[^"\\])*"/, ~s(""))
          |> String.trim()

        function =
          case Regex.run(~r/^(?:(?:pub(?:\([^)]*\))?|unsafe|async|const)\s+)*fn\s+(\w+)/, line) do
            [_, name] -> name
            nil -> function
          end

        matches =
          if line == "" or String.starts_with?(line, ["//", "*"]) do
            []
          else
            Regex.scan(
              ~r/Err\(\s*_\w*\s*\)\s*=>|\.ok\s*\(\s*\)|\.map_err\s*\(\s*\|\s*_\s*\|/,
              line
            )
          end

        context = if String.starts_with?(line, "."), do: previous <> line, else: line
        context = String.replace(context, ~r/\s+/, " ")
        found = Enum.map(matches, fn [match] -> "#{path} #{function} #{match} in #{context}" end)
        {function, if(line == "", do: previous, else: line), found ++ sites}
      end)

    sites
  end
end
