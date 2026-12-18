defmodule Tightbeam.RateLimitReleaseTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    AccountSelection,
    DB,
    HarnessHealth,
    HarnessProcess,
    LaneManager,
    Ledger,
    Org,
    ProviderAccounts,
    RateLimitReset,
    Wakes
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.HarnessHealth.RecoverySchedule

  @key {:claude, "shared", "testhost"}
  @past DateTime.to_unix(~U[2025-08-14 23:00:00Z], :millisecond)
  @error %{
    "code" => -32_603,
    "data" => %{"errorKind" => "rate_limit"},
    "message" => "Internal error: You've hit your weekly limit · resets Aug 15, 12am (UTC)"
  }
  @codex_error %{
    "code" => -32_603,
    "data" => %{"codexErrorInfo" => "usageLimitExceeded"},
    "message" => "Internal error"
  }

  setup do
    db = :"reset_release_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    ensure_main_session(db, "tester")

    for key <- ["k1", "k2"] do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "tester",
        origin: "user:tester",
        archetype: "coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Tightbeam.Model.new("claude-sonnet-5")
      })
    end

    %{db: db}
  end

  test "terminal failure persists the stated reset before the shared incident opens", %{db: db} do
    before_failure = System.system_time(:millisecond)
    error = reset_error(before_failure + 3_600_000)
    fail_turn(db, "k1", error)
    refute HarnessProcess.parked?(db, @key)

    assert {:ok, [[first, due_at, nil]]} =
             DB.query(db, """
             SELECT w.wakeId,w.dueAt,o.incidentId FROM wakes w
             JOIN harness_health_observations o ON o.id=w.prompt
             WHERE w.consumer='rate_limit_reset'
             """)

    assert due_at == Tightbeam.Harness.Claude.reset_deadline(error, before_failure)
    fail_turn(db, "k2", error)
    assert HarnessProcess.parked?(db, @key)

    assert {:ok, [[2]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE consumer='rate_limit_reset'")

    assert {:ok, [[2]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harness_health_observations WHERE incidentId IS NOT NULL"
             )

    assert {:ok, {:deferred, :before_reset}} = RateLimitReset.release(db, %{wake_id: first})
    assert HarnessProcess.parked?(db, @key)
  end

  test "an overdue reset recovered on scheduler boot releases queued lanes without claiming success",
       %{db: db} do
    error = %{
      @error
      | "message" => "You've hit your weekly limit · resets Sep 21 at 11pm (America/Los_Angeles)"
    }

    observed = DateTime.to_unix(~U[2025-09-20 10:00:00Z], :millisecond)
    {incident, wake} = observe_reset(db, "old-limit", error, observed)
    assert wake.due_at == DateTime.to_unix(~U[2025-09-22 06:00:00Z], :millisecond)
    assert HarnessProcess.parked?(db, @key)
    manager = start_queue_runner(db)

    seqs =
      for key <- ["k1", "k2"] do
        seq = enqueue(db, key)
        :ok = LaneManager.ensure_lane(manager, key)
        [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, key)
        :sys.get_state(lane)
        assert {:ok, [["queued"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq])
        seq
      end

    start_supervised!(
      {Wakes,
       db: db,
       name: Tightbeam.WakeScheduler,
       deliver: fn _ -> :retry end,
       internal_consumers: %{"rate_limit_reset" => &RateLimitReset.release(db, &1)}}
    )

    started =
      for _ <- seqs do
        assert_receive {:started, seq, runner}, 5_000
        {seq, runner}
      end

    assert Enum.sort(Enum.map(started, &elem(&1, 0))) == Enum.sort(seqs)
    refute HarnessProcess.parked?(db, @key)
    assert HarnessHealth.get(db, incident.id).state == "open"

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harness_health_observations WHERE evidenceKind='normal-turn-success'"
             )

    assert {:ok, [["fired"]]} =
             DB.query(db, "SELECT state FROM wakes WHERE wakeId=?1", [wake.wake_id])

    assert {:ok, :already_consumed} = RateLimitReset.release(db, wake)
    Enum.each(started, fn {_, runner} -> send(runner, :finish) end)
  end

  @tag timeout: 70_000
  test "the scheduler releases at the stated reset without a poll or manual repair", %{db: db} do
    reset_at = (div(System.system_time(:millisecond), 60_000) + 1) * 60_000
    error = reset_error(reset_at)
    fail_turn(db, "k1", error)
    fail_turn(db, "k2", error)
    assert HarnessProcess.parked?(db, @key)

    assert {:ok, [[^reset_at]]} =
             DB.query(db, "SELECT DISTINCT dueAt FROM wakes WHERE consumer='rate_limit_reset'")

    parent = self()

    start_supervised!(
      {Wakes,
       db: db,
       name: Tightbeam.WakeScheduler,
       deliver: fn _ -> :retry end,
       internal_consumers: %{
         "rate_limit_reset" => fn wake ->
           result = RateLimitReset.release(db, wake)

           unless HarnessProcess.parked?(db, @key) do
             send(parent, {:released, System.system_time(:millisecond)})
           end

           result
         end
       }}
    )

    assert_receive {:released, released_at}, 65_000
    assert released_at >= reset_at
    assert released_at - reset_at < 5_000
    refute HarnessProcess.parked?(db, @key)
  end

  test "an earlier reset cannot release a later stated limit in the same incident", %{db: db} do
    {incident, early} = observe_reset(db, "early", @error, @past)
    future_at = System.system_time(:millisecond)
    later_error = reset_error(future_at + 3_600_000)
    {same, later} = observe_reset(db, "later", later_error, future_at)
    assert same.id == incident.id
    assert later.due_at > future_at
    assert {:ok, :ok} = RateLimitReset.release(db, early)
    assert HarnessProcess.parked?(db, @key)

    assert {:ok, [["pending"]]} =
             DB.query(db, "SELECT state FROM wakes WHERE wakeId=?1", [later.wake_id])
  end

  test "a later unknown reset keeps the existing pending wake and deadline", %{db: db} do
    now = System.system_time(:millisecond)
    {incident, wake} = observe_reset(db, "known-reset", reset_error(now + 3_600_000), now)
    fail_turn(db, "k2", %{@error | "message" => "You've hit your usage limit, resets later"})

    assert {:ok, [[wake_id, due_at, "pending"]]} =
             DB.query(db, """
             SELECT wakeId,dueAt,state FROM wakes WHERE consumer='rate_limit_reset'
             """)

    assert wake_id == wake.wake_id
    assert due_at == wake.due_at
    assert {:ok, {:deferred, :before_reset}} = RateLimitReset.release(db, wake)
    assert HarnessProcess.parked?(db, @key)

    make_due!(db, wake)
    assert {:ok, :ok} = RateLimitReset.release(db, wake)
    refute HarnessProcess.parked?(db, @key)
    assert HarnessHealth.get(db, incident.id).state == "open"
  end

  test "a stale reset from a resolved incident cannot release a new hold", %{db: db} do
    {incident, old} = observe_reset(db, "old", @error, @past)

    assert {:resolved, _} =
             HarnessHealth.resolve(db, %{
               correlation_id: "success",
               harness: "claude",
               host: "testhost",
               failure_class: "rate-limit-dead",
               session_key: "k1",
               assignment_id: nil,
               observed_at: @past + 1,
               cause: "normal turn delivered",
               principal: "process:test"
             })

    {new, _} = observe_reset(db, "new", @error, @past + 2)
    refute new.id == incident.id
    assert {:ok, :ok} = RateLimitReset.release(db, old)
    assert HarnessProcess.parked?(db, @key)
  end

  test "retry limit rearms the open incident and duplicate observation does not rearm a consumed reset",
       %{db: db} do
    {incident, wake} = observe_reset(db, "first", @error, @past)
    assert {:ok, :ok} = RateLimitReset.release(db, wake)
    refute HarnessProcess.parked?(db, @key)
    {same, ^wake} = observe_reset(db, "first", @error, @past)
    assert same.id == incident.id
    refute HarnessProcess.parked?(db, @key)
    {same, retry} = observe_reset(db, "retry", @error, @past + 1)
    assert same.id == incident.id
    assert HarnessProcess.parked?(db, @key)
    assert {:ok, :ok} = RateLimitReset.release(db, retry)
    refute HarnessProcess.parked?(db, @key)
  end

  test "a newer already-due reset still owns the hold after the older wake fires", %{db: db} do
    {incident, early} = observe_reset(db, "older", @error, @past)
    {_, latest} = observe_reset(db, "newer", @error, @past + 1)
    seq = enqueue(db, "k2")
    before = fence(db)

    assert {:ok, :ok} = RateLimitReset.release(db, early)
    assert fence(db) == before
    assert_queued(db, seq)
    assert_release_count(db, incident.id, 0)

    assert {:ok, :ok} = RateLimitReset.release(db, latest)
    assert fence(db) == []
    assert_release_count(db, incident.id, 1)
  end

  test "a quota timer cannot clear a fence with unknown pre-upgrade ownership", %{db: db} do
    {incident, wake} = observe_reset(db, "legacy", @error, @past)

    # Recreate the additive tables as an upgrade would, with the original
    # fence, incident and wake still present and no inferred ownership.
    assert :ok = DB.execute(db, "DROP TABLE harness_park_fence_owners")
    assert :ok = DB.execute(db, "DROP TABLE harness_rate_limit_reset_owners")
    assert :ok = Tightbeam.Schema.ensure_all(db)
    assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM harness_park_fence_owners")

    seq = enqueue(db, "k2")
    before = fence(db)
    assert {:ok, :ok} = RateLimitReset.release(db, wake)
    assert fence(db) == before
    assert_queued(db, seq)
    assert_release_count(db, incident.id, 0)
    assert HarnessHealth.get(db, incident.id).state == "open"
  end

  @tag :review_regression
  test "first binding retains the strongest legacy pending deadline through a close", %{db: db} do
    now = System.system_time(:millisecond)
    {incident, legacy} = observe_reset(db, "legacy-later", reset_error(now + 7_200_000), now)
    upgrade_without_owners!(db)
    before = fence(db)
    {_, shorter} = observe_reset(db, "new-shorter", reset_error(now + 3_600_000), now)

    assert {:ok, :no_launch} = HarnessProcess.begin_close(db, @key)
    assert :ok = HarnessProcess.finish_close(db, @key, :no_launch, :ok)
    manager = start_queue_runner(db)
    seq = enqueue(db, "k2")
    :ok = LaneManager.ensure_lane(manager, "k2")

    make_due!(db, shorter)
    assert {:ok, :ok} = RateLimitReset.release(db, shorter)
    assert fence(db) == before
    assert_queued(db, seq)
    assert_release_count(db, incident.id, 0)
    assert_wake_states(db, [{legacy, "pending"}, {shorter, "fired"}])
    refute_received {:started, ^seq, _}

    make_due!(db, legacy)
    assert {:ok, :ok} = RateLimitReset.release(db, legacy)
    assert_receive {:started, ^seq, runner}, 5_000
    assert fence(db) == []
    assert_release_count(db, incident.id, 1)
    assert_wake_states(db, [{legacy, "fired"}, {shorter, "fired"}])
    assert HarnessHealth.get(db, incident.id).state == "open"
    send(runner, :finish)
  end

  @tag :review_regression
  test "upgrading a proved legacy release preserves admission through repeated closes", %{db: db} do
    {incident, wake, released_at} = release_before_upgrade!(db)
    fail_turn(db, "k1", %{@error | "message" => "You've hit your usage limit"})
    upgrade_without_owners!(db)

    manager = start_queue_runner(db)

    for _ <- 1..2 do
      assert {:ok, :no_launch} = HarnessProcess.begin_close(db, @key)
      seq = enqueue(db, "k2")
      :ok = LaneManager.ensure_lane(manager, "k2")
      assert_queued(db, seq)

      assert :ok = HarnessProcess.finish_close(db, @key, :no_launch, :ok)
      assert fence(db) == []
      assert_receive {:started, ^seq, runner}, 5_000
      send(runner, :finish)
      assert :ok = LaneManager.ensure_lane(manager, "k2")
      refute_receive {:started, ^seq, _}, 25
    end

    incident_id = incident.id
    wake_id = wake.wake_id

    assert {:ok, [[^wake_id, ^released_at]]} =
             DB.query(
               db,
               "SELECT wakeId,releasedAt FROM harness_rate_limit_reset_owners WHERE incidentId=?1",
               [incident_id]
             )

    assert_wake_states(db, [{wake, "fired"}])
    assert_release_count(db, incident_id, 1)
    assert HarnessHealth.get(db, incident_id).state == "open"

    assert {:ok, [[1, 0, 0, 0]]} =
             DB.query(db, """
             SELECT count(*),count(redeliveryTurnSeq),count(cycleReleaseCorrelation),
                    count(cycleReleaseTurnSeq) FROM health_redelivery_attempts
             """)
  end

  test "a newer pending reset disqualifies a legacy release with no surviving fence", %{db: db} do
    {incident, wake, _} = release_before_upgrade!(db)
    now = System.system_time(:millisecond)
    {_, newer} = observe_reset(db, "legacy-newer", reset_error(now + 3_600_000), now)
    # Keep the pending evidence even when the old physical fence is absent.
    assert :ok = HarnessProcess.complete_park(db, @key)
    upgrade_without_owners!(db)

    assert {:ok, :no_launch} = HarnessProcess.begin_close(db, @key)
    assert :ok = HarnessProcess.finish_close(db, @key, :no_launch, :ok)
    assert HarnessProcess.parked?(db, @key)
    assert_release_count(db, incident.id, 1)
    assert_wake_states(db, [{wake, "fired"}, {newer, "pending"}])

    make_due!(db, newer)
    assert {:ok, :ok} = RateLimitReset.release(db, newer)
    assert fence(db) == []
    assert_release_count(db, incident.id, 2)
  end

  test "a proved legacy release does not clear a surviving ambiguous park", %{db: db} do
    {incident, _wake, _} = release_before_upgrade!(db)
    assert {:ok, :no_launch} = HarnessProcess.begin_close(db, @key)
    before = fence(db)
    upgrade_without_owners!(db)
    assert {:ok, []} = HarnessProcess.reconcile_failed_parks(db)
    assert fence(db) == before
    assert_release_count(db, incident.id, 1)
    assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM harness_rate_limit_reset_owners")
  end

  test "a fired legacy wake with a mismatched release event cannot establish maturity", %{db: db} do
    {incident, wake, _} = release_before_upgrade!(db)

    assert {:ok, []} =
             DB.query(
               db,
               """
               UPDATE lifecycle_events SET detail=json_set(detail, '$.resetAt', 0)
               WHERE subject=?1 AND kind='rate_limit_hold_released'
               """,
               [incident.id]
             )

    upgrade_without_owners!(db)
    assert {:ok, :no_launch} = HarnessProcess.begin_close(db, @key)
    assert :ok = HarnessProcess.finish_close(db, @key, :no_launch, :ok)
    assert HarnessProcess.parked?(db, @key)
    assert_wake_states(db, [{wake, "fired"}])
    assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM harness_rate_limit_reset_owners")
  end

  test "startup legacy-release recovery reaches wakes and history only by key", %{db: db} do
    sql = "EXPLAIN QUERY PLAN " <> RateLimitReset.legacy_release_recovery_sql()
    assert {:ok, plan} = DB.query(db, sql, ["rate_limit_reset", "claude"])
    details = Enum.map(plan, &List.last/1)
    scan = ~r/^SCAN (e|o|w|i|newer|pending|lifecycle_events|wakes)\b/
    refute Enum.any?(details, &(&1 =~ scan)), inspect(details)

    # A state-only range over wakes walks every fired wake ever recorded.
    keyed = [
      ~r/^SEARCH i USING INDEX harness_health_one_open_class /,
      ~r/^SEARCH e USING .*\(subject=\? AND kind=\?\)/,
      ~r/^SEARCH o USING .*\(id=\?\)/,
      ~r/^SEARCH w USING .*\(wakeId=/,
      ~r/^SEARCH newer USING .*\(incidentId=/,
      ~r/^SEARCH pending USING .*\(wakeId=/
    ]

    for access <- keyed do
      assert Enum.any?(details, &(&1 =~ access)), inspect({access, details})
    end
  end

  test "legacy-release recovery records the same owner amid unrelated wakes and history",
       %{db: db} do
    {incident, wake, released_at} = release_before_upgrade!(db)

    assert {:ok, []} =
             DB.query(
               db,
               """
               WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<500)
               INSERT INTO wakes (wakeId,sessionKey,origin,prompt,consumer,dueAt,state,createdAt,firedAt)
               SELECT 'rate-limit-reset:noise-' || i, 'k1', 'process:tightbeam', 'noise-' || i,
                      'rate_limit_reset', ?1 + i, CASE WHEN i % 2 THEN 'fired' ELSE 'pending' END,
                      ?1 + i, CASE WHEN i % 2 THEN ?1 + i END
               FROM n
               """,
               [@past]
             )

    assert {:ok, []} =
             DB.query(
               db,
               """
               WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<500)
               INSERT INTO lifecycle_events (ts,kind,subject,detail)
               SELECT ?1 + i, 'rate_limit_hold_released', 'noise-incident-' || i,
                      json_object('observationId','noise-' || i,'resetAt',?1 + i,'releasedAt',?1 + i)
               FROM n
               """,
               [@past]
             )

    upgrade_without_owners!(db)
    wake_id = wake.wake_id

    owners = "SELECT incidentId,wakeId,releasedAt FROM harness_rate_limit_reset_owners"
    assert {:ok, [[incident_id, ^wake_id, ^released_at]]} = DB.query(db, owners)
    assert incident_id == incident.id
  end

  @tag :tmp_dir
  @tag :recursive_sweep_regression
  test "an ordinary failed-stop sweep reports release after recovering readable identity", %{
    db: db,
    tmp_dir: tmp
  } do
    seed_launch!(db)
    assert {:ok, row} = HarnessProcess.begin_close(db, @key)
    assert :ok = HarnessProcess.settle_park_results(db, [{@key, row, {:error, :kill_failed}}])
    calls = seed_readable_identity!(db, tmp)

    assert {:ok, released} = HarnessProcess.reconcile_failed_parks(db)
    assert_recursed_to_census(db, calls)
    assert fence(db) == []
    assert released == ["claude:shared@testhost"]
    assert_failed_park_reconciled(db)
  end

  @tag :tmp_dir
  test "settling a failed direct park retains an independent close on that launch", %{
    db: db,
    tmp_dir: tmp
  } do
    seed_launch!(db)
    assert {:ok, park} = HarnessProcess.begin_park(db, @key)
    assert {:ok, close} = HarnessProcess.begin_close(db, @key)

    assert {:error, {:kill_failed, :test_refusal}} =
             HarnessProcess.record_park_failure(db, park, :test_refusal)

    calls = seed_readable_identity!(db, tmp)
    before = fence(db)
    assert {:ok, []} = HarnessProcess.reconcile_failed_parks(db)
    assert_recursed_to_census(db, calls)
    assert fence(db) == before

    assert :ok = HarnessProcess.finish_close(db, @key, close, :ok)
    assert fence(db) == []
  end

  for {mixed?, recursive?} <- [{false, false}, {true, false}, {true, true}] do
    @tag :tmp_dir
    @tag review_regression: not mixed?, recursive_sweep_regression: recursive?
    test "failed-stop sweep nudges once (ordinary release: #{mixed?}, readable identity: #{recursive?})",
         %{db: db, tmp_dir: tmp} do
      mixed? = unquote(mixed?)
      recursive? = unquote(recursive?)
      {incident, wake} = observe_reset(db, "swept-reset", @error, @past)
      seed_launch!(db)
      assert {:ok, []} = DB.query(db, "UPDATE sessions SET host='other' WHERE sessionKey='k1'")
      assert {:ok, :no_launch} = HarnessProcess.begin_close(db, {:claude, "shared", "other"})

      seq = enqueue(db, "k2")
      other = enqueue(db, "k1")
      manager = start_queue_runner(db)
      await_sweep!(manager)
      [{timed_lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k2")
      [{other_lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
      assert_queued(db, seq)
      assert_queued(db, other)

      assert {:ok, row} = HarnessProcess.begin_close(db, @key)
      assert :ok = HarnessProcess.settle_park_results(db, [{@key, row, {:error, :kill_failed}}])

      calls =
        if recursive? do
          seed_readable_identity!(db, tmp)
        else
          # A complete process census can prove this synthetic PID/group absent.
          assert {:ok, []} =
                   DB.query(
                     db,
                     "UPDATE harness_processes SET osPid=999999999,processGroupId=999999999 WHERE launchId='test-launch'"
                   )

          nil
        end

      assert {:ok, :ok} = RateLimitReset.release(db, wake)
      assert_queued(db, seq)

      if mixed? do
        assert {:ok, []} =
                 DB.query(db, """
                 INSERT INTO harness_park_fences (adapterKey,requestedAt,generation)
                 VALUES ('codex:shared@other',1,'ordinary-orphan')
                 """)
      end

      :erlang.trace(timed_lane, true, [:receive])
      :erlang.trace(other_lane, true, [:receive])
      assert :ok = LaneManager.reconcile(manager)
      assert_receive {:trace, ^timed_lane, :receive, {:"$gen_cast", :nudge}}, 5_000
      assert_receive {:started, ^seq, runner}, 5_000
      await_sweep!(manager)

      if mixed? do
        assert_receive {:trace, ^other_lane, :receive, {:"$gen_cast", :nudge}}, 1_000
      end

      refute_receive {:trace, ^timed_lane, :receive, {:"$gen_cast", :nudge}}, 100
      refute_received {:trace, ^other_lane, :receive, {:"$gen_cast", :nudge}}
      if recursive?, do: assert_recursed_to_census(db, calls)
      assert_failed_park_reconciled(db)
      assert_queued(db, other)
      assert fence(db) == []
      assert_release_count(db, incident.id, 1)
      assert HarnessHealth.get(db, incident.id).state == "open"
      send(runner, :finish)
      refute_receive {:started, ^seq, _}, 25
    end
  end

  test "reset scheduling and rearming leave a running launch alone through a normal answer", %{
    db: db
  } do
    seed_launch!(db)
    answer = enqueue(db, "k1")
    assert {:ok, turn} = Ledger.claim_next(db, "k1", "already-in-flight")
    {incident, initial} = observe_reset(db, "initial", @error, @past)
    assert {:ok, :ok} = RateLimitReset.release(db, initial)

    now = System.system_time(:millisecond)
    {_, retry} = observe_reset(db, "retry-while-running", reset_error(now + 3_600_000), now)
    assert HarnessProcess.parked?(db, @key)

    assert [%{state: "running", park_requested_at: nil, kill_attempted_at: nil}] =
             HarnessProcess.list(db)

    session = Org.get(db, "k1")

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, answer, "delivered", "done",
                        owner_lease: turn.owner_lease
                      )

               HarnessHealth.resolve_normal_turn_in_txn(
                 txn,
                 session,
                 Map.put(turn, :session_key, "k1")
               )
             end)

    assert fence(db) == []
    assert HarnessHealth.get(db, incident.id).state == "resolved"
    assert {:ok, {:deferred, :before_reset}} = RateLimitReset.release(db, retry)
    make_due!(db, retry)
    assert {:ok, :ok} = RateLimitReset.release(db, retry)
    assert_release_count(db, incident.id, 1)

    assert [%{state: "running", park_requested_at: nil, kill_attempted_at: nil}] =
             HarnessProcess.list(db)
  end

  for launch? <- [true, false], reset_first? <- [true, false] do
    test "close/reset overlap preserves each owner (launch: #{launch?}, reset first: #{reset_first?})",
         %{db: db} do
      launch? = unquote(launch?)
      reset_first? = unquote(reset_first?)
      if launch?, do: seed_launch!(db)

      # Cover a close begun both before and after incident opening.
      prior = if reset_first?, do: HarnessProcess.begin_close(db, @key)
      now = System.system_time(:millisecond)
      {incident, wake} = observe_reset(db, "close-overlap", reset_error(now + 3_600_000), now)
      {:ok, row} = prior || HarnessProcess.begin_close(db, @key)
      assert row == :no_launch == !launch?
      before = fence(db)
      seq = enqueue(db, "k2")
      manager = start_queue_runner(db)
      :ok = LaneManager.ensure_lane(manager, "k2")
      assert_queued(db, seq)

      finish_close = fn ->
        if launch?, do: record_terminal_launch!(db)

        if launch? do
          assert :ok = HarnessProcess.finish_close(db, @key, row, :ok)
        else
          assert :ok = HarnessProcess.settle_park_results(db, [{@key, row, :ok}])
        end
      end

      if reset_first? do
        make_due!(db, wake)
        assert {:ok, :ok} = RateLimitReset.release(db, wake)
        assert {:ok, []} = HarnessProcess.reconcile_failed_parks(db)
      else
        finish_close.()
        assert {:ok, {:deferred, :before_reset}} = RateLimitReset.release(db, wake)
      end

      assert fence(db) == before
      assert_queued(db, seq)
      assert_release_count(db, incident.id, 0)
      refute_received {:started, ^seq, _}

      if reset_first? do
        finish_close.()
      else
        make_due!(db, wake)
        assert {:ok, :ok} = RateLimitReset.release(db, wake)
      end

      assert_receive {:started, ^seq, runner}, 5_000
      assert fence(db) == []
      assert_release_count(db, incident.id, 1)
      assert HarnessHealth.get(db, incident.id).state == "open"
      assert {:ok, :already_consumed} = RateLimitReset.release(db, wake)
      send(runner, :finish)
      refute_received {:started, ^seq, _}
    end
  end

  test "a later close does not revive a released quota hold or duplicate the release event", %{
    db: db
  } do
    {incident, wake} = observe_reset(db, "released-before-close", @error, @past)
    assert {:ok, :ok} = RateLimitReset.release(db, wake)
    assert fence(db) == []

    assert {:ok, :no_launch} = HarnessProcess.begin_close(db, @key)
    assert HarnessProcess.parked?(db, @key)
    assert :ok = HarnessProcess.finish_close(db, @key, :no_launch, :ok)
    assert fence(db) == []
    assert HarnessHealth.get(db, incident.id).state == "open"
    assert_release_count(db, incident.id, 1)
  end

  test "an unproved no-launch shutdown holds until coordinator boot", %{db: db} do
    {incident, wake} = observe_reset(db, "shutdown-failed", @error, @past)
    assert {:ok, :no_launch} = HarnessProcess.begin_close(db, @key)

    assert :ok =
             HarnessProcess.settle_park_results(db, [
               {@key, :no_launch, {:error, :shutdown_budget_exhausted}}
             ])

    before = fence(db)
    assert {:ok, :ok} = RateLimitReset.release(db, wake)
    assert {:ok, []} = HarnessProcess.reconcile_failed_parks(db)
    assert fence(db) == before
    assert_release_count(db, incident.id, 0)

    # With no launch on the ledger, boot ends the earlier coordinator's
    # ownership. The consumed effective reset still allows admission.
    assert :ok = HarnessProcess.reconcile(db)
    assert fence(db) == []
    assert_release_count(db, incident.id, 1)
    assert HarnessHealth.get(db, incident.id).state == "open"
  end

  test "rearming and firing a reset preserve a failed kill", %{db: db} do
    seed_launch!(db)
    {incident, wake} = observe_reset(db, "kill-failure", @error, @past)
    assert {:ok, row} = HarnessProcess.begin_close(db, @key)
    assert :ok = HarnessProcess.settle_park_results(db, [{@key, row, {:error, :kill_failed}}])
    before = fence(db)
    seq = enqueue(db, "k2")
    assert [%{state: "kill_failed"} = failed] = HarnessProcess.list(db)

    {_, retry} = observe_reset(db, "another-limit", @error, @past + 1)
    assert [^failed] = HarnessProcess.list(db)
    assert {:ok, :ok} = RateLimitReset.release(db, wake)
    assert {:ok, :ok} = RateLimitReset.release(db, retry)
    assert fence(db) == before
    assert_queued(db, seq)
    assert_release_count(db, incident.id, 0)
    assert [^failed] = HarnessProcess.list(db)
  end

  test "a typed error without a reset retains the hold without inventing a deadline", %{db: db} do
    # Plan-limit wording without a reset: account-wide, so it still fences.
    error = %{@error | "message" => "You've hit your usage limit"}
    fail_turn(db, "k1", error)
    fail_turn(db, "k2", error)
    assert HarnessProcess.parked?(db, @key)

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE consumer='rate_limit_reset'")
  end

  test "credential change moves an open usage-limit recovery cycle to now", %{db: db} do
    now = System.system_time(:millisecond)
    error = reset_error(now + 3_600_000)
    fail_turn(db, "k1", error)
    fail_turn(db, "k2", error)

    assert {:ok, [[incident_id, opened_at]]} =
             DB.query(
               db,
               "SELECT id,openedAt FROM harness_health_incidents WHERE state='open' AND failureClass='rate-limit-dead'"
             )

    assert {:ok, [[initial_due]]} =
             DB.query(db, "SELECT dueAt FROM harness_health_recovery_schedules WHERE holdId=?1", [
               incident_id
             ])

    assert initial_due == opened_at + 120_000
    assert :ok = RecoverySchedule.credential_changed(db, :anthropic, "testhost")

    assert {:ok, [[due_at]]} =
             DB.query(db, "SELECT dueAt FROM harness_health_recovery_schedules WHERE holdId=?1", [
               incident_id
             ])

    assert due_at <= System.system_time(:millisecond)
    assert :ok = RecoverySchedule.credential_changed(db, :openai, "testhost")
  end

  test "an unresolved recovery cycle backs off after the two-minute first check", %{db: db} do
    opened_at = System.system_time(:millisecond)

    {incident, _wake} =
      observe_reset(db, "backoff", reset_error(opened_at + 3_600_000), opened_at)

    first_due = opened_at + 120_000

    assert [%{"hold_id" => hold_id, "cycle_id" => cycle_id}] =
             RecoverySchedule.fire_due(db, first_due)

    assert hold_id == incident.id

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               RecoverySchedule.finish_cycle_in_txn(txn, hold_id, cycle_id, first_due)
             end)

    assert {:ok, [[next_due]]} =
             DB.query(db, "SELECT dueAt FROM harness_health_recovery_schedules WHERE holdId=?1", [
               hold_id
             ])

    assert next_due == first_due + 240_000
  end

  test "OpenAI credential change rechecks an open Codex usage-limit hold", %{db: db} do
    for key <- ["c1", "c2"] do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "tester",
        origin: "user:tester",
        archetype: "coder",
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Tightbeam.Model.new("gpt-5")
      })

      fail_turn(db, key, @codex_error)
    end

    assert {:ok, [[incident_id, opened_at]]} =
             DB.query(
               db,
               "SELECT id,openedAt FROM harness_health_incidents WHERE harness='codex' AND state='open' AND failureClass='rate-limit-dead'"
             )

    assert {:ok, [[initial_due]]} =
             DB.query(db, "SELECT dueAt FROM harness_health_recovery_schedules WHERE holdId=?1", [
               incident_id
             ])

    assert initial_due == opened_at + 120_000
    assert :ok = RecoverySchedule.credential_changed(db, :openai, "testhost")

    assert {:ok, [[due_at]]} =
             DB.query(db, "SELECT dueAt FROM harness_health_recovery_schedules WHERE holdId=?1", [
               incident_id
             ])

    assert due_at <= System.system_time(:millisecond)
  end

  defp upgrade_without_owners!(db) do
    assert :ok = DB.execute(db, "DROP TABLE harness_park_fence_owners")
    assert :ok = DB.execute(db, "DROP TABLE harness_rate_limit_reset_owners")
    assert :ok = Tightbeam.Schema.ensure_all(db)
  end

  defp release_before_upgrade!(db) do
    {incident, wake} = observe_reset(db, "legacy-released", @error, @past)
    assert {:ok, :ok} = RateLimitReset.release(db, wake)
    assert fence(db) == []

    assert {:ok, [[released_at]]} =
             DB.query(
               db,
               """
               SELECT json_extract(detail,'$.releasedAt') FROM lifecycle_events
               WHERE subject=?1 AND kind='rate_limit_hold_released'
               """,
               [incident.id]
             )

    {incident, wake, released_at}
  end

  defp assert_wake_states(db, wakes) do
    for {%{wake_id: wake_id}, state} <- wakes do
      assert {:ok, [[^state, observation]]} =
               DB.query(db, "SELECT state,prompt FROM wakes WHERE wakeId=?1", [wake_id])

      assert wake_id == "rate-limit-reset:" <> observation
    end
  end

  defp await_sweep!(manager, tries \\ 250)

  defp await_sweep!(manager, tries) do
    case :sys.get_state(manager).park_recovery do
      nil ->
        :ok

      _ when tries > 0 ->
        Process.sleep(10)
        await_sweep!(manager, tries - 1)

      _ ->
        flunk("failed-stop sweep did not finish")
    end
  end

  defp start_queue_runner(db) do
    parent = self()
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    task_sup = start_supervised!({Task.Supervisor, []})
    lane_sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    start_supervised!(
      {LaneManager,
       db: db,
       lane_sup: lane_sup,
       task_sup: task_sup,
       name: Tightbeam.LaneManager,
       runner: fn turn ->
         send(parent, {:started, turn.seq, self()})

         receive do
           :finish -> {:ok, %{text: "done"}}
         end
       end}
    )
  end

  defp fence(db) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT generation,requestedAt FROM harness_park_fences WHERE adapterKey=?1",
        ["claude:shared@testhost"]
      )

    rows
  end

  defp assert_queued(db, seq) do
    assert {:ok, [["queued", nil, nil]]} =
             DB.query(db, "SELECT status,owner,startedAt FROM turns WHERE seq=?1", [seq])
  end

  defp assert_release_count(db, incident_id, count) do
    assert {:ok, [[^count]]} =
             DB.query(
               db,
               "SELECT count(*) FROM lifecycle_events WHERE kind='rate_limit_hold_released' AND subject=?1",
               [incident_id]
             )
  end

  defp make_due!(db, wake) do
    assert {:ok, []} =
             DB.query(db, "UPDATE wakes SET dueAt=?2 WHERE wakeId=?1", [
               wake.wake_id,
               System.system_time(:millisecond) - 1
             ])
  end

  defp seed_launch!(db) do
    assert {:ok, []} =
             DB.query(db, """
             INSERT INTO harness_processes
               (launchId,adapterKey,harness,preset,host,helperPath,identityPath,
                launchSequence,state,createdAt)
             VALUES ('test-launch','claude:shared@testhost','claude','shared','testhost',
               '/fixture/helper','/fixture/identity',1,'running',1)
             """)
  end

  defp seed_readable_identity!(db, tmp) do
    identity = Path.join(tmp, "legacy.identity")
    helper = Path.join(tmp, "identity-check")
    calls = helper <> ".calls"
    File.write!(identity, "999999999\t999999999\tfixture-boot\ttest-launch\n")
    File.write!(helper, "#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$0.calls\"\nexit 1\n")
    File.chmod!(helper, 0o755)

    assert {:ok, []} =
             DB.query(
               db,
               """
               UPDATE harness_processes SET identityPath=?1,helperPath=?2
               WHERE launchId='test-launch'
               """,
               [identity, helper]
             )

    assert [%{state: "kill_failed", os_pid: nil, process_group_id: nil}] = HarnessProcess.list(db)
    calls
  end

  defp assert_recursed_to_census(db, calls) do
    assert File.read!(calls) == "harness-check\n"

    assert [
             %{
               state: "exited",
               os_pid: 999_999_999,
               process_group_id: 999_999_999,
               kill_sent_at: nil
             }
           ] = HarnessProcess.list(db)

    assert {:ok, [[detail]]} =
             DB.query(
               db,
               """
               SELECT detail FROM lifecycle_events
               WHERE kind='harness_launch_process_absent' AND subject='claude:shared@testhost'
               """
             )

    assert detail =~ "complete_process_snapshot_absent"
    assert detail =~ "test-launch"
  end

  defp assert_failed_park_reconciled(db) do
    assert {:ok, [[detail]]} =
             DB.query(
               db,
               """
               SELECT detail FROM lifecycle_events
               WHERE kind='harness_failed_park_reconciled' AND subject='claude:shared@testhost'
               """
             )

    assert detail =~ "test-launch"
  end

  defp record_terminal_launch!(db) do
    assert {:ok, []} =
             DB.query(db, """
             UPDATE harness_processes SET state='closed_gracefully',resolvedAt=2
             WHERE launchId='test-launch'
             """)
  end

  defp reset_error(reset_at) do
    reset = DateTime.from_unix!(reset_at, :millisecond)
    hour = rem(reset.hour + 11, 12) + 1
    period = if reset.hour < 12, do: "am", else: "pm"
    minute = reset.minute |> Integer.to_string() |> String.pad_leading(2, "0")
    %{@error | "message" => "Limit reached · resets #{hour}:#{minute}#{period} UTC"}
  end

  defp observe_reset(db, correlation, reason, at) do
    assert {:ok, {incident, wake}} =
             DB.transaction(db, fn txn ->
               result =
                 HarnessHealth.observe_in_txn(txn, %{
                   correlation_id: correlation,
                   harness: "claude",
                   host: "testhost",
                   failure_class: "rate-limit-dead",
                   evidence_kind: "authoritative-provider",
                   session_key: "k1",
                   assignment_id: nil,
                   observed_at: at,
                   cause: reason["message"],
                   principal: "process:test"
                 })

               {_, incident} = result

               RateLimitReset.schedule_in_txn(
                 txn,
                 %{harness: :claude, host: "testhost", session_key: "k1"},
                 result,
                 Tightbeam.Harness.Claude.reset_deadline(reason, at)
               )

               [[id, due_at]] =
                 Txn.q(
                   txn,
                   "SELECT wakeId,dueAt FROM wakes WHERE consumer='rate_limit_reset' AND prompt=?1",
                   [incident.observationId]
                 )

               {incident, %{wake_id: id, due_at: due_at}}
             end)

    {incident, wake}
  end

  defp enqueue(db, key) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: key,
        message_id: "message-#{System.unique_integer([:positive])}",
        origin: "user:tester",
        prompt: "queued work"
      })

    seq
  end

  defp fail_turn(db, key, reason) do
    seq = enqueue(db, key)
    {:ok, turn} = Ledger.claim_next(db, key, "test-owner")
    session = Org.get(db, key)

    {:ok, _} =
      DB.transaction(db, fn txn ->
        assert Ledger.finish_in_txn(txn, seq, "failed", reason["message"],
                 owner_lease: turn.owner_lease
               )

        HarnessHealth.observe_turn_failure_in_txn(
          txn,
          session,
          Map.put(turn, :session_key, key),
          :prompt,
          reason
        )
      end)
  end
end
