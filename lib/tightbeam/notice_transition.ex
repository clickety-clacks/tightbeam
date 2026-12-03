defmodule Tightbeam.NoticeTransition do
  @moduledoc """
  Transactional writes for notice delivery. Callers own admission, attribution,
  publication and follow-through in their existing transactions. The write
  guards use stored evidence because partial records can share a progress state.
  """

  alias Tightbeam.DB.Txn

  @doc """
  Apply a delivery action using the caller's transaction. The caller can read
  `Txn.changes/1` immediately to inspect the write's existing compare-and-set.
  """
  def apply_in_txn(%Txn{} = txn, action, params) do
    Txn.q(txn, statement(action), params)
  end

  # Direct admission can stamp the same source twice. Live admission also
  # overwrites existing evidence, while upgrade backfill fills missing receipts.
  defp statement(:record_delivery),
    do: "UPDATE wakes SET deliveredTurnSeq=?2 WHERE wakeId=?1"

  defp statement(:backfill_delivery) do
    """
    UPDATE wakes SET deliveredTurnSeq=COALESCE(
      (SELECT t.seq FROM turns t WHERE t.wakeId=wakes.wakeId ORDER BY t.seq LIMIT 1),
      (SELECT t.seq FROM notice_batch_members m
        JOIN notice_batches b ON b.batchId=m.batchId
        JOIN turns t ON t.wakeId=b.deliveryWakeId
        WHERE m.sourceWakeId=wakes.wakeId AND m.state='included' ORDER BY t.seq LIMIT 1))
    WHERE rowid=?1 AND deliveredTurnSeq IS NULL
    """
  end
end
