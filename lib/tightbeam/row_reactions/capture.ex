defmodule Tightbeam.RowReactions.Capture do
  @moduledoc false

  alias Tightbeam.{DB, FeatureFlags, RuleFactCatalog, RowReactions, Rules}
  alias Tightbeam.RowReactions.Plan
  alias Tightbeam.DB.CaptureStage

  # TEMP schema objects live only on the one SQLite writer connection. They
  # participate in its statements and savepoints; no second durable log exists.
  # A NULL beforeState is the absent INSERT image. UPDATEs always stage a state.
  def install(db) do
    if FeatureFlags.read(:row_reaction_work_item_state_capture) do
      case DB.transaction(db, fn txn ->
             :ok = CaptureStage.install(txn)

             for {path, descriptor} <- RuleFactCatalog.capture_descriptors() do
               CaptureStage.install_update_trigger(txn, path, descriptor)
               if path == "work_item.state", do: CaptureStage.install_insert_trigger(txn, path, descriptor)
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

  @capture_kinds [
    {"work_item_state_change", "work_item.state", "update"},
    {"work_item_state_created", "work_item.state", "insert"},
    {"assignment_state_change", "assignment.state", "update"}
  ]

  def begin_in_txn(txn) do
    if CaptureStage.ready?(txn) do
      rails = Rules.reaction_rails(txn)

      subscriptions =
        for {kind, path, operation} <- @capture_kinds,
            Enum.any?(rails, &Plan.matches_event?(&1, %{"kind" => kind})),
            do: {path, operation}

      CaptureStage.begin_in_txn(txn, subscriptions)
    else
      :ok
    end
  end

  # An explicit WorkItems observation and the trigger describe one occurrence.
  # Attach the captured state to that existing identity and mark its stage row
  # so the finalizer cannot elect a second action for it.
  def project_existing_in_txn(txn, %{"workItemId" => id, "id" => event_id} = event, source) do
    if FeatureFlags.read(:row_reaction_work_item_state_capture) and
         source[:kind] == "work_item_transition" and CaptureStage.ready?(txn) do
      case CaptureStage.latest_unclaimed_update_in_txn(txn, "work_item.state", id) do
        [[seq, before_state, after_state]] ->
          if get_in(event, ["after", "state"]) != after_state or
               get_in(event, ["before", "sourceRow", "state"]) != before_state,
             do: raise("work-item capture differs from explicit transition")

          CaptureStage.associate_in_txn(txn, seq, event_id)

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

  # Called by the DB owner's composed adapter before COMMIT. An exception here
  # rolls back the source write and discards its post-commit handoffs.
  def drain_in_txn(txn, envelope) do
    if CaptureStage.ready?(txn) do
      rows = CaptureStage.rows_in_txn(txn)

      rows
      |> Enum.filter(fn [_seq, _path, _id, before, _after, source_id] ->
        is_nil(before) or is_nil(source_id)
      end)
      |> Enum.group_by(fn
        [seq, "assignment.state", id | _] -> {"assignment.state", id, seq}
        [seq, path, id, nil | _] -> {path, id, seq}
        [_seq, path, id | _] -> {path, id, :updates}
      end)
      |> Enum.sort_by(fn {_id, changes} -> hd(hd(changes)) end)
      |> Enum.each(fn {{path, id, _group}, changes} ->
        [_seq, _path, _id, before_state, _after, source_id] = hd(changes)
        [_seq, _path, _id, _before, after_state | _] = List.last(changes)

        if before_state != after_state do
          occurrence = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

          source = %{
            kind: "row_capture",
            id: occurrence,
            requestId: envelope && envelope[:request_id],
            at: System.system_time(:millisecond),
            principal: source_principal(envelope),
            canonical_filing: if(is_nil(before_state), do: source_id),
            before: if(before_state, do: %{"state" => before_state}),
            after: %{"state" => after_state}
          }

          observe_in_txn(txn, path, id, source)
        end
      end)

      CaptureStage.clear_in_txn(txn, rows)
    end

    :ok
  end

  defp observe_in_txn(txn, "work_item.state", id, source) do
    operation = if is_nil(source.before), do: "state_created", else: "state_captured"
    RowReactions.observe_work_item_in_txn(txn, id, operation, source, %{})
  end

  defp observe_in_txn(txn, "assignment.state", id, source),
    do: RowReactions.observe_assignment_state_in_txn(txn, id, source)

  defp source_principal(%{principal_kind: kind, principal_ref: ref})
       when kind in ["user", "session", "process"] and is_binary(ref) do
    case String.split(ref, ":", parts: 2) do
      [^kind, id] when id != "" -> {String.to_existing_atom(kind), id}
      _ -> {:process, "tightbeam"}
    end
  end

  defp source_principal(_), do: {:process, "tightbeam"}
end
