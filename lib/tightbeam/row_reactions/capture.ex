defmodule Tightbeam.RowReactions.Capture do
  @moduledoc false

  alias Tightbeam.{DB, FeatureFlags, RuleFactCatalog, RowReactions}
  alias Tightbeam.DB.Txn

  @stage "capture_work_item_state"
  @gate "capture_work_item_state_gate"

  # TEMP schema objects live only on the one SQLite writer connection. They
  # participate in its statements and savepoints; no second durable log exists.
  # A NULL beforeState is the absent INSERT image. UPDATEs always stage a state.
  def install(db) do
    if FeatureFlags.read(:row_reaction_work_item_state_capture) do
      case DB.transaction(db, fn txn ->
             :ok =
               Txn.exec(
                 txn,
                 "CREATE TEMP TABLE IF NOT EXISTS #{@stage} (seq INTEGER PRIMARY KEY, factPath TEXT NOT NULL, rowId TEXT NOT NULL, beforeState TEXT, afterState TEXT NOT NULL, sourceEventId TEXT)"
               )

             :ok =
               Txn.exec(
                 txn,
                 "CREATE TEMP TABLE IF NOT EXISTS #{@gate} (active INTEGER PRIMARY KEY CHECK(active=1))"
               )

             for {path, descriptor} <- RuleFactCatalog.capture_descriptors() do
               install_update_trigger(txn, path, descriptor)
               if path == "work_item.state", do: install_work_item_insert_trigger(txn, descriptor)
             end

             :ok
           end) do
        {:ok, :ok} -> :ok
        {:error, error} -> raise error
      end
    else
      :ok
    end
  end

  defp install_update_trigger(txn, path, descriptor) do
    :ok =
      Txn.exec(
        txn,
        """
        CREATE TEMP TRIGGER IF NOT EXISTS capture_#{descriptor.table}_#{descriptor.after}_update
        AFTER UPDATE OF #{descriptor.after} ON main.#{descriptor.table}
        WHEN OLD.#{descriptor.before} IS NOT NEW.#{descriptor.after}
          AND EXISTS(SELECT 1 FROM #{@gate})
        BEGIN
          INSERT INTO #{@stage}(factPath,rowId,beforeState,afterState)
          VALUES('#{path}',NEW.#{hd(descriptor.key_parts)},OLD.#{descriptor.before},NEW.#{descriptor.after});
        END
        """
      )
  end

  defp install_work_item_insert_trigger(txn, descriptor) do
    :ok =
      Txn.exec(
        txn,
        """
        CREATE TEMP TRIGGER IF NOT EXISTS capture_work_item_state_insert
        AFTER INSERT ON main.#{descriptor.table}
        WHEN EXISTS(SELECT 1 FROM #{@gate})
        BEGIN
          INSERT INTO #{@stage}(factPath,rowId,afterState)
          VALUES('work_item.state',NEW.#{hd(descriptor.key_parts)},NEW.#{descriptor.after});
        END
        """
      )
  end

  # The marker is inserted only after a managed BEGIN and removed before its
  # COMMIT. Autocommit DB.query/execute and reference-fence commits cannot leave
  # a TEMP row for a later transaction to misattribute or combine.
  def begin_in_txn(txn) do
    if stage_ready?(txn), do: :ok = Txn.exec(txn, "INSERT INTO temp.#{@gate}(active) VALUES(1)")
    :ok
  end

  # An explicit WorkItems observation and the trigger describe one occurrence.
  # Attach the captured state to that existing identity and mark its stage row
  # so the finalizer cannot elect a second action for it.
  def project_existing_in_txn(txn, %{"workItemId" => id, "id" => event_id} = event, source) do
    if FeatureFlags.read(:row_reaction_work_item_state_capture) and
         source[:kind] == "work_item_transition" and stage_ready?(txn) do
      case Txn.q(
             txn,
             "SELECT seq,beforeState,afterState FROM temp.#{@stage} WHERE factPath='work_item.state' AND rowId=?1 AND beforeState IS NOT NULL AND sourceEventId IS NULL ORDER BY seq DESC LIMIT 1",
             [id]
           ) do
        [[seq, before_state, after_state]] ->
          if get_in(event, ["after", "state"]) != after_state or
               get_in(event, ["before", "sourceRow", "state"]) != before_state,
             do: raise("work-item capture differs from explicit transition")

          Txn.q(txn, "UPDATE temp.#{@stage} SET sourceEventId=?2 WHERE seq=?1", [seq, event_id])

          event
          |> put_in(["before", "sourceRow", "state"], before_state)
          |> put_in(["sourceAfter", "state"], after_state)

        [] ->
          event
      end
    else
      event
    end
  end

  def assignment_update_position_in_txn(txn) do
    if FeatureFlags.read(:row_reaction_work_item_state_capture) and stage_ready?(txn) do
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

  # Called by the DB owner's composed adapter before COMMIT. An exception here
  # rolls back the source write and discards its post-commit handoffs.
  def drain_in_txn(txn, envelope) do
    if stage_ready?(txn) do
      rows =
        Txn.q(
          txn,
          "SELECT seq,factPath,rowId,beforeState,afterState,sourceEventId FROM temp.#{@stage} ORDER BY seq"
        )

      rows
      |> Enum.filter(fn [_seq, _path, _id, _before, _after, source_id] -> is_nil(source_id) end)
      |> Enum.group_by(fn
        [seq, "assignment.state", id | _] -> {"assignment.state", id, seq}
        [seq, path, id, nil | _] -> {path, id, seq}
        [_seq, path, id | _] -> {path, id, :updates}
      end)
      |> Enum.sort_by(fn {_id, changes} -> hd(hd(changes)) end)
      |> Enum.each(fn {{path, id, _group}, changes} ->
        [_seq, _path, _id, before_state | _] = hd(changes)
        [_seq, _path, _id, _before, after_state | _] = List.last(changes)

        if before_state != after_state do
          occurrence = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

          source = %{
            kind: "row_capture",
            id: occurrence,
            requestId: envelope && envelope[:request_id],
            at: System.system_time(:millisecond),
            principal: source_principal(envelope),
            before: if(before_state, do: %{"state" => before_state}),
            after: %{"state" => after_state}
          }

          observe_in_txn(txn, path, id, source)
        end
      end)

      if rows != [], do: :ok = Txn.exec(txn, "DELETE FROM temp.#{@stage}")
      :ok = Txn.exec(txn, "DELETE FROM temp.#{@gate}")
    end

    :ok
  end

  defp observe_in_txn(txn, "work_item.state", id, source) do
    operation = if is_nil(source.before), do: "state_created", else: "state_captured"
    RowReactions.observe_work_item_in_txn(txn, id, operation, source, %{})
  end

  defp observe_in_txn(txn, "assignment.state", id, source),
    do: RowReactions.observe_assignment_state_in_txn(txn, id, source)

  defp stage_ready?(txn) do
    Txn.q(txn, "SELECT 1 FROM sqlite_temp_master WHERE type='table' AND name=?1", [@stage]) == [
      [1]
    ]
  end

  defp source_principal(%{principal_kind: kind, principal_ref: ref})
       when kind in ["user", "session", "process"] and is_binary(ref) do
    case String.split(ref, ":", parts: 2) do
      [^kind, id] when id != "" -> {String.to_existing_atom(kind), id}
      _ -> {:process, "tightbeam"}
    end
  end

  defp source_principal(_), do: {:process, "tightbeam"}
end
