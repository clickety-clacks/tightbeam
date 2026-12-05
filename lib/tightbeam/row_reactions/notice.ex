defmodule Tightbeam.RowReactions.Notice do
  @moduledoc false
  alias Tightbeam.{DB, Escalation, EventLog, HarnessRecoveryNotice, NoticeBatcher, Wakes}
  alias Tightbeam.NoticeTransition
  alias Tightbeam.DB.Txn
  alias Tightbeam.RowReactions.{Reference, Store}

  @keys ~w(wake_id session_key owner_user_id origin prompt due_at target_gate creator_session_key assignment_id work_item_id obligation_ref condition_kind condition_scope sender_scheduled)a

  @review_rules ~w(ac6a-third-review-rejection ac6a-fourth-review-or-fix-round
                   agentic-engineering.ac6a-third-review-rejection
                   agentic-engineering.ac6a-fourth-review-or-fix-round)

  @queue_backlog_rules ~w(ac6a-queue-backlog agentic-engineering.ac6a-queue-backlog)
  @queue_rules @queue_backlog_rules ++ ~w(ac6a-sender-flood agentic-engineering.ac6a-sender-flood)

  @stretch_rules ~w(ac6a-unassigned-agent-turn agentic-engineering.ac6a-unassigned-agent-turn)

  def queue_backlog_rule?(name), do: name in @queue_backlog_rules

  def operational_rule?(name, "queued_turn"), do: name in @queue_rules
  def operational_rule?(name, "running_turn"), do: name in @stretch_rules
  def operational_rule?(_name, _domain), do: false

  def compatibility_rule?(name, call, domain) do
    name not in @review_rules and not operational_rule?(name, domain) and
      is_nil(filing_rule_notice_request_id(call))
  end

  def filing_rule_notice_request_id(%{
        transition: %{
          domain: "condition_fact",
          bindings: %{conditionKind: "decision-request-filed", decisionRequestId: request_id}
        },
        params: %{decision_request_id: request_id}
      })
      when is_binary(request_id),
      do: request_id

  def filing_rule_notice_request_id(_call), do: nil

  # The event and its accepted emissions commit together. The presence check
  # runs before election and only for an ordinary persisted follow-up.
  def settled_occurrence?(txn, ["recognition", _, nil, _] = source, position, transition) do
    owner = transition[:owner_user_id] || transition["owner_user_id"]
    event_id = compatibility_event_id(source ++ [position])

    if is_binary(owner) do
      Store.event(txn, owner, event_id) != nil
    else
      Txn.q(txn, "SELECT 1 FROM row_reaction_events WHERE eventId=?1 LIMIT 1", [event_id]) != []
    end
  end

  def settled_occurrence?(_txn, _source, _position, _transition), do: false

  def notice_occurrence(%Txn{notice_occurrence: {id, attempt, passes}}) do
    :ok = :counters.add(passes, 1, 1)
    ["recognition", id, attempt, :counters.get(passes, 1)]
  end

  def notice_occurrence(%Txn{}), do: ["evaluation", Tightbeam.Id.uuid4()]

  def schedule_compatibility_rule_in_txn(txn, name, call, resolved, input, occurrence) do
    {source, position, emission} = occurrence
    wake_id = rule_wake_id(name, resolved)

    if is_nil(wake_id) or
         Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1 AND origin=?2", [wake_id, input.origin]) ==
           [] do
      with_rule_output_savepoint(txn, fn ->
        # The compatibility family completes at scheduling. The wake and its
        # accepted receipt are visible together, including to older readers.
        input = Map.put(input, :wake_id, wake_id || "w_" <> Tightbeam.Id.uuid4())
        wake = Wakes.schedule_in_txn(txn, input)

        event =
          compatibility_event(
            call,
            source,
            position,
            wake.owner_user_id,
            input.due_at
          )

        Store.record_compatibility_notice(
          txn,
          event,
          name,
          resolved.rule_provenance,
          emission,
          input,
          wake
        )

        wake
      end)
    end
  end

  defp compatibility_event(call, source, position, owner, at) do
    transition = Map.get(call, :transition) || %{}
    occurrence = source ++ [position]

    %{
      "id" => compatibility_event_id(occurrence),
      "org" => Map.get(call, :predicate_owner_user_id) || owner || "legacy-unscoped",
      "kind" => "generic_rule_notice",
      "at" => at,
      "occurrence" => occurrence,
      "edge" => Atom.to_string(Map.get(call, :edge, :verb)),
      "verb" => call.verb,
      "principal" => transition[:principal] || transition["principal"] || Map.get(call, :origin),
      "source" => %{
        "kind" => transition[:domain] || transition["domain"] || "command",
        "id" => transition[:row_id] || transition["row_id"] || Enum.at(source, 1)
      }
    }
  end

  defp compatibility_event_id(occurrence) do
    digest = :crypto.hash(:sha256, JSON.encode!(occurrence)) |> Base.encode16(case: :lower)
    "generic-rule-notice:" <> digest
  end

  def schedule_filing_rule_in_txn(txn, request_id, rule_name, transition, input) do
    wake_id = rule_wake_id([rule_name, request_id])

    event = %{
      "id" => "decision-request-filed:" <> request_id,
      "org" => transition.owner_user_id,
      "kind" => "decision_request_filing_notice",
      "at" => input.due_at,
      "source" => %{"kind" => "condition_fact", "id" => transition.row_id},
      "decisionRequestId" => request_id
    }

    schedule_rule_in_txn(txn, event, rule_name, input, wake_id)
  end

  def schedule_review_rule_in_txn(txn, name, %{edge: :row_commit} = call, resolved, input)
      when name in @review_rules do
    {:handled,
     schedule_elected_rule_in_txn(txn, "review_rule_notice", name, call, resolved, input)}
  end

  def schedule_review_rule_in_txn(_txn, _name, _call, _resolved, _input), do: :not_applicable

  def schedule_operational_rule_in_txn(txn, name, call, resolved, input) do
    schedule_elected_rule_in_txn(txn, "operational_rule_notice", name, call, resolved, input)
  end

  defp schedule_elected_rule_in_txn(txn, kind, name, call, resolved, input) do
    wake_id = rule_wake_id(name, resolved) || "w_" <> Tightbeam.Id.uuid4()

    # Several source rows can elect the same notice. The existing wake ID
    # includes the recipient and identifies the single scheduling action.
    event =
      rule_event(
        call,
        kind,
        String.replace(kind, "_", "-") <> ":" <> wake_id,
        input.due_at
      )

    schedule_rule_in_txn(txn, event, name, input, wake_id)
  end

  defp rule_event(call, kind, id, at) do
    transition = call.transition

    %{
      "id" => id,
      "org" => call.predicate_owner_user_id,
      "kind" => kind,
      "at" => at,
      "source" => %{
        "kind" => transition[:domain] || transition["domain"],
        "id" => transition[:row_id] || transition["row_id"]
      }
    }
  end

  def request_unowned_stretch_in_txn(txn, name, call, evidence) when name in @stretch_rules do
    session_key = Map.get(call.params, :session_key)
    caller_origin = Map.get(call.params, :caller_origin)

    case List.keyfind(evidence, "session.unassigned_stretch_id", 0) do
      {_, stretch_id}
      when is_binary(session_key) and is_binary(caller_origin) and is_binary(stretch_id) and
             stretch_id != "" ->
        with_rule_output_savepoint(txn, fn ->
          case Escalation.request_unowned_agent_stretch_in_txn(
                 txn,
                 session_key,
                 caller_origin,
                 stretch_id
               ) do
            %{code: code, message: message} ->
              EventLog.lifecycle_in_txn(
                txn,
                "rule_notice_failed",
                name,
                "operator decision request failed (#{code}): #{message}"
              )

            request ->
              event =
                rule_event(
                  call,
                  "unowned_stretch_decision",
                  "unowned-stretch-decision:#{name}:#{request.id}",
                  request.raised_at
                )

              Store.record_rule_decision(txn, event, name, request, %{
                session_key: session_key,
                caller_origin: caller_origin,
                stretch_id: stretch_id
              })
          end

          :handled
        end)

      _ ->
        :not_applicable
    end
  end

  def request_unowned_stretch_in_txn(_txn, _name, _call, _evidence), do: :not_applicable

  def rule_wake_id(name, %{bound_session: session_key, idempotency_key: key})
      when is_binary(session_key) and is_binary(key),
      do: rule_wake_id([name, session_key, key])

  def rule_wake_id(_name, _resolved), do: nil

  defp rule_wake_id(parts) do
    digest = :crypto.hash(:sha256, Enum.intersperse(parts, "\0")) |> Base.encode16(case: :lower)
    "w_rule_" <> digest
  end

  defp schedule_rule_in_txn(txn, event, rule_name, input, wake_id) do
    # The wake is the delivery record, including when an older build wrote it.
    if Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1 AND origin=?2", [wake_id, input.origin]) ==
         [] do
      input = Map.put(input, :wake_id, wake_id)
      record_rule_in_txn(txn, event, rule_name, input)
    end
  end

  defp record_rule_in_txn(txn, event, rule_name, input) do
    with_rule_output_savepoint(txn, fn ->
      wake = Wakes.schedule_in_txn(txn, input)
      Store.record_scheduled_notice(txn, event, rule_name, input, wake)
      wake
    end)
  end

  defp with_rule_output_savepoint(txn, produce) do
    handoffs = Txn.handoff_checkpoint(txn)
    transitions = DB.take_row_commits(txn)
    Enum.each(transitions, &DB.record_row_commit(txn, &1))
    :ok = Txn.exec(txn, "SAVEPOINT schedule_rule_notice")

    try do
      output = produce.()
      :ok = Txn.exec(txn, "RELEASE schedule_rule_notice")
      output
    rescue
      error ->
        :ok = Txn.exec(txn, "ROLLBACK TO schedule_rule_notice")
        :ok = Txn.exec(txn, "RELEASE schedule_rule_notice")
        :ok = Txn.restore_handoffs(txn, handoffs)
        DB.take_row_commits(txn)
        Enum.each(transitions, &DB.record_row_commit(txn, &1))
        reraise error, __STACKTRACE__
    end
  end

  def synchronize(txn, %{"status" => "pending", "result" => %{"wake_id" => id}} = action, at) do
    case Wakes.get_in_txn(txn, id) do
      nil ->
        raise ArgumentError, "reaction output is missing"

      %{delivered_turn_seq: seq} when is_integer(seq) ->
        Store.record(
          txn,
          action,
          "accepted",
          Map.put(action["result"], "delivery", "delivered"),
          at
        )

      %{state: "canceled"} ->
        if Wakes.undelivered_notice_in_txn?(txn, id,
             consumer_unavailable:
               slate_reference?(get_in(action, ["plan", "value", "reference"]))
           ) do
          Store.record(
            txn,
            action,
            "pending",
            Map.put(action["result"], "delivery", "undelivered"),
            at
          )
        else
          Store.record(txn, action, "canceled", action["result"], at)
        end

      %{state: "fired"} ->
        Store.record(txn, action, "accepted", Map.put(action["result"], "delivery", "failed"), at)

      _ ->
        :ok
    end
  end

  def synchronize(_txn, _action, _at), do: :ok

  def execute(txn, %{"status" => "canceled", "result" => %{"wake_id" => id}} = action, at),
    do: withdraw_action(txn, id, action, at)

  def execute(
        txn,
        %{"status" => "pending", "plan" => %{"kind" => "cancel_notice", "value" => value}} =
          action,
        at
      ) do
    id = value["wake_id"]

    if is_binary(id) do
      withdraw(txn, id, value["withdraw"], at)
      Reference.clear(txn, value["reference"], id)
    end

    Store.record(txn, action, "accepted", %{"canceled_wake_id" => id}, at)
    :ok
  end

  def execute(_txn, %{"status" => state}, _at) when state != "pending", do: :ok

  def execute(
        txn,
        %{
          "status" => "pending",
          "plan" => %{"family" => "harness-recovery", "value" => recovery_notice}
        } = action,
        at
      )
      when is_map(recovery_notice) do
    [org, _family, event_id, _slot] = action["plan"]["identity"]

    {event, _facts} =
      Store.event(txn, org, event_id) || raise ArgumentError, "recovery event is missing"

    HarnessRecoveryNotice.admit_selected_recovery_in_txn(
      txn,
      action,
      recovery_notice,
      at,
      event["cycleRelease"] == true
    )
  end

  def execute(txn, action, at) do
    value = action["plan"]["value"]
    compact = compact_slate?(txn, action, value)

    prompt =
      if compact,
        do:
          "Work item #{value["work_item_id"]} still needs a disposition. The previous reminder exceeded the delivery limit. Read the item, then close or fail it, assign the next work, or record its real dependency wait.",
        else: render(txn, value, at)

    value = Map.put(value, "prompt", prompt)

    unless is_map(value) and is_binary(value["wake_id"]) and is_binary(value["prompt"]) and
             is_binary(value["origin"]) and is_binary(value["owner_user_id"]) and
             is_integer(value["due_at"]) and
             value["on_unavailable"] in ~w(schedule skip undelivered),
           do: raise(ArgumentError, "invalid reaction notice")

    available =
      is_binary(value["session_key"]) and
        Txn.q(
          txn,
          "SELECT 1 FROM sessions WHERE sessionKey=?1 AND ownerUserId=?2 AND state='active'",
          [value["session_key"], value["owner_user_id"]]
        ) == [[1]]

    cond do
      not available and value["on_unavailable"] == "undelivered" and
          get_in(action, ["result", "delivery"]) == "undelivered" ->
        # Retain the same incomplete intent and failed-attempt evidence. Only
        # a later reconciliation with an elected recipient may try delivery.
        :ok

      not available and value["on_unavailable"] == "skip" ->
        if id = get_in(action, ["result", "wake_id"]),
          do: withdraw(txn, id, action["plan"]["withdraw"], at)

        Store.record(txn, action, "canceled", action["result"], at)

      true ->
        input =
          Map.new(@keys, fn key -> {key, value[Atom.to_string(key)]} end)
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        input =
          if not available and value["on_unavailable"] == "undelivered",
            do: Map.put(input, :session_key, get_in(value, ["unavailable", "session_key"])),
            else: input

        # The durable address in an unavailable disposition is a record address,
        # not permission to deliver to another recipient.
        input = Map.put_new(input, :session_key, nil)
        id = get_in(action, ["result", "wake_id"]) || input.wake_id
        input = Map.put(input, :wake_id, id)

        wake =
          case Wakes.get_in_txn(txn, id) do
            nil ->
              # The typed reference is installed below. Do not publish an item
              # wait before that reference exists (or before the item-created notice).
              excluded = Tightbeam.WaitLinks.work_item_reminder_reference?(value["reference"])
              Wakes.schedule_in_txn(txn, Map.put(input, :wait_link_excluded, excluded))

            %{state: "pending", delivered_turn_seq: nil} = old ->
              revise(txn, old, input, action["result"])
              Wakes.get_in_txn(txn, id)

            %{state: "canceled", delivered_turn_seq: nil} ->
              if (available or value["on_unavailable"] == "schedule") and
                   get_in(action, ["result", "delivery"]) == "undelivered" do
                Wakes.retry_undelivered_notice_in_txn(txn, id, input, at,
                  paced: slate_reference?(value["reference"]),
                  consumer_unavailable: slate_reference?(value["reference"])
                )
              else
                raise ArgumentError, "reaction output identity is already terminal"
              end

            _ ->
              raise ArgumentError, "reaction output identity is already terminal"
          end

        reference =
          if wake.wake_id != id and slate_reference?(value["reference"]),
            do: Map.put(value["reference"], "expected", id),
            else: value["reference"]

        id = wake.wake_id
        replace_notice(txn, value["reference"], value["replace_wake_id"], id, at)
        Reference.put(txn, reference, id)
        input = Map.put(input, :wake_id, id)

        result =
          Map.merge(action["result"] || %{}, %{
            "wake_id" => id,
            "intent_wake_id" =>
              get_in(action, ["result", "intent_wake_id"]) ||
                get_in(action, ["result", "wake_id"]) || id,
            "delivery" => "queued",
            "compact_slate" => compact,
            "requested_due_at" => input.due_at,
            "emitted" => Map.new(input, fn {key, value} -> {Atom.to_string(key), value} end)
          })

        Store.record(txn, action, "pending", result, at)

        if not available and value["on_unavailable"] == "undelivered" do
          reason = get_in(value, ["unavailable", "reason"]) || "recipient unavailable"

          case Wakes.undeliverable_delivery_in_txn(txn, id, reason, at) do
            {:canceled, _} ->
              Store.record(
                txn,
                action,
                "pending",
                Map.put(result, "delivery", "undelivered"),
                at
              )

            _ ->
              raise ArgumentError, "undelivered reaction evidence was not persisted"
          end
        end
    end

    :ok
  end

  defp replace_notice(_txn, _reference, nil, _replacement, _at), do: :ok
  defp replace_notice(_txn, _reference, id, id, _at), do: :ok

  defp replace_notice(
         txn,
         %{"resource" => "work_item", "field" => "slateWakeId", "id" => item_id},
         old,
         replacement,
         at
       ) do
    case Wakes.get_in_txn(txn, old) do
      %{state: "pending", delivered_turn_seq: nil} ->
        command = %{
          wake_id: old,
          requester: %{kind: "process", id: "tightbeam:work-items"},
          reason_kind: "routing_bracket_satisfied",
          causal_source: %{kind: "routing_bracket", id: item_id},
          outcome: %{kind: "replacement", replacement_wake_id: replacement}
        }

        unless Wakes.cancel_in_txn(txn, command, fn -> at end),
          do: raise(WithdrawalRefused, wake_id: old)

      %{state: "canceled"} ->
        :ok

      _ ->
        raise ArgumentError, "reaction replacement is no longer pending"
    end
  end

  defp withdraw_action(txn, id, action, at) do
    withdraw(txn, id, action["plan"]["withdraw"], at)
    Reference.clear(txn, get_in(action, ["plan", "value", "reference"]), id)
  end

  def replay_in_txn(txn, action) do
    id = get_in(action, ["result", "wake_id"])
    wake = id && Wakes.get_in_txn(txn, id)
    expected = get_in(action, ["result", "emitted"]) || action["plan"]["value"]
    fields = ~w(prompt owner_user_id origin creator_session_key assignment_id work_item_id)a

    if wake && Enum.all?(fields, &(Map.get(wake, &1) == expected[Atom.to_string(&1)])) do
      {:ok, wake}
    else
      {:error,
       %{
         code: "terminal_notification_conflict",
         message: "existing wake does not match its recorded terminal action"
       }}
    end
  end

  defp render(_txn, %{"prompt" => prompt}, _at) when is_binary(prompt), do: prompt

  defp render(txn, %{"template" => template, "arguments" => arguments}, at) do
    values =
      Map.new(arguments, fn
        {key, %{"activity_at" => time}} -> {key, Tightbeam.Reminders.activity(time, at)}
        pair -> pair
      end)

    Tightbeam.Reminders.render(txn, template, values)
  end

  defp compact_slate?(txn, action, value) do
    slate_reference?(value["reference"]) and
      (get_in(action, ["result", "compact_slate"]) == true or
         Txn.q(
           txn,
           "SELECT 1 FROM lifecycle_events WHERE kind='notice_source_submission_too_large' AND subject=?1 LIMIT 1",
           [get_in(action, ["result", "wake_id"])]
         ) == [[1]])
  end

  defp slate_reference?(%{"resource" => "work_item", "field" => "slateWakeId"}), do: true
  defp slate_reference?(_), do: false

  defp revise(txn, old, input, result) do
    # A scheduler may defer an unchanged request while its recipient is busy.
    # Reconciliation changes that deadline only when the elected request changes.
    previous_due = if is_map(result), do: result["requested_due_at"]
    input = if previous_due == input.due_at, do: Map.put(input, :due_at, old.due_at), else: input

    changed =
      Enum.any?([:session_key, :prompt, :due_at], &(Map.fetch!(old, &1) != Map.fetch!(input, &1)))

    if changed do
      # Unclaimed batches must release their members before a pending source
      # changes; a turn that already owns the bytes is immutable.
      :ok = NoticeBatcher.readdress_source_in_txn(txn, old.wake_id)

      NoticeTransition.apply_in_txn(txn, :reschedule_source, [
        old.wake_id,
        input.session_key,
        input.prompt,
        input.due_at
      ])

      NoticeBatcher.record_policy_in_txn(txn, Wakes.get_in_txn(txn, old.wake_id))
      Wakes.schedule_changed_in_txn(txn, :wake_ready)
    end
  end

  defmodule WithdrawalRefused do
    defexception [:wake_id, message: "reaction withdrawal refused"]
  end

  defp raise_withdrawal_refusal(_, id), do: raise(WithdrawalRefused, wake_id: id)

  defp withdraw(txn, id, withdrawal, at) do
    case Wakes.get_in_txn(txn, id) do
      %{state: "canceled"} ->
        :ok

      %{delivered_turn_seq: seq} when is_integer(seq) ->
        :ok

      %{state: "pending"} ->
        command =
          if is_map(withdrawal) do
            %{
              wake_id: id,
              requester: %{kind: "process", id: withdrawal["requester_id"]},
              reason_kind: withdrawal["reason_kind"],
              causal_source: %{kind: withdrawal["source_kind"], id: withdrawal["source_id"]}
            }
          else
            %{
              wake_id: id,
              requester: %{kind: "process", id: "tightbeam:row-reactions"},
              reason_kind: "superseded",
              causal_source: %{kind: "wake", id: id}
            }
          end

        outcome =
          case withdrawal do
            %{
              "outcome" => %{
                "kind" => "disposition",
                "disposition_kind" => kind,
                "disposition_id" => source
              }
            } ->
              base = %{kind: "disposition", disposition_kind: kind, disposition_id: source}

              case get_in(withdrawal, ["outcome", "liveness_trigger"]) do
                %{"kind" => trigger_kind, "id" => trigger_id} ->
                  Map.put(base, :liveness_trigger, %{kind: trigger_kind, id: trigger_id})

                nil ->
                  base
              end

            _ ->
              {:ok, outcome} = Wakes.public_cancellation_outcome_in_txn(txn, command)
              outcome
          end

        unless Wakes.cancel_in_txn(txn, Map.put(command, :outcome, outcome), fn -> at end),
          do: raise_withdrawal_refusal(withdrawal, id)

      nil ->
        raise ArgumentError, "reaction output is missing"

      _ ->
        :ok
    end
  end
end
