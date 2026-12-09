defmodule Tightbeam.CronWakeTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  setup do
    previous_wait_links = Application.get_env(:tightbeam, :wait_links_enabled)
    previous_compact = Application.get_env(:tightbeam, :compact_wake_writes)
    Application.put_env(:tightbeam, :wait_links_enabled, true)

    on_exit(fn ->
      if is_nil(previous_wait_links),
        do: Application.delete_env(:tightbeam, :wait_links_enabled),
        else: Application.put_env(:tightbeam, :wait_links_enabled, previous_wait_links)

      if is_nil(previous_compact),
        do: Application.delete_env(:tightbeam, :compact_wake_writes),
        else: Application.put_env(:tightbeam, :compact_wake_writes, previous_compact)
    end)

    :ok
  end

  alias Tightbeam.{
    Breathing,
    CronWake,
    DB,
    Gateway,
    Ledger,
    NoticeBatcher,
    Schema,
    WaitLinks,
    Wakes,
    WorkItems
  }

  alias Tightbeam.DB.Txn

  defmodule SchedulerProbe do
    use GenServer

    def start_link(test_pid),
      do: GenServer.start_link(__MODULE__, test_pid, name: Tightbeam.WakeScheduler)

    def init(test_pid), do: {:ok, test_pid}

    def handle_cast(msg, test_pid) do
      send(test_pid, {:scheduler_cast, msg})
      {:noreply, test_pid}
    end
  end

  defmodule OverloadedDB do
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, db}

    def handle_call({:transaction, _fun}, _from, db),
      do: {:reply, {:error, %DB.Overloaded{}}, db}

    def handle_call(request, _from, db), do: {:reply, GenServer.call(db, request), db}
  end

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)

    :ok =
      DB.execute(db, """
      INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',1,1);
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES('recipient','recipient','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1);
      """)

    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})
    lane = :"cron_lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})
    %{db: db, delivery_opts: [conn_registry: registry, lane_manager: lane]}
  end

  defp schedule(db, extra \\ %{}) do
    Wakes.schedule(
      db,
      Map.merge(
        %{
          session_key: "recipient",
          origin: "process:clock",
          prompt: "check progress",
          cron: "*/30 * * * *",
          class: "status-query"
        },
        extra
      )
    )
  end

  defp assert_eventually(fun, attempts \\ 200)
  defp assert_eventually(fun, 0), do: assert(fun.())

  defp assert_eventually(fun, attempts) do
    unless fun.() do
      Process.sleep(10)
      assert_eventually(fun, attempts - 1)
    end
  end

  defp local_ms(date, time) do
    [utc | _] = :calendar.local_time_to_universal_time_dst({date, time})
    (:calendar.datetime_to_gregorian_seconds(utc) - 62_167_219_200) * 1000
  end

  test "cron roots and each occurrence retain the supplied why", %{db: db} do
    reason = "Waiting for the scheduled check"
    wake = schedule(db, %{wait_reason: reason})

    assert Enum.find(CronWake.list_active(db), &(&1.wake_id == wake.wake_id)).wait_reason ==
             reason

    CronWake.fire_due(db, wake.due_at)

    assert {:ok, [[id]]} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE consumer='prompt' AND prompt='check progress'"
             )

    assert Wakes.get(db, id).wait_reason == reason
    assert Wakes.get(db, wake.wake_id).wait_reason == reason
  end

  test "R1.1 five-field cron supports half-hour, hourly, lists, ranges and steps" do
    at = local_ms({2026, 10, 16}, {10, 0, 0})
    assert CronWake.next_at("*/30 * * * *", at) == at + 30 * 60_000
    assert CronWake.next_at("0 * * * *", at) == at + 60 * 60_000
    assert CronWake.next_at("5,20-40/10 10-12 * * *", at) == at + 5 * 60_000

    assert CronWake.next_at("0 0 29 2 *", local_ms({2025, 3, 1}, {0, 0, 0})) ==
             local_ms({2028, 2, 29}, {0, 0, 0})

    assert CronWake.next_at("0 0 * * 0,7", local_ms({2026, 10, 16}, {0, 0, 0})) ==
             local_ms({2026, 10, 18}, {0, 0, 0})

    assert CronWake.next_at("0 0 17 * 0", local_ms({2026, 10, 16}, {0, 0, 0})) ==
             local_ms({2026, 10, 17}, {0, 0, 0})
  end

  test "R1.1 invalid and impossible schedules are rejected" do
    for invalid <- [
          nil,
          "",
          "* * * *",
          "60 * * * *",
          "*/0 * * * *",
          "9-1 * * * *",
          "x * * * *",
          "0 0 30 2 *"
        ] do
      refute CronWake.valid?(invalid)
    end
  end

  test "R1.1 wire and public wake handler accept cron and reject mixed triggers", %{db: db} do
    assert Tightbeam.Wire.Router.atomize_params_for_test("wake", %{
             "cron" => "0 * * * *",
             "assignmentId" => "asg_recurring"
           }) == %{cron: "0 * * * *", assignment_id: "asg_recurring"}

    handler = Gateway.handlers(%{db: db})["wake"]

    call = %{
      origin: "process:clock",
      principal: {:process, "clock"},
      session_key: "recipient",
      params: %{
        prompt: "check progress",
        cron: "0 * * * *",
        assignment_id: "asg_recurring"
      }
    }

    assert %{wake_id: id, state: "pending", class: "fyi"} = handler.(call)
    wake = Wakes.get(db, id)
    assert wake.due_at > System.system_time(:millisecond)
    assert wake.assignment_id == "asg_recurring"

    assert {:ok, [["0 * * * *"]]} =
             DB.query(db, "SELECT schedule FROM cron_wake_schedules WHERE wakeId=?1", [id])

    for params <- [
          %{cron: "bad"},
          %{cron: "0 * * * *", at: 1},
          %{cron: "0 * * * *", after_ms: 1},
          %{cron: "0 * * * *", condition_kind: "done"},
          %{cron: "0 * * * *", after_turn: true},
          %{cron: "0 * * * *", predicate: %{}},
          %{cron: "0 * * * *", assignment_id: "asg_recurring", replace_queued: true}
        ] do
      assert %{code: "invalid"} = handler.(%{call | params: Map.merge(call.params, params)})
    end
  end

  test "R1.2 repeated firings stay armed and enqueue distinct ordinary deliveries", ctx do
    wake = schedule(ctx.db)

    for _ <- 1..2 do
      {:ok, []} = DB.query(ctx.db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [wake.wake_id])
      CronWake.fire_due(ctx.db, System.system_time(:millisecond))
      assert %{state: "pending", due_at: next} = Wakes.get(ctx.db, wake.wake_id)
      assert next > System.system_time(:millisecond)
      Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond), ctx.delivery_opts)
      assert {:ok, turn} = Tightbeam.Ledger.claim_next(ctx.db, "recipient", "testhost")

      assert :ok =
               Tightbeam.Ledger.finish(ctx.db, turn.seq, "delivered", nil,
                 owner_lease: turn.owner_lease
               )
    end

    assert {:ok, [[2]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,prompt,class FROM wakes WHERE consumer='prompt' AND digest=0"
             )

    assert rows == List.duplicate(["recipient", "check progress", "status-query"], 2)
  end

  test "R1.2 recovery fires once without catching up missed slots", %{db: db} do
    wake = schedule(db, %{class: nil})
    {:ok, []} = DB.query(db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [wake.wake_id])
    at = System.system_time(:millisecond)
    CronWake.fire_due(db, at)
    CronWake.fire_due(db, at)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt' AND digest=0")

    assert {:ok, [["fyi", "classifier"]]} =
             DB.query(
               db,
               "SELECT class,classElection FROM wakes WHERE consumer='prompt' AND digest=0"
             )

    assert Wakes.get(db, wake.wake_id).due_at == CronWake.next_at("*/30 * * * *", at)
  end

  test "R1.2 overload defers the scheduler pass and preserves the armed wake", %{db: db} do
    wake = schedule(db)
    {:ok, []} = DB.query(db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [wake.wake_id])
    proxy = start_supervised!({OverloadedDB, db})
    at = System.system_time(:millisecond)
    assert :deferred == DB.background_pass(fn -> CronWake.fire_due(proxy, at) end, :deferred)
    assert Wakes.get(db, wake.wake_id).due_at == 0
    CronWake.fire_due(db, at)
    assert Wakes.get(db, wake.wake_id).due_at > at

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt' AND digest=0")
  end

  test "R1.3 existing scheduler timer delivers the firing with recipient prompt and class", ctx do
    wake = schedule(ctx.db)

    scheduler =
      start_supervised!(
        {Wakes,
         db: ctx.db,
         name: Tightbeam.WakeScheduler,
         deliver: fn _ -> flunk("ordinary sources must use normal delivery") end,
         delivery_opts: ctx.delivery_opts}
      )

    # Move only the stored deadline forward to exercise the actual single timer.
    due = System.system_time(:millisecond) + 200
    {:ok, []} = DB.query(ctx.db, "UPDATE wakes SET dueAt=?2 WHERE wakeId=?1", [wake.wake_id, due])
    GenServer.cast(scheduler, {:schedule_changed, due})

    assert_eventually(fn ->
      {:ok, [[count]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")
      count == 1
    end)

    assert {:ok, [["recipient", content]]} =
             DB.query(ctx.db, "SELECT sessionKey,prompt FROM turns")

    assert content =~ "check progress"
    assert content =~ "status-query"
    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"
    assert :sys.get_state(scheduler).deadline == Wakes.get(ctx.db, wake.wake_id).due_at
  end

  test "R1.4 existing cancel stops future firings before and after first firing", %{db: db} do
    handler = Gateway.handlers(%{db: db})["wake"]

    for fired? <- [false, true] do
      wake = schedule(db, %{origin: "session:recipient", creator_session_key: "recipient"})
      {:ok, []} = DB.query(db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [wake.wake_id])
      if fired?, do: CronWake.fire_due(db, System.system_time(:millisecond))

      result =
        handler.(%{
          origin: "session:recipient",
          principal: {:session, "recipient"},
          session_key: "recipient",
          params: %{cancel_wake_id: wake.wake_id}
        })

      assert result == %{canceled: true} or
               match?({:accepted_in_txn, _, %{canceled: true}}, result)

      assert Wakes.get(db, wake.wake_id).state == "canceled"
      {:ok, before} = DB.query(db, "SELECT * FROM wakes")
      CronWake.fire_due(db, System.system_time(:millisecond) + 86_400_000)
      assert {:ok, ^before} = DB.query(db, "SELECT * FROM wakes")
    end
  end

  test "cron claim and cursor advance roll back together and retry only once", %{db: db} do
    wake = schedule(db)
    due_at = wake.due_at
    private_input = "synthetic-private-cron-input"

    # The occurrence and its side effects have already been written when this
    # statement aborts the cursor update inside the claim transaction.
    :ok =
      DB.execute(db, """
      CREATE TRIGGER fail_cron_advance BEFORE UPDATE OF firedAt ON wakes
      WHEN OLD.consumer='cron'
      BEGIN
        SELECT RAISE(ABORT, 'no such function: #{private_input}');
      END;
      """)

    log = capture_log(fn -> CronWake.fire_due(db, due_at) end)
    assert log =~ "cron wake #{wake.wake_id} deferred: Tightbeam.DB.Error: no such function"
    refute log =~ private_input
    assert %{state: "pending", due_at: ^due_at, fired_at: nil} = Wakes.get(db, wake.wake_id)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt'")

    :ok = DB.execute(db, "DROP TRIGGER fail_cron_advance")
    CronWake.fire_due(db, due_at)
    CronWake.fire_due(db, due_at)

    assert %{state: "pending", fired_at: ^due_at, due_at: next_at} = Wakes.get(db, wake.wake_id)
    assert next_at == CronWake.next_at("*/30 * * * *", due_at)
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt'")
  end

  test "recurring projection keeps order, authorization fields, and wait reason shape", %{db: db} do
    first =
      schedule(db, %{
        cron: "* * * * *",
        origin: "session:recipient",
        creator_session_key: "recipient",
        wait_reason: "Scheduled work"
      })

    second = schedule(db, %{cron: "0 0 * * *"})

    assert {:ok, _} = DB.query(db, "UPDATE wakes SET dueAt=1 WHERE wakeId=?1", [first.wake_id])
    assert {:ok, _} = DB.query(db, "UPDATE wakes SET dueAt=2 WHERE wakeId=?1", [second.wake_id])

    assert [first_row, second_row] = CronWake.list_active(db)

    assert first_row == %{
             wake_id: first.wake_id,
             session_key: "recipient",
             target_role: nil,
             prompt: "check progress",
             due_at: 1,
             schedule: "* * * * *",
             origin: "session:recipient",
             creator_session_key: "recipient",
             wait_reason: "Scheduled work"
           }

    assert second_row.wake_id == second.wake_id
    assert second_row.wait_reason == nil

    Application.put_env(:tightbeam, :wait_links_enabled, false)
    assert [without_reason, _] = CronWake.list_active(db)
    assert without_reason == Map.delete(first_row, :wait_reason)
  end

  test "a fired cron occurrence publishes the ordinary wake payload", %{
    db: db,
    delivery_opts: opts
  } do
    hub = start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(hub, self(), %{
        mode: :subscribed,
        db: db,
        user_id: "owner",
        is_admin: true
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(hub, self(), "cron-occurrence", %{
        "classes" => ["wake.fired"]
      })

    root = schedule(db)

    CronWake.fire_due(db, root.due_at)
    assert [_carrier] = Tightbeam.NoticeBatcher.recover(db, root.due_at, opts)

    assert {:ok, [[occurrence_id]]} =
             DB.query(db, "SELECT wakeId FROM wakes WHERE consumer='prompt' AND digest=0")

    assert_receive {:firehose_notice,
                    %{
                      "class" => "wake.fired",
                      "refs" => %{"wakeId" => ^occurrence_id},
                      "payload" => payload
                    }},
                   5_000

    assert %{
             "wakeId" => ^occurrence_id,
             "consumer" => "prompt",
             "state" => "fired",
             "class" => "status-query",
             "prompt" => "check progress"
           } = payload

    refute occurrence_id == root.wake_id
    assert Wakes.get(db, root.wake_id).state == "pending"
  end

  test "R1.1 additive migration runs once on current schema and preserves schedules", %{db: db} do
    wake = schedule(db)
    assert {:ok, marker} = DB.query(db, "SELECT * FROM cron_wake_migration")
    assert :ok = Schema.ensure_all(db)
    assert {:ok, ^marker} = DB.query(db, "SELECT * FROM cron_wake_migration")

    assert {:ok, [["*/30 * * * *"]]} =
             DB.query(db, "SELECT schedule FROM cron_wake_schedules WHERE wakeId=?1", [
               wake.wake_id
             ])
  end

  test "public wake verb writes inline with switch off and compact with switch on", %{
    db: db,
    delivery_opts: delivery_opts
  } do
    :ok =
      DB.execute(db, """
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES('other','other','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1);
      INSERT INTO work_items(id,title,ownerUserId,state,createdByUser,createdAt)
      VALUES('wi_cron','Cron work','owner','open','owner',1);
      INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,state,workItemId)
      VALUES('asg_cron','Recurring check','recipient','owner',2,'open','wi_cron');
      INSERT INTO assignment_effects(assignmentId,effectKind) VALUES('asg_cron','code');
      """)

    handler = Gateway.handlers(%{db: db})["wake"]

    # Default off: ordinary + assignment-linked roots write inline into cron_wake_schedules.
    Application.put_env(:tightbeam, :compact_wake_writes, false)

    off_ordinary =
      handler.(%{
        origin: "session:recipient",
        principal: {:session, "recipient"},
        session_key: "recipient",
        params: %{prompt: "inline ordinary", cron: "0 * * * *", wait_reason: "Inline check"}
      })

    off_linked =
      handler.(%{
        origin: "session:recipient",
        principal: {:session, "recipient"},
        session_key: "recipient",
        params: %{
          prompt: "inline linked",
          cron: "15 * * * *",
          assignment_id: "asg_cron",
          wait_reason: "Inline linked"
        }
      })

    for {resp, sched} <- [{off_ordinary, "0 * * * *"}, {off_linked, "15 * * * *"}] do
      assert resp.state == "pending"
      assert is_integer(resp.due_at) and resp.due_at < Wakes.no_deadline()

      assert {:ok, [[due_at, ^sched]]} =
               DB.query(
                 db,
                 """
                 SELECT w.dueAt, s.schedule FROM wakes w
                 JOIN cron_wake_schedules s ON s.wakeId=w.wakeId WHERE w.wakeId=?1
                 """,
                 [resp.wake_id]
               )

      assert due_at == resp.due_at
    end

    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM cron_wake_jobs")

    # Switch on: new roots write sentinel on wakes + one row in cron_wake_jobs, none in cron_wake_schedules.
    Application.put_env(:tightbeam, :compact_wake_writes, true)

    on_ordinary =
      handler.(%{
        origin: "session:recipient",
        principal: {:session, "recipient"},
        session_key: "recipient",
        params: %{prompt: "compact ordinary", cron: "*/30 * * * *", wait_reason: "Compact check"}
      })

    on_linked =
      handler.(%{
        origin: "session:recipient",
        principal: {:session, "recipient"},
        session_key: "recipient",
        params: %{
          prompt: "compact linked",
          cron: "*/15 * * * *",
          assignment_id: "asg_cron",
          wait_reason: "Compact linked"
        }
      })

    for {resp, sched} <- [{on_ordinary, "*/30 * * * *"}, {on_linked, "*/15 * * * *"}] do
      assert resp.state == "pending"
      assert is_integer(resp.due_at) and resp.due_at < Wakes.no_deadline()

      assert {:ok, [[sentinel, ^sched, next_due]]} =
               DB.query(
                 db,
                 """
                 SELECT w.dueAt, j.schedule, j.nextDueAt FROM wakes w
                 JOIN cron_wake_jobs j ON j.wakeId=w.wakeId WHERE w.wakeId=?1
                 """,
                 [resp.wake_id]
               )

      assert sentinel == Wakes.no_deadline()
      assert next_due == resp.due_at

      assert {:ok, []} =
               DB.query(db, "SELECT 1 FROM cron_wake_schedules WHERE wakeId=?1", [resp.wake_id])

      assert %{due_at: due, state: "pending"} = Wakes.get(db, resp.wake_id)
      assert due == resp.due_at
    end

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT COUNT(*) FROM wake_activity_exclusions WHERE wakeId=?1", [
               on_linked.wake_id
             ])

    # Recurring list, Breathing, JobTrace, WaitLinks, and scheduler first deadline all read effective due_at.
    active = CronWake.list_active(db)

    assert Enum.map(active, & &1.wake_id) |> MapSet.new() ==
             MapSet.new([
               off_ordinary.wake_id,
               off_linked.wake_id,
               on_ordinary.wake_id,
               on_linked.wake_id
             ])

    compact_linked_row = Enum.find(active, &(&1.wake_id == on_linked.wake_id))
    assert compact_linked_row.due_at == on_linked.due_at
    assert compact_linked_row.schedule == "*/15 * * * *"
    assert compact_linked_row.wait_reason == "Compact linked"

    earliest_due =
      Enum.min([off_ordinary.due_at, off_linked.due_at, on_ordinary.due_at, on_linked.due_at])

    assert %{breathing: true, reason: "pending_wake", evidence: %{wake: %{dueAt: ^earliest_due}}} =
             Breathing.handle(db, %{
               principal: {:session, "recipient"},
               params: %{target_kind: "session", target_id: "recipient"}
             })

    earliest_linked = Enum.min([off_linked.due_at, on_linked.due_at])

    assert %{
             breathing: true,
             reason: "pending_wake",
             evidence: %{wake: %{dueAt: ^earliest_linked}}
           } =
             Breathing.handle(db, %{
               principal: {:session, "recipient"},
               params: %{target_kind: "assignment", target_id: "asg_cron"}
             })

    trace =
      WorkItems.__handle__(db, "work-item-trace", %{
        verb: "work-item-trace",
        principal: {:user, "owner"},
        origin: "user:owner",
        session_key: nil,
        params: %{work_item_id: "wi_cron"}
      })

    assert Enum.any?(
             trace.timeline,
             &match?(
               %{type: "wake_scheduled", id: id, assignmentId: "asg_cron", dueAt: due}
               when id == on_linked.wake_id and due == on_linked.due_at,
               &1
             )
           )

    linked_map = WaitLinks.linked(db, ["wi_cron"])
    wait_row = Enum.find(linked_map["wi_cron"].waits, &(&1.id == on_linked.wake_id and &1.time))
    assert wait_row

    assert {:ok, wait_link} =
             DB.transaction(
               db,
               &WaitLinks.wait(&1, wait_row, %{kind: "user", id: "owner", is_admin: true})
             )

    assert wait_link.dueAt == on_linked.due_at

    assert Enum.any?(
             wait_link.waitOn,
             &(&1["cron"] == "*/15 * * * *" and &1["dueAt"] == on_linked.due_at)
           )

    scheduler =
      start_supervised!(
        {Wakes,
         db: db,
         name: nil,
         deliver: fn _ -> flunk("unexpected early delivery") end,
         delivery_opts: delivery_opts}
      )

    assert :sys.get_state(scheduler).deadline == earliest_due

    # Unchanged invalid combinations with switch on.
    base_call = %{
      origin: "session:recipient",
      principal: {:session, "recipient"},
      session_key: "recipient",
      params: %{prompt: "bad cron", cron: "0 * * * *"}
    }

    for params <- [
          %{cron: "bad"},
          %{cron: "0 * * * *", at: 1},
          %{cron: "0 * * * *", after_ms: 1},
          %{cron: "0 * * * *", condition_kind: "done"},
          %{cron: "0 * * * *", after_turn: true},
          %{cron: "0 * * * *", predicate: %{}},
          %{cron: "0 * * * *", assignment_id: "asg_cron", replace_queued: true},
          %{cron: "0 * * * *", prod_id: "p1"}
        ] do
      assert %{code: "invalid"} =
               handler.(%{base_call | params: Map.merge(base_call.params, params)})
    end

    # Cancel authorization stays unchanged for compact roots: non-creator session refused, creator succeeds.
    assert %{canceled: false} =
             handler.(%{
               origin: "session:other",
               principal: {:session, "other"},
               session_key: "other",
               params: %{cancel_wake_id: on_ordinary.wake_id}
             })

    assert Wakes.get(db, on_ordinary.wake_id).state == "pending"

    cancel_result =
      handler.(%{
        origin: "session:recipient",
        principal: {:session, "recipient"},
        session_key: "recipient",
        params: %{cancel_wake_id: on_ordinary.wake_id}
      })

    assert cancel_result == %{canceled: true} or
             match?({:accepted_in_txn, _, %{canceled: true}}, cancel_result)

    assert Wakes.get(db, on_ordinary.wake_id).state == "canceled"
  end

  test "compact cron failure between identity and job insert rolls back both without event or handoff",
       %{db: db} do
    Application.put_env(:tightbeam, :compact_wake_writes, true)
    start_supervised!({SchedulerProbe, self()})
    hub = start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(hub, self(), %{
        mode: :subscribed,
        db: db,
        user_id: "owner",
        is_admin: true
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(hub, self(), "cron-rollback-probe", %{
        "classes" => ["wake.scheduled", "breathing.changed"]
      })

    :ok =
      DB.execute(db, """
      INSERT INTO work_items(id,title,ownerUserId,state,createdByUser,createdAt)
      VALUES('wi_rb','Rollback item','owner','open','owner',1);
      INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,state,workItemId)
      VALUES('asg_rb','Rollback card','recipient','owner',2,'open','wi_rb');
      CREATE TRIGGER fail_cron_job_insert BEFORE INSERT ON cron_wake_jobs
      BEGIN SELECT RAISE(ABORT, 'injected job insert refusal'); END;
      """)

    handler = Gateway.handlers(%{db: db})["wake"]

    call = %{
      origin: "session:recipient",
      principal: {:session, "recipient"},
      session_key: "recipient",
      params: %{
        prompt: "must roll back",
        cron: "*/30 * * * *",
        assignment_id: "asg_rb",
        wait_reason: "Rollback check"
      }
    }

    assert_raise Tightbeam.DB.Error, ~r/injected job insert refusal/, fn ->
      handler.(call)
    end

    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wakes")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM cron_wake_jobs")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM cron_wake_schedules")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wake_wait_reasons")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wake_activity_exclusions")
    refute_receive {:scheduler_cast, {:schedule_changed, _}}, 100
    refute_receive {:firehose_notice, _}, 100

    :ok = DB.execute(db, "DROP TRIGGER fail_cron_job_insert")
    resp = handler.(call)
    assert resp.state == "pending"
    expected_due = resp.due_at
    assert_receive {:scheduler_cast, {:schedule_changed, ^expected_due}}, 1_000

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT COUNT(*) FROM cron_wake_jobs WHERE wakeId=?1", [resp.wake_id])
  end

  test "compact cron registration preserves legacy installer failure when cron_wake_schedules is absent",
       %{db: db} do
    start_supervised!({SchedulerProbe, self()})
    :ok = DB.execute(db, "DROP TABLE cron_wake_schedules")
    assert CronWake.list_active(db) == []

    handler = Gateway.handlers(%{db: db})["wake"]

    failure = fn compact? ->
      Application.put_env(:tightbeam, :compact_wake_writes, compact?)

      try do
        handler.(%{
          origin: "session:recipient",
          principal: {:session, "recipient"},
          session_key: "recipient",
          params: %{prompt: "legacy missing", cron: "0 * * * *", wait_reason: "Unavailable"}
        })

        flunk("cron registration succeeded without the legacy cron installation")
      rescue
        error in ExUnit.AssertionError -> reraise error, __STACKTRACE__
        error -> error
      end
    end

    inline_failure = failure.(false)
    compact_failure = failure.(true)
    assert compact_failure.__struct__ == inline_failure.__struct__
    assert Exception.message(compact_failure) == Exception.message(inline_failure)
    assert Exception.message(compact_failure) =~ "no such table: cron_wake_schedules"

    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wakes")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM cron_wake_jobs")
    refute_receive {:scheduler_cast, {:schedule_changed, _}}, 100
  end

  test "mixed cron roots preserve claim ties, recurring order, and one receipt for each occurrence",
       %{db: db, delivery_opts: opts} do
    Application.put_env(:tightbeam, :compact_wake_writes, false)
    at = local_ms({2026, 10, 16}, {16, 0, 0})

    compact =
      schedule(db, %{wake_id: "z-compact", prompt: "First filed", wait_reason: "Calendar"})

    inline = schedule(db, %{wake_id: "a-inline", prompt: "Second filed"})
    store_cron_job(db, compact, at)

    assert {:ok, []} =
             DB.query(db, "UPDATE wakes SET dueAt=?2 WHERE wakeId=?1", [inline.wake_id, at])

    assert %{due_at: ^at} = Wakes.get(db, compact.wake_id)

    assert [
             %{wake_id: "a-inline", due_at: ^at},
             %{
               wake_id: "z-compact",
               due_at: ^at,
               schedule: "*/30 * * * *",
               wait_reason: "Calendar"
             }
           ] = CronWake.list_active(db)

    assert :ok = CronWake.fire_due(db, at - 1)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt'")
    CronWake.fire_due(db, at)
    CronWake.fire_due(db, at)

    assert {:ok, [[first, "First filed"], [second, "Second filed"]]} =
             DB.query(
               db,
               "SELECT wakeId,prompt FROM wakes WHERE consumer='prompt' ORDER BY rowid"
             )

    assert [carrier] =
             NoticeBatcher.recover(db, System.system_time(:millisecond), opts, "recipient")

    assert {:ok, turn} = Ledger.claim_next(db, "recipient", "test")
    assert turn.wake_id == carrier
    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

    for id <- [first, second] do
      assert %{state: "fired", delivered_turn_seq: receipt} = Wakes.get(db, id)
      assert receipt == turn.seq
    end

    assert [] = NoticeBatcher.recover(db, System.system_time(:millisecond), opts, "recipient")

    assert {:ok, [[sentinel, ^at]]} =
             DB.query(db, "SELECT dueAt,firedAt FROM wakes WHERE wakeId=?1", [compact.wake_id])

    assert sentinel == Wakes.no_deadline()
    assert %{due_at: next, state: "pending"} = Wakes.get(db, compact.wake_id)
    assert next == CronWake.next_at("*/30 * * * *", at)

    assert {:ok, [[^next]]} =
             DB.query(db, "SELECT nextDueAt FROM cron_wake_jobs WHERE wakeId=?1", [
               compact.wake_id
             ])
  end

  test "a compact claim rolls back its occurrence before either cancel or retry wins", %{db: db} do
    at = local_ms({2026, 10, 16}, {16, 0, 0})
    canceled = schedule(db, %{origin: "session:recipient", creator_session_key: "recipient"})
    retried = schedule(db, %{origin: "session:recipient", creator_session_key: "recipient"})
    store_cron_job(db, canceled, at)
    store_cron_job(db, retried, at)

    :ok =
      DB.execute(db, """
      CREATE TRIGGER abort_cron_job_advance BEFORE UPDATE OF nextDueAt ON cron_wake_jobs
      BEGIN SELECT RAISE(ABORT, 'fixture refuses cursor'); END;
      """)

    CronWake.fire_due(db, at)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt'")

    for root <- [canceled, retried] do
      assert %{due_at: ^at, fired_at: nil, state: "pending"} = Wakes.get(db, root.wake_id)
    end

    :ok = DB.execute(db, "DROP TRIGGER abort_cron_job_advance")
    cancel_cron(db, canceled)
    CronWake.fire_due(db, at)
    cancel_cron(db, retried)
    CronWake.fire_due(db, at + 86_400_000)

    assert %{state: "canceled", fired_at: nil} = Wakes.get(db, canceled.wake_id)
    assert %{state: "canceled", fired_at: ^at} = Wakes.get(db, retried.wake_id)
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt'")
    assert CronWake.list_active(db) == []
  end

  defp store_cron_job(db, root, next_due_at) do
    assert {:ok, []} =
             DB.transaction(db, fn txn ->
               Txn.q(
                 txn,
                 """
                 INSERT INTO cron_wake_jobs(wakeId,schedule,nextDueAt)
                 SELECT wakeId,schedule,?2 FROM cron_wake_schedules WHERE wakeId=?1
                 """,
                 [root.wake_id, next_due_at]
               )

               Txn.q(txn, "DELETE FROM cron_wake_schedules WHERE wakeId=?1", [root.wake_id])

               Txn.q(txn, "UPDATE wakes SET dueAt=?2 WHERE wakeId=?1", [
                 root.wake_id,
                 Wakes.no_deadline()
               ])
             end)
  end

  defp cancel_cron(db, root) do
    handler = Gateway.handlers(%{db: db})["wake"]

    result =
      handler.(%{
        origin: "session:recipient",
        principal: {:session, "recipient"},
        session_key: "recipient",
        params: %{cancel_wake_id: root.wake_id}
      })

    assert result == %{canceled: true} or match?({:accepted_in_txn, _, %{canceled: true}}, result)
  end

  test "R1.1 additive migration follows a captured predecessor upgrade" do
    db = start_supervised!({DB, path: ":memory:", name: nil}, id: :predecessor)
    :ok = DB.execute(db, File.read!(Path.join(__DIR__, "fixtures/o2_admission_v1.sql")))
    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[0, at]]} = DB.query(db, "SELECT * FROM cron_wake_migration")
    assert is_integer(at)
    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[0, ^at]]} = DB.query(db, "SELECT * FROM cron_wake_migration")
  end

  test "failed cron migration logs the error and lets boot finish without committing", %{db: db} do
    :ok =
      DB.execute(db, """
      DROP TABLE cron_wake_schedules;
      DELETE FROM cron_wake_migration;
      CREATE TRIGGER fail_cron_migration BEFORE INSERT ON cron_wake_migration
      BEGIN
        SELECT RAISE(ABORT, 'cron migration rejected');
      END;
      """)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Schema.ensure_all(db)
      end)

    assert log =~ "cron unavailable: schema migration failed:"
    assert log =~ "cron migration rejected"
    assert CronWake.list_active(db) == []
    assert {:ok, []} = DB.query(db, "SELECT * FROM cron_wake_migration")

    assert {:ok, []} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE name='cron_wake_schedules'")

    :ok = DB.execute(db, "DROP TRIGGER fail_cron_migration")
    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[0, at]]} = DB.query(db, "SELECT * FROM cron_wake_migration")
    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[0, ^at]]} = DB.query(db, "SELECT * FROM cron_wake_migration")
  end
end
