defmodule Tightbeam.WorkItemsTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  alias Tightbeam.{
    Assignments,
    ConditionFacts,
    DB,
    Dispatch,
    Gateway,
    Ledger,
    Org,
    Rules,
    StateResources,
    WorkItems
  }

  @sha String.duplicate("a", 64)
  @sha2 String.duplicate("b", 64)

  setup do
    db = :work_items_db
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1), ('other', 0, 1)"
      )

    holder = session(db, "holder", "carla")
    other = session(db, "other-holder", "other")
    handlers = Gateway.handlers(%{db: db})

    Tightbeam.TerminalReactionFixture.load_work_items!(
      Path.join(System.tmp_dir!(), "work-items-law-#{System.unique_integer([:positive])}"),
      Map.keys(handlers)
    )

    %{db: db, holder: holder, other: other, handlers: handlers}
  end

  test "close reasons are atomic, immutable on retry and reset on reopen", ctx do
    owner = {:user, "test-owner"}
    item = create(ctx, owner, %{title: "Disposition reason"})

    dispose = fn action, params ->
      verb = "work-item-#{action}"

      WorkItems.__handle__(
        ctx.db,
        verb,
        call(verb, owner, Map.put(params, :work_item_id, item.id))
      )
    end

    for reason <- ["", "failed", "Completed", 1, %{}] do
      assert %{code: "invalid_close_reason"} = dispose.("close", %{reason: reason})
    end

    assert %{workItem: %{state: "closed", closeReason: "completed", rowVersion: version}} =
             dispose.("close", %{reason: "completed"})

    assert %{workItem: %{state: "closed", closeReason: "completed", rowVersion: ^version}} =
             dispose.("close", %{reason: "canceled"})

    assert %{workItems: [%{id: id, closeReason: "completed"}]} =
             WorkItems.__handle__(ctx.db, "work-item-list", call("work-item-list", owner, %{}))

    assert id == item.id
    assert %{workItem: %{state: "open", closeReason: nil}} = dispose.("reopen", %{})

    assert %{workItem: %{state: "closed", closeReason: "superseded"}} =
             dispose.("close", %{reason: "superseded"})

    assert %{workItem: %{state: "open", closeReason: nil}} = dispose.("reopen", %{})
    assert %{workItem: %{state: "closed", closeReason: nil}} = dispose.("close", %{})

    assert ["completed", nil, "superseded", nil, nil] ==
             Enum.map(
               Tightbeam.CausalEvents.for_job(ctx.db, item.id, []),
               & &1.detail["closeReason"]
             )
  end

  test "iceboxing and failure keep their separate reasons", ctx do
    owner = {:user, "test-owner"}
    item = create(ctx, owner, %{title: "Paused then failed"})

    for {verb, state, reason} <- [
          {"work-item-icebox", "iceboxed", "waiting on a decision"},
          {"work-item-fail", "failed", "cannot proceed"}
        ] do
      assert %{workItem: %{state: ^state, failReason: ^reason, closeReason: nil}} =
               WorkItems.__handle__(
                 ctx.db,
                 verb,
                 call(verb, owner, %{work_item_id: item.id, reason: reason})
               )
    end
  end

  test "an older work item table upgrades without inferring outcomes", ctx do
    owner = {:user, "test-owner"}
    item = create(ctx, owner, %{title: "Previously closed"})
    assert :ok = DB.execute(ctx.db, "ALTER TABLE work_items DROP COLUMN closeReason")
    assert :ok = DB.execute(ctx.db, "UPDATE work_items SET state='closed'")
    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)
    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)

    assert %{workItem: %{closeReason: nil, state: "closed"}} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-get",
               call("work-item-get", owner, %{work_item_id: item.id})
             )
  end

  test "Firehose Gateway wake replay and cancel have one state notice", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    request =
      call("wake", {:user, "carla"}, %{
        prompt: "Synthetic wake",
        at: System.system_time(:millisecond) + 60_000,
        idempotency_key: "published-wake"
      })
      |> Map.put(:session_key, ctx.holder.session_key)

    assert {:ok, wake} = Dispatch.dispatch(ctx.db, ctx.handlers, request)
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    assert_receive {:firehose_notice, %{"class" => "wake.scheduled", "payload" => payload}}
    assert payload["wakeId"] == wake.wake_id
    Hub.delivered(hub, self())
    assert {:ok, ^wake} = Dispatch.dispatch(ctx.db, ctx.handlers, request)
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    refute_receive {:firehose_notice, _}
    cancel = %{request | params: %{cancel_wake_id: wake.wake_id}}
    assert {:ok, %{canceled: true}} = Dispatch.dispatch(ctx.db, ctx.handlers, cancel)

    notices =
      for _ <- 1..2 do
        assert_receive {:firehose_notice, notice}
        Hub.delivered(hub, self())
        notice
      end

    assert Enum.sort(Enum.map(notices, & &1["class"])) == ["verb.accepted", "wake.canceled"]
    refute_receive {:firehose_notice, _}
    assert {:ok, %{canceled: false}} = Dispatch.dispatch(ctx.db, ctx.handlers, cancel)
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    refute_receive {:firehose_notice, _}

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1", [
               wake.wake_id
             ])
  end

  test "Firehose timer publication commits once and rolled-back handoff stays silent", ctx do
    alias Tightbeam.{Wakes, Firehose.Hub}
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})
    parent = self()
    registry = :"registry_#{System.unique_integer([:positive])}"
    lane = :"lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.ConnRegistry, name: registry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})

    scheduler =
      start_supervised!(
        {Wakes,
         name: nil,
         db: ctx.db,
         tick_ms: 60_000,
         delivery_opts: [conn_registry: registry, lane_manager: lane],
         deliver: fn wake -> send(parent, {:timer_delivered, wake.wake_id}) end}
      )

    :sys.get_state(scheduler)

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.holder.session_key,
        origin: "user:carla",
        prompt: "Synthetic timer",
        due_at: System.system_time(:millisecond),
        sender_scheduled: true
      })

    assert {:error, %RuntimeError{message: "rollback publication"}} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)
               raise "rollback publication"
             end)

    refute_receive {:firehose_notice, _}
    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"
    assert Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id) == []
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")
    assert :ok = Wakes.fire_due(scheduler)

    assert [%{delivery_wake_id: carrier_id, member_state: "included", batch_state: "delivered"}] =
             Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id)

    assert carrier_id != wake.wake_id
    assert %{digest: true, state: "fired"} = Wakes.get(ctx.db, carrier_id)
    assert Wakes.get(ctx.db, wake.wake_id).state == "fired"

    assert {:ok, [[actual_session, "queued", message_id, content]]} =
             DB.query(
               ctx.db,
               "SELECT t.sessionKey,t.status,m.id,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert actual_session == ctx.holder.session_key
    assert content =~ wake.wake_id
    assert content =~ wake.prompt
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

    # Normal readiness already committed the actual carrier; the injected
    # legacy callback must not deliver it a second time.
    refute_receive {:timer_delivered, _}

    # This all-class subscriber must acknowledge the actual session change
    # before the Hub can release the committed source/carrier notices.
    assert_receive {:firehose_notice,
                    %{"class" => "session.updated", "payload" => session_payload}}

    assert session_payload["sessionKey"] == ctx.holder.session_key
    assert session_payload["ownerUserId"] == "carla"
    assert session_payload["mechanicalStatus"] == "running"
    Hub.delivered(hub, self())

    assert_receive {:firehose_notice, %{"class" => "wake.fired", "payload" => payload}}
    assert payload["wakeId"] == carrier_id
    assert payload["digest"] == true
    assert payload["state"] == "fired"
    Hub.delivered(hub, self())

    assert_receive {:firehose_notice,
                    %{"class" => "message.created", "payload" => message_payload}}

    assert message_payload["id"] == message_id
    assert message_payload["sessionKey"] == ctx.holder.session_key
    assert message_payload["content"] == content
    Hub.delivered(hub, self())

    # Carrier admission publishes its turn and message before completing the source.
    assert_receive {:firehose_notice, %{"class" => "wake.fired", "payload" => source_payload}}
    assert source_payload["wakeId"] == wake.wake_id
    assert source_payload["digest"] == false
    assert source_payload["state"] == "fired"
    Hub.delivered(hub, self())
    assert %{queued: 0, in_flight: false, overflowed: false} = Hub.connection_stats(hub, self())

    assert {:ok, before_turns} = DB.query(ctx.db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, before_messages} = DB.query(ctx.db, "SELECT * FROM messages ORDER BY id")
    assert {:ok, before_wakes} = DB.query(ctx.db, "SELECT * FROM wakes ORDER BY wakeId")
    assert :ok = Wakes.fire_due(scheduler)
    refute_receive {:timer_delivered, _}
    refute_receive {:firehose_notice, _}
    assert {:ok, ^before_turns} = DB.query(ctx.db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, ^before_messages} = DB.query(ctx.db, "SELECT * FROM messages ORDER BY id")
    assert {:ok, ^before_wakes} = DB.query(ctx.db, "SELECT * FROM wakes ORDER BY wakeId")
    assert {:ok, nil} = DB.transaction(ctx.db, fn txn -> Wakes.get_in_txn(txn, "missing") end)
  end

  test "Firehose lifecycle publishes exact changed versions and observation-only noops", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    Enum.each(["close", "fail"], fn terminal ->
      item = create(ctx, {:user, "carla"}, %{title: "Lifecycle item"})

      terminal_reason =
        if terminal == "close", do: "completed", else: "explicit fixture disposition"

      Enum.reduce(
        [
          {"work-item-update", %{title: "Changed lifecycle"}, "work_item.updated"},
          {"work-item-icebox", %{reason: "paused for review"}, "work_item.iceboxed"},
          {"work-item-reopen", %{}, "work_item.reopened"},
          {"work-item-#{terminal}", %{reason: terminal_reason},
           "work_item.#{if terminal == "close", do: "closed", else: "failed"}"}
        ],
        item.rowVersion,
        fn {verb, params, class}, previous_version ->
          request =
            call(verb, {:user, "carla"}, Map.put(params, :work_item_id, item.id))
            |> Map.put(:firehose_hub, hub)

          assert {:ok, result} = Dispatch.dispatch(ctx.db, ctx.handlers, request)
          assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
          Hub.delivered(hub, self())
          assert_receive {:firehose_notice, %{"class" => ^class, "payload" => payload}}
          Hub.delivered(hub, self())
          assert payload["id"] == item.id
          assert payload["rowVersion"] > previous_version
          assert payload["closeReason"] == if(verb == "work-item-close", do: "completed")

          assert {:ok, [[version]]} =
                   DB.query(
                     ctx.db,
                     "SELECT rowVersion FROM work_item_versions WHERE workItemId=?1",
                     [item.id]
                   )

          assert payload["rowVersion"] == version
          assert {:ok, ^result} = Dispatch.dispatch(ctx.db, ctx.handlers, request)
          assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
          Hub.delivered(hub, self())
          refute_receive {:firehose_notice, _}

          assert {:ok, [[^version]]} =
                   DB.query(
                     ctx.db,
                     "SELECT rowVersion FROM work_item_versions WHERE workItemId=?1",
                     [item.id]
                   )

          version
        end
      )

      assert %{code: "not_authorized"} =
               WorkItems.__handle__(
                 ctx.db,
                 "work-item-reopen",
                 call("work-item-reopen", {:user, "other"}, %{work_item_id: item.id})
                 |> Map.merge(%{firehose_in_txn: true, firehose_hub: hub})
               )

      refute_receive {:firehose_notice, _}
      assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
    end)
  end

  test "Firehose Gateway routing creation publishes committed wake once", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    call =
      create_call({:user, "carla"}, %{
        title: "Gateway routed item",
        idempotency_key: "gateway-route"
      })

    assert {:ok, item} = Dispatch.dispatch(ctx.db, ctx.handlers, call)

    notices =
      for _ <- 1..3 do
        assert_receive {:firehose_notice, notice}
        Hub.delivered(hub, self())
        notice
      end

    assert Enum.sort(Enum.map(notices, & &1["class"])) == [
             "verb.accepted",
             "wake.scheduled",
             "work_item.created"
           ]

    wake_notice = Enum.find(notices, &(&1["class"] == "wake.scheduled"))

    assert {:ok, [[wake_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id=?1", [item.id])

    assert wake_notice["refs"]["workItemId"] == item.id
    assert wake_notice["payload"]["wakeId"] == wake_id
    assert {:ok, ^item} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    refute_receive {:firehose_notice, _}

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE wakeId=?1", [wake_id])
  end

  test "Firehose work-item creation commits routing once and replay is observation only", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})
    parent = self()

    call =
      create_call({:user, "carla"}, %{title: "Published item", idempotency_key: "firehose-item"})
      |> Map.merge(%{
        firehose_in_txn: true,
        firehose_hub: hub,
        on_routing_wake_scheduled_in_txn: fn txn, wake ->
          assert [[1]] =
                   Tightbeam.DB.Txn.q(txn, "SELECT COUNT(*) FROM wakes WHERE wakeId=?1", [
                     wake.wake_id
                   ])

          DB.Txn.handoff(txn, parent, {:routing_commit, wake.wake_id})
        end,
        on_routing_wake_scheduled: fn wake -> send(parent, {:routing_after, wake.wake_id}) end
      })

    item = WorkItems.__handle__(ctx.db, "work-item-create", call)
    assert_receive {:"$gen_cast", {:routing_commit, wake_id}}
    assert_receive {:routing_after, ^wake_id}

    assert {:ok, [[^wake_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id=?1", [item.id])

    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    assert_receive {:firehose_notice, %{"class" => "work_item.created", "payload" => payload}}
    assert payload["id"] == item.id
    Hub.delivered(hub, self())
    assert WorkItems.__handle__(ctx.db, "work-item-create", call) == item
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    refute_receive {:firehose_notice, _}
    refute_receive {:"$gen_cast", {:routing_commit, _}}
    refute_receive {:routing_after, _}

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE wakeId=?1", [wake_id])

    assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
  end

  test "turn-end recognition rearms a delivered routing bracket after its callback is missed",
       ctx do
    _main = ensure_main_session(ctx.db, "carla")
    item = create(ctx, {:user, "carla"}, %{title: "Recover delivered routing bracket"})

    assert {:ok, [[wake_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id=?1", [item.id])

    wake = Tightbeam.Wakes.get(ctx.db, wake_id)

    assert {:ok, {:appended, _target, _message, _opts}} =
             DB.transaction(ctx.db, fn txn ->
               Gateway.deliver_prompt_in_txn(
                 txn,
                 wake.session_key,
                 wake.origin,
                 wake.prompt,
                 wake_id: wake.wake_id
               )
             end)

    assert {:ok, [[delivered_turn_seq]]} =
             DB.query(ctx.db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [wake_id])

    assert is_integer(delivered_turn_seq)

    assert {:ok, [[routing_wake_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id=?1", [item.id])

    assert routing_wake_id == wake_id

    assert {:ok, turn} = Tightbeam.Ledger.claim_next(ctx.db, wake.session_key, "work-items-test")
    assert turn.seq == delivered_turn_seq

    assert :ok =
             Tightbeam.Ledger.finish(ctx.db, turn.seq, "delivered", nil,
               owner_lease: turn.owner_lease
             )

    assert :ok = Tightbeam.Productions.Bubble.recognize_terminal(ctx.db, turn.seq)

    assert {:ok, [[replacement_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id=?1", [item.id])

    refute replacement_id == wake_id

    assert %{state: "pending", session_key: session_key} =
             Tightbeam.Wakes.get(ctx.db, replacement_id)

    assert session_key == wake.session_key
  end

  test "Firehose work-item routing callback failure rolls back rows and notices", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    call =
      create_call({:user, "carla"}, %{title: "Rolled back item", idempotency_key: "failed-item"})
      |> Map.merge(%{
        firehose_in_txn: true,
        firehose_hub: hub,
        on_routing_wake_scheduled_in_txn: fn _txn, _wake -> raise "routing callback refused" end
      })

    assert {:ok, before_wakes} = DB.query(ctx.db, "SELECT * FROM wakes ORDER BY wakeId")

    assert_raise RuntimeError, "routing callback refused", fn ->
      WorkItems.__handle__(ctx.db, "work-item-create", call)
    end

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM work_items WHERE title='Rolled back item'")

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wire_idempotency WHERE idempotencyKey='failed-item'"
             )

    assert {:ok, ^before_wakes} = DB.query(ctx.db, "SELECT * FROM wakes ORDER BY wakeId")
    refute_receive {:firehose_notice, _}
  end

  test "schema permits event-attributed creators and pins paired spec ref, owner and states",
       %{db: db} do
    assert {:ok, [[1]]} = DB.query(db, "PRAGMA foreign_keys")

    base =
      "INSERT INTO work_items (id, title, specRefName, specRefSha256, ownerUserId, state, createdByUser, createdBySession, createdAt) VALUES "

    for values <- [
          "('wi_name','x','spec',NULL,'carla','open','carla',NULL,1)",
          "('wi_sha','x',NULL,'#{@sha}','carla','open','carla',NULL,1)",
          "('wi_blank','   ',NULL,NULL,'carla','open','carla',NULL,1)",
          "('wi_upper','x','spec','#{String.upcase(@sha)}','carla','open','carla',NULL,1)",
          "('wi_state','x',NULL,NULL,'carla','bogus','carla',NULL,1)"
        ] do
      assert {:error, %DB.Error{message: message}} = DB.query(db, base <> values)
      assert message =~ "CHECK constraint"
    end

    assert {:ok, []} =
             DB.query(db, base <> "('wi_none','x',NULL,NULL,'carla','open',NULL,NULL,1)")

    assert {:ok, [[nil, nil]]} =
             DB.query(
               db,
               "SELECT createdByUser, createdBySession FROM work_items WHERE id='wi_none'"
             )

    # ownerUserId is NOT NULL — the owner is always a user (constitution §3).
    assert {:error, %DB.Error{message: null_message}} =
             DB.query(
               db,
               "INSERT INTO work_items (id, title, ownerUserId, createdByUser, createdAt) VALUES ('wi_noowner','x',NULL,'carla',1)"
             )

    assert null_message =~ "NOT NULL constraint failed: work_items.ownerUserId"

    for {state, reason} <- [{"open", "completed"}, {"closed", "failed"}] do
      assert {:error, %DB.Error{message: message}} =
               DB.query(db, "UPDATE work_items SET state=?1,closeReason=?2 WHERE id='wi_none'", [
                 state,
                 reason
               ])

      assert message =~ "CHECK constraint"
    end

    assert {:ok, columns} = DB.query(db, "PRAGMA table_info(work_items)")

    assert Enum.map(columns, fn [_cid, name | _] -> name end) == [
             "id",
             "title",
             "specRefName",
             "specRefSha256",
             "isBug",
             "ownerUserId",
             "state",
             "failReason",
             "routingWakeId",
             "slateWakeId",
             "createdByUser",
             "createdBySession",
             "createdInTurnSeq",
             "createdContextKnown",
             "createdAt",
             "deliveryOwnerSessionKey",
             "closeReason"
           ]

    assert {:ok, assignment_columns} = DB.query(db, "PRAGMA table_info(assignments)")
    assert Enum.any?(assignment_columns, fn [_cid, name | _] -> name == "workItemId" end)

    assert {:ok, assignment_fks} = DB.query(db, "PRAGMA foreign_key_list(assignments)")

    assert Enum.any?(assignment_fks, fn [_id, _seq, table, from, to | _] ->
             table == "work_items" and from == "workItemId" and to == "id"
           end)

    assert {:ok, priority_columns} = DB.query(db, "PRAGMA table_info(work_item_priorities)")

    assert Enum.map(priority_columns, fn [_cid, name | _] -> name end) == [
             "workItemId",
             "priority"
           ]

    assert {:ok, version_columns} = DB.query(db, "PRAGMA table_info(work_item_versions)")

    assert Enum.map(version_columns, fn [_cid, name | _] -> name end) == [
             "workItemId",
             "rowVersion"
           ]

    assert {:ok, assignment_priority_columns} =
             DB.query(db, "PRAGMA table_info(assignment_priorities)")

    assert Enum.map(assignment_priority_columns, fn [_cid, name | _] -> name end) == [
             "assignmentId",
             "priority"
           ]
  end

  test "create validates every field and records session or user creator", ctx do
    assert %{code: "owner_required"} = create(ctx, {:process, "cron"}, %{title: "x"})
    assert %{code: "principal_required"} = create(ctx, nil, %{title: "x"})

    for title <- [nil, " ", String.duplicate("x", 2001)] do
      assert %{code: "invalid_title"} = create(ctx, {:user, "carla"}, %{title: title})
    end

    for params <- [
          %{title: "x", spec_ref_name: "spec"},
          %{title: "x", spec_ref_sha256: @sha},
          %{title: "x", spec_ref_name: " ", spec_ref_sha256: @sha},
          %{title: "x", spec_ref_name: String.duplicate("x", 2001), spec_ref_sha256: @sha},
          %{title: "x", spec_ref_name: "spec", spec_ref_sha256: String.upcase(@sha)},
          %{title: "x", spec_ref_name: "spec", spec_ref_sha256: "abc"},
          %{title: "x", spec_ref_name: "spec", spec_ref_sha256: String.duplicate("g", 64)}
        ] do
      assert %{code: "invalid_spec_ref"} = create(ctx, {:user, "carla"}, params)
    end

    user = create(ctx, {:user, "carla"}, %{title: "User item"})
    assert String.starts_with?(user.id, "wi_")
    assert user.createdByUser == "carla"
    assert user.createdBySession == nil
    assert user.specRefName == nil
    assert user.specRefSha256 == nil
    refute user.isBug

    assert %{code: "invalid_is_bug"} =
             create(ctx, {:user, "carla"}, %{title: "Invalid bug", is_bug: "yes"})

    session =
      create(ctx, {:session, "holder"}, %{
        title: "Session item",
        spec_ref_name: "spec.md",
        spec_ref_sha256: @sha,
        is_bug: true
      })

    assert session.createdBySession == "holder"
    assert session.createdByUser == nil
    assert session.specRefName == "spec.md"
    assert session.specRefSha256 == @sha
    assert session.isBug

    assert user.priority == 4

    explicit = create(ctx, {:user, "carla"}, %{title: "Urgent", priority: 7})
    assert explicit.priority == 7

    for invalid <- [-1, 9, "4"] do
      assert %{code: "invalid_priority"} =
               create(ctx, {:user, "carla"}, %{title: "Invalid priority", priority: invalid})
    end
  end

  test "handoff opens one coordination card for the delivery owner and delivers its brief",
       ctx do
    alias Tightbeam.Firehose.Hub

    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    on_exit(fn -> Hub.unregister(hub, self()) end)

    owner = ctx.other.session_key
    new_brief = "Take ownership of the new item."

    assert {:ok, %{created: true, wakeScheduled: true, workItem: new_item}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               handoff_call({:user, "carla"}, %{
                 title: "New handoff",
                 delivery_owner_session_key: owner,
                 brief: new_brief
               })
               |> Map.put(:firehose_hub, hub)
             )

    assert new_item.deliveryOwnerSessionKey == owner
    assert new_item.title == "New handoff"

    created_notice =
      drain_firehose_notices(hub)
      |> Enum.find(&(&1["class"] == "work_item.created"))

    assert created_notice
    assert created_notice["payload"]["id"] == new_item.id
    assert created_notice["payload"]["holders"] == [owner]
    assert created_notice["payload"]["started"] == true
    assert created_notice["payload"]["attestCounts"] == %{}
    assert created_notice["payload"]["verdictCounts"] == %{}
    assert created_notice["payload"]["effectiveCommitRefs"] == []
    assert created_notice["payload"]["landings"] == []

    new_detail = get(ctx, {:user, "carla"}, new_item.id).workItem
    assert created_notice["payload"]["rowVersion"] == new_detail.rowVersion
    assert created_notice["payload"]["landings"] == new_detail.landings

    assert {:ok, [[^owner, new_prompt, "pending"]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,prompt,state FROM wakes WHERE work_item_id=?1 AND prompt LIKE 'Delivery-owner handoff for work item %'",
               [new_item.id]
             )

    assert new_prompt =~ new_brief

    existing = create(ctx, {:user, "carla"}, %{title: "Existing handoff"})

    existing_brief = "Take ownership of the existing item."

    assert {:ok, %{created: false, wakeScheduled: true, workItem: existing_item}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               handoff_call({:user, "carla"}, %{
                 work_item_id: existing.id,
                 delivery_owner_session_key: owner,
                 brief: existing_brief
               })
               |> Map.put(:firehose_hub, hub)
             )

    assert existing_item.id == existing.id
    assert existing_item.title == existing.title
    assert existing_item.deliveryOwnerSessionKey == owner

    updated_notice =
      drain_firehose_notices(hub)
      |> Enum.find(&(&1["class"] == "work_item.updated"))

    assert updated_notice
    assert updated_notice["payload"]["id"] == existing.id
    assert updated_notice["payload"]["holders"] == [owner]
    assert updated_notice["payload"]["started"] == true
    assert updated_notice["payload"]["attestCounts"] == %{}
    assert updated_notice["payload"]["verdictCounts"] == %{}
    assert updated_notice["payload"]["effectiveCommitRefs"] == []
    assert updated_notice["payload"]["landings"] == []

    existing_detail = get(ctx, {:user, "carla"}, existing.id).workItem
    assert updated_notice["payload"]["rowVersion"] == existing_detail.rowVersion
    assert updated_notice["payload"]["landings"] == existing_detail.landings

    assert {:ok, [[^owner, existing_prompt, "pending"]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,prompt,state FROM wakes WHERE work_item_id=?1 AND prompt LIKE 'Delivery-owner handoff for work item %'",
               [existing.id]
             )

    assert existing_prompt =~ existing_brief

    assert %{created: false, wakeScheduled: true} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-handoff",
               handoff_call({:user, "carla"}, %{
                 work_item_id: existing.id,
                 delivery_owner_session_key: owner,
                 brief: existing_brief
               })
             )

    for item <- [new_item, existing_item] do
      assert {:ok, [[card_id, ^owner, "carla", "coordination"]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT a.id,a.holderKey,a.openedByUser,e.effectKind
                 FROM assignments a JOIN assignment_effects e ON e.assignmentId=a.id
                 WHERE a.workItemId=?1 AND a.state='open'
                 """,
                 [item.id]
               )

      assert {:ok, [[count]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE work_item_id=?1 AND assignmentId=?2 AND prompt LIKE 'Delivery-owner handoff for work item %'",
                 [item.id, card_id]
               )

      assert count >= 1
    end
  end

  test "handoff validates a named card and skips cards for parked or closed work", ctx do
    principal = {:user, "carla"}
    owner = ctx.other.session_key
    item = create(ctx, principal, %{title: "Use a named card"})
    wrong = assign(ctx, ctx.holder.session_key, "Former holder", item.id)
    right = assign(ctx, owner, "Existing work", item.id)
    params = %{work_item_id: item.id, delivery_owner_session_key: owner, brief: "Take custody."}

    assert %{code: "handoff_assignment_required"} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-handoff",
               handoff_call(principal, Map.put(params, :assignment_id, wrong.id))
             )

    assert get(ctx, principal, item.id).workItem.deliveryOwnerSessionKey == nil

    assert %{workItem: %{deliveryOwnerSessionKey: ^owner}} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-handoff",
               handoff_call(principal, Map.put(params, :assignment_id, right.id))
             )

    assert {:ok, [[2]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])

    for {verb, reason} <- [{"work-item-close", "canceled"}, {"work-item-icebox", "Parked"}] do
      item = create(ctx, principal, %{title: "Park work"})

      assert %{ok: true} =
               WorkItems.__handle__(
                 ctx.db,
                 verb,
                 call(verb, principal, %{work_item_id: item.id, reason: reason})
               )

      assert %{workItem: %{deliveryOwnerSessionKey: ^owner}} =
               WorkItems.__handle__(
                 ctx.db,
                 "work-item-handoff",
                 handoff_call(principal, %{params | work_item_id: item.id})
               )

      assert {:ok, [[0]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])
    end
  end

  test "handoff input refusals say which selector or field to correct", ctx do
    owner = ctx.other.session_key

    assert %{code: "invalid_handoff", message: selector_error} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-handoff",
               handoff_call({:user, "carla"}, %{
                 delivery_owner_session_key: owner,
                 brief: "A complete brief."
               })
             )

    assert selector_error =~ "exactly one of workItemId or title"

    assert %{code: "invalid_handoff", message: id_error} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-handoff",
               handoff_call({:user, "carla"}, %{
                 work_item_id: "  ",
                 delivery_owner_session_key: owner,
                 brief: "A complete brief."
               })
             )

    assert id_error =~ "workItemId must be a non-blank work-item identifier"

    assert %{code: "invalid_handoff_brief", message: brief_error} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-handoff",
               handoff_call({:user, "carla"}, %{
                 title: "New item",
                 delivery_owner_session_key: owner,
                 brief: "   "
               })
             )

    assert brief_error =~ "brief must be valid non-blank UTF-8 text"
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM work_items")
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
  end

  test "handoff refusals identify invalid owner input and required authority", ctx do
    invalid_owner =
      handoff_call({:user, "carla"}, %{
        title: "Invalid handoff",
        delivery_owner_session_key: "missing-office",
        brief: "A complete brief."
      })

    assert %{code: "unknown_delivery_owner", message: owner_error} =
             WorkItems.__handle__(ctx.db, "work-item-handoff", invalid_owner)

    assert owner_error =~ "does not exist"
    assert owner_error =~ "correct deliveryOwnerSessionKey to an active session"
    refute owner_error =~ "work-item-handoff"

    process_call =
      handoff_call({:process, "scheduler"}, %{
        title: "Handoff without an owner",
        delivery_owner_session_key: "holder",
        brief: "A complete brief."
      })

    assert %{code: "owner_required", message: authority_error} =
             WorkItems.__handle__(ctx.db, "work-item-handoff", process_call)

    assert authority_error =~ "ownerUserId is required"
    refute authority_error =~ "--work-item"
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM work_items")
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
  end

  test "handoff refuses an unknown work item and identifies its ID", ctx do
    work_item_id = "wi_missing_handoff"

    request =
      handoff_call({:user, "carla"}, %{
        work_item_id: work_item_id,
        delivery_owner_session_key: ctx.holder.session_key,
        brief: "A complete brief."
      })
      |> Map.put(:session_key, ctx.holder.session_key)

    assert {:error, %{code: "unknown_work_item", message: message}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, request)

    assert message =~ work_item_id
  end

  test "handoff wake failure rolls back both new and existing item state", ctx do
    existing = create(ctx, {:user, "carla"}, %{title: "Atomic existing handoff"})

    assert %{deliveryOwnerSessionKey: "holder"} =
             update(ctx, {:user, "carla"}, existing.id, %{
               delivery_owner_session_key: "holder"
             })

    assert :ok =
             DB.execute(ctx.db, """
             CREATE TRIGGER refuse_delivery_handoff_prompt
             BEFORE INSERT ON wakes
             WHEN NEW.prompt LIKE 'Delivery-owner handoff for work item %'
             BEGIN SELECT RAISE(ABORT, 'handoff prompt refused'); END
             """)

    assert {:ok, [item_before]} =
             DB.query(
               ctx.db,
               "SELECT wi.*,versions.rowVersion FROM work_items wi JOIN work_item_versions versions ON versions.workItemId=wi.id WHERE wi.id=?1",
               [existing.id]
             )

    assert {:ok, [[wakes_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    assert {:error, %{code: "server_error"}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               handoff_call({:user, "carla"}, %{
                 title: "Rolled-back new handoff",
                 delivery_owner_session_key: ctx.other.session_key,
                 brief: "This handoff must leave no card or wake."
               })
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM work_items WHERE title='Rolled-back new handoff'"
             )

    assert {:error, %{code: "server_error"}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               handoff_call({:user, "carla"}, %{
                 work_item_id: existing.id,
                 delivery_owner_session_key: ctx.other.session_key,
                 brief: "This handoff must preserve the former owner."
               })
             )

    assert {:ok, [^item_before]} =
             DB.query(
               ctx.db,
               "SELECT wi.*,versions.rowVersion FROM work_items wi JOIN work_item_versions versions ON versions.workItemId=wi.id WHERE wi.id=?1",
               [existing.id]
             )

    assert {:ok, [[^wakes_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [
               existing.id
             ])
  end

  test "Proof 1: an item created during a running turn carries that seq with known = 1; created with no running turn carries NULL with known = 1",
       ctx do
    {running_seq, owner_lease} = running_turn!(ctx.db, "holder")
    during = create(ctx, {:session, "holder"}, %{title: "During turn"})

    assert {:ok, [[^running_seq, 1]]} =
             creation_context(ctx.db, during.id)

    :ok = Ledger.finish(ctx.db, running_seq, "delivered", nil, owner_lease: owner_lease)
    idle = create(ctx, {:session, "holder"}, %{title: "No running turn"})

    assert {:ok, [[nil, 1]]} = creation_context(ctx.db, idle.id)
  end

  test "Proof 3: a bracket-turn create (jobRef, no assignment) stamps the turn", ctx do
    {running_seq, _owner_lease} = running_turn!(ctx.db, "holder", job_ref: "wi_bracket")
    item = create(ctx, {:session, "holder"}, %{title: "Bracket create"})

    assert {:ok, [[^running_seq, nil, "wi_bracket"]]} =
             DB.query(
               ctx.db,
               """
               SELECT w.createdInTurnSeq, t.assignmentId, t.jobRef
               FROM work_items AS w
               JOIN turns AS t ON t.seq = w.createdInTurnSeq
               WHERE w.id = ?1
               """,
               [item.id]
             )
  end

  test "Proof 5: a cancel-then-arriving create lands known = 1, seq = NULL", ctx do
    {running_seq, owner_lease} = running_turn!(ctx.db, "holder")
    :ok = Ledger.finish(ctx.db, running_seq, "canceled", nil, owner_lease: owner_lease)

    item = create(ctx, {:session, "holder"}, %{title: "Arrived after cancel"})

    assert {:ok, [[nil, 1]]} = creation_context(ctx.db, item.id)
  end

  test "update implements the complete PATCH matrix", ctx do
    assert %{code: "unknown_work_item"} = update(ctx, {:process, "cron"}, "missing", %{})
    assert %{code: "principal_required"} = update(ctx, nil, "missing", %{})
    assert %{code: "unknown_work_item"} = update(ctx, {:user, "carla"}, "missing", %{})

    unpinned = create(ctx, {:user, "carla"}, %{title: "Original"})
    assert %{code: "invalid_title"} = update(ctx, {:user, "carla"}, unpinned.id, %{title: " "})

    assert %{code: "invalid_spec_ref"} =
             update(ctx, {:user, "carla"}, unpinned.id, %{spec_ref_name: "spec.md"})

    assert %{code: "invalid_spec_ref"} =
             update(ctx, {:user, "carla"}, unpinned.id, %{spec_ref_sha256: @sha})

    noop = update(ctx, {:user, "carla"}, unpinned.id, %{})
    assert noop == unpinned
    assert update(ctx, {:user, "carla"}, unpinned.id, %{}) == noop

    assert %{code: "invalid_is_bug"} =
             update(ctx, {:user, "carla"}, unpinned.id, %{is_bug: nil})

    bug = update(ctx, {:user, "carla"}, unpinned.id, %{is_bug: true})
    assert bug.isBug
    refute update(ctx, {:user, "carla"}, unpinned.id, %{is_bug: false}).isBug

    pinned =
      update(ctx, {:user, "carla"}, unpinned.id, %{
        spec_ref_name: "spec.md",
        spec_ref_sha256: @sha
      })

    assert pinned.title == "Original"
    assert pinned.specRefName == "spec.md"
    assert pinned.specRefSha256 == @sha

    repinned = update(ctx, {:user, "carla"}, pinned.id, %{spec_ref_sha256: @sha2})
    assert repinned.specRefName == "spec.md"
    assert repinned.specRefSha256 == @sha2

    titled = update(ctx, {:user, "carla"}, pinned.id, %{title: "Retitled"})
    assert titled.title == "Retitled"
    assert titled.specRefName == "spec.md"
    assert titled.specRefSha256 == @sha2
    assert update(ctx, {:user, "carla"}, pinned.id, %{title: "Retitled"}) == titled

    reprioritized = update(ctx, {:user, "carla"}, pinned.id, %{priority: 6})
    assert reprioritized.priority == 6

    inherited = assign(ctx, "holder", "priority inheritance", pinned.id)
    assert inherited.priority == 6

    assert %{code: "invalid_priority"} =
             update(ctx, {:user, "carla"}, pinned.id, %{priority: 10})

    combined =
      update(ctx, {:user, "carla"}, pinned.id, %{
        title: "Combined",
        spec_ref_name: "combined.md",
        spec_ref_sha256: @sha,
        priority: 3
      })

    assert combined.title == "Combined"
    assert combined.specRefName == "combined.md"
    assert combined.specRefSha256 == @sha
    assert combined.priority == 3

    assert %{code: "invalid_spec_ref"} =
             update(ctx, {:user, "carla"}, pinned.id, %{
               spec_ref_name: nil,
               spec_ref_sha256: @sha
             })

    cleared = update(ctx, {:user, "carla"}, pinned.id, %{spec_ref_name: nil})
    assert cleared.specRefName == nil
    assert cleared.specRefSha256 == nil

    # The metadata doorbell (observability-v1 §work_item_events, kind="metadata")
    # fires on a real metadata change and is silent on a no-op. observability-v1
    # OWNS this doorbell; work-item-v1 §Mutability flags the card-refresh need.
    change_call =
      update_call({:user, "carla"}, pinned.id, %{title: "Retitled again"})
      |> Map.put(:on_work_item_change, fn _, _ -> send(self(), :work_item_change) end)

    assert WorkItems.__handle__(ctx.db, "work-item-update", change_call).title ==
             "Retitled again"

    assert_received :work_item_change

    noop_call =
      update_call({:user, "carla"}, pinned.id, %{title: "Retitled again"})
      |> Map.put(:on_work_item_change, fn _, _ -> send(self(), :work_item_change) end)

    assert WorkItems.__handle__(ctx.db, "work-item-update", noop_call).title ==
             "Retitled again"

    refute_received :work_item_change
  end

  test "gateway serializes concurrent full re-pins without a torn governing-spec pair", ctx do
    item =
      create(ctx, {:user, "carla"}, %{
        title: "Concurrent current-spec pin",
        spec_ref_name: "initial.md",
        spec_ref_sha256: @sha
      })

    parent = self()

    tasks =
      for {name, sha} <- [{"first.md", @sha}, {"second.md", @sha2}] do
        Task.async(fn ->
          send(parent, {:update_ready, self()})

          receive do
            :apply_update ->
              ctx.handlers["work-item-update"].(
                update_call({:user, "carla"}, item.id, %{
                  spec_ref_name: name,
                  spec_ref_sha256: sha
                })
              )
          end
        end)
      end

    task_pids =
      for _ <- tasks do
        assert_receive {:update_ready, pid}
        pid
      end

    Enum.each(task_pids, &send(&1, :apply_update))
    results = Task.await_many(tasks)

    expected = MapSet.new([{"first.md", @sha}, {"second.md", @sha2}])
    returned = MapSet.new(results, &{&1.specRefName, &1.specRefSha256})
    assert returned == expected

    current = get(ctx, {:user, "carla"}, item.id).workItem
    assert MapSet.member?(expected, {current.specRefName, current.specRefSha256})
  end

  test "body sidecar preserves exact text, spec reference, attribution, and empty versus absent",
       ctx do
    legacy = create(ctx, {:user, "carla"}, %{title: "Legacy"})

    pinned =
      create(ctx, {:user, "carla"}, %{
        title: "Body",
        spec_ref_name: "spec.md",
        spec_ref_sha256: @sha
      })

    assert get(ctx, {:user, "carla"}, legacy.id).workItem.body == nil

    assert %{body: nil, bodyUpdatedByUser: nil, bodyUpdatedBySession: nil, bodyUpdatedAt: nil} =
             get(ctx, {:user, "carla"}, legacy.id).workItem

    text = "  Scope\n✓ \"ship\"\n"

    %{workItem: updated, bodyUpdate: descriptor} =
      update(ctx, {:session, ctx.holder.session_key}, pinned.id, %{body: text})

    refute Map.has_key?(updated, :body)
    assert descriptor.state == "present"
    assert descriptor.updatedBySession == ctx.holder.session_key
    assert descriptor.updatedByUser == nil
    assert updated.specRefName == "spec.md"
    assert updated.specRefSha256 == @sha

    max_body = String.duplicate("x", 65_536)
    max_result = update(ctx, {:user, "carla"}, pinned.id, %{body: max_body})
    assert max_result.bodyUpdate.byteLength == 65_536
    assert get(ctx, {:user, "carla"}, pinned.id).workItem.body == max_body

    assert %{code: "invalid_body"} =
             update(ctx, {:user, "carla"}, pinned.id, %{body: String.duplicate("y", 65_537)})

    assert get(ctx, {:user, "carla"}, pinned.id).workItem.body == max_body

    assert %{code: "invalid_body"} =
             update(ctx, {:user, "carla"}, pinned.id, %{body: <<255>>})

    reapplied = update(ctx, {:user, "carla"}, pinned.id, %{body: text})
    detail = get(ctx, {:user, "carla"}, pinned.id).workItem
    assert detail.body == text
    assert detail.specRefName == "spec.md"
    assert detail.specRefSha256 == @sha

    assert %{workItems: listed} = list(ctx, {:user, "carla"})
    refute Enum.any?(listed, &Map.has_key?(&1, :body))

    same = update(ctx, {:user, "carla"}, pinned.id, %{body: text})
    assert same.bodyUpdate.changed == false
    assert same.bodyUpdate.updatedAt == reapplied.bodyUpdate.updatedAt

    empty = update(ctx, {:user, "carla"}, pinned.id, %{body: ""})
    assert empty.bodyUpdate.state == "present"
    assert get(ctx, {:user, "carla"}, pinned.id).workItem.body == ""
    cleared = update(ctx, {:user, "carla"}, pinned.id, %{clear_body: true})
    assert cleared.bodyUpdate.state == "absent"
    assert cleared.bodyUpdate.updatedByUser == "carla"
    assert get(ctx, {:user, "carla"}, pinned.id).workItem.body == nil
    assert cleared.workItem.specRefName == "spec.md"
    assert cleared.workItem.specRefSha256 == @sha
  end

  test "body updates leave every work-item lifecycle state and disposition reason unchanged",
       ctx do
    open = create(ctx, {:user, "carla"}, %{title: "Open body"})
    iceboxed = create(ctx, {:user, "carla"}, %{title: "Iceboxed body"})
    closed = create(ctx, {:user, "carla"}, %{title: "Closed body"})
    failed = create(ctx, {:user, "carla"}, %{title: "Failed body"})

    assert %{ok: true} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-icebox",
               call("work-item-icebox", {:user, ctx.holder.owner_user_id}, %{
                 work_item_id: iceboxed.id,
                 reason: "paused for review"
               })
             )

    assert %{ok: true} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-close",
               call("work-item-close", {:user, "carla"}, %{work_item_id: closed.id})
             )

    assert %{ok: true} =
             WorkItems.__handle__(
               ctx.db,
               "work-item-fail",
               call("work-item-fail", {:user, "carla"}, %{
                 work_item_id: failed.id,
                 reason: "body lifecycle fixture"
               })
             )

    for {item, state, fail_reason} <- [
          {open, "open", nil},
          {iceboxed, "iceboxed", "paused for review"},
          {closed, "closed", nil},
          {failed, "failed", "body lifecycle fixture"}
        ] do
      before = get(ctx, {:user, "carla"}, item.id).workItem
      assert before.state == state
      assert before.failReason == fail_reason

      assert %{workItem: updated, bodyUpdate: %{state: "present"}} =
               update(ctx, {:user, "carla"}, item.id, %{body: "body for #{state}"})

      assert updated.state == state
      assert updated.failReason == fail_reason
    end
  end

  test "raw metadata patches preserve the flat response and an existing body", ctx do
    item =
      create(ctx, {:user, "carla"}, %{
        title: "Metadata with body",
        spec_ref_name: "before.md",
        spec_ref_sha256: @sha
      })

    body = "body-stays-byte-exact-✓"
    _ = update(ctx, {:session, ctx.holder.session_key}, item.id, %{body: body})
    before = get(ctx, {:user, "carla"}, item.id).workItem

    metadata_result =
      update(ctx, {:user, "carla"}, item.id, %{
        title: "Updated metadata",
        is_bug: true,
        spec_ref_name: "after.md",
        spec_ref_sha256: @sha2,
        priority: 3
      })

    assert Enum.sort(Map.keys(metadata_result)) == Enum.sort(Map.keys(item))
    refute Map.has_key?(metadata_result, :body)

    after_update = get(ctx, {:user, "carla"}, item.id).workItem
    assert after_update.body == body
    assert after_update.bodyUpdatedBySession == ctx.holder.session_key
    assert after_update.bodyUpdatedByUser == nil
    assert after_update.bodyUpdatedAt == before.bodyUpdatedAt
    assert after_update.title == "Updated metadata"
    assert after_update.isBug
    assert after_update.specRefName == "after.md"
    assert after_update.specRefSha256 == @sha2
    assert after_update.priority == 3
  end

  test "body changes ring the metadata doorbell once and no-op body writes stay silent", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Doorbell"})
    notify = fn _, _ -> send(self(), :body_change) end

    changed =
      update_call({:user, "carla"}, item.id, %{body: "body"})
      |> Map.put(:on_work_item_change, notify)

    assert %{bodyUpdate: %{changed: true}} =
             WorkItems.__handle__(ctx.db, "work-item-update", changed)

    assert_received :body_change

    noop =
      update_call({:user, "carla"}, item.id, %{body: "body"})
      |> Map.put(:on_work_item_change, notify)

    assert %{bodyUpdate: %{changed: false}} =
             WorkItems.__handle__(ctx.db, "work-item-update", noop)

    refute_received :body_change
  end

  test "dispatched body update and read return text while their audits stay content-free", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Audit detail"})
    sentinel = "actual-work-item-body-secret-#{System.unique_integer([:positive])}"

    assert {:ok, %{workItem: updated, bodyUpdate: descriptor}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               update_call({:user, "carla"}, item.id, %{body: sentinel})
             )

    refute Map.has_key?(updated, :body)
    assert descriptor.state == "present"

    {:ok, [[update_payload]]} =
      DB.query(
        ctx.db,
        "SELECT payload FROM events WHERE verb='work-item-update' ORDER BY id DESC LIMIT 1"
      )

    refute update_payload =~ sentinel
    assert update_payload =~ "bodyUpdate"
    assert update_payload =~ descriptor.sha256

    assert {:ok, %{workItem: %{body: ^sentinel} = detail}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, get_call({:user, "carla"}, item.id))

    assert detail.bodyUpdatedByUser == "carla"

    {:ok, [[get_payload]]} =
      DB.query(
        ctx.db,
        "SELECT payload FROM events WHERE verb='work-item-get' ORDER BY id DESC LIMIT 1"
      )

    refute get_payload =~ sentinel
    refute get_payload =~ "bodyUpdatedByUser"
    refute get_payload =~ "bodyUpdatedBySession"
    refute get_payload =~ "bodyUpdatedAt"
    # Read audits now retain only identity and verb, without result descriptors.
    assert get_payload == "null"
  end

  test "body updates remain serialized under concurrent writers", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Concurrent body"})
    parent = self()

    first =
      Task.async(fn ->
        update_call({:user, "carla"}, item.id, %{body: "first-body"})
        |> Map.put(:on_work_item_change, fn _, _ ->
          send(parent, :first_committed)

          receive do
            :release_first -> :ok
          end
        end)
        |> then(&WorkItems.__handle__(ctx.db, "work-item-update", &1))
      end)

    assert_receive :first_committed

    second =
      Task.async(fn ->
        update_call({:user, "carla"}, item.id, %{body: "second-body"})
        |> Map.put(:on_work_item_change, fn _, _ -> send(parent, :second_committed) end)
        |> then(&WorkItems.__handle__(ctx.db, "work-item-update", &1))
      end)

    assert_receive :second_committed
    assert %{bodyUpdate: %{changed: true}} = Task.await(second)
    send(first.pid, :release_first)
    assert %{bodyUpdate: %{changed: true}} = Task.await(first)
    assert get(ctx, {:user, "carla"}, item.id).workItem.body == "second-body"
  end

  test "accepted dispositions never audit a body sentinel", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Disposition"})
    sentinel = "disposition-body-secret"
    _ = update(ctx, {:user, "carla"}, item.id, %{body: sentinel})

    assert {:ok, %{ok: true, workItem: work_item}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               call("work-item-close", {:user, "carla"}, %{work_item_id: item.id})
             )

    refute Map.has_key?(work_item, :body)

    {:ok, rows} = DB.query(ctx.db, "SELECT payload FROM events WHERE verb='work-item-close'")
    refute Enum.any?(rows, fn [payload] -> payload =~ sentinel end)
  end

  test "body updates reject metadata combinations and invalid sizes", ctx do
    item =
      create(ctx, {:user, "carla"}, %{
        title: "Body",
        spec_ref_name: "spec.md",
        spec_ref_sha256: @sha
      })

    assert %{code: "invalid_body_patch"} =
             update(ctx, {:user, "carla"}, item.id, %{body: "x", title: "Nope"})

    assert %{code: "invalid_body"} =
             update(ctx, {:user, "carla"}, item.id, %{body: String.duplicate("x", 65_537)})

    assert get(ctx, {:user, "carla"}, item.id).workItem.body == nil
    assert get(ctx, {:user, "carla"}, item.id).workItem.specRefSha256 == @sha
  end

  test "get and list return deterministic eras, aspects, and ordering", ctx do
    law_root =
      Path.join(System.tmp_dir!(), "work-item-terminal-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(law_root) end)
    Tightbeam.TerminalReactionFixture.load!(law_root, Map.keys(ctx.handlers))

    assert %{workItems: []} = list(ctx, {:user, "carla"})
    assert %{code: "unknown_work_item"} = get(ctx, {:user, "carla"}, "missing")

    first = create(ctx, {:user, "carla"}, %{title: "First"})
    assert %{workItem: detail, assignments: []} = get(ctx, {:session, "holder"}, first.id)

    assert Map.drop(detail, [
             :body,
             :bodyUpdatedByUser,
             :bodyUpdatedBySession,
             :bodyUpdatedAt,
             :holders,
             :started,
             :attestCounts,
             :verdictCounts,
             :effectiveCommitRefs,
             :landings
           ]) ==
             Map.drop(first, [
               :holders,
               :started,
               :attestCounts,
               :verdictCounts,
               :effectiveCommitRefs,
               :landings
             ])

    assert detail.body == nil
    second = create(ctx, {:user, "carla"}, %{title: "Second"})
    {:ok, _} = DB.query(ctx.db, "UPDATE work_items SET createdAt = 99")

    assert %{workItems: work_items} = list(ctx, {:user, "carla"})
    assert Enum.map(work_items, & &1.id) == Enum.sort([first.id, second.id], :desc)

    era = assign(ctx, "holder", "era", first.id)
    revoked = Assignments.__handle__(ctx.db, "revoke-assignment", revoke_call(era.id))
    assert revoked.state == "closed"
    # Closure stores the terminal report and slate even when its owner has no
    # personal recipient for the terminal notice.
    assert {:ok, [[notice_id, "canceled", nil, due_at, canceled_at, item_id, "pending"]]} =
             DB.query(
               ctx.db,
               """
               SELECT notice.wakeId,notice.state,notice.firedAt,notice.dueAt,notice.canceledAt,
                      wi.id,slate.state
               FROM wakes notice
               JOIN work_items wi ON wi.id=notice.work_item_id
               JOIN wakes slate ON slate.wakeId=wi.slateWakeId
               WHERE notice.assignmentId=?1 AND notice.obligationRef=?2
               """,
               [era.id, "terminal-child-owner-notification:" <> era.id]
             )

    assert canceled_at == due_at

    assert {:ok,
            [
              [
                "process",
                "tightbeam:wake-scheduler",
                "target_unresolvable",
                "scheduler_delivery",
                ^notice_id,
                "no_replacement"
              ]
            ]} =
             DB.query(
               ctx.db,
               "SELECT requesterKind,requesterId,reasonKind,causalSourceKind,causalSourceId,outcomeKind FROM wake_cancellations WHERE wakeId=?1",
               [notice_id]
             )

    assert Enum.count(Tightbeam.EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "wake_undeliverable" and event.subject == notice_id
           end) == 1

    assert {:ok, [["pending", "undelivered"]]} =
             DB.query(
               ctx.db,
               "SELECT status,json_extract(result,'$.delivery') FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
               [notice_id]
             )

    assert item_id == first.id
    restaffed = assign(ctx, "other-holder", "restaffed", first.id)
    aspect = assign(ctx, "holder", "aspect", first.id)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE assignments SET openedAt = 123 WHERE workItemId = ?1", [first.id])

    detail = get(ctx, {:user, "carla"}, first.id)

    assert Enum.map(detail.assignments, & &1.id) ==
             Enum.sort([era.id, restaffed.id, aspect.id], :desc)

    assert Enum.count(detail.assignments, &(&1.state == "open")) == 2
    assert Enum.count(detail.assignments, &(&1.state == "closed")) == 1
    assert detail.workItem.holders == ["holder", "other-holder"]
    assert detail.workItem.started == true

    listed_item =
      list(ctx, {:user, "carla"}).workItems
      |> Enum.find(&(&1.id == first.id))

    assert listed_item.holders == detail.workItem.holders
    assert listed_item.started == detail.workItem.started
    assert listed_item.attestCounts == detail.workItem.attestCounts
    assert listed_item.verdictCounts == detail.workItem.verdictCounts
    assert listed_item.effectiveCommitRefs == detail.workItem.effectiveCommitRefs
    assert listed_item.landings == detail.workItem.landings
  end

  test "detail and page reads summarize holders, started state, raw evidence, and effective commits",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Summary fields"})

    initial = get(ctx, {:user, "carla"}, item.id).workItem
    assert initial.holders == []
    assert initial.started == false
    assert initial.attestCounts == %{}
    assert initial.verdictCounts == %{}
    assert initial.effectiveCommitRefs == []
    assert initial.landings == []

    first = assign(ctx, "holder", "First", item.id)
    second = assign(ctx, "other-holder", "Second", item.id)
    third = assign(ctx, "holder", "Third", item.id)

    assert %{attest: %{kind: "progress"}} =
             file_attest(ctx, {:session, "holder"}, first.id, %{kind: "progress", note: "one"})

    assert %{attest: %{kind: "progress"}} =
             file_attest(ctx, {:session, "other-holder"}, second.id, %{
               kind: "progress",
               note: "two"
             })

    assert %{attest: %{kind: "verdict", verdictKind: "future-vocabulary"}} =
             file_attest(ctx, {:session, "holder"}, first.id, %{
               kind: "verdict",
               verdict_kind: "future-vocabulary"
             })

    assert %{attest: %{kind: "verdict", verdictKind: "reviewed-clean"}} =
             file_attest(ctx, {:session, "holder"}, third.id, %{
               kind: "verdict",
               verdict_kind: "reviewed-clean"
             })

    ref_a = %{"repo" => "repo-a", "commit" => "c1"}
    ref_b = %{"repo" => "repo-a", "commit" => "c2"}
    ref_c = %{"repo" => "repo-a", "commit" => "c3"}
    insert_attest_refs(ctx.db, first.id, "holder", [[ref_b], [ref_a]])
    insert_attest_refs(ctx.db, second.id, "other-holder", [[ref_c, ref_a]])

    detail = get(ctx, {:user, "carla"}, item.id).workItem
    assert detail.holders == ["holder", "other-holder"]
    assert detail.started == true
    assert detail.attestCounts == %{"completion" => 3, "progress" => 2, "verdict" => 2}
    assert detail.verdictCounts == %{"future-vocabulary" => 1, "reviewed-clean" => 1}
    assert detail.effectiveCommitRefs == [ref_a, ref_b, ref_c]
    assert detail.landings == []

    page =
      StateResources.query_work_item_page(
        ctx.db,
        %{},
        %{rest_principal: %{kind: "user", id: "carla", is_admin: false}},
        :earliest,
        10
      )

    page_item = Enum.find(page.rows, &(&1.id == item.id))
    assert page_item.holders == detail.holders
    assert page_item.started == detail.started
    assert page_item.attest_counts == detail.attestCounts
    assert page_item.verdict_counts == detail.verdictCounts
    assert page_item.effective_commit_refs == detail.effectiveCommitRefs
    assert page_item.landings == detail.landings

    _ = Assignments.__handle__(ctx.db, "revoke-assignment", revoke_call(first.id))
    _ = Assignments.__handle__(ctx.db, "revoke-assignment", revoke_call(third.id))
    _ = Assignments.__handle__(ctx.db, "revoke-assignment", revoke_call(second.id))

    closed = get(ctx, {:user, "carla"}, item.id).workItem
    assert closed.holders == []
    assert closed.started == true
    assert closed.attestCounts == detail.attestCounts
    assert closed.verdictCounts == detail.verdictCounts
    assert closed.effectiveCommitRefs == detail.effectiveCommitRefs
    assert closed.landings == detail.landings

    page =
      StateResources.query_work_item_page(
        ctx.db,
        %{},
        %{rest_principal: %{kind: "user", id: "carla", is_admin: false}},
        :earliest,
        10
      )

    assert Enum.find(page.rows, &(&1.id == item.id)).holders == []
    assert Enum.find(page.rows, &(&1.id == item.id)).started == true
    assert Enum.find(page.rows, &(&1.id == item.id)).landings == []
  end

  if Code.ensure_loaded?(ConditionFacts) and
       function_exported?(ConditionFacts, :landings_for_commits, 2) do
    test "observed merges update each matching item and a later matching attest", ctx do
      alias Tightbeam.Firehose.Hub

      hub = start_supervised!({Hub, name: nil})

      :ok =
        Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

      merge_commit = String.duplicate("a", 40)
      head_commit = String.duplicate("b", 40)
      unrelated_commit = String.duplicate("c", 40)

      merge_item = create(ctx, {:user, "carla"}, %{title: "Merge commit association"})
      head_item = create(ctx, {:user, "carla"}, %{title: "Head commit association"})
      late_item = create(ctx, {:user, "carla"}, %{title: "Late commit association"})
      unrelated_item = create(ctx, {:user, "carla"}, %{title: "Unrelated commit"})

      merge_assignment = assign(ctx, "holder", "merge", merge_item.id, "evidence")
      head_assignment = assign(ctx, "other-holder", "head", head_item.id, "evidence")
      late_assignment = assign(ctx, "holder", "late", late_item.id, "evidence")

      unrelated_assignment =
        assign(ctx, "other-holder", "unrelated", unrelated_item.id, "evidence")

      assert %{attest: %{kind: "completion"}} =
               file_attest(ctx, {:session, "holder"}, merge_assignment.id, %{
                 kind: "completion",
                 note: "cites the merge commit",
                 commit_refs: [%{"repo" => "unrelated/repository", "commit" => merge_commit}]
               })

      assert %{attest: %{kind: "completion"}} =
               file_attest(ctx, {:session, "other-holder"}, head_assignment.id, %{
                 kind: "completion",
                 note: "cites the head commit",
                 commit_refs: [%{"repo" => "another/repository", "commit" => head_commit}]
               })

      assert %{attest: %{kind: "completion"}} =
               file_attest(ctx, {:session, "other-holder"}, unrelated_assignment.id, %{
                 kind: "completion",
                 note: "cites a different commit",
                 commit_refs: [%{"repo" => "Example/Repo", "commit" => unrelated_commit}]
               })

      before =
        Map.new([merge_item.id, head_item.id, late_item.id, unrelated_item.id], fn id ->
          {id, get(ctx, {:user, "carla"}, id).workItem}
        end)

      assert Enum.all?(before, fn {_id, row} -> row.landings == [] end)
      _ = drain_firehose_notices(hub)

      input = %{
        kind: "landing.observed-merge",
        scope: "Example/Repo#12",
        origin: "process:landing-watch",
        payload: %{
          "branch" => "main",
          "commit" => merge_commit,
          "headCommit" => head_commit
        },
        idempotency_key: "landing-record:Example/Repo#12:merged:#{merge_commit}"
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
               ConditionFacts.file_idempotent_with_effect(
                 ctx.db,
                 :work_item_summary_test_scheduler,
                 input,
                 call
               )

      landing_updates =
        drain_firehose_notices(hub)
        |> Enum.filter(&(&1["class"] == "work_item.updated"))

      assert Enum.map(landing_updates, & &1["payload"]["id"]) |> Enum.sort() ==
               Enum.sort([merge_item.id, head_item.id])

      expected_landing = %{
        "repository" => "Example/Repo",
        "branch" => "main",
        "commit" => merge_commit,
        "headCommit" => head_commit,
        "pullRequest" => 12
      }

      for item_id <- [merge_item.id, head_item.id] do
        previous = Map.fetch!(before, item_id)
        detail = get(ctx, {:user, "carla"}, item_id).workItem
        [landing] = detail.landings
        assert Map.drop(landing, ["observedAt"]) == expected_landing
        assert landing["observedAt"] > 0
        assert detail.rowVersion > previous.rowVersion

        notice = Enum.find(landing_updates, &(&1["payload"]["id"] == item_id))
        assert notice["payload"]["rowVersion"] == detail.rowVersion
        assert notice["payload"]["holders"] == detail.holders
        assert notice["payload"]["started"] == detail.started
        assert notice["payload"]["attestCounts"] == detail.attestCounts
        assert notice["payload"]["verdictCounts"] == detail.verdictCounts
        assert notice["payload"]["effectiveCommitRefs"] == detail.effectiveCommitRefs
        assert notice["payload"]["landings"] == detail.landings
      end

      matched_versions =
        Map.new(landing_updates, fn notice ->
          {notice["payload"]["id"], notice["payload"]["rowVersion"]}
        end)

      assert {%{kind: "landing.observed-merge"}, false} =
               ConditionFacts.file_idempotent_with_effect(
                 ctx.db,
                 :work_item_summary_test_scheduler,
                 input,
                 call
               )

      replay_notices = drain_firehose_notices(hub)
      refute Enum.any?(replay_notices, &(&1["class"] == "work_item.updated"))

      for item_id <- [merge_item.id, head_item.id] do
        detail = get(ctx, {:user, "carla"}, item_id).workItem
        assert detail.rowVersion == matched_versions[item_id]
      end

      page =
        StateResources.query_work_item_page(
          ctx.db,
          %{},
          %{rest_principal: %{kind: "user", id: "carla", is_admin: false}},
          :earliest,
          10
        )

      assert Enum.find(page.rows, &(&1.id == merge_item.id)).landings ==
               get(ctx, {:user, "carla"}, merge_item.id).workItem.landings

      late_call =
        call("attest", {:session, "holder"}, %{
          assignment_id: late_assignment.id,
          kind: "completion",
          note: "adds the already-observed head commit",
          commit_refs: [%{"repo" => "different/repository", "commit" => head_commit}]
        })
        |> Map.merge(%{firehose_in_txn: true, firehose_hub: hub})

      assert %{attest: %{kind: "completion"}} =
               Assignments.__handle__(ctx.db, "attest", late_call)

      late_notices = drain_firehose_notices(hub)
      late_update = Enum.find(late_notices, &(&1["class"] == "work_item.updated"))
      late_detail = get(ctx, {:user, "carla"}, late_item.id).workItem
      head_detail = get(ctx, {:user, "carla"}, head_item.id).workItem

      assert late_update["payload"]["landings"] == late_detail.landings
      assert late_update["payload"]["landings"] == head_detail.landings
      assert late_update["payload"]["rowVersion"] == late_detail.rowVersion
      refute Enum.any?(landing_updates, &(&1["payload"]["id"] == unrelated_item.id))

      on_exit(fn -> Hub.unregister(hub, self()) end)
    end
  end

  test "assignment and attest changes publish complete summary rows at the new row version",
       ctx do
    alias Tightbeam.Firehose.Hub

    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})
    item = create(ctx, {:user, "carla"}, %{title: "Summary notices"})
    before_version = get(ctx, {:user, "carla"}, item.id).workItem.rowVersion

    assignment_call =
      call("assign", {:user, "carla"}, %{
        subject: "Summary notice",
        work_item_id: item.id,
        effect_kind: "evidence"
      })
      |> Map.merge(%{
        session_key: "holder",
        target_role: nil,
        role_fallback: false,
        firehose_in_txn: true,
        firehose_hub: hub
      })

    assignment = Assignments.__handle__(ctx.db, "assign", assignment_call)
    assignment_notices = drain_firehose_notices(hub)
    assignment_update = Enum.find(assignment_notices, &(&1["class"] == "work_item.updated"))
    assert assignment_update
    assert assignment_update["payload"]["id"] == item.id
    assert assignment_update["payload"]["holders"] == ["holder"]
    assert assignment_update["payload"]["started"] == true
    assert assignment_update["payload"]["attestCounts"] == %{}
    assert assignment_update["payload"]["verdictCounts"] == %{}
    assert assignment_update["payload"]["effectiveCommitRefs"] == []
    assert assignment_update["payload"]["landings"] == []
    assert assignment_update["payload"]["rowVersion"] > before_version

    detail = get(ctx, {:user, "carla"}, item.id).workItem
    assert assignment_update["payload"]["rowVersion"] == detail.rowVersion
    assert assignment_update["payload"]["holders"] == detail.holders
    assert assignment_update["payload"]["started"] == detail.started
    assert assignment_update["payload"]["attestCounts"] == detail.attestCounts
    assert assignment_update["payload"]["verdictCounts"] == detail.verdictCounts
    assert assignment_update["payload"]["effectiveCommitRefs"] == detail.effectiveCommitRefs
    assert assignment_update["payload"]["landings"] == detail.landings

    attest_call =
      call("attest", {:session, "holder"}, %{
        assignment_id: assignment.id,
        kind: "progress",
        note: "Summary updated"
      })
      |> Map.merge(%{firehose_in_txn: true, firehose_hub: hub})

    assert %{attest: %{kind: "progress"}} = Assignments.__handle__(ctx.db, "attest", attest_call)
    attest_notices = drain_firehose_notices(hub)
    assert Enum.any?(attest_notices, &(&1["class"] == "attest.filed"))
    attest_update = Enum.find(attest_notices, &(&1["class"] == "work_item.updated"))
    assert attest_update
    assert attest_update["payload"]["attestCounts"] == %{"progress" => 1}
    assert attest_update["payload"]["rowVersion"] > assignment_update["payload"]["rowVersion"]

    detail = get(ctx, {:user, "carla"}, item.id).workItem
    assert attest_update["payload"]["rowVersion"] == detail.rowVersion
    assert attest_update["payload"]["holders"] == detail.holders
    assert attest_update["payload"]["started"] == detail.started
    assert attest_update["payload"]["attestCounts"] == detail.attestCounts
    assert attest_update["payload"]["verdictCounts"] == detail.verdictCounts
    assert attest_update["payload"]["effectiveCommitRefs"] == detail.effectiveCommitRefs
    assert attest_update["payload"]["landings"] == detail.landings

    completion_call =
      call("attest", {:session, "holder"}, %{
        assignment_id: assignment.id,
        kind: "completion",
        note: "Complete the summarized assignment"
      })
      |> Map.merge(%{firehose_in_txn: true, firehose_hub: hub})

    assert %{attest: %{kind: "completion"}} =
             Assignments.__handle__(ctx.db, "attest", completion_call)

    completion_update =
      drain_firehose_notices(hub)
      |> Enum.find(&(&1["class"] == "work_item.updated"))

    assert completion_update
    assert completion_update["payload"]["holders"] == []
    assert completion_update["payload"]["started"] == true

    assert completion_update["payload"]["attestCounts"] == %{
             "completion" => 1,
             "progress" => 1
           }

    assert completion_update["payload"]["verdictCounts"] == %{}
    assert completion_update["payload"]["effectiveCommitRefs"] == []
    assert completion_update["payload"]["landings"] == []
    assert completion_update["payload"]["rowVersion"] > attest_update["payload"]["rowVersion"]

    reopen_call =
      call("reopen-assignment", {:user, "carla"}, %{
        assignment_id: assignment.id,
        reason: "Continue summarized work"
      })
      |> Map.merge(%{firehose_in_txn: true, firehose_hub: hub})

    assert %{state: "open"} = Assignments.__handle__(ctx.db, "reopen-assignment", reopen_call)

    reopen_update =
      drain_firehose_notices(hub)
      |> Enum.find(&(&1["class"] == "work_item.updated"))

    assert reopen_update
    assert reopen_update["payload"]["holders"] == ["holder"]
    assert reopen_update["payload"]["started"] == true

    assert reopen_update["payload"]["attestCounts"] ==
             completion_update["payload"]["attestCounts"]

    assert reopen_update["payload"]["verdictCounts"] ==
             completion_update["payload"]["verdictCounts"]

    assert reopen_update["payload"]["effectiveCommitRefs"] == []
    assert reopen_update["payload"]["landings"] == []
    assert reopen_update["payload"]["rowVersion"] > completion_update["payload"]["rowVersion"]

    revoke_call =
      Map.merge(revoke_call(assignment.id), %{firehose_in_txn: true, firehose_hub: hub})

    assert %{state: "closed"} = Assignments.__handle__(ctx.db, "revoke-assignment", revoke_call)

    revoke_update =
      drain_firehose_notices(hub)
      |> Enum.find(&(&1["class"] == "work_item.updated"))

    assert revoke_update
    assert revoke_update["payload"]["holders"] == []
    assert revoke_update["payload"]["started"] == true

    assert revoke_update["payload"]["attestCounts"] ==
             completion_update["payload"]["attestCounts"]

    assert revoke_update["payload"]["verdictCounts"] ==
             completion_update["payload"]["verdictCounts"]

    assert revoke_update["payload"]["effectiveCommitRefs"] == []
    assert revoke_update["payload"]["landings"] == []
    assert revoke_update["payload"]["rowVersion"] > reopen_update["payload"]["rowVersion"]
  end

  test "retiring an assignment holder publishes the final work-item summary", ctx do
    alias Tightbeam.Firehose.Hub

    hub = start_supervised!({Hub, name: nil})
    item = create(ctx, {:user, "carla"}, %{title: "Retired holder summary"})
    assignment = assign(ctx, "holder", "Retire this assignment", item.id)
    before = get(ctx, {:user, "carla"}, item.id).workItem

    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    retirement_call =
      call("retire", {:session, "holder"}, %{idempotency_key: "retire-summary-holder"})
      |> Map.merge(%{session_key: "holder", firehose_in_txn: true, firehose_hub: hub})

    assert {:ok, result} = Dispatch.dispatch(ctx.db, ctx.handlers, retirement_call)
    assert "holder" in result.retired_session_keys

    summary_update =
      drain_firehose_notices(hub)
      |> Enum.find(&(&1["class"] == "work_item.updated"))

    assert summary_update
    assert summary_update["payload"]["id"] == item.id
    assert summary_update["payload"]["holders"] == []
    assert summary_update["payload"]["started"] == true
    assert summary_update["payload"]["attestCounts"] == %{}
    assert summary_update["payload"]["verdictCounts"] == %{}
    assert summary_update["payload"]["effectiveCommitRefs"] == []
    assert summary_update["payload"]["landings"] == []

    after_retirement = get(ctx, {:user, "carla"}, item.id).workItem
    assert summary_update["payload"]["rowVersion"] > before.rowVersion
    assert summary_update["payload"]["rowVersion"] == after_retirement.rowVersion

    assert %{state: "closed", outcome: "revoked"} =
             Assignments.__handle__(ctx.db, "assignment-get", %{
               principal: {:user, "carla"},
               params: %{assignment_id: assignment.id}
             })

    on_exit(fn -> Hub.unregister(hub, self()) end)
  end

  test "work-item and assignment lifecycles are independent", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Independent"})
    assignment = assign(ctx, "holder", "work", item.id)

    # Core item metadata is untouched by assignment closure; the summary and
    # row version reflect the changed assignment set.
    before_item = get(ctx, {:user, "carla"}, item.id).workItem
    _ = Assignments.__handle__(ctx.db, "revoke-assignment", revoke_call(assignment.id))
    after_item = get(ctx, {:user, "carla"}, item.id).workItem

    assert Map.take(after_item, [:id, :title, :specRefName, :specRefSha256, :ownerUserId, :state]) ==
             Map.take(before_item, [
               :id,
               :title,
               :specRefName,
               :specRefSha256,
               :ownerUserId,
               :state
             ])

    assert before_item.holders == ["holder"]
    assert after_item.holders == []
    assert after_item.started == true
    assert after_item.rowVersion > before_item.rowVersion

    before_assignment = row(ctx.db, "SELECT * FROM assignments WHERE id = ?1", assignment.id)
    _ = update(ctx, {:user, "carla"}, item.id, %{title: "Changed"})

    assert row(ctx.db, "SELECT * FROM assignments WHERE id = ?1", assignment.id) ==
             before_assignment
  end

  test "all four verbs emit one event and statutes can deny create", ctx do
    item = dispatch!(ctx, create_call({:user, "carla"}, %{title: "Events"}))
    dispatch!(ctx, update_call({:user, "carla"}, item.id, %{title: "Updated"}))
    dispatch!(ctx, get_call({:user, "carla"}, item.id))
    dispatch!(ctx, list_call({:user, "carla"}))

    assert {:ok, [[4]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM events WHERE kind = 'verb' AND verb LIKE 'work-item-%'"
             )

    base = Path.join(System.tmp_dir!(), "work-item-rules-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "identity/rules"))
    on_exit(fn -> File.rm_rf!(base) end)

    File.write!(Path.join(base, "identity/rules/deny.toml"), """
    [[rule]]
    archetypes = ["*"]
    name = "deny-work-item-create"
    verb = "work-item-create"
    text = "create denied"
    [[rule.deny_when]]
    fact = "caller.origin_class"
    op = "eq"
    value = "agent"
    """)

    Rules.load!(base, Map.keys(ctx.handlers))

    assert {:error, %{code: "rule_denied"}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               create_call({:session, "holder"}, %{title: "Denied"})
             )

    assert Map.has_key?(ctx.handlers, "work-item-update")
  end

  defp create(ctx, principal, params),
    do: WorkItems.__handle__(ctx.db, "work-item-create", create_call(principal, params))

  defp creation_context(db, work_item_id) do
    DB.query(
      db,
      "SELECT createdInTurnSeq, createdContextKnown FROM work_items WHERE id = ?1",
      [work_item_id]
    )
  end

  defp running_turn!(db, session_key, opts \\ []) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: "m_#{System.unique_integer([:positive])}",
        origin: "user:test",
        prompt: "create work",
        assignment_id: Keyword.get(opts, :assignment_id),
        job_ref: Keyword.get(opts, :job_ref)
      })

    assert {:ok, %{seq: ^seq, owner_lease: lease}} =
             Ledger.claim_next(db, session_key, "test-owner")

    {seq, lease}
  end

  defp update(ctx, principal, id, patch),
    do: WorkItems.__handle__(ctx.db, "work-item-update", update_call(principal, id, patch))

  defp get(ctx, principal, id),
    do: WorkItems.__handle__(ctx.db, "work-item-get", get_call(principal, id))

  defp list(ctx, principal),
    do: WorkItems.__handle__(ctx.db, "work-item-list", list_call(principal))

  defp create_call(principal, params), do: call("work-item-create", principal, params)
  defp handoff_call(principal, params), do: call("work-item-handoff", principal, params)
  defp get_call(principal, id), do: call("work-item-get", principal, %{work_item_id: id})
  defp list_call(principal), do: call("work-item-list", principal, %{})

  defp update_call(principal, id, patch),
    do: call("work-item-update", principal, Map.put(patch, :work_item_id, id))

  defp call(verb, principal, params) do
    %{
      verb: verb,
      origin: origin(principal),
      principal: principal,
      session_key: nil,
      supervision_interval_ms: 1_000,
      params: params
    }
  end

  defp assign(ctx, holder, subject, work_item_id, effect_kind \\ nil) do
    params = %{subject: subject, work_item_id: work_item_id}
    params = if is_nil(effect_kind), do: params, else: Map.put(params, :effect_kind, effect_kind)

    assignment_call =
      call("assign", {:user, "carla"}, params)
      |> Map.merge(%{session_key: holder, target_role: nil, role_fallback: false})

    Assignments.__handle__(ctx.db, "assign", assignment_call)
  end

  defp revoke_call(id),
    do:
      call("revoke-assignment", {:user, "carla"}, %{
        assignment_id: id,
        reason: "work item disposition"
      })

  test "best-effort callbacks log stage and failure class without item or callback data", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Callback diagnostics"})

    raise_call =
      update_call({:user, "carla"}, item.id, %{title: "Callback raise"})
      |> Map.put(:on_work_item_change, fn _, _ ->
        raise RuntimeError, "secret-callback-payload"
      end)

    raise_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{title: "Callback raise"} =
                 WorkItems.__handle__(ctx.db, "work-item-update", raise_call)
      end)

    assert raise_log =~
             "Work item on_work_item_change callback failed with exception (RuntimeError)"

    refute raise_log =~ "secret-callback-payload"
    refute raise_log =~ item.id

    exit_call =
      update_call({:user, "carla"}, item.id, %{title: "Callback exit"})
      |> Map.put(:on_work_item_change, fn _, _ ->
        exit({:timeout, {GenServer, :call, [:secret_server]}})
      end)

    exit_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{title: "Callback exit"} =
                 WorkItems.__handle__(ctx.db, "work-item-update", exit_call)
      end)

    assert exit_log =~ "Work item on_work_item_change callback failed (exit: timeout)"
    refute exit_log =~ "secret_server"
    refute exit_log =~ item.id

    throw_call =
      update_call({:user, "carla"}, item.id, %{title: "Callback throw"})
      |> Map.put(:on_work_item_change, fn _, _ ->
        throw({:bad_state, "secret-throw-data"})
      end)

    throw_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{title: "Callback throw"} =
                 WorkItems.__handle__(ctx.db, "work-item-update", throw_call)
      end)

    assert throw_log =~ "Work item on_work_item_change callback failed (throw: bad_state)"
    refute throw_log =~ "secret-throw-data"
    refute throw_log =~ item.id
  end

  defp file_attest(ctx, principal, assignment_id, attrs) do
    params = Map.merge(%{assignment_id: assignment_id}, attrs)
    Assignments.__handle__(ctx.db, "attest", call("attest", principal, params))
  end

  defp insert_attest_refs(db, assignment_id, session_key, refs_by_attest) do
    Enum.with_index(refs_by_attest, 1)
    |> Enum.each(fn {refs, index} ->
      assert {:ok, _} =
               DB.query(
                 db,
                 "INSERT INTO attests (id, assignmentId, kind, bySession, commitRefs, ts) VALUES (?1, ?2, 'completion', ?3, ?4, ?5)",
                 [
                   "att_summary_#{assignment_id}_#{index}",
                   assignment_id,
                   session_key,
                   JSON.encode!(refs),
                   index
                 ]
               )
    end)
  end

  defp drain_firehose_notices(hub, acc \\ []) do
    receive do
      {:firehose_notice, notice} ->
        Tightbeam.Firehose.Hub.delivered(hub, self())
        drain_firehose_notices(hub, [notice | acc])
    after
      250 -> Enum.reverse(acc)
    end
  end

  defp dispatch!(ctx, call) do
    assert {:ok, result} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    result
  end

  defp row(db, sql, id) do
    assert {:ok, [row]} = DB.query(db, sql, [id])
    row
  end

  defp origin({:session, session}), do: "agent:#{session}"
  defp origin({:user, user}), do: "user:#{user}"
  defp origin({:process, process}), do: "process:#{process}"
  defp origin(nil), do: "agent:declared"

  defp session(db, key, owner) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable"),
      host: "lab1"
    })
  end
end
