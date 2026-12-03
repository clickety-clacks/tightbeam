defmodule Tightbeam.TableOwnershipCheck do
  @moduledoc false

  @owners %{"sessions" => Tightbeam.SessionStore}
  @migration_writers "test/support/table_ownership/session_migration_writers.txt"

  def migration_writers_path, do: @migration_writers
  def read_writers(text), do: text |> String.split() |> MapSet.new()

  def outside_writers(lib \\ "lib") do
    Path.wildcard(Path.join(lib, "**/*.ex"))
    |> Enum.filter(&outside_writer?(File.read!(&1)))
    |> MapSet.new()
  end

  def outside_writer?(source) do
    ast = Code.string_to_quoted!(source)

    Enum.any?(@owners, fn {table, owner} ->
      patterns = write_patterns(table)

      {_ast, {[], outside?}} =
        Macro.traverse(ast, {[], false}, &check_node(&1, &2, patterns, owner), &leave_module/2)

      outside?
    end)
  end

  def difference(actual, baseline) do
    %{new: MapSet.difference(actual, baseline), stale: MapSet.difference(baseline, actual)}
  end

  defp check_node({:defmodule, _, [name, _]} = node, {modules, found}, _, _) do
    {node, {[module_parts(name, List.first(modules)) | modules], found}}
  end

  defp check_node({:@, _, [{kind, _, _}]}, acc, _, _)
       when kind in [:moduledoc, :doc, :typedoc],
       do: {nil, acc}

  defp check_node(node, {modules, found}, patterns, owner) do
    outside? = List.first(modules) != Module.split(owner)
    {node, {modules, found or (outside? and writes_table?(sql_text(node), patterns))}}
  end

  defp leave_module({:defmodule, _, [_, _]} = node, {[_module | modules], found}),
    do: {node, {modules, found}}

  defp leave_module(node, acc), do: {node, acc}

  defp module_parts({:__aliases__, _, [Elixir | parts]}, _parent),
    do: Enum.map(parts, &Atom.to_string/1)

  defp module_parts({:__aliases__, _, parts}, parent),
    do: (parent || []) ++ Enum.map(parts, &Atom.to_string/1)

  defp module_parts(name, _parent) when is_atom(name), do: Module.split(name)
  defp module_parts(_name, _parent), do: nil

  defp writes_table?("?", _patterns), do: false

  defp writes_table?(sql, patterns) do
    # Discard quoted values while keeping SQLite's quoted identifiers.
    tokens = ~r/"(?:""|[^"])*"|`[^`]*`|\[[^\]]*\]|'(?:''|[^'])*'/

    sql =
      Regex.replace(tokens, sql, fn
        "'" <> _ -> "''"
        identifier -> identifier
      end)

    Enum.any?(patterns, &Regex.match?(&1, sql))
  end

  defp sql_text(text) when is_binary(text), do: text
  defp sql_text({:<>, _, [left, right]}), do: sql_text(left) <> sql_text(right)
  defp sql_text({:<<>>, _, pieces}), do: Enum.map_join(pieces, &sql_text/1)

  defp sql_text({sigil, _, [content, _]}) when sigil in [:sigil_s, :sigil_S],
    do: sql_text(content)

  defp sql_text(_), do: "?"

  defp write_patterns(table) do
    table = Regex.escape(table)
    identifier = ~s'(?:#{table}|"#{table}"|`#{table}`|\\[#{table}\\])'
    target = ~s'(?:[\\w`"\\[\\]]+\\s*\\.\\s*)?#{identifier}(?![\\w])'

    # Table-bound DDL is a write to the table's schema. A foreign-key
    # declaration on another table or a SELECT from this one is a read.
    verb =
      "(?:" <>
        "(?:INSERT(?:\\s+OR\\s+\\w+)?|REPLACE)\\s+INTO|" <>
        "UPDATE(?:\\s+OR\\s+\\w+)?|DELETE\\s+FROM|" <>
        "ALTER\\s+TABLE|DROP\\s+TABLE(?:\\s+IF\\s+EXISTS)?|" <>
        "CREATE\\s+TABLE(?:\\s+IF\\s+NOT\\s+EXISTS)?|" <>
        "ALTER\\s+TABLE\\s+\\S+\\s+RENAME\\s+TO|" <>
        "CREATE\\s+(?:UNIQUE\\s+)?INDEX\\b[^;]*?\\s+ON|" <>
        "CREATE\\s+TRIGGER\\b[^;]*?\\s+ON" <>
        ")"

    # The historical route-identifier rebuild copies rowids to an
    # interpolated replacement table, then swaps it into this table's name.
    [
      Regex.compile!("\\b#{verb}\\s+#{target}", "i"),
      Regex.compile!(
        "\\bINSERT\\s+INTO\\s+\\?\\s*\\([^;]*?\\)\\s*SELECT\\s+rowid\\s*,\\s*\\*\\s+FROM\\s+#{target}",
        "i"
      )
    ]
  end
end
