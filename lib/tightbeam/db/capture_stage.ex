defmodule Tightbeam.DB.CaptureStage do
  @moduledoc false

  alias Tightbeam.DB.Txn

  @stage "capture_work_item_state"
  @gate "capture_work_item_state_gate"

  def install(txn) do
    :ok =
      Txn.exec(
        txn,
        "CREATE TEMP TABLE IF NOT EXISTS #{@stage} (seq INTEGER PRIMARY KEY, factPath TEXT NOT NULL, rowId TEXT NOT NULL, beforeState TEXT, afterState TEXT NOT NULL, sourceEventId TEXT)"
      )

    :ok =
      Txn.exec(
        txn,
        "CREATE TEMP TABLE IF NOT EXISTS #{@gate} (factPath TEXT NOT NULL, operation TEXT NOT NULL, PRIMARY KEY(factPath,operation))"
      )

    :ok
  end

  def install_update_trigger(txn, path, descriptor) do
    :ok =
      Txn.exec(
        txn,
        """
        CREATE TEMP TRIGGER IF NOT EXISTS capture_#{descriptor.table}_#{descriptor.after}_update
        AFTER UPDATE OF #{descriptor.after} ON main.#{descriptor.table}
        WHEN OLD.#{descriptor.before} IS NOT NEW.#{descriptor.after}
          AND EXISTS(SELECT 1 FROM #{@gate} WHERE factPath='#{path}' AND operation='update')
        BEGIN
          INSERT INTO #{@stage}(factPath,rowId,beforeState,afterState)
          VALUES('#{path}',NEW.#{hd(descriptor.key_parts)},OLD.#{descriptor.before},NEW.#{descriptor.after});
        END
        """
      )
  end

  def install_insert_trigger(txn, path, descriptor) do
    :ok =
      Txn.exec(
        txn,
        """
        CREATE TEMP TRIGGER IF NOT EXISTS capture_#{descriptor.table}_#{descriptor.after}_insert
        AFTER INSERT ON main.#{descriptor.table}
        WHEN EXISTS(SELECT 1 FROM #{@gate} WHERE factPath='#{path}' AND operation='insert')
        BEGIN
          INSERT INTO #{@stage}(factPath,rowId,afterState)
          VALUES('#{path}',NEW.#{hd(descriptor.key_parts)},NEW.#{descriptor.after});
        END
        """
      )
  end

  # The marker is inserted only after a managed BEGIN and removed before its
  # COMMIT. Autocommit DB.query/execute and reference-fence commits cannot leave
  # a TEMP row for a later transaction to misattribute or combine.
  def begin_in_txn(txn, subscriptions) do
    Enum.each(subscriptions, fn {path, operation} ->
      Txn.q(txn, "INSERT INTO temp.#{@gate}(factPath,operation) VALUES(?1,?2)", [path, operation])
    end)

    :ok
  end

  def ready?(txn) do
    Txn.q(txn, "SELECT 1 FROM sqlite_temp_master WHERE type='table' AND name=?1", [@stage]) == [
      [1]
    ]
  end

  # Use the same resolved flag as the managed transaction adapter.
  def position_in_txn(txn, path, operation) do
    if Application.get_env(:tightbeam, :row_reaction_work_item_state_capture, false) and
         ready?(txn) and
         Txn.q(txn, "SELECT 1 FROM temp.#{@gate} WHERE factPath=?1 AND operation=?2", [
           path,
           operation
         ]) == [[1]] do
      [[position]] = Txn.q(txn, "SELECT COALESCE(MAX(seq),0) FROM temp.#{@stage}")
      position
    end
  end

  # The catalog path identifies the table and field; id is the row key.
  # Match just the staging written by this UPDATE. The sequence is read before
  # and after the statement so another transition cannot satisfy this claim.
  def match_update_in_txn(_txn, _path, nil, _id, _before, _after), do: nil

  def match_update_in_txn(txn, path, position, id, before_state, after_state) do
    case Txn.q(
           txn,
           """
           SELECT seq,rowId,beforeState,afterState FROM temp.#{@stage}
           WHERE seq>?1 AND factPath=?2 AND sourceEventId IS NULL
           ORDER BY seq
           """,
           [position, path]
         ) do
      [[seq, ^id, ^before_state, ^after_state]] -> seq
      _ -> raise "capture for #{path} differs from canonical state write"
    end
  end

  def consume_in_txn(_txn, _path, nil, _occurrence), do: :ok

  def consume_in_txn(txn, path, seq, occurrence) do
    Txn.q(
      txn,
      """
      UPDATE temp.#{@stage} SET sourceEventId=?2
      WHERE seq=?1 AND factPath=?3 AND sourceEventId IS NULL
      """,
      [seq, occurrence, path]
    )

    if Txn.changes(txn) != 1, do: raise("canonical #{path} stage was not consumed")
    :ok
  end

  def latest_unclaimed_update_in_txn(txn, path, id) do
    Txn.q(
      txn,
      "SELECT seq,beforeState,afterState FROM temp.#{@stage} WHERE factPath=?1 AND rowId=?2 AND beforeState IS NOT NULL AND sourceEventId IS NULL ORDER BY seq DESC LIMIT 1",
      [path, id]
    )
  end

  def associate_in_txn(txn, seq, occurrence) do
    Txn.q(txn, "UPDATE temp.#{@stage} SET sourceEventId=?2 WHERE seq=?1", [seq, occurrence])
  end

  def rows_in_txn(txn) do
    Txn.q(
      txn,
      "SELECT seq,factPath,rowId,beforeState,afterState,sourceEventId FROM temp.#{@stage} ORDER BY seq"
    )
  end

  def clear_in_txn(txn, rows) do
    if rows != [], do: :ok = Txn.exec(txn, "DELETE FROM temp.#{@stage}")
    :ok = Txn.exec(txn, "DELETE FROM temp.#{@gate}")
  end
end
