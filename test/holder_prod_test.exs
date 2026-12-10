defmodule Tightbeam.HolderProdTest do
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

  alias Tightbeam.{
    Assignments,
    ConnRegistry,
    DB,
    Gateway,
    HolderProd,
    Ledger,
    Model,
    NoticeBatcher,
    Org,
    SessionLane,
    StateResources,
    Wakes
  }

  alias Tightbeam.HolderProd.TurnFinishMetrics

  alias Tightbeam.DB.Txn

  @quiet 30 * 60 * 1_000
  @assignment "asg_fixture"

  test "mixed trigger layout does not change agent suppression or quiet activity", ctx do
    assert %{quietSince: original} = HolderProd.evidence(ctx.db, @assignment, "holder")
    at = System.system_time(:millisecond)

    sql!(
      ctx.db,
      """
      INSERT INTO wakes(wakeId,sessionKey,creatorSessionKey,origin,assignmentId,prompt,dueAt,createdAt)
      VALUES ('mixed-agent-wait','other','holder','session:holder',?1,'Waiting',?2,?3)
      """,
      [@assignment, at + @quiet, at]
    )

    sql!(ctx.db, "INSERT INTO wake_triggers(wakeId,dueAt) VALUES ('mixed-agent-wait',?1)", [
      at + 2 * @quiet
    ])

    refute HolderProd.evidence(ctx.db, @assignment, "holder")

    sql!(ctx.db, "UPDATE wakes SET state='fired',firedAt=?1 WHERE wakeId='mixed-agent-wait'", [at])

    assert %{quietSince: ^at} = HolderProd.evidence(ctx.db, @assignment, "holder")
    assert at >= original

    sql!(ctx.db, "UPDATE wake_triggers SET dueAt=?1 WHERE wakeId='mixed-agent-wait'", [
      at + 3 * @quiet
    ])

    assert %{quietSince: ^at} = HolderProd.evidence(ctx.db, @assignment, "holder")
  end

  defmodule LaneStub do
    use GenServer

    def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
    def init(:ok), do: {:ok, :ok}
    def handle_call({:ensure_lane, _session_key}, _from, state), do: {:reply, :ok, state}
  end

  test "assignment readback follows each attempt in the same episode until eligibility changes",
       ctx do
    start_supervised!({ConnRegistry, name: :holder_prod_test_registry})
    start_supervised!({LaneStub, :holder_prod_test_lane})

    delivery_opts = [
      conn_registry: :holder_prod_test_registry,
      lane_manager: :holder_prod_test_lane
    ]

    at = ctx.opened + @quiet

    assert %{id: @assignment, holderProd: %{episodeId: episode, state: "scheduled"}} =
             assignment_readback(ctx.db)

    for number <- 0..2 do
      due = at + number * @quiet
      sweep(ctx.db, due)

      assert %{
               id: @assignment,
               holderProd: %{
                 holderSessionKey: "holder",
                 episodeId: ^episode,
                 wakeId: current_wake,
                 repeatNumber: ^number,
                 state: "pending"
               }
             } = assignment_readback(ctx.db)

      assert [carrier] = NoticeBatcher.recover(ctx.db, due, delivery_opts, "holder")
      assert carrier != current_wake
      finish_prod(ctx.db, current_wake)

      assert %{
               holderProd: %{
                 episodeId: ^episode,
                 wakeId: ^current_wake,
                 repeatNumber: ^number,
                 state: "delivered"
               }
             } = assignment_readback(ctx.db)

      assert length(Enum.uniq_by(notices(ctx.db), &hd/1)) == number + 1
    end

    assert %{wake_id: _} =
             gateway_wake(ctx.db, "holder", %{
               assignment_id: @assignment,
               condition_kind: "fixture-ready",
               condition_scope: @assignment,
               after_ms: 12 * @quiet,
               wait_reason: "Waiting for fixture readiness"
             })

    refute Map.has_key?(assignment_readback(ctx.db), :holderProd)
  end

  test "recent activity on one assignment rearms the agent interval for all work", ctx do
    sql!(
      ctx.db,
      """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
      VALUES ('asg_second','second work','holder','other',?1,'open')
      """,
      [ctx.opened]
    )

    at = ctx.opened + @quiet

    sql!(
      ctx.db,
      """
      INSERT INTO attests(id,assignmentId,kind,bySession,ts)
      VALUES ('recent-progress','asg_second','progress','holder',?1)
      """,
      [at]
    )

    sweep(ctx.db, at + @quiet - 1)
    assert notices(ctx.db) == []
    sweep(ctx.db, at + @quiet)
    assert [[wake_id, "holder", "pending"]] = notices(ctx.db)

    assert %{wakeId: ^wake_id, quietSince: ^at} =
             HolderProd.evidence(ctx.db, @assignment, "holder")

    assert %{wakeId: ^wake_id, quietSince: ^at} =
             HolderProd.evidence(ctx.db, "asg_second", "holder")
  end

  setup context do
    previous_item_wait_flag = Application.get_env(:tightbeam, :work_item_waits_enabled)
    Application.put_env(:tightbeam, :work_item_waits_enabled, true)

    on_exit(fn ->
      if is_nil(previous_item_wait_flag),
        do: Application.delete_env(:tightbeam, :work_item_waits_enabled),
        else: Application.put_env(:tightbeam, :work_item_waits_enabled, previous_item_wait_flag)
    end)

    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)

    unless context[:use_builtin_mode] do
      :ok = Org.put_setting(db, "holder-prod-mode", "sending")
    end

    sql!(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('fixture-owner',1,1)")

    for key <- ["holder", "other", "successor"] do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "fixture-owner",
        origin: "user:fixture-owner",
        archetype: "default",
        harness: "codex",
        provider: "openai",
        model: Model.new("fixture"),
        host: "test-host"
      })
    end

    opened = System.system_time(:millisecond) - @quiet

    sql!(
      db,
      """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
      VALUES (?1,'fixture work','holder','other',?2,'open')
      """,
      [@assignment, opened]
    )

    %{db: db, opened: opened}
  end

  test "only one source is admitted at the threshold and its evidence is agent-scoped",
       ctx do
    threshold = ctx.opened + @quiet
    sweep(ctx.db, threshold - 1)
    assert notices(ctx.db) == []

    sweep(ctx.db, threshold)
    sweep(ctx.db, threshold + @quiet)
    assert [[wake_id, "holder", "pending"]] = notices(ctx.db)

    result =
      Assignments.__handle__(ctx.db, "assignment-get", %{
        principal: {:user, "fixture-owner"},
        params: %{assignment_id: @assignment}
      })

    assert %{
             id: @assignment,
             holderProd: %{
               holderSessionKey: "holder",
               quietSince: since,
               episodeId: episode,
               wakeId: ^wake_id,
               state: "pending"
             }
           } = result

    assert since == ctx.opened
    assert is_binary(episode)
    prompt = Wakes.get(ctx.db, wake_id).prompt
    assert prompt =~ "#{@assignment}: fixture work"
    assert prompt =~ "Record a wait, take the next step, or raise a block"
    assert prompt =~ "Saying you are waiting without recording a wait does not count"
    assert prompt =~ "you will be prodded again"
    assert prompt =~ "If you're standing by for incoming work, record one holder-level wait"

    standby_command =
      prompt
      |> String.split("\n")
      |> Enum.find(&String.contains?(&1, ~s(--wait-reason "Standing by for incoming work")))

    assert standby_command =~ "--session 'holder' --after 3h"
    assert standby_command =~ "if still standing by, re-arm this holder-level wait"
    refute standby_command =~ "--assignment"

    for command <- String.split(prompt, "\n"), String.starts_with?(command, "tightbeam wake ") do
      assert command =~ "--session 'holder'"
      if command =~ "--assignment", do: assert(command =~ "--assignment #{@assignment}")
      assert command =~ "--wait-reason"
      assert command =~ "--prompt"
    end

    assert prompt =~ "--when-fact <kind> --when-scope <scope> --fallback-after 3h"
    assert prompt =~ ~s("resolverRef":{"kind":"assignment","id":"<resolver-assignment-id>"})
    assert prompt =~ "--after 3h"
    assert prompt =~ "tightbeam attest #{@assignment} --kind cannot-proceed"
    assert prompt =~ "one holder-level wait is enough"
    assert prompt =~ "If the work is done, attest completion."

    start_supervised!({ConnRegistry, name: :holder_prod_test_registry})
    start_supervised!({LaneStub, :holder_prod_test_lane})
    scheduler = start_scheduler(ctx.db)
    assert :ok = Wakes.fire_due(scheduler)
    assert %{state: "fired", delivered_turn_seq: seq, fired_at: sent} = Wakes.get(ctx.db, wake_id)

    assert %{wakeId: ^wake_id, state: "delivered"} =
             HolderProd.evidence(ctx.db, @assignment, "holder")

    assert {:ok, %{seq: ^seq} = turn} = Ledger.claim_next(ctx.db, "holder", "fixture")
    assert :ok = Ledger.finish(ctx.db, seq, "delivered", nil, owner_lease: turn.owner_lease)
    sweep(ctx.db, sent + @quiet - 1)
    stop_supervised!(Wakes)
    assert :ok = ctx.db |> start_scheduler() |> Wakes.fire_due()
    assert length(notices(ctx.db)) == 1

    record_wait(ctx.db, "holder", "holder", threshold + @quiet, :fact)
    refute HolderProd.evidence(ctx.db, @assignment, "holder")
    assert %{state: "fired", delivered_turn_seq: ^seq} = Wakes.get(ctx.db, wake_id)
  end

  test "a bare work-item wait suppresses the holder's assignment prods until resolved", ctx do
    handlers = Gateway.handlers(%{db: ctx.db})

    item =
      handlers["work-item-create"].(%{
        verb: "work-item-create",
        principal: {:session, "holder"},
        origin: "session:holder",
        params: %{title: "Item waiting on an event"}
      })

    handlers["work-item-update"].(%{
      verb: "work-item-update",
      principal: {:session, "holder"},
      origin: "session:holder",
      params: %{work_item_id: item.id, delivery_owner_session_key: "holder"}
    })

    assert %{wait: %{active: true, wakeId: wait_id}} =
             handlers["work-item-wait"].(%{
               verb: "work-item-wait",
               principal: {:session, "holder"},
               origin: "session:holder",
               params: %{
                 work_item_id: item.id,
                 condition_kind: "upstream-ready",
                 condition_scope: "dependency",
                 after_ms: 12 * @quiet,
                 wait_reason: "Waiting on a different item"
               }
             })

    sql!(ctx.db, "UPDATE assignments SET workItemId=?1 WHERE id=?2", [item.id, @assignment])

    sweep(ctx.db, ctx.opened + @quiet - 1)
    assert notices(ctx.db) == []

    sweep(ctx.db, ctx.opened + @quiet)
    assert notices(ctx.db) == []
    refute HolderProd.evidence(ctx.db, @assignment, "holder")

    resolved_at = System.system_time(:millisecond)

    sql!(
      ctx.db,
      "UPDATE wakes SET state='fired', firedAt=?1 WHERE wakeId=?2",
      [resolved_at, wait_id]
    )

    sweep(ctx.db, resolved_at + @quiet)
    assert [[_, "holder", "pending"]] = notices(ctx.db)
  end

  test "a holder-level pending wait suppresses assignment prods", ctx do
    assert %{wake_id: _} =
             gateway_wake(ctx.db, "holder", %{
               after_ms: 12 * @quiet,
               wait_reason: "Waiting for an external event"
             })

    sweep(ctx.db, ctx.opened + @quiet)
    assert notices(ctx.db) == []
    refute HolderProd.evidence(ctx.db, @assignment, "holder")
  end

  for wait <- [:timed, :fact, :predicate, :after_turn, :holder_continuation] do
    test "a holder's own #{wait} wait suppresses the prod", ctx do
      at = ctx.opened + @quiet
      record_wait(ctx.db, "holder", "holder", at + @quiet, unquote(wait))

      sweep(ctx.db, at)
      assert notices(ctx.db) == []
      refute HolderProd.evidence(ctx.db, @assignment, "holder")
    end

    if wait != :holder_continuation do
      test "another session's #{wait} wait does not cover the assignment", ctx do
        at = ctx.opened + @quiet
        record_wait(ctx.db, "other", "other", at + @quiet, unquote(wait))
        record_wait(ctx.db, "other", "holder", at + @quiet, unquote(wait))

        sweep(ctx.db, at)
        assert [[_, "holder", "pending"]] = notices(ctx.db)
      end
    end
  end

  test "one holder prod bundles due assignments and meters the shared wake once", ctx do
    :ok = Org.put_setting(ctx.db, "holder-prod-hourly-cap", "1")

    sql!(
      ctx.db,
      """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
      VALUES ('asg_second','second assignment title','holder','other',?1,'open')
      """,
      [ctx.opened]
    )

    at = ctx.opened + @quiet
    sweep(ctx.db, at)
    assert [[wake_id, "holder", "pending"]] = notices(ctx.db)
    prompt = Wakes.get(ctx.db, wake_id).prompt

    for {id, title} <- [{@assignment, "fixture work"}, {"asg_second", "second assignment title"}] do
      assert prompt =~ "#{id}: #{title}"
      assert prompt =~ "--session 'holder'"
      assert %{wakeId: ^wake_id, repeatNumber: 0} = HolderProd.evidence(ctx.db, id, "holder")
    end

    assert prompt =~ "A wait that already fired must be re-armed"
    assert prompt =~ "one holder-level wait is enough"
    assert [[1]] = sql!(ctx.db, "SELECT COUNT(*) FROM assignment_holder_prod_attempts")

    sweep(ctx.db, at + @quiet)
    assert [[^wake_id, "holder", "pending"]] = notices(ctx.db)

    start_supervised!({ConnRegistry, name: :holder_prod_test_registry})
    start_supervised!({LaneStub, :holder_prod_test_lane})
    scheduler = start_scheduler(ctx.db)
    assert :ok = Wakes.fire_due(scheduler)
    sent = Wakes.get(ctx.db, wake_id).fired_at
    finish_prod(ctx.db, wake_id)

    report = Tightbeam.HolderProd.Report.read(ctx.db, sent - 1, sent + 1, sent + 1)
    assert report.noise.delivered == 1
    assert length(report.prods) == 1
    assert hd(report.prods).holderSessionKey == "holder"

    sweep(ctx.db, sent + 2 * @quiet + 1)
    assert [[^wake_id, "holder", "fired"], [next_wake, "holder", "pending"]] = notices(ctx.db)

    for id <- [@assignment, "asg_second"] do
      assert %{wakeId: ^next_wake, repeatNumber: 1} = HolderProd.evidence(ctx.db, id, "holder")
    end
  end

  test "a recorded wait on any obligation cancels the agent prod", ctx do
    sql!(
      ctx.db,
      """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
      VALUES ('asg_aaa','second assignment title','holder','other',?1,'open')
      """,
      [ctx.opened]
    )

    at = ctx.opened + @quiet
    sweep(ctx.db, at)
    assert [[wake_id, "holder", "pending"]] = notices(ctx.db)
    wake = Wakes.get(ctx.db, wake_id)
    record_wait(ctx.db, "holder", "holder", at + @quiet, :fact)

    assert {:ok, false} =
             DB.transaction(ctx.db, fn txn -> HolderProd.prepare_in_txn(txn, wake, at) end)

    sweep(ctx.db, at)
    assert [[^wake_id, "holder", "canceled"]] = notices(ctx.db)
    refute HolderProd.evidence(ctx.db, @assignment, "holder")
    refute HolderProd.evidence(ctx.db, "asg_aaa", "holder")
  end

  test "a work-item wait covers the agent across unrelated assignments", ctx do
    handlers = Gateway.handlers(%{db: ctx.db})

    item =
      handlers["work-item-create"].(%{
        verb: "work-item-create",
        principal: {:session, "holder"},
        origin: "session:holder",
        params: %{title: "Scoped waiting item"}
      })

    handlers["work-item-update"].(%{
      verb: "work-item-update",
      principal: {:session, "holder"},
      origin: "session:holder",
      params: %{work_item_id: item.id, delivery_owner_session_key: "holder"}
    })

    sql!(
      ctx.db,
      """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
      VALUES ('asg_unrelated','unrelated assignment title','holder','other',?1,'open')
      """,
      [ctx.opened]
    )

    assert %{wait: %{active: true}} =
             handlers["work-item-wait"].(%{
               verb: "work-item-wait",
               principal: {:session, "holder"},
               origin: "session:holder",
               params: %{
                 work_item_id: item.id,
                 condition_kind: "upstream-ready",
                 condition_scope: "dependency",
                 after_ms: 12 * @quiet,
                 wait_reason: "Waiting for this item's dependency"
               }
             })

    sql!(ctx.db, "UPDATE assignments SET workItemId=?1 WHERE id=?2", [item.id, @assignment])

    sweep(ctx.db, ctx.opened + @quiet)
    assert notices(ctx.db) == []
    refute HolderProd.evidence(ctx.db, "asg_unrelated", "holder")
    refute HolderProd.evidence(ctx.db, @assignment, "holder")
  end

  test "new fact and timed waits require a reason and read it back after scheduling", ctx do
    for trigger <- [
          %{condition_kind: "fixture-ready", after_ms: @quiet},
          %{after_ms: @quiet, assignment_id: @assignment}
        ] do
      for {reason, code} <- [
            {nil, "missing_reason"},
            {"  ", "missing_reason"},
            {"first\nsecond", "invalid_wait_reason"},
            {String.duplicate("a", 141), "wait_reason_too_long"}
          ] do
        params = if is_nil(reason), do: trigger, else: Map.put(trigger, :wait_reason, reason)
        assert %{code: ^code} = gateway_wake(ctx.db, "holder", params)
      end

      reason = String.duplicate("é", 140)

      assert %{wake_id: wake_id, wait_reason: ^reason} =
               gateway_wake(ctx.db, "holder", Map.put(trigger, :wait_reason, reason))

      assert Wakes.get(ctx.db, wake_id).wait_reason == reason

      assert StateResources.wake(StateResources.query_wake(ctx.db, wake_id))["waitReason"] ==
               reason
    end
  end

  test "disabled optional reasons preserve legacy scheduling and mandatory holder reasons", ctx do
    Application.delete_env(:tightbeam, :wait_links_enabled)

    for trigger <- [%{after_ms: @quiet}, %{cron: "0 * * * *"}, %{}] do
      for reason <- [nil, "Optional explanation", "two\nlines"] do
        result = gateway_wake(ctx.db, "other", Map.put(trigger, :wait_reason, reason))
        assert %{wake_id: id} = result
        refute Enum.any?(result[:warnings] || [], &(&1.code == "missing_wait_reason"))
        assert Wakes.get(ctx.db, id).wait_reason == nil
        wire = StateResources.wake(StateResources.query_wake(ctx.db, id))
        refute Map.has_key?(wire, "waitOn")
        refute Map.has_key?(wire, "waitReason")
      end
    end

    assert %{code: "missing_reason"} =
             gateway_wake(ctx.db, "holder", %{condition_kind: "fixture-ready", after_ms: @quiet})
  end

  test "supplied reasons survive timed other-agent and cron wakes without new absence refusals",
       ctx do
    for trigger <- [%{after_ms: @quiet}, %{cron: "0 * * * *"}, %{}] do
      assert %{wake_id: legacy} = gateway_wake(ctx.db, "other", trigger)
      assert Wakes.get(ctx.db, legacy).wait_reason == nil
      reason = "Waiting for the next scheduled check"

      assert %{wake_id: id, wait_reason: ^reason} =
               gateway_wake(ctx.db, "other", Map.put(trigger, :wait_reason, reason))

      assert Wakes.get(ctx.db, id).wait_reason == reason
      assert StateResources.wake(StateResources.query_wake(ctx.db, id))["waitReason"] == reason

      assert %{code: "invalid_wait_reason"} =
               gateway_wake(ctx.db, "other", Map.put(trigger, :wait_reason, "two\nlines"))

      assert %{code: "wait_reason_too_long"} =
               gateway_wake(
                 ctx.db,
                 "other",
                 Map.put(trigger, :wait_reason, String.duplicate("a", 141))
               )
    end
  end

  test "missing reason notices apply only to new agent waits", ctx do
    for trigger <- [%{after_ms: @quiet}, %{cron: "0 * * * *"}] do
      assert %{warnings: [%{code: "missing_wait_reason", message: message}]} =
               gateway_wake(ctx.db, "other", trigger)

      assert message =~ "140 characters"
      assert message =~ "--wait-reason"
    end

    refute Map.has_key?(gateway_wake(ctx.db, "other", %{}), :warnings)

    refute Map.has_key?(
             gateway_wake(ctx.db, "other", %{
               after_ms: @quiet,
               wait_reason: "Follow up after processing"
             }),
             :warnings
           )

    params = %{after_ms: @quiet, idempotency_key: "legacy-timed-wake"}
    assert %{wake_id: wake_id, warnings: [_]} = gateway_wake(ctx.db, "other", params)
    assert %{wake_id: ^wake_id} = replay = gateway_wake(ctx.db, "other", params)
    refute Map.has_key?(replay, :warnings)

    for principal <- [{:process, "tightbeam"}, {:user, "owner"}] do
      result =
        Gateway.handlers(%{db: ctx.db})["wake"].(%{
          verb: "wake",
          origin: "process:tightbeam",
          principal: principal,
          session_key: "other",
          params: %{prompt: "Follow through", after_ms: @quiet}
        })

      assert %{wake_id: _} = result
      refute Map.has_key?(result, :warnings)
    end
  end

  test "ordinary notices need no reason and a historical reasonless wait still suppresses", ctx do
    assert %{wake_id: notice_id} = gateway_wake(ctx.db, "other", %{after_ms: @quiet})

    refute Map.has_key?(
             StateResources.wake(StateResources.query_wake(ctx.db, notice_id)),
             "waitReason"
           )

    record_wait(ctx.db, "holder", "holder", ctx.opened + 2 * @quiet, :fact)

    assert [[nil]] =
             sql!(ctx.db, """
             SELECT r.reason FROM wakes w LEFT JOIN wake_wait_reasons r ON r.wakeId=w.wakeId
             WHERE w.conditionKind='assignment-landed'
             """)

    sweep(ctx.db, ctx.opened + @quiet)
    assert notices(ctx.db) == []

    reason = "Waiting for the external deadline"

    assert %{wake_id: _, wait_reason: ^reason} =
             gateway_wake(ctx.db, "holder", %{after_ms: @quiet, wait_reason: reason})
  end

  test "cannot-proceed keeps its reason, but a delivered wake does not indefinitely suppress the agent",
       ctx do
    attest = fn note ->
      Assignments.__handle__(ctx.db, "attest", %{
        verb: "attest",
        origin: "session:holder",
        principal: {:session, "holder"},
        params: %{assignment_id: @assignment, kind: "cannot-proceed", note: note}
      })
    end

    assert %{code: "missing_reason"} = attest.(nil)
    assert %{code: "missing_reason"} = attest.("  ")
    assert %{code: "wait_reason_too_long"} = attest.(String.duplicate("a", 141))
    assert %{code: "invalid_wait_reason"} = attest.("first\nsecond")
    reason = String.duplicate("a", 140)

    assert %{cannotProceed: %{reason: ^reason}, decisionWake: %{wake_id: decision_wake}} =
             attest.(reason)

    assert %{replayed: true, cannotProceed: %{decisionWakeId: ^decision_wake}} = attest.(reason)
    assert %{session_key: "other", state: "pending"} = Wakes.get(ctx.db, decision_wake)

    start_supervised!({ConnRegistry, name: :holder_prod_test_registry})
    start_supervised!({LaneStub, :holder_prod_test_lane})
    assert :ok = ctx.db |> start_scheduler() |> Wakes.fire_due()

    assert %{session_key: "other", state: "fired", delivered_turn_seq: seq} =
             Wakes.get(ctx.db, decision_wake)

    assert is_integer(seq)

    sweep(ctx.db, System.system_time(:millisecond) + @quiet + 1)
    assert [[_, "holder", "pending"]] = notices(ctx.db)
  end

  test "any pending wake consumer created by the agent suppresses it, even to another agent",
       ctx do
    assert %{wake_id: _} =
             Wakes.schedule(ctx.db, %{
               session_key: "other",
               creator_session_key: "holder",
               origin: "session:holder",
               consumer: "process",
               prompt: "external continuation",
               due_at: ctx.opened + 12 * @quiet
             })

    sweep(ctx.db, ctx.opened + @quiet)
    assert notices(ctx.db) == []
    refute HolderProd.evidence(ctx.db, @assignment, "holder")
  end

  @tag use_builtin_mode: true
  test "the running scheduler starts off and applies live mode, quiet interval, and cap", ctx do
    :ok = Org.put_setting(ctx.db, "holder-prod-quiet-minutes", "60")
    :ok = Org.put_setting(ctx.db, "holder-prod-hourly-cap", "1")

    sql!(
      ctx.db,
      """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
      VALUES ('asg_second','another fixture','successor','other',?1,'open')
      """,
      [ctx.opened]
    )

    pid = start_supervised!({HolderProd.Scheduler, db: ctx.db})
    assert %{timer: nil} = :sys.get_state(pid)
    assert {:ok, {"off", 0}} = HolderProd.sweep(ctx.db, ctx.opened + @quiet)

    config = Gateway.handlers(%{db: ctx.db})["config"]

    set = fn setting, value ->
      assert %{changed: true, source: "persisted", value: ^value} =
               config.(%{
                 origin: "user:fixture-owner",
                 params: %{action: "set", setting: setting, value: value}
               })

      :sys.get_state(pid)
    end

    assert %{timer: timer} = set.("holder-prod-mode", "report-only")
    assert is_reference(timer)
    assert [[0]] = sql!(ctx.db, "SELECT COUNT(*) FROM assignment_holder_prod_attempts")

    assert %{timer: timer} = set.("holder-prod-quiet-minutes", 1)
    assert is_reference(timer)
    assert [[1]] = sql!(ctx.db, "SELECT COUNT(*) FROM assignment_holder_prod_attempts")
    assert [] == notices(ctx.db)

    assert %{timer: timer} = set.("holder-prod-mode", "sending")
    assert is_reference(timer)
    assert [[_first, _, "pending"]] = notices(ctx.db)

    set.("holder-prod-hourly-cap", 2)
    assert [[_, _, "pending"], [_, _, "pending"]] = notices(ctx.db)

    assert %{timer: nil} = set.("holder-prod-mode", "off")
    assert {:ok, {"off", 0}} = HolderProd.sweep(ctx.db, ctx.opened + @quiet)

    start_supervised!({ConnRegistry, name: :holder_prod_test_registry})
    start_supervised!({LaneStub, :holder_prod_test_lane})
    assert :ok = ctx.db |> start_scheduler() |> Wakes.fire_due()
    assert [[_, _, "canceled"], [_, _, "canceled"]] = notices(ctx.db)
  end

  test "the admin report attributes recorded responses and counts repeat and noisy prods", ctx do
    at = ctx.opened + @quiet
    assert {:ok, {"sending", 0}} = HolderProd.sweep(ctx.db, at - 1)

    for index <- 0..6 do
      id = "prod-#{index}"
      sent = at + index * 100

      sql!(
        ctx.db,
        """
        INSERT INTO wakes
          (wakeId,sessionKey,origin,prompt,dueAt,createdAt,state,firedAt,assignmentId,
           obligationRef,deliveredTurnSeq)
        VALUES (?1,'holder','process:tightbeam','fixture prod',?2,?2,'fired',?2,?3,
          'assignment-holder-prod-v1:fixture',100+?4)
        """,
        [id, sent, @assignment, index]
      )

      sql!(
        ctx.db,
        """
        INSERT INTO assignment_holder_prod_attempts
          (episodeId,assignmentId,holderKey,repeatNumber,admittedAt,wakeId)
        VALUES ('assignment-holder-prod-v1:fixture',?1,'holder',?2,?3,?4)
        """,
        [@assignment, index, sent, id]
      )
    end

    for {kind, timestamp} <- [
          {"progress", at - 10},
          {"progress", at + 120},
          {"cannot-proceed", at + 330},
          {"completion", at + 440},
          {"progress", at + 701}
        ] do
      sql!(
        ctx.db,
        """
        INSERT INTO attests(id,assignmentId,kind,bySession,ts)
        VALUES (?1,?2,?3,'holder',?4)
        """,
        ["response-#{timestamp}", @assignment, kind, timestamp]
      )
    end

    sql!(
      ctx.db,
      """
      INSERT INTO turns(sessionKey,messageId,origin,prompt,status,createdAt,startedAt,endedAt)
      VALUES ('holder','overlap','user:fixture-owner','other work','delivered',?1,?1,?2)
      """,
      [at - 20, at + 50]
    )

    sql!(
      ctx.db,
      """
      INSERT INTO wakes
        (wakeId,sessionKey,creatorSessionKey,origin,prompt,dueAt,createdAt,assignmentId)
      VALUES ('recorded-wait','holder','holder','session:holder','fixture wait',?1,?2,?3)
      """,
      [at + @quiet, at + 225, @assignment]
    )

    sql!(
      ctx.db,
      "INSERT INTO wake_wait_reasons(wakeId,reason) VALUES ('recorded-wait','fixture reason')"
    )

    sql!(
      ctx.db,
      """
      INSERT INTO wakes
        (wakeId,sessionKey,creatorSessionKey,origin,prompt,dueAt,createdAt)
      VALUES ('holder-wide-wait','holder','holder','session:holder','fixture wait',?1,?2)
      """,
      [at + @quiet, at + 550]
    )

    sql!(
      ctx.db,
      "INSERT INTO wake_wait_reasons(wakeId,reason) VALUES ('holder-wide-wait','fixture reason')"
    )

    report = Gateway.handlers(%{db: ctx.db})["holder-prod-report"]
    params = %{since: at - 10, until: at + 700}
    result = report.(%{origin: "user:fixture-owner", params: params})

    assert Enum.map(result.prods, &{&1.outcome, &1.responseMs}) == [
             {"re-prodded", nil},
             {"progress", 20},
             {"wait", 25},
             {"cannot-proceed", 30},
             {"completion", 40},
             {"wait", 50},
             {"no-response", nil}
           ]

    assert %{
             delivered: 7,
             wouldSend: 0,
             perHolder: %{"holder" => 7},
             repeatedAssignments: %{@assignment => 7},
             repeatProdsInWindow: 6,
             holderActiveAtDelivery: 1,
             holderWithRecentProgress: 7
           } = result.noise

    assert Enum.sum(Map.values(result.noise.perHour)) == 7

    assert %{scans: [%{mode: "sending", selected: 0, admitted: 0}], turnFinish: %{count: 0}} =
             result.cost

    assert %{code: "forbidden"} = report.(%{origin: "user:unknown", params: params})

    assert %{code: "invalid"} =
             report.(%{origin: "user:fixture-owner", params: %{since: at, until: at - 1}})
  end

  test "the live report measures successful turn finish including writer queue time", ctx do
    :ok = Org.put_setting(ctx.db, "holder-prod-mode", "off")
    start_supervised!({HolderProd.Scheduler, db: ctx.db})

    assert {:ok, seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: "holder",
               message_id: "slow-finish",
               origin: "user:fixture-owner",
               prompt: "Other work"
             })

    assert {:ok, %{seq: ^seq, owner_lease: lease}} =
             Ledger.claim_next(ctx.db, "holder", "fixture")

    parent = self()
    db = ctx.db

    blocker =
      Task.async(fn ->
        DB.transaction(db, fn _txn ->
          send(parent, :writer_occupied)

          receive do
            :release_writer -> :ok
          after
            1_000 -> raise "test writer was not released"
          end
        end)
      end)

    assert_receive :writer_occupied, 500

    finisher =
      Task.async(fn ->
        receive do
          :finish -> Ledger.finish(db, seq, "delivered", nil, owner_lease: lease)
        end
      end)

    pid = finisher.pid
    :erlang.trace(pid, true, [:send])
    since = System.system_time(:millisecond)
    send(pid, :finish)
    assert_receive {:trace, ^pid, :send, {:"$gen_call", _, _}, ^db}, 500
    Process.sleep(20)
    send(db, :release_writer)
    assert {:ok, :ok} = Task.await(blocker)
    assert :ok = Task.await(finisher)
    assert :already_terminal = Ledger.finish(db, seq, "delivered", nil, owner_lease: lease)

    until = System.system_time(:millisecond) + 1
    report = Gateway.handlers(%{db: db})["holder-prod-report"]

    assert %{
             cost: %{
               turnFinish: %{
                 count: 1,
                 since: ^since,
                 until: ^until,
                 p50Us: us,
                 p95Us: us,
                 maxUs: us
               }
             }
           } =
             report.(%{origin: "user:fixture-owner", params: %{since: since, until: until}})

    assert us >= 20_000

    assert %{cost: %{turnFinish: %{count: 0, p95Us: nil}}} =
             report.(%{origin: "user:fixture-owner", params: %{since: ctx.opened, until: since}})
  end

  test "turn finish metrics record turns finished through SessionLane once per winning transition",
       ctx do
    :ok = Org.put_setting(ctx.db, "holder-prod-mode", "off")
    start_supervised!({HolderProd.Scheduler, db: ctx.db})
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})

    task_sup =
      start_supervised!(
        {Task.Supervisor, name: :"holder_prod_tsup_#{System.unique_integer([:positive])}"}
      )

    parent = self()

    start_supervised!(
      {SessionLane,
       session_key: "holder",
       db: ctx.db,
       task_sup: task_sup,
       on_terminal: fn "holder", seq -> send(parent, {:lane_terminal, seq}) end,
       runner: fn turn ->
         send(parent, {:lane_running, turn.seq})

         if turn.message_id == "lane-cancel" do
           receive do: (:never -> :ok)
         else
           {:ok, %{text: "done"}}
         end
       end}
    )

    since = System.system_time(:millisecond)

    assert {:ok, delivered_seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: "holder",
               message_id: "lane-delivered",
               origin: "user:fixture-owner",
               prompt: "Finish through SessionLane"
             })

    SessionLane.nudge("holder")
    assert_receive {:lane_terminal, ^delivered_seq}, 2_000

    until_delivered = System.system_time(:millisecond) + 1

    assert %{count: 1, p50Us: us, p95Us: us, maxUs: us} =
             TurnFinishMetrics.report(ctx.db, since, until_delivered)

    assert is_integer(us) and us >= 0

    assert {:ok, canceled_seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: "holder",
               message_id: "lane-cancel",
               origin: "user:fixture-owner",
               prompt: "Cancel through SessionLane"
             })

    SessionLane.nudge("holder")
    assert_receive {:lane_running, ^canceled_seq}, 2_000
    assert {:ok, %{seq: ^canceled_seq}} = SessionLane.cancel_current("holder")
    assert_receive {:lane_terminal, ^canceled_seq}, 2_000

    # Wait for the lane to settle the killed task's :DOWN handler (which loses
    # the terminal CAS and must not record a duplicate finish metric).
    assert {:ok, :ok} = SessionLane.at_turn_boundary("holder", fn -> :ok end)

    until_canceled = System.system_time(:millisecond) + 1

    assert %{count: 2} = TurnFinishMetrics.report(ctx.db, since, until_canceled)
  end

  test "report-only durably meters would-send events without leaving a wake", ctx do
    :ok = Org.put_setting(ctx.db, "holder-prod-mode", "report-only")
    :ok = Org.put_setting(ctx.db, "holder-prod-hourly-cap", "1")
    at = ctx.opened + @quiet

    for {due, count} <- [{at, 1}, {at + @quiet, 0}, {at + 2 * @quiet, 1}] do
      assert {:ok, {"report-only", ^count}} = HolderProd.sweep(ctx.db, due)
    end

    assert [] = notices(ctx.db)
    assert %{wakeId: nil, state: "scheduled"} = HolderProd.evidence(ctx.db, @assignment, "holder")

    assert [[first], [second]] =
             sql!(
               ctx.db,
               """
               SELECT detail FROM lifecycle_events
               WHERE kind='holder_prod_would_send' AND subject=?1 ORDER BY id
               """,
               [@assignment]
             )

    assert %{"repeatNumber" => 0, "episodeId" => episode, "at" => ^at} = JSON.decode!(first)
    assert %{"repeatNumber" => 1, "episodeId" => ^episode} = JSON.decode!(second)
  end

  defp gateway_wake(db, target, params) do
    Gateway.handlers(%{db: db})["wake"].(%{
      verb: "wake",
      origin: "session:holder",
      principal: {:session, "holder"},
      session_key: target,
      params: Map.put(params, :prompt, "Fixture follow-through")
    })
  end

  test "a linked queued turn and an unrelated running turn cover the holder", ctx do
    at = ctx.opened + @quiet

    sql!(
      ctx.db,
      """
      INSERT INTO turns(sessionKey,messageId,origin,prompt,assignmentId,status,createdAt,startedAt)
      VALUES ('holder','queued','user:fixture-owner','queued',?1,'queued',?2,NULL),
             ('holder','running','user:fixture-owner','running',NULL,'running',?2,?2)
      """,
      [@assignment, at]
    )

    sweep(ctx.db, at)
    assert notices(ctx.db) == []

    for message <- ["queued", "running"] do
      sql!(ctx.db, "UPDATE turns SET status='delivered',endedAt=?2 WHERE messageId=?1", [
        message,
        at + 1
      ])
    end

    sweep(ctx.db, at + @quiet)
    assert notices(ctx.db) == []
    sweep(ctx.db, at + @quiet + 1)
    assert [[_, "holder", "pending"]] = notices(ctx.db)
  end

  test "a queued turn alone suppresses holder prod", ctx do
    at = ctx.opened + @quiet

    sql!(
      ctx.db,
      """
      INSERT INTO turns(sessionKey,messageId,origin,prompt,status,createdAt,startedAt)
      VALUES ('holder','queued-only','user:fixture-owner','queued work','queued',?1,NULL)
      """,
      [at]
    )

    sweep(ctx.db, at)
    assert notices(ctx.db) == []
    refute HolderProd.evidence(ctx.db, @assignment, "holder")

    sql!(
      ctx.db,
      "UPDATE turns SET status='delivered',endedAt=?1 WHERE messageId='queued-only'",
      [at + 1]
    )

    sweep(ctx.db, at + @quiet)
    assert notices(ctx.db) == []
    sweep(ctx.db, at + @quiet + 1)
    assert [[_, "holder", "pending"]] = notices(ctx.db)
  end

  test "a harness park fence or unresolved park/kill process suppresses holder prod", ctx do
    at = ctx.opened + @quiet

    sql!(
      ctx.db,
      "INSERT INTO harness_park_fences(adapterKey,requestedAt) VALUES ('codex:shared@test-host',?1)",
      [at]
    )

    sweep(ctx.db, at)
    assert notices(ctx.db) == []
    refute HolderProd.evidence(ctx.db, @assignment, "holder")

    sql!(ctx.db, "DELETE FROM harness_park_fences WHERE adapterKey='codex:shared@test-host'")

    for {state, index} <- Enum.with_index(["park_requested", "kill_failed"], 1) do
      launch_id = "launch-#{state}-#{index}"

      sql!(
        ctx.db,
        """
        INSERT INTO harness_processes
          (launchId,adapterKey,harness,preset,host,helperPath,identityPath,launchSequence,state,createdAt)
        VALUES (?1,'codex:shared@test-host','codex','shared','test-host','/bin/helper','/tmp/id',?2,?3,?4)
        """,
        [launch_id, index, state, at]
      )

      sweep(ctx.db, at)
      assert notices(ctx.db) == []
      refute HolderProd.evidence(ctx.db, @assignment, "holder")

      sql!(ctx.db, "UPDATE harness_processes SET resolvedAt=?1 WHERE launchId=?2", [at, launch_id])
    end

    assert %{state: "scheduled"} = HolderProd.evidence(ctx.db, @assignment, "holder")
    sweep(ctx.db, at)
    assert [[_, "holder", "pending"]] = notices(ctx.db)
  end

  test "sweep cancels stale pending prods when a holder becomes fenced or queued and frees cap slots",
       ctx do
    :ok = Org.put_setting(ctx.db, "holder-prod-hourly-cap", "1")

    for {key, host, assignment_id} <- [
          {"healthy", "other-host", "asg_healthy"},
          {"third", "third-host", "asg_third"}
        ] do
      Org.create(ctx.db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "fixture-owner",
        origin: "user:fixture-owner",
        archetype: "default",
        harness: "codex",
        provider: "openai",
        model: Model.new("fixture"),
        host: host
      })

      sql!(
        ctx.db,
        """
        INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
        VALUES (?1,'fixture work',?2,'other',?3,'open')
        """,
        [assignment_id, key, ctx.opened]
      )
    end

    at = ctx.opened + @quiet
    assert {:ok, {"sending", 1}} = HolderProd.sweep(ctx.db, at)
    assert [[holder_wake, "holder", "pending"]] = notices(ctx.db)

    # A still-valid pending prod keeps its slot and is not canceled.
    assert {:ok, {"sending", 0}} = HolderProd.sweep(ctx.db, at + 1)
    assert [[^holder_wake, "holder", "pending"]] = notices(ctx.db)

    # Fencing the pending prod's holder cancels it on sweep and frees the slot.
    sql!(
      ctx.db,
      "INSERT INTO harness_park_fences(adapterKey,requestedAt) VALUES ('codex:shared@test-host',?1)",
      [at + 2]
    )

    assert {:ok, {"sending", 1}} = HolderProd.sweep(ctx.db, at + 2)

    assert [[^holder_wake, "holder", "canceled"], [healthy_wake, "healthy", "pending"]] =
             notices(ctx.db)

    # A queued turn on the new pending holder cancels its prod and frees the slot too.
    sql!(
      ctx.db,
      """
      INSERT INTO turns(sessionKey,messageId,origin,prompt,status,createdAt,startedAt)
      VALUES ('healthy','healthy-queued','user:fixture-owner','queued work','queued',?1,NULL)
      """,
      [at + 3]
    )

    assert {:ok, {"sending", 1}} = HolderProd.sweep(ctx.db, at + 3)

    assert [
             [^holder_wake, "holder", "canceled"],
             [^healthy_wake, "healthy", "canceled"],
             [_third_wake, "third", "pending"]
           ] = notices(ctx.db)
  end

  test "custody transfer disarms the old pending source and starts a fresh interval", ctx do
    sweep(ctx.db, ctx.opened + @quiet)
    assert [[previous, "holder", "pending"]] = notices(ctx.db)

    assert %{"appliedAt" => transferred} =
             Tightbeam.Gateway.handlers(%{db: ctx.db})["session-custody-transfer"].(%{
               principal: {:user, "fixture-owner"},
               params: %{
                 from_session_key: "holder",
                 to_session_key: "successor",
                 idempotency_key: "fixture-transfer"
               }
             })

    assert %{state: "canceled"} = Wakes.get(ctx.db, previous)
    refute HolderProd.evidence(ctx.db, @assignment, "holder")

    assert %{holderSessionKey: "successor", quietSince: ^transferred, wakeId: nil} =
             HolderProd.evidence(ctx.db, @assignment, "successor")

    assert %{
             holderProd: %{holderSessionKey: "successor", wakeId: nil, repeatNumber: nil}
           } = assignment_readback(ctx.db)

    sweep(ctx.db, transferred + @quiet - 1)
    assert [[^previous, "holder", "canceled"]] = notices(ctx.db)
    sweep(ctx.db, transferred + @quiet)
    assert [[^previous, "holder", "canceled"], [_, "successor", "pending"]] = notices(ctx.db)
  end

  defp assignment_readback(db) do
    Assignments.__handle__(db, "assignment-get", %{
      principal: {:user, "fixture-owner"},
      params: %{assignment_id: @assignment}
    })
  end

  defp notices(db) do
    sql!(db, """
    SELECT wakeId,sessionKey,state FROM wakes
    WHERE obligationRef LIKE 'assignment-holder-prod-v1:%' ORDER BY rowid
    """)
  end

  defp finish_prod(db, wake_id) do
    assert %{state: "fired", delivered_turn_seq: seq} = Wakes.get(db, wake_id)
    assert {:ok, %{seq: ^seq} = turn} = Ledger.claim_next(db, "holder", "fixture")
    assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert [[ended]] = sql!(db, "SELECT endedAt FROM turns WHERE seq=?1", [seq])
    ended
  end

  defp start_scheduler(db) do
    start_supervised!(
      {Wakes,
       db: db,
       name: nil,
       deliver: fn _ -> :ok end,
       delivery_opts: [
         conn_registry: :holder_prod_test_registry,
         lane_manager: :holder_prod_test_lane
       ]}
    )
  end

  defp sweep(db, at) do
    assert {:ok, {"sending", _count}} = HolderProd.sweep(db, at)
  end

  defp record_wait(db, creator, recipient, due_at, wait) do
    options =
      case wait do
        :timed ->
          %{}

        :fact ->
          %{condition_kind: "assignment-landed", condition_scope: @assignment}

        :predicate ->
          %{wait_mode: "dependency", predicate: %{"conditions" => []}}

        :after_turn ->
          %{wait_mode: "after-turn", originating_turn_seq: 1}

        :holder_continuation ->
          %{
            wait_mode: "dependency",
            predicate: %{"conditions" => []},
            obligation_ref: @assignment,
            owner_user_id: "fixture-owner"
          }
      end

    assert {:ok, wake} =
             DB.transaction(db, fn %Txn{} = txn ->
               Wakes.schedule_in_txn(
                 txn,
                 Map.merge(options, %{
                   origin: "session:" <> creator,
                   creator_session_key: creator,
                   session_key: recipient,
                   assignment_id: @assignment,
                   due_at: due_at,
                   prompt: "fixture wait"
                 })
               )
             end)

    if wait == :holder_continuation do
      sql!(
        db,
        """
        INSERT INTO supervision_liveness_sidecar
          (wakeId,assignmentId,controllerOrigin,controllerState)
        VALUES (?1,?2,'holder_continuation','pending')
        """,
        [wake.wake_id, @assignment]
      )
    end
  end

  defp sql!(db, query, bindings \\ []) do
    {:ok, rows} = DB.query(db, query, bindings)
    rows
  end
end
