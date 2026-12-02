defmodule Tightbeam.NoticeProgress do
  @moduledoc false

  alias Tightbeam.DB.Txn

  @doc "Read how far a notice has progressed from the recorded delivery evidence."
  @spec read_in_txn(Txn.t(), String.t()) ::
          :pending | :staged | :sealed | :delivered | :cancelled | nil
  def read_in_txn(%Txn{} = txn, wake_id) do
    case Txn.q(txn, "SELECT #{progress_sql("wakes")} FROM wakes WHERE wakeId=?1", [wake_id]) do
      [["pending"]] -> :pending
      [["staged"]] -> :staged
      [["sealed"]] -> :sealed
      [["delivered"]] -> :delivered
      [["cancelled"]] -> :cancelled
      [] -> nil
    end
  end

  # These expressions read progress in the caller's existing database snapshot.
  # A fired wake without a receipt may have been staged or failed. Only receipt
  # evidence or a recorded batch outcome proves delivery in the progress view.
  defp progress_sql(wake) do
    """
    CASE
      WHEN #{wake}.state='canceled' THEN 'cancelled'
      WHEN #{sql(wake, :has_receipt)} THEN 'delivered'
      ELSE CASE (
        SELECT MIN(CASE
          WHEN b.state='delivered' OR #{sql("carrier", :has_receipt)} THEN 1
          WHEN b.state IN ('sealed','delivery_pending','delivery_failed') THEN 2
          WHEN b.state='open' THEN 3
        END)
        FROM notice_batches b
        LEFT JOIN wakes carrier ON carrier.wakeId=b.deliveryWakeId
        WHERE b.batchId IN (
          SELECT m.batchId FROM notice_batch_members m
          WHERE m.sourceWakeId=#{wake}.wakeId AND m.state='included'
          UNION ALL
          SELECT own.batchId FROM notice_batches own WHERE own.deliveryWakeId=#{wake}.wakeId
        )
      )
        WHEN 1 THEN 'delivered'
        WHEN 2 THEN 'sealed'
        WHEN 3 THEN 'staged'
        ELSE CASE
          WHEN #{wake}.firedAt IS NOT NULL OR #{wake}.state='fired'
            OR #{sql("#{wake}.wakeId", :live_membership)} THEN 'staged'
          ELSE 'pending'
        END
      END
    END
    """
  end

  # Rumination historically treats fired as delivered even without a turn,
  # and counts live membership as staged without looking at turn receipts.
  def sql(wake, :rumination) do
    """
    CASE
      WHEN #{wake}.state='fired' THEN 'delivered'
      WHEN #{wake}.state='pending'
        AND (#{wake}.firedAt IS NOT NULL OR #{sql("#{wake}.wakeId", :live_membership)})
        THEN 'staged'
      WHEN #{wake}.state='pending' THEN 'pending'
      ELSE 'cancelled'
    END
    """
  end

  def sql(source_id, :live_membership) do
    """
    EXISTS (
      SELECT 1 FROM notice_batch_members m
      JOIN notice_batches b ON b.batchId=m.batchId
      WHERE m.sourceWakeId=#{source_id} AND m.state IN ('active','included')
        AND b.state IN ('open','sealed','delivery_pending')
    )
    """
  end

  # Reconciliation accepts the recorded sequence; recovery needs the joined
  # turn too so it can match the recipient before acknowledging the source.
  def sql(wake, :has_receipt), do: "#{wake}.deliveredTurnSeq IS NOT NULL"

  def sql(wake, :receipt_recipient) do
    "(SELECT t.sessionKey FROM turns t WHERE t.seq=#{wake}.deliveredTurnSeq)"
  end
end
