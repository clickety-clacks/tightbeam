defmodule Tightbeam.HarnessRouteCustody do
  @moduledoc false

  alias Tightbeam.DB

  def turn_parked_in_txn?(txn, key) do
    parked_in_txn?(txn, key) or route_parked_in_txn?(txn, key)
  end

  def route_parked_in_txn?(txn, {harness, _slot, host}) do
    route_park_marker_in_txn?(txn, "#{harness}:shared@#{host}")
  end

  def route_park_marker_in_txn?(txn, adapter_key) do
    DB.Txn.q(txn, "SELECT 1 FROM sqlite_schema WHERE name='account_route_parks'") == [[1]] and
      DB.Txn.q(txn, "SELECT 1 FROM account_route_parks WHERE adapterKey=?1", [adapter_key]) != []
  end

  def parked_in_txn?(%DB.Txn{} = txn, {harness, slot, host}) do
    [[count]] =
      DB.Txn.q(txn, "SELECT COUNT(*) FROM harness_park_fences WHERE adapterKey = ?1", [
        "#{harness}:#{slot}@#{host}"
      ])

    count > 0
  end

  def route_unresolved_in_txn?(%DB.Txn{} = txn, harness, host) do
    DB.Txn.q(
      txn,
      """
      SELECT 1 FROM harness_processes
      WHERE harness=?1 AND host=?2 AND resolvedAt IS NULL
        AND state IN ('launching','running','park_requested','kill_failed')
      LIMIT 1
      """,
      [harness, host]
    ) != []
  end

  def route_settled_in_txn?(txn, harness, host) do
    adapter_key = "#{harness}:shared@#{host}"
    harness = to_string(harness)

    not route_unresolved_in_txn?(txn, harness, host) and
      not route_close_pending_in_txn?(txn, harness, host, adapter_key)
  end

  def shared_settled_in_txn?(txn, harness, host) do
    adapter_key = "#{harness}:shared@#{host}"

    DB.Txn.q(
      txn,
      """
      SELECT 1 FROM harness_processes
      WHERE adapterKey=?1 AND resolvedAt IS NULL
        AND state IN ('launching','running','park_requested','kill_failed')
      UNION ALL
      SELECT 1 FROM harness_park_fence_owners WHERE adapterKey=?1 AND closePending=1
      LIMIT 1
      """,
      [adapter_key]
    ) == []
  end

  defp route_close_pending_in_txn?(txn, harness, host, adapter_key) do
    DB.Txn.q(
      txn,
      """
      SELECT 1 FROM harness_park_fence_owners owner
      WHERE closePending=1 AND (
        owner.adapterKey=?1 OR owner.adapterKey IN (
          SELECT harness || ':' || slot || '@' || host FROM provider_accounts
          WHERE harness=?2 AND host=?3
        )
      ) LIMIT 1
      """,
      [adapter_key, harness, host]
    ) != []
  end
end
