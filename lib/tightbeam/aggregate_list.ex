defmodule Tightbeam.AggregateList do
  @moduledoc false

  # Callers supply rows already selected for the reader. Only an explicit
  # field-level failure from enrichment can omit a row.
  def project(rows, id_key, enrich) do
    {items, omissions} =
      Enum.reduce(rows, {[], []}, fn %{id: id} = row, {items, omissions} ->
        case enrich.(row) do
          {:ok, item} -> {[item | items], omissions}
          {:omit, fields} -> {items, [%{id_key => id, fields: fields} | omissions]}
        end
      end)

    {Enum.reverse(items), Enum.reverse(omissions)}
  end

  def response({items, []}, key), do: %{key => items}

  def response({items, omissions}, key),
    do: %{key => items, partial: true, omissions: omissions}
end
