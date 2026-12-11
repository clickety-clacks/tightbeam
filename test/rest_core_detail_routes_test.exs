defmodule Tightbeam.RestCoreDetailRoutesTest do
  use Tightbeam.TestCase, async: false

  setup do
    previous = Application.get_env(:tightbeam, :wait_links_enabled)
    Application.put_env(:tightbeam, :wait_links_enabled, true)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :wait_links_enabled),
        else: Application.put_env(:tightbeam, :wait_links_enabled, previous)
    end)

    :ok
  end

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{
    Archetypes,
    Artifacts,
    Assignments,
    DB,
    Devices,
    Escalation,
    EventLog,
    Gateway,
    Identity,
    Ledger,
    Model,
    Org,
    Projection,
    ReadMarkers,
    Schema,
    StateResources,
    StateVisibility,
    Wakes,
    WorkItems
  }

  alias Tightbeam.ClientE2E.WS
  alias Tightbeam.Firehose.{Hub, Publisher, Registry}
  alias Tightbeam.Wire.Router

  @r7_fields %{
    "work items" =>
      ~w(id title specRefName specRefSha256 isBug ownerUserId state failReason closeReason routingWakeId slateWakeId createdByUser createdBySession createdInTurnSeq createdContextKnown createdAt priority holders started attestCounts verdictCounts effectiveCommitRefs landings waiting running rowVersion),
    "assignments" =>
      ~w(id subject holderKey holderRole holderFallback openedByUser openedBySession openedAt state outcome closedAt closedByUser closedBySession closedByProcess closingAttestId revocationReason workItemId reviewsAssignmentId parentAssignmentId holderHarness holderProvider files effectKind derivedStatus fyi rowVersion),
    "wakes" =>
      ~w(wakeId sessionKey targetRole origin prompt consumer dueAt state createdAt firedAt reresolve reresolveSeed reresolveRung conditionKind conditionScope conditionAfterId firedBy creatorSessionKey workItemId assignmentId canceledAt targetGate class classElection deliveryRule digest summon deliveryStatus rowVersion waitOn),
    "turns" =>
      ~w(seq sessionKey messageId wakeId origin prompt roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness replyAttention status owner adapterGen requestRef error createdAt startedAt endedAt publishedAt triggerSource batchMemberCount rowVersion),
    "decision requests" =>
      ~w(id kind raiserId raiserSessionKey ownerUserId assignmentId expecterSessionKey expecterUserId lineageRung effortGeneration deadlineWakeId raisedAt deadlineAt statuteName question options context status decision rationale ruledBy ruledAt consumedAt withdrawnBy withdrawnReason withdrawnAt askedOfRole answer answeredBy answeredAt rowVersion),
    "sessions" =>
      ~w(sessionKey displayName kind orderIndex isBuiltIn adopted ownerUserId origin spawnedBy topologyParent handle archetype overrides identityName identityRevision harness provider model thinkingLevel modelContext host clearedThroughSeq state createdAt updatedAt mechanicalStatus runningModel capabilities fyi rowVersion),
    "roles" => ~w(name boundSessionKey ownerUserId createdAt updatedAt rowVersion),
    "devices" => ~w(deviceId userId claimedName status platform model createdAt rowVersion),
    "artifacts" =>
      ~w(artifactId kind title description createdBySession createdByProcess workItemId parentSession originPath contentSha256 recordedMessageId recordedTurnEvidence state home createdAt updatedAt rowVersion),
    "read markers" => ~w(userId scopeKey marker updatedAt rowVersion)
  }

  @nullable_fields %{
    "work items" =>
      ~w(specRefName specRefSha256 ownerUserId failReason closeReason routingWakeId slateWakeId createdByUser createdBySession createdInTurnSeq),
    "assignments" =>
      ~w(holderRole openedByUser openedBySession outcome closedAt closedByUser closedBySession closedByProcess closingAttestId revocationReason workItemId reviewsAssignmentId parentAssignmentId holderHarness holderProvider),
    "wakes" =>
      ~w(targetRole prompt firedAt reresolve reresolveSeed reresolveRung conditionKind conditionScope conditionAfterId firedBy creatorSessionKey workItemId assignmentId canceledAt class classElection deliveryRule deliveryStatus),
    "turns" =>
      ~w(messageId wakeId roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness owner adapterGen requestRef error startedAt endedAt publishedAt triggerSource batchMemberCount),
    "decision requests" =>
      ~w(raiserId raiserSessionKey ownerUserId assignmentId expecterSessionKey expecterUserId deadlineWakeId deadlineAt statuteName decision rationale ruledBy ruledAt consumedAt withdrawnBy withdrawnReason withdrawnAt askedOfRole answer answeredBy answeredAt context),
    "sessions" =>
      ~w(ownerUserId spawnedBy topologyParent handle identityName identityRevision provider model thinkingLevel modelContext host clearedThroughSeq overrides runningModel),
    "devices" => ~w(claimedName platform model),
    "artifacts" =>
      ~w(description createdBySession createdByProcess parentSession contentSha256 recordedMessageId home),
    "read markers" => ~w(marker)
  }

  @integer_fields %{
    "work items" => ~w(createdInTurnSeq createdAt priority rowVersion),
    "assignments" => ~w(openedAt closedAt rowVersion),
    "wakes" =>
      ~w(dueAt createdAt firedAt reresolveRung conditionAfterId canceledAt targetGate rowVersion),
    "turns" =>
      ~w(seq replyAttention adapterGen createdAt startedAt endedAt publishedAt batchMemberCount rowVersion),
    "decision requests" =>
      ~w(lineageRung effortGeneration raisedAt deadlineAt ruledAt consumedAt withdrawnAt answeredAt rowVersion),
    "sessions" => ~w(orderIndex clearedThroughSeq createdAt updatedAt rowVersion),
    "devices" => ~w(createdAt rowVersion),
    "artifacts" => ~w(createdAt updatedAt rowVersion),
    "read markers" => ~w(updatedAt rowVersion)
  }

  @boolean_fields %{
    "work items" => ~w(isBug createdContextKnown started running),
    "assignments" => ~w(holderFallback),
    "wakes" => ~w(digest summon),
    "turns" => [],
    "decision requests" => [],
    "sessions" => ~w(isBuiltIn adopted),
    "devices" => [],
    "artifacts" => [],
    "read markers" => []
  }

  @enum_domains %{
    {"work items", "state"} => ~w(open iceboxed closed failed),
    {"assignments", "state"} => ~w(open closed),
    {"assignments", "outcome"} => ~w(completed surrendered revoked),
    {"wakes", "state"} => ~w(pending fired canceled),
    {"wakes", "deliveryStatus"} => ~w(queued running delivered canceled failed failed_unknown),
    {"wakes", "reresolve"} => ~w(lineage),
    {"wakes", "firedBy"} => ~w(condition fallback),
    {"wakes", "classElection"} => ~w(sender classifier batcher),
    {"turns", "status"} => ~w(queued running delivered canceled failed failed_unknown),
    {"decision requests", "kind"} => ~w(statute effort agent),
    {"decision requests", "status"} =>
      ~w(open answered returned ruled consumed withdrawn superseded),
    {"sessions", "kind"} => ~w(main dm custom),
    {"sessions", "state"} => ~w(active retired),
    {"sessions", "mechanicalStatus"} => ~w(idle running),
    {"devices", "status"} => ~w(allowlisted pending denied),
    {"artifacts", "kind"} => ~w(spec report doc data other),
    {"artifacts", "recordedTurnEvidence"} => ~w(tool-call-observed session-concurrent none),
    {"artifacts", "state"} => ~w(in-workspace archived released)
  }

  setup do
    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-core-detail-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base_dir)
    :initialized = Identity.init!(base_dir)
    Archetypes.load!(base_dir)

    db = :"core_detail_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Hub, name: Hub})
    :ok = Schema.ensure_all(db)

    {:paired, admin_device} =
      Devices.pair(db, %{
        device_id: "core-admin-device",
        claimed_name: "Carla",
        platform: nil,
        model: nil
      })

    admin_session = ensure_main_session(db, "carla")

    work_item =
      WorkItems.__handle__(db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: nil,
        params: %{title: "Core detail fixture"}
      })

    assignment =
      Assignments.__handle__(db, "assign", %{
        verb: "assign",
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: admin_session.session_key,
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 60_000,
        params: %{
          subject: "Core detail assignment",
          idempotency_key: nil,
          reviews_assignment_id: nil,
          work_item_id: work_item.id,
          files: ["lib/tightbeam/wire/router.ex"]
        }
      })

    wake =
      Wakes.schedule(db, %{
        session_key: admin_session.session_key,
        origin: "user:carla",
        prompt: "Core detail wake",
        due_at: System.system_time(:millisecond) + 60_000,
        creator_session_key: admin_session.session_key,
        work_item_id: work_item.id,
        assignment_id: assignment.id
      })

    {:ok, turn_seq} =
      Ledger.enqueue(db, %{
        session_key: admin_session.session_key,
        message_id: "core-detail-message",
        origin: "user:carla",
        prompt: "Core detail turn",
        assignment_id: assignment.id,
        job_ref: work_item.id
      })

    decision_request_id = "dr_core_detail"
    effort_decision_request_id = "dr_core_detail_effort"
    agent_decision_request_id = "dr_core_detail_agent"
    now = System.system_time(:millisecond)

    {:ok, _rows} =
      DB.query(
        db,
        """
        INSERT INTO decision_requests
          (id, kind, raiserId, ownerUserId, raisedAt, deadlineAt, statuteName,
           actionKey, question, context, status)
        VALUES (?1, 'statute', 'user:carla', 'carla', ?2, ?3, 'core-detail',
                'read', 'Allow the read?', '{}', 'open')
        """,
        [decision_request_id, now, now + 60_000]
      )

    {:ok, _rows} =
      DB.query(
        db,
        """
        INSERT INTO decision_requests
          (id, kind, raiserId, ownerUserId, assignmentId, expecterSessionKey,
           lineageRung, effortGeneration, deadlineWakeId, raisedAt, deadlineAt,
           question, context, status)
        VALUES (?1, 'effort', 'process:tightbeam', 'carla', ?2, ?3,
                2, 1, ?4, ?5, ?6, 'Continue the effort?', '{}', 'open')
        """,
        [
          effort_decision_request_id,
          assignment.id,
          admin_session.session_key,
          wake.wake_id,
          now + 1,
          now + 60_001
        ]
      )

    {:ok, _rows} =
      DB.query(
        db,
        """
        INSERT INTO decision_requests
          (id, kind, raiserId, raiserSessionKey, ownerUserId,
           expecterSessionKey, expecterUserId, raisedAt, question, context,
           status, askedOfRole)
        VALUES (?1, 'agent', ?2, ?3, 'carla', ?3, 'carla', ?4,
                'Answer the agent?', '{}', 'open', 'coder:core-detail')
        """,
        [
          agent_decision_request_id,
          "session:#{admin_session.session_key}",
          admin_session.session_key,
          now + 2
        ]
      )

    artifact =
      Artifacts.record(db, %{
        principal: {:session, admin_session.session_key},
        session_key: admin_session.session_key,
        params: %{
          kind: "report",
          title: "Core detail report",
          origin_path: "reports/core-detail.md",
          work_item_id: work_item.id
        }
      })

    {:ok, true, %{marker: "cursor"}} =
      ReadMarkers.set(db, "carla", "core-scope", "cursor")

    catalog = %{
      {"testhost", "claude"} => [
        %{family: "fable", context: nil, efforts: ["medium"], provider: :anthropic}
      ]
    }

    opts = [
      db: db,
      base_dir: base_dir,
      handlers: %{},
      cli_token: "tbc_core_detail",
      firehose_hub: Hub,
      model_catalog: catalog,
      session_status: fn _ -> nil end
    ]

    on_exit(fn -> File.rm_rf!(base_dir) end)

    %{
      db: db,
      opts: opts,
      token: admin_device.token,
      admin_device: admin_device,
      admin_session: admin_session,
      work_item: work_item,
      assignment: assignment,
      wake: wake,
      turn_seq: turn_seq,
      decision_request_id: decision_request_id,
      decision_request_ids: %{
        statute: decision_request_id,
        effort: effort_decision_request_id,
        agent: agent_decision_request_id
      },
      artifact: artifact,
      catalog: catalog
    }
  end

  @tag :wait_links
  test "wait links use org asUser auth and bounded exact-record pages", ctx do
    path = "/api/work-items/#{ctx.work_item.id}/wait-links?asUser=carla&limit=1"
    response = get(ctx, path, "tbc_core_detail")
    assert response.status == 200
    page = JSON.decode!(response.resp_body)
    assert [edge] = page["items"]
    assert edge["from"] == %{"kind" => "work-item", "id" => ctx.work_item.id}
    assert is_integer(page["asOf"])
    assert is_integer(page["rowVersion"])
    assert page["truncated"]
    assert is_binary(page["nextCursor"])
    second = get(ctx, path <> "&cursor=" <> page["nextCursor"], "tbc_core_detail")
    assert second.status == 200
    assert [next] = JSON.decode!(second.resp_body)["items"]
    refute edge["id"] == next["id"]

    for {kind, id} <- [
          {"assignments", ctx.assignment.id},
          {"sessions", ctx.admin_session.session_key},
          {"decision-requests", ctx.decision_request_id}
        ] do
      response =
        get(
          ctx,
          "/api/#{kind}/#{URI.encode_www_form(id)}/wait-links?asUser=carla",
          "tbc_core_detail"
        )

      assert response.status == 200
      assert is_list(JSON.decode!(response.resp_body)["items"])
    end

    assert get(ctx, "/api/work-items/missing/wait-links?asUser=carla", "tbc_core_detail").status ==
             404

    assert get(ctx, path <> "&includeEnded=wrong", "tbc_core_detail").status == 400
    assert get(ctx, path <> "&cursor=wrong", "tbc_core_detail").status == 400
  end

  @tag :wait_links
  test "wait targets preserve fact scope and distinguish fallback from due time", ctx do
    wake =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.admin_session.session_key,
        origin: "user:carla",
        prompt: "Resume",
        due_at: System.system_time(:millisecond) + 60_000,
        condition_kind: "custom-ready",
        condition_scope: ctx.assignment.id,
        wait_reason: "Waiting for the recorded event",
        assignment_id: ctx.assignment.id
      })

    path = "/api/assignments/#{ctx.assignment.id}/wait-links?asUser=carla"
    response = get(ctx, path, "tbc_core_detail")
    assert response.status == 200
    edge = Enum.find(JSON.decode!(response.resp_body)["items"], &(&1["wakeId"] == wake.wake_id))
    assert edge["waitReason"] == "Waiting for the recorded event"
    assert edge["to"]["kind"] == "event"
    assert edge["to"]["scope"] == ctx.assignment.id
    assert [%{"kind" => "event"}, %{"kind" => "time", "role" => "fallback"}] = edge["waitOn"]
    detail = get(ctx, "/api/wakes/#{wake.wake_id}?asUser=carla", "tbc_core_detail")
    assert detail.status == 200

    assert JSON.decode!(detail.resp_body)["item"]["waitOn"] ==
             Enum.map(edge["waitOn"], &Map.delete(&1, "visible"))
  end

  @tag :wait_links
  test "wait links retain cycles and hidden targets and end the page explicitly", ctx do
    outsider_device(ctx)
    other = ensure_main_session(ctx.db, "outsider")

    for {session, reason} <- [
          {ctx.admin_session.session_key, "Waiting on this assignment"},
          {other.session_key, "Waiting on a record whose visibility changed"}
        ] do
      Wakes.schedule(ctx.db, %{
        session_key: session,
        origin: "process:tightbeam",
        prompt: "Resume",
        due_at: Wakes.no_deadline(),
        wait_mode: "dependency",
        wait_reason: reason,
        assignment_id: if(session == other.session_key, do: nil, else: ctx.assignment.id),
        resolver_kind: "assignment",
        resolver_id: ctx.assignment.id,
        predicate: %{"bindings" => %{"assignmentId" => ctx.assignment.id}}
      })
    end

    response =
      get(ctx, "/api/assignments/#{ctx.assignment.id}/wait-links?asUser=carla", "tbc_core_detail")

    assert response.status == 200
    page = JSON.decode!(response.resp_body)
    cycle = Enum.find(page["items"], &(&1["waitReason"] == "Waiting on this assignment"))
    assert cycle["to"]["id"] == ctx.assignment.id
    assert cycle["from"]["id"] == ctx.assignment.id
    assert page["nextCursor"] == nil
    refute page["truncated"]

    response =
      get(ctx, "/api/sessions/#{other.session_key}/wait-links?asUser=outsider", "tbc_core_detail")

    assert response.status == 200
    assert [hidden] = JSON.decode!(response.resp_body)["items"]
    assert hidden["to"] == %{"kind" => "assignment", "id" => nil, "visible" => false}
    assert hidden["waitReason"] == "Waiting on a record whose visibility changed"

    assert {:ok, %{limit: 50}} =
             Tightbeam.WaitLinks.request(%{"limit" => ["200"]}, "session", other.session_key)
  end

  @tag :wait_links
  test "work item summary tracks running turns and wake targets match committed events", ctx do
    path = "/api/work-items/#{ctx.work_item.id}"
    initial = JSON.decode!(get(ctx, path).resp_body)["item"]
    assert initial["waiting"]["time"]
    refute initial["running"]
    assert {:ok, turn} = Ledger.claim_next(ctx.db, ctx.admin_session.session_key, "wait-summary")
    running = JSON.decode!(get(ctx, path).resp_body)["item"]
    assert running["running"]
    assert running["rowVersion"] > initial["rowVersion"]
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    finished = JSON.decode!(get(ctx, path).resp_body)["item"]
    refute finished["running"]
    assert finished["rowVersion"] > running["rowVersion"]

    row = StateResources.query_wake(ctx.db, ctx.wake.wake_id)
    notice = Publisher.committed_notice("wake.scheduled", row, %{"wakeId" => ctx.wake.wake_id})
    detail = JSON.decode!(get(ctx, "/api/wakes/#{ctx.wake.wake_id}").resp_body)["item"]
    assert notice["payload"]["waitOn"] == detail["waitOn"]
    assert [%{"kind" => "time", "role" => "due"}] = detail["waitOn"]
  end

  @tag :wait_links
  test "ended wakes require explicit history and standing blocks retain their target", ctx do
    handlers = Gateway.handlers(%{db: ctx.db})
    wake_id = ctx.wake.wake_id

    assert {:accepted_in_txn, _, %{canceled: true}} =
             handlers["wake"].(%{
               verb: "wake",
               origin: "user:carla",
               principal: {:user, "carla"},
               session_key: nil,
               params: %{cancel_wake_id: wake_id}
             })

    path = "/api/assignments/#{ctx.assignment.id}/wait-links?asUser=carla"
    active = get(ctx, path, "tbc_core_detail")
    assert active.status == 200
    refute Enum.any?(JSON.decode!(active.resp_body)["items"], &(&1["wakeId"] == wake_id))
    history = get(ctx, path <> "&includeEnded=true", "tbc_core_detail")
    assert history.status == 200

    assert Enum.any?(
             JSON.decode!(history.resp_body)["items"],
             &(&1["wakeId"] == wake_id and &1["state"] == "canceled")
           )

    result =
      Assignments.__handle__(ctx.db, "attest", %{
        verb: "attest",
        origin: "session:" <> ctx.admin_session.session_key,
        principal: {:session, ctx.admin_session.session_key},
        session_key: nil,
        params: %{
          assignment_id: ctx.assignment.id,
          kind: "cannot-proceed",
          note: "Waiting for the opener"
        }
      })

    assert %{attest: %{kind: "cannot-proceed"}} = result
    response = get(ctx, path, "tbc_core_detail")
    assert response.status == 200

    block =
      Enum.find(JSON.decode!(response.resp_body)["items"], &(&1["kind"] == "cannot-proceed"))

    assert block["to"] == %{"kind" => "user", "id" => "carla", "visible" => true}
    assert block["state"] == "standing"
    item = JSON.decode!(get(ctx, "/api/work-items/#{ctx.work_item.id}").resp_body)["item"]
    assert "carla" in item["waiting"]["userIds"]
  end

  @tag :wait_links
  test "exact work item reads seek the primary key and scoped notices carry its id", ctx do
    {response, trace} =
      traced_get(ctx, "/api/work-items/#{ctx.work_item.id}?asUser=carla", "tbc_core_detail")

    assert response.status == 200

    sql =
      Enum.find_value(trace, fn
        {:sql_query, sql, _} -> if String.contains?(sql, "FROM work_items AS wi"), do: sql
        _ -> nil
      end)

    assert sql =~ "WHERE wi.id = ?1"
    refute sql =~ "?1 IS NULL OR"

    assert {:ok, plan} =
             DB.query(ctx.db, "EXPLAIN QUERY PLAN " <> sql, [
               ctx.work_item.id,
               1,
               "user",
               "carla",
               nil,
               nil,
               nil,
               nil,
               nil,
               nil,
               nil
             ])

    assert Enum.any?(plan, fn row -> String.contains?(List.last(row), "SEARCH wi") end)

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.admin_session.session_key,
        origin: "user:carla",
        prompt: "Resume",
        due_at: System.system_time(:millisecond) + 60_000,
        assignment_id: ctx.assignment.id,
        wait_reason: "Waiting for processing"
      })

    notice = Publisher.state_notice(ctx.db, %{verb: "wake", params: %{}}, wake)
    assert notice["refs"]["workItemId"] == ctx.work_item.id
    assert Hub.matches?(notice, %{"workItemId" => ctx.work_item.id})

    assert :ok =
             Hub.register(Hub, self(), %{
               mode: :subscribed,
               db: ctx.db,
               user_id: "carla",
               is_admin: true
             })

    assert :ok =
             Hub.subscribe(Hub, self(), "wait-records", %{
               "workItemId" => ctx.work_item.id,
               "classes" => ["wake.", "decision_request."]
             })

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)
               decision = Escalation.raw_by_id_in_txn(txn, ctx.decision_request_ids.effort)

               Publisher.committed_in_txn(txn, "decision_request.opened", decision, %{
                 "decisionRequestId" => decision.id
               })
             end)

    item_id = ctx.work_item.id

    assert_receive {:firehose_notice,
                    %{"class" => "wake.scheduled", "refs" => %{"workItemId" => ^item_id}}}

    assert_receive {:firehose_notice,
                    %{"class" => "decision_request.opened", "refs" => %{"workItemId" => ^item_id}}}
  end

  test "real reopen returns the canonical REST assignment and summary notice", ctx do
    law =
      Path.join(
        System.tmp_dir!(),
        "rest-reopen-reminder-law-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(law) end)

    Tightbeam.TerminalReactionFixture.load_work_items!(
      law,
      Map.keys(Gateway.handlers(%{db: ctx.db})),
      false
    )

    call = %{
      verb: "revoke-assignment",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{assignment_id: ctx.assignment.id, reason: "first REST close"}
    }

    closed = Assignments.__handle__(ctx.db, "revoke-assignment", call)
    assert closed.state == "closed"
    assert closed.revocationReason == "first REST close"
    closed_notice = Publisher.state_notice(ctx.db, call, closed)

    assert JSON.decode!(get(ctx, "/api/assignments/#{ctx.assignment.id}").resp_body)["item"] ==
             closed_notice["payload"]

    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: true})

    handlers =
      Tightbeam.Gateway.handlers(%{db: ctx.db, wake_tick_ms: 60_000, base_dir: System.tmp_dir!()})

    reopen = %{
      call
      | verb: "reopen-assignment",
        params: %{assignment_id: ctx.assignment.id, reason: "REST parity"}
    }

    assert {:ok, %{state: "open"}} = Tightbeam.Dispatch.dispatch(ctx.db, handlers, reopen)

    # The holder's reopen notice is a stored message, so its message.created
    # arrives alongside the canceled wake and the verb's own notices.
    notices =
      Stream.repeatedly(fn ->
        assert_receive {:firehose_notice, notice}
        :ok = Hub.delivered(Hub, self())
        notice
      end)
      |> Enum.reduce_while([], fn notice, seen ->
        seen = [notice | seen]
        if notice["class"] == "assignment.reopened", do: {:halt, seen}, else: {:cont, seen}
      end)
      |> Enum.group_by(& &1["class"])

    assert %{
             "wake.canceled" => [%{"payload" => canceled}],
             "message.created" => [%{"payload" => message}],
             "verb.accepted" => [_accepted],
             "assignment.reopened" => [%{"payload" => payload, "refs" => refs}],
             "work_item.updated" => [%{"payload" => work_item}]
           } = notices

    assert map_size(notices) == 5
    assert canceled["workItemId"] == ctx.work_item.id
    assert canceled["state"] == "canceled"
    assert message["sessionKey"] == ctx.assignment.holderKey
    assert message["messageType"] == "substrate"

    assert message["content"] ==
             "[assignment reopened: #{ctx.assignment.id} by user:carla — REST parity]"

    assert refs["assignmentId"] == ctx.assignment.id
    assert work_item["id"] == ctx.work_item.id
    assert work_item["holders"] == [ctx.assignment.holderKey]
    assert work_item["started"] == true
    assert is_map(work_item["attestCounts"])
    assert is_map(work_item["verdictCounts"])
    assert is_list(work_item["effectiveCommitRefs"])
    assert is_list(work_item["landings"])
    response = get(ctx, "/api/assignments/#{ctx.assignment.id}")
    assert response.status == 200
    assert JSON.decode!(response.resp_body)["item"] == payload
    assert payload["revocationReason"] == nil
    notice = %{"class" => "assignment.reopened", "payload" => payload, "refs" => refs}
    assert StateVisibility.visible?(ctx.db, notice, "carla", false)
    refute StateVisibility.visible?(ctx.db, notice, "unrelated-user", false)
    assert StateVisibility.visible?(ctx.db, notice, "admin", true)
    assert get(ctx, "/api/assignments/#{ctx.assignment.id}", "invalid-token").status == 401

    assert [%{priorOutcome: "revoked", reason: "REST parity"}] =
             Assignments.list_reopenings(ctx.db, ctx.assignment.id)

    second_call = put_in(call, [:params, :reason], "second REST close")
    second = Assignments.__handle__(ctx.db, "revoke-assignment", second_call)
    assert second.revocationReason == "second REST close"
    second_notice = Publisher.state_notice(ctx.db, second_call, second)

    assert JSON.decode!(get(ctx, "/api/assignments/#{ctx.assignment.id}").resp_body)["item"] ==
             second_notice["payload"]

    assert second_notice["payload"]["rowVersion"] > payload["rowVersion"]
    assert Assignments.__handle__(ctx.db, "revoke-assignment", second_call) == second
  end

  test "the closed nine-route inventory returns exact shared item bytes", ctx do
    cases = core_detail_cases(ctx)

    for %{resource: resource, path: path, item: item} <- cases do
      item_bytes = StateResources.encode_item(resource, item, ctx.catalog)
      response = get(ctx, path)

      assert response.status == 200, "#{path}: #{response.resp_body}"
      assert_application_headers(response)

      assert response.resp_body ==
               ~s({"schemaVersion":1,"resource":#{JSON.encode!(resource)},"item":#{item_bytes}})
    end
  end

  test "session collection returns ordered canonical items for a session token", ctx do
    outsider_device = outsider_device(ctx)
    outsider_session = ensure_main_session(ctx.db, "outsider")
    item = StateResources.session(outsider_session)
    item_bytes = StateResources.encode_item("sessions", item, ctx.catalog)

    collection = get(ctx, "/api/sessions", outsider_device.token)
    assert collection.status == 200
    assert_application_headers(collection)
    decoded_collection = JSON.decode!(collection.resp_body)
    assert decoded_collection["schemaVersion"] == 1
    assert decoded_collection["resource"] == "sessions"
    assert Enum.any?(decoded_collection["items"], &(&1["sessionKey"] == item["sessionKey"]))
    assert is_binary(decoded_collection["page"]["oldestCursor"])
    assert is_binary(decoded_collection["page"]["newestCursor"])
    assert decoded_collection["page"]["hasMoreBefore"] == false
    assert decoded_collection["page"]["hasMoreAfter"] == false
    assert collection.resp_body =~ item_bytes
    refute collection.resp_body =~ ctx.admin_session.session_key

    before_only_visible_session =
      get(
        ctx,
        "/api/sessions?before=" <> decoded_collection["page"]["oldestCursor"],
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert before_only_visible_session["items"] == []
    assert before_only_visible_session["page"]["hasMoreBefore"] == false

    detail = get(ctx, "/api/sessions/#{outsider_session.session_key}", outsider_device.token)
    assert detail.status == 200
    assert JSON.decode!(detail.resp_body)["item"] == item

    sibling_detail =
      get(ctx, "/api/sessions/#{ctx.admin_session.session_key}", outsider_session.cli_token)

    assert sibling_detail.status == 200

    session_collection = get(ctx, "/api/sessions", outsider_session.cli_token)
    session_items = JSON.decode!(session_collection.resp_body)["items"]
    assert Enum.any?(session_items, &(&1["sessionKey"] == item["sessionKey"]))
    assert Enum.any?(session_items, &(&1["sessionKey"] == ctx.admin_session.session_key))

    admin_collection = get(ctx, "/api/sessions", ctx.admin_device.token)
    assert admin_collection.status == 200
    admin_items = JSON.decode!(admin_collection.resp_body)["items"]
    assert Enum.any?(admin_items, &(&1["sessionKey"] == ctx.admin_session.session_key))
    assert Enum.any?(admin_items, &(&1["sessionKey"] == outsider_session.session_key))
  end

  test "session collection filters exact archetype sets and binds them to cursors", ctx do
    product_owner =
      Org.create(ctx.db, %{
        session_key: "agent:rest-product-owner",
        display_name: "REST product owner",
        owner_user_id: ctx.admin_device.user_id,
        origin: "user:#{ctx.admin_device.user_id}",
        archetype: "product-owner",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    coder =
      Org.create(ctx.db, %{
        session_key: "agent:rest-coder",
        display_name: "REST coder",
        owner_user_id: ctx.admin_device.user_id,
        origin: "user:#{ctx.admin_device.user_id}",
        archetype: "coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    product_owner_page =
      get(ctx, "/api/sessions?archetype=product-owner&limit=1", ctx.admin_device.token)

    assert product_owner_page.status == 200
    product_owner_body = JSON.decode!(product_owner_page.resp_body)

    assert Enum.map(product_owner_body["items"], & &1["sessionKey"]) == [
             product_owner.session_key
           ]

    assert Enum.all?(product_owner_body["items"], &(&1["archetype"] == "product-owner"))

    both_page =
      get(
        ctx,
        "/api/sessions?archetype=product-owner&archetype=coder&limit=1",
        ctx.admin_device.token
      )

    assert both_page.status == 200
    both_body = JSON.decode!(both_page.resp_body)

    assert Enum.all?(both_body["items"], &(&1["archetype"] in ["product-owner", "coder"]))

    both_sessions =
      get(
        ctx,
        "/api/sessions?archetype=product-owner&archetype=coder",
        ctx.admin_device.token
      )
      |> then(fn response -> JSON.decode!(response.resp_body)["items"] end)

    both_session_keys = Enum.map(both_sessions, & &1["sessionKey"])
    assert product_owner.session_key in both_session_keys
    assert coder.session_key in both_session_keys

    reversed_filter_cursor =
      get(
        ctx,
        "/api/sessions?archetype=coder&archetype=product-owner&limit=1&after=" <>
          URI.encode_www_form(both_body["page"]["newestCursor"]),
        ctx.admin_device.token
      )

    assert reversed_filter_cursor.status == 200

    unmatched = get(ctx, "/api/sessions?archetype=no-such-archetype", ctx.admin_device.token)

    assert unmatched.status == 200
    assert JSON.decode!(unmatched.resp_body)["items"] == []

    mismatched_cursor =
      get(
        ctx,
        "/api/sessions?archetype=coder&limit=1&after=" <>
          URI.encode_www_form(product_owner_body["page"]["newestCursor"]),
        ctx.admin_device.token
      )

    assert mismatched_cursor.status == 400
    assert JSON.decode!(mismatched_cursor.resp_body)["error"]["code"] == "invalid_cursor"
    assert get(ctx, "/api/sessions?state=active", ctx.admin_device.token).status == 400
  end

  test "session archetype filtering runs inside the existing REST visibility query", ctx do
    outsider = outsider_device(ctx)

    visible_product_owner =
      Org.create(ctx.db, %{
        session_key: "agent:visible-product-owner",
        display_name: "Visible product owner",
        owner_user_id: outsider.user_id,
        origin: "user:#{outsider.user_id}",
        archetype: "product-owner",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    hidden_product_owner =
      Org.create(ctx.db, %{
        session_key: "agent:hidden-product-owner",
        display_name: "Hidden product owner",
        owner_user_id: ctx.admin_device.user_id,
        origin: "user:#{ctx.admin_device.user_id}",
        archetype: "product-owner",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    {response, events} =
      traced_get(ctx, "/api/sessions?archetype=product-owner", outsider.token)

    assert response.status == 200
    items = JSON.decode!(response.resp_body)["items"]

    assert Enum.map(items, & &1["sessionKey"]) == [visible_product_owner.session_key]
    refute hidden_product_owner.session_key in Enum.map(items, & &1["sessionKey"])

    visibility_index = Enum.find_index(events, &(&1 == {:au4_visibility, "sessions"}))

    page_query_index =
      Enum.find_index(events, fn
        {:sql_query, sql, _params} -> String.contains?(sql, "FROM sessions")
        _ -> false
      end)

    assert is_integer(visibility_index)
    assert is_integer(page_query_index)
    assert visibility_index < page_query_index

    {page_sql, page_params} =
      Enum.find_value(events, fn
        {:sql_query, sql, params} ->
          if String.contains?(sql, "FROM sessions"), do: {sql, params}

        _ ->
          nil
      end)

    assert page_sql =~ "sessions.ownerUserId = ?"
    assert page_sql =~ "sessions.archetype = ?"
    assert outsider.user_id in page_params
    assert "product-owner" in page_params
    refute hidden_product_owner.session_key in page_params
  end

  test "REST and Firehose preserve unavailable historical session routes", ctx do
    key = ctx.admin_session.session_key
    detail_path = "/api/sessions/#{key}"

    ctx = %{
      ctx
      | opts: Keyword.put(ctx.opts, :session_status, &Gateway.session_status(&1, ctx.db))
    }

    refute Tightbeam.Harness.enabled_module("cursor")

    for {harness, provider} <- [
          {"Archive.Adapter+7", "Archive.Provider/1"},
          {"cursor", "Disabled.Provider/2"}
        ] do
      # Supply a retained row on the predecessor's restrictive schema. The
      # independent storage change owns removal of these SQL checks.
      assert :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=ON")

      try do
        query!(ctx.db, "UPDATE sessions SET harness=?, provider=? WHERE sessionKey=?", [
          harness,
          provider,
          key
        ])
      after
        assert :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=OFF")
      end

      detail = get(ctx, detail_path)
      assert detail.status == 200, detail.resp_body
      assert %{"item" => item} = JSON.decode!(detail.resp_body)
      assert %{"harness" => ^harness, "provider" => ^provider} = item

      capability = %{"supported" => false, "reason" => "resident harness is not enabled"}
      assert item["capabilities"]["setHarness"] == capability

      collection = get(ctx, "/api/sessions")
      assert collection.status == 200, collection.resp_body
      assert item in JSON.decode!(collection.resp_body)["items"]

      wire =
        Publisher.committed_notice(
          "session.updated",
          StateResources.query_session(ctx.db, key),
          %{}
        )
        |> Publisher.encode_wire_notice(ctx.catalog)

      assert JSON.decode!(wire)["payload"] == item
      assert wire =~ StateResources.encode_item("sessions", item)

      status = get(ctx, "/api/session-status?sessionKey=" <> URI.encode_www_form(key))
      assert status.status == 200, status.resp_body
      payload = JSON.decode!(status.resp_body)
      assert %{"harness" => ^harness, "provider" => ^provider} = payload["display"]
      assert %{"credentialKind" => nil} = payload["display"]
      assert payload["runtimeStatus"] == "unknown"
      assert payload["modelCatalog"] == %{"available" => false, "models" => []}
      assert payload["capabilities"]["setHarness"] == capability
      refute payload["capabilities"]["canChangeModel"]
    end
  end

  test "REST and Firehose preserve historical assistant harnesses and infer only known providers",
       ctx do
    key = ctx.admin_session.session_key
    path = "/api/sessions/#{key}/messages"

    fixtures =
      for {harness, model, expected_provider} <- [
            {"claude", nil, "anthropic"},
            {"cursor", nil, "cursor"},
            {"pi", "opencode-go/gpt-fixture", "opencode_go"},
            {"pi", "spark/model", nil},
            {"pi", "unqualified-model", nil},
            {"pi", nil, nil},
            {"Archive.Adapter+7", nil, nil},
            {nil, nil, nil}
          ] do
        {:appended, input} =
          Projection.append(ctx.db, %{session_key: key, role: "user", content: "Fixture input"})

        query!(
          ctx.db,
          """
          INSERT INTO turns(sessionKey,messageId,origin,prompt,harness,model,status,createdAt)
          VALUES (?, ?, 'process:fixture', 'Fixture input', ?, ?, 'delivered', 1000)
          """,
          [key, input.id, harness, model]
        )

        {:appended, reply} =
          Projection.append(ctx.db, %{
            session_key: key,
            role: "assistant",
            content: "Fixture reply",
            reply_to_message_id: input.id
          })

        {reply.id, harness, model, expected_provider}
      end

    collection = get(ctx, path <> "?limit=50&tail=true")
    assert collection.status == 200, collection.resp_body
    items = JSON.decode!(collection.resp_body)["items"]

    for {id, harness, model, provider} <- fixtures do
      detail = get(ctx, path <> "/" <> id)
      assert detail.status == 200, detail.resp_body
      assert %{"item" => item} = JSON.decode!(detail.resp_body)
      assert %{"harness" => ^harness, "model" => ^model, "provider" => ^provider} = item
      assert item in items

      row = StateResources.query_message(ctx.db, id)
      notice = Publisher.committed_notice("message.created", row, %{})
      wire = Publisher.encode_wire_notice(notice, ctx.catalog)
      assert JSON.decode!(wire)["payload"] == item
      assert wire =~ StateResources.encode_item("transcript messages", item)
    end

    for {harness, provider} <- [
          {"pi", "local_openai"},
          {"Archive.Adapter+7", "Archive.Provider/1"}
        ] do
      {id, _, _, nil} =
        Enum.find(fixtures, fn {_, stored, _, inferred} ->
          stored == harness and is_nil(inferred)
        end)

      row = Map.put(StateResources.query_message(ctx.db, id), :provider, provider)
      item = StateResources.message(row)
      assert item["provider"] == provider

      wire =
        Publisher.committed_notice("message.created", row, %{})
        |> Publisher.encode_wire_notice(ctx.catalog)

      assert wire =~ StateResources.encode_item("transcript messages", item)
    end
  end

  test "REST and Firehose fill sender for direct and historical human messages", ctx do
    device = outsider_device(ctx)
    session = ensure_main_session(ctx.db, "outsider")

    {:appended, historical} =
      Projection.append(ctx.db, %{
        session_key: session.session_key,
        role: "user",
        content: "historical human message without a stored sender"
      })

    :ok =
      Hub.register(Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: "outsider",
        is_admin: false
      })

    :ok =
      Hub.subscribe(Hub, self(), "human-sender-projection", %{
        "classes" => ["message.created"],
        "sessionKey" => session.session_key
      })

    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})

    post = Gateway.handlers(%{db: ctx.db})["post"]

    assert %{ack: "direct-human-post"} =
             post.(%{
               session_key: session.session_key,
               origin: "user:outsider",
               params: %{
                 content: "direct human post without sender metadata",
                 device_id: device.device_id,
                 client_message_id: "direct-human-post"
               }
             })

    assert_receive {:firehose_notice, %{"class" => "message.created", "payload" => live_message}}

    assert live_message["role"] == "user"
    assert live_message["sender"] == "user:outsider"
    assert live_message["clientMessageId"] == "direct-human-post"
    assert live_message["turnIncludesHuman"]
    direct_id = live_message["id"]
    :ok = Hub.delivered(Hub, self())

    assert {:ok, {:appended, empty_sender_message}} =
             DB.transaction(ctx.db, fn txn ->
               {:appended, message} =
                 Projection.append_in_txn(txn, %{
                   session_key: session.session_key,
                   role: "user",
                   content: "historical human message with an empty stored sender",
                   sender: ""
                 })

               Tightbeam.Firehose.Publisher.message_in_txn(txn, session.session_key, message)
               {:appended, message}
             end)

    assert_receive {:firehose_notice,
                    %{"class" => "message.created", "payload" => empty_sender_notice}}

    assert empty_sender_notice["id"] == empty_sender_message.id
    assert empty_sender_notice["sender"] == "user:outsider"
    :ok = Hub.delivered(Hub, self())

    assert {:ok, [[""]]} =
             DB.query(ctx.db, "SELECT sender FROM messages WHERE id=?1", [empty_sender_message.id])

    assert {:ok, [["user:outsider"]]} =
             DB.query(ctx.db, "SELECT sender FROM messages WHERE id=?1", [direct_id])

    history =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/messages?limit=20&tail=true",
        device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    historical_item = Enum.find(history["items"], &(&1["id"] == historical.id))
    empty_sender_item = Enum.find(history["items"], &(&1["id"] == empty_sender_message.id))
    direct_item = Enum.find(history["items"], &(&1["id"] == direct_id))

    assert historical_item["role"] == "user"
    assert historical_item["sender"] == "user:outsider"
    assert empty_sender_item["sender"] == "user:outsider"
    assert direct_item["sender"] == "user:outsider"
    assert direct_item["turnIncludesHuman"]

    detail =
      get(ctx, "/api/sessions/#{session.session_key}/messages/#{direct_id}", device.token)
      |> then(&JSON.decode!(&1.resp_body))

    assert detail["item"]["sender"] == "user:outsider"
    assert detail["item"]["turnIncludesHuman"]
    assert live_message["sender"] == detail["item"]["sender"]
  end

  test "fresh transcript history includes rail denials with full identity and order", ctx do
    session = ctx.admin_session
    origin = "session:#{session.session_key}"

    call = %{
      verb: "assign",
      origin: origin,
      principal: {:session, session.session_key},
      session_key: session.session_key,
      params: %{}
    }

    rule_error = fn rule ->
      %{
        code: "rule_denied",
        rule: rule,
        edge: "verb",
        reason: "blocked",
        script_exit_class: "denied",
        ref: "sample-ref",
        producer: nil,
        identity_manifest_sha: String.duplicate("a", 64),
        message: "sample rule denial"
      }
    end

    live_samples =
      for index <- 1..2 do
        payload = rule_error.("sample-rule-#{index}")

        [_, live_frame] = Publisher.denied_notices(call, payload)
        {payload, live_frame}
      end

    first_live_timestamp = live_samples |> hd() |> elem(1) |> Map.fetch!("occurredAt")
    event_timestamp = first_live_timestamp - 1_000

    {:appended, before_message} =
      Projection.append(ctx.db, %{
        session_key: session.session_key,
        role: "user",
        content: "before refusal",
        timestamp: event_timestamp - 1_000,
        attachments: []
      })

    source_payloads =
      for {payload, _live_frame} <- live_samples do
        {:ok, event_id} =
          DB.transaction(ctx.db, fn txn ->
            EventLog.append_event_in_txn(
              txn,
              "denied",
              "assign",
              origin,
              session.session_key,
              JSON.encode!(payload),
              {:session, session.session_key},
              event_timestamp
            )
          end)

        {event_id, payload}
      end

    event_ids = Enum.map(source_payloads, &elem(&1, 0))

    expected_payloads =
      Enum.map(live_samples, fn {_payload, live_frame} -> live_frame["payload"] end)

    expected_principal = "session:#{session.session_key}"
    legacy_payload = rule_error.("legacy-rule")
    [_, legacy_live_frame] = Publisher.denied_notices(call, legacy_payload)

    {:ok, legacy_event_id} =
      DB.transaction(ctx.db, fn txn ->
        EventLog.append_event_in_txn(
          txn,
          "denied",
          "assign",
          origin,
          session.session_key,
          JSON.encode!(legacy_payload),
          {:session, session.session_key},
          event_timestamp + 500
        )
      end)

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE events SET payload=?1 WHERE id=?2", [
               JSON.encode!(legacy_payload),
               legacy_event_id
             ])

    denials = EventLog.rail_denials_for_session(ctx.db, session.session_key)

    all_event_ids = event_ids ++ [legacy_event_id]

    assert Enum.map(denials, & &1.id) == all_event_ids

    assert Enum.map(denials, & &1.ts) == [
             event_timestamp,
             event_timestamp,
             event_timestamp + 500
           ]

    assert Enum.map(denials, & &1.verb) == ["assign", "assign", "assign"]

    assert Enum.map(denials, & &1.origin) == [origin, origin, origin]

    assert Enum.map(denials, & &1.principal) == [
             expected_principal,
             expected_principal,
             expected_principal
           ]

    assert Enum.map(denials, & &1.rule) == ["sample-rule-1", "sample-rule-2", "legacy-rule"]
    assert Enum.map(denials, & &1.payload) == expected_payloads ++ [legacy_live_frame["payload"]]

    assert Enum.map(denials, & &1.after_message_seq) == [
             before_message.seq,
             before_message.seq,
             nil
           ]

    {:appended, after_message} =
      Projection.append(ctx.db, %{
        session_key: session.session_key,
        role: "assistant",
        content: "after refusal",
        timestamp: event_timestamp + 3_000,
        attachments: []
      })

    history =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/messages?limit=20&tail=true",
        ctx.admin_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    rail_denials = history["railDenials"]

    assert Enum.map(rail_denials, & &1["id"]) == Enum.map(all_event_ids, &"rail:#{&1}")

    assert Enum.map(rail_denials, & &1["sessionKey"]) == [
             session.session_key,
             session.session_key,
             session.session_key
           ]

    assert Enum.map(rail_denials, & &1["principal"]) == [
             "session:#{session.session_key}",
             "session:#{session.session_key}",
             "session:#{session.session_key}"
           ]

    assert Enum.map(rail_denials, & &1["origin"]) == [origin, origin, origin]
    assert Enum.map(rail_denials, & &1["verb"]) == ["assign", "assign", "assign"]

    assert Enum.map(rail_denials, & &1["rule"]) == [
             "sample-rule-1",
             "sample-rule-2",
             "legacy-rule"
           ]

    assert Enum.map(rail_denials, & &1["occurredAt"]) == [
             event_timestamp,
             event_timestamp,
             event_timestamp + 500
           ]

    assert Enum.map(rail_denials, & &1["payload"]) ==
             expected_payloads ++ [legacy_live_frame["payload"]]

    assert Enum.map(rail_denials, & &1["afterMessageSeq"]) == [
             before_message.seq,
             before_message.seq,
             before_message.seq
           ]

    assert Enum.map(rail_denials, & &1["order"]["afterMessageSeq"]) == [
             before_message.seq,
             before_message.seq,
             before_message.seq
           ]

    assert Enum.map(rail_denials, & &1["order"]["occurredAt"]) == [
             event_timestamp,
             event_timestamp,
             event_timestamp + 500
           ]

    assert Enum.map(rail_denials, & &1["order"]["eventId"]) == all_event_ids

    for {{_source_payload, live_frame}, history_denial} <-
          Enum.zip(live_samples, Enum.take(rail_denials, 2)) do
      assert live_frame["payload"]["verb"] == "assign"
      assert live_frame["payload"]["scriptExitClass"] == "denied"
      assert live_frame["payload"]["identityManifestSha"] == String.duplicate("a", 64)
      assert history_denial["sessionKey"] == live_frame["refs"]["sessionKey"]
      assert history_denial["origin"] == live_frame["refs"]["origin"]
      assert history_denial["principal"] == live_frame["refs"]["principal"]
      assert history_denial["verb"] == live_frame["payload"]["verb"]
      assert history_denial["rule"] == live_frame["payload"]["rule"]
      assert history_denial["payload"] == live_frame["payload"]
      assert abs(history_denial["occurredAt"] - live_frame["occurredAt"]) <= 2_000
    end

    assert List.last(rail_denials)["payload"] == legacy_live_frame["payload"]

    items = Map.new(history["items"], &{&1["id"], &1})
    first_denial_at = hd(rail_denials)["occurredAt"]
    assert items[before_message.id]["at"] < first_denial_at
    assert first_denial_at < items[after_message.id]["at"]
  end

  test "denials belong to one message page and remain reachable by paging back", ctx do
    session =
      Org.create(ctx.db, %{
        session_key: "denial-pages-#{System.unique_integer([:positive])}",
        display_name: "Denial pages",
        kind: "custom",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable"),
        host: "testhost"
      })

    session_key = session.session_key
    start_at = System.system_time(:millisecond) - 100_000

    messages =
      for index <- 1..6 do
        {:appended, message} =
          Projection.append(ctx.db, %{
            session_key: session_key,
            role: "user",
            content: "page message #{index}",
            timestamp: start_at + index * 1_000,
            attachments: []
          })

        message
      end

    denial = fn rule, timestamp, after_seq ->
      payload = %{"rule" => rule, "reason" => "blocked"}
      payload = if after_seq, do: Map.put(payload, "afterMessageSeq", after_seq), else: payload

      {:ok, id} =
        DB.transaction(ctx.db, fn txn ->
          EventLog.append_event_in_txn(
            txn,
            "denied",
            "assign",
            "session:#{session_key}",
            session_key,
            JSON.encode!(payload),
            {:session, session_key},
            timestamp
          )
        end)

      # The live writer stamps the latest sequence. Recreate historical rows
      # with their original placement metadata for this paging regression.
      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE events SET payload = ?1 WHERE id = ?2", [
                 JSON.encode!(payload),
                 id
               ])

      "rail:#{id}"
    end

    oldest = denial.("before-first", start_at, nil)
    middle = denial.("middle", start_at + 3_500, nil)
    explicit = denial.("explicit", start_at + 5_500, Enum.at(messages, 2).seq)
    newest = denial.("newest", start_at + 7_000, nil)

    page = fn suffix ->
      conn =
        get(
          ctx,
          "/api/sessions/#{session_key}/messages?limit=2" <> suffix,
          ctx.admin_device.token
        )

      assert conn.status == 200, conn.resp_body
      JSON.decode!(conn.resp_body)
    end

    latest = page.("&tail=true")
    middle_page = page.("&before=" <> latest["page"]["oldestCursor"])
    earliest = page.("&before=" <> middle_page["page"]["oldestCursor"])

    assert Enum.map(latest["items"], & &1["seq"]) == Enum.map(Enum.take(messages, -2), & &1.seq)

    assert Enum.map(middle_page["items"], & &1["seq"]) ==
             Enum.map(Enum.slice(messages, 2, 2), & &1.seq)

    assert Enum.map(earliest["items"], & &1["seq"]) == Enum.map(Enum.take(messages, 2), & &1.seq)

    assert Enum.map(latest["railDenials"], &{&1["id"], &1["afterMessageSeq"]}) ==
             [{newest, List.last(messages).seq}]

    assert Enum.map(middle_page["railDenials"], & &1["id"]) == [middle, explicit]
    assert Enum.map(earliest["railDenials"], & &1["id"]) == [oldest]

    assert Enum.map(earliest["railDenials"], & &1["afterMessageSeq"]) == [hd(messages).seq]

    assert Enum.map(middle_page["railDenials"], & &1["afterMessageSeq"]) ==
             [Enum.at(messages, 2).seq, Enum.at(messages, 2).seq]

    assert Enum.map(latest["railDenials"], & &1["afterMessageSeq"]) ==
             [List.last(messages).seq]

    assert earliest["page"]["hasMoreBefore"] == false

    assert Enum.sort(
             Enum.flat_map([latest, middle_page, earliest], fn p ->
               Enum.map(p["railDenials"], & &1["id"])
             end)
           ) == Enum.sort([oldest, middle, explicit, newest])

    assert page.("&before=" <> earliest["page"]["oldestCursor"])["railDenials"] == []
  end

  test "page denial placement remains bounded on a long generated transcript", ctx do
    session =
      Org.create(ctx.db, %{
        session_key: "denial-scale-#{System.unique_integer([:positive])}",
        display_name: "Denial scale",
        kind: "custom",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable"),
        host: "testhost"
      })

    session_key = session.session_key
    start_at = System.system_time(:millisecond) - 100_000_000

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 75000)
               INSERT INTO messages (id, sessionKey, role, content, timestamp, llmVisibleMessageId)
               SELECT 'scale-message-' || x, ?1, 'user', 'scale', ?2 + x * 1000,
                 'scale-message-' || x FROM n
               """,
               [session_key, start_at]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 300)
               INSERT INTO events (ts, kind, verb, origin, principal, sessionKey, payload)
               SELECT ?2 + (x * 250 - 100) * 1000, 'denied', 'assign', ?1,
                 ?1, NULL, '{"rule":"scale"}' FROM n
               """,
               ["session:" <> session_key, start_at]
             )

    page_messages = fn offset ->
      {:ok, rows} =
        DB.query(
          ctx.db,
          "SELECT seq, timestamp FROM messages WHERE sessionKey = ?1 ORDER BY seq LIMIT 5 OFFSET ?2",
          [session_key, offset]
        )

      Enum.map(rows, fn [seq, timestamp] -> %{seq: seq, timestamp: timestamp} end)
    end

    latest_messages = page_messages.(74_995)
    deep_messages = page_messages.(49_897)

    started = System.monotonic_time(:microsecond)

    latest_denials =
      EventLog.rail_denials_for_session_page(ctx.db, session_key, latest_messages, true)

    latest_us = System.monotonic_time(:microsecond) - started

    started = System.monotonic_time(:microsecond)

    deep_denials =
      EventLog.rail_denials_for_session_page(ctx.db, session_key, deep_messages, true)

    deep_us = System.monotonic_time(:microsecond) - started

    IO.puts(
      "denial page scale: 75000 messages, 300 denials, newest=#{latest_us}us deep=#{deep_us}us"
    )

    assert latest_denials == []
    assert Enum.map(deep_denials, & &1.rule) == ["scale"]
    assert hd(deep_denials).after_message_seq == Enum.at(deep_messages, 2).seq
  end

  test "actor history includes keyed and NULL-key rule denials routed by principal", ctx do
    actor = ctx.admin_session
    actor_origin = "agent:history-routing-fixture"
    actor_principal = {:session, actor.session_key}
    actor_principal_ref = "session:#{actor.session_key}"

    target =
      Org.create(ctx.db, %{
        session_key: "denial-target-#{System.unique_integer([:positive])}",
        display_name: "Denial target",
        kind: "custom",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable"),
        host: "testhost"
      })

    rule_error = fn rule ->
      %{
        code: "rule_denied",
        rule: rule,
        edge: "verb",
        reason: "blocked",
        script_exit_class: "denied",
        ref: "history-routing-fixture",
        producer: nil,
        identity_manifest_sha: String.duplicate("b", 64),
        message: "sample rule denial"
      }
    end

    append_denial = fn call, error, ts ->
      DB.transaction(ctx.db, fn txn ->
        EventLog.append_event_in_txn(
          txn,
          "denied",
          call.verb,
          call.origin,
          call.session_key,
          JSON.encode!(error),
          call.principal,
          ts
        )
      end)
    end

    actor_call = %{
      verb: "attest",
      origin: actor_origin,
      principal: actor_principal,
      session_key: nil,
      params: %{}
    }

    actor_error = rule_error.("actor-rule")
    [_, actor_live_frame] = Publisher.denied_notices(actor_call, actor_error)
    assert actor_live_frame["refs"]["principal"] == actor_principal_ref
    refute Map.has_key?(actor_live_frame["refs"], "sessionKey")

    now = System.system_time(:millisecond)
    {:ok, actor_event_id} = append_denial.(actor_call, actor_error, now)

    keyed_actor_dispatch_call = %{
      actor_call
      | verb: "dispatch",
        session_key: target.session_key,
        params: %{session_key: target.session_key}
    }

    keyed_actor_dispatch_error = rule_error.("actor-dispatch-rule")

    [_, keyed_actor_dispatch_live_frame] =
      Publisher.denied_notices(keyed_actor_dispatch_call, keyed_actor_dispatch_error)

    assert keyed_actor_dispatch_live_frame["refs"]["sessionKey"] == target.session_key
    assert keyed_actor_dispatch_live_frame["refs"]["principal"] == actor_principal_ref

    assert Hub.matches?(keyed_actor_dispatch_live_frame, %{
             "classes" => ["rail.denied"],
             "sessionKey" => target.session_key
           })

    refute Hub.matches?(keyed_actor_dispatch_live_frame, %{
             "classes" => ["rail.denied"],
             "sessionKey" => actor.session_key
           })

    {:ok, keyed_actor_dispatch_event_id} =
      append_denial.(keyed_actor_dispatch_call, keyed_actor_dispatch_error, now + 1)

    no_rule_call = %{actor_call | verb: "unknown-cli-command"}
    no_rule_error = %{code: "unknown_verb"}
    [no_rule_live_frame] = Publisher.denied_notices(no_rule_call, no_rule_error)
    assert no_rule_live_frame["class"] == "verb.denied"

    {:ok, no_rule_event_id} = append_denial.(no_rule_call, no_rule_error, now + 2)

    actor_denial_ids =
      EventLog.rail_denials_for_session(ctx.db, actor.session_key)
      |> Enum.map(& &1.id)

    target_denial_ids =
      EventLog.rail_denials_for_session(ctx.db, target.session_key)
      |> Enum.map(& &1.id)

    assert actor_denial_ids == [actor_event_id, keyed_actor_dispatch_event_id]
    assert Enum.count(actor_denial_ids, &(&1 == keyed_actor_dispatch_event_id)) == 1
    assert target_denial_ids == [keyed_actor_dispatch_event_id]
    assert Enum.count(target_denial_ids, &(&1 == keyed_actor_dispatch_event_id)) == 1
    refute no_rule_event_id in actor_denial_ids
    refute no_rule_event_id in target_denial_ids

    actor_history =
      get(
        ctx,
        "/api/sessions/#{actor.session_key}/messages?limit=20&tail=true",
        ctx.admin_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    target_history =
      get(
        ctx,
        "/api/sessions/#{target.session_key}/messages?limit=20&tail=true",
        ctx.admin_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    actor_rows = actor_history["railDenials"]
    target_rows = target_history["railDenials"]

    assert Enum.map(actor_rows, & &1["id"]) == [
             "rail:#{actor_event_id}",
             "rail:#{keyed_actor_dispatch_event_id}"
           ]

    assert Enum.count(actor_rows, &(&1["id"] == "rail:#{keyed_actor_dispatch_event_id}")) == 1
    assert Enum.map(target_rows, & &1["id"]) == ["rail:#{keyed_actor_dispatch_event_id}"]
    assert Enum.count(target_rows, &(&1["id"] == "rail:#{keyed_actor_dispatch_event_id}")) == 1
    refute Enum.any?(actor_rows, &(&1["id"] == "rail:#{no_rule_event_id}"))
    refute Enum.any?(target_rows, &(&1["id"] == "rail:#{no_rule_event_id}"))

    actor_dispatch_row =
      Enum.find(actor_rows, &(&1["id"] == "rail:#{keyed_actor_dispatch_event_id}"))

    target_dispatch_row =
      Enum.find(target_rows, &(&1["id"] == "rail:#{keyed_actor_dispatch_event_id}"))

    for row <- [actor_dispatch_row, target_dispatch_row] do
      assert row["principal"] == actor_principal_ref
      assert row["origin"] == actor_origin
      assert row["verb"] == "dispatch"
      assert row["rule"] == "actor-dispatch-rule"
      assert row["payload"] == keyed_actor_dispatch_live_frame["payload"]
    end
  end

  test "session and retained transcript collections use bounded exclusive keysets", ctx do
    outsider_device = outsider_device(ctx)
    owner = "outsider"
    session = ensure_main_session(ctx.db, owner)

    for suffix <- ~w(a b c) do
      Org.create(ctx.db, %{
        session_key: "#{owner}-page-#{suffix}",
        display_name: "#{owner}-page-#{suffix}",
        kind: "custom",
        owner_user_id: owner,
        origin: "user:#{owner}",
        archetype: "default",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable"),
        host: "testhost"
      })
    end

    expected_sessions =
      Org.list_for_user(ctx.db, owner, false)
      |> Enum.sort_by(fn row -> {row.order_index, row.created_at, row.session_key} end)
      |> Enum.map(& &1.session_key)

    direct_sessions =
      StateResources.query_sessions_page(
        ctx.db,
        %{kind: "user", id: owner, is_admin: false},
        :earliest,
        2
      )

    assert direct_sessions.flags.candidate_count == 3

    sessions =
      get(ctx, "/api/sessions?limit=2&tail=false", outsider_device.token)
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(sessions["items"], & &1["sessionKey"]) == Enum.take(expected_sessions, 2)
    assert sessions["page"]["hasMoreBefore"] == false
    assert sessions["page"]["hasMoreAfter"] == true

    next_sessions =
      get(
        ctx,
        "/api/sessions?limit=2&after=" <> sessions["page"]["newestCursor"],
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(next_sessions["items"], & &1["sessionKey"]) == Enum.drop(expected_sessions, 2)
    assert next_sessions["page"]["hasMoreBefore"] == true
    assert next_sessions["page"]["hasMoreAfter"] == false

    tail_sessions =
      get(ctx, "/api/sessions?limit=2&tail=true", outsider_device.token)
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(tail_sessions["items"], & &1["sessionKey"]) ==
             Enum.take(expected_sessions, -2)

    assert tail_sessions["page"]["hasMoreBefore"] == true
    assert tail_sessions["page"]["hasMoreAfter"] == false

    wrong_principal =
      get(
        ctx,
        "/api/sessions?limit=2&after=" <> sessions["page"]["newestCursor"],
        ctx.admin_device.token
      )

    admin_first_page =
      get(ctx, "/api/sessions?limit=2", ctx.admin_device.token)
      |> then(&JSON.decode!(&1.resp_body))

    assert wrong_principal.status == 200
    assert JSON.decode!(wrong_principal.resp_body)["items"] == admin_first_page["items"]

    append_history = fn index, extra ->
      {:appended, row} =
        Projection.append(
          ctx.db,
          Map.merge(
            %{
              session_key: session.session_key,
              role: if(rem(index, 2) == 1, do: "user", else: "assistant"),
              content: "history-#{String.pad_leading(to_string(index), 2, "0")}",
              timestamp: 100 + index,
              attachments: []
            },
            extra
          )
        )

      row
    end

    first_history_message =
      append_history.(
        1,
        %{client_message_id: "history-client-1", device_id: outsider_device.device_id}
      )

    history_2_to_8 = Enum.map(2..8, &append_history.(&1, %{}))
    history_1_to_8 = [first_history_message | history_2_to_8]

    assert {:appended, harness_switch} =
             Projection.append_marker(ctx.db, session.session_key, %{
               kind: "harness-switch",
               from: "claude",
               to: "codex"
             })

    history_10 = append_history.(10, %{})

    assert {:appended, model_retune} =
             Projection.append_marker(ctx.db, session.session_key, %{
               kind: "model-retune",
               from: "fable",
               to: "scribe"
             })

    history_12_to_13 = Enum.map(12..13, &append_history.(&1, %{}))

    assert {:appended, session_restart} =
             Projection.append_marker(ctx.db, session.session_key, %{
               kind: "session-restart",
               from: "s_before",
               to: "s_after"
             })

    history_15_to_17 = Enum.map(15..17, &append_history.(&1, %{}))

    original_history =
      history_1_to_8 ++
        [harness_switch, history_10, model_retune] ++
        history_12_to_13 ++ [session_restart] ++ history_15_to_17

    original_seqs = Enum.map(original_history, & &1.seq)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET clearedThroughSeq = ? WHERE sessionKey = ?",
               [history_12_to_13 |> List.last() |> Map.fetch!(:seq), session.session_key]
             )

    direct_exact_page =
      StateResources.query_messages_for_session_page(ctx.db, session.session_key, :earliest, 17)

    assert direct_exact_page.flags.candidate_count == 17
    assert direct_exact_page.flags.has_more_before == false
    assert direct_exact_page.flags.has_more_after == false

    exact_history =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/messages?limit=17&tail=false",
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(exact_history["items"], & &1["seq"]) == original_seqs
    assert exact_history["page"]["hasMoreBefore"] == false
    assert exact_history["page"]["hasMoreAfter"] == false

    first_history_item =
      Enum.find(exact_history["items"], &(&1["seq"] == first_history_message.seq))

    assert first_history_item["id"] == first_history_message.id
    assert first_history_item["clientMessageId"] == "history-client-1"

    assert first_history_item["llmVisibleMessageId"] ==
             first_history_message.llm_visible_message_id

    assert first_history_item["rowVersion"] ==
             max(first_history_message.seq, first_history_message.timestamp)

    direct_tail =
      StateResources.query_messages_for_session_page(ctx.db, session.session_key, :latest, 4)

    assert direct_tail.flags.candidate_count == 5
    assert Enum.map(direct_tail.rows, & &1.seq) == Enum.take(original_seqs, -4)

    tail_page =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/messages?limit=4&tail=true",
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(tail_page["items"], & &1["seq"]) == Enum.take(original_seqs, -4)
    assert tail_page["page"]["hasMoreBefore"] == true
    assert tail_page["page"]["hasMoreAfter"] == false

    assert hd(tail_page["items"])["marker"] == %{
             "kind" => "session-restart",
             "from" => "s_before",
             "to" => "s_after"
           }

    new_arrival = append_history.(18, %{})

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE messages SET content = ? WHERE id = ?", [
               "updated history-17",
               List.last(history_15_to_17).id
             ])

    assert {:ok, []} =
             DB.query(ctx.db, "DELETE FROM messages WHERE id = ?", [session_restart.id])

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE sessions SET clearedThroughSeq = ? WHERE sessionKey = ?", [
               new_arrival.seq,
               session.session_key
             ])

    before_tail = fn cursor ->
      get(
        ctx,
        "/api/sessions/#{session.session_key}/messages?limit=4&before=" <> cursor,
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))
    end

    page_10_to_13 = before_tail.(tail_page["page"]["oldestCursor"])
    page_6_to_9 = before_tail.(page_10_to_13["page"]["oldestCursor"])
    page_2_to_5 = before_tail.(page_6_to_9["page"]["oldestCursor"])
    page_1 = before_tail.(page_2_to_5["page"]["oldestCursor"])

    assert Enum.map(page_10_to_13["items"], & &1["seq"]) ==
             Enum.take(Enum.drop(original_seqs, 9), 4)

    assert Enum.map(page_6_to_9["items"], & &1["seq"]) ==
             Enum.take(Enum.drop(original_seqs, 5), 4)

    assert Enum.map(page_2_to_5["items"], & &1["seq"]) ==
             Enum.take(Enum.drop(original_seqs, 1), 4)

    assert Enum.map(page_1["items"], & &1["seq"]) == [hd(original_seqs)]
    assert page_1["page"]["hasMoreBefore"] == false
    assert page_1["page"]["hasMoreAfter"] == true

    assert Enum.find(page_10_to_13["items"], &(&1["seq"] == model_retune.seq))["marker"] == %{
             "kind" => "model-retune",
             "from" => "fable",
             "to" => "scribe"
           }

    assert Enum.find(page_6_to_9["items"], &(&1["seq"] == harness_switch.seq))["marker"] == %{
             "kind" => "harness-switch",
             "from" => "claude",
             "to" => "codex"
           }

    visited =
      (tail_page["items"] ++
         page_10_to_13["items"] ++
         page_6_to_9["items"] ++
         page_2_to_5["items"] ++ page_1["items"])
      |> Enum.map(& &1["seq"])

    assert Enum.sort(visited) == Enum.sort(original_seqs)
    assert length(Enum.uniq(visited)) == length(original_seqs)

    empty_before_oldest = before_tail.(page_1["page"]["oldestCursor"])
    assert empty_before_oldest["items"] == []
    assert empty_before_oldest["page"]["hasMoreBefore"] == false
    assert empty_before_oldest["page"]["hasMoreAfter"] == true

    current_after_page =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/messages?limit=4&after=" <>
          page_10_to_13["page"]["newestCursor"],
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(current_after_page["items"], & &1["seq"]) ==
             Enum.map(history_15_to_17, & &1.seq) ++ [new_arrival.seq]

    assert Enum.find(current_after_page["items"], &(&1["seq"] == List.last(history_15_to_17).seq))[
             "content"
           ] == "updated history-17"

    malformed =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/messages?after=not-a-cursor",
        outsider_device.token
      )

    assert malformed.status == 400
    assert JSON.decode!(malformed.resp_body)["error"]["code"] == "invalid_cursor"

    mismatched_session_filter =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/messages?sessionKey=elsewhere",
        outsider_device.token
      )

    assert mismatched_session_filter.status == 400
    assert JSON.decode!(mismatched_session_filter.resp_body)["error"]["code"] == "invalid_filter"

    single_message_session =
      Org.create(ctx.db, %{
        session_key: "#{owner}-single-message-page",
        display_name: "#{owner}-single-message-page",
        kind: "custom",
        owner_user_id: owner,
        origin: "user:#{owner}",
        archetype: "default",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable"),
        host: "testhost"
      })

    assert single_message_session.owner_user_id == owner

    {:appended, single_message} =
      Projection.append(ctx.db, %{
        session_key: single_message_session.session_key,
        role: "user",
        content: "one retained message",
        timestamp: 900,
        attachments: []
      })

    {:ok, [[single_message_count]]} =
      DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE sessionKey = ?", [
        single_message_session.session_key
      ])

    assert single_message_count == 1

    single_message_response =
      get(
        ctx,
        "/api/sessions/#{single_message_session.session_key}/messages",
        outsider_device.token
      )

    assert single_message_response.status == 200
    single_message_page = JSON.decode!(single_message_response.resp_body)
    assert Enum.map(single_message_page["items"], & &1["seq"]) == [single_message.seq]

    oldest_cursor = single_message_page["page"]["oldestCursor"]
    newest_cursor = single_message_page["page"]["newestCursor"]
    assert is_binary(oldest_cursor) and oldest_cursor != ""
    assert is_binary(newest_cursor) and newest_cursor != ""
    assert single_message_page["page"]["hasMoreBefore"] == false
    assert single_message_page["page"]["hasMoreAfter"] == false

    before_single_message_response =
      get(
        ctx,
        "/api/sessions/#{single_message_session.session_key}/messages?before=" <> oldest_cursor,
        outsider_device.token
      )

    assert before_single_message_response.status == 200
    before_single_message = JSON.decode!(before_single_message_response.resp_body)

    after_single_message_response =
      get(
        ctx,
        "/api/sessions/#{single_message_session.session_key}/messages?after=" <> newest_cursor,
        outsider_device.token
      )

    assert after_single_message_response.status == 200
    after_single_message = JSON.decode!(after_single_message_response.resp_body)

    assert before_single_message["items"] == []
    assert before_single_message["page"]["hasMoreBefore"] == false
    assert before_single_message["page"]["hasMoreAfter"] == false
    assert after_single_message["items"] == []
    assert after_single_message["page"]["hasMoreBefore"] == false
    assert after_single_message["page"]["hasMoreAfter"] == false

    wakes =
      for index <- 1..3 do
        Wakes.schedule(ctx.db, %{
          session_key: session.session_key,
          origin: "user:#{owner}",
          prompt: "page wake #{index}",
          due_at: System.system_time(:millisecond) + 60_000,
          creator_session_key: session.session_key
        })
      end

    expected_wakes =
      Enum.sort_by(wakes, &{&1.created_at, &1.wake_id})
      |> Enum.map(& &1.wake_id)

    direct_wakes = Wakes.list_for_session_page(ctx.db, session.session_key, :earliest, 2)
    assert direct_wakes.flags.candidate_count == 3

    first_wakes =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/wakes?limit=2",
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(first_wakes["items"], & &1["wakeId"]) == Enum.take(expected_wakes, 2)
    assert first_wakes["page"]["hasMoreAfter"] == true

    last_wakes =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/wakes?limit=2&after=" <>
          first_wakes["page"]["newestCursor"],
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(last_wakes["items"], & &1["wakeId"]) == Enum.drop(expected_wakes, 2)
    assert last_wakes["page"]["hasMoreBefore"] == true
    assert last_wakes["page"]["hasMoreAfter"] == false

    tail_wakes =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/wakes?limit=1&tail=true",
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(tail_wakes["items"], & &1["wakeId"]) == [List.last(expected_wakes)]
    assert tail_wakes["page"]["hasMoreBefore"] == true
    assert tail_wakes["page"]["hasMoreAfter"] == false

    turns =
      for index <- 1..3 do
        {:ok, seq} =
          Ledger.enqueue(ctx.db, %{
            session_key: session.session_key,
            message_id: "page-turn-message-#{index}",
            origin: "user:#{owner}",
            prompt: "page turn #{index}"
          })

        seq
      end

    direct_turns =
      StateResources.query_turns_for_session_page(ctx.db, session.session_key, :earliest, 2)

    assert direct_turns.flags.candidate_count == 3

    first_turns =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/turns?limit=2",
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(first_turns["items"], & &1["seq"]) == Enum.take(turns, 2)
    assert first_turns["page"]["hasMoreAfter"] == true

    last_turns =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/turns?limit=2&after=" <>
          first_turns["page"]["newestCursor"],
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(last_turns["items"], & &1["seq"]) == Enum.drop(turns, 2)
    assert last_turns["page"]["hasMoreBefore"] == true
    assert last_turns["page"]["hasMoreAfter"] == false

    tail_turns =
      get(
        ctx,
        "/api/sessions/#{session.session_key}/turns?limit=1&tail=true",
        outsider_device.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(tail_turns["items"], & &1["seq"]) == [List.last(turns)]
    assert tail_turns["page"]["hasMoreBefore"] == true
    assert tail_turns["page"]["hasMoreAfter"] == false
  end

  test "a wakes cursor with a one-field tuple refuses as invalid_cursor", ctx do
    outsider_device = outsider_device(ctx)
    session = ensure_main_session(ctx.db, "outsider")

    for index <- 1..2 do
      Wakes.schedule(ctx.db, %{
        session_key: session.session_key,
        origin: "user:outsider",
        prompt: "cursor wake #{index}",
        due_at: System.system_time(:millisecond) + 60_000,
        creator_session_key: session.session_key
      })
    end

    path = "/api/sessions/#{session.session_key}/wakes"
    first = get(ctx, path <> "?limit=1", outsider_device.token)
    assert first.status == 200
    cursor = JSON.decode!(first.resp_body)["page"]["newestCursor"]

    additive = rewrite_cursor(cursor, &Map.put(&1, "futureMetadata", %{"producer" => 2}))
    prior_format = get(ctx, path <> "?after=" <> cursor, outsider_device.token)
    new_format = get(ctx, path <> "?after=" <> additive, outsider_device.token)
    assert prior_format.status == 200
    assert new_format.status == 200
    assert JSON.decode!(prior_format.resp_body) == JSON.decode!(new_format.resp_body)

    one_field = rewrite_cursor(additive, &Map.put(&1, "tuple", [1]))

    response = get(ctx, path <> "?after=" <> one_field, outsider_device.token)
    assert response.status == 400
    assert JSON.decode!(response.resp_body)["error"]["code"] == "invalid_cursor"
  end

  test "bounded message reads stay fixed as retained history grows", ctx do
    session = ensure_main_session(ctx.db, "outsider-growing-message-history")

    {:ok, inserted} =
      DB.transaction(ctx.db, fn txn ->
        Enum.map(1..512, fn index ->
          {:appended, row} =
            Projection.append_in_txn(txn, %{
              session_key: session.session_key,
              role: if(rem(index, 2) == 1, do: "user", else: "assistant"),
              content: "bounded-history-#{index}",
              timestamp: index,
              attachments: []
            })

          row
        end)
      end)

    assert length(inserted) == 512

    page = StateResources.query_messages_for_session_page(ctx.db, session.session_key, :latest, 8)

    assert length(page.rows) == 8
    assert page.flags.candidate_count == 9
    assert Enum.map(page.rows, & &1.seq) == Enum.map(Enum.take(inserted, -8), & &1.seq)
    assert page.flags.has_more_before == true
    assert page.flags.has_more_after == false

    {:ok, [[history_count]]} =
      DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE sessionKey = ?", [session.session_key])

    assert history_count == 512
  end

  test "collection keysets have indexed total-order query plans", %{db: db} do
    plans = [
      {
        "SELECT sessionKey FROM sessions ORDER BY createdAt, sessionKey LIMIT ?",
        [6],
        "sessions_rest_created_order"
      },
      {
        "SELECT sessionKey FROM sessions WHERE ownerUserId = ? ORDER BY createdAt, sessionKey LIMIT ?",
        ["carla", 6],
        "sessions_rest_owner_created_order"
      },
      {
        "SELECT sessionKey FROM sessions WHERE ownerUserId = ? " <>
          "AND (createdAt > ? OR (createdAt = ? AND sessionKey > ?)) " <>
          "ORDER BY createdAt, sessionKey LIMIT ?",
        ["carla", 1, 1, "session_0", 6],
        "sessions_rest_owner_created_order"
      },
      {
        "SELECT sessionKey FROM sessions WHERE ownerUserId = ? AND state = 'active' " <>
          "ORDER BY orderIndex, createdAt, sessionKey LIMIT ?",
        ["carla", 6],
        "sessions_rest_stream_owner_order"
      },
      {
        "SELECT sessionKey FROM sessions WHERE ownerUserId = ? AND state = 'active' AND " <>
          "(orderIndex > ? OR (orderIndex = ? AND createdAt > ?) OR " <>
          "(orderIndex = ? AND createdAt = ? AND sessionKey > ?)) " <>
          "ORDER BY orderIndex, createdAt, sessionKey LIMIT ?",
        ["carla", 0, 0, 1, 0, 1, "session_0", 6],
        "sessions_rest_stream_owner_order"
      },
      {
        "SELECT wakeId FROM wakes WHERE sessionKey = ? ORDER BY createdAt, wakeId LIMIT ?",
        ["agent:main:clawline:carla:main", 6],
        "wakes_rest_session_created_order"
      },
      {
        "SELECT createdAt, wakeId FROM wakes " <>
          "ORDER BY createdAt DESC, wakeId DESC LIMIT ?",
        [6],
        "wakes_rest_created_order"
      },
      {
        "SELECT createdAt, wakeId FROM wakes " <>
          "WHERE (EXISTS (SELECT 1 FROM sessions AS target " <>
          "WHERE target.sessionKey = wakes.sessionKey AND target.ownerUserId = ?) OR " <>
          "EXISTS (SELECT 1 FROM sessions AS creator " <>
          "WHERE creator.sessionKey = wakes.creatorSessionKey AND creator.ownerUserId = ?)) " <>
          "ORDER BY createdAt DESC, wakeId DESC LIMIT ?",
        ["reader", "reader", 6],
        "wakes_rest_created_order"
      },
      {
        "SELECT createdAt, wakeId FROM wakes " <>
          "WHERE (createdAt > ? OR (createdAt = ? AND wakeId > ?)) " <>
          "ORDER BY createdAt, wakeId LIMIT ?",
        [1, 1, "wake_synthetic", 6],
        "wakes_rest_created_order"
      },
      {
        "SELECT seq FROM messages WHERE sessionKey = ? ORDER BY seq LIMIT ?",
        ["agent:main:clawline:carla:main", 6],
        "messages_session"
      },
      {
        "SELECT seq FROM messages WHERE sessionKey = ? AND seq > ? ORDER BY seq LIMIT ?",
        ["agent:main:clawline:carla:main", 10, 6],
        "messages_session"
      },
      {
        "SELECT seq FROM turns WHERE sessionKey = ? ORDER BY seq LIMIT ?",
        ["agent:main:clawline:carla:main", 6],
        "turns_session"
      },
      {
        "SELECT seq FROM turns WHERE sessionKey = ? AND seq > ? ORDER BY seq LIMIT ?",
        ["agent:main:clawline:carla:main", 10, 6],
        "turns_session"
      },
      {
        "SELECT id FROM assignments ORDER BY openedAt DESC, id DESC LIMIT ?",
        [6],
        "assignments_rest_opened_order"
      },
      {
        "SELECT id FROM assignments WHERE (openedAt < ? OR (openedAt = ? AND id < ?)) " <>
          "ORDER BY openedAt DESC, id DESC LIMIT ?",
        [1, 1, "asg_synthetic", 6],
        "assignments_rest_opened_order"
      },
      {
        "SELECT 1 FROM attests WHERE assignmentId = ? AND kind = 'verdict' " <>
          "AND verdictKind = 'verified' LIMIT 1",
        ["asg_synthetic"],
        "attests_rest_assignment_status"
      },
      {
        "SELECT id FROM work_items WHERE ownerUserId = ? ORDER BY createdAt, id LIMIT ?",
        ["carla", 6],
        "work_items_rest_owner_order"
      },
      {
        "SELECT id FROM work_items WHERE ownerUserId = ? " <>
          "AND (createdAt > ? OR (createdAt = ? AND id > ?)) " <>
          "ORDER BY createdAt, id LIMIT ?",
        ["carla", 1, 1, "wi_synthetic", 6],
        "work_items_rest_owner_order"
      },
      {
        "SELECT id FROM work_items ORDER BY createdAt, id LIMIT ?",
        [6],
        "work_items_rest_created_order"
      }
    ]

    for {sql, params, index} <- plans do
      {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, params)
      assert inspect(plan) =~ index, inspect(plan)
      refute inspect(plan) =~ "USE TEMP B-TREE", inspect(plan)
    end

    {:ok, [[activation_at]]} =
      DB.query(
        db,
        "SELECT MAX(CAST(value AS INTEGER)) FROM org_settings " <>
          "WHERE key IN ('record-event-feed-activation:work_item.filed', " <>
          "'record-event-feed-activation:assignment.opened')"
      )

    seed_record_event_plan_scale(db, activation_at + 1)
    :ok = DB.execute(db, "ANALYZE")

    assert {:ok, [[60, 15_000, 1_200, 68_138, 88_479]]} =
             DB.query(db, """
             SELECT
               (SELECT COUNT(*) FROM sessions WHERE sessionKey GLOB 'record-event-plan-session-*'),
               (SELECT COUNT(*) FROM assignments WHERE id GLOB 'record-event-plan-assignment-*'),
               (SELECT COUNT(*) FROM work_items WHERE id GLOB 'record-event-plan-work-item-*'),
               (SELECT COUNT(*) FROM messages WHERE id GLOB 'record-event-plan-message-*'),
               (SELECT COUNT(*) FROM wake_cancellations WHERE wakeId GLOB 'record-event-plan-wake-*')
             """)

    scale_session = "record-event-plan-session-00"
    event_id = "assignment.opened:record-event-plan-assignment-00008"

    notice_ids =
      Enum.map(1..4, &("record-event-plan-message-" <> String.pad_leading("#{&1}", 5, "0")))

    page =
      Tightbeam.RecordEvents.query_for_session_page(
        db,
        scale_session,
        {:after, [activation_at + 8, "assignment.opened:record-event-plan-assignment-00007"]},
        1
      )

    assert [page_item] = page.rows
    assert page_item["eventId"] == event_id
    assert page_item["noticeMessageIds"] == notice_ids

    {:ok, tied_events} =
      DB.transaction(db, fn txn ->
        Tightbeam.RecordEvents.assignment_opened_in_txn(
          txn,
          "record-event-plan-assignment-00008"
        )
      end)

    holder_event = Enum.find(tied_events, &(elem(&1, 0) == scale_session))
    opener_event = Enum.find(tied_events, &(elem(&1, 0) == "record-event-plan-session-01"))
    assert elem(holder_event, 1)["noticeMessageIds"] == notice_ids
    assert elem(opener_event, 1)["noticeMessageIds"] == []

    collection_plans =
      Tightbeam.RecordEvents.keyset_plan_queries(scale_session)

    IO.puts("Exqlite record-event collection plans on production-size data:")

    for {sql, params, index} <- collection_plans do
      {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, params)
      plan_text = inspect(plan)
      IO.puts("#{index}: #{plan_text}")
      assert plan_text =~ index, plan_text
      refute plan_text =~ "USE TEMP B-TREE", plan_text
      refute plan_text =~ "SCAN org_settings", plan_text
    end

    for {sql, params, index} <-
          Tightbeam.RecordEvents.single_event_plan_queries(
            scale_session,
            "record-event-plan-work-item-00060",
            "record-event-plan-assignment-00008"
          ) do
      {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, params)
      plan_text = inspect(plan)
      IO.puts("single-event #{index}: #{plan_text}")
      assert plan_text =~ index, plan_text
      refute plan_text =~ "SCAN org_settings", plan_text
    end

    {notice_sql, notice_params} =
      Tightbeam.RecordEvents.notice_message_ids_plan_query(
        event_id,
        scale_session
      )

    {:ok, notice_plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> notice_sql, notice_params)
    notice_plan_text = inspect(notice_plan, limit: :infinity)
    IO.puts("event notice lookup: #{notice_plan_text}")

    assert notice_plan_text =~ "messages_record_event_ids", notice_plan_text
    assert notice_plan_text =~ "wakes_record_event_ids", notice_plan_text
    assert notice_plan_text =~ "messages_record_event_reply", notice_plan_text
    assert notice_plan_text =~ "messages_client_dedupe", notice_plan_text
    assert notice_plan_text =~ "wakes_delivered_turn", notice_plan_text

    assert notice_plan_text =~ "SEARCH direct_wake USING INDEX wakes_record_event_ids",
           notice_plan_text

    assert notice_plan_text =~
             "SEARCH direct_turn USING COVERING INDEX turns_session (sessionKey=? AND seq=?",
           notice_plan_text

    assert notice_plan_text =~ "SEARCH member_wake USING COVERING INDEX wakes_record_event_ids",
           notice_plan_text

    assert notice_plan_text =~ "SEARCH cancellation", notice_plan_text
    assert notice_plan_text =~ "wakeId=?", notice_plan_text

    assert notice_plan_text =~
             "SEARCH replacement_turn USING INDEX sqlite_autoindex_turns_1 (wakeId=?)",
           notice_plan_text

    assert notice_plan_text =~ "SEARCH notice USING INDEX sqlite_autoindex_messages_1 (id=?)",
           notice_plan_text

    assert notice_plan_text =~ "SEARCH notice USING INDEX messages_record_event_reply",
           notice_plan_text

    assert notice_plan_text =~ "SEARCH source USING INDEX wakes_delivered_turn",
           notice_plan_text

    assert notice_plan_text =~
             "SEARCH source_message USING INDEX messages_client_dedupe (sessionKey=? AND deviceId=? AND clientMessageId=?)",
           notice_plan_text

    refute notice_plan_text =~ "SCAN cancellation", notice_plan_text

    refute notice_plan_text =~
             "SEARCH direct_turn USING COVERING INDEX turns_session (sessionKey=?)",
           notice_plan_text

    refute notice_plan_text =~ "SEARCH replacement_turn USING INDEX turns_session",
           notice_plan_text

    refute notice_plan_text =~ "SCAN notice USING INDEX turns_message_id",
           notice_plan_text

    refute notice_plan_text =~ "SCAN source USING INDEX wakes_delivered_turn", notice_plan_text
    refute notice_plan_text =~ "AUTOMATIC", notice_plan_text
    refute notice_plan_text =~ "USE TEMP B-TREE", notice_plan_text
  end

  test "CLI inspect capabilities match the REST session detail", ctx do
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.opts[:base_dir]})
    opts = Keyword.put(ctx.opts, :handlers, handlers)

    request = JSON.encode!(%{"verb" => "inspect", "asUser" => "carla", "params" => %{}})

    cli =
      conn(:post, "/agent/dispatch", request)
      |> put_req_header("authorization", "Bearer #{ctx.opts[:cli_token]}")
      |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
      |> Router.call(Router.init(opts))

    assert cli.status == 200, cli.resp_body
    cli_result = JSON.decode!(cli.resp_body)["result"]

    cli_session =
      Enum.find(cli_result["sessions"], &(&1["sessionKey"] == ctx.admin_session.session_key))

    refute is_nil(cli_session)

    detail =
      get(ctx, "/api/sessions/#{ctx.admin_session.session_key}", ctx.admin_session.cli_token)

    assert detail.status == 200, detail.resp_body
    rest_session = JSON.decode!(detail.resp_body)["item"]

    assert cli_session["capabilities"]["setHarness"] ==
             rest_session["capabilities"]["setHarness"]
  end

  test "CLI list exposes the active cron root through firing and cancellation", ctx do
    outsider_device(ctx)
    outsider = ensure_main_session(ctx.db, "outsider")
    owner = ctx.admin_session
    cli = cli_dispatch(ctx)
    dispatch = fn session, request -> cli.(session.cli_token, request) end

    list = fn session -> dispatch.(session, %{verb: "inspect", params: %{}}) end

    cancel = fn session, id ->
      dispatch.(session, %{verb: "wake", params: %{cancelWakeId: id}})
    end

    before = list.(owner)
    assert before["recurringWakes"] == []
    assert Enum.any?(before["wakes"], &(&1["wakeId"] == ctx.wake.wake_id))

    schedule = "*/30 * * * *"
    prompt = "Recurring list fixture"

    assert %{"wakeId" => id, "dueAt" => first_due} =
             dispatch.(owner, %{
               verb: "wake",
               sessionKey: owner.session_key,
               params: %{prompt: prompt, cron: schedule}
             })

    recipient = owner.session_key
    listed = list.(owner)

    assert [
             %{
               "wakeId" => ^id,
               "sessionKey" => ^recipient,
               "prompt" => ^prompt,
               "schedule" => ^schedule,
               "dueAt" => ^first_due
             }
           ] = listed["recurringWakes"]

    assert listed["wakes"] == before["wakes"]
    hidden = list.(outsider)
    assert hidden["recurringWakes"] == []
    refute Enum.any?(hidden["wakes"], &(&1["wakeId"] == ctx.wake.wake_id))
    assert %{"canceled" => false} = cancel.(outsider, id)

    Tightbeam.CronWake.fire_due(ctx.db, first_due)
    after_tick = list.(owner)

    assert [%{"wakeId" => listed_id, "dueAt" => next_due, "schedule" => ^schedule}] =
             after_tick["recurringWakes"]

    assert listed_id == id
    assert next_due > first_due
    assert [emitted] = Enum.filter(after_tick["wakes"], &(&1["prompt"] == prompt))
    assert emitted["consumer"] == "prompt"
    refute emitted["wakeId"] == listed_id
    refute Map.has_key?(emitted, "schedule")
    assert List.delete(after_tick["wakes"], emitted) == before["wakes"]

    assert %{"canceled" => true} = cancel.(owner, listed_id)
    after_cancel = list.(owner)
    assert after_cancel["recurringWakes"] == []
    assert after_cancel["wakes"] == after_tick["wakes"]

    Tightbeam.CronWake.fire_due(ctx.db, next_due)
    assert list.(owner)["wakes"] == after_cancel["wakes"]
    assert list.(owner)["recurringWakes"] == []
  end

  test "CLI list exposes cross-owner cron roots to the sender and recipient", ctx do
    outsider_device(ctx)
    recipient = ensure_main_session(ctx.db, "outsider")
    cli = cli_dispatch(ctx)
    inspect_request = %{verb: "inspect", params: %{}}
    schedule = "*/30 * * * *"
    recipient_before = cli.(recipient.cli_token, inspect_request)

    for {token, attribution} <- [
          {ctx.admin_session.cli_token, %{}},
          {ctx.opts[:cli_token], %{asUser: ctx.admin_session.owner_user_id}}
        ] do
      sender = fn request -> cli.(token, Map.merge(request, attribution)) end
      before = sender.(inspect_request)
      refute Enum.any?(before["sessions"], &(&1["sessionKey"] == recipient.session_key))

      assert %{"wakeId" => id} =
               sender.(%{
                 verb: "wake",
                 sessionKey: recipient.session_key,
                 params: %{prompt: "Cross-owner recurring fixture", cron: schedule}
               })

      sender_list = sender.(inspect_request)
      recipient_list = cli.(recipient.cli_token, inspect_request)
      assert [%{"wakeId" => ^id, "schedule" => ^schedule}] = sender_list["recurringWakes"]
      assert recipient_list["recurringWakes"] == sender_list["recurringWakes"]
      assert sender_list["wakes"] == before["wakes"]
      assert recipient_list["wakes"] == recipient_before["wakes"]

      cancel = %{verb: "wake", params: %{cancelWakeId: id}}
      assert %{"canceled" => false} = cli.(recipient.cli_token, cancel)
      assert %{"canceled" => true} = sender.(cancel)
      assert sender.(inspect_request)["recurringWakes"] == []
      assert cli.(recipient.cli_token, inspect_request)["recurringWakes"] == []
    end
  end

  test "a session whose recorded model left the served catalog reads as recorded", ctx do
    # The served catalog is not empty: it lists fable on testhost/claude. The
    # session's stored selection is history and is reported as recorded.
    assert ctx.catalog[{"testhost", "claude"}] != []

    session =
      Org.create(ctx.db, %{
        session_key: "recorded-model-session",
        display_name: "Recorded model",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("retired-sonnet", effort: "xhigh", context: "1m")
      })

    detail = get(ctx, "/api/sessions/#{session.session_key}")
    assert detail.status == 200, detail.resp_body
    item = JSON.decode!(detail.resp_body)["item"]
    assert item["sessionKey"] == session.session_key
    assert item["harness"] == "claude"
    assert item["provider"] == "anthropic"
    assert item["model"] == "retired-sonnet"
    assert item["thinkingLevel"] == "xhigh"
    assert item["modelContext"] == "1m"

    collection = get(ctx, "/api/sessions")
    assert collection.status == 200, collection.resp_body

    assert item in JSON.decode!(collection.resp_body)["items"]
  end

  test "REST serves the stored running model and reading it loads no agent", ctx do
    session =
      Org.create(ctx.db, %{
        session_key: "running-model-session",
        display_name: "Running model",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("sonnet")
      })

    path = "/api/sessions/#{session.session_key}"
    assert JSON.decode!(get(ctx, path).resp_body)["item"]["runningModel"] == nil

    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: true})

    assert :changed =
             Org.set_running_model(ctx.db, session.session_key, %{id: "opus", label: "Opus"})

    expected = %{"id" => "opus", "label" => "Opus", "harness" => "claude"}
    detail = get(ctx, path)
    assert detail.status == 200, detail.resp_body
    assert JSON.decode!(detail.resp_body)["item"]["runningModel"] == expected

    # The Firehose row is the REST row.
    assert_receive {:firehose_notice,
                    %{"class" => "session.updated", "payload" => %{"sessionKey" => key} = row}}
                   when key == "running-model-session"

    assert row == JSON.decode!(detail.resp_body)["item"]

    collection = JSON.decode!(get(ctx, "/api/sessions").resp_body)["items"]

    assert Enum.find(collection, &(&1["sessionKey"] == session.session_key))["runningModel"] ==
             expected

    # The value is stored. No adapter coordinator runs in this fixture, so a read
    # that tried to load an agent to learn the model could not have succeeded.
    assert Process.whereis(Tightbeam.AdapterCoordinator) == nil
  end

  test "artifact archive and release notices equal the current ordered REST detail", ctx do
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    owner = ctx.admin_session.owner_user_id

    session =
      Org.create(ctx.db, %{
        session_key: "retired-artifact-writer",
        display_name: "Retired artifact writer",
        owner_user_id: owner,
        origin: "user:#{owner}",
        archetype: "default",
        host: Tightbeam.Placement.local_host_name(),
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    config = %{
      db: ctx.db,
      base_dir: ctx.opts[:base_dir],
      workspace_archive_reserve_bytes: 0,
      workspace_archive_reserve_percent: 0,
      workspace_cleanup_runner: &Tightbeam.WorkspaceCleanup.system_runner/3
    }

    workspace = Tightbeam.Placement.workdir_path(config, session)
    relative = "reports/core-detail.md"
    original = Path.join(workspace, relative)
    File.mkdir_p!(Path.dirname(original))
    File.write!(original, "retained artifact")

    artifact =
      Artifacts.record(ctx.db, %{
        principal: {:session, session.session_key},
        session_key: session.session_key,
        artifact_base_dir: config.base_dir,
        params: %{
          kind: "report",
          title: "Core detail report",
          origin_path: relative,
          work_item_id: ctx.work_item.id
        }
      })

    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: owner, is_admin: true})

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               session.session_key
             ])

    assert %{status: "completed"} =
             Tightbeam.WorkspaceCleanup.process_session(config, ctx.db, session.session_key)

    refute File.exists?(workspace)
    assert File.read!(Artifacts.get(ctx.db, artifact.artifact_id).home) == "retained artifact"
    assert_receive {:firehose_notice, %{"class" => "artifact.archived", "payload" => archived}}

    for {class, expected} <- [{"artifact.archived", archived}, {"artifact.released", nil}] do
      payload =
        if class == "artifact.released" do
          :ok = Hub.delivered(Hub, self())
          assert Artifacts.release(ctx.db, artifact.artifact_id).state == "released"

          assert_receive {:firehose_notice,
                          %{"class" => "artifact.released", "payload" => released}}

          released
        else
          expected
        end

      response = get(ctx, "/api/artifacts/#{artifact.artifact_id}")
      assert response.status == 200
      bytes = StateResources.encode_item("artifacts", payload, ctx.catalog)
      assert response.resp_body == ~s({"schemaVersion":1,"resource":"artifacts","item":#{bytes}})
    end
  end

  test "real agent return advances ordered REST-notice version and retry preserves it", ctx do
    target = ensure_main_session(ctx.db, "return-reader")
    {_port, ws} = start_change_server(ctx, ["decision_request.returned"])

    ask_call =
      firehose_call("ask", target.session_key, %{question: "Which boundary?"})
      |> Map.merge(%{
        origin: "agent:#{ctx.admin_session.session_key}",
        principal: {:session, ctx.admin_session.session_key},
        transport_session_key: ctx.admin_session.session_key
      })

    request = Escalation.ask(ctx.db, ask_call)
    {opened_raw, ws} = receive_raw_change(ws, "decision_request.opened")
    opened = JSON.decode!(opened_raw)["payload"]

    assert Map.take(opened, ~w(returnedBy returnReason returnedAt)) ==
             %{"returnedBy" => nil, "returnReason" => nil, "returnedAt" => nil}

    return_call = %{
      verb: "return",
      origin: "agent:#{target.session_key}",
      principal: {:session, target.session_key},
      session_key: target.session_key,
      firehose_in_txn: true,
      firehose_hub: Hub,
      params: %{request: request.id, reason: "name the predecessor"}
    }

    returned = Escalation.return_request(ctx.db, return_call)
    assert returned.status == "returned"
    {returned_raw, ws} = receive_raw_change(ws, "decision_request.returned")
    notice = JSON.decode!(returned_raw)
    response = get(ctx, "/api/decision-requests/#{request.id}")
    assert response.status == 200
    item = JSON.decode!(response.resp_body)["item"]
    assert item == notice["payload"]
    assert raw_json_value(returned_raw, "payload") == raw_json_value(response.resp_body, "item")
    assert item["returnedBy"] == returned.returned_by
    assert item["returnReason"] == returned.return_reason
    assert item["returnedAt"] == returned.returned_at
    assert item["rowVersion"] == 2
    assert item["rowVersion"] > opened["rowVersion"]

    assert_ordered_fields(
      raw_json_value(response.resp_body, "item"),
      Enum.drop(@r7_fields["decision requests"], -1) ++
        ~w(returnedBy returnReason returnedAt rowVersion)
    )

    assert Escalation.return_request(ctx.db, return_call) == returned
    retry_response = get(ctx, "/api/decision-requests/#{request.id}")
    assert retry_response.resp_body == response.resp_body

    assert Enum.count(Tightbeam.EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "decision_request_returned" and event.subject == request.id
           end) == 1

    :ok = WS.close(ws)
  end

  for enabled <- [false, true] do
    test "AC11 captures real committed raw frames and compares payload bytes to HTTP item bytes (wait links #{enabled})",
         ctx do
      Application.put_env(:tightbeam, :wait_links_enabled, unquote(enabled))

      {:ok, queued_turn} =
        Ledger.claim_next(ctx.db, ctx.admin_session.session_key, "raw-a6-fixture-drain")

      :ok =
        Ledger.finish(ctx.db, queued_turn.seq, "delivered", nil,
          owner_lease: queued_turn.owner_lease
        )

      {port, ws} = start_change_server(ctx)
      {frames, ws} = committed_core_frames(ctx, port, ws)

      for %{
            class: class,
            resource: resource,
            path: path,
            raw: raw,
            http_status: http_status,
            http_headers: headers,
            http_body: body,
            source_refs: source_refs
          } <-
            frames do
        notice = JSON.decode!(raw)
        {:ok, registry} = Registry.fetch(class)

        assert http_status == 200, path
        assert notice["class"] == class
        assert notice["op"] == "upsert"
        assert notice["resource"] == registry.resource

        assert Map.take(notice["refs"], registry.primary_refs) ==
                 Map.take(source_refs, registry.primary_refs)

        assert_source_ref_values(resource, notice["payload"], source_refs)
        assert is_integer(notice["payload"]["rowVersion"])
        assert application_header(headers, "content-type") == "application/json; charset=utf-8"
        assert application_header(headers, "cache-control") == "no-store"
        payload_bytes = raw_json_value(raw, "payload")
        item_bytes = raw_json_value(body, "item")

        assert payload_bytes == item_bytes,
               "#{class}\npayload=#{payload_bytes}\nitem=#{item_bytes}"

        assert item_bytes == StateResources.encode_item(resource, notice["payload"], ctx.catalog)
      end

      turn = Enum.find(frames, &(&1.resource == "turns")) |> then(&JSON.decode!(&1.raw))
      device = Enum.find(frames, &(&1.resource == "devices")) |> then(&JSON.decode!(&1.raw))

      assert turn["payload"]["seq"] == turn["refs"]["turnSeq"]
      refute Map.has_key?(turn["payload"], "turnSeq")
      assert device["payload"]["deviceId"] == device["refs"]["deviceId"]
      refute Map.has_key?(device["payload"], "id")
      :ok = WS.close(ws)
    end
  end

  test "AC4 rejects every alternate string and numeric key spelling with the closed 404", ctx do
    for %{resource: resource} = row <- core_detail_cases(ctx),
        resource != "turns",
        variant <- string_key_variants(row) do
      response = get(ctx, variant)
      assert_error(response, 404, resource, "not_found")
      assert_application_headers(response)
    end

    for spelling <- [
          "0",
          "01",
          "+1",
          "-1",
          "1.0",
          "1e0",
          " 1",
          "1 ",
          "١",
          "9223372036854775808",
          "not-digits"
        ] do
      response = get(ctx, "/api/turns/#{URI.encode(spelling)}")
      assert_error(response, 404, "turns", "not_found")
      assert_application_headers(response)
    end
  end

  test "AC6 applies the AU2 precedence table outside observer reads", ctx do
    for %{path: path, resource: resource} <- core_detail_cases(ctx),
        resource not in ["sessions", "transcript messages", "read markers"] do
      cases = [
        {path, "", 401, "auth_failed", nil, [:bearer_auth]},
        {path, "invalid-token", 401, "auth_failed", nil, [:bearer_auth]},
        {path <> "?asUser=", "tbc_core_detail", 400, "invalid_message", nil,
         [:bearer_auth, :query_decode, :principal_resolution]},
        {path <> "?asUser=carla&asUser=carla", "tbc_core_detail", 400, "invalid_as_user", nil,
         [:bearer_auth, :query_decode, :principal_resolution]},
        {path <> "?asUser=carla", nil, 400, "invalid_as_user", nil,
         [:bearer_auth, :query_decode, :principal_resolution]},
        {path <> "?asUser=carla%zz", nil, 400, "malformed_query", nil,
         [:bearer_auth, :query_decode]},
        {path <> "?unsupported=1", nil, 400, "invalid_filter", nil,
         [:bearer_auth, :query_decode, :principal_resolution, :request_validation]}
      ]

      ordinary_session = get(ctx, path, ctx.admin_session.cli_token)
      selected_session = get(ctx, path <> "?asUser=mallory", ctx.admin_session.cli_token)
      assert selected_session.status == ordinary_session.status
      assert JSON.decode!(selected_session.resp_body) == JSON.decode!(ordinary_session.resp_body)

      for {request_path, bearer, status, code, message, operations} <- cases do
        {response, trace} = traced_get(ctx, request_path, bearer)
        assert_error(response, status, resource, code, message)
        assert_application_headers(response)
        assert operation_trace(trace, resource) == operations
        refute Enum.any?(trace, &match?({:sql_query, _, _}, &1))
        refute Enum.any?(trace, &match?({:shared_lookup, _, _}, &1))
      end
    end

    marker_as_session = get(ctx, "/api/read-markers/core-scope", ctx.admin_session.cli_token)
    assert marker_as_session.status == 200
    assert JSON.decode!(marker_as_session.resp_body)["resource"] == "read markers"
    assert_application_headers(marker_as_session)
  end

  test "org token reads core details without naming a user", ctx do
    for %{path: path, resource: resource} <- core_detail_cases(ctx) do
      response = get(ctx, path, "tbc_core_detail")
      assert response.status == 200, "#{path}: #{response.resp_body}"
      assert_application_headers(response)
      assert JSON.decode!(response.resp_body)["resource"] == resource
    end
  end

  test "AC3 and AC7 trace one shared lookup, one fixed statement, one AU4 boundary, and one encoder",
       ctx do
    outsider = outsider_device(ctx)

    for row <- core_detail_cases(ctx) do
      {success, success_trace} = traced_get(ctx, row.path, ctx.token)
      assert success.status == 200
      assert_application_headers(success)
      assert_trace(success_trace, row, :success)

      {forbidden, forbidden_trace} = traced_get(ctx, row.path, outsider.token)
      {unknown, unknown_trace} = traced_get(ctx, unknown_path(row), outsider.token)

      assert_error(forbidden, 404, row.resource, "not_found")
      assert_application_headers(forbidden)
      assert_application_headers(unknown)
      assert forbidden.status == unknown.status
      assert forbidden.resp_body == unknown.resp_body
      assert response_application_headers(forbidden) == response_application_headers(unknown)
      assert fixed_selection_trace(forbidden_trace) == fixed_selection_trace(unknown_trace)
      assert_trace(forbidden_trace, row, :denied)
      assert_trace(unknown_trace, row, :denied)
    end
  end

  test "AC7 covers every nine-resource AU4 grant and all decision-request kinds", ctx do
    admin = %{kind: "user", id: "admin", is_admin: true}
    owner = %{kind: "user", id: "carla", is_admin: false}
    session = %{kind: "session", id: ctx.admin_session.session_key, is_admin: false}
    denied_user = %{kind: "user", id: "outsider", is_admin: false}
    outsider = outsider_device(ctx)
    outsider_session = ensure_main_session(ctx.db, "outsider")
    other_session = %{kind: "session", id: outsider_session.session_key, is_admin: false}

    grants = %{
      "work items" => [admin, owner, session],
      "assignments" => [admin, owner, session],
      "wakes" => [admin, owner, session],
      "turns" => [admin, owner, session],
      "decision requests" => [admin, owner],
      "sessions" => [admin, owner, session],
      "devices" => [admin],
      "artifacts" => [admin, owner, session],
      "read markers" => [owner]
    }

    for row <- core_detail_cases(ctx) do
      for principal <- Map.fetch!(grants, row.resource) do
        assert query_case(ctx, row, principal) != nil,
               "#{row.resource} denied #{inspect(principal)}"
      end

      for principal <- [denied_user] -- Map.fetch!(grants, row.resource) do
        assert query_case(ctx, row, principal) == nil,
               "#{row.resource} admitted #{inspect(principal)}"
      end

      if row.resource == "read markers" do
        assert query_case(ctx, row, other_session) == nil,
               "#{row.resource} admitted #{inspect(other_session)}"
      else
        assert query_case(ctx, row, other_session) != nil,
               "#{row.resource} denied #{inspect(other_session)}"
      end
    end

    for {kind, row, allowed, denied} <- decision_kind_rows(ctx) do
      for principal <- allowed do
        assert StateVisibility.core_detail_visible?(ctx.db, "decision requests", row, principal),
               "#{kind} denied #{inspect(principal)}"
      end

      refute StateVisibility.core_detail_visible?(ctx.db, "decision requests", row, denied),
             "#{kind} admitted #{inspect(denied)}"
    end

    for row <- decision_route_cases(ctx) do
      success = get(ctx, row.path)
      assert success.status == 200
      assert_application_headers(success)

      assert raw_json_value(success.resp_body, "item") ==
               StateResources.encode_item(row.resource, row.item, ctx.catalog)

      session = get(ctx, row.path, ctx.admin_session.cli_token)
      assert session.status == 200
      assert_application_headers(session)

      {forbidden, forbidden_trace} = traced_get(ctx, row.path, outsider.token)
      {unknown, unknown_trace} = traced_get(ctx, unknown_path(row), outsider.token)
      assert_error(forbidden, 404, row.resource, "not_found")
      assert forbidden.resp_body == unknown.resp_body
      assert_application_headers(forbidden)
      assert_application_headers(unknown)
      assert fixed_selection_trace(forbidden_trace) == fixed_selection_trace(unknown_trace)
    end
  end

  test "AC5 binds the same read-marker scope key to the resolved user", ctx do
    Devices.add_user(ctx.db, "alice", false)

    {:pending, _device} =
      Devices.pair(ctx.db, %{
        device_id: "alice-device",
        claimed_name: "Alice",
        platform: nil,
        model: nil
      })

    alice = Devices.approve(ctx.db, "alice-device", "alice")
    {:ok, true, _row} = ReadMarkers.set(ctx.db, "alice", "core-scope", "alice-cursor")

    carla_response = get(ctx, "/api/read-markers/core-scope")
    alice_response = get(ctx, "/api/read-markers/core-scope", alice.token)

    assert JSON.decode!(carla_response.resp_body)["item"] == %{
             "marker" => "cursor",
             "rowVersion" => JSON.decode!(carla_response.resp_body)["item"]["rowVersion"],
             "scopeKey" => "core-scope",
             "updatedAt" => JSON.decode!(carla_response.resp_body)["item"]["updatedAt"],
             "userId" => "carla"
           }

    assert JSON.decode!(alice_response.resp_body)["item"]["userId"] == "alice"
    assert JSON.decode!(alice_response.resp_body)["item"]["marker"] == "alice-cursor"
    refute carla_response.resp_body == alice_response.resp_body
    assert_application_headers(carla_response)
    assert_application_headers(alice_response)
  end

  test "credentialless observers read sessions and their messages without changing bearer reads",
       ctx do
    session_key = ctx.admin_session.session_key
    user_message_id = "observer-user-message"
    reply_message_id = "observer-assistant-reply"

    query!(
      ctx.db,
      """
      INSERT INTO messages
        (id, sessionKey, role, content, timestamp, sender, llmVisibleMessageId, attachments)
      VALUES (?1, ?2, 'user', 'observer question', 1, 'user:carla', ?1, '[]')
      """,
      [user_message_id, session_key]
    )

    query!(
      ctx.db,
      """
      INSERT INTO messages
        (id, sessionKey, role, content, timestamp, sender, replyToMessageId,
         llmVisibleMessageId, attachments)
      VALUES (?1, ?2, 'assistant', 'observer answer', 2, 'agent:main', ?3, ?1, '[]')
      """,
      [reply_message_id, session_key, user_message_id]
    )

    anonymous_sessions = get_without_authorization(ctx, "/api/sessions?limit=1")
    anonymous_all_sessions = get_without_authorization(ctx, "/api/sessions")
    org_sessions = get(ctx, "/api/sessions?limit=1", ctx.opts[:cli_token])

    assert anonymous_sessions.status == 200
    assert_application_headers(anonymous_sessions)

    assert JSON.decode!(anonymous_sessions.resp_body)["items"] ==
             JSON.decode!(org_sessions.resp_body)["items"]

    session_cursor = JSON.decode!(anonymous_sessions.resp_body)["page"]["newestCursor"]

    assert get_without_authorization(
             ctx,
             "/api/sessions?limit=1&after=#{URI.encode_www_form(session_cursor)}"
           ).status == 200

    admin_with_observer_cursor =
      get(
        ctx,
        "/api/sessions?limit=1&after=#{URI.encode_www_form(session_cursor)}",
        ctx.opts[:cli_token]
      )

    assert admin_with_observer_cursor.status == 200

    assert JSON.decode!(admin_with_observer_cursor.resp_body)["items"] ==
             JSON.decode!(org_sessions.resp_body)["items"]

    org_session_cursor = JSON.decode!(org_sessions.resp_body)["page"]["newestCursor"]

    observer_with_admin_cursor =
      get_without_authorization(
        ctx,
        "/api/sessions?limit=1&after=#{URI.encode_www_form(org_session_cursor)}"
      )

    assert observer_with_admin_cursor.status == 200

    assert JSON.decode!(observer_with_admin_cursor.resp_body)["items"] ==
             JSON.decode!(anonymous_sessions.resp_body)["items"]

    additive = rewrite_cursor(org_session_cursor, &Map.put(&1, "futureMetadata", true))

    from_additive =
      get_without_authorization(ctx, "/api/sessions?limit=1&after=#{additive}")

    assert from_additive.status == 200
    assert from_additive.resp_body == observer_with_admin_cursor.resp_body

    unbound = rewrite_cursor(additive, &Map.delete(&1, "principalId"))
    refused = get_without_authorization(ctx, "/api/sessions?limit=1&after=#{unbound}")
    assert refused.status == 400
    assert JSON.decode!(refused.resp_body)["error"]["code"] == "invalid_cursor"

    anonymous_session = get_without_authorization(ctx, "/api/sessions/#{session_key}")
    org_session = get(ctx, "/api/sessions/#{session_key}", ctx.opts[:cli_token])
    assert anonymous_session.status == 200

    assert JSON.decode!(anonymous_session.resp_body)["item"] ==
             JSON.decode!(org_session.resp_body)["item"]

    message_path = "/api/sessions/#{session_key}/messages"
    anonymous_messages = get_without_authorization(ctx, message_path)
    org_messages = get(ctx, message_path, ctx.opts[:cli_token])

    assert anonymous_messages.status == 200
    assert_application_headers(anonymous_messages)

    assert JSON.decode!(anonymous_messages.resp_body)["items"] ==
             JSON.decode!(org_messages.resp_body)["items"]

    anonymous_message_page = get_without_authorization(ctx, message_path <> "?limit=1")
    org_message_page = get(ctx, message_path <> "?limit=1", ctx.opts[:cli_token])

    anonymous_message_cursor =
      JSON.decode!(anonymous_message_page.resp_body)["page"]["newestCursor"]

    org_message_cursor = JSON.decode!(org_message_page.resp_body)["page"]["newestCursor"]

    observer_with_org_message_cursor =
      get_without_authorization(
        ctx,
        message_path <> "?limit=1&after=#{URI.encode_www_form(org_message_cursor)}"
      )

    org_with_observer_message_cursor =
      get(
        ctx,
        message_path <> "?limit=1&after=#{URI.encode_www_form(anonymous_message_cursor)}",
        ctx.opts[:cli_token]
      )

    assert observer_with_org_message_cursor.status == 200
    assert org_with_observer_message_cursor.status == 200

    # Without `asUser`, both reads use the same observer principal, so these
    # cursors are valid across both reads and continue after the newest message.
    observer_after_org_cursor = JSON.decode!(observer_with_org_message_cursor.resp_body)
    org_after_observer_cursor = JSON.decode!(org_with_observer_message_cursor.resp_body)

    assert observer_after_org_cursor["items"] == []
    assert observer_after_org_cursor["page"]["hasMoreBefore"] == true
    assert observer_after_org_cursor["page"]["hasMoreAfter"] == false

    assert org_after_observer_cursor["items"] == []
    assert org_after_observer_cursor["page"]["hasMoreBefore"] == true
    assert org_after_observer_cursor["page"]["hasMoreAfter"] == false

    message_cursor = JSON.decode!(anonymous_messages.resp_body)["page"]["newestCursor"]

    assert get_without_authorization(
             ctx,
             message_path <> "?limit=1&after=#{URI.encode_www_form(message_cursor)}"
           ).status == 200

    for message_id <- [user_message_id, reply_message_id] do
      path = "/api/sessions/#{session_key}/messages/#{message_id}"
      anonymous_message = get_without_authorization(ctx, path)
      org_message = get(ctx, path, ctx.opts[:cli_token])

      assert anonymous_message.status == 200

      assert JSON.decode!(anonymous_message.resp_body)["item"] ==
               JSON.decode!(org_message.resp_body)["item"]
    end

    selected_sessions = get_without_authorization(ctx, "/api/sessions?asUser=carla")
    selected_sessions_org = get(ctx, "/api/sessions?asUser=carla", ctx.opts[:cli_token])
    assert selected_sessions.status == 200
    assert selected_sessions.resp_body == selected_sessions_org.resp_body

    selected_session = get_without_authorization(ctx, "/api/sessions/#{session_key}?asUser=carla")

    selected_session_org =
      get(ctx, "/api/sessions/#{session_key}?asUser=carla", ctx.opts[:cli_token])

    assert selected_session.status == 200
    assert selected_session.resp_body == selected_session_org.resp_body

    selected_session_bearer =
      get(ctx, "/api/sessions/#{session_key}?asUser=carla", ctx.admin_session.cli_token)

    assert selected_session_bearer.status == 200
    assert selected_session_bearer.resp_body == selected_session_org.resp_body

    assert get_without_authorization(ctx, "/api/sessions/#{session_key}?asUser=").resp_body ==
             anonymous_session.resp_body

    assert get_without_authorization(ctx, "/api/sessions/#{session_key}?asUser=carla%zz").resp_body ==
             anonymous_session.resp_body

    repeated_session_last =
      get_without_authorization(ctx, "/api/sessions/#{session_key}?asUser=alice&asUser=carla")

    assert repeated_session_last.status == 200
    assert repeated_session_last.resp_body == selected_session_org.resp_body

    selected_messages = get_without_authorization(ctx, message_path <> "?asUser=carla")
    selected_messages_org = get(ctx, message_path <> "?asUser=carla", ctx.opts[:cli_token])
    assert selected_messages.status == 200
    assert selected_messages.resp_body == selected_messages_org.resp_body

    selected_messages_bearer =
      get(ctx, message_path <> "?asUser=carla", ctx.admin_session.cli_token)

    assert selected_messages_bearer.status == 200
    assert selected_messages_bearer.resp_body == selected_messages_org.resp_body

    for message_id <- [user_message_id, reply_message_id] do
      path = message_path <> "/#{message_id}?asUser=carla"
      selected = get_without_authorization(ctx, path)
      selected_org = get(ctx, path, ctx.opts[:cli_token])
      assert selected.status == 200
      assert selected.resp_body == selected_org.resp_body
    end

    assert get_without_authorization(ctx, "/api/sessions?asUser=").resp_body ==
             anonymous_sessions.resp_body

    assert get_without_authorization(ctx, "/api/sessions?asUser=carla%zz").resp_body ==
             anonymous_sessions.resp_body

    assert get_without_authorization(ctx, "/api/sessions?asUser=alice&asUser=").resp_body ==
             anonymous_sessions.resp_body

    assert get_without_authorization(ctx, message_path <> "?asUser=").resp_body ==
             anonymous_messages.resp_body

    assert get_without_authorization(ctx, message_path <> "?asUser=carla%zz").resp_body ==
             anonymous_messages.resp_body

    for message_id <- [user_message_id, reply_message_id] do
      path = message_path <> "/#{message_id}"

      assert get_without_authorization(ctx, path <> "?asUser=").resp_body ==
               get_without_authorization(ctx, path).resp_body

      assert get_without_authorization(ctx, path <> "?asUser=carla%zz").resp_body ==
               get_without_authorization(ctx, path).resp_body
    end

    Devices.add_user(ctx.db, "alice", false)
    ensure_main_session(ctx.db, "alice")

    carla_session_page =
      get_without_authorization(ctx, "/api/sessions?asUser=carla&limit=1")

    alice_session_page =
      get_without_authorization(ctx, "/api/sessions?asUser=alice&limit=1")

    carla_with_alice_session_cursor =
      get_without_authorization(
        ctx,
        "/api/sessions?asUser=carla&limit=1&after=#{URI.encode_www_form(JSON.decode!(alice_session_page.resp_body)["page"]["newestCursor"])}"
      )

    alice_with_carla_session_cursor =
      get_without_authorization(
        ctx,
        "/api/sessions?asUser=alice&limit=1&after=#{URI.encode_www_form(JSON.decode!(carla_session_page.resp_body)["page"]["newestCursor"])}"
      )

    assert carla_with_alice_session_cursor.status == 200
    assert alice_with_carla_session_cursor.status == 200

    assert JSON.decode!(carla_with_alice_session_cursor.resp_body)["items"] ==
             JSON.decode!(carla_session_page.resp_body)["items"]

    assert JSON.decode!(alice_with_carla_session_cursor.resp_body)["items"] ==
             JSON.decode!(alice_session_page.resp_body)["items"]

    repeated_last =
      get_without_authorization(ctx, "/api/sessions?asUser=carla&asUser=alice")

    repeated_last_org = get(ctx, "/api/sessions?asUser=alice", ctx.opts[:cli_token])
    assert repeated_last.status == 200
    assert repeated_last.resp_body == repeated_last_org.resp_body

    repeated_messages_last =
      get_without_authorization(ctx, message_path <> "?asUser=alice&asUser=carla")

    assert repeated_messages_last.status == 200
    assert repeated_messages_last.resp_body == selected_messages_org.resp_body

    mismatched_session_selector =
      get(ctx, "/api/sessions/#{session_key}?asUser=mallory", ctx.admin_session.cli_token)

    assert mismatched_session_selector.status == 200

    assert mismatched_session_selector.resp_body ==
             get(ctx, "/api/sessions/#{session_key}", ctx.admin_session.cli_token).resp_body

    mismatched_message_selector =
      get(ctx, message_path <> "?asUser=mallory", ctx.admin_session.cli_token)

    assert mismatched_message_selector.status == 200

    assert mismatched_message_selector.resp_body ==
             get(ctx, message_path, ctx.admin_session.cli_token).resp_body

    for {path, expected} <- [
          {"/api/sessions/#{session_key}?asUser=mallory",
           get(ctx, "/api/sessions/#{session_key}", ctx.admin_device.token)},
          {message_path <> "?asUser=mallory", get(ctx, message_path, ctx.admin_device.token)}
        ] do
      response = get(ctx, path, ctx.admin_device.token)
      assert response.status == 200
      assert response.resp_body == expected.resp_body
    end

    for {path, token} <- [
          {"/api/sessions/#{session_key}", ctx.admin_session.cli_token},
          {message_path, ctx.admin_session.cli_token},
          {"/api/sessions/#{session_key}", ctx.admin_device.token},
          {message_path, ctx.admin_device.token}
        ],
        selector <- ["asUser=", "asUser=carla%zz"] do
      expected = get(ctx, path, token)
      response = get(ctx, path <> "?" <> selector, token)
      assert response.status == 200
      assert response.resp_body == expected.resp_body
    end

    current_selected_sessions_org =
      get(ctx, "/api/sessions?asUser=carla", ctx.opts[:cli_token])

    for authorization <- ["", "Bearer ", "Basic malformed", "Bearer invalid-token"] do
      headers = [{"authorization", authorization}]
      session_response = get_without_authorization(ctx, "/api/sessions", headers)
      message_response = get_without_authorization(ctx, message_path, headers)
      current_observer_sessions = get_without_authorization(ctx, "/api/sessions")
      assert session_response.status == 200

      assert Enum.map(JSON.decode!(session_response.resp_body)["items"], & &1["sessionKey"]) ==
               Enum.map(
                 JSON.decode!(current_observer_sessions.resp_body)["items"],
                 & &1["sessionKey"]
               )

      assert message_response.status == 200

      assert JSON.decode!(message_response.resp_body)["items"] ==
               JSON.decode!(anonymous_messages.resp_body)["items"]

      selected_session_fallback =
        get_without_authorization(ctx, "/api/sessions?asUser=carla%zz", headers)

      selected_message_fallback =
        get_without_authorization(ctx, message_path <> "?asUser=carla%zz", headers)

      selected_session_with_bad_bearer =
        get_without_authorization(ctx, "/api/sessions?asUser=carla", headers)

      selected_message_with_bad_bearer =
        get_without_authorization(ctx, message_path <> "?asUser=carla", headers)

      assert selected_session_fallback.status == 200

      current_observer_session_keys =
        get_without_authorization(ctx, "/api/sessions")
        |> then(&JSON.decode!(&1.resp_body))
        |> Map.fetch!("items")
        |> Enum.map(& &1["sessionKey"])

      assert Enum.map(
               JSON.decode!(selected_session_fallback.resp_body)["items"],
               & &1["sessionKey"]
             ) ==
               current_observer_session_keys

      assert selected_message_fallback.status == 200

      assert JSON.decode!(selected_message_fallback.resp_body)["items"] ==
               JSON.decode!(anonymous_messages.resp_body)["items"]

      assert selected_session_with_bad_bearer.status == 200

      assert JSON.decode!(selected_session_with_bad_bearer.resp_body)["items"] ==
               JSON.decode!(current_selected_sessions_org.resp_body)["items"]

      assert selected_message_with_bad_bearer.status == 200
      assert selected_message_with_bad_bearer.resp_body == selected_messages_org.resp_body

      session_detail =
        get_without_authorization(ctx, "/api/sessions/#{session_key}", headers)

      assert session_detail.status == 200
      assert session_detail.resp_body == anonymous_session.resp_body

      for message_id <- [user_message_id, reply_message_id] do
        path = message_path <> "/#{message_id}"
        detail = get_without_authorization(ctx, path, headers)
        expected = get_without_authorization(ctx, path)
        assert detail.status == 200
        assert detail.resp_body == expected.resp_body
      end
    end

    assert_error(
      get_without_authorization(ctx, "/api/work-items"),
      401,
      "work items",
      "auth_failed"
    )
  end

  test "credentialless marker reads apply AU2 selection and all-user collection", ctx do
    Devices.add_user(ctx.db, "alice", false)
    Devices.add_user(ctx.db, "bob", false)

    for scope_key <- ["chat:one", "chat:two", "chat:three"] do
      assert {:ok, true, _marker} =
               ReadMarkers.set(ctx.db, "alice", scope_key, "cursor-#{scope_key}")
    end

    assert {:ok, true, _marker} = ReadMarkers.set(ctx.db, "bob", "chat:one", "bob-cursor-one")
    assert {:ok, true, _marker} = ReadMarkers.set(ctx.db, "bob", "chat:other", "bob-cursor")
    assert {:ok, true, _marker} = ReadMarkers.set(ctx.db, "carla", "chat:admin", "admin-cursor")

    all_markers = get_without_authorization(ctx, "/api/read-markers")
    admin_markers = get(ctx, "/api/read-markers", ctx.opts[:cli_token])
    assert all_markers.status == 200

    all_marker_users = JSON.decode!(all_markers.resp_body)["items"] |> Enum.map(& &1["userId"])
    assert "alice" in all_marker_users
    assert "bob" in all_marker_users
    assert "carla" in all_marker_users

    admin_marker_users =
      JSON.decode!(admin_markers.resp_body)["items"] |> Enum.map(& &1["userId"])

    assert admin_marker_users == ["carla", "carla"]

    admin_marker_scopes =
      JSON.decode!(admin_markers.resp_body)["items"] |> Enum.map(& &1["scopeKey"])

    assert admin_marker_scopes == ["chat:admin", "core-scope"]

    selected_admin_markers = get_without_authorization(ctx, "/api/read-markers?asUser=carla")
    assert selected_admin_markers.status == 200

    selected_admin_items = JSON.decode!(selected_admin_markers.resp_body)["items"]
    assert Enum.map(selected_admin_items, & &1["userId"]) == ["carla", "carla"]
    assert Enum.map(selected_admin_items, & &1["scopeKey"]) == ["chat:admin", "core-scope"]

    selected_admin_org =
      get(ctx, "/api/read-markers?asUser=carla", ctx.opts[:cli_token])

    assert selected_admin_org.status == 200
    assert selected_admin_org.resp_body == selected_admin_markers.resp_body

    assert get_without_authorization(ctx, "/api/read-markers?asUser=").resp_body ==
             all_markers.resp_body

    assert get_without_authorization(ctx, "/api/read-markers?asUser=alice%zz").resp_body ==
             all_markers.resp_body

    assert get_without_authorization(ctx, "/api/read-markers?asUser=alice&asUser=").resp_body ==
             all_markers.resp_body

    org_empty_selector =
      get(ctx, "/api/read-markers?asUser=", ctx.opts[:cli_token])

    assert org_empty_selector.status == 200
    assert org_empty_selector.resp_body == admin_markers.resp_body

    repeated_last = get_without_authorization(ctx, "/api/read-markers?asUser=alice&asUser=bob")
    bob_only = get_without_authorization(ctx, "/api/read-markers?asUser=bob")
    assert repeated_last.status == 200
    assert repeated_last.resp_body == bob_only.resp_body

    first = get_without_authorization(ctx, "/api/read-markers?asUser=alice&limit=1")
    first_org = get(ctx, "/api/read-markers?asUser=alice&limit=1", ctx.opts[:cli_token])

    assert first.status == 200
    assert_application_headers(first)
    assert first.resp_body == first_org.resp_body

    first_body = JSON.decode!(first.resp_body)
    assert [%{"userId" => "alice"} = first_item] = first_body["items"]
    assert is_binary(first_body["page"]["newestCursor"])

    bob_first = get_without_authorization(ctx, "/api/read-markers?asUser=bob&limit=1")
    bob_first_body = JSON.decode!(bob_first.resp_body)
    assert [%{"userId" => "bob"}] = bob_first_body["items"]

    bob_with_alice_cursor =
      get_without_authorization(
        ctx,
        "/api/read-markers?asUser=bob&limit=1&after=#{URI.encode_www_form(first_body["page"]["newestCursor"])}"
      )

    alice_with_bob_cursor =
      get_without_authorization(
        ctx,
        "/api/read-markers?asUser=alice&limit=1&after=#{URI.encode_www_form(bob_first_body["page"]["newestCursor"])}"
      )

    assert bob_with_alice_cursor.status == 200
    assert alice_with_bob_cursor.status == 200

    assert JSON.decode!(bob_with_alice_cursor.resp_body)["items"] ==
             bob_first_body["items"]

    assert JSON.decode!(alice_with_bob_cursor.resp_body)["items"] == first_body["items"]

    second =
      get_without_authorization(
        ctx,
        "/api/read-markers?asUser=alice&limit=1&after=#{URI.encode_www_form(first_body["page"]["newestCursor"])}"
      )

    assert second.status == 200
    assert [%{"userId" => "alice"} = second_item] = JSON.decode!(second.resp_body)["items"]
    refute first_item["scopeKey"] == second_item["scopeKey"]

    all_alice_markers = get_without_authorization(ctx, "/api/read-markers?asUser=alice")
    assert all_alice_markers.status == 200

    assert Enum.all?(
             JSON.decode!(all_alice_markers.resp_body)["items"],
             &(&1["userId"] == "alice")
           )

    unknown_user_markers = get_without_authorization(ctx, "/api/read-markers?asUser=unregistered")
    assert unknown_user_markers.status == 200
    assert JSON.decode!(unknown_user_markers.resp_body)["items"] == []

    assert_error(
      get_without_authorization(ctx, "/api/read-markers/chat%3Aone?asUser=unregistered"),
      404,
      "read markers",
      "not_found"
    )

    detail = get_without_authorization(ctx, "/api/read-markers/chat%3Aone?asUser=alice")
    detail_org = get(ctx, "/api/read-markers/chat%3Aone?asUser=alice", ctx.opts[:cli_token])
    assert detail.status == 200
    assert detail.resp_body == detail_org.resp_body

    session_markers = get(ctx, "/api/read-markers", ctx.admin_session.cli_token)

    mismatched_session_markers =
      get(ctx, "/api/read-markers?asUser=mallory", ctx.admin_session.cli_token)

    assert mismatched_session_markers.status == 200
    assert mismatched_session_markers.resp_body == session_markers.resp_body

    for {token, expected} <- [
          {ctx.admin_session.cli_token, session_markers},
          {ctx.admin_device.token, get(ctx, "/api/read-markers", ctx.admin_device.token)}
        ],
        selector <- ["asUser=", "asUser=alice%zz"] do
      response = get(ctx, "/api/read-markers?" <> selector, token)
      assert response.status == 200
      assert response.resp_body == expected.resp_body
    end

    for response <- [session_markers, get(ctx, "/api/read-markers", ctx.admin_device.token)] do
      items = JSON.decode!(response.resp_body)["items"]
      assert Enum.map(items, & &1["userId"]) == ["carla", "carla"]
      assert Enum.map(items, & &1["scopeKey"]) == ["chat:admin", "core-scope"]
    end

    scoped_collection =
      get_without_authorization(ctx, "/api/read-markers?scopeKey=chat%3Aone")

    scoped_detail = get_without_authorization(ctx, "/api/read-markers/chat%3Aone")
    assert scoped_collection.status == 200
    assert scoped_detail.status == 200
    assert scoped_detail.resp_body == scoped_collection.resp_body

    scoped_rows = JSON.decode!(scoped_detail.resp_body)["items"]
    assert Enum.map(scoped_rows, & &1["userId"]) == ["alice", "bob"]

    empty_selector_detail =
      get_without_authorization(ctx, "/api/read-markers/chat%3Aone?asUser=")

    assert empty_selector_detail.status == 200
    assert empty_selector_detail.resp_body == scoped_detail.resp_body

    malformed_selector_detail =
      get_without_authorization(ctx, "/api/read-markers/chat%3Aone?asUser=alice%zz")

    assert malformed_selector_detail.status == 200
    assert malformed_selector_detail.resp_body == scoped_detail.resp_body

    repeated_selector_detail =
      get_without_authorization(ctx, "/api/read-markers/chat%3Aone?asUser=alice&asUser=bob")

    last_selector_detail =
      get_without_authorization(ctx, "/api/read-markers/chat%3Aone?asUser=bob")

    assert repeated_selector_detail.status == 200
    assert repeated_selector_detail.resp_body == last_selector_detail.resp_body

    for authorization <- ["", "Bearer ", "Basic malformed", "Bearer invalid-token"] do
      response =
        get_without_authorization(ctx, "/api/read-markers", [{"authorization", authorization}])

      assert response.status == 200
      assert response.resp_body == all_markers.resp_body

      detail_response =
        get_without_authorization(ctx, "/api/read-markers/chat%3Aone", [
          {"authorization", authorization}
        ])

      missing_detail_response =
        get_without_authorization(ctx, "/api/read-markers/chat%3Amissing", [
          {"authorization", authorization}
        ])

      assert detail_response.status == 200
      assert detail_response.resp_body == scoped_detail.resp_body
      assert_error(missing_detail_response, 404, "read markers", "not_found")

      unusable_selector_detail =
        get_without_authorization(ctx, "/api/read-markers/chat%3Aone?asUser=alice%zz", [
          {"authorization", authorization}
        ])

      selected_with_bad_bearer =
        get_without_authorization(ctx, "/api/read-markers?asUser=alice", [
          {"authorization", authorization}
        ])

      selected_detail_with_bad_bearer =
        get_without_authorization(ctx, "/api/read-markers/chat%3Aone?asUser=alice", [
          {"authorization", authorization}
        ])

      assert unusable_selector_detail.status == 200
      assert unusable_selector_detail.resp_body == scoped_detail.resp_body
      assert selected_with_bad_bearer.status == 200
      assert selected_with_bad_bearer.resp_body == all_alice_markers.resp_body
      assert selected_detail_with_bad_bearer.status == 200
      assert selected_detail_with_bad_bearer.resp_body == detail.resp_body
    end

    assert_error(
      get_without_authorization(ctx, "/api/read-markers/chat%3Amissing"),
      404,
      "read markers",
      "not_found"
    )
  end

  test "AC8 forces every shared failure stage to the closed projection error", ctx do
    for %{path: path, resource: resource} <- core_detail_cases(ctx),
        stage <- [:lookup, :schema, :serializer, :encoder] do
      probe = fn candidate_resource, candidate_stage ->
        if {candidate_resource, candidate_stage} == {resource, stage},
          do: raise(ArgumentError, "forced core-detail #{stage} failure")

        :ok
      end

      faulted = %{ctx | opts: Keyword.put(ctx.opts, :core_detail_probe, probe)}
      {response, log} = ExUnit.CaptureLog.with_log(fn -> get(faulted, path) end)
      assert_error(response, 500, resource, "projection_invalid")

      # The server log keeps the exception class and phase, not its message.
      assert log =~ "state projection failed phase="
      assert log =~ ~s(resource=#{inspect(resource)} error=ArgumentError)
      refute log =~ "forced core-detail"
      assert_application_headers(response)
      refute response.resp_body =~ ~s("item":)
    end
  end

  test "AC9 ignores conditional validators and emits only the closed application headers", ctx do
    for %{path: path} <- core_detail_cases(ctx) do
      ordinary = get(ctx, path)

      conditional =
        get(ctx, path, nil, [
          {"if-none-match", ~s("stale")},
          {"if-modified-since", "Thu, 01 Jan 1970 00:00:00 GMT"}
        ])

      assert conditional.status == 200
      assert conditional.resp_body == ordinary.resp_body
      assert_application_headers(conditional)
    end
  end

  test "AC10 fixes all R7 shapes, types, secret structure, and 1,000-order bytes", ctx do
    populate_ac10_rows!(ctx)
    :rand.seed(:exsss, {29, 211, 997})

    for %{
          resource: resource,
          path: path,
          row: source_row,
          item: item,
          serializer: serializer
        } <-
          core_detail_cases(ctx) do
      expected_keys = Map.fetch!(@r7_fields, resource) |> MapSet.new()
      assert MapSet.new(Map.keys(item)) == expected_keys
      refute StateResources.item_has_secret_fields?(item)
      assert_wire_contract(resource, item)
      assert_populated_contract(resource, item)

      expected = StateResources.encode_item(resource, item, ctx.catalog)
      assert_ordered_fields(expected, Map.fetch!(@r7_fields, resource))
      response = get(ctx, path)
      assert response.status == 200
      assert_application_headers(response)
      assert raw_json_value(response.resp_body, "item") == expected

      for _iteration <- 1..1_000 do
        randomized_source = randomized_source(resource, source_row)
        randomized_item = serializer.(randomized_source)
        assert StateResources.encode_item(resource, randomized_item, ctx.catalog) == expected
      end
    end

    kinds =
      for row <- decision_route_cases(ctx) do
        response = get(ctx, row.path)
        assert response.status == 200
        assert_application_headers(response)

        assert raw_json_value(response.resp_body, "item") ==
                 StateResources.encode_item(row.resource, row.item, ctx.catalog)

        assert_wire_contract(row.resource, row.item)
        row.item["kind"]
      end

    assert kinds == ~w(statute effort agent)
  end

  test "turn and device expose one canonical key and authoritative refs", ctx do
    turn_row = StateResources.query_turn_by_seq(ctx.db, ctx.turn_seq)
    turn = StateResources.turn(turn_row)

    device =
      ctx.db |> StateResources.query_device(ctx.admin_device.device_id) |> StateResources.device()

    assert turn["seq"] == ctx.turn_seq
    refute Map.has_key?(turn, "turnSeq")
    assert device["deviceId"] == ctx.admin_device.device_id
    refute Map.has_key?(device, "id")

    turn_notice =
      Publisher.committed_notice("turn.started", turn_row, %{
        "sessionKey" => ctx.admin_session.session_key
      })

    device_notice = Publisher.committed_notice("device.approved", device, %{})

    assert turn_notice["refs"]["turnSeq"] == ctx.turn_seq
    assert device_notice["refs"]["deviceId"] == ctx.admin_device.device_id
  end

  defp core_detail_cases(ctx) do
    call = %{
      principal: {:user, "carla"},
      rest_principal: %{kind: "user", id: "carla", is_admin: true},
      params: %{}
    }

    [
      case_row(
        "work items",
        "/api/work-items/#{ctx.work_item.id}",
        "work_item.created",
        %{"workItemId" => ctx.work_item.id},
        StateResources.query_work_item(ctx.db, ctx.work_item.id, call),
        &StateResources.work_item/1
      ),
      case_row(
        "assignments",
        "/api/assignments/#{ctx.assignment.id}",
        "assignment.opened",
        %{"assignmentId" => ctx.assignment.id},
        StateResources.query_assignment(ctx.db, ctx.assignment.id, call),
        &StateResources.assignment/1
      ),
      case_row(
        "wakes",
        "/api/wakes/#{ctx.wake.wake_id}",
        "wake.scheduled",
        %{"wakeId" => ctx.wake.wake_id},
        StateResources.query_wake(ctx.db, ctx.wake.wake_id),
        &StateResources.wake/1
      ),
      case_row(
        "turns",
        "/api/turns/#{ctx.turn_seq}",
        "turn.started",
        %{"turnSeq" => ctx.turn_seq},
        StateResources.query_turn_by_seq(ctx.db, ctx.turn_seq),
        &StateResources.turn/1
      ),
      case_row(
        "decision requests",
        "/api/decision-requests/#{ctx.decision_request_id}",
        "decision_request.opened",
        %{"decisionRequestId" => ctx.decision_request_id},
        StateResources.query_decision_request(ctx.db, ctx.decision_request_id),
        &StateResources.decision_request/1
      ),
      case_row(
        "sessions",
        "/api/sessions/#{ctx.admin_session.session_key}",
        "session.spawned",
        %{"sessionKey" => ctx.admin_session.session_key},
        StateResources.query_session(ctx.db, ctx.admin_session.session_key),
        &StateResources.session/1
      ),
      case_row(
        "devices",
        "/api/devices/#{ctx.admin_device.device_id}",
        "device.approved",
        %{"deviceId" => ctx.admin_device.device_id},
        StateResources.query_device(ctx.db, ctx.admin_device.device_id),
        &StateResources.device/1
      ),
      case_row(
        "artifacts",
        "/api/artifacts/#{ctx.artifact.artifact_id}",
        "artifact.recorded",
        %{"artifactId" => ctx.artifact.artifact_id},
        StateResources.query_artifact(ctx.db, ctx.artifact.artifact_id),
        &StateResources.artifact/1
      ),
      case_row(
        "read markers",
        "/api/read-markers/core-scope",
        "read_marker.updated",
        %{"userId" => "carla", "scopeKey" => "core-scope"},
        StateResources.query_read_marker(ctx.db, "carla", "core-scope"),
        &StateResources.read_marker/1
      )
    ]
  end

  defp case_row(resource, path, class, refs, row, serializer) do
    %{
      resource: resource,
      path: path,
      class: class,
      refs: refs,
      row: row,
      serializer: serializer,
      item: serializer.(row)
    }
  end

  defp populate_ac10_rows!(ctx) do
    opaque = "quote:\" snow:雪 newline:\n slash:\\end"
    now = System.system_time(:millisecond) + 10_000

    query!(
      ctx.db,
      """
      UPDATE work_items
      SET title = ?2, specRefName = 'rest-core-detail-routes-v1.md',
          specRefSha256 = ?3, isBug = 1, failReason = ?2,
          routingWakeId = ?4, slateWakeId = ?4, createdInTurnSeq = ?5,
          createdContextKnown = 1
      WHERE id = ?1
      """,
      [ctx.work_item.id, opaque, String.duplicate("a", 64), ctx.wake.wake_id, ctx.turn_seq]
    )

    query!(
      ctx.db,
      """
      UPDATE assignments
      SET subject = ?2, holderRole = 'coder:core-detail', holderFallback = 1,
          reviewsAssignmentId = id, holderHarness = 'claude', holderProvider = 'anthropic'
      WHERE id = ?1
      """,
      [ctx.assignment.id, opaque]
    )

    for path <- ["z-last.ex", "a-first.ex"] do
      query!(ctx.db, "INSERT INTO assignment_files (assignmentId, path) VALUES (?1, ?2)", [
        ctx.assignment.id,
        path
      ])
    end

    query!(
      ctx.db,
      """
      UPDATE wakes
      SET targetRole = 'coder:core-detail', prompt = ?2, state = 'fired', firedAt = ?3,
          reresolve = 'lineage', reresolveSeed = 'seed-雪', reresolveRung = 2,
          conditionKind = 'tests-passed', conditionScope = ?4, conditionAfterId = 7,
          firedBy = 'fallback', rumination = 1, canceledAt = ?3, targetGate = 0,
          class = 'input-needed', classElection = 'sender', deliveryRule = 'route-proof-v1',
          digest = 1, summon = 1
      WHERE wakeId = ?1
      """,
      [ctx.wake.wake_id, opaque, now, ctx.work_item.id]
    )

    query!(
      ctx.db,
      """
      UPDATE turns
      SET wakeId = ?2, prompt = ?3, roleRef = 'coder:core-detail', roleFallback = 1,
          model = 'fable', thinkingLevel = 'medium', harness = 'claude',
          replyAttention = 1, status = 'delivered', owner = 'owner-雪', adapterGen = 2,
          requestRef = 'request-ref', error = ?3, startedAt = ?4, endedAt = ?4,
          publishedAt = ?4
      WHERE seq = ?1
      """,
      [ctx.turn_seq, ctx.wake.wake_id, opaque, now]
    )

    query!(
      ctx.db,
      """
      UPDATE decision_requests
      SET question = ?2, options = ?3, context = ?4, status = 'ruled',
          decision = 'allow', rationale = ?2, ruledBy = 'user:carla', ruledAt = ?5
      WHERE id = ?1
      """,
      [
        ctx.decision_request_id,
        opaque,
        JSON.encode!(["deny \"雪\"", "allow\nlater"]),
        JSON.encode!(%{"z" => %{"snow" => "雪"}, "a" => [1, true, nil, opaque]}),
        now
      ]
    )

    query!(
      ctx.db,
      """
      UPDATE sessions
      SET displayName = ?2, spawnedBy = sessionKey, handle = 'core-detail-handle', adopted = 1,
          overrides = ?3, identityName = 'core-detail-identity',
          identityRevision = 'rev-雪', thinkingLevel = 'medium',
          clearedThroughSeq = ?4, updatedAt = ?5
      WHERE sessionKey = ?1
      """,
      [
        ctx.admin_session.session_key,
        opaque,
        JSON.encode!(%{
          "skills_add" => ["zeta", "alpha", "snow-雪"],
          "guidance_extra" => opaque
        }),
        ctx.turn_seq,
        now
      ]
    )

    query!(
      ctx.db,
      "UPDATE devices SET claimedName = ?2, platform = 'linux-雪', model = 'model-x' WHERE deviceId = ?1",
      [ctx.admin_device.device_id, opaque]
    )

    query!(
      ctx.db,
      """
      UPDATE artifacts
      SET description = ?2, contentSha256 = ?3, recordedTurnEvidence = 'session-concurrent',
          state = 'archived', home = '/archive/雪', updatedAt = ?4
      WHERE artifactId = ?1
      """,
      [ctx.artifact.artifact_id, opaque, String.duplicate("b", 64), now]
    )

    assert {:ok, true, _marker} =
             ReadMarkers.set(ctx.db, "carla", "core-scope", opaque)
  end

  defp query!(db, sql, params) do
    assert {:ok, _rows} = DB.query(db, sql, params)
  end

  defp assert_wire_contract(resource, item) do
    for field <- Map.fetch!(@r7_fields, resource) do
      value = Map.fetch!(item, field)

      cond do
        is_nil(value) ->
          assert field in Map.fetch!(@nullable_fields, resource),
                 "#{resource}.#{field} is unexpectedly nullable"

        field == "rowVersion" ->
          assert is_integer(value) and value > 0

        domain = Map.get(@enum_domains, {resource, field}) ->
          assert value in domain,
                 "#{resource}.#{field}=#{inspect(value)} is outside #{inspect(domain)}"

        {resource, field} == {"read markers", "marker"} ->
          assert (is_integer(value) and value >= 0) or (is_binary(value) and value != ""),
                 "read markers.marker is neither a nonnegative integer nor a nonempty string"

        field in Map.fetch!(@integer_fields, resource) ->
          assert is_integer(value), "#{resource}.#{field} is not an integer"

        field in Map.fetch!(@boolean_fields, resource) ->
          assert is_boolean(value), "#{resource}.#{field} is not a boolean"

        {resource, field} == {"work items", "waiting"} ->
          assert is_boolean(value["agent"]) and is_boolean(value["time"])
          assert is_boolean(value["event"])
          assert is_list(value["userIds"])

        {resource, field} == {"wakes", "waitOn"} ->
          assert is_list(value)
          assert Enum.all?(value, &is_binary(&1["kind"]))

        field == "fyi" ->
          assert is_list(value) and Enum.all?(value, &is_binary/1)

        {resource, field} == {"assignments", "files"} ->
          assert Enum.all?(value, &is_binary/1)

        {resource, field} == {"work items", "holders"} ->
          assert Enum.all?(value, &is_binary/1)

        {resource, field} in [
          {"work items", "attestCounts"},
          {"work items", "verdictCounts"}
        ] ->
          assert Enum.all?(value, fn {key, count} ->
                   is_binary(key) and is_integer(count) and count > 0
                 end)

        {resource, field} == {"work items", "effectiveCommitRefs"} ->
          assert Enum.all?(value, fn ref ->
                   Map.keys(ref) |> Enum.sort() == ~w(commit repo) and
                     is_binary(ref["repo"]) and is_binary(ref["commit"])
                 end)

        {resource, field} == {"work items", "landings"} ->
          assert Enum.all?(value, fn landing ->
                   Map.keys(landing) |> Enum.sort() ==
                     ~w(branch commit headCommit observedAt pullRequest repository) and
                     is_binary(landing["repository"]) and is_binary(landing["branch"]) and
                     is_binary(landing["commit"]) and is_binary(landing["headCommit"]) and
                     is_integer(landing["pullRequest"]) and is_integer(landing["observedAt"])
                 end)

        {resource, field} == {"decision requests", "options"} ->
          assert Enum.all?(value, fn option ->
                   Map.keys(option) == ["label"] and is_binary(option["label"])
                 end)

        {resource, field} == {"decision requests", "context"} ->
          assert_json_value(value)

        {resource, field} == {"sessions", "overrides"} ->
          assert Map.keys(value) |> Enum.sort() == ~w(guidanceExtra skillsAdd)
          assert Enum.all?(value["skillsAdd"], &is_binary/1)
          assert is_nil(value["guidanceExtra"]) or is_binary(value["guidanceExtra"])

        {resource, field} == {"sessions", "capabilities"} ->
          assert Map.keys(value) == ["setHarness"]

          capability = value["setHarness"]
          names = Enum.map(Tightbeam.Harness.all(), & &1.wire_name())

          case capability do
            %{"supported" => true, "options" => options} ->
              assert item["state"] == "active"
              assert Map.keys(capability) |> Enum.sort() == ~w(options supported)
              assert Enum.map(options, & &1["value"]) == names

              assert Enum.all?(options, fn option ->
                       Map.keys(option) |> Enum.sort() == ~w(enabled title value) and
                         option["title"] == option["value"] and
                         option["enabled"] == (option["value"] != item["harness"])
                     end)

              assert Enum.any?(options, & &1["enabled"])

            %{"supported" => false, "reason" => reason} ->
              assert Map.keys(capability) |> Enum.sort() == ~w(reason supported)

              assert reason ==
                       if(item["state"] == "active",
                         do: "no alternate harness is registered",
                         else: "session is not active"
                       )
          end

        true ->
          assert is_binary(value), "#{resource}.#{field} is not a string"
      end
    end
  end

  defp assert_json_value(value) when is_binary(value) or is_number(value) or is_boolean(value),
    do: :ok

  defp assert_json_value(nil), do: :ok
  defp assert_json_value(value) when is_list(value), do: Enum.each(value, &assert_json_value/1)

  defp assert_json_value(value) when is_map(value) do
    assert Enum.all?(value, fn {key, nested} ->
             is_binary(key) and assert_json_value(nested) == :ok
           end)

    :ok
  end

  defp assert_populated_contract("work items", item) do
    assert item["specRefSha256"] == String.duplicate("a", 64)
    assert item["isBug"] and item["createdContextKnown"]
    assert is_list(item["holders"])
    assert is_boolean(item["started"])
    assert is_map(item["attestCounts"])
    assert is_map(item["verdictCounts"])
    assert is_list(item["effectiveCommitRefs"])
    assert is_list(item["landings"])
    assert is_integer(item["createdInTurnSeq"])
    assert is_nil(item["createdBySession"])
    assert_opaque(item["title"])
    assert_opaque(item["failReason"])
  end

  defp assert_populated_contract("assignments", item) do
    assert item["holderRole"] == "coder:core-detail"
    assert item["holderFallback"]
    assert item["holderHarness"] == "claude"
    assert item["holderProvider"] == "anthropic"
    assert item["files"] == ["a-first.ex", "lib/tightbeam/wire/router.ex", "z-last.ex"]
    assert is_nil(item["outcome"])
    assert_opaque(item["subject"])
  end

  defp assert_populated_contract("wakes", item) do
    assert item["state"] == "fired"
    assert item["reresolve"] == "lineage"
    assert item["firedBy"] == "fallback"
    assert item["classElection"] == "sender"
    assert item["digest"] and item["summon"]
    # A row an older release marked for rumination reads as an ordinary wake.
    refute Map.has_key?(item, "rumination")
    assert_opaque(item["prompt"])
  end

  defp assert_populated_contract("turns", item) do
    assert item["roleFallback"] == "owner"
    assert item["status"] == "delivered"
    assert item["model"] == "fable"
    assert item["thinkingLevel"] == "medium"
    assert item["harness"] == "claude"
    assert is_nil(item["modelContext"])
    assert_opaque(item["prompt"])
    assert_opaque(item["error"])
  end

  defp assert_populated_contract("decision requests", item) do
    assert item["kind"] == "statute"
    assert item["status"] == "ruled"
    assert item["decision"] == "allow"
    assert item["options"] == [%{"label" => "deny \"雪\""}, %{"label" => "allow\nlater"}]
    assert item["context"]["z"]["snow"] == "雪"
    assert_opaque(item["question"])
    assert_opaque(item["rationale"])
  end

  defp assert_populated_contract("sessions", item) do
    assert item["adopted"]
    assert item["spawnedBy"] == item["sessionKey"]
    assert item["overrides"]["skillsAdd"] == ["zeta", "alpha", "snow-雪"]
    assert item["identityRevision"] == "rev-雪"
    assert_opaque(item["displayName"])
    assert_opaque(item["overrides"]["guidanceExtra"])
  end

  defp assert_populated_contract("devices", item) do
    assert item["platform"] == "linux-雪"
    assert item["model"] == "model-x"
    assert_opaque(item["claimedName"])
  end

  defp assert_populated_contract("artifacts", item) do
    assert item["contentSha256"] == String.duplicate("b", 64)
    assert item["recordedTurnEvidence"] == "session-concurrent"
    assert item["state"] == "archived"
    assert item["home"] == "/archive/雪"
    assert_opaque(item["description"])
  end

  defp assert_populated_contract("read markers", item), do: assert_opaque(item["marker"])

  defp assert_opaque(value) do
    assert value == "quote:\" snow:雪 newline:\n slash:\\end"
  end

  defp randomized_source(resource, row) do
    row =
      case resource do
        "sessions" ->
          update_in(row.overrides["skills_add"], &Enum.shuffle/1)

        "decision requests" ->
          Map.update!(row, "item", fn item ->
            Map.update!(item, :context, &shuffle_json_maps/1)
          end)

        _ ->
          row
      end

    row |> Map.to_list() |> Enum.shuffle() |> Map.new()
  end

  defp shuffle_json_maps(value) when is_map(value) do
    value
    |> Enum.map(fn {key, nested} -> {key, shuffle_json_maps(nested)} end)
    |> Enum.shuffle()
    |> Map.new()
  end

  defp shuffle_json_maps(value) when is_list(value), do: Enum.map(value, &shuffle_json_maps/1)
  defp shuffle_json_maps(value), do: value

  test "work item list and selected detail carry the same close reason", ctx do
    item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: nil,
        params: %{title: "Closed item readback"}
      })

    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.opts[:base_dir]})
    opts = Keyword.put(ctx.opts, :handlers, handlers)

    close = fn reason ->
      request =
        JSON.encode!(%{
          "verb" => "work-item-close",
          "asUser" => "carla",
          "params" => %{"workItemId" => item.id, "reason" => reason}
        })

      conn(:post, "/agent/dispatch", request)
      |> put_req_header("authorization", "Bearer #{ctx.opts[:cli_token]}")
      |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
      |> Router.call(Router.init(opts))
    end

    invalid = close.("failed")
    assert %{"error" => %{"code" => "invalid_close_reason"}} = JSON.decode!(invalid.resp_body)

    closed = close.("canceled")
    assert closed.status == 200, closed.resp_body

    assert %{"result" => %{"workItem" => %{"closeReason" => "canceled"}}} =
             JSON.decode!(closed.resp_body)

    detail = get(ctx, "/api/work-items/" <> item.id)
    assert detail.status == 200

    assert %{"item" => %{"state" => "closed", "closeReason" => "canceled"} = row} =
             JSON.decode!(detail.resp_body)

    list = get(ctx, "/api/work-items?state=closed")
    assert list.status == 200
    assert row in JSON.decode!(list.resp_body)["items"]
  end

  test "B2 collection shares detail bytes and binds pagination to filters and principal", ctx do
    for priority <- [2, 7] do
      assert %{id: _} =
               WorkItems.__handle__(ctx.db, "work-item-create", %{
                 verb: "work-item-create",
                 origin: "user:carla",
                 principal: {:user, "carla"},
                 session_key: nil,
                 params: %{title: "B2 priority #{priority}", priority: priority}
               })
    end

    all = get(ctx, "/api/work-items?state=open")
    assert all.status == 200
    assert %{"resource" => "work items", "items" => items} = JSON.decode!(all.resp_body)
    assert length(items) == 3
    assert Enum.sort(Enum.map(items, & &1["priority"])) == [2, 4, 7]

    assert Enum.map(items, &[&1["createdAt"], &1["id"]]) ==
             Enum.sort(Enum.map(items, &[&1["createdAt"], &1["id"]]))

    for item <- items do
      detail = get(ctx, "/api/work-items/" <> item["id"])
      assert detail.status == 200
      assert JSON.decode!(detail.resp_body)["item"] == item
    end

    latest = get(ctx, "/api/work-items?state=open&limit=1")
    assert latest.status == 200
    page = JSON.decode!(latest.resp_body)
    assert length(page["items"]) == 1
    assert page["page"]["hasMoreBefore"]
    cursor = page["page"]["oldestCursor"]
    prior = get(ctx, "/api/work-items?state=open&limit=2&before=" <> URI.encode_www_form(cursor))
    assert prior.status == 200
    assert JSON.decode!(prior.resp_body)["items"] ++ page["items"] == items
    additive = rewrite_cursor(cursor, &Map.put(&1, "futureMetadata", %{"producer" => 2}))
    newer_prior = get(ctx, "/api/work-items?state=open&limit=2&before=" <> additive)
    assert newer_prior.status == 200
    assert JSON.decode!(newer_prior.resp_body) == JSON.decode!(prior.resp_body)

    bad_version = rewrite_cursor(additive, &Map.put(&1, "version", "1"))
    invalid = get(ctx, "/api/work-items?state=open&before=" <> bad_version)
    assert invalid.status == 400
    assert JSON.decode!(invalid.resp_body)["error"]["code"] == "invalid_cursor"

    mismatch = get(ctx, "/api/work-items?state=closed&before=" <> URI.encode_www_form(cursor))
    assert mismatch.status == 400
    assert JSON.decode!(mismatch.resp_body)["error"]["code"] == "invalid_cursor"

    for suffix <- ["state=bogus", "isBug=bogus", "unknown=x", "limit=0"] do
      response = get(ctx, "/api/work-items?" <> suffix)
      assert response.status == 400
    end

    unauthorized = get(ctx, "/api/work-items?unknown=x", "bad-token")
    assert unauthorized.status == 401
    assert JSON.decode!(unauthorized.resp_body)["error"]["code"] == "auth_failed"
    empty = get(ctx, "/api/work-items?ownerUserId=absent-owner")
    assert empty.status == 200
    assert JSON.decode!(empty.resp_body)["items"] == []
  end

  test "scoped work item list and detail project an accepted extended commit reference", ctx do
    creator = ctx.admin_session.session_key
    item_id = ctx.work_item.id
    neighbour = projection_fixture_item(ctx, creator, 10, "carla")

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE work_items SET createdBySession=?, createdAt=? WHERE id=?",
               [
                 creator,
                 20,
                 item_id
               ]
             )

    reference = %{
      "repo" => "testhost:/tmp/projection-evidence",
      "commit" => String.duplicate("a", 40),
      "remote" => "https://example.invalid/projection/repo.git",
      "ref" => "refs/heads/main"
    }

    holder = ctx.assignment.holderKey

    assert %{attest: %{id: attest_id, commitRefs: [^reference]}} =
             Assignments.__handle__(ctx.db, "attest", %{
               verb: "attest",
               origin: "session:" <> holder,
               principal: {:session, holder},
               session_key: holder,
               params: %{
                 assignment_id: ctx.assignment.id,
                 kind: "progress",
                 note: "Recorded commit evidence",
                 commit_refs: [reference]
               }
             })

    query = "/api/work-items?asUser=carla&createdBySession=" <> URI.encode_www_form(creator)
    list = get(ctx, query <> "&limit=2&tail=true", "tbc_core_detail")
    detail = get(ctx, "/api/work-items/" <> item_id <> "?asUser=carla", "tbc_core_detail")
    assert list.status == 200
    assert detail.status == 200

    assert %{"items" => [first, item], "page" => page} = JSON.decode!(list.resp_body)
    assert first["id"] == neighbour
    assert Map.delete(item, "activeTurnSeqs") == JSON.decode!(detail.resp_body)["item"]
    assert item["effectiveCommitRefs"] == [Map.take(reference, ["repo", "commit"])]
    refute Map.has_key?(page, "partial")

    assert {:ok, [[stored]]} =
             DB.query(ctx.db, "SELECT commitRefs FROM attests WHERE id=?", [attest_id])

    assert JSON.decode!(stored) == [reference]
  end

  test "creator-scoped list reports only running turns attributed to its items", ctx do
    creator = ctx.admin_session.session_key
    owner = ctx.admin_device.user_id
    id = ctx.work_item.id
    other = projection_fixture_item(ctx, creator, 10, owner)

    query!(ctx.db, "UPDATE work_items SET createdBySession=? WHERE id=?", [creator, id])

    query!(
      ctx.db,
      "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,state,workItemId) VALUES (?,?,?,?,?,'open',?)",
      ["asg_other_activity", "Other work", creator, owner, 1, other]
    )

    path = "/api/work-items?createdBySession=" <> URI.encode_www_form(creator)

    active_turns = fn ->
      response = get(ctx, path)
      assert response.status == 200

      Map.new(
        JSON.decode!(response.resp_body)["items"],
        &{&1["id"], Map.fetch!(&1, "activeTurnSeqs")}
      )
    end

    assert active_turns.() == %{id => [], other => []}
    assert {:ok, running} = Ledger.claim_next(ctx.db, creator, "active-turn-fixture")
    assert running.seq == ctx.turn_seq
    assert active_turns.() == %{id => [running.seq], other => []}

    detail_path = "/api/work-items/" <> id <> "?activeTurnSeqs=true"
    {detail, trace} = traced_get(ctx, detail_path, ctx.token)
    assert detail.status == 200
    assert JSON.decode!(detail.resp_body)["item"]["activeTurnSeqs"] == [running.seq]

    assert Enum.count(trace, fn
             {:sql_query, sql, _} -> String.contains?(sql, "INDEXED BY turns_pending")
             _ -> false
           end) == 1

    assert {:sql_query, lookup_sql, lookup_params} =
             Enum.find(trace, fn
               {:sql_query, sql, _} -> String.contains?(sql, "FROM work_items AS wi")
               _ -> false
             end)

    assert {:ok, plan} = DB.query(ctx.db, "EXPLAIN QUERY PLAN " <> lookup_sql, lookup_params)

    assert Enum.any?(plan, fn [_, _, _, description] ->
             String.contains?(description, "SEARCH wi") and
               String.contains?(description, "(id=?)")
           end)

    for limit <- [1, 2] do
      {response, trace} = traced_get(ctx, path <> "&limit=#{limit}", ctx.token)
      assert response.status == 200

      assert [{:sql_query, sql, params}] =
               Enum.filter(trace, fn
                 {:sql_query, sql, _} -> String.contains?(sql, "INDEXED BY turns_pending")
                 _ -> false
               end)

      assert length(JSON.decode!(hd(params))) == limit
      assert {:ok, plan} = DB.query(ctx.db, "EXPLAIN QUERY PLAN " <> sql, params)

      assert Enum.any?(plan, fn [_, _, _, description] ->
               String.contains?(description, "SEARCH t USING INDEX turns_pending (status=?)")
             end)
    end

    # A job ref without a recorded assignment does not qualify.
    query!(ctx.db, "UPDATE turns SET assignmentId=NULL WHERE seq=?", [running.seq])
    assert active_turns.() == %{id => [], other => []}

    query!(ctx.db, "UPDATE turns SET assignmentId=? WHERE seq=?", [ctx.assignment.id, running.seq])

    query!(ctx.db, "UPDATE turns SET jobRef=? WHERE seq=?", [other, running.seq])
    assert active_turns.() == %{id => [], other => []}

    # The item subscription cannot receive turn events without this ref.
    query!(ctx.db, "UPDATE turns SET jobRef=NULL WHERE seq=?", [running.seq])
    assert active_turns.() == %{id => [], other => []}

    query!(ctx.db, "UPDATE turns SET jobRef=? WHERE seq=?", [id, running.seq])

    query!(
      ctx.db,
      "INSERT OR REPLACE INTO work_item_priorities(workItemId,priority) VALUES (?,4.5)",
      [id]
    )

    partial = get(ctx, path)
    assert partial.status == 200

    assert %{
             "items" => [%{"id" => ^other, "activeTurnSeqs" => []}],
             "page" => %{"partial" => true}
           } = JSON.decode!(partial.resp_body)

    query!(ctx.db, "DELETE FROM work_item_priorities WHERE workItemId=?", [id])

    query!(
      ctx.db,
      "INSERT OR REPLACE INTO work_item_priorities(workItemId,priority) VALUES (?,4.5)",
      [other]
    )

    assert %{
             "items" => [%{"id" => ^id, "activeTurnSeqs" => [seq]}],
             "page" => %{"partial" => true}
           } = JSON.decode!(get(ctx, path).resp_body)

    assert seq == running.seq
    query!(ctx.db, "DELETE FROM work_item_priorities WHERE workItemId=?", [other])

    detail = get(ctx, "/api/work-items/" <> id)
    assert detail.status == 200
    refute Map.has_key?(JSON.decode!(detail.resp_body)["item"], "activeTurnSeqs")
    legacy = get(ctx, "/api/work-items")
    assert legacy.status == 200
    refute Enum.any?(JSON.decode!(legacy.resp_body)["items"], &Map.has_key?(&1, "activeTurnSeqs"))

    assert %{attest: %{id: _}} =
             Assignments.__handle__(ctx.db, "attest", %{
               verb: "attest",
               origin: "session:" <> creator,
               principal: {:session, creator},
               session_key: creator,
               params: %{assignment_id: ctx.assignment.id, kind: "completion", note: "Done"}
             })

    assert {:ok, [["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?", [running.seq])

    assert active_turns.() == %{id => [], other => []}
    assert JSON.decode!(get(ctx, detail_path).resp_body)["item"]["activeTurnSeqs"] == []

    assert :ok =
             Ledger.finish(ctx.db, running.seq, "delivered", nil,
               owner_lease: running.owner_lease
             )

    assert active_turns.() == %{id => [], other => []}
  end

  test "creator-scoped list omits an overflowing active-turn set", ctx do
    creator = ctx.admin_session.session_key
    id = ctx.work_item.id
    query!(ctx.db, "UPDATE work_items SET createdBySession=? WHERE id=?", [creator, id])

    query!(
      ctx.db,
      """
      WITH RECURSIVE numbers(n) AS (
        SELECT 1
        UNION ALL SELECT n + 1 FROM numbers WHERE n < 33
      )
      INSERT INTO turns(sessionKey,messageId,origin,prompt,assignmentId,jobRef,status,createdAt)
      SELECT ?1, 'active-turn-overflow-' || n, 'process:test', 'fixture', ?2, ?3, 'running', n
      FROM numbers
      """,
      [creator, ctx.assignment.id, id]
    )

    path = "/api/work-items?createdBySession=" <> URI.encode_www_form(creator)
    {response, trace} = traced_get(ctx, path, ctx.token)
    assert response.status == 200
    assert %{"items" => [%{"id" => ^id} = row], "page" => page} = JSON.decode!(response.resp_body)
    refute Map.has_key?(row, "activeTurnSeqs")
    refute Map.has_key?(page, "partial")

    assert [{:sql_query, sql, params}] =
             Enum.filter(trace, fn
               {:sql_query, sql, _} -> String.contains?(sql, "INDEXED BY turns_pending")
               _ -> false
             end)

    assert {:ok, [[^id, first] | _] = candidates} = DB.query(ctx.db, sql, params)
    assert length(candidates) == 33

    query!(ctx.db, "UPDATE turns SET status='delivered' WHERE seq=?", [first])

    assert %{"items" => [%{"id" => ^id, "activeTurnSeqs" => retained}]} =
             JSON.decode!(get(ctx, path).resp_body)

    expected = candidates |> Enum.map(&List.last/1) |> Enum.sort() |> List.delete(first)
    assert retained == expected
    assert length(retained) == 32
  end

  test "creator-scoped list omits active-turn decoration after the running-row budget", ctx do
    creator = ctx.admin_session.session_key
    id = ctx.work_item.id
    query!(ctx.db, "UPDATE work_items SET createdBySession=? WHERE id=?", [creator, id])

    query!(
      ctx.db,
      """
      WITH RECURSIVE numbers(n) AS (
        SELECT 1
        UNION ALL SELECT n + 1 FROM numbers WHERE n < 4097
      )
      INSERT INTO turns(sessionKey,messageId,origin,prompt,status,createdAt)
      SELECT ?1, 'active-turn-budget-' || n, 'process:test', 'fixture', 'running', n
      FROM numbers
      """,
      [creator]
    )

    path = "/api/work-items?createdBySession=" <> URI.encode_www_form(creator)
    response = get(ctx, path)
    assert response.status == 200
    assert %{"items" => [%{"id" => ^id} = row], "page" => page} = JSON.decode!(response.resp_body)
    refute Map.has_key?(row, "activeTurnSeqs")
    refute Map.has_key?(page, "partial")

    query!(ctx.db, "DELETE FROM turns WHERE messageId='active-turn-budget-4097'", [])

    assert %{"items" => [%{"id" => ^id, "activeTurnSeqs" => []}]} =
             JSON.decode!(get(ctx, path).resp_body)
  end

  test "scoped work item pages advance across mixed, trailing and all unprojectable rows", ctx do
    reader = outsider_device(ctx)
    creator = ctx.admin_session.session_key
    oldest = projection_fixture_item(ctx, creator, 10, reader.user_id)
    bad_older = projection_fixture_item(ctx, creator, 20, reader.user_id)
    bad_newer = projection_fixture_item(ctx, creator, 30, reader.user_id)
    newest = projection_fixture_item(ctx, creator, 40, reader.user_id)
    _hidden = projection_fixture_item(ctx, creator, 25, "carla")
    _other_creator = projection_fixture_item(ctx, nil, 35, reader.user_id)

    # REAL values satisfy the storage range constraint but cannot encode as an
    # integer priority. This corruption is independent of commit metadata.
    for id <- [bad_older, bad_newer] do
      assert {:ok, _} = DB.query(ctx.db, "INSERT INTO work_item_priorities VALUES (?, 4.5)", [id])
    end

    query = "/api/work-items?createdBySession=" <> URI.encode_www_form(creator)

    read_page = fn suffix ->
      response = get(ctx, query <> suffix, reader.token)
      assert response.status == 200
      assert %{"items" => items, "page" => page} = JSON.decode!(response.resp_body)
      {Enum.map(items, & &1["id"]), page}
    end

    assert {[first, last], %{"partial" => true}} = read_page.("&limit=4&tail=true")
    assert [first, last] == [oldest, newest]

    assert {[old], %{"oldestCursor" => oldest_cursor}} = read_page.("&limit=1")
    assert old == newest

    assert {[rendered],
            %{
              "partial" => true,
              "oldestCursor" => mixed_cursor,
              "newestCursor" => mixed_newest,
              "hasMoreBefore" => true
            }} =
             read_page.("&limit=3&tail=true")

    assert rendered == newest
    assert mixed_cursor != oldest_cursor

    assert {[],
            %{
              "partial" => true,
              "oldestCursor" => bad_cursor,
              "newestCursor" => bad_newest,
              "hasMoreBefore" => true
            }} =
             read_page.("&limit=2&before=" <> URI.encode_www_form(oldest_cursor))

    assert is_binary(bad_newest)
    assert bad_newest != mixed_newest
    assert mixed_cursor == bad_cursor
    assert bad_cursor != oldest_cursor

    assert {[prior], prior_page} =
             read_page.("&limit=2&before=" <> URI.encode_www_form(bad_cursor))

    assert prior == oldest
    refute prior_page["hasMoreBefore"]
    refute Map.has_key?(prior_page, "partial")

    assert {[leading], %{"partial" => true, "newestCursor" => trailing_cursor}} =
             read_page.("&limit=3&tail=false")

    assert leading == oldest
    assert trailing_cursor == bad_newest

    assert {[following], following_page} =
             read_page.("&limit=2&after=" <> URI.encode_www_form(trailing_cursor))

    assert following == newest
    refute Map.has_key?(following_page, "partial")

    detail = get(ctx, "/api/work-items/" <> bad_older, reader.token)
    assert detail.status == 500
    assert JSON.decode!(detail.resp_body)["error"]["code"] == "projection_invalid"
  end

  test "creator-scoped work item subsets read only IDs filed by the named session in creation order",
       ctx do
    reader = outsider_device(ctx)
    creator = ctx.admin_session.session_key
    old = projection_fixture_item(ctx, creator, 10, reader.user_id)
    newest = projection_fixture_item(ctx, creator, 20, reader.user_id)
    _unselected = projection_fixture_item(ctx, creator, 30, reader.user_id)
    foreign_owned = projection_fixture_item(ctx, creator, 40, ctx.admin_device.user_id)
    wrong_creator = projection_fixture_item(ctx, nil, 50, reader.user_id)
    unknown = "wi_" <> Tightbeam.Id.uuid4()

    base =
      "/api/work-items?asUser=#{reader.user_id}&createdBySession=" <> URI.encode_www_form(creator)

    ids =
      Enum.map_join(
        [newest, unknown, foreign_owned, old, wrong_creator, newest],
        &("&ids=" <> &1)
      )

    {response, trace} = traced_get(ctx, base <> ids, "tbc_core_detail")

    assert response.status == 200
    assert %{"items" => items, "page" => page} = JSON.decode!(response.resp_body)
    assert Enum.map(items, & &1["id"]) == [old, newest, foreign_owned]

    assert page == %{
             "oldestCursor" => nil,
             "newestCursor" => nil,
             "hasMoreBefore" => false,
             "hasMoreAfter" => false
           }

    assert [{:sql_query, sql, params}] =
             Enum.filter(trace, fn
               {:sql_query, sql, _} -> String.contains?(sql, "json_each(?) AS selected_ids")
               _ -> false
             end)

    assert length(JSON.decode!(hd(params))) == 5
    assert {:ok, plan} = DB.query(ctx.db, "EXPLAIN QUERY PLAN " <> sql, params)

    assert Enum.any?(plan, fn [_, _, _, description] ->
             String.contains?(description, "SEARCH wi") and
               Regex.match?(~r/\(id=\?(?:\)| AND )/, description)
           end)

    query!(
      ctx.db,
      "INSERT OR REPLACE INTO work_item_priorities(workItemId,priority) VALUES (?,4.5)",
      [newest]
    )

    partial = get(ctx, base <> ids, "tbc_core_detail")
    assert partial.status == 200

    assert %{"items" => [%{"id" => ^old}, %{"id" => ^foreign_owned}], "page" => partial_page} =
             JSON.decode!(partial.resp_body)

    assert partial_page == Map.put(page, "partial", true)

    empty = get(ctx, base <> "&ids=" <> unknown, "tbc_core_detail")
    assert empty.status == 200
    assert JSON.decode!(empty.resp_body)["items"] == []

    accepted = get(ctx, base <> String.duplicate("&ids=" <> old, 50), "tbc_core_detail")
    assert accepted.status == 200
    assert %{"items" => [%{"id" => ^old}]} = JSON.decode!(accepted.resp_body)

    for path <- [
          "/api/work-items?ids=" <> old,
          base <> "&ids=",
          base <> "&ids=" <> old <> "&createdBySession=" <> URI.encode_www_form(creator),
          base <> "&ids=" <> old <> "&before=cursor",
          base <> "&ids=" <> old <> "&after=cursor",
          base <> "&ids=" <> old <> "&tail=true",
          base <> "&ids=" <> old <> "&limit=50",
          base <> String.duplicate("&ids=" <> old, 51)
        ] do
      response = get(ctx, path, "tbc_core_detail")
      assert response.status == 400
      assert JSON.decode!(response.resp_body)["error"]["code"] == "invalid_filter"
    end
  end

  defp projection_fixture_item(ctx, creator, created_at, owner) do
    id = "wi_" <> Tightbeam.Id.uuid4()

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO work_items(id,title,ownerUserId,createdBySession,createdAt) VALUES (?,?,?,?,?)",
               [id, "Projection fixture", owner, creator, created_at]
             )

    id
  end

  test "work item reads with a recorded landing succeed on detail, list page and change notice",
       ctx do
    commit = String.duplicate("a", 40)
    head = String.duplicate("b", 40)

    neighbour =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: nil,
        params: %{title: "Landing neighbour"}
      })

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO attests (id, assignmentId, kind, bySession, commitRefs, ts) VALUES (?1, ?2, 'completion', ?3, ?4, ?5)",
               [
                 "att_landing_projection",
                 ctx.assignment.id,
                 ctx.assignment.holderKey,
                 JSON.encode!([%{"repo" => "Example/Repo", "commit" => commit}]),
                 1
               ]
             )

    hub = Hub

    :ok =
      Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    input = %{
      kind: "landing.observed-merge",
      scope: "Example/Repo#12",
      origin: "process:landing-watch",
      payload: %{"branch" => "main", "commit" => commit, "headCommit" => head},
      idempotency_key: "landing-record:Example/Repo#12:merged:#{commit}"
    }

    call = %{
      verb: "condition",
      principal: {:user, "carla"},
      rest_principal: %{kind: "user", id: "carla", is_admin: false},
      params: %{kind: input.kind, scope: input.scope},
      firehose_in_txn: true,
      firehose_hub: hub
    }

    assert {%{kind: "landing.observed-merge"}, true} =
             Tightbeam.ConditionFacts.file_idempotent_with_effect(
               ctx.db,
               :landing_projection_scheduler,
               input,
               call
             )

    detail = get(ctx, "/api/work-items/" <> ctx.work_item.id)
    assert detail.status == 200
    item = JSON.decode!(detail.resp_body)["item"]

    assert [
             %{
               "repository" => "Example/Repo",
               "branch" => "main",
               "commit" => ^commit,
               "headCommit" => ^head,
               "pullRequest" => 12,
               "observedAt" => observed_at
             }
           ] = item["landings"]

    assert is_integer(observed_at)

    list = get(ctx, "/api/work-items?state=open")
    assert list.status == 200
    items = JSON.decode!(list.resp_body)["items"]
    assert item in items
    assert %{"landings" => []} = Enum.find(items, &(&1["id"] == neighbour.id))

    notices =
      for _ <- 1..20, reduce: [] do
        acc ->
          receive do
            {:firehose, notice} -> [notice | acc]
            other -> [other | acc]
          after
            50 -> acc
          end
      end

    assert Enum.any?(notices, fn notice ->
             inspect(notice) =~ "work_item.updated" and inspect(notice) =~ "Example/Repo"
           end)

    # Simulate the same record written by a newer producer. Its added metadata
    # remains stored, while the existing list and detail emit the same fields.
    additive = Map.put(input.payload, "futureMetadata", %{"producer" => 2})

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE condition_facts SET payload=? WHERE kind=? AND scope=?", [
               JSON.encode!(additive),
               input.kind,
               input.scope
             ])

    newer_list = get(ctx, "/api/work-items?state=open")
    newer_detail = get(ctx, "/api/work-items/" <> ctx.work_item.id)
    assert newer_list.status == 200
    assert newer_detail.status == 200
    assert JSON.decode!(newer_list.resp_body) == JSON.decode!(list.resp_body)
    assert JSON.decode!(newer_detail.resp_body) == JSON.decode!(detail.resp_body)

    # Match via the merge commit but reject an invalid consumed head commit.
    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE condition_facts SET payload=? WHERE kind=? AND scope=?", [
               JSON.encode!(Map.put(additive, "headCommit", "invalid")),
               input.kind,
               input.scope
             ])

    invalid = get(ctx, "/api/work-items/" <> ctx.work_item.id)
    assert invalid.status == 500
    assert JSON.decode!(invalid.resp_body)["error"]["code"] == "projection_invalid"
  end

  test "REST attest pages and notices keep their wire shape with additive stored commit refs",
       ctx do
    attest_id = "att_additive_refs"
    core = %{"repo" => "Example/Repo", "commit" => String.duplicate("a", 40)}

    enriched =
      Map.merge(core, %{
        "remote" => "https://example.invalid/repo.git",
        "ref" => "refs/heads/main",
        "futureMetadata" => %{"producer" => 2}
      })

    query!(
      ctx.db,
      "INSERT INTO attests(id,assignmentId,kind,bySession,commitRefs,ts) VALUES (?,?,'progress',?,?,?)",
      [attest_id, ctx.assignment.id, ctx.assignment.holderKey, JSON.encode!([core]), 1]
    )

    path = "/api/attests/" <> attest_id
    list_path = "/api/attests?assignmentId=" <> ctx.assignment.id
    old_detail = get(ctx, path)
    old_list = get(ctx, list_path)
    assert old_detail.status == 200
    assert old_list.status == 200
    item = JSON.decode!(old_detail.resp_body)["item"]
    assert item["commitRefs"] == [core]

    query!(ctx.db, "UPDATE attests SET commitRefs=? WHERE id=?", [
      JSON.encode!([enriched]),
      attest_id
    ])

    new_detail = get(ctx, path)
    new_list = get(ctx, list_path)
    assert new_detail.status == 200
    assert new_list.status == 200
    assert new_detail.resp_body == old_detail.resp_body
    assert new_list.resp_body == old_list.resp_body

    row = StateResources.query_attest(ctx.db, attest_id)
    assert row.commit_refs == [enriched]
    notice = Publisher.committed_notice("attest.filed", row, %{})
    assert JSON.decode!(Publisher.encode_wire_notice(notice, %{}))["payload"] == item

    invalid = Map.put(enriched, "commit", 42)

    query!(ctx.db, "UPDATE attests SET commitRefs=? WHERE id=?", [
      JSON.encode!([invalid]),
      attest_id
    ])

    refused = get(ctx, path)
    assert refused.status == 500
    assert JSON.decode!(refused.resp_body)["error"]["code"] == "projection_invalid"

    {refused_list, log} = ExUnit.CaptureLog.with_log(fn -> get(ctx, list_path) end)
    assert refused_list.status == 500
    assert JSON.decode!(refused_list.resp_body)["error"]["code"] == "projection_invalid"
    assert log =~ ~s(state projection failed phase=attests_collection resource="attests")
  end

  test "B2 missing priority sidecar preserves configured and fallback defaults across reads and notices",
       ctx do
    for {configured_default, expected_priority} <- [{"7", 7}, {"0", 0}, {nil, 4}] do
      created =
        WorkItems.__handle__(ctx.db, "work-item-create", %{
          verb: "work-item-create",
          origin: "user:carla",
          principal: {:user, "carla"},
          session_key: nil,
          params: %{title: "B2 sidecar fallback #{inspect(configured_default)}", priority: 8}
        })

      assert created.priority === 8

      case configured_default do
        nil ->
          assert {:ok, _rows} =
                   DB.query(ctx.db, "DELETE FROM org_settings WHERE key='default-priority'")

        value ->
          assert {:ok, _rows} =
                   DB.query(
                     ctx.db,
                     "INSERT OR REPLACE INTO org_settings (key, value, updatedAt) VALUES ('default-priority', ?1, ?2)",
                     [value, System.system_time(:millisecond)]
                   )
      end

      assert {:ok, [[8]]} =
               DB.query(ctx.db, "SELECT priority FROM work_item_priorities WHERE workItemId=?1", [
                 created.id
               ])

      assert {:ok, _rows} =
               DB.query(ctx.db, "DELETE FROM work_item_priorities WHERE workItemId=?1", [
                 created.id
               ])

      assert {:ok, []} =
               DB.query(ctx.db, "SELECT priority FROM work_item_priorities WHERE workItemId=?1", [
                 created.id
               ])

      call = %{
        verb: "work-item-update",
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: nil,
        params: %{work_item_id: created.id, title: created.title <> " updated"}
      }

      updated = WorkItems.__handle__(ctx.db, "work-item-update", call)
      assert updated.priority === expected_priority

      assert {:ok, []} =
               DB.query(ctx.db, "SELECT priority FROM work_item_priorities WHERE workItemId=?1", [
                 created.id
               ])

      collection = get(ctx, "/api/work-items?state=open")
      assert collection.status == 200
      assert %{"resource" => "work items", "items" => items} = JSON.decode!(collection.resp_body)

      assert %{"id" => id, "priority" => ^expected_priority} =
               item = Enum.find(items, &(&1["id"] == created.id))

      detail = get(ctx, "/api/work-items/" <> id)
      assert detail.status == 200
      assert JSON.decode!(detail.resp_body)["item"] == item

      notice = Publisher.state_notice(ctx.db, call, updated)
      assert notice["class"] == "work_item.updated"
      assert notice["payload"] == item
      assert notice["payload"]["priority"] === expected_priority
    end
  end

  @tag rest_r7_boundary: true
  test "B2 collection returns not-found for a valid cursor bound to another principal", ctx do
    outsider = outsider_device(ctx)
    path = "/api/work-items?limit=1"
    page = get(ctx, path)
    assert page.status == 200
    cursor = JSON.decode!(page.resp_body)["page"]["oldestCursor"]
    assert is_binary(cursor)
    before = URI.encode_www_form(cursor)

    own = get(ctx, "/api/work-items?before=" <> before)
    assert own.status == 200

    other = get(ctx, path, outsider.token)
    assert other.status == 200
    assert JSON.decode!(other.resp_body)["items"] == []
    cross = get(ctx, "/api/work-items?before=" <> before, outsider.token)
    assert_error(cross, 404, "work items", "not_found")

    session_page = get(ctx, path, ctx.admin_session.cli_token)
    assert session_page.status == 200

    assert Enum.map(JSON.decode!(session_page.resp_body)["items"], & &1["id"]) == [
             ctx.work_item.id
           ]

    cross_session = get(ctx, "/api/work-items?before=" <> before, ctx.admin_session.cli_token)
    assert cross_session.status == 200
    assert JSON.decode!(cross_session.resp_body)["items"] == []

    org_page = get(ctx, path, "tbc_core_detail")
    assert org_page.status == 200
    assert JSON.decode!(org_page.resp_body)["items"] == JSON.decode!(page.resp_body)["items"]

    org_as_user_page = get(ctx, path <> "&asUser=carla", "tbc_core_detail")
    assert org_as_user_page.status == 200

    assert JSON.decode!(org_as_user_page.resp_body)["items"] ==
             JSON.decode!(page.resp_body)["items"]

    session_as_user = get(ctx, path <> "&asUser=carla", ctx.admin_session.cli_token)
    assert session_as_user.status == 200

    assert JSON.decode!(session_as_user.resp_body)["items"] ==
             JSON.decode!(page.resp_body)["items"]

    different_selector = get(ctx, path <> "&asUser=mallory", ctx.admin_session.cli_token)
    assert different_selector.status == 200

    assert JSON.decode!(different_selector.resp_body)["items"] ==
             JSON.decode!(session_as_user.resp_body)["items"]

    for {suffix, token, status, code} <- [
          {"?unknown=x", "bad-token", 401, "auth_failed"},
          {"?asUser=carla", ctx.token, 400, "invalid_as_user"},
          {"?asUser=carla&asUser=carla", "tbc_core_detail", 400, "invalid_as_user"},
          {"?asUser=carla%zz", ctx.token, 400, "malformed_query"}
        ] do
      response = get(ctx, "/api/work-items" <> suffix, token)
      message = if code == "identity_not_yours", do: "this session belongs to carla", else: nil
      assert_error(response, status, "work items", code, message)
    end
  end

  for terminal <- ["delivered", "failed", "failed_unknown", "canceled"] do
    @carrier_terminal terminal
    test "wake HTTP projection exposes #{@carrier_terminal} without changing admission state",
         ctx do
      path = "/api/wakes/#{ctx.wake.wake_id}"
      response = get(ctx, path)
      assert response.status == 200
      initial = JSON.decode!(response.resp_body)["item"]
      assert initial["state"] == "pending"
      assert initial["deliveryStatus"] == nil

      # Finish the setup's earlier real FIFO turn; do not force a later claim.
      assert {:ok, earlier} =
               Ledger.claim_next(ctx.db, ctx.admin_session.session_key, "projection")

      assert earlier.seq == ctx.turn_seq

      assert :ok =
               Ledger.finish(ctx.db, earlier.seq, "delivered", nil,
                 owner_lease: earlier.owner_lease
               )

      assert {:ok, {:appended, _, _, _}} =
               DB.transaction(ctx.db, fn txn ->
                 Tightbeam.Gateway.deliver_prompt_in_txn(
                   txn,
                   ctx.wake.session_key,
                   ctx.wake.origin,
                   ctx.wake.prompt,
                   wake_id: ctx.wake.wake_id,
                   fire_wake_in_txn: true
                 )
               end)

      queued = JSON.decode!(get(ctx, path).resp_body)["item"]
      assert queued["state"] == "fired"
      assert queued["deliveryStatus"] == "queued"
      assert {:ok, carrier} = Ledger.claim_next(ctx.db, ctx.wake.session_key, "projection")
      assert JSON.decode!(get(ctx, path).resp_body)["item"]["deliveryStatus"] == "running"

      assert :ok =
               Ledger.finish(ctx.db, carrier.seq, @carrier_terminal, "private terminal detail",
                 owner_lease: carrier.owner_lease
               )

      terminal_response = get(ctx, path)
      assert terminal_response.status == 200
      item = JSON.decode!(terminal_response.resp_body)["item"]
      assert item["state"] == "fired"
      assert item["deliveryStatus"] == @carrier_terminal
      assert item["rowVersion"] >= queued["rowVersion"]
      refute terminal_response.resp_body =~ "private terminal detail"
      assert Enum.sort(Map.keys(item)) == Enum.sort(@r7_fields["wakes"])

      encoded_session_key = URI.encode(ctx.wake.session_key, &URI.char_unreserved?/1)

      session_wakes_response =
        get(
          ctx,
          "/api/sessions/#{encoded_session_key}/wakes?sessionKey=#{encoded_session_key}&limit=500"
        )

      assert session_wakes_response.status == 200

      session_wake =
        session_wakes_response.resp_body
        |> JSON.decode!()
        |> Map.fetch!("items")
        |> Enum.find(&(&1["wakeId"] == ctx.wake.wake_id))

      assert session_wake["prompt"] == ctx.wake.prompt
      assert session_wake["deliveryStatus"] == @carrier_terminal
      assert session_wake["rowVersion"] == item["rowVersion"]

      call = %{verb: "wake", origin: "user:carla", principal: {:user, "carla"}, params: %{}}
      notice = Publisher.state_notice(ctx.db, call, ctx.wake)
      assert notice["payload"]["deliveryStatus"] == @carrier_terminal
      assert notice["payload"]["rowVersion"] == item["rowVersion"]

      # Wrong principal still gets absence, not even the carrier's status.
      assert StateResources.query_wake(ctx.db, %{
               key: ctx.wake.wake_id,
               principal: %{kind: "session", id: "unrelated", is_admin: false}
             }) == nil

      assert Tightbeam.Wakes.get(ctx.db, ctx.wake.wake_id).state == "fired"
    end
  end

  test "stage-one record events share tied history, exact notice ids, and commit frames", ctx do
    holder = ctx.admin_session

    opener =
      Org.create(ctx.db, %{
        session_key: "record-event-test-opener",
        display_name: "Record event opener",
        kind: "custom",
        owner_user_id: ctx.admin_device.user_id,
        origin: "user:#{ctx.admin_device.user_id}",
        archetype: "default",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable"),
        host: "testhost"
      })

    {:ok, [[activation_value]]} =
      DB.query(
        ctx.db,
        "SELECT value FROM org_settings WHERE key='record-event-feed-activation:work_item.filed'"
      )

    activation_at = String.to_integer(activation_value)
    before_cutoff_id = "before-record-event-activation"

    {:ok, []} =
      DB.query(
        ctx.db,
        """
        INSERT INTO work_items (id, title, ownerUserId, state, createdBySession, createdAt)
        VALUES (?1, 'Before record-event activation', ?2, 'open', ?3, ?4)
        """,
        [before_cutoff_id, ctx.admin_device.user_id, holder.session_key, activation_at - 1]
      )

    :ok =
      Hub.register(Hub, self(), %{
        mode: :all,
        db: ctx.db,
        user_id: ctx.admin_device.user_id,
        is_admin: true
      })

    work_item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        verb: "work-item-create",
        origin: "agent:#{holder.session_key}",
        principal: {:session, holder.session_key},
        session_key: holder.session_key,
        params: %{title: "Record event work item"}
      })

    assert_receive {:firehose_notice,
                    %{
                      "class" => "session_record_event.created",
                      "resource" => "record events",
                      "op" => "append",
                      "occurredAt" => work_item_at,
                      "refs" => %{"sessionKey" => holder_key},
                      "payload" => live_work_item_event
                    }}

    assert holder_key == holder.session_key
    assert live_work_item_event["eventId"] == "work_item.filed:" <> work_item.id
    assert live_work_item_event["at"] == work_item_at
    assert live_work_item_event["tiedAs"] == ["creator"]
    assert live_work_item_event["actorSessionKey"] == holder.session_key
    assert live_work_item_event["cause"] == nil
    assert live_work_item_event["noticeMessageIds"] == []

    assert live_work_item_event["record"] == %{
             "type" => "work-item",
             "id" => work_item.id,
             "workItemId" => work_item.id,
             "detail" => "/api/work-items/#{work_item.id}"
           }

    assignment =
      Assignments.__handle__(ctx.db, "assign", %{
        verb: "assign",
        origin: "agent:#{opener.session_key}",
        principal: {:session, opener.session_key},
        session_key: holder.session_key,
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 60_000,
        params: %{
          subject: "Record event assignment",
          idempotency_key: nil,
          reviews_assignment_id: nil,
          work_item_id: work_item.id,
          files: []
        }
      })

    assignment_live_frames =
      for _ <- 1..2 do
        assert_receive {:firehose_notice, %{"class" => "session_record_event.created"} = notice},
                       1_000

        notice
      end

    assert Enum.map(assignment_live_frames, &get_in(&1, ["refs", "sessionKey"])) |> Enum.sort() ==
             Enum.sort([holder.session_key, opener.session_key])

    event_id = "assignment.opened:" <> assignment.id

    holder_history_response =
      get(ctx, "/api/sessions/#{holder.session_key}/record-events")

    assert holder_history_response.status == 200
    holder_history = JSON.decode!(holder_history_response.resp_body)
    assert holder_history["schemaVersion"] == 1
    assert holder_history["resource"] == "record events"

    holder_work_item_event =
      Enum.find(holder_history["items"], &(&1["eventId"] == "work_item.filed:" <> work_item.id))

    holder_assignment_event = Enum.find(holder_history["items"], &(&1["eventId"] == event_id))

    assert holder_work_item_event == live_work_item_event
    assert holder_assignment_event["actorSessionKey"] == opener.session_key
    assert holder_assignment_event["tiedAs"] == ["holder"]
    assert holder_assignment_event["cause"] == nil

    assert holder_assignment_event["record"] == %{
             "type" => "assignment",
             "id" => assignment.id,
             "workItemId" => work_item.id,
             "detail" => "/api/assignments/#{assignment.id}"
           }

    opener_history =
      get(ctx, "/api/sessions/#{opener.session_key}/record-events")
      |> then(&JSON.decode!(&1.resp_body))

    refute Enum.any?(
             opener_history["items"],
             &(&1["eventId"] == "work_item.filed:" <> work_item.id)
           )

    opener_assignment_event = Enum.find(opener_history["items"], &(&1["eventId"] == event_id))
    assert opener_assignment_event["tiedAs"] == ["opener"]
    assert opener_assignment_event["noticeMessageIds"] == []

    holder_assignment_frame =
      Enum.find(
        assignment_live_frames,
        &(get_in(&1, ["refs", "sessionKey"]) == holder.session_key)
      )

    opener_assignment_frame =
      Enum.find(
        assignment_live_frames,
        &(get_in(&1, ["refs", "sessionKey"]) == opener.session_key)
      )

    assert holder_assignment_frame["payload"] == holder_assignment_event
    assert opener_assignment_frame["payload"] == opener_assignment_event

    {:ok, [[marker_id]]} =
      DB.query(
        ctx.db,
        """
        SELECT m.id
        FROM messages AS m
        WHERE m.sessionKey = ?1
          AND EXISTS (
            SELECT 1 FROM json_each(COALESCE(m.recordEventIds, '[]'))
            WHERE value = ?2
          )
        """,
        [holder.session_key, event_id]
      )

    assert holder_assignment_event["noticeMessageIds"] == [marker_id]

    assert_receive {:firehose_notice,
                    %{
                      "class" => "message.created",
                      "payload" => %{"id" => ^marker_id, "recordEventIds" => [^event_id]}
                    }}

    marker_history =
      get(ctx, "/api/sessions/#{holder.session_key}/messages?limit=500&tail=true")
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.find(marker_history["items"], &(&1["id"] == marker_id))["recordEventIds"] ==
             [event_id]

    {:appended, ordinary_notice} =
      Projection.append_substrate(
        ctx.db,
        holder.session_key,
        "This ordinary notice mentions #{event_id}."
      )

    ordinary_history =
      get(ctx, "/api/sessions/#{holder.session_key}/messages?limit=500&tail=true")
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.find(ordinary_history["items"], &(&1["id"] == ordinary_notice.id))[
             "recordEventIds"
           ] ==
             []

    refreshed_holder_events =
      get(ctx, "/api/sessions/#{holder.session_key}/record-events")
      |> then(&JSON.decode!(&1.resp_body))
      |> Map.fetch!("items")

    assert Enum.find(refreshed_holder_events, &(&1["eventId"] == event_id))["noticeMessageIds"] ==
             [marker_id]

    assert holder_history["items"] ==
             Enum.sort_by(holder_history["items"], &{&1["at"], &1["eventId"]})

    latest_page =
      get(ctx, "/api/sessions/#{holder.session_key}/record-events?limit=1")
      |> then(&JSON.decode!(&1.resp_body))

    assert latest_page["items"] == [List.last(holder_history["items"])]
    assert latest_page["page"]["hasMoreBefore"]

    older_page =
      get(
        ctx,
        "/api/sessions/#{holder.session_key}/record-events?limit=1&before=" <>
          latest_page["page"]["oldestCursor"]
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert older_page["items"] == [Enum.at(holder_history["items"], -2)]

    refute Enum.any?(
             holder_history["items"],
             &(&1["eventId"] == "work_item.filed:" <> before_cutoff_id)
           )

    same_party_assignment =
      Assignments.__handle__(ctx.db, "assign", %{
        verb: "assign",
        origin: "agent:#{holder.session_key}",
        principal: {:session, holder.session_key},
        session_key: holder.session_key,
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 60_000,
        params: %{
          subject: "Record event same-party assignment",
          idempotency_key: nil,
          reviews_assignment_id: nil,
          work_item_id: work_item.id,
          files: []
        }
      })

    same_party_event_id = "assignment.opened:" <> same_party_assignment.id

    assert_receive {:firehose_notice,
                    %{
                      "class" => "session_record_event.created",
                      "refs" => %{"sessionKey" => holder_key},
                      "payload" =>
                        %{"eventId" => ^same_party_event_id, "tiedAs" => ["holder", "opener"]} =
                          same_party_event
                    }}

    assert holder_key == holder.session_key

    refute_receive {:firehose_notice,
                    %{
                      "class" => "session_record_event.created",
                      "payload" => %{"eventId" => ^same_party_event_id}
                    }},
                   50

    updated_holder_history =
      get(ctx, "/api/sessions/#{holder.session_key}/record-events")
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.find(updated_holder_history["items"], &(&1["eventId"] == same_party_event_id)) ==
             same_party_event
  end

  test "record-event activation migration is idempotent and uses only existing tables", ctx do
    {:ok, [[table_count_before]]} =
      DB.query(
        ctx.db,
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
      )

    {:ok, activation_before} =
      DB.query(
        ctx.db,
        "SELECT key, value, updatedAt FROM org_settings WHERE key LIKE 'record-event-feed-activation:%' ORDER BY key"
      )

    assert length(activation_before) == 2
    assert :ok = Tightbeam.RecordEvents.ensure_schema(ctx.db)

    {:ok, [[table_count_after]]} =
      DB.query(
        ctx.db,
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
      )

    {:ok, activation_after} =
      DB.query(
        ctx.db,
        "SELECT key, value, updatedAt FROM org_settings WHERE key LIKE 'record-event-feed-activation:%' ORDER BY key"
      )

    assert table_count_after == table_count_before
    assert activation_after == activation_before

    for table <- ["messages", "wakes"] do
      {:ok, columns} = DB.query(ctx.db, "PRAGMA table_info(#{table})")
      assert Enum.any?(columns, fn [_cid, name | _rest] -> name == "recordEventIds" end)
    end
  end

  defp rewrite_cursor(cursor, edit) do
    cursor
    |> Base.url_decode64!(padding: false)
    |> JSON.decode!()
    |> edit.()
    |> JSON.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp get(ctx, path, bearer \\ nil, headers \\ []) do
    Enum.reduce(headers, conn(:get, path), fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
    |> put_req_header("authorization", "Bearer #{bearer || ctx.token}")
    |> Router.call(Router.init(ctx.opts))
  end

  defp get_without_authorization(ctx, path, headers \\ []) do
    Enum.reduce(headers, conn(:get, path), fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
    |> Router.call(Router.init(ctx.opts))
  end

  defp traced_get(ctx, path, bearer) do
    flush_core_detail_trace()
    traced = %{ctx | opts: Keyword.put(ctx.opts, :core_detail_trace, self())}
    response = get(traced, path, bearer)
    {response, drain_core_detail_trace([])}
  end

  defp drain_core_detail_trace(events) do
    receive do
      {:core_detail_trace, event} -> drain_core_detail_trace([event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  defp flush_core_detail_trace do
    _events = drain_core_detail_trace([])
    :ok
  end

  defp fixed_selection_trace(events) do
    Enum.flat_map(events, fn
      {:shared_lookup, resource, query} ->
        [{:shared_lookup, resource, query}]

      {:sql_query, sql, params} ->
        [{:sql_query, normalize_sql(sql), length(params)}]

      {:au4_visibility, resource} ->
        [{:au4_visibility, resource}]

      _ ->
        []
    end)
  end

  defp assert_trace(events, row, outcome) do
    assert Enum.count(events, &match?({:shared_lookup, _, _}, &1)) == 1
    assert Enum.count(events, &match?({:au4_visibility, _}, &1)) == 1
    assert Enum.any?(events, &match?({:sql_query, _, _}, &1)), inspect(events)
    assert {:shared_lookup, row.resource, query_name(row.resource)} in events
    assert {:au4_visibility, row.resource} in events
    assert_primary_selection(events, row.resource)

    case outcome do
      :success ->
        assert Enum.count(events, &match?({:serializer, _, _}, &1)) == 1
        assert Enum.count(events, &match?({:ordered_item_encoder, _}, &1)) == 1
        assert Enum.count(events, &match?({:envelope, _}, &1)) == 1

      :denied ->
        refute Enum.any?(events, &match?({:serializer, _, _}, &1))
        refute Enum.any?(events, &match?({:ordered_item_encoder, _}, &1))
        refute Enum.any?(events, &match?({:envelope, _}, &1))
    end
  end

  defp assert_primary_selection(events, resource) do
    marker = primary_selection_marker(resource)

    assert Enum.count(events, fn
             {:sql_query, sql, _params} -> String.contains?(normalize_sql(sql), marker)
             _ -> false
           end) == 1,
           inspect(events)
  end

  defp primary_selection_marker("work items"), do: "FROM work_items AS wi"
  defp primary_selection_marker("assignments"), do: "FROM assignments AS a"
  defp primary_selection_marker("wakes"), do: "FROM wakes"
  defp primary_selection_marker("turns"), do: "FROM turns AS t"
  defp primary_selection_marker("decision requests"), do: "FROM decision_requests"
  defp primary_selection_marker("sessions"), do: "FROM sessions"
  defp primary_selection_marker("devices"), do: "FROM devices d"
  defp primary_selection_marker("artifacts"), do: "FROM artifacts"
  defp primary_selection_marker("read markers"), do: "FROM read_markers"

  defp normalize_sql(sql), do: sql |> String.split() |> Enum.join(" ")

  defp operation_trace(events, resource) do
    for {:operation, ^resource, operation} <- events, do: operation
  end

  defp query_name("work items"), do: :query_work_item
  defp query_name("assignments"), do: :query_assignment
  defp query_name("wakes"), do: :query_wake
  defp query_name("turns"), do: :query_turn_by_seq
  defp query_name("decision requests"), do: :query_decision_request
  defp query_name("sessions"), do: :query_session
  defp query_name("devices"), do: :query_device
  defp query_name("artifacts"), do: :query_artifact
  defp query_name("read markers"), do: :query_read_marker

  defp query_case(ctx, %{resource: "work items", row: %{id: id}}, principal) do
    StateResources.query_work_item(ctx.db, id, %{
      principal: principal_tuple(principal),
      rest_principal: principal,
      params: %{}
    })
  end

  defp query_case(ctx, %{resource: "assignments", row: %{id: id}}, principal) do
    StateResources.query_assignment(ctx.db, id, %{
      principal: principal_tuple(principal),
      rest_principal: principal,
      params: %{}
    })
  end

  defp query_case(ctx, %{resource: "read markers", row: row}, principal) do
    StateResources.query_read_marker(ctx.db, %{key: row.scope_key, principal: principal}, %{})
  end

  defp query_case(ctx, row, principal) do
    apply(StateResources, query_name(row.resource), [
      ctx.db,
      %{key: route_key(row), principal: principal}
    ])
  end

  defp principal_tuple(%{kind: "user", id: id}), do: {:user, id}
  defp principal_tuple(%{kind: "session", id: id}), do: {:session, id}

  defp route_key(%{resource: "wakes", row: row}), do: row.wake_id
  defp route_key(%{resource: "turns", row: row}), do: row.seq
  defp route_key(%{resource: "decision requests", row: %{"item" => item}}), do: item.id
  defp route_key(%{resource: "sessions", row: row}), do: row.session_key
  defp route_key(%{resource: "devices", row: row}), do: row.device_id || row["deviceId"]
  defp route_key(%{resource: "artifacts", row: row}), do: row.artifact_id

  defp unknown_path(%{resource: "turns"}), do: "/api/turns/9223372036854775807"

  defp unknown_path(%{path: path}) do
    path |> String.split("/") |> List.replace_at(-1, "__missing__") |> Enum.join("/")
  end

  defp string_key_variants(%{path: path}) do
    key = path |> String.split("/") |> List.last()
    prefix = String.replace_suffix(path, key, "")
    truncated = String.slice(key, 0, max(String.length(key) - 1, 1))

    changed_case =
      if String.upcase(key) == key, do: String.downcase(key), else: String.upcase(key)

    [truncated, changed_case, " #{key}", "#{key} ", "#{key}é", "#{key}é", "#{key}-other"]
    |> Enum.uniq()
    |> Enum.map(&(prefix <> URI.encode(&1)))
  end

  defp outsider_device(ctx) do
    Devices.add_user(ctx.db, "outsider", false)

    {:pending, _device} =
      Devices.pair(ctx.db, %{
        device_id: "outsider-device",
        claimed_name: "Outsider",
        platform: nil,
        model: nil
      })

    Devices.approve(ctx.db, "outsider-device", "outsider")
  end

  defp cli_dispatch(ctx) do
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.opts[:base_dir]})
    router = Router.init(Keyword.put(ctx.opts, :handlers, handlers))

    fn token, request ->
      response =
        conn(:post, "/agent/dispatch", JSON.encode!(request))
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header(
          "x-tightbeam-cli-version",
          Tightbeam.CliCompatibility.required_version()
        )
        |> Router.call(router)

      assert response.status == 200, response.resp_body
      JSON.decode!(response.resp_body)["result"]
    end
  end

  defp decision_kind_rows(ctx) do
    admin = %{kind: "user", id: "admin", is_admin: true}
    owner = %{kind: "user", id: "carla", is_admin: false}
    session = %{kind: "session", id: ctx.admin_session.session_key, is_admin: false}
    denied = %{kind: "user", id: "outsider", is_admin: false}

    for %{kind: kind, row: row} <- decision_route_cases(ctx) do
      allowed =
        case kind do
          :statute -> [admin, owner, session]
          :effort -> [admin, session]
          :agent -> [admin, owner, session]
        end

      {Atom.to_string(kind), row["item"], allowed, denied}
    end
  end

  defp decision_route_cases(ctx) do
    for kind <- [:statute, :effort, :agent] do
      id = Map.fetch!(ctx.decision_request_ids, kind)
      row = StateResources.query_decision_request(ctx.db, id)

      case_row(
        "decision requests",
        "/api/decision-requests/#{id}",
        "decision_request.opened",
        %{"decisionRequestId" => id},
        row,
        &StateResources.decision_request/1
      )
      |> Map.put(:kind, kind)
    end
  end

  defp start_change_server(ctx, extra_classes \\ []) do
    bandit =
      start_supervised!(
        {Bandit,
         plug: {Router, Router.init(ctx.opts)}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)
    {:ok, ws} = WS.connect("127.0.0.1", port, "/ws/changes?protocolVersion=2")
    :ok = WS.send_text(ws, JSON.encode!(%{"type" => "auth", "token" => ctx.token}))
    {:ok, {:text, auth}, ws} = WS.recv(ws, 2_000)
    assert %{"type" => "auth_result", "success" => true} = JSON.decode!(auth)

    :ok =
      WS.send_text(
        ws,
        JSON.encode!(%{
          "type" => "subscribe",
          "protocolVersion" => 2,
          "subscriptionId" => "core-detail-a6",
          "filters" => %{
            "classes" => Enum.map(core_detail_cases(ctx), & &1.class) ++ extra_classes
          }
        })
      )

    {:ok, {:text, ready}, ws} = WS.recv(ws, 2_000)
    assert %{"type" => "subscription_ready"} = JSON.decode!(ready)
    {port, ws}
  end

  defp committed_core_frames(ctx, port, ws) do
    work_call = firehose_call("work-item-create", nil, %{title: "Raw A6 work item"})
    work = WorkItems.__handle__(ctx.db, "work-item-create", work_call)
    {work_raw, ws} = receive_raw_change(ws, "work_item.created")

    work_frame =
      frame(ctx, port, work_raw, "work items", "/api/work-items/#{work.id}", %{
        "workItemId" => work.id
      })

    assignment_call =
      firehose_call("assign", ctx.admin_session.session_key, %{
        subject: "Raw A6 assignment",
        idempotency_key: nil,
        reviews_assignment_id: nil,
        work_item_id: work.id,
        files: ["lib/tightbeam/wire/router.ex"]
      })
      |> Map.merge(%{
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 60_000
      })

    assignment = Assignments.__handle__(ctx.db, "assign", assignment_call)
    {assignment_raw, ws} = receive_raw_change(ws, "assignment.opened")

    assignment_frame =
      frame(ctx, port, assignment_raw, "assignments", "/api/assignments/#{assignment.id}", %{
        "assignmentId" => assignment.id
      })

    wake_call = firehose_call("wake", ctx.admin_session.session_key, %{prompt: "Raw A6 wake"})

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.admin_session.session_key,
        origin: "user:carla",
        prompt: "Raw A6 wake",
        due_at: System.system_time(:millisecond) + 60_000,
        creator_session_key: ctx.admin_session.session_key,
        work_item_id: work.id,
        assignment_id: assignment.id
      })

    :ok = Publisher.accepted(ctx.db, wake_call, wake)
    {wake_raw, ws} = receive_raw_change(ws, "wake.scheduled")

    wake_frame =
      frame(ctx, port, wake_raw, "wakes", "/api/wakes/#{wake.wake_id}", %{
        "wakeId" => wake.wake_id
      })

    {:ok, turn_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: ctx.admin_session.session_key,
        message_id: "raw-a6-message",
        origin: "user:carla",
        prompt: "Raw A6 turn",
        assignment_id: assignment.id,
        job_ref: work.id
      })

    assert {:ok, %{seq: ^turn_seq}} =
             Ledger.claim_next(ctx.db, ctx.admin_session.session_key, "raw-a6-owner")

    {turn_raw, ws} = receive_raw_change(ws, "turn.started")

    turn_frame =
      frame(ctx, port, turn_raw, "turns", "/api/turns/#{turn_seq}", %{
        "turnSeq" => turn_seq
      })

    Org.create(ctx.db, %{
      session_key: "raw-a6-reader",
      display_name: "Raw A6 reader",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    decision_call =
      firehose_call("ask", "raw-a6-reader", %{
        question: "Raw A6 decision?"
      })
      |> Map.merge(%{
        origin: "agent:#{ctx.admin_session.session_key}",
        principal: {:session, ctx.admin_session.session_key},
        transport_session_key: ctx.admin_session.session_key
      })

    decision = Escalation.ask(ctx.db, decision_call)
    {decision_raw, ws} = receive_raw_change(ws, "decision_request.opened")

    decision_frame =
      frame(
        ctx,
        port,
        decision_raw,
        "decision requests",
        "/api/decision-requests/#{decision.id}",
        %{"decisionRequestId" => decision.id}
      )

    session =
      Org.create(ctx.db, %{
        session_key: "raw-a6-session",
        display_name: "Raw A6 session",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    :ok = Publisher.accepted(ctx.db, firehose_call("spawn", session.session_key, %{}), session)
    {session_raw, ws} = receive_raw_change(ws, "session.spawned")

    session_frame =
      frame(ctx, port, session_raw, "sessions", "/api/sessions/#{session.session_key}", %{
        "sessionKey" => session.session_key
      })

    {:pending, _device} =
      Devices.pair(ctx.db, %{
        device_id: "raw-a6-device",
        claimed_name: "Raw A6 device",
        platform: "test",
        model: "fixture"
      })

    device_call = firehose_call("approve-device", nil, %{device_id: "raw-a6-device"})
    device = Devices.approve_with_firehose(ctx.db, "raw-a6-device", "carla", device_call)
    {device_raw, ws} = receive_raw_change(ws, "device.approved")

    device_frame =
      frame(ctx, port, device_raw, "devices", "/api/devices/#{device.device_id}", %{
        "deviceId" => device.device_id
      })

    artifact_call =
      firehose_call("artifact-record", "raw-a6-session", %{
        kind: "report",
        title: "Raw A6 artifact",
        origin_path: "reports/raw-a6.md",
        work_item_id: work.id
      })
      |> Map.put(:principal, {:session, "raw-a6-session"})

    artifact = Artifacts.record(ctx.db, artifact_call)
    {artifact_raw, ws} = receive_raw_change(ws, "artifact.recorded")

    artifact_frame =
      frame(
        ctx,
        port,
        artifact_raw,
        "artifacts",
        "/api/artifacts/#{artifact.artifact_id}",
        %{"artifactId" => artifact.artifact_id}
      )

    marker_call = firehose_call("read-marker-set", nil, %{scope_key: "raw-a6-scope"})

    assert {:ok, true, marker} =
             ReadMarkers.set(ctx.db, "carla", "raw-a6-scope", "raw-a6-cursor",
               firehose_call: marker_call
             )

    {marker_raw, ws} = receive_raw_change(ws, "read_marker.updated")

    marker_frame =
      frame(
        ctx,
        port,
        marker_raw,
        "read markers",
        "/api/read-markers/#{marker.scope_key}",
        %{"scopeKey" => marker.scope_key, "userId" => marker.user_id}
      )

    frames = [
      work_frame,
      assignment_frame,
      wake_frame,
      turn_frame,
      decision_frame,
      session_frame,
      device_frame,
      artifact_frame,
      marker_frame
    ]

    {frames, ws}
  end

  defp firehose_call(verb, session_key, params) do
    %{
      verb: verb,
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: session_key,
      params: params,
      firehose_in_txn: true,
      firehose_hub: Hub
    }
  end

  defp receive_raw_change(ws, class) do
    case WS.recv(ws, 2_000) do
      {:ok, {:text, raw}, ws} ->
        case JSON.decode!(raw) do
          %{"type" => "change", "class" => ^class} -> {raw, ws}
          %{"type" => "change"} -> receive_raw_change(ws, class)
          _other -> receive_raw_change(ws, class)
        end

      other ->
        flunk("change socket closed before #{class}: #{inspect(other)}")
    end
  end

  defp frame(ctx, port, raw, resource, path, source_refs) do
    notice = JSON.decode!(raw)
    {http_status, http_headers, http_body} = http_get(port, path, ctx.token)

    %{
      raw: raw,
      class: notice["class"],
      resource: resource,
      path: path,
      http_status: http_status,
      http_headers: http_headers,
      http_body: http_body,
      source_refs: source_refs
    }
  end

  defp assert_source_ref_values("work items", payload, refs),
    do: assert(payload["id"] == refs["workItemId"])

  defp assert_source_ref_values("assignments", payload, refs),
    do: assert(payload["id"] == refs["assignmentId"])

  defp assert_source_ref_values("wakes", payload, refs),
    do: assert(payload["wakeId"] == refs["wakeId"])

  defp assert_source_ref_values("turns", payload, refs),
    do: assert(payload["seq"] == refs["turnSeq"])

  defp assert_source_ref_values("decision requests", payload, refs),
    do: assert(payload["id"] == refs["decisionRequestId"])

  defp assert_source_ref_values("sessions", payload, refs),
    do: assert(payload["sessionKey"] == refs["sessionKey"])

  defp assert_source_ref_values("devices", payload, refs),
    do: assert(payload["deviceId"] == refs["deviceId"])

  defp assert_source_ref_values("artifacts", payload, refs),
    do: assert(payload["artifactId"] == refs["artifactId"])

  defp assert_source_ref_values("read markers", payload, refs) do
    assert payload["userId"] == refs["userId"]
    assert payload["scopeKey"] == refs["scopeKey"]
  end

  defp http_get(port, path, bearer) do
    url = String.to_charlist("http://127.0.0.1:#{port}#{path}")

    {:ok, {{_version, status, _reason}, headers, body}} =
      :httpc.request(
        :get,
        {url, [{~c"authorization", String.to_charlist("Bearer #{bearer}")}]},
        [{:timeout, 2_000}],
        body_format: :binary
      )

    {status, headers, body}
  end

  defp application_header(headers, name) do
    name = String.downcase(name)

    Enum.find_value(headers, fn {key, value} ->
      if key |> to_string() |> String.downcase() == name, do: to_string(value)
    end)
  end

  defp assert_ordered_fields(bytes, fields) do
    {_offset, count} =
      Enum.reduce(fields, {0, 0}, fn field, {offset, count} ->
        marker = JSON.encode!(field) <> ":"

        {relative, _length} =
          :binary.match(bytes, marker, scope: {offset, byte_size(bytes) - offset})

        {relative + byte_size(marker), count + 1}
      end)

    assert count == length(fields)
  end

  defp raw_json_value(bytes, key) do
    marker = JSON.encode!(key) <> ":"
    {start, _length} = :binary.match(bytes, marker)
    value_start = start + byte_size(marker)

    value_length =
      json_value_length(binary_part(bytes, value_start, byte_size(bytes) - value_start))

    binary_part(bytes, value_start, value_length)
  end

  defp json_value_length(<<open, rest::binary>>) when open in [?{, ?[] do
    close = if open == ?{, do: ?}, else: ?]
    json_composite_length(rest, open, close, 1, false, false, 1)
  end

  defp json_value_length(<<?\", rest::binary>>),
    do: json_string_length(rest, false, 1)

  defp json_value_length(bytes) do
    case :binary.match(bytes, [",", "}", "]"]) do
      {length, _} -> length
      :nomatch -> byte_size(bytes)
    end
  end

  defp json_composite_length(<<>>, _open, _close, _depth, _quoted, _escaped, length),
    do: length

  defp json_composite_length(<<byte, rest::binary>>, open, close, depth, quoted, escaped, length) do
    cond do
      quoted and escaped ->
        json_composite_length(rest, open, close, depth, true, false, length + 1)

      quoted and byte == ?\\ ->
        json_composite_length(rest, open, close, depth, true, true, length + 1)

      byte == ?\" ->
        json_composite_length(rest, open, close, depth, not quoted, false, length + 1)

      quoted ->
        json_composite_length(rest, open, close, depth, true, false, length + 1)

      byte == open ->
        json_composite_length(rest, open, close, depth + 1, false, false, length + 1)

      byte == close and depth == 1 ->
        length + 1

      byte == close ->
        json_composite_length(rest, open, close, depth - 1, false, false, length + 1)

      true ->
        json_composite_length(rest, open, close, depth, false, false, length + 1)
    end
  end

  defp json_string_length(<<>>, _escaped, length), do: length

  defp json_string_length(<<byte, rest::binary>>, escaped, length) do
    cond do
      escaped -> json_string_length(rest, false, length + 1)
      byte == ?\\ -> json_string_length(rest, true, length + 1)
      byte == ?\" -> length + 1
      true -> json_string_length(rest, false, length + 1)
    end
  end

  defp assert_error(response, status, resource, code, message \\ nil) do
    error =
      if message,
        do: ~s({"code":#{JSON.encode!(code)},"message":#{JSON.encode!(message)}}),
        else: ~s({"code":#{JSON.encode!(code)}})

    assert response.status == status

    assert response.resp_body ==
             ~s({"schemaVersion":1,"resource":#{JSON.encode!(resource)},"error":#{error}})
  end

  defp assert_application_headers(response) do
    assert response_application_headers(response) == %{
             "cache-control" => ["no-store"],
             "content-type" => ["application/json; charset=utf-8"]
           }

    for name <- ~w(etag vary location retry-after www-authenticate set-cookie) do
      assert get_resp_header(response, name) == []
    end
  end

  defp response_application_headers(response) do
    %{
      "cache-control" => get_resp_header(response, "cache-control"),
      "content-type" => get_resp_header(response, "content-type")
    }
  end

  test "role detail shares canonical item bytes for user and session principals", ctx do
    role_name = "g7-route-role"
    _role = Tightbeam.Roles.create!(ctx.db, role_name, "carla", nil)
    principal = %{kind: "user", id: "carla", is_admin: true}
    role = StateResources.query_role(ctx.db, %{key: role_name, principal: principal})
    item = StateResources.role(role)
    expected = StateResources.encode_item("roles", item, ctx.catalog)
    expected_fields = ~w(name boundSessionKey ownerUserId createdAt updatedAt rowVersion)

    assert Enum.sort(Map.keys(item)) == Enum.sort(expected_fields)

    assert StateResources.query_role(ctx.db, %{
             key: role_name,
             principal: %{kind: "process", id: "fixture", is_admin: false}
           }) == nil

    notice = Publisher.committed_notice("role.created", role, %{})
    assert notice["resource"] == "roles"
    assert notice["refs"] == %{"role" => role_name}
    assert notice["payload"] == item

    for {token, path} <- [
          {ctx.token, "/api/roles/#{role_name}"},
          {ctx.admin_session.cli_token, "/api/roles/#{role_name}?asUser=carla"}
        ] do
      response = get(ctx, path, token)
      body = JSON.decode!(response.resp_body)

      assert response.status == 200
      assert_application_headers(response)
      assert body["schemaVersion"] == 1
      assert body["resource"] == "roles"
      assert raw_json_value(response.resp_body, "item") == expected
      assert body["item"] == notice["payload"]
    end

    missing = get(ctx, "/api/roles/no-such-role")
    assert_error(missing, 404, "roles", "not_found")
    assert_application_headers(missing)

    invalid_query = get(ctx, "/api/roles/#{role_name}?unexpected=value")
    assert_error(invalid_query, 400, "roles", "invalid_filter")
    assert_application_headers(invalid_query)

    assert :ok = Tightbeam.Roles.rm(ctx.db, role_name)
    deleted = get(ctx, "/api/roles/#{role_name}")
    assert_error(deleted, 404, "roles", "not_found")
    assert_application_headers(deleted)
  end

  test "the five remaining G7 detail reads resolve notice keys to canonical items", ctx do
    owner_device = outsider_device(ctx)

    owner_session =
      Org.create(ctx.db, %{
        session_key: "g7-detail-owner-session",
        display_name: "G7 detail owner",
        owner_user_id: "outsider",
        origin: "user:outsider",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    work_item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:outsider",
        principal: {:user, "outsider"},
        session_key: nil,
        params: %{title: "G7 detail parent assignment"}
      })

    assignment =
      Assignments.__handle__(ctx.db, "assign", %{
        verb: "assign",
        origin: "user:outsider",
        principal: {:user, "outsider"},
        session_key: owner_session.session_key,
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 60_000,
        params: %{
          subject: "G7 detail parent assignment",
          idempotency_key: nil,
          reviews_assignment_id: nil,
          work_item_id: work_item.id,
          files: []
        }
      })

    attest_id = "att_g7_detail_route"
    now = System.system_time(:millisecond)

    query!(
      ctx.db,
      """
      INSERT INTO attests (id, assignmentId, kind, verdictKind, note, byUser, ts)
      VALUES (?1, ?2, 'verdict', 'g7-detail-route', 'route fixture', 'outsider', ?3)
      """,
      [attest_id, assignment.id, now]
    )

    attest_row = StateResources.query_attest(ctx.db, attest_id)
    attest_notice = Publisher.committed_notice("attest.filed", attest_row, %{})

    assert {:appended, message} =
             Tightbeam.Projection.append(ctx.db, %{
               session_key: owner_session.session_key,
               role: "user",
               content: "G7 detail transcript fixture",
               timestamp: now,
               attachments: []
             })

    message_row = StateResources.query_message(ctx.db, message.id)
    message_notice = Publisher.committed_notice("message.created", message_row, %{})

    assert {:ok, [[session_fact_id]]} =
             DB.query(
               ctx.db,
               """
               INSERT INTO condition_facts (ts, kind, scope, origin, ownerUserId)
               VALUES (?1, 'g7-detail-ready', 'g7-detail', ?2, 'outsider')
               RETURNING id
               """,
               [now, "session:#{owner_session.session_key}"]
             )

    assert {:ok, [[process_fact_id]]} =
             DB.query(
               ctx.db,
               """
               INSERT INTO condition_facts (ts, kind, scope, origin, ownerUserId)
               VALUES (?1, 'g7-detail-process', 'g7-detail', 'process:fixture', 'outsider')
               RETURNING id
               """,
               [now + 1]
             )

    session_fact_row = StateResources.query_condition_fact(ctx.db, session_fact_id)
    process_fact_row = StateResources.query_condition_fact(ctx.db, process_fact_id)

    session_fact_notice =
      Publisher.committed_notice("condition_fact.filed", session_fact_row, %{})

    process_fact_notice =
      Publisher.committed_notice("condition_fact.filed", process_fact_row, %{})

    critical_lease =
      Tightbeam.CriticalLeases.declare(
        ctx.db,
        owner_session.session_key,
        60_000,
        "G7 detail fixture",
        120_000
      )

    critical_row = StateResources.query_critical_state(ctx.db, owner_session.session_key)
    assert critical_row == critical_lease
    critical_notice = Publisher.committed_notice("critical_lease.updated", critical_row, %{})

    host = "testhost"
    harness = "claude"
    env_name = "G7_DETAIL_FIXTURE"

    query!(
      ctx.db,
      """
      INSERT INTO host_environment_projection
        (host, harness, name, valuePresent, updatedAt, rowVersion)
      VALUES (?1, ?2, ?3, 1, ?4, ?4)
      """,
      [host, harness, env_name, now]
    )

    host_row = StateResources.query_host_environment(ctx.db, host, harness, env_name)
    host_notice = Publisher.committed_notice("host_env.updated", host_row, %{})

    cases = [
      %{
        resource: "attests",
        path: "/api/attests/#{attest_id}",
        notice: attest_notice,
        primary_refs: %{"attestId" => attest_id},
        allowed_bearers: [
          owner_device.token,
          owner_session.cli_token,
          ctx.admin_session.cli_token
        ],
        denied_bearer: nil,
        unknown_path: "/api/attests/att_g7_detail_missing"
      },
      %{
        resource: "transcript messages",
        path: "/api/sessions/#{owner_session.session_key}/messages/#{message.id}",
        notice: message_notice,
        primary_refs: %{
          "messageId" => message.id,
          "sessionKey" => owner_session.session_key
        },
        allowed_bearers: [
          owner_device.token,
          owner_session.cli_token,
          ctx.admin_session.cli_token
        ],
        denied_bearer: nil,
        unknown_path: "/api/sessions/#{owner_session.session_key}/messages/no-such-message"
      },
      %{
        resource: "condition facts",
        path: "/api/facts/#{session_fact_id}",
        notice: session_fact_notice,
        primary_refs: %{"factId" => session_fact_id},
        allowed_bearers: [
          owner_device.token,
          owner_session.cli_token,
          ctx.admin_session.cli_token
        ],
        denied_bearer: nil,
        unknown_path: "/api/facts/#{session_fact_id + 1_000_000}"
      },
      %{
        resource: "condition facts",
        path: "/api/facts/#{process_fact_id}",
        notice: process_fact_notice,
        primary_refs: %{"factId" => process_fact_id},
        allowed_bearers: [ctx.token],
        denied_bearer: owner_device.token,
        unknown_path: "/api/facts/#{process_fact_id + 2_000_000}"
      },
      %{
        resource: "critical state",
        path: "/api/critical-state/#{owner_session.session_key}",
        notice: critical_notice,
        primary_refs: %{"sessionKey" => owner_session.session_key},
        allowed_bearers: [ctx.token, owner_session.cli_token],
        denied_bearer: nil,
        unknown_path: "/api/critical-state/no-such-session"
      },
      %{
        resource: "host environment",
        path: "/api/host-env/#{host}/#{harness}/#{env_name}",
        notice: host_notice,
        primary_refs: %{"host" => host, "harness" => harness, "name" => env_name},
        allowed_bearers: [ctx.token, owner_device.token],
        denied_bearer: nil,
        unknown_path: "/api/host-env/no-such-host/no-such-harness/no-such-name"
      }
    ]

    for row <- cases do
      %{resource: resource, path: path, notice: notice, allowed_bearers: bearers} = row
      item_bytes = StateResources.encode_item(resource, notice["payload"], ctx.catalog)
      assert notice["refs"] == row.primary_refs

      for bearer <- bearers do
        response = get(ctx, path, bearer)
        assert response.status == 200, "#{path}: #{response.resp_body}"
        assert_application_headers(response)

        assert response.resp_body ==
                 ~s({"schemaVersion":1,"resource":#{JSON.encode!(resource)},"item":#{item_bytes}})

        assert raw_json_value(response.resp_body, "item") ==
                 raw_json_value(Publisher.encode_wire_notice(notice, ctx.catalog), "payload")
      end

      as_user = get(ctx, path <> "?asUser=carla", "tbc_core_detail")
      assert as_user.status == 200
      assert_application_headers(as_user)
      assert raw_json_value(as_user.resp_body, "item") == item_bytes

      unauthenticated = get(ctx, path, "")

      if resource == "transcript messages" do
        assert unauthenticated.status == 200
        assert unauthenticated.resp_body == get_without_authorization(ctx, path).resp_body
      else
        assert_error(unauthenticated, 401, resource, "auth_failed")
      end

      assert_application_headers(unauthenticated)

      unsupported_filter = get(ctx, path <> "?unsupported=value", List.first(bearers))
      assert_error(unsupported_filter, 400, resource, "invalid_filter")
      assert_application_headers(unsupported_filter)

      unknown_bearer = row.denied_bearer || List.first(bearers)
      unknown = get(ctx, row.unknown_path, unknown_bearer)
      assert_error(unknown, 404, resource, "not_found")
      assert_application_headers(unknown)

      if row.denied_bearer do
        forbidden = get(ctx, path, row.denied_bearer)
        assert_error(forbidden, 404, resource, "not_found")
        assert forbidden.resp_body == unknown.resp_body
        assert_application_headers(forbidden)
      end
    end

    fact_item = session_fact_notice["payload"]
    assert fact_item["id"] == session_fact_id
    assert fact_item["rowVersion"] == session_fact_id
    assert session_fact_notice["refs"] == %{"factId" => session_fact_id}

    for spelling <- [
          "0",
          "0#{session_fact_id}",
          "+#{session_fact_id}",
          "-#{session_fact_id}",
          "#{session_fact_id}.0",
          "#{session_fact_id}e0",
          " #{session_fact_id}",
          "#{session_fact_id} ",
          "١",
          "9223372036854775808"
        ] do
      response = get(ctx, "/api/facts/#{URI.encode(spelling)}", owner_device.token)
      assert_error(response, 404, "condition facts", "not_found")
      assert_application_headers(response)
    end

    message_mismatch =
      get(
        ctx,
        "/api/sessions/#{ctx.admin_session.session_key}/messages/#{message.id}",
        owner_device.token
      )

    message_unknown =
      get(
        ctx,
        "/api/sessions/#{ctx.admin_session.session_key}/messages/no-such-message",
        owner_device.token
      )

    assert_error(message_mismatch, 404, "transcript messages", "not_found")
    assert message_mismatch.resp_body == message_unknown.resp_body
    assert_application_headers(message_mismatch)
    assert_application_headers(message_unknown)

    host_mismatch = get(ctx, "/api/host-env/#{host}/other-harness/#{env_name}", ctx.token)

    host_unknown =
      get(ctx, "/api/host-env/no-such-host/no-such-harness/no-such-name", ctx.token)

    assert_error(host_mismatch, 404, "host environment", "not_found")
    assert host_mismatch.resp_body == host_unknown.resp_body
    assert_application_headers(host_mismatch)
    assert_application_headers(host_unknown)

    critical_unknown = get(ctx, "/api/critical-state/no-such-session", ctx.token)
    assert_error(critical_unknown, 404, "critical state", "not_found")
    assert_application_headers(critical_unknown)
  end

  defp seed_record_event_plan_scale(db, seeded_at) do
    :ok =
      DB.execute(db, """
      WITH RECURSIVE numbers(n) AS (
        SELECT 0
        UNION ALL SELECT n + 1 FROM numbers WHERE n < 59
      )
      INSERT INTO sessions(
        sessionKey, displayName, ownerUserId, origin, archetype, harness, provider, model,
        createdAt, updatedAt
      )
      SELECT
        'record-event-plan-session-' || printf('%02d', n),
        'record event plan session ' || n,
        'record-event-query-user', 'test', 'main', 'codex', 'openai', 'test-model', n + 1, n + 1
      FROM numbers
      """)

    :ok =
      DB.execute(db, """
      WITH RECURSIVE numbers(n) AS (
        SELECT 1
        UNION ALL SELECT n + 1 FROM numbers WHERE n < 15000
      )
      INSERT INTO assignments(id, subject, holderKey, openedBySession, openedAt)
      SELECT
        'record-event-plan-assignment-' || printf('%05d', n),
        'production-scale assignment ' || n,
        CASE WHEN n % 8 = 0
          THEN 'record-event-plan-session-00'
          ELSE 'record-event-plan-session-02'
        END,
        CASE WHEN n % 7 = 0
          THEN 'record-event-plan-session-00'
          ELSE 'record-event-plan-session-01'
        END,
        #{seeded_at} + n
      FROM numbers
      """)

    :ok =
      DB.execute(db, """
      WITH RECURSIVE numbers(n) AS (
        SELECT 1
        UNION ALL SELECT n + 1 FROM numbers WHERE n < 1200
      )
      INSERT INTO work_items(id, title, ownerUserId, createdBySession, createdAt)
      SELECT
        'record-event-plan-work-item-' || printf('%05d', n),
        'production-scale work item ' || n,
        'record-event-query-user',
        CASE WHEN n % 60 = 0
          THEN 'record-event-plan-session-00'
          ELSE 'record-event-plan-session-01'
        END,
        #{seeded_at} + n
      FROM numbers
      """)

    :ok =
      DB.execute(db, """
      WITH RECURSIVE numbers(n) AS (
        SELECT 1
        UNION ALL SELECT n + 1 FROM numbers WHERE n < 68138
      )
      INSERT INTO messages(
        id, sessionKey, role, content, timestamp, deviceId, clientMessageId, replyToMessageId,
        llmVisibleMessageId, attachments, recordEventIds
      )
      SELECT
        'record-event-plan-message-' || printf('%05d', n),
        'record-event-plan-session-00',
        CASE WHEN n IN (1, 2) OR n % 2 = 1 THEN 'user' ELSE 'assistant' END,
        'production-scale message ' || n,
        n,
        CASE n
          WHEN 1 THEN 'record-event-plan-device-01'
          WHEN 2 THEN 'record-event-plan-device-02'
        END,
        CASE n
          WHEN 1 THEN 'record-event-plan-client-01'
          WHEN 2 THEN 'record-event-plan-client-02'
        END,
        CASE WHEN n > 2 AND n % 2 = 0
          THEN 'record-event-plan-message-' || printf('%05d', n - 1)
        END,
        'record-event-plan-message-' || printf('%05d', n),
        '[]',
        CASE WHEN n = 1
          THEN '["assignment.opened:record-event-plan-assignment-00008"]'
        END
      FROM numbers
      """)

    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        :ok =
          Tightbeam.DB.Txn.exec(txn, """
          WITH RECURSIVE numbers(n) AS (
            SELECT 1
            UNION ALL SELECT n + 1 FROM numbers WHERE n < 88481
          )
          INSERT INTO wakes(
            wakeId, sessionKey, origin, prompt, dueAt, createdAt, recordEventIds,
            sourceClientIdentity
          )
          SELECT
            'record-event-plan-wake-' || printf('%05d', n),
            'record-event-plan-session-00', 'test', 'production-scale wake', 1, 1,
            CASE WHEN n = 1
              THEN '["assignment.opened:record-event-plan-assignment-00008"]'
            END,
            CASE WHEN n IN (1, 2) THEN json_object(
              'targetSessionKey', 'record-event-plan-session-00',
              'deviceId', 'record-event-plan-device-0' || n,
              'clientMessageId', 'record-event-plan-client-0' || n,
              'sourceWakeId', 'record-event-plan-wake-' || printf('%05d', n),
              'payloadSha256', printf('%064d', 0),
              'createdAt', #{seeded_at}
            ) END
          FROM numbers
          """)

        :ok =
          Tightbeam.DB.Txn.exec(txn, """
          INSERT INTO wake_cancellations(
            wakeId, wakeState, canceledAt, requesterKind, requesterId, reasonKind,
            causalSourceKind, causalSourceId, outcomeKind, workImpactKind, actionNeeded
          )
          SELECT
            wakeId, 'canceled', 1, 'session', 'record-event-plan-session-00',
            'requester_withdrew', 'verb_call', 'record-event-plan', 'no_replacement',
            'no_linked_work', 0
          FROM wakes
          WHERE wakeId BETWEEN 'record-event-plan-wake-00003' AND 'record-event-plan-wake-88481'
          """)

        :ok =
          Tightbeam.DB.Txn.exec(txn, """
          UPDATE wakes SET state = 'canceled', canceledAt = 1
          WHERE wakeId BETWEEN 'record-event-plan-wake-00003' AND 'record-event-plan-wake-88481'
          """)

        :ok =
          Tightbeam.DB.Txn.exec(txn, """
          INSERT INTO turns(sessionKey, messageId, wakeId, origin, prompt, status, createdAt)
          VALUES (
            'record-event-plan-session-00',
            'record-event-plan-message-00003',
            'record-event-plan-wake-00001',
            'test', 'production-scale turn', 'delivered', #{seeded_at}
          )
          """)

        :ok =
          Tightbeam.DB.Txn.exec(txn, """
          UPDATE wakes
          SET state = 'fired', firedAt = #{seeded_at},
              deliveredTurnSeq = (
                SELECT seq FROM turns WHERE wakeId = 'record-event-plan-wake-00001'
              )
          WHERE wakeId BETWEEN 'record-event-plan-wake-00001' AND 'record-event-plan-wake-00002'
          """)

        :ok
      end)

    :ok
  end
end
