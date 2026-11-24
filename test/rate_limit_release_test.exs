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

    assert due_at == RateLimitReset.from_error(error, before_failure)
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
    parent = self()
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    task_sup = start_supervised!({Task.Supervisor, []})
    lane_sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    manager =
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
           send(parent, {:released, System.system_time(:millisecond)})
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

  test "an account reset ignores superseded evidence and leaves another account held", %{db: db} do
    first = account(db, "First")
    other = account(db, "Other")
    previous = account_reset(db, first, 1, @past, @past + 60_000)
    current = account_reset(db, first, 2, @past + 1, @past + 60_000)
    _other_reset = account_reset(db, other, 3, @past, nil)

    assert {:ok, :ok} = RateLimitReset.release(db, previous)
    assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, first)
    assert {:ok, :ok} = RateLimitReset.release(db, current)
    assert [%{"clearCause" => "reset_passed"}] = ProviderAccounts.limits(db, first)
    assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, other)
  end

  test "a fenced assumed reset and a fresh reading only request an account probe", %{db: db} do
    first = account(db, "First")
    other = account(db, "Other")
    reset = account_reset(db, first, 1, @past, nil)
    _reset = account_reset(db, other, 2, @past, nil)
    {:ok, :no_launch} = HarnessProcess.begin_park(db, @key)

    assert {:ok, :ok} = RateLimitReset.release(db, reset)

    now = System.system_time(:millisecond)

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO capacity_windows
                 (accountId,windowId,windowScope,usedPercent,observedAt,readAttemptAt,freshness)
               VALUES (?1,'primary','account',20,?2,?2,'current')
               """,
               [other, now]
             )

    assert {:ok, 0} =
             DB.transaction(db, &AccountSelection.clear_from_reading_in_txn(&1, other, now))

    assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, first)
    assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, other)
    assert HarnessProcess.parked?(db, @key)

    assert {:ok, due} = DB.query(db, "SELECT accountId FROM account_recovery_due")
    assert Enum.sort(due) == Enum.sort([[first], [other]])
  end

  test "the first retry after an assumed expiry keeps the standing limit on a re-hit", %{db: db} do
    selected = account(db, "Selected")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, selected, 0)
    :ok = Org.put_setting(db, AccountSelection.setting_key("claude"), "on")
    reset = account_reset(db, selected, -1, @past, nil)
    [%{"standingId" => standing_id}] = ProviderAccounts.limits(db, selected)
    assert {:ok, :ok} = RateLimitReset.release(db, reset)
    assert [%{"clearCause" => "assumed_expiry"}] = ProviderAccounts.limits(db, selected)

    _seq = enqueue(db, "k1")
    {:ok, turn} = Ledger.claim_next(db, "k1", "retry-lane", true)
    error = %{@error | "message" => "You've hit your weekly limit"}
    session = Org.get(db, "k1")

    assert {:ok, _} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, turn.seq, "failed", error["message"],
                        owner_lease: turn.owner_lease
                      )

               HarnessHealth.observe_turn_failure_in_txn(
                 txn,
                 session,
                 Map.put(turn, :session_key, "k1"),
                 :prompt,
                 error,
                 provider_accounts_enabled: true
               )
             end)

    assert [%{"standingId" => ^standing_id}, %{"standingId" => ^standing_id}] =
             ProviderAccounts.limits(db, selected)
  end

  test "the serving Claude account's stated reset admits one claim and leaves the incident open",
       %{db: db} do
    selected = account(db, "Selected")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, selected, 0)
    {incident, _legacy} = observe_reset(db, "trial-limit", @error, @past)
    reset = account_reset(db, selected, 1, @past, @past + 60_000)
    first = enqueue(db, "k1")
    _waiting = enqueue(db, "k2")

    assert {:ok, :ok} = RateLimitReset.release(db, reset)
    refute HarnessProcess.parked?(db, @key)
    assert %{state: "open"} = HarnessHealth.get(db, incident.id)

    assert {:ok, %{seq: ^first, account_id: ^selected}} =
             Ledger.claim_next(db, "k1", "lane", true)

    assert :held = Ledger.claim_next(db, "k2", "lane", true)

    assert [^first] = Ledger.recover_running(db)
    assert HarnessProcess.parked?(db, @key)
    assert HarnessProcess.route_parked?(db, @key)
    assert :held = Ledger.claim_next(db, "k2", "lane", true)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM account_reset_trials")
    assert {:ok, [[^selected]]} = DB.query(db, "SELECT accountId FROM account_recovery_due")
  end

  test "a stated reset leaves the fence up while another slot has an unsettled launch", %{db: db} do
    selected = account(db, "Selected")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, selected, 0)
    {_incident, _legacy} = observe_reset(db, "unsettled-slot", @error, @past)
    reset = account_reset(db, selected, 1, @past, @past + 60_000)

    :ok =
      DB.execute(db, """
      INSERT INTO harness_processes
         (launchId,adapterKey,harness,preset,host,helperPath,identityPath,launchSequence,state,createdAt)
      VALUES ('fixture-launch','claude:other@testhost','claude','other','testhost',
              '/tmp/fixture-helper','/tmp/fixture-identity',1,'kill_failed',1)
      """)

    assert {:ok, :ok} = RateLimitReset.release(db, reset)
    assert HarnessProcess.parked?(db, @key)
    assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, selected)
    assert {:ok, [[^selected]]} = DB.query(db, "SELECT accountId FROM account_recovery_due")

    assert {:ok, :ok} = DB.transaction(db, &HarnessProcess.begin_route_park_in_txn(&1, @key))
    assert {:ok, :ok} = DB.transaction(db, &HarnessProcess.complete_proven_park_in_txn(&1, @key))
    assert :ok = HarnessProcess.complete_park(db, @key)
    assert HarnessProcess.route_parked?(db, @key)

    assert {:ok, [["claude:shared@testhost"]]} =
             DB.query(db, "SELECT adapterKey FROM harness_park_fences")
  end

  defp account(db, label) do
    {:ok, %{"id" => id}} =
      ProviderAccounts.onboarding_target(db, "testhost", "anthropic", "claude", "new", label)

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(db, id, %{"identityReason" => "not_checked"})

    id
  end

  defp account_reset(db, account_id, seq, observed_at, reset_at) do
    {:ok, ref} =
      DB.transaction(db, fn txn ->
        :ok =
          AccountSelection.record_exhaustion_in_txn(
            txn,
            account_id,
            observed_at,
            "authoritative-provider",
            seq,
            reset_at
          )

        :ok = RateLimitReset.schedule_account_in_txn(txn, %{session_key: "k1"}, account_id, seq)
        suffix = "%:#{seq}"

        [[wake_id]] =
          Txn.q(
            txn,
            "SELECT wakeId FROM wakes WHERE consumer='rate_limit_reset' AND wakeId LIKE ?1",
            [suffix]
          )

        %{wake_id: wake_id}
      end)

    ref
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
                 reason,
                 at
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
