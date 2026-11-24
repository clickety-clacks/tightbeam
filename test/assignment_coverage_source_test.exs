defmodule Tightbeam.AssignmentCoverageSourceTest do
  use ExUnit.Case, async: true

  test "runtime coverage mutations have one write path each" do
    writes =
      for path <- Path.wildcard("lib/**/*.ex"),
          sql <- string_literals(path),
          kind = coverage_write(sql),
          kind != nil do
        {path, kind}
      end

    assert Enum.sort(writes) == [
             {"lib/tightbeam/assignments.ex", :assignment_close},
             {"lib/tightbeam/schema.ex", :owner_write},
             {"lib/tightbeam/work_items.ex", :owner_write}
           ]
  end

  defp string_literals(path) do
    ast = path |> File.read!() |> Code.string_to_quoted!(file: path)

    {_, strings} =
      Macro.prewalk(ast, [], fn
        node, strings when is_binary(node) -> {node, [node | strings]}
        node, strings -> {node, strings}
      end)

    strings
  end

  defp coverage_write(sql) do
    set_clause = hd(Regex.split(~r/\bWHERE\b/i, sql, parts: 2))

    cond do
      Regex.match?(~r/\bUPDATE\s+assignments\s+SET\b[^;]*?\bstate\s*=\s*'closed'/is, set_clause) ->
        :assignment_close

      Regex.match?(~r/\bUPDATE\s+work_items\s+SET\b[^;]*?\bdeliveryOwnerSessionKey\s*=/is, set_clause) ->
        :owner_write

      true ->
        nil
    end
  end
end
