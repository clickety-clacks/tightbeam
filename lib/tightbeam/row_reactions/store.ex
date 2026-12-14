defmodule Tightbeam.RowReactions.Store do
  @moduledoc false
  alias Tightbeam.{DB, Rules}
  alias Tightbeam.DB.Txn

  defmodule SourceIdentityConflict do
    @moduledoc false
    defexception [
      :org,
      :event_id,
      :source_kind,
      :source_id,
      message: "reaction source identity conflict"
    ]
  end

  @ddl """
  CREATE TABLE row_reaction_events (
    org TEXT NOT NULL, eventId TEXT NOT NULL, version INTEGER NOT NULL CHECK(version=1),
    event TEXT NOT NULL, facts TEXT NOT NULL, admittedAt INTEGER NOT NULL,
    PRIMARY KEY(org,eventId)
  );
  CREATE TABLE row_reaction_actions (
    id TEXT PRIMARY KEY, org TEXT NOT NULL, eventId TEXT NOT NULL,
    family TEXT NOT NULL, slot TEXT NOT NULL, plan TEXT NOT NULL,
    payloadDigest TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending','accepted','canceled','held')),
    result TEXT, attempts INTEGER NOT NULL DEFAULT 0, lastError TEXT, updatedAt INTEGER NOT NULL,
    UNIQUE(org,family,eventId,slot),
    FOREIGN KEY(org,eventId) REFERENCES row_reaction_events(org,eventId)
  );
  CREATE INDEX row_reaction_pending ON row_reaction_actions(status,org,eventId);
  CREATE INDEX row_reaction_output ON row_reaction_actions(json_extract(result,'$.wake_id'));
  CREATE TABLE row_reaction_cutovers (
    source TEXT PRIMARY KEY, watermark TEXT NOT NULL, adoptedAt INTEGER NOT NULL,
    heldCount INTEGER NOT NULL
  );
  """

  def ensure_schema(db) do
    case DB.transaction(db, fn txn ->
           migration = "terminal-row-reactions/v1"

           case Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                  migration
                ]) do
             [[1]] ->
               :ok

             [] ->
               :ok = Txn.exec(txn, @ddl)

               Txn.q(
                 txn,
                 "INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal) VALUES(?1,?2,0,'release_upgrade','process:tightbeam')",
                 [migration, System.system_time(:millisecond)]
               )

               :ok
           end

           receipt_index = "terminal-row-reaction-receipts/v1"

           case Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                  receipt_index
                ]) do
             [[1]] ->
               :ok

             [] ->
               :ok =
                 Txn.exec(
                   txn,
                   "CREATE INDEX row_reaction_receipt_candidates ON attests(bySession,note) WHERE kind='progress'"
                 )

               Txn.q(
                 txn,
                 """
                 INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal)
                 VALUES(?1,?2,0,'release_upgrade','process:tightbeam')
                 """,
                 [receipt_index, System.system_time(:millisecond)]
               )
           end

           Process.put({Tightbeam.RowReactions, txn.conn}, true)
           :ok
         end) do
      {:ok, :ok} -> Tightbeam.RowReactions.Capture.install(db)
      {:error, error} -> raise error
    end
  end

  # Includes an empty election: later publication cannot resurrect an event
  # that created no action. Caller supplies its actual source-write transaction.
  def admit(txn, event, facts) do
    case event(txn, event["org"], event["id"]) do
      nil ->
        put_event(txn, event, Map.delete(facts, Tightbeam.RowReactions.Plan.subtree_facts_key()))

        for plan <- Rules.reaction_plans(txn, event, Map.put(facts, "original", facts)),
            plan.selected,
            plan.kind != "assign" or Tightbeam.FeatureFlags.row_reaction_assign_writer?(),
            do: insert(txn, plan, "pending", nil, event["at"])

      {stored, _facts} ->
        unless stored == event do
          source = event["source"] || %{}

          if event["kind"] == "assignment_start" and source["kind"] == "turn" and
               is_integer(source["id"]) do
            raise SourceIdentityConflict,
              org: event["org"],
              event_id: event["id"],
              source_kind: source["kind"],
              source_id: source["id"]
          else
            raise ArgumentError, "reaction source identity conflict"
          end
        end
    end

    actions(txn, event["org"], event["id"])
  end

  # Captured source writes must commit even when one installed rule evaluates
  # badly. Keep the event and evaluate each existing effect under its own
  # savepoint, retaining a pending action with failure evidence for recovery.
  def admit_captured(txn, event, facts) do
    saved = event(txn, event["org"], event["id"])
    current_state? = Tightbeam.RowReactions.Plan.current_state_kind?(event["kind"])

    if is_nil(saved) or current_state? do
      stored_facts = Map.delete(facts, Tightbeam.RowReactions.Plan.subtree_facts_key())
      retain = fn ->
        if is_nil(event(txn, event["org"], event["id"])), do: put_event(txn, event, stored_facts)
      end

      # Canonical edits keep their existing observation and replay semantics.
      # A generic capture needs a durable source only if it admits an action.
      unless current_state? or get_in(event, ["source", "kind"]) == "row_capture", do: retain.()

      admitted =
        if saved do
          MapSet.new(actions(txn, event["org"], event["id"]), & &1["id"])
        else
          MapSet.new()
        end

      candidates =
        for rail <- Rules.reaction_rails(txn),
            Tightbeam.RowReactions.Plan.matches_event?(rail, event),
            effect <- rail.effects,
            do: {rail, effect}

      for {identity, owners} <-
            Enum.group_by(candidates, fn {rail, effect} ->
              [event["org"], rail.family, event["id"], effect["slot"]]
            end) do
        case {MapSet.member?(admitted, id(identity)), owners} do
          {true, _} ->
            :ok

          {false, [{rail, effect}]} ->
            admit_captured_candidate(txn, event, facts, rail, effect, retain)

          _ ->
            # No candidate owns this shared key. A held diagnostic action has
            # no receipt or invocation and cannot be mistaken for either rule.
            [_, family, _, slot] = identity
            retain.()

            insert(
              txn,
              %{
                identity: identity,
                family: family,
                source_event_id: event["id"],
                slot: slot,
                rule: nil,
                kind: "identity_conflict",
                selected: false,
                value: nil,
                candidates: Enum.map(owners, fn {rail, _} -> rail.name end)
              },
              "held",
              nil,
              event["at"]
            )

            record(
              txn,
              %{"id" => id(identity), "result" => nil},
              "held",
              nil,
              event["at"],
              "reaction identity collision: " <>
                (owners |> Enum.map(fn {rail, _} -> rail.name end) |> Enum.join(", "))
            )
        end
      end

      actions(txn, event["org"], event["id"])
    else
      admit(txn, event, facts)
    end
  end

  defp admit_captured_candidate(txn, event, facts, rail, effect, retain) do
    checkpoint = Txn.handoff_checkpoint(txn)
    :ok = Txn.exec(txn, "SAVEPOINT capture_candidate")

    try do
      for plan <-
            Tightbeam.RowReactions.Plan.evaluate(
              [%{rail | effects: [effect]}],
              event,
              Map.put(facts, "original", facts)
            ),
          plan.selected,
          plan.kind != "assign" or Tightbeam.FeatureFlags.row_reaction_assign_writer?() do
        retain.()
        insert(txn, plan, "pending", nil, event["at"])
      end

      :ok = Txn.exec(txn, "RELEASE capture_candidate")
    rescue
      error ->
        :ok = Txn.exec(txn, "ROLLBACK TO capture_candidate")
        :ok = Txn.exec(txn, "RELEASE capture_candidate")
        :ok = Txn.restore_handoffs(txn, checkpoint)

        if effect["kind"] != "assign" or Tightbeam.FeatureFlags.row_reaction_assign_writer?() do
          identity = [event["org"], rail.family, event["id"], effect["slot"]]

          plan = %{
            identity: identity,
            family: rail.family,
            source_event_id: event["id"],
            slot: effect["slot"],
            rule: rail.name,
            provenance: rail.provenance,
            kind: effect["kind"],
            scope_role: Map.get(rail, :scope_role),
            selected: true,
            evaluation_failed: true,
            value: nil,
            withdraw: nil
          }

          retain.()
          insert(txn, plan, "pending", nil, event["at"])

          record(
            txn,
            %{"id" => id(identity), "result" => nil},
            "pending",
            nil,
            event["at"],
            Exception.message(error)
          )
        end
    end
  end

  def adopt(txn, event, facts, plan, status, result, at) do
    if is_nil(event(txn, event["org"], event["id"])), do: put_event(txn, event, facts)
    insert(txn, plan, status, result, at)
  end

  def record_scheduled_notice(txn, event, rule_name, input, wake) do
    # This action completes at scheduling. The wake retains the legacy
    # delivery contract, which never re-elects the notice at delivery time.
    if is_nil(event(txn, event["org"], event["id"])), do: put_event(txn, event, %{})

    record_rule_output(txn, event, rule_name, "schedule", "schedule_notice", input, %{
      "scheduled_wake_id" => wake.wake_id,
      "due_at" => wake.due_at
    })
  end

  def record_compatibility_notice(txn, event, name, provenance, emission, input, wake) do
    org = event["org"]
    event_id = event["id"]
    selector = provenance["source"]

    family =
      "rule-notice:" <>
        JSON.encode!([
          selector["source"],
          selector["owner"] || selector["role"],
          selector["name"]
        ])

    slot = Integer.to_string(emission)

    plan = %{
      identity: [org, family, event_id, slot],
      family: family,
      slot: slot,
      source_event_id: event_id,
      rule: name,
      kind: "schedule_notice",
      value: input,
      provenance: provenance
    }

    if is_nil(event(txn, org, event_id)), do: put_event(txn, event, %{})

    insert(
      txn,
      plan,
      "accepted",
      %{
        "scheduled_wake_id" => wake.wake_id,
        "due_at" => wake.due_at
      },
      event["at"]
    )
  end

  def record_rule_decision(txn, event, rule_name, request, input) do
    # Escalation returns the same request on replay, including if an older
    # build filed it. Preserve its identity and its original deadline.
    if is_nil(event(txn, event["org"], event["id"])) do
      put_event(txn, event, %{})

      record_rule_output(txn, event, rule_name, "request", "request_operator_decision", input, %{
        "decision_request_id" => request.id,
        "deadline_at" => request.deadline_at
      })
    end
  end

  defp record_rule_output(txn, event, rule_name, slot, kind, input, result) do
    org = event["org"]
    event_id = event["id"]
    family = "row-commit:" <> rule_name

    plan = %{
      identity: [org, family, event_id, slot],
      family: family,
      slot: slot,
      source_event_id: event_id,
      rule: rule_name,
      kind: kind,
      value: input
    }

    insert(txn, plan, "accepted", result, event["at"])
  end

  def remember(txn, event, facts), do: put_event(txn, event, facts)

  def reconcile(txn, event, original, current, at) do
    existing = actions(txn, event["org"], event["id"])

    audience_overrides =
      for %{
            "status" => "pending",
            "plan" => %{
              "kind" => "assign",
              "identity" => identity,
              "value" => %{"session_key" => recipient}
            }
          } <- existing,
          into: %{},
          do: {identity, recipient}

    {plans, evaluation_errors} =
      if Tightbeam.RowReactions.captured_kind?(event["kind"]) do
        captured_plan_results(
          txn,
          event,
          Map.put(current, "original", original),
          audience_overrides,
          existing
        )
      else
        {Rules.reaction_plans(
           txn,
           event,
           Map.put(current, "original", original),
           audience_overrides
         )
         |> Map.new(&{id(&1.identity), &1}), %{}}
      end

    for action <- existing, action["status"] == "pending" do
      case Map.fetch(evaluation_errors, action["id"]) do
        {:ok, message} ->
          # An elected action retains its frozen plan across a failed live
          # recheck. Only the admission placeholder has no invocation yet.
          record(
            txn,
            action,
            "pending",
            action["result"],
            at,
            preserve_assignment_rearm_reason(action, message)
          )

        :error ->
          reconcile_selected_plan(txn, action, Map.get(plans, action["id"]), at)
      end
    end

    # A failed live check records its attempt but cannot execute this slot in
    # the same pass. A later withdrawal still returns the canceled action so
    # its previously recorded wake can be cleaned up.
    eligible =
      Enum.reject(actions(txn, event["org"], event["id"]), fn action ->
        action["status"] == "pending" and Map.has_key?(evaluation_errors, action["id"])
      end)

    {eligible, MapSet.new(Map.keys(evaluation_errors))}
  end

  defp preserve_assignment_rearm_reason(
         %{"plan" => %{"kind" => "assign"}, "error" => prior},
         message
       )
       when is_binary(prior) do
    cond do
      String.contains?(prior, "target_unavailable") ->
        message <> " (prior assignment refusal: target_unavailable)"

      String.contains?(prior, "reaction_action_stale") ->
        message <> " (prior assignment refusal: reaction_action_stale)"

      true ->
        message
    end
  end

  defp preserve_assignment_rearm_reason(_action, message), do: message

  defp reconcile_selected_plan(txn, action, plan, at) do
    case plan do
      %{selected: true} = plan ->
        cond do
          action["plan"]["evaluation_failed"] == true and
              plan.provenance != action["plan"]["provenance"] ->
            # A never-elected candidate can recover under its own revision,
            # but a replacement revision starts with the next occurrence.
            cancel_unplanned(txn, action, plan, at)

          plan.kind != action["plan"]["kind"] and
              (plan.kind == "assign" or action["plan"]["kind"] == "assign") ->
            # A slot cannot retroactively gain or lose a command effect.
            # Existing notice-to-cancellation edits retain their behavior.
            cancel_unplanned(txn, action, plan, at)

          action["plan"]["kind"] == "assign" ->
            # A command action keeps the invocation and revision accepted at
            # its source commit. Current law can withdraw it, but cannot
            # silently change what that accepted action will dispatch.
            cond do
              plan.provenance != action["plan"]["provenance"] ->
                cancel_unplanned(txn, action, plan, at)

              action["plan"]["evaluation_failed"] == true ->
                # The failed candidate never acquired an invocation to freeze.
                Txn.q(
                  txn,
                  "UPDATE row_reaction_actions SET plan=?2,payloadDigest=?3,updatedAt=?4 WHERE id=?1 AND status='pending'",
                  [action["id"], JSON.encode!(plan), digest(plan.value), at]
                )

              true ->
                :ok
            end

          true ->
            Txn.q(
              txn,
              "UPDATE row_reaction_actions SET plan=?2,payloadDigest=?3,updatedAt=?4 WHERE id=?1 AND status='pending'",
              [action["id"], JSON.encode!(plan), digest(plan.value), at]
            )
        end

      nil ->
        if hold_for_unloaded_rail?(action) do
          hold_unloaded_rail(txn, action, at)
        else
          cancel_unplanned(txn, action, nil, at)
        end

      plan ->
        cancel_unplanned(txn, action, plan, at)
    end
  end

  defp captured_plan_results(txn, event, facts, audience_overrides, existing) do
    rails = Rules.reaction_rails(txn)

    for %{"status" => "pending", "id" => action_id, "plan" => stored} <- existing,
        reduce: {%{}, %{}} do
      {plans, errors} ->
        owners = Enum.filter(rails, &(&1.name == stored["rule"]))

        case captured_candidates(owners, event, stored) do
          [candidate] ->
            try do
              [plan] =
                Tightbeam.RowReactions.Plan.evaluate(
                  [candidate],
                  event,
                  facts,
                  audience_overrides
                )

              {Map.put(plans, action_id, plan), errors}
            rescue
              error -> {plans, Map.put(errors, action_id, Exception.message(error))}
            end

          [] ->
            {plans, errors}

          _ ->
            {plans, Map.put(errors, action_id, "reaction action owner is ambiguous")}
        end
    end
  end

  defp captured_candidates(rails, event, stored) do
    for rail <- rails,
        rail.mode == :event,
        rail.family == stored["family"],
        Tightbeam.RowReactions.Plan.matches_event?(rail, event),
        effect <- rail.effects,
        effect["slot"] == stored["slot"],
        do: %{rail | effects: [effect]}
  end

  # Prior readers held an unknown current-state event with this exact diagnostic.
  # Wait for its unambiguous owner before allowing ordinary reconciliation to
  # recheck eligibility or withdraw the original obligation.
  @prior_reader_snapshot_error "no function clause matching in Tightbeam.RowReactions.Snapshot.current/3"
  def resume_prior_reader_current_state_holds(txn) do
    holds =
      Txn.q(
        txn,
        """
        SELECT a.id,a.plan,e.event FROM row_reaction_actions a
        JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
        WHERE a.status='held' AND a.lastError=?1
        """,
        [@prior_reader_snapshot_error]
      )

    unless holds == [] do
      rails = Rules.reaction_rails(txn)

      for [id, stored_plan, payload] <- holds,
          event = JSON.decode!(payload),
          Tightbeam.RowReactions.Plan.current_state_kind?(event["kind"]),
          stored = JSON.decode!(stored_plan),
          [%{name: name}] <- [captured_candidates(rails, event, stored)],
          name == stored["rule"] do
        Txn.q(
          txn,
          "UPDATE row_reaction_actions SET status='pending',lastError=NULL,updatedAt=?2 WHERE id=?1",
          [id, System.system_time(:millisecond)]
        )
      end
    end

    :ok
  end

  # Adopted legacy work-item pointers predate the rails that now own them. While
  # no loaded rail declares their family, the pointer is held, not canceled, so
  # a first boot ahead of the rail files cannot drop reminders that are owed.
  @legacy_source "work-item-references/v1"
  @unloaded_marker "rail-not-loaded:"

  defp hold_for_unloaded_rail?(action) do
    get_in(action, ["plan", "provenance", "source"]) == @legacy_source and
      not Rules.reaction_family_loaded?(action["plan"]["family"])
  end

  defp hold_unloaded_rail(txn, action, at) do
    Txn.q(
      txn,
      "UPDATE row_reaction_actions SET status='held',lastError=?2,updatedAt=?3 WHERE id=?1 AND status='pending'",
      [action["id"], @unloaded_marker <> action["plan"]["family"], at]
    )
  end

  # Ends the holds this module placed once a rail for their family loads.
  # A held pointer resumes as pending unless the item saw a transition (an
  # assignment, routing or disposition change) after the pointer was adopted.
  # That transition was stored with no election while the rail was absent, so
  # the pointer is already satisfied: it is canceled, which withdraws its wake.
  # Every other held action stays held. Returns the events whose canceled
  # actions still need their withdrawal executed.
  def resume_unloaded_rail_holds(txn) do
    for [id, family, org, event_id, work_item_id, admitted_at] <-
          Txn.q(
            txn,
            """
            SELECT a.id,a.family,a.org,a.eventId,json_extract(e.event,'$.workItemId'),e.admittedAt
            FROM row_reaction_actions a
            JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
            WHERE a.status='held' AND a.lastError LIKE ?1
            """,
            [@unloaded_marker <> "%"]
          ),
        Rules.reaction_family_loaded?(family) do
      now = System.system_time(:millisecond)

      if transitioned_since?(txn, org, work_item_id, admitted_at) do
        Txn.q(
          txn,
          "UPDATE row_reaction_actions SET status='canceled',lastError=NULL,updatedAt=?2 WHERE id=?1 AND status='held'",
          [id, now]
        )

        event(txn, org, event_id) |> elem(0)
      else
        Txn.q(
          txn,
          "UPDATE row_reaction_actions SET status='pending',lastError=NULL,updatedAt=?2 WHERE id=?1 AND status='held'",
          [id, now]
        )

        nil
      end
    end
    |> Enum.reject(&is_nil/1)
  end

  defp transitioned_since?(_txn, _org, nil, _admitted_at), do: false

  defp transitioned_since?(txn, org, work_item_id, admitted_at) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM row_reaction_events
      WHERE org=?1 AND admittedAt>?3 AND json_extract(event,'$.workItemId')=?2
        AND json_extract(event,'$.operation')='transition' LIMIT 1
      """,
      [org, work_item_id, admitted_at]
    ) == [[1]]
  end

  defp cancel_unplanned(txn, action, plan, at) do
    withdrawn = Map.put(action["plan"], "withdraw", plan && plan.withdraw)

    Txn.q(
      txn,
      "UPDATE row_reaction_actions SET plan=?2,status='canceled',updatedAt=?3 WHERE id=?1 AND status='pending'",
      [action["id"], JSON.encode!(withdrawn), at]
    )
  end

  def event(txn, org, id) do
    case Txn.q(txn, "SELECT event,facts FROM row_reaction_events WHERE org=?1 AND eventId=?2", [
           org,
           id
         ]) do
      [] -> nil
      [[event, facts]] -> {JSON.decode!(event), JSON.decode!(facts)}
    end
  end

  def actions(txn, org, event_id) do
    Txn.q(
      txn,
      "SELECT id,plan,status,result,lastError FROM row_reaction_actions INDEXED BY row_reaction_pending WHERE status IN ('pending','accepted','canceled','held') AND org=?1 AND eventId=?2 ORDER BY id",
      [org, event_id]
    )
    |> Enum.map(fn [id, plan, status, result, error] ->
      %{
        "id" => id,
        "plan" => JSON.decode!(plan),
        "status" => status,
        "result" => if(result, do: JSON.decode!(result)),
        "error" => error
      }
    end)
  end

  def action(txn, id) do
    case Txn.q(
           txn,
           "SELECT org,eventId,plan,status,result,lastError FROM row_reaction_actions WHERE id=?1",
           [id]
         ) do
      [[org, event_id, plan, status, result, error]] ->
        %{
          "id" => id,
          "org" => org,
          "event_id" => event_id,
          "plan" => JSON.decode!(plan),
          "status" => status,
          "result" => if(result, do: JSON.decode!(result)),
          "error" => error
        }

      [] ->
        nil
    end
  end

  def pending_events(txn) do
    # Assignment captures are inserted in writer order. Within a clock tie,
    # replay those occurrences in that order while keeping legacy ID ordering.
    Txn.q(txn, """
    SELECT DISTINCT e.event,e.facts FROM row_reaction_actions a INDEXED BY row_reaction_pending
    JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
    WHERE a.status='pending'
    ORDER BY e.admittedAt,
      CASE WHEN json_extract(e.event,'$.kind')='assignment_state_change' THEN e.rowid END,
      e.eventId
    """)
    |> Enum.map(fn [event, facts] -> {JSON.decode!(event), JSON.decode!(facts)} end)
  end

  @doc """
  Remove one explicitly selected generic capture with no retained obligations.

  Accepted actions can still own undelivered wakes or deduplication receipts.
  Keep every event with an action, regardless of status. Keep the selected
  event if a Recognition pointer refers to it or cannot be checked.
  """
  def prune_unreferenced_capture_in_txn(txn, org, event_id) do
    case Txn.q(
           txn,
           """
           DELETE FROM row_reaction_events
           WHERE org=?1 AND eventId=?2
             AND json_extract(event,'$.source.kind')='row_capture'
             AND json_extract(event,'$.kind') IN
               ('work_item_state_created','work_item_state_change','assignment_state_change')
             AND NOT EXISTS (
               SELECT 1 FROM row_reaction_actions a WHERE a.org=?1 AND a.eventId=?2
             )
             AND NOT EXISTS (
               SELECT 1 FROM pending_recognition p
               WHERE p.id=?2 OR p.version<>2 OR NOT json_valid(CAST(p.payload AS TEXT))
                 OR instr(CAST(p.payload AS TEXT),?2)>0
             )
           RETURNING eventId
           """,
           [org, event_id]
         ) do
      [[^event_id]] -> :pruned
      [] -> :retained
    end
  end

  def output_event(txn, wake_id) do
    case Txn.q(
           txn,
           """
           SELECT e.event,e.facts FROM row_reaction_actions a
           JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
           WHERE json_extract(a.result,'$.wake_id')=?1
           """,
           [wake_id]
         ) do
      [] -> nil
      [[event, facts]] -> {JSON.decode!(event), JSON.decode!(facts)}
      _ -> raise ArgumentError, "reaction output has multiple owners"
    end
  end

  def record(txn, action, status, result, at, error \\ nil) do
    Txn.q(
      txn,
      "UPDATE row_reaction_actions SET status=?2,result=?3,lastError=?4,attempts=attempts+1,updatedAt=?5 WHERE id=?1",
      [action["id"], status, JSON.encode!(result), error, at]
    )

    :ok
  end

  def id(identity), do: "reaction_" <> digest(identity)

  defp digest(value),
    do: :crypto.hash(:sha256, JSON.encode!(value)) |> Base.encode16(case: :lower)

  defp put_event(txn, event, facts) do
    Txn.q(
      txn,
      "INSERT INTO row_reaction_events(org,eventId,version,event,facts,admittedAt) VALUES(?1,?2,1,?3,?4,?5)",
      [event["org"], event["id"], JSON.encode!(event), JSON.encode!(facts), event["at"]]
    )
  end

  defp insert(txn, plan, status, result, at) do
    [org, family, event_id, slot] = plan.identity

    Txn.q(
      txn,
      """
      INSERT INTO row_reaction_actions(id,org,eventId,family,slot,plan,payloadDigest,status,result,updatedAt)
      VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
      """,
      [
        id(plan.identity),
        org,
        event_id,
        family,
        slot,
        JSON.encode!(plan),
        digest(plan.value),
        status,
        if(result, do: JSON.encode!(result)),
        at
      ]
    )
  end
end
