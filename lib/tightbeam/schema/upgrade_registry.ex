defmodule Tightbeam.Schema.UpgradeRegistry do
  @moduledoc """
  Declares database upgrade transitions and derives the initial admission order.

  Legacy edges describe the stamp transitions that boot already performs.
  Their endpoint ranks preserve the historical admission order. An intermediate
  stamp may be reached during boot without being admitted as a starting point.
  """

  @doc false
  def admission(legacy_edges) do
    legacy_edges
    |> Enum.flat_map(fn {_id, predecessor, target, {predecessor_rank, target_rank}} ->
      [{predecessor_rank, predecessor}, {target_rank, target}]
    end)
    |> Enum.filter(fn {rank, _stamp} -> is_integer(rank) end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end
end
