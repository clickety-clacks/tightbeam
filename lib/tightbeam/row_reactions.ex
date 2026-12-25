defmodule Tightbeam.RowReactions do
  @moduledoc false
  alias Tightbeam.{DB, Rules}
  alias Tightbeam.DB.{CaptureStage, Txn}
  alias Tightbeam.HarnessHealth.RecoverySchedule
  alias Tightbeam.HarnessHealth.RecoveryScheduler
  alias Tightbeam.RowReactions.{Assign, Cutover, Notice, Plan, Snapshot, Store}
  require Logger

  @captured_kinds ~w(work_item_state_change work_item_state_created work_item_modified assignment_state_change work_item_current_state assignment_current_state)
  def captured_kind?(kind), do: kind in @captured_kinds

  defmodule CapturedAssignmentStartInvalid do
    defexception [
      :assignment_id,
      :selected_turn_seq,
      :historical_source_seq,
      :reason,
      message: "inconsistent captured assignment start"
    ]
  end

  defdelegate work_item_delivery_context(txn, wake_id, item_id),
    to: Tightbeam.RowReactions.WorkItemFollowthrough,
    as: :delivery_context

  defdelegate work_item_terminal_in_txn(txn, seq, terminal, work_outcome),
    to: Tightbeam.RowReactions.WorkItemFollowthrough,
    as: :terminal_in_txn

  def observe_work_item_edit_in_txn(txn, item_id, source, changed_fields) do
    if Enum.any?(
         Rules.reaction_rails(txn),
         &Plan.matches_event?(&1, %{"kind" => "work_item_modified"})
       ) do
      observe_work_item_in_txn(
        txn,
        item_id,
        "modified",
        Map.put(source, :changed_fields, Enum.map(changed_fields, &Atom.to_string/1)),
        %{}
      )
    end

    :ok
  end

  def observe_work_item_in_txn(txn, id, operation, source, before, transition \\ nil) do
    Cutover.adopt(txn)

    kind =
      case {source.kind, operation} do
        {"row_capture", "state_created"} -> "work_item_state_created"
        {"row_capture", _} -> "work_item_state_change"
        {_, "modified"} -> "work_item_modified"
        _ -> "work_item_observation"
      end

    after_row =
      Snapshot.current(txn, %{"kind" => kind, "workItemId" => id}, %{})[
        "work_item"
      ]

    if after_row do
      event = %{
        "id" => "work-item:#{id}:#{operation}:#{source.kind}:#{source[:generation] || source.id}",
        "org" => after_row["ownerUserId"],
        "kind" => kind,
        "workItemId" => id,
        "operation" => operation,
        "at" => source[:at] || after_row["createdAt"],
        "generation" => source[:generation] || source.id,
        "source" => stringify(Map.take(source, [:kind, :id, :requestId])),
        "principal" => observation_principal(source[:principal]),
        "before" =>
          Map.merge(before || %{}, %{
            "workItem" => source[:work_item_before],
            "sourceRow" => source[:before]
          }),
        "after" => after_row,
        "sourceAfter" => source[:after],
        "coverage" =>
          stringify(
            source
            |> Map.put_new(:old_session, get_in(source, [:after, "holderKey"]))
            |> Map.take([:receiver, :old_session, :retiring_session, :actor])
          ),
        "transition" => if(transition, do: JSON.decode!(JSON.encode!(transition)))
      }

      # Expressions and durable replay must see the same nested key types.
      event = event |> JSON.encode!() |> JSON.decode!()

      event =
        case source do
          %{changed_fields: fields} ->
            Map.put(event, "changedFields", fields)

          %{canonical_filing: occurrence} when is_binary(occurrence) ->
            Map.put(event, "canonicalFiling", occurrence)

          _ ->
            event
        end

      event = Tightbeam.RowReactions.Capture.project_existing_in_txn(txn, event, source)

      # A repeated observation reads its captured event, rather than inventing
      # another occurrence or changing the occurrence timestamp.
      event =
        case Store.event(txn, event["org"], event["id"]) do
          {stored, _} -> stored
          nil -> event
        end

      admit(txn, event)
    else
      []
    end
  end

  def observe_assignment_state_in_txn(txn, id, source) do
    context = Snapshot.assignment_context(txn, id)

    if context.assignment do
      Cutover.adopt(txn)

      event = %{
        "id" => "assignment:#{id}:state_captured:row_capture:#{source.id}",
        "org" => context.owner_user_id,
        "kind" => "assignment_state_change",
        "assignmentId" => id,
        "operation" => "state_captured",
        "at" => source.at,
        "generation" => source.id,
        "source" => stringify(Map.take(source, [:kind, :id, :requestId])),
        "principal" => observation_principal(source.principal),
        "before" => %{"sourceRow" => source.before},
        "after" => %{"assignment" => context.assignment},
        "sourceAfter" => source.after
      }

      admit(txn, event)
    else
      []
    end
  end

  defp observation_principal({kind, id}) when kind in [:user, :session, :process],
    do: %{"kind" => Atom.to_string(kind), "id" => id}

  defp observation_principal({:remedy, %{statute: statute, action: action, owner: owner}}),
    do: %{"kind" => "remedy", "id" => statute, "action" => action, "ownerUserId" => owner}

  defp observation_principal(nil), do: nil

  def harness_health_hold_in_txn(
        txn,
        incident_id,
        transition,
        at,
        before \\ nil,
        cycle_release \\ false
      )
      when transition in ["opened", "resolved"] do
    Cutover.adopt(txn)
    after_snapshot = Snapshot.harness_health_hold(txn, incident_id)

    event = %{
      "id" => "harness-health-hold:#{incident_id}:#{transition}",
      # Harness-health incidents may have no session owner. They are still
      # global product events; the system namespace keeps them distinct from
      # any user's assignment and wake reactions.
      "org" => after_snapshot["ownerUserId"] || "system",
      "kind" => "harness_health_hold",
      "at" => at,
      "generation" => incident_id <> ":" <> transition,
      "source" => %{"kind" => "harness_health_incident", "id" => incident_id},
      "transition" => transition,
      "resolutionCorrelation" => after_snapshot["resolutionCorrelation"],
      "cycleRelease" => transition == "resolved" and cycle_release == true,
      "principal" => %{"kind" => "process", "id" => "tightbeam"},
      "before" => before,
      "after" => after_snapshot
    }

    admit(txn, event)
    RecoverySchedule.reconcile_hold_in_txn(txn, after_snapshot, event["id"], at)

    if transition == "resolved" do
      reason =
        cond do
          event["cycleRelease"] -> "recovery_check_passed"
          after_snapshot["failureClass"] == "other" -> "recovery_condition_met"
          true -> "turn_succeeded"
        end

      Tightbeam.RowReactions.CapacityEvents.harness_incident_recovered_in_txn(
        txn,
        incident_id,
        reason,
        at
      )
    end

    :ok
  end

  @doc false
  def remember_harness_health_recovery_check_in_txn(txn, check) do
    Cutover.adopt(txn)

    event = %{
      "id" => check.event_id,
      "org" => check.org,
      "kind" => "harness_health_recovery_check",
      "at" => check.finished_at,
      "generation" => check.cycle_id,
      "source" => %{"kind" => "harness_health_recovery_check", "id" => check.event_id},
      "holdId" => check.hold_id,
      "cycleId" => check.cycle_id,
      "route" => check.route,
      "startedAt" => check.started_at,
      "finishedAt" => check.finished_at,
      "outcome" => check.outcome,
      "errorExcerpt" => check.error_excerpt,
      "principal" => %{"kind" => "process", "id" => "tightbeam"},
      "before" => nil,
      "after" => nil
    }

    facts = Snapshot.current(txn, event, %{})
    Store.remember(txn, event, facts)
    :ok
  end

  def terminal_in_txn(txn, terminal, before, stage \\ nil) do
    Cutover.adopt(txn)
    id = "assignment:" <> terminal.source_kind <> ":" <> terminal.source_token

    event = %{
      "id" => id,
      "org" => terminal.owner_user_id,
      "kind" => "assignment",
      "at" => terminal.terminal_at,
      "generation" => terminal.source_token,
      "source" => %{"kind" => terminal.source_kind, "id" => terminal.source_token},
      "terminal" => stringify(terminal),
      "before" => before,
      "after" => Snapshot.assignment(txn, terminal.assignment_id)
    }

    event = Map.put(event, "principal", principal(event["after"]))

    actions =
      cond do
        is_map(before) and before["state"] == "open" ->
          actions = admit(txn, event)

          if stage do
            %{"state" => "closed"} = event["after"]
            CaptureStage.consume_in_txn(txn, "assignment.state", stage, id)
          end

          actions

        true ->
          if stage, do: raise("canonical assignment close occurrence was not retained")

          # Read-only replay may refer to an adopted occurrence whose ledger
          # key predates this event adapter. It must never admit a new action.
          Txn.q(
            txn,
            """
            SELECT eventId FROM row_reaction_events
            WHERE org=?1 AND json_extract(event,'$.kind')='assignment'
              AND json_extract(event,'$.source.kind')=?2 AND json_extract(event,'$.source.id')=?3
            """,
            [event["org"], terminal.source_kind, terminal.source_token]
          )
          |> Enum.flat_map(fn [id] -> Store.actions(txn, event["org"], id) end)
      end

    case Enum.find(actions, &get_in(&1, ["result", "wake_id"])) do
      nil ->
        {:ok, nil}

      action ->
        {recorded, _} = Store.event(txn, event["org"], action["plan"]["source_event_id"])

        if recorded["terminal"] == event["terminal"] do
          Notice.replay_in_txn(txn, action)
        else
          {:error,
           %{
             code: "terminal_notification_conflict",
             message: "terminal source differs from its captured occurrence"
           }}
        end
    end
  end

  # Delivery is the committed source-to-turn relation, including members of a
  # batch. A fired timestamp, queued batch, or failed delivery is not a receipt.
  def delivered_in_txn(txn, wake_id) do
    Cutover.adopt(txn)

    case delivery_event(txn, wake_id) do
      nil -> :ok
      event -> admit(txn, event)
    end

    :ok
  end

  def attest_in_txn(txn, attest, principal) do
    Cutover.adopt(txn)
    event = attest_event(txn, attest, principal)
    admit(txn, event)
    :ok
  end

  @doc false
  def attest_event(txn, attest, principal, owner_user_id_override \\ nil) do
    attest = stringify(attest)
    assignment_id = attest["assignmentId"]
    context = Snapshot.assignment_context(txn, assignment_id)
    assignment = context.assignment
    owner_user_id = owner_user_id_override || context.owner_user_id

    unless is_binary(owner_user_id),
      do: raise(ArgumentError, "attest source has no owning user")

    late_request_id = receipt_request_id(attest)

    event = %{
      "id" => "attest:" <> attest["id"],
      "org" => owner_user_id,
      "kind" => "assignment_attest",
      "at" => attest["ts"],
      "generation" => attest["id"],
      "principal" => attest_principal(attest, principal),
      "source" => %{"kind" => "attest", "id" => attest["id"]},
      "before" => %{"attest" => nil, "assignment" => assignment},
      "after" => %{
        "attest" => attest,
        "assignment" => assignment,
        "inserted" => true,
        "lateRequestId" => late_request_id
      }
    }

    event
  end

  # The occurrence is assignment-wide, including an election with no actions.
  # Check its immutable source rather than rebuilding it from current custody.
  defp captured_assignment_start?(txn, assignment_id, selected_turn_seq) do
    assignment = Snapshot.assignment(txn, assignment_id)
    org = assignment_owner!(txn, assignment)
    id = "assignment-start:" <> assignment_id

    # The database read remains outside interpretation: writer failures are not
    # selected-claim refusals. Only one successfully read capture is decoded here.
    case Txn.q(txn, "SELECT event,facts FROM row_reaction_events WHERE org=?1 AND eventId=?2", [
           org,
           id
         ]) do
      [] ->
        false

      [[encoded_event, encoded_facts]] ->
        {event, turn, seq} =
          decode_assignment_start_capture!(
            encoded_event,
            encoded_facts,
            assignment_id,
            selected_turn_seq
          )

        delivery =
          if is_map(turn),
            do: %{
              "wakeId" => turn["wakeId"],
              "assignmentId" => assignment_id,
              "sessionKey" => turn["sessionKey"],
              "deliveredTurnSeq" => seq
            }

        valid =
          is_map(turn) and is_integer(seq) and
            event["id"] == id and event["org"] == org and event["kind"] == "assignment_start" and
            event["generation"] == seq and event["source"]["kind"] == "turn" and
            event["at"] == turn["startedAt"] and turn["seq"] == seq and
            turn["assignmentId"] == assignment_id and turn["status"] == "running" and
            event["principal"] == %{"kind" => "process", "id" => "tightbeam"} and
            event["before"] == %{
              "status" => "queued",
              "turn" => turn |> Map.delete("startedAt") |> Map.put("status", "queued"),
              "delivery" => delivery
            } and
            get_in(event, ["after", "status"]) == "running" and
            get_in(event, ["after", "delivery"]) == delivery and
            get_in(event, ["after", "assignment", "id"]) == assignment_id and
            get_in(event, ["after", "assignment", "holderKey"]) == turn["sessionKey"] and
            Txn.q(
              txn,
              "SELECT sessionKey,createdAt,startedAt,assignmentId,wakeId FROM turns WHERE seq=?1",
              [seq]
            ) ==
              [
                [
                  turn["sessionKey"],
                  turn["createdAt"],
                  turn["startedAt"],
                  assignment_id,
                  turn["wakeId"]
                ]
              ]

        unless valid do
          raise CapturedAssignmentStartInvalid,
            assignment_id: assignment_id,
            selected_turn_seq: selected_turn_seq,
            historical_source_seq: seq,
            reason: :captured_start_invariant
        end

        true
    end
  end

  @doc false
  def decode_assignment_start_capture!(
        encoded_event,
        encoded_facts,
        assignment_id,
        selected_turn_seq
      ) do
    decoded_event = decode_capture_json(encoded_event)
    decoded_facts = decode_capture_json(encoded_facts)

    case {decoded_event, decoded_facts} do
      {{:ok, %{"source" => source, "after" => after_state} = event}, {:ok, _facts}}
      when is_map(source) and is_map(after_state) ->
        case after_state do
          %{"turn" => turn, "assignment" => assignment}
          when is_map(turn) and is_map(assignment) ->
            {event, turn, source["id"]}

          _ ->
            reject_capture_shape!(assignment_id, selected_turn_seq, source["id"])
        end

      _ ->
        reject_capture_shape!(assignment_id, selected_turn_seq, nil)
    end
  end

  defp decode_capture_json(value) when is_binary(value), do: JSON.decode(value)
  defp decode_capture_json(_value), do: {:error, :not_json_text}

  defp reject_capture_shape!(assignment_id, selected_turn_seq, historical_seq) do
    raise CapturedAssignmentStartInvalid,
      assignment_id: assignment_id,
      selected_turn_seq: selected_turn_seq,
      historical_source_seq: if(is_integer(historical_seq), do: historical_seq),
      reason: :captured_start_interpretation
  end

  # Old turns can mention an assignment without having held it. Reconstruct
  # holder custody at their start rather than counting every reference. A tied
  # timestamp cannot prove which side of a transfer a legacy start occurred on;
  # keep that case non-retrospective instead of manufacturing a new election.
  defp historical_holder_start(txn, assignment_id, holder, session, started_at) do
    moves =
      Txn.q(
        txn,
        """
        SELECT e.ts,json_extract(e.detail,'$.fromSessionKey'),
               json_extract(e.detail,'$.toSessionKey'),
               json_extract(b.value,'$.holderKey'),json_extract(a.value,'$.holderKey')
        FROM lifecycle_events e,
             json_each(e.detail,'$.before.assignments') b,
             json_each(e.detail,'$.after.assignments') a
        WHERE e.kind='session_custody_transferred' AND e.ts>=?1
          AND json_extract(b.value,'$.id')=?2 AND json_extract(a.value,'$.id')=?2
          AND json_extract(b.value,'$.holderKey')!=json_extract(a.value,'$.holderKey')
        ORDER BY e.id DESC
        """,
        [started_at, assignment_id]
      )

    historical =
      Enum.reduce_while(moves, holder, fn
        [at, from, to, from, to], current when at > started_at and to == current ->
          {:cont, from}

        _, _ ->
          {:halt, :unknown}
      end)

    cond do
      historical == :unknown -> :unknown
      historical == session -> :eligible
      true -> :ineligible
    end
  end

  def turn_started_in_txn(txn, seq) do
    Cutover.adopt(txn)

    # An idle-holder dispatch records assignmentId directly on its turn without
    # a wake. Wake-carried turns must match the wake that delivered that turn.
    case Txn.q(
           txn,
           """
           SELECT t.seq,t.sessionKey,t.createdAt,t.startedAt,t.assignmentId,t.wakeId,
                  w.assignmentId,w.sessionKey,w.deliveredTurnSeq,a.holderKey,a.workItemId
           FROM turns t
           LEFT JOIN wakes w ON w.wakeId=t.wakeId
           JOIN assignments a ON a.id=t.assignmentId
           WHERE t.seq=?1 AND t.status='running' AND t.startedAt IS NOT NULL
             AND t.sessionKey=a.holderKey
             AND (t.wakeId IS NULL OR
                  (w.assignmentId=t.assignmentId AND w.sessionKey=t.sessionKey
                   AND w.deliveredTurnSeq=t.seq))
           """,
           [seq]
         ) do
      [
        [
          ^seq,
          session,
          created_at,
          started_at,
          assignment_id,
          wake_id,
          wake_assignment_id,
          wake_session,
          wake_seq,
          holder,
          _work_item_id
        ]
      ]
      when holder == session and
             (is_nil(wake_id) or
                (wake_assignment_id == assignment_id and wake_session == session and
                   wake_seq == seq)) ->
        captured = captured_assignment_start?(txn, assignment_id, seq)

        prior_start? =
          if captured do
            true
          else
            Txn.q(
              txn,
              """
              SELECT t.sessionKey,t.startedAt
              FROM turns t INDEXED BY turns_assignment_id
              LEFT JOIN wakes w ON w.wakeId=t.wakeId
              WHERE t.assignmentId=?1 AND t.startedAt IS NOT NULL AND t.seq!=?3
                AND (t.startedAt<?2 OR (t.startedAt=?2 AND t.seq<?3))
                AND (t.wakeId IS NULL OR
                     (w.assignmentId=t.assignmentId AND w.sessionKey=t.sessionKey
                      AND w.deliveredTurnSeq=t.seq))
              """,
              [assignment_id, started_at, seq]
            )
            |> Enum.any?(fn [prior_session, prior_at] ->
              historical_holder_start(txn, assignment_id, holder, prior_session, prior_at) !=
                :ineligible
            end)
          end

        if not prior_start? do
          assignment = Snapshot.assignment(txn, assignment_id)

          turn = %{
            "seq" => seq,
            "sessionKey" => session,
            "createdAt" => created_at,
            "startedAt" => started_at,
            "assignmentId" => assignment_id,
            "wakeId" => wake_id
          }

          queued_turn = turn |> Map.delete("startedAt") |> Map.put("status", "queued")
          running_turn = Map.put(turn, "status", "running")

          delivery = %{
            "wakeId" => wake_id,
            "assignmentId" => assignment_id,
            "sessionKey" => session,
            "deliveredTurnSeq" => seq
          }

          event = %{
            "id" => "assignment-start:" <> assignment_id,
            "org" => assignment_owner!(txn, assignment),
            "kind" => "assignment_start",
            "at" => started_at,
            "generation" => seq,
            "principal" => %{"kind" => "process", "id" => "tightbeam"},
            "source" => %{"kind" => "turn", "id" => seq},
            "before" => %{"status" => "queued", "turn" => queued_turn, "delivery" => delivery},
            "after" => %{
              "status" => "running",
              "turn" => running_turn,
              "delivery" => delivery,
              "assignment" => assignment
            }
          }

          admit(txn, event)
        end

      _ ->
        :ok
    end

    :ok
  end

  def delivery_event(txn, wake_id) do
    case Txn.q(
           txn,
           """
           SELECT t.seq,t.sessionKey,t.createdAt FROM wakes w JOIN turns t ON t.seq=w.deliveredTurnSeq
           WHERE w.wakeId=?1 AND t.sessionKey=w.sessionKey
           """,
           [wake_id]
         ) do
      [[seq, session, at]] ->
        wake = Snapshot.wake(txn, wake_id)

        %{
          "id" => "wake-delivery:#{wake_id}:#{seq}",
          "org" => wake["ownerUserId"],
          "kind" => "wake_delivery",
          "at" => at,
          "generation" => seq,
          "principal" => %{"kind" => "process", "id" => "tightbeam"},
          "source" => %{"kind" => "turn", "id" => seq},
          "delivery" => %{"turnSeq" => seq, "sessionKey" => session},
          "before" => nil,
          "after" => wake
        }

      [] ->
        nil
    end
  end

  def admit(txn, event) do
    facts =
      event_scope_facts(
        txn,
        event,
        Snapshot.subtree_facts(txn, event, Snapshot.current(txn, event, %{}))
      )

    actions =
      if event["kind"] in @captured_kinds,
        do: Store.admit_captured(txn, event, facts),
        else: Store.admit(txn, event, facts)

    Enum.each(actions, &execute_action(txn, event, &1, event["at"]))
    Store.actions(txn, event["org"], event["id"])
  end

  @state_subjects [
    {"work_item_current_state", "work_items"},
    {"assignment_current_state", "assignments"}
  ]

  def recheck_current_state(db, kind, id) do
    DB.transaction(db, fn txn ->
      if ready?(txn) and current_state_loaded?(Rules.reaction_rails(txn), kind) do
        recheck_current_state_in_txn(txn, kind, id)
      end

      :ok
    end)
  end

  defp recover_current_state_in_txn(txn) do
    rails = Rules.reaction_rails(txn)

    for {kind, table} <- @state_subjects,
        current_state_loaded?(rails, kind),
        [id] <- Txn.q(txn, "SELECT id FROM #{table}") do
      recheck_current_state_in_txn(txn, kind, id)
    end
  end

  defp current_state_loaded?(rails, kind) do
    Enum.any?(rails, &Plan.matches_event?(&1, %{"kind" => kind}))
  end

  defp recheck_current_state_in_txn(txn, kind, id) do
    case current_state_subject(txn, kind, id) do
      {owner, row, refs} ->
        event =
          Map.merge(refs, %{
            "id" => "#{kind}:#{id}",
            "org" => owner,
            "kind" => kind,
            "operation" => "current_state",
            "source" => %{"kind" => kind, "id" => id},
            "at" => System.system_time(:millisecond),
            "principal" => %{"kind" => "process", "id" => "tightbeam"},
            "after" => row
          })

        facts =
          event_scope_facts(
            txn,
            event,
            Snapshot.subtree_facts(txn, event, Snapshot.current(txn, event, %{}))
          )

        existed? = Store.event(txn, owner, event["id"]) != nil
        actions = Store.admit_captured(txn, event, facts)

        if existed? do
          reconcile_safely(txn, event)
        else
          Enum.each(actions, &execute_action(txn, event, &1, event["at"]))
        end

      nil ->
        :ok
    end
  end

  defp current_state_subject(txn, "work_item_current_state", id) do
    event = %{"kind" => "work_item_current_state", "workItemId" => id}

    case Snapshot.current(txn, event, %{})["work_item"] do
      %{"ownerUserId" => owner} = row -> {owner, row, %{"workItemId" => id}}
      _ -> nil
    end
  end

  defp current_state_subject(txn, "assignment_current_state", id) do
    case Snapshot.assignment_context(txn, id) do
      %{owner_user_id: owner, assignment: %{} = assignment} when is_binary(owner) ->
        {owner, %{"assignment" => assignment}, %{"assignmentId" => id}}

      _ ->
        nil
    end
  end

  def recover(db) do
    case DB.transaction(db, fn txn ->
           if ready?(txn) do
             Cutover.adopt(txn)
             superseded = Store.resume_unloaded_rail_holds(txn)
             for event <- superseded, do: reconcile_safely(txn, event)
             Store.resume_prior_reader_current_state_holds(txn)
             for {event, _} <- Store.pending_events(txn), do: reconcile_safely(txn, event)
             recover_current_state_in_txn(txn)
             RecoverySchedule.reconcile_open_holds_in_txn(txn, System.system_time(:millisecond))
           end

           :ok
         end) do
      {:ok, :ok} ->
        RecoveryScheduler.refresh()
        :ok

      {:error, error} ->
        raise error
    end
  end

  def reconcile_recipient_in_txn(txn, recipient, transition \\ nil) do
    for [org, event_id] <-
          Txn.q(
            txn,
            """
            SELECT DISTINCT a.org,a.eventId FROM row_reaction_actions a
            JOIN wakes w ON w.wakeId=json_extract(a.result,'$.wake_id')
            WHERE a.status='pending' AND w.sessionKey=?1
            """,
            [recipient]
          ) do
      {event, _facts} = Store.event(txn, org, event_id)
      reconcile(txn, event, transition)
    end

    :ok
  end

  def reconcile_receipt_in_txn(txn, recipient, receipt) do
    for [org, event_id] <-
          Txn.q(
            txn,
            """
            SELECT DISTINCT a.org,a.eventId FROM row_reaction_actions a
            JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
            JOIN wakes w ON w.wakeId=json_extract(a.result,'$.wake_id')
            WHERE a.status='pending' AND w.state='pending' AND w.deliveredTurnSeq IS NULL
              AND (w.sessionKey=?1 OR json_extract(e.facts,'$.terminal_sources[0].openedById')=?1)
              AND json_extract(e.facts,'$.terminal_sources[0].assignmentId')=?2
              AND json_extract(e.facts,'$.terminal_sources[0].sourceKind')=?3
              AND json_extract(e.facts,'$.terminal_sources[0].sourceToken')=?4
            """,
            [recipient, receipt["assignmentId"], receipt["sourceKind"], receipt["sourceToken"]]
          ) do
      {event, _facts} = Store.event(txn, org, event_id)
      reconcile(txn, event)
    end

    :ok
  end

  # Terminal delivery failure leaves the scheduler queue. Reconcile its single
  # slate intent now; the next transport attempt has a capped backoff deadline.
  def retry_slate_in_txn(txn, wake_id) do
    if ready?(txn) do
      case Store.output_event(txn, wake_id) do
        {%{"kind" => "work_item_observation"} = event, _} ->
          case Txn.q(txn, "SELECT 1 FROM work_items WHERE id=?1 AND slateWakeId=?2", [
                 event["workItemId"],
                 wake_id
               ]) do
            [[1]] -> reconcile(txn, event)
            _ -> :ok
          end

        _ ->
          :ok
      end
    end

    :ok
  end

  def reconcile_work_item_in_txn(txn, item_id) do
    for [org, event_id] <-
          Txn.q(
            txn,
            """
            SELECT DISTINCT a.org,a.eventId FROM row_reaction_actions a
            JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
            WHERE a.status='pending' AND (json_extract(e.event,'$.terminal.work_item_id')=?1
              OR json_extract(e.event,'$.workItemId')=?1
              OR EXISTS (SELECT 1 FROM json_each(e.facts,'$.terminal_sources') s
                WHERE json_extract(s.value,'$.workItemId')=?1))
            """,
            [item_id]
          ) do
      {event, _facts} = Store.event(txn, org, event_id)
      reconcile(txn, event)
    end

    :ok
  end

  # Shared by direct and batch preparation. An unresolved historical source is
  # held individually. It must not reach either transport or prevent boot.
  def prepare_in_txn(txn, wake_id) do
    if ready?(txn), do: prepare_owned_in_txn(txn, wake_id), else: :ready
  end

  defp ready?(txn), do: Process.get({__MODULE__, txn.conn}, false)

  defp prepare_owned_in_txn(txn, wake_id) do
    case Store.output_event(txn, wake_id) do
      nil ->
        :ready

      {event, _facts} ->
        check = reconcile_safely(txn, event)

        case Txn.q(
               txn,
               "SELECT id,status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
               [wake_id]
             ) do
          [[_, state]] when state in ["held", "canceled"] -> :held
          [[id, _]] -> if(recheck_failed?(check, id, event["kind"]), do: :held, else: :ready)
          _ -> :ready
        end
    end
  end

  def reconcile(txn, event, transition \\ nil) do
    reconcile_with_failures(txn, event, transition)
    :ok
  end

  defp reconcile_with_failures(txn, event, transition) do
    at = System.system_time(:millisecond)

    Enum.each(
      Store.actions(txn, event["org"], event["id"]),
      &Assign.settle_accepted_in_txn(txn, &1)
    )

    Enum.each(Store.actions(txn, event["org"], event["id"]), &Notice.synchronize(txn, &1, at))
    {_event, original} = Store.event(txn, event["org"], event["id"])

    facts = current_facts(txn, event, original, transition)
    event = refresh_current_state_event(event, facts)

    {eligible, failed_actions} = Store.reconcile(txn, event, original, facts, at)
    Enum.each(eligible, &execute_action(txn, event, &1, at))

    Assign.rearm_selected_in_txn(txn, eligible)

    failed_actions
  end

  @doc false
  # Called through the ordinary assignment transaction's existing interlock
  # callback, after its idempotency lookup and before the assignment insert.
  def claim_assignment_in_txn(txn, %{"id" => id, "org" => org, "event_id" => event_id} = owed) do
    with %{"status" => "pending", "plan" => plan} = current <- Store.action(txn, id),
         true <- current["org"] == org and current["event_id"] == event_id,
         true <- plan == owed["plan"],
         {event, original} <- Store.event(txn, org, event_id),
         facts <- current_facts(txn, event, original, nil),
         event <- refresh_current_state_event(event, facts),
         %{selected: true, kind: "assign", provenance: provenance} = current_plan <-
           current_assignment_plan(txn, event, original, facts, plan),
         true <- provenance == plan["provenance"] do
      case plan["value"] do
        %{"target_role" => role, "session_key" => session, "work_item_id" => target} ->
          with [[^org]] <- Txn.q(txn, "SELECT ownerUserId FROM work_items WHERE id=?1", [target]),
               true <-
                 Tightbeam.SubtreeScope.covers?(txn, current_plan.scope_role, %{
                   work_item_id: target
                 }),
               [[^session]] <-
                 Txn.q(txn, "SELECT boundSessionKey FROM roles WHERE name=?1", [role]) do
            :ok
          else
            _ -> {:error, :reaction_assignment_target_unavailable}
          end

        _ ->
          {:error, :reaction_assignment_target_unavailable}
      end
    else
      _ -> {:error, :reaction_action_stale}
    end
  end

  defp current_assignment_plan(txn, event, original, facts, plan) do
    candidates =
      for rail <- Rules.reaction_rails(txn),
          rail.mode == :event,
          rail.name == plan["rule"],
          rail.family == plan["family"],
          Plan.matches_event?(rail, event),
          effect <- rail.effects,
          effect["slot"] == plan["slot"],
          do: %{rail | effects: [effect]}

    case candidates do
      [candidate] ->
        [current] =
          Tightbeam.RowReactions.Plan.evaluate(
            [candidate],
            event,
            Map.put(facts, "original", original),
            %{plan["identity"] => get_in(plan, ["value", "session_key"])}
          )

        current

      _ ->
        nil
    end
  end

  defp refresh_current_state_event(%{"kind" => "work_item_current_state"} = event, facts),
    do: Map.put(event, "after", facts["work_item"])

  defp refresh_current_state_event(%{"kind" => "assignment_current_state"} = event, facts),
    do: Map.put(event, "after", %{"assignment" => facts["assignment"]})

  defp refresh_current_state_event(event, _facts), do: event

  defp current_facts(txn, event, original, transition) do
    facts = Snapshot.current(txn, event, original)
    scoped_event = refresh_current_state_event(event, facts)

    event_scope_facts(txn, scoped_event, Snapshot.subtree_facts(txn, scoped_event, facts))
    |> Map.put("transition", transition)
    |> Map.put(
      "reaction_actions",
      Enum.map(Store.actions(txn, event["org"], event["id"]), fn action ->
        %{
          "family" => action["plan"]["family"],
          "slot" => action["plan"]["slot"],
          "result" => action["result"]
        }
      end)
    )
  end

  defp reconcile_safely(txn, event) do
    checkpoint = Txn.handoff_checkpoint(txn)
    :ok = Txn.exec(txn, "SAVEPOINT terminal_reaction_reconcile")

    try do
      failed_actions = reconcile_with_failures(txn, event, nil)
      :ok = Txn.exec(txn, "RELEASE terminal_reaction_reconcile")
      {:ok, failed_actions}
    rescue
      error in DB.Error ->
        if retryable_recovery_event?(event) do
          rollback_reconciliation!(txn, checkpoint)
          record_recovery_failures(txn, event, Exception.message(error))
          :failed_all
        else
          # Unknown database shapes and failed writes are defects, not uncertain
          # historical recipients. Do not hide them as a route hold.
          reraise error, __STACKTRACE__
        end

      error ->
        rollback_reconciliation!(txn, checkpoint)

        if retryable_recovery_event?(event) do
          record_recovery_failures(txn, event, Exception.message(error))
        else
          for action <- Store.actions(txn, event["org"], event["id"]),
              action["status"] == "pending",
              do:
                Store.record(
                  txn,
                  action,
                  "held",
                  action["result"],
                  System.system_time(:millisecond),
                  Exception.message(error)
                )
        end

        :failed_all
    end
  end

  defp recheck_failed?({:ok, failed_actions}, action_id, _kind),
    do: MapSet.member?(failed_actions, action_id)

  # Older event kinds use a single planner pass. After its outer rescue, their
  # persisted action status remains the delivery decision, as before capture.
  defp recheck_failed?(:failed_all, _action_id, kind)
       when kind in @captured_kinds,
       do: true

  defp recheck_failed?(:failed_all, _action_id, _kind), do: false

  defp execute_action(
         _txn,
         _event,
         %{"status" => "pending", "plan" => %{"evaluation_failed" => true}},
         _at
       ),
       do: :ok

  defp execute_action(txn, event, action, at) do
    case action["plan"]["kind"] do
      "assign" ->
        Assign.record_pointer_in_txn(txn, action)

      _ ->
        if recovery_notice_action?(event, action) do
          execute_recovery_notice_safely(txn, event, action, at)
        else
          Notice.execute(txn, action, at)
        end
    end
  end

  defp execute_recovery_notice_safely(txn, event, action, at) do
    case recovery_notice_checkpoint(txn) do
      {:ok, checkpoint} ->
        execute_recovery_notice_effect(txn, action, at, checkpoint)

      {:error, message} ->
        # No notice effect ran. Action admission predates this attempt, so its
        # pending row remains the durable retry record.
        record_recovery_failure(txn, action, at, message)
        :ok
    end
  end

  defp recovery_notice_checkpoint(txn) do
    try do
      checkpoint = Txn.handoff_checkpoint(txn)
      :ok = Txn.exec(txn, "SAVEPOINT harness_recovery_notice_effect")
      {:ok, checkpoint}
    rescue
      error -> {:error, Exception.message(error)}
    catch
      kind, reason -> {:error, inspect({kind, reason})}
    end
  end

  defp execute_recovery_notice_effect(txn, action, at, checkpoint) do
    try do
      Notice.execute(txn, action, at)
      :ok = Txn.exec(txn, "RELEASE harness_recovery_notice_effect")
    rescue
      error ->
        rollback_recovery_notice_effect!(txn, checkpoint)
        record_recovery_failure(txn, action, at, Exception.message(error))

        :ok
    catch
      kind, reason ->
        rollback_recovery_notice_effect!(txn, checkpoint)
        record_recovery_failure(txn, action, at, inspect({kind, reason}))

        :ok
    end
  end

  defp recovery_notice_action?(
         %{"kind" => "harness_health_hold", "transition" => "resolved"} = event,
         %{"plan" => %{"family" => "harness-recovery"}}
       ),
       do: event["cycleRelease"] != true

  defp recovery_notice_action?(
         %{"kind" => kind},
         _action
       )
       when kind in @captured_kinds,
       do: true

  defp recovery_notice_action?(_event, _action), do: false

  defp retryable_recovery_event?(
         %{"kind" => "harness_health_hold", "transition" => "resolved"} = event
       ),
       do: event["cycleRelease"] != true

  defp retryable_recovery_event?(%{"kind" => kind})
       when kind in @captured_kinds,
       do: true

  defp retryable_recovery_event?(_event), do: false

  defp rollback_reconciliation!(txn, checkpoint) do
    :ok = Txn.exec(txn, "ROLLBACK TO terminal_reaction_reconcile")
    :ok = Txn.exec(txn, "RELEASE terminal_reaction_reconcile")
    :ok = Txn.restore_handoffs(txn, checkpoint)
  end

  defp rollback_recovery_notice_effect!(txn, checkpoint) do
    :ok = Txn.exec(txn, "ROLLBACK TO harness_recovery_notice_effect")
    :ok = Txn.exec(txn, "RELEASE harness_recovery_notice_effect")
    :ok = Txn.restore_handoffs(txn, checkpoint)
  end

  defp record_recovery_failures(txn, event, message) do
    at = System.system_time(:millisecond)

    try do
      for action <- Store.actions(txn, event["org"], event["id"]),
          action["status"] == "pending",
          event["kind"] in @captured_kinds or
            action["plan"]["family"] == "harness-recovery",
          do: record_recovery_failure(txn, action, at, message)
    rescue
      error ->
        Logger.error(
          "harness recovery notice remains pending; failure details could not be queried: #{Exception.message(error)}"
        )
    catch
      kind, reason ->
        Logger.error(
          "harness recovery notice remains pending; failure details could not be queried: #{inspect({kind, reason})}"
        )
    end

    :ok
  end

  defp record_recovery_failure(txn, action, at, message) do
    try do
      Store.record(txn, action, "pending", action["result"], at, message)
    rescue
      error ->
        Logger.error(
          "harness recovery notice remains pending; failure detail could not be recorded: #{Exception.message(error)}"
        )
    catch
      kind, reason ->
        Logger.error(
          "harness recovery notice remains pending; failure detail could not be recorded: #{inspect({kind, reason})}"
        )
    end

    :ok
  end

  defp principal(row) do
    cond do
      row["closedBySession"] -> %{"kind" => "session", "id" => row["closedBySession"]}
      row["closedByUser"] -> %{"kind" => "user", "id" => row["closedByUser"]}
      true -> %{"kind" => "process", "id" => row["closedByProcess"]}
    end
  end

  defp assignment_owner!(txn, assignment) do
    case Snapshot.assignment_context(txn, assignment["id"]).owner_user_id do
      owner when is_binary(owner) -> owner
      _ -> raise ArgumentError, "assignment start source has no owning user"
    end
  end

  defp receipt_request_id(%{"kind" => "verdict", "verdictKind" => verdict})
       when is_binary(verdict) do
    case Regex.run(
           ~r/\Aruling-consumed:(dr_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})\z/u,
           verdict,
           capture: :all_but_first
         ) do
      [request_id] -> request_id
      _ -> nil
    end
  end

  defp receipt_request_id(_attest), do: nil

  defp attest_principal(%{"bySession" => session}, _principal) when is_binary(session),
    do: %{"kind" => "session", "id" => session}

  defp attest_principal(%{"byUser" => user}, _principal) when is_binary(user),
    do: %{"kind" => "user", "id" => user}

  defp attest_principal(_attest, {:process, process}),
    do: %{"kind" => "process", "id" => process}

  defp attest_principal(_attest, principal),
    do: raise(ArgumentError, "attest source has unsupported principal: #{inspect(principal)}")

  defp event_scope_facts(txn, event, facts) do
    record_keys =
      case event["kind"] do
        "assignment" ->
          after_row = event["after"] || %{}
          Enum.filter([after_row["openedBySession"], after_row["holderKey"]], &is_binary/1)

        kind when kind in ["assignment_state_change", "assignment_current_state"] ->
          row = get_in(event, ["after", "assignment"]) || %{}
          Enum.filter([row["openedBySession"], row["holderKey"]], &is_binary/1)

        "work_item_current_state" ->
          row = event["after"] || %{}
          Enum.filter([row["createdBySession"], row["deliveryOwnerSessionKey"]], &is_binary/1)

        "wake_delivery" ->
          after_row = event["after"] || %{}
          Enum.filter([after_row["creatorSessionKey"]], &is_binary/1)

        _ ->
          []
      end

    record_groups = if record_keys == [], do: [[]], else: [record_keys]

    caller_key =
      if get_in(event, ["principal", "kind"]) == "session",
        do: get_in(event, ["principal", "id"])

    delivery_key = get_in(event, ["delivery", "sessionKey"])

    participant_keys = [caller_key, delivery_key] |> Enum.filter(&is_binary/1) |> Enum.uniq()

    participant_archetypes =
      Enum.map(participant_keys, fn key ->
        case Enum.find(facts["sessions"] || [], &(&1["sessionKey"] == key)) do
          %{"archetype" => archetype} -> archetype
          _ -> nil
        end
      end)

    facts
    |> Map.put("scope_participant_archetypes", participant_archetypes)
    |> Map.put("scope_record_session_groups", record_groups)
    |> put_subtree_facts(txn, event, participant_keys)
  end

  # Subtree rules read who holds which role now and where the work's owner
  # sits in the session tree. They are recomputed at every evaluation,
  # including the re-check before a delayed notice is delivered, and are never
  # stored with the event.
  defp put_subtree_facts(facts, txn, event, participant_keys) do
    if Tightbeam.FeatureFlags.subtree_rules?() do
      main = Tightbeam.Org.personal_session_key(event["org"])
      anchors = active_anchors(txn, main)

      Map.put(facts, Tightbeam.RowReactions.Plan.subtree_facts_key(), %{
        "participants" => participant_keys,
        "role_bindings" => Tightbeam.SubtreeScope.role_bindings(txn),
        "anchors" => anchors,
        "holder_archetypes" =>
          Map.new(anchors, fn {_, anchor} ->
            {anchor["session_key"], anchor["archetype"]}
          end),
        "owner_lineage" =>
          case Tightbeam.SubtreeScope.work_owner(txn, subtree_refs(event)) do
            key when is_binary(key) -> Tightbeam.SubtreeScope.lineage(txn, key)
            _ -> []
          end
      })
    else
      facts
    end
  end

  defp active_anchors(txn, main) do
    Txn.q(
      txn,
      """
      SELECT r.name, s.sessionKey, s.displayName, s.archetype FROM roles r
      JOIN sessions s ON s.sessionKey = r.boundSessionKey
      WHERE s.state = 'active'
      UNION ALL
      SELECT NULL, sessionKey, displayName, archetype FROM sessions
      WHERE sessionKey = ?1 AND state = 'active'
      """,
      [main]
    )
    |> Map.new(fn [role, key, name, archetype] ->
      {role, %{"session_key" => key, "name" => name, "archetype" => archetype}}
    end)
  end

  defp subtree_refs(event) do
    caller =
      if get_in(event, ["principal", "kind"]) == "session",
        do: get_in(event, ["principal", "id"])

    assignment_id =
      case event["kind"] do
        "assignment" ->
          get_in(event, ["terminal", "assignment_id"])

        kind when kind in ["assignment_attest", "assignment_start", "assignment_state_change", "assignment_current_state"] ->
          get_in(event, ["after", "assignment", "id"])

        "wake_delivery" ->
          get_in(event, ["after", "assignmentId"])

        _ ->
          nil
      end

    work_item_id =
      case event["kind"] do
        kind
        when kind in [
               "work_item_observation",
               "work_item_state_change",
               "work_item_state_created",
               "work_item_modified",
               "work_item_current_state"
             ] ->
          event["workItemId"]

        "assignment" ->
          get_in(event, ["terminal", "work_item_id"])

        _ ->
          nil
      end

    %{
      assignment_id: assignment_id,
      work_item_id: work_item_id,
      caller: caller || get_in(event, ["delivery", "sessionKey"])
    }
  end

  defp stringify(map),
    do:
      Map.new(map, fn {key, value} ->
        {if(is_atom(key), do: Atom.to_string(key), else: key), value}
      end)
end
