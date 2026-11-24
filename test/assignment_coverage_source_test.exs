defmodule Tightbeam.AssignmentCoverageSourceTest do
  use ExUnit.Case, async: true

  test "coverage writes cannot bypass their transactional entry points" do
    writes =
      for path <- Path.wildcard("lib/**/*.ex"),
          {function, sql} <- function_strings(path),
          kind = coverage_write(sql),
          kind != nil do
        {path, function, kind}
      end

    assert Enum.sort(writes) == [
             {"lib/tightbeam/assignments.ex", :apply_reopen, :assignment_state},
             {"lib/tightbeam/assignments.ex", :close_assignment_row_in_txn, :assignment_state},
             {"lib/tightbeam/schema.ex", :upgrade_work_item_delivery_owner_link, :owner_write},
             {"lib/tightbeam/work_items.ex", :write_delivery_owner_in_txn, :owner_write}
           ]
  end

  defp function_strings(path) do
    ast = path |> File.read!() |> Code.string_to_quoted!(file: path)

    {_, strings} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head, body]} = form, strings when kind in [:def, :defp] ->
          {name, _, _} = if match?({:when, _, _}, head), do: hd(elem(head, 2)), else: head

          {_, strings} =
            Macro.prewalk(body, strings, fn
              node, acc when is_binary(node) -> {node, [{name, node} | acc]}
              node, acc -> {node, acc}
            end)

          {form, strings}

        node, strings ->
          {node, strings}
      end)

    strings
  end

  defp coverage_write(sql) do
    set_clause = hd(Regex.split(~r/\bWHERE\b/i, sql, parts: 2))

    cond do
      Regex.match?(~r/\bUPDATE\s+assignments\s+SET\b[^;]*?\bstate\s*=/is, set_clause) ->
        :assignment_state

      Regex.match?(
        ~r/\bUPDATE\s+work_items\s+SET\b[^;]*?\bdeliveryOwnerSessionKey\s*=/is,
        set_clause
      ) ->
        :owner_write

      true ->
        nil
    end
  end
end
