defmodule Tightbeam.DB.CaptureStage do
  @moduledoc false

  alias Tightbeam.DB.Txn

  @stage "capture_work_item_state"

  def table_name, do: @stage

  def ready?(txn) do
    Txn.q(txn, "SELECT 1 FROM sqlite_temp_master WHERE type='table' AND name=?1", [@stage]) == [
      [1]
    ]
  end

  # Use the same resolved flag as the managed transaction adapter.
  def assignment_update_position_in_txn(txn) do
    if Application.get_env(:tightbeam, :row_reaction_work_item_state_capture, false) and ready?(txn) do
      [[position]] =
        Txn.q(txn, "SELECT COALESCE(MAX(seq),0) FROM temp.#{@stage}")

      position
    end
  end

  # Match just the staging written by this UPDATE. The sequence is read before
  # and after the statement so another transition cannot satisfy this claim.
  def assignment_update_in_txn(_txn, nil, _id, _before, _after), do: nil

  def assignment_update_in_txn(txn, position, id, before_state, after_state) do
    case Txn.q(
           txn,
           """
           SELECT seq,rowId,beforeState,afterState FROM temp.#{@stage}
           WHERE seq>?1 AND factPath='assignment.state' AND sourceEventId IS NULL
           ORDER BY seq
           """,
           [position]
         ) do
      [[seq, ^id, ^before_state, ^after_state]] -> seq
      _ -> raise "assignment capture differs from canonical state write"
    end
  end

  def consume_assignment_update_in_txn(_txn, nil, _occurrence), do: :ok

  def consume_assignment_update_in_txn(txn, seq, occurrence) do
    Txn.q(
      txn,
      """
      UPDATE temp.#{@stage} SET sourceEventId=?2
      WHERE seq=?1 AND factPath='assignment.state' AND sourceEventId IS NULL
      """,
      [seq, occurrence]
    )

    if Txn.changes(txn) != 1, do: raise("canonical assignment stage was not consumed")
    :ok
  end
end
