defmodule Tightbeam.RowReactions.Snapshot do
  @moduledoc false
  alias Tightbeam.{
    Assignments,
    DeliveryResponsibilities,
    Harness,
    HarnessProcess,
    Org,
    SessionReparent,
    Wakes,
    WakeStore
  }

  alias Tightbeam.DB.Txn

  # Top-level fact names exposed to reaction expressions. Fields below a name
  # belong to the event's runtime record projection.
  # Derived from the rule-fact catalog's row_reaction family
  # (priv/rule_facts.json).
  @fact_roots Tightbeam.RuleFactCatalog.row_reaction_roots()
  def fact_reference?(path), do: hd(String.split(path, ".", parts: 2)) in @fact_roots

  @assignment ~w(id holderKey workItemId reviewsAssignmentId openedBySession currentOpenerSessionKey openedByUser openedAt state outcome closedAt closingAttestId closedBySession closedByUser closedByProcess)
  def assignment(txn, id), do: one(txn, "assignments", @assignment, "id=?1", [id])

  def reopened_assignment(item, current_opener) do
    item
    |> Map.put("currentOpenerSessionKey", current_opener)
    |> Map.take(@assignment)
  end

  def attest(txn, id) do
    one(
      txn,
      "attests",
      ~w(id assignmentId kind verdictKind note bySession byUser ts waitId),
      "id=?1",
      [id]
    )
  end

  def work_item(txn, id),
    do: one(txn, "work_items", ~w(id ownerUserId state), "id=?1", [id])

  def harness_health_hold(txn, incident_id) do
    case Txn.q(
           txn,
           """
           SELECT i.id,i.harness,i.host,i.failureClass,i.state,i.openedAt,i.resolvedAt,
                  o.correlationId,
                  (SELECT s.ownerUserId FROM harness_health_members m
                   JOIN sessions s ON s.sessionKey=m.sessionKey
                   WHERE m.incidentId=i.id ORDER BY s.ownerUserId LIMIT 1)
           FROM harness_health_incidents i
           LEFT JOIN harness_health_observations o ON o.id=i.resolutionObservationId
           WHERE i.id=?1
           """,
           [incident_id]
         ) do
      [[id, harness, host, failure_class, state, opened_at, resolved_at, correlation, owner]] ->
        route_rows =
          Txn.q(
            txn,
            """
            WITH candidate_observations AS (
              SELECT o.correlationId,o.harness,o.host,o.failureClass,o.evidenceKind,
                     o.observedAt,o.id,
                     CASE
                       WHEN substr(o.correlationId,1,13)='harness-turn:'
                         AND instr(substr(o.correlationId,14),':') > 1
                         AND substr(
                               o.correlationId,
                               14,
                               instr(substr(o.correlationId,14),':') - 1
                             ) NOT GLOB '*[^0-9]*'
                       THEN CAST(
                              substr(
                                o.correlationId,
                                14,
                                instr(substr(o.correlationId,14),':') - 1
                              ) AS INTEGER
                            )
                       ELSE NULL
                     END AS turnSeq
              FROM harness_health_observations o
              WHERE o.incidentId=?1
                AND o.evidenceKind IN ('terminal-failure','authoritative-provider')
            ), routed_turn_observations AS (
              SELECT *
              FROM candidate_observations o
              WHERE o.evidenceKind='terminal-failure'
                 OR (
                   o.evidenceKind='authoritative-provider'
                   AND o.turnSeq IS NOT NULL
                   AND o.correlationId='harness-turn:' || o.turnSeq || ':' || o.failureClass
                 )
            )
            SELECT o.correlationId,o.harness,o.host,t.model
            FROM routed_turn_observations o
            LEFT JOIN turns t
              ON t.seq=o.turnSeq
             AND o.correlationId='harness-turn:' || t.seq || ':' || o.failureClass
            ORDER BY o.observedAt,o.id
            """,
            [incident_id]
          )

        compactor_routes =
          Txn.q(
            txn,
            """
            SELECT json_extract(event.detail,'$.recoveryRoute')
            FROM lifecycle_events event
            JOIN harness_health_observations observation
              ON observation.id=json_extract(event.detail,'$.observationId')
             AND observation.incidentId=event.subject
            WHERE event.subject=?1
              AND event.kind IN ('harness_health_incident_opened','harness_health_evidence_attached',
                                 'harness_health_recovery_route_renewed')
              AND event.id=(
                SELECT MAX(latest.id) FROM lifecycle_events latest
                WHERE latest.subject=event.subject
                  AND json_extract(latest.detail,'$.observationId')=observation.id
                  AND json_type(latest.detail,'$.recoveryRoute')='object'
              )
              AND observation.evidenceKind='authoritative-provider'
              AND observation.correlationId LIKE 'switch-compaction:%'
              AND json_type(event.detail,'$.recoveryRoute')='object'
            ORDER BY event.id
            """,
            [incident_id]
          )
          |> Enum.map(fn [json] -> JSON.decode!(json) end)

        routes =
          route_rows
          |> Enum.map(fn [_correlation, route_harness, route_host, model] ->
            %{
              "harness" => route_harness,
              "host" => route_host,
              "sharedAccount" => "shared",
              "model" => model
            }
          end)
          |> Kernel.++(compactor_routes)
          |> Enum.uniq()
          |> Enum.sort_by(&{&1["harness"], &1["host"], &1["sharedAccount"], &1["model"] || ""})

        key = {Harness.parse!(harness).id(), "shared", host}

        %{
          "id" => id,
          "harness" => harness,
          "host" => host,
          "failureClass" => failure_class,
          "state" => state,
          "openedAt" => opened_at,
          "resolvedAt" => resolved_at,
          "resolutionCorrelation" => correlation,
          "ownerUserId" => owner,
          "routes" => routes,
          "boundCompactionOnly" =>
            routes != [] and Enum.all?(routes, &is_binary(&1["accountId"])) and
              Txn.q(
                txn,
                "SELECT COUNT(*) FROM harness_health_observations WHERE incidentId=?1 AND evidenceKind IN ('authoritative-provider','terminal-failure')",
                [incident_id]
              ) == [[length(compactor_routes)]] and
              Txn.q(
                txn,
                """
                SELECT 1 FROM harness_health_observations
                WHERE incidentId=?1 AND evidenceKind IN ('authoritative-provider','terminal-failure')
                  AND correlationId NOT LIKE 'switch-compaction:%'
                LIMIT 1
                """,
                [incident_id]
              ) == [],
          "routesComplete" =>
            routes != [] and
              Enum.all?(routes, fn route ->
                is_binary(route["model"]) and route["model"] != ""
              end),
          "fencePresent" => HarnessProcess.parked_in_txn?(txn, key)
        }

      [] ->
        nil
    end
  end

  def current(txn, %{"kind" => kind, "workItemId" => id} = event, _recorded)
      when kind in [
             "work_item_observation",
             "work_item_state_change",
             "work_item_state_created",
             "work_item_modified",
             "work_item_current_state"
           ] do
    item =
      one(
        txn,
        "work_items",
        ~w(id title ownerUserId state deliveryOwnerSessionKey routingWakeId slateWakeId createdAt createdByUser createdBySession createdContextKnown),
        "id=?1",
        [id]
      )

    [[count]] =
      Txn.q(txn, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1 AND state='open'", [id])

    personal = if item, do: Org.personal_session_key(item["ownerUserId"])

    legacy_slate_prompt =
      case event do
        %{
          "historical" => true,
          "operation" => "assignment_closed",
          "source" => %{"kind" => "wake", "id" => wake_id}
        } ->
          case Wakes.get_in_txn(txn, wake_id) do
            %{prompt: prompt} -> prompt
            _ -> nil
          end

        _ ->
          nil
      end

    %{
      "work_item" => item,
      "legacy_slate_prompt" => legacy_slate_prompt,
      "open_assignment_count" => count,
      "work_item_slate_action_current" =>
        case item && Tightbeam.RowReactions.Store.output_event(txn, item["slateWakeId"]) do
          {source, _} -> source["id"] == event["id"]
          _ -> false
        end,
      "work_item_followthrough_enabled" => true,
      "work_item_supervision" => Tightbeam.RowReactions.WorkItemFollowthrough.route(txn, item),
      "work_item_wait_active" => Tightbeam.WorkItemWaits.active_in_txn?(txn, id),
      "has_assignments" =>
        Txn.q(txn, "SELECT 1 FROM assignments WHERE workItemId=?1 LIMIT 1", [id]) != [],
      "coverage_recipient" =>
        item && Tightbeam.WorkItemCoverage.recipient_in_txn(txn, id, event["coverage"] || %{}),
      "personal_session_key" => personal,
      "sessions" =>
        sessions(txn, [
          personal,
          item && item["deliveryOwnerSessionKey"],
          get_in(event, ["principal", "id"])
        ]),
      "configured_triage_deadline_ms" =>
        Application.get_env(:tightbeam, :work_item_triage_deadline_ms)
    }
  end

  def current(txn, %{"kind" => "assignment"} = event, _recorded) do
    terminal = event["terminal"]

    item =
      one(txn, "work_items", ~w(id ownerUserId deliveryOwnerSessionKey), "id=?1", [
        terminal["work_item_id"]
      ])

    delivery_owner = DeliveryResponsibilities.current_owner_in_txn(txn, terminal["work_item_id"])

    coordination_parent =
      SessionReparent.current_coordination_parent(txn, terminal["assignment_id"])

    assignment =
      one(txn, "assignments", ~w(currentOpenerSessionKey), "id=?1", [terminal["assignment_id"]])

    current_opener =
      (assignment && assignment["currentOpenerSessionKey"]) || terminal["opened_by_id"]

    personal = Org.personal_session_key(terminal["owner_user_id"])

    actor =
      case event["principal"] do
        %{"kind" => "session", "id" => key} -> key
        _ -> nil
      end

    keys = [
      actor,
      terminal["opened_by_id"],
      current_opener,
      terminal["child_session_key"],
      personal,
      delivery_owner && delivery_owner["accountableSessionKey"],
      coordination_parent
    ]

    %{
      "work_item" => item,
      "delivery_owner" => delivery_owner,
      "coordination_parent" => coordination_parent,
      "personal_session_key" => personal,
      "current_opener" => current_opener,
      "opener_responsibility" =>
        DeliveryResponsibilities.responsibility_in_txn(
          txn,
          current_opener,
          terminal["work_item_id"]
        ),
      "sessions" => sessions(txn, keys),
      "assignments" =>
        rows(txn, "assignments", @assignment, "workItemId=?1", [terminal["work_item_id"]])
    }
  end

  def current(
        txn,
        %{"kind" => "harness_health_hold", "source" => %{"id" => incident_id}},
        _recorded
      ) do
    %{"hold" => harness_health_hold(txn, incident_id)}
  end

  def current(txn, %{"kind" => kind} = event, _recorded)
      when kind in ["capacity_remaining_changed", "harness_recovered", "account_recovered"] do
    %{"sessions" => sessions(txn, [event["ownerMainSessionKey"]])}
  end

  def current(txn, %{"kind" => "harness_health_recovery_check"} = event, _recorded) do
    %{
      "hold" => harness_health_hold(txn, event["holdId"]),
      "recovery_check" =>
        Map.take(event, ~w(holdId cycleId route startedAt finishedAt outcome errorExcerpt))
    }
  end

  def current(txn, %{"kind" => "assignment_attest", "after" => after_event}, _recorded) do
    assignment_id = after_event["assignment"]["id"]
    context = assignment_context(txn, assignment_id)
    request_id = after_event["lateRequestId"]

    %{
      "assignment" => context.assignment,
      "work_item" => context.work_item,
      "assignment_owner_user_id" => context.owner_user_id,
      "personal_session_key" => context.personal_session_key,
      "process_notification_recipient" => context.process_notification_recipient,
      "sessions" => context.sessions,
      "request" => request(txn, request_id),
      "ruling_result_recipients" => ruling_result_recipients(txn, request_id)
    }
  end

  def current(txn, %{"kind" => kind, "after" => after_event} = event, _recorded)
      when kind in ["assignment_start", "assignment_state_change", "assignment_current_state"] do
    caller =
      case event do
        %{"kind" => "assignment_state_change", "principal" => %{"kind" => "session", "id" => id}} ->
          id

        _ ->
          nil
      end

    context = assignment_context(txn, after_event["assignment"]["id"], caller)

    %{
      "assignment" => context.assignment,
      "work_item" => context.work_item,
      "assignment_owner_user_id" => context.owner_user_id,
      "personal_session_key" => context.personal_session_key,
      "process_notification_recipient" => context.process_notification_recipient,
      "sessions" => context.sessions
    }
  end

  def current(txn, %{"kind" => "wake_delivery", "delivery" => delivery} = event, _recorded) do
    delivered = event["after"]

    root_id =
      if delivered["obligationNamespace"] == "terminal-child-owner-notification",
        do: delivered["wakeId"],
        else: delivered["obligationTarget"]

    root = wake(txn, root_id)
    roots = if root, do: [root], else: []
    sources = Enum.flat_map(roots, &terminal_sources(txn, &1))
    child = List.first(sources)

    child =
      if child,
        do:
          one(txn, "sessions", ~w(sessionKey state), "sessionKey=?1", [child["childSessionKey"]])

    attests =
      Enum.flat_map(sources, fn source ->
        parents =
          [delivery["sessionKey"], opener_session(txn, source)]
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()

        receipt_candidates_in_txn(txn, parents, source)
      end)

    %{
      "sessions" => sessions(txn, [delivery["sessionKey"], delivered["creatorSessionKey"]]),
      "assignments" =>
        rows(txn, "assignments", @assignment, "holderKey=?1", [delivery["sessionKey"]]),
      "attests" => attests,
      "wakes" => Enum.uniq_by([delivered | roots], & &1["wakeId"]),
      "terminal_sources" => sources,
      "child" => child,
      "parent_activity_at" =>
        Tightbeam.Supervision.holder_activity_in_txn(txn, delivery["sessionKey"])
    }
  end

  # A binary prefix range per candidate session uses the receipt index, so
  # unrelated lifetime progress is neither scanned nor materialized for each
  # pending handoff. The reminded session is always a candidate; the child's
  # recorded opener is one too, so its stopping note is found even though the
  # reminder was addressed to someone else (the work item's delivery owner).
  def receipt_candidates_in_txn(txn, parents, source) when is_list(parents) do
    prefix =
      "completion-handoff-action #{source["assignmentId"]} #{source["sourceKind"]} #{source["sourceToken"]} "

    upper = String.trim_trailing(prefix, " ") <> "!"

    Enum.flat_map(parents, fn parent ->
      rows(
        txn,
        "attests INDEXED BY row_reaction_receipt_candidates",
        ~w(id assignmentId kind bySession byUser ts note),
        """
        bySession=?1 AND kind='progress' AND note>=?2 AND note<?3
          AND EXISTS (SELECT 1 FROM assignments a
            WHERE a.id=attests.assignmentId AND a.workItemId IS ?4)
        """,
        [parent, prefix, upper, source["workItemId"]]
      )
    end)
    |> Enum.map(&Map.put(&1, "disposition", disposition(&1["note"])))
  end

  defp opener_session(txn, %{
         "assignmentId" => assignment_id,
         "openedByKind" => "session",
         "openedById" => id
       })
       when is_binary(id) do
    case Txn.q(txn, "SELECT currentOpenerSessionKey FROM assignments WHERE id=?1", [assignment_id]) do
      [[current]] when is_binary(current) -> current
      _ -> id
    end
  end

  defp opener_session(_txn, _source), do: nil

  def wake(txn, id) do
    row =
      one(
        txn,
        "wakes",
        ~w(wakeId sessionKey ownerUserId creatorSessionKey assignmentId origin obligationRef conditionKind conditionScope dueAt firedAt deliveredTurnSeq state prompt),
        "wakeId=?1",
        [id]
      )

    if row do
      {namespace, target} =
        case String.split(row["obligationRef"] || "", ":", parts: 2) do
          [namespace, target] -> {namespace, target}
          _ -> {nil, nil}
        end

      row |> Map.put("obligationNamespace", namespace) |> Map.put("obligationTarget", target)
    end
  end

  def assignment_context(txn, id, caller \\ nil) do
    assignment = assignment(txn, id)
    work_item = assignment && work_item(txn, assignment["workItemId"])

    {notification_session, notification_owner} =
      if assignment,
        do: Assignments.process_notification_recipient_in_txn(txn, id),
        else: {nil, nil}

    owner_user_id =
      (work_item && work_item["ownerUserId"]) || notification_owner ||
        assignment_owner_from_sessions(txn, assignment)

    process_recipient =
      if assignment && is_nil(assignment["openedBySession"]) &&
           is_nil(assignment["openedByUser"]) do
        %{
          "sessionKey" => notification_session || Org.personal_session_key(owner_user_id),
          "ownerUserId" => owner_user_id
        }
      end

    personal = if is_binary(owner_user_id), do: Org.personal_session_key(owner_user_id)

    keys =
      [
        assignment && assignment["holderKey"],
        assignment && assignment["currentOpenerSessionKey"],
        assignment && assignment["openedBySession"],
        personal,
        process_recipient && process_recipient["sessionKey"],
        caller
      ]
      |> Enum.filter(&is_binary/1)

    %{
      assignment: assignment,
      work_item: work_item,
      owner_user_id: owner_user_id,
      personal_session_key: personal,
      process_notification_recipient: process_recipient,
      sessions: sessions(txn, keys)
    }
  end

  defp assignment_owner_from_sessions(_txn, nil), do: nil

  defp assignment_owner_from_sessions(txn, assignment) do
    session_owner(txn, assignment["holderKey"]) || assignment["openedByUser"] ||
      session_owner(txn, assignment["openedBySession"])
  end

  defp session_owner(_txn, nil), do: nil

  defp session_owner(txn, key) do
    case Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [key]) do
      [[owner]] -> owner
      [] -> nil
    end
  end

  defp request(_txn, nil), do: nil

  defp request(txn, id) do
    one(
      txn,
      "decision_requests",
      ~w(id kind assignmentId raiserId raiserSessionKey ownerUserId status),
      "id=?1",
      [id]
    )
  end

  defp ruling_result_recipients(_txn, nil), do: []

  defp ruling_result_recipients(txn, id) do
    Txn.q(
      txn,
      """
      WITH candidates AS (#{WakeStore.condition_candidates_sql("'escalation-ruled'", "?1")})
      SELECT wakes.sessionKey,wakes.ownerUserId FROM candidates
      JOIN wakes ON wakes.wakeId=candidates.wakeId
      WHERE wakes.origin='process:tightbeam' AND wakes.sessionKey IS NOT NULL
      ORDER BY candidates.rid
      """,
      [id]
    )
    |> Enum.map(fn [session_key, owner] ->
      %{"sessionKey" => session_key, "ownerUserId" => owner}
    end)
  end

  # A receipt records the accountable actor's statement. Parsing does not
  # assert that a child was physically retired or select a cancellation policy.
  def disposition(note) when is_binary(note) do
    case Regex.run(
           ~r/\Acompletion-handoff-action ([^\s]+) ([^\s]+) ([^\s]+) (kept|parked|retired): (.+)\z/us,
           note,
           capture: :all_but_first
         ) do
      [assignment, source, token, action, detail] ->
        if String.trim(detail) != "",
          do: %{
            "assignmentId" => assignment,
            "sourceKind" => source,
            "sourceToken" => token,
            "action" => action,
            "detail" => detail
          }

      _ ->
        nil
    end
  end

  def disposition(_), do: nil

  defp terminal_sources(txn, row) do
    case Wakes.terminal_source_in_txn(txn, row["wakeId"]) do
      {:ok, source} ->
        [
          %{
            "wakeId" => row["wakeId"],
            "sourceKind" => source.source_kind,
            "sourceToken" => source.source_token,
            "assignmentId" => source.assignment_id,
            "workItemId" => source.work_item_id,
            "childSessionKey" => source.child_session_key,
            "ownerUserId" => source.owner_user_id,
            "outcome" => source.outcome,
            "terminalAt" => source.terminal_at,
            "openedByKind" => source.opened_by_kind,
            "openedById" => source.opened_by_id
          }
        ]

      _ ->
        []
    end
  end

  # Readable facts about the work for role-scoped rules, re-read at every
  # evaluation (admission and the check just before a delayed notice). Lists
  # are bounded so a long-lived assignment or work item cannot grow the
  # recorded facts without limit; the most recent entries are kept.
  @subtree_note_limit 32
  @subtree_list_limit 64
  @subtree_text_limit 2000

  def subtree_facts(txn, event, facts) do
    if Tightbeam.FeatureFlags.subtree_rules?() do
      case subtree_subject(event) do
        nil ->
          facts

        {assignment_id, work_item_id} ->
          put_subtree_facts(txn, facts, assignment_id, work_item_id)
      end
    else
      facts
    end
  end

  defp subtree_subject(%{"kind" => "assignment", "terminal" => %{} = terminal}),
    do: {terminal["assignment_id"], terminal["work_item_id"]}

  defp subtree_subject(%{"kind" => kind, "after" => %{"assignment" => %{"id" => id}}})
       when kind in ["assignment_attest", "assignment_start", "assignment_state_change", "assignment_current_state"],
       do: {id, nil}

  defp subtree_subject(%{"kind" => kind, "workItemId" => id})
       when kind in [
              "work_item_observation",
              "work_item_state_change",
              "work_item_state_created",
              "work_item_modified",
             "work_item_current_state"
            ],
       do: {nil, id}

  defp subtree_subject(_event), do: nil

  defp put_subtree_facts(txn, facts, assignment_id, work_item_id) do
    assignment = subtree_assignment(txn, assignment_id)
    work_item_id = (assignment && assignment.work_item_id) || work_item_id
    work_item = subtree_work_item(txn, work_item_id)
    delivery_owner = subtree_delivery_owner(txn, work_item_id)

    people = %{
      "holder" => subtree_person(txn, assignment && assignment.holder),
      "opener" => subtree_person(txn, assignment && assignment.opener),
      "delivery_owner" => subtree_person(txn, delivery_owner)
    }

    names = Map.new(people, fn {role, person} -> {role, person && person["name"]} end)
    # The anchor depends on each rule's scope, so the scope check supplies it.
    names = Map.put(names, "anchor", get_in(facts, ["names", "anchor"]))

    facts =
      if assignment,
        do: Map.put(facts, "assignment", Map.merge(facts["assignment"] || %{}, assignment.facts)),
        else: facts

    facts =
      if work_item,
        do: Map.put(facts, "work_item", Map.merge(facts["work_item"] || %{}, work_item)),
        else: facts

    facts
    |> Map.put("names", names)
    |> Map.put("people", people)
  end

  defp subtree_person(_txn, nil), do: nil

  defp subtree_person(txn, key), do: %{"session_key" => key, "name" => session_name(txn, key)}

  defp subtree_assignment(_txn, nil), do: nil

  defp subtree_assignment(txn, id) do
    case Txn.q(
           txn,
           """
           SELECT a.id,a.holderKey,COALESCE(a.currentOpenerSessionKey,a.openedBySession),a.workItemId,
                  COALESCE((SELECT effectKind FROM assignment_effects WHERE assignmentId=a.id),
                           CASE WHEN a.reviewsAssignmentId IS NULL THEN 'code' ELSE 'review' END)
           FROM assignments a WHERE a.id=?1
           """,
           [id]
         ) do
      [[id, holder, opener, work_item_id, effect_kind]] ->
        notes =
          recent_attests(
            txn,
            "note",
            "assignmentId=?1 AND note IS NOT NULL AND note<>''",
            [id],
            @subtree_note_limit
          )

        verdicts =
          recent_attests(
            txn,
            "verdictKind",
            "assignmentId=?1 AND kind='verdict' AND verdictKind IS NOT NULL",
            [id],
            @subtree_list_limit
          )

        %{
          holder: holder,
          opener: opener,
          work_item_id: work_item_id,
          facts: %{
            "id" => id,
            "effect_kind" => effect_kind,
            "is_review" => effect_kind == "review",
            "notes" => Enum.map(notes, &bounded_text/1),
            "verdicts" => verdicts
          }
        }

      [] ->
        nil
    end
  end

  defp subtree_work_item(_txn, nil), do: nil

  defp subtree_work_item(txn, id) do
    case Txn.q(txn, "SELECT id,title,state FROM work_items WHERE id=?1", [id]) do
      [[id, title, state]] ->
        artifacts =
          Txn.q(
            txn,
            """
            SELECT title,kind FROM (
              SELECT title,kind,createdAt,artifactId FROM artifacts WHERE workItemId=?1
              ORDER BY createdAt DESC,artifactId DESC LIMIT ?2
            ) ORDER BY createdAt,artifactId
            """,
            [id, @subtree_list_limit]
          )

        %{
          "id" => id,
          "title" => title,
          "state" => state,
          "artifact_titles" => Enum.map(artifacts, fn [title, _] -> bounded_text(title) end),
          "artifact_kinds" => artifacts |> Enum.map(fn [_, kind] -> kind end) |> Enum.uniq()
        }

      [] ->
        nil
    end
  end

  defp subtree_delivery_owner(_txn, nil), do: nil

  defp subtree_delivery_owner(txn, work_item_id) do
    case DeliveryResponsibilities.current_owner_in_txn(txn, work_item_id) do
      %{"accountableSessionKey" => key} when is_binary(key) ->
        key

      _ ->
        case Txn.q(txn, "SELECT deliveryOwnerSessionKey FROM work_items WHERE id=?1", [
               work_item_id
             ]) do
          [[key]] -> key
          _ -> nil
        end
    end
  end

  @doc false
  def session_name(_txn, nil), do: nil

  def session_name(txn, key) do
    case Txn.q(txn, "SELECT displayName FROM sessions WHERE sessionKey=?1", [key]) do
      [[name]] -> name
      _ -> nil
    end
  end

  # One column of the latest `limit` matching attests, oldest first.
  defp recent_attests(txn, column, where, params, limit) do
    Txn.q(
      txn,
      """
      SELECT value FROM (
        SELECT #{column} AS value,ts,rowid AS position FROM attests WHERE #{where}
        ORDER BY ts DESC,rowid DESC LIMIT #{limit}
      ) ORDER BY ts,position
      """,
      params
    )
    |> Enum.map(fn [value] -> value end)
  end

  defp bounded_text(text) when is_binary(text), do: String.slice(text, 0, @subtree_text_limit)
  defp bounded_text(text), do: text

  defp sessions(txn, keys),
    do:
      keys
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.flat_map(
        &rows(txn, "sessions", ~w(sessionKey ownerUserId state archetype), "sessionKey=?1", [&1])
      )

  defp one(txn, table, fields, where, params),
    do: List.first(rows(txn, table, fields, where, params))

  defp rows(txn, table, fields, where, params),
    do:
      Txn.q(txn, "SELECT #{Enum.join(fields, ",")} FROM #{table} WHERE #{where}", params)
      |> Enum.map(&Map.new(Enum.zip(fields, &1)))
end
