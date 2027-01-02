defmodule Tightbeam.CoordinatorHoldDecisionsTest do
  use Tightbeam.TestCase, async: false
  @moduletag :tmp_dir

  alias Tightbeam.{
    AccountSelection,
    AdapterCoordinator,
    Archetypes,
    CoordinatorHoldDecisions,
    DB,
    Devices,
    Escalation,
    Gateway,
    HarnessHealth,
    HarnessProcess,
    Ledger,
    Model,
    Org,
    ProviderAccounts,
    RateLimitReset,
    Rules,
    Wakes
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.Harness.Claude

  alias Tightbeam.HarnessHealth.{
    ModelRateLimit,
    RecoveryCheck,
    RecoverySchedule,
    RecoveryScheduler
  }

  alias Tightbeam.RowReactions.Snapshot

  @owner "fixture-owner"
  @main Org.personal_session_key(@owner)
  @exec "agent:fixture:exec"
  @worker "agent:fixture:worker"
  @at 1_795_313_600_000
  @interval :timer.minutes(5)
  @park {:claude, "shared", "build-host"}
  @model "claude-opus-5-5"
  @wait %{"label" => "Wait"}
  @retry %{"label" => "Capacity is restored, retry now"}

  setup %{tmp_dir: base_dir} = context do
    previous_archetypes = :persistent_term.get(Archetypes, %{})
    rules_dir = Path.join(base_dir, "identity/rules")
    bundle = Path.join(base_dir, "identity/kungfu/fixture")

    File.mkdir_p!(Path.join(bundle, "archetypes"))
    File.mkdir_p!(rules_dir)

    paths =
      for role <- ~w(exec deliverator exec-assistant) do
        File.write!(Path.join(bundle, "archetypes/#{role}.toml"), ~s(name = "#{role}"))
        "kungfu/fixture/archetypes/#{role}.toml"
      end

    File.write!(Path.join(bundle, "installed.toml"), """
    name = "fixture"
    paths = #{JSON.encode!(paths)}
    """)

    assert %{"fixture.exec" => %{manifest_name: "exec"}} = Archetypes.load!(base_dir)

    on_exit(fn ->
      :persistent_term.put(Archetypes, previous_archetypes)
      Rules.load!(Path.join(base_dir, "absent"), [])
    end)

    Rules.load!(base_dir, [])
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok =
      Tightbeam.Schema.ensure_all(db, provider_accounts_enabled: context[:provider_accounts] == true)
    :ok = Wakes.activate_wait_recognition(db)
    Devices.add_user(db, @owner, true)

    for host <- ~w(build-host second-host third-host) do
      {:ok, []} =
        DB.query(db, "INSERT INTO hosts (name,baseDir) VALUES (?1,?2)", [host, base_dir])
    end

    test = self()

    runner = fn args ->
      send(test, {:harklight_called, args})
      {"unexpected send", 2}
    end

    start_supervised!({Tightbeam.HarklightWakes, db: db, send_runner: runner})
    %{db: db, base_dir: base_dir, rules_dir: rules_dir}
  end

  test "only served coordinator roles count and recovery withdraws the one open request", ctx do
    session(ctx.db, @main, "generic", "build-host")
    session(ctx.db, @exec, "fixture.exec", "second-host")
    session(ctx.db, @worker, "fixture.exec-assistant", "third-host")
    session(ctx.db, "fixture-deliverator", "fixture.deliverator", "build-host")
    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, @park)

    assert reconcile(ctx) == nil
    assert requests(ctx) == []
    model_hold(ctx.db, @exec, "second-host")
    assert reconcile(ctx) == nil

    assert [%{status: "open", deadline_at: nil, options: [@wait]} = request] = requests(ctx)
    assert request.question =~ "Main, Exec, Deliverator"
    assert request.question =~ "claude on second-host"
    assert request.question =~ "These holds cannot be retried here."
    assert request.question =~ "harness-health-retry <incidentId>"
    refute request.question =~ "third-host"
    refute request.question =~ @exec
    refute request.question =~ @model

    assert_filing_fact(ctx, request.id)
    assert reconcile(ctx, @at + 1) == nil
    assert [^request] = requests(ctx)

    assert :ok = HarnessProcess.complete_park(ctx.db, @park)
    assert reconcile(ctx, @at + 2) == nil
    assert requests(ctx) == []
    assert [%{status: "withdrawn", withdrawn_reason: reason}] = requests(ctx, "all")
    assert reason =~ "can act again"
    assert_no_notifications(ctx)
  end

  test "the persistent floor defers a new episode and restart files it once", ctx do
    session(ctx.db, @main, "generic", "build-host")
    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, @park)
    assert reconcile(ctx) == nil
    assert [%{id: first}] = requests(ctx)
    assert :ok = HarnessProcess.complete_park(ctx.db, @park)
    assert reconcile(ctx, @at + 1) == nil
    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, @park)

    due = @at + @interval
    assert reconcile(ctx, due - 1) == due

    assert {:ok, [[nil, nil]]} =
             DB.query(
               ctx.db,
               "SELECT requestId,filedAt FROM coordinator_outage_decisions WHERE closedAt IS NULL"
             )

    assert :ok = HarnessProcess.complete_park(ctx.db, @park)
    assert reconcile(ctx, due - 1) == nil
    assert [%{status: "withdrawn"}] = requests(ctx, "all")
    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, @park)
    assert reconcile(ctx, due - 1) == due

    opts = [db: ctx.db, clock: fn -> due end]
    server = start_supervised!({CoordinatorHoldDecisions, opts})
    :sys.get_state(server)
    assert [%{id: second}] = requests(ctx)
    assert second != first
    stop_supervised!(CoordinatorHoldDecisions)

    server = start_supervised!({CoordinatorHoldDecisions, opts})
    :sys.get_state(server)
    assert [%{id: ^second}] = requests(ctx)
    assert_filing_fact(ctx, second)
    assert_no_notifications(ctx)
  end

  @tag provider_accounts: true
  test "a model hold follows the serving account for the coordinator decision", ctx do
    session(ctx.db, @main, "generic", "build-host")

    [first, other] =
      for label <- ["First", "Other"] do
        {:ok, %{"id" => id}} =
          ProviderAccounts.onboarding_target(
            ctx.db,
            "build-host",
            "anthropic",
            "claude",
            "new",
            label
          )

        assert {:ok, :ok} =
                 ProviderAccounts.mark_signed_in(ctx.db, id, %{"identityReason" => "not_checked"})

        id
      end

    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(ctx.db, first, 0)
    model_hold(ctx.db, @main, "build-host", first)
    assert reconcile(ctx) == nil
    assert [%{status: "open"}] = requests(ctx)

    assert {:ok, {:ok, 2}} = ProviderAccounts.use_account(ctx.db, other, 1)
    assert reconcile(ctx, @at + 1) == nil
    assert requests(ctx) == []
    assert [%{status: "withdrawn"}] = requests(ctx, "all")
    assert Tightbeam.ModelLimitReads.account_held?(ctx.db, "claude", "build-host", @model, first)
  end

  @tag provider_accounts: true
  test "outage context follows the existing decision without taking its question or floor", ctx do
    session(ctx.db, @main, "generic", "build-host")
    session(ctx.db, @worker, "generic", "build-host")
    accounts = signed_in_accounts(ctx, "build-host", ["First", "Second"])
    [remote] = signed_in_accounts(ctx, "second-host", ["Elsewhere"])
    :ok = configure_switching(ctx, "on")
    limit_accounts(ctx, accounts)

    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, @park)
    assert reconcile_accounts(ctx) == nil
    assert [%{id: coordinator, question: question, context: context}] = requests(ctx)
    refute Map.has_key?(context, "accountOutages")

    limit_accounts(ctx, [remote])
    assert reconcile_accounts(ctx, @at + 1) == nil
    assert [%{id: ^coordinator, question: ^question, context: details}] = requests(ctx)

    assert [%{"harness" => "claude", "accounts" => reported}] = details["accountOutages"]
    assert Enum.sort(Enum.map(reported, & &1["accountId"])) == Enum.sort([remote | accounts])
    refute question =~ "Elsewhere"

    assert :ok = HarnessProcess.complete_park(ctx.db, @park)
    assert reconcile_accounts(ctx, @at + 2) == nil
    assert [%{id: outage, question: account_question, options: [@wait]}] = requests(ctx)
    assert outage != coordinator
    assert account_question =~ "need a new sign-in"
    assert account_question =~ "need to reset"

    assert {:ok, [[prefix]]} =
             DB.query(ctx.db, "SELECT actionKey FROM decision_requests WHERE id=?1", [outage])

    assert String.starts_with?(prefix, "account-outage:")

    [standing | _] = ProviderAccounts.limits(ctx.db, remote)

    assert {:ok, :ok} =
             DB.transaction(
               ctx.db,
               &AccountSelection.clear_limit_in_txn(
                 &1,
                 standing["id"],
                 @at + 3,
                 "probe_succeeded"
               )
             )

    assert reconcile_accounts(ctx, @at + 3) == nil
    assert requests(ctx) == []

    for %{id: id, status: "withdrawn", withdrawn_reason: reason} <- requests(ctx, "all") do
      if id == outage, do: assert(reason =~ "account outage ended")
      if id == coordinator, do: assert(reason =~ "coordinator can act again")
    end

    limit_accounts(ctx, [remote], @at + 4)
    assert reconcile_accounts(ctx, @at + 4) == @at + 2 + @interval
    assert requests(ctx) == []
    assert_no_notifications(ctx)
  end

  @tag provider_accounts: true
  test "an all-out retry adds the missing account to a cycle already checking another", ctx do
    load_recovery_policy(ctx)
    session(ctx.db, @worker, "generic", "build-host")
    [first, second] = accounts = signed_in_accounts(ctx, "build-host", ["First", "Second"])
    :ok = configure_switching(ctx, "on")
    limit_accounts(ctx, accounts)
    incident = account_hold(ctx, @worker)
    assert {:ok, :ok} = DB.transaction(ctx.db, &HarnessProcess.begin_route_park_in_txn(&1, @park))
    at = System.system_time(:millisecond)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, &AccountSelection.request_probe_in_txn(&1, first, at))

    assert [%{"cycle_id" => cycle}] = RecoverySchedule.fire_due(ctx.db, at)

    assert {:ok, [first_route]} =
             DB.transaction(ctx.db, fn txn ->
               hold = Snapshot.harness_health_hold(txn, incident)
               RecoveryCheck.cycle_routes_in_txn(txn, hold, cycle)
             end)

    assert first_route["accountId"] == first
    first_key = start_fixture_account_check(ctx, incident, cycle, first_route, at)

    assert reconcile_accounts(ctx, at) == nil
    assert [%{id: request, options: [@wait, @retry]}] = requests(ctx)
    assert %{status: "ruled"} = rule(ctx, request, @retry["label"])
    assert RecoverySchedule.next_due_at(ctx.db) <= at

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               RecoveryCheck.record_result_in_txn(
                 txn,
                 incident,
                 cycle,
                 first_key,
                 "succeeded",
                 nil,
                 at + 1
               )
             end)

    assert HarnessProcess.parked?(ctx.db, @park)

    assert {:ok, routes} =
             DB.transaction(ctx.db, fn txn ->
               hold = Snapshot.harness_health_hold(txn, incident)
               RecoveryCheck.cycle_routes_in_txn(txn, hold, cycle)
             end)

    second_route = Enum.find(routes, &(&1["accountId"] == second))
    second_key = start_fixture_account_check(ctx, incident, cycle, second_route, at + 1)

    assert {:ok, {:released, %{slot: ^first}}} =
             DB.transaction(ctx.db, fn txn ->
               RecoveryCheck.record_result_in_txn(
                 txn,
                 incident,
                 cycle,
                 second_key,
                 "failed",
                 "fixture 429",
                 at + 2
               )
             end)

    refute HarnessProcess.parked?(ctx.db, @park)
    assert %{"accountId" => ^first} = ProviderAccounts.serving(ctx.db, "claude", "build-host")

    assert [%{id: ^request, context: %{"retryResults" => results}}] = requests(ctx, "all")

    assert %{"accountLabel" => "First", "outcome" => "succeeded"} =
             Enum.find(results, &(&1["accountId"] == first))

    assert %{"accountLabel" => "Second", "outcome" => "failed"} =
             Enum.find(results, &(&1["accountId"] == second))

    assert_no_notifications(ctx)
  end

  @tag provider_accounts: true
  test "a serving revision change preserves a request through an older check", ctx do
    load_recovery_policy(ctx)
    session(ctx.db, @worker, "generic", "build-host")
    [first, second] = accounts = signed_in_accounts(ctx, "build-host", ["First", "Second"])
    :ok = configure_switching(ctx, "on")
    limit_accounts(ctx, accounts)
    incident = account_hold(ctx, @worker)
    assert {:ok, :ok} = DB.transaction(ctx.db, &HarnessProcess.begin_route_park_in_txn(&1, @park))
    at = System.system_time(:millisecond)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, &AccountSelection.request_probe_in_txn(&1, first, at))

    assert [%{"cycle_id" => cycle}] = RecoverySchedule.fire_due(ctx.db, at)

    assert {:ok, [before]} =
             DB.transaction(ctx.db, fn txn ->
               hold = Snapshot.harness_health_hold(txn, incident)
               RecoveryCheck.cycle_routes_in_txn(txn, hold, cycle)
             end)

    key = start_fixture_account_check(ctx, incident, cycle, before, at)
    assert {:ok, {:ok, revision}} = ProviderAccounts.use_account(ctx.db, second, before["servingRevision"])

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               RecoveryCheck.record_result_in_txn(txn, incident, cycle, key, "succeeded", nil, at + 1)
             end)

    assert HarnessProcess.parked?(ctx.db, @park)
    assert RecoverySchedule.next_due_at(ctx.db) <= at

    assert {:ok, routes} =
             DB.transaction(ctx.db, fn txn ->
               hold = Snapshot.harness_health_hold(txn, incident)
               RecoveryCheck.cycle_routes_in_txn(txn, hold, cycle)
             end)

    assert %{"accountId" => ^first, "servingRevision" => ^revision} =
             Enum.find(routes, &(&1["accountId"] == first))
  end

  @tag provider_accounts: true
  test "off-mode hold and decision name the available manual account", ctx do
    load_recovery_policy(ctx)
    session(ctx.db, @main, "generic", "build-host")
    [first, second] = signed_in_accounts(ctx, "build-host", ["First", "Second"])
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(ctx.db, first, 0)
    incident = account_hold(ctx)
    assert {:ok, :ok} = DB.transaction(ctx.db, &HarnessProcess.begin_route_park_in_txn(&1, @park))

    assert reconcile_accounts(ctx) == nil
    assert [%{question: question}] = requests(ctx)
    assert question =~ "accounts use #{second}"
    assert %{release: release} = HarnessHealth.Hold.for_host(ctx.db, "claude", "build-host", true)
    assert release =~ "accounts use #{second}"
    assert %{release: legacy} = HarnessHealth.Hold.for_host(ctx.db, "claude", "build-host")
    refute legacy =~ "accounts use"

    at = System.system_time(:millisecond)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, &AccountSelection.request_probe_in_txn(&1, first, at))

    assert {:ok, cycle} = RecoverySchedule.retry_now(ctx.db, incident)
    assert [%{"cycle_id" => ^cycle}] = RecoverySchedule.fire_due(ctx.db, at + 100)

    assert {:ok, [%{"accountId" => ^first}]} =
             DB.transaction(ctx.db, fn txn ->
               hold = Snapshot.harness_health_hold(txn, incident)
               RecoveryCheck.cycle_routes_in_txn(txn, hold, cycle)
             end)
  end

  test "a failure after native filing rolls back the request and its claim together", ctx do
    session(ctx.db, @main, "generic", "build-host")
    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, @park)

    assert :ok =
             DB.execute(ctx.db, """
             CREATE TEMP TRIGGER fail_claim BEFORE UPDATE OF requestId ON coordinator_outage_decisions
             BEGIN
               SELECT RAISE(ABORT, 'fixture interrupted claim');
             END
             """)

    assert_raise DB.Error, fn -> reconcile(ctx) end
    assert requests(ctx, "all") == []

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM condition_facts WHERE kind='decision-request-filed'"
             )

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM coordinator_outage_decisions")
    assert :ok = DB.execute(ctx.db, "DROP TRIGGER fail_claim")

    server = start_supervised!({CoordinatorHoldDecisions, db: ctx.db, clock: fn -> @at end})
    :sys.get_state(server)
    assert [%{id: id}] = requests(ctx, "all")
    assert_filing_fact(ctx, id)
    assert_no_notifications(ctx)
  end

  test "Wait rules the request without a session or a probe and recovery leaves it ruled", ctx do
    session(ctx.db, @main, "generic", "build-host")
    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, @park)
    assert reconcile(ctx) == nil
    assert [%{id: request_id}] = requests(ctx)

    assert %{
             status: "ruled",
             decision: "Wait",
             ruling_attribution: %{performer: %{session: %{state: "none"}}}
           } =
             rule(ctx, request_id, "Wait")

    assert HarnessProcess.parked?(ctx.db, @park)
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM coordinator_outage_retries")
    assert :ok = HarnessProcess.complete_park(ctx.db, @park)
    assert reconcile(ctx, @at + 1) == nil
    assert [%{id: ^request_id, status: "ruled", decision: "Wait"}] = requests(ctx, "all")
    assert_no_notifications(ctx)
  end

  @tag provider_accounts: true
  test "retry rules the held routes in place and a failed check is readable on the same request",
       ctx do
    load_recovery_policy(ctx)
    session(ctx.db, @main, "generic", "build-host")
    session(ctx.db, @exec, "fixture.exec", "second-host")
    model_hold(ctx.db, @exec, "second-host")
    incident = account_hold(ctx)
    assert HarnessProcess.parked?(ctx.db, @park)
    assert reconcile(ctx) == nil

    assert [%{id: id, options: [@wait, @retry]} = request] = requests(ctx)
    assert request.question =~ "build-host has 1 held"
    assert request.question =~ "Retry now can check these holds."
    assert request.question =~ "second-host has 1 held"
    assert request.question =~ "These holds cannot be retried here."

    assert %{status: "ruled", context: %{"retryStatus" => summary}} =
             rule(ctx, id, @retry["label"])

    assert summary =~ "harness-health-retry <incidentId>"

    assert {:ok, [[cycle_id, due_at, source]]} =
             DB.query(
               ctx.db,
               "SELECT cycleId,dueAt,sourceEventId FROM harness_health_recovery_schedules WHERE holdId=?1",
               [incident]
             )

    refute source =~ "operator-retry:"
    assert [%{"cycle_id" => ^cycle_id}] = RecoverySchedule.fire_due(ctx.db, due_at)
    provider_answer = "The provider still reports a usage limit."
    record_failed_check(ctx, incident, cycle_id, due_at, provider_answer)
    assert HarnessProcess.parked?(ctx.db, @park)
    assert reconcile(ctx, @at + 1) == nil

    assert [%{id: ^id, status: "ruled", context: %{"retryResults" => [result]}}] =
             requests(ctx, "all")

    assert result == %{
             "harness" => "claude",
             "host" => "build-host",
             "outcome" => "failed",
             "providerResponse" => provider_answer
           }

    assert_no_notifications(ctx)
  end

  @tag provider_accounts: true
  test "renewing the same login re-arms its expired recovery schedule", ctx do
    load_recovery_policy(ctx)
    session(ctx.db, @main, "generic", "build-host")
    incident = account_hold(ctx)

    assert {:ok, [[cycle, due_at]]} =
             DB.query(
               ctx.db,
               "SELECT cycleId,dueAt FROM harness_health_recovery_schedules WHERE holdId=?1",
               [incident]
             )

    assert [%{"cycle_id" => ^cycle}] = RecoverySchedule.fire_due(ctx.db, due_at)
    record_failed_check(ctx, incident, cycle, due_at, "Claude OAuth access token has expired")

    schedule = fn ->
      DB.query(
        ctx.db,
        "SELECT cycleId,status FROM harness_health_recovery_schedules WHERE holdId=?1",
        [incident]
      )
    end

    assert schedule.() == {:ok, [[cycle, "withdrawn"]]}
    assert HarnessProcess.parked?(ctx.db, @park)

    sign_in = %{"host" => "build-host", "harness" => "claude", "slot" => "shared"}
    assert :ok = RecoverySchedule.sign_in_renewed(ctx.db, %{sign_in | "slot" => "added"})
    assert schedule.() == {:ok, [[cycle, "withdrawn"]]}

    assert :ok = RecoverySchedule.sign_in_renewed(ctx.db, sign_in)
    assert {:ok, [[next_cycle, "pending"]]} = schedule.()
    refute next_cycle == cycle
    assert HarnessProcess.parked?(ctx.db, @park)
  end

  test "a scheduled retry survives scheduler restart and clears the hold after a successful probe",
       ctx do
    load_recovery_policy(ctx)
    probe_log = install_successful_probe(ctx.base_dir)
    adapters = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    start_supervised!(
      {AdapterCoordinator,
       adapter_sup: adapters,
       adapter_context: fn _key -> flunk("retry must not start an adapter") end,
       adapter_opts: fn _key, _context -> flunk("retry must not start an adapter") end,
       db: ctx.db}
    )

    task_sup = start_supervised!(Task.Supervisor)
    opts = [db: ctx.db, base_dir: ctx.base_dir, task_sup: task_sup]
    now = System.system_time(:millisecond)
    session(ctx.db, @main, "generic", "build-host")
    incident = account_hold(ctx, @main, "build-host", observed_at: now)
    first_scheduler = start_supervised!({RecoveryScheduler, opts})
    :sys.get_state(first_scheduler)
    :ok = :sys.suspend(first_scheduler)

    assert reconcile(ctx, now) == nil
    assert [%{id: id, options: [@wait, @retry]}] = requests(ctx)
    assert %{status: "ruled"} = rule(ctx, id, @retry["label"])
    assert HarnessProcess.parked?(ctx.db, @park)
    refute File.exists?(probe_log)

    assert {:ok, [[cycle]]} =
             DB.query(
               ctx.db,
               "SELECT cycleId FROM harness_health_recovery_schedules WHERE holdId=?1 AND status='pending'",
               [incident]
             )

    stop_supervised!(RecoveryScheduler)
    restarted_scheduler = start_supervised!({RecoveryScheduler, opts})
    refute first_scheduler == restarted_scheduler

    # The restarted scheduler handles its own :resume_due before this call, so
    # the due cycle's check is already running under task_sup. Starting it is
    # database work only; give it the same budget as the check itself.
    :sys.get_state(restarted_scheduler, 50_000)
    await_recovery_checks(task_sup)
    assert HarnessHealth.get(ctx.db, incident).state == "resolved"
    refute HarnessProcess.parked?(ctx.db, @park)
    assert File.read!(probe_log) == @model <> "\n"
    assert reconcile(ctx, now + 1) == nil

    assert [%{id: ^id, status: "ruled", context: %{"retryResults" => [result]}}] =
             requests(ctx, "all")

    assert result == %{
             "harness" => "claude",
             "host" => "build-host",
             "outcome" => "succeeded",
             "providerResponse" => nil
           }

    assert {:ok, [[^cycle, "succeeded"]]} =
             DB.query(
               ctx.db,
               "SELECT cycleId,outcome FROM harness_health_recovery_checks WHERE holdId=?1",
               [incident]
             )

    assert_no_notifications(ctx)
  end

  for {scenario, harness, host, options, explanation} <- [
        {"a registered fixture with a required recovery probe", "fixture", "build-host", [@wait, @retry],
         "Retry now can check these holds."},
        {"a supported harness on an unregistered host", "claude", "unregistered-host", [@wait],
         "These holds cannot be retried here."}
      ] do
    test "#{scenario} offers its available recovery choices", ctx do
      load_recovery_policy(ctx)
      harness = unquote(harness)
      host = unquote(host)
      session(ctx.db, @main, "generic", host, harness)
      incident = account_hold(ctx, @main, host, harness: harness)

      assert {:ok, %{"routesComplete" => true, "fencePresent" => true}} =
               DB.transaction(ctx.db, &Snapshot.harness_health_hold(&1, incident))

      assert reconcile(ctx) == nil
      assert [%{question: question, options: options}] = requests(ctx)
      assert options == unquote(Macro.escape(options))
      assert question =~ unquote(explanation)
      refute question =~ "unregistered-host"
      assert_no_notifications(ctx)
    end
  end

  @tag provider_accounts: true
  test "one ruling covers each held incident and joins a check already running", ctx do
    load_recovery_policy(ctx)
    session(ctx.db, @main, "generic", "build-host")
    session(ctx.db, @exec, "fixture.exec", "second-host")
    first = account_hold(ctx)
    now = System.system_time(:millisecond)

    assert [%{"cycle_id" => first_cycle}] = RecoverySchedule.fire_due(ctx.db, now)
    second = account_hold(ctx, @exec, "second-host")
    assert reconcile(ctx) == nil
    assert [%{id: id, options: [@wait, @retry]}] = requests(ctx)
    assert %{status: "ruled"} = rule(ctx, id, @retry["label"])

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               """
               SELECT r.holdId,r.cycleId,s.status
               FROM coordinator_outage_retries r JOIN harness_health_recovery_schedules s
               ON s.holdId=r.holdId AND s.cycleId=r.cycleId
               WHERE r.requestId=?1
               """,
               [id]
             )

    assert [^first, ^first_cycle, "due"] = Enum.find(rows, &(hd(&1) == first))
    assert [^second, second_cycle, "pending"] = Enum.find(rows, &(hd(&1) == second))
    assert is_binary(second_cycle)
    assert length(rows) == 2
    assert_no_notifications(ctx)
  end

  @tag provider_accounts: true
  test "the supported retry ruling succeeds if the route recovered after filing", ctx do
    load_recovery_policy(ctx)
    session(ctx.db, @main, "generic", "build-host")
    _incident = account_hold(ctx)
    assert reconcile(ctx) == nil
    assert [%{id: id, options: [@wait, @retry]}] = requests(ctx)
    assert :ok = HarnessProcess.complete_park(ctx.db, @park)

    assert %{status: "ruled", context: %{"retryStatus" => summary}} =
             rule(ctx, id, @retry["label"])

    assert summary =~ "No supported usage-limit hold remains"
    assert reconcile(ctx, @at + 1) == nil
    assert [%{id: ^id, status: "ruled"}] = requests(ctx, "all")
    assert_no_notifications(ctx)
  end

  test "a filing rule can address a held session or refuse an invalid target after the request commits",
       ctx do
    session(ctx.db, @main, "generic", "build-host")
    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, @park)

    for {name, target} <- [{"held-target", @main}, {"missing-target", "absent-fixture-session"}] do
      File.write!(Path.join(ctx.rules_dir, name <> ".toml"), """
      [[rule]]
      name = "#{name}"
      archetypes = ["*"]
      verb = "condition"
      edges = ["row-commit"]
      effect = "notice"
      text = "An elected rule can observe a filed request"
      deny_when = [
        { fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" },
        { fact = "condition_fact.matches", op = "eq", value = true }
      ]
      [rule.notice]
      target_session = #{inspect(target)}
      prompt = "An operator request was filed"
      """)
    end

    handlers = Gateway.handlers(%{db: ctx.db, wake_tick_ms: 1_000})
    Rules.load!(ctx.base_dir, Map.keys(handlers))
    assert reconcile(ctx) == nil
    assert [%{id: id, status: "open"}] = requests(ctx)
    assert_filing_fact(ctx, id)
    assert HarnessProcess.parked?(ctx.db, @park)

    assert {:ok, [[@main]]} =
             DB.query(ctx.db, "SELECT sessionKey FROM wakes WHERE origin='remedy:held-target'")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE origin='remedy:missing-target'")

    assert reconcile(ctx, @at + 1) == nil
    assert [%{id: ^id}] = requests(ctx)
    refute_received {:harklight_called, _}
  end

  @tag provider_accounts: true
  test "only safe owner work titles and explicit deadlines enter the request", ctx do
    session(ctx.db, @main, "generic", "build-host")
    Org.rename(ctx.db, @main, "Display secret=private-display")
    deadline = @at + 60_000
    foreign_owner = "different-fixture-owner"
    Devices.add_user(ctx.db, foreign_owner, false)

    for {suffix, title, owner} <- [
          {"safe", "Approved install window", @owner},
          {"secret", "Check token=private-token", @owner},
          {"record", "Investigate asg_private", @owner},
          {"session", "Move #{@main} to a different model", @owner},
          {"uuid", "Investigate 317c35c2-76f1-4ff0-b659-3c616e20e210", @owner},
          {"foreign", "Vendor delivery window", foreign_owner}
        ] do
      {:ok, []} =
        DB.query(
          ctx.db,
          """
          INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt)
          VALUES (?1,?2,?3,?3,?4)
          """,
          [suffix, title, owner, @at]
        )

      {:ok, []} =
        DB.query(
          ctx.db,
          """
          INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt,state,work_item_id)
          VALUES (?1,?2,'process:tightbeam','Private wake body',?3,?4,'pending',?1)
          """,
          [suffix, @main, deadline, @at]
        )
    end

    observed = DateTime.to_unix(~U[2026-11-22 09:00:00Z], :millisecond)
    incident = account_hold(ctx, @main, "build-host", observed_at: observed)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               [[observation]] =
                 Txn.q(
                   txn,
                   "SELECT openObservationId FROM harness_health_incidents WHERE id=?1",
                   [
                     incident
                   ]
                 )

               RateLimitReset.schedule_in_txn(
                 txn,
                 %{session_key: @main, harness: "claude", host: "build-host"},
                 {:opened, %{observationId: observation}},
                 Tightbeam.Harness.Claude.reset_deadline(
                   %{
                     "data" => %{"errorKind" => "rate_limit"},
                     "message" => "You've hit your weekly limit · resets 11:00am UTC"
                   },
                   observed
                 )
               )
             end)

    assert reconcile(ctx) == nil
    assert [%{question: question}] = requests(ctx)
    assert question =~ "Approved install window due"
    assert question =~ "Known provider resets: Nov 22 11:00 UTC."
    assert question =~ "4 held items with deadlines. Earliest due"

    for private <- [
          @main,
          "private-display",
          "private-token",
          "asg_private",
          "317c35c2",
          "Private wake body",
          "Vendor delivery window"
        ] do
      refute question =~ private
    end

    refute_received {:harklight_called, _}
  end

  for layout <- [:inline, :compact] do
    @tag trigger_layout: layout
    test "hold question orders pending and queued work by #{layout} deadlines", ctx do
      session(ctx.db, @main, "generic", "build-host")
      created = DateTime.to_unix(~U[2026-11-22 09:00:00Z], :millisecond)

      for {id, title, deadline} <- [
            {"pending", "A later deadline", created + :timer.hours(2)},
            {"queued", "Z earlier deadline", created + :timer.hours(1)}
          ] do
        assert {:ok, []} =
                 DB.query(
                   ctx.db,
                   """
                   INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt)
                   VALUES (?1,?2,?3,?3,?4)
                   """,
                   [id, title, @owner, created]
                 )

        assert {:ok, []} =
                 DB.query(
                   ctx.db,
                   """
                   INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt,work_item_id)
                   VALUES (?1,?2,'process:tightbeam','Deadline fixture',?3,?4,?1)
                   """,
                   [id, @main, deadline, created]
                 )
      end

      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO turns(seq,sessionKey,messageId,wakeId,origin,prompt,status,createdAt)
                 VALUES (1,?1,'queued-message','queued','process:tightbeam','Queued work','queued',?2)
                 """,
                 [@main, created]
               )

      :ok = DB.execute(ctx.db, "UPDATE wakes SET state='fired' WHERE wakeId='queued'")

      if ctx.trigger_layout == :compact do
        :ok =
          DB.execute(ctx.db, """
          INSERT INTO wake_triggers(wakeId,dueAt)
          SELECT wakeId,dueAt FROM wakes WHERE wakeId IN ('pending','queued');
          UPDATE wakes SET dueAt=253402300799000 WHERE wakeId IN ('pending','queued');
          """)
      end

      model_hold(ctx.db, @main, "build-host")
      assert reconcile(ctx) == nil
      assert [%{question: question}] = requests(ctx)

      assert [
               "Z earlier deadline due Nov 22 10:00 UTC.",
               "A later deadline due Nov 22 11:00 UTC."
             ] ==
               question
               |> String.split("\n")
               |> Enum.filter(&String.contains?(&1, " deadline due "))
    end
  end

  test "a stored non-Claude model hold retains its original advisory reset", ctx do
    session(ctx.db, @main, "generic", "build-host", "codex")
    model = "gpt-example"
    observed = DateTime.to_unix(~U[2025-08-14 23:00:00Z], :millisecond)

    cause =
      "stage=prompt reason=" <>
        JSON.encode!(%{
          "data" => %{"errorKind" => "rate_limit"},
          "message" => "limit for gpt-example · resets 12am UTC"
        })

    assert {:ok, seq} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE sessions SET model=?1 WHERE sessionKey=?2", [model, @main])

               {:ok, seq} =
                 Ledger.enqueue_in_txn(txn, %{
                   session_key: @main,
                   message_id: "legacy-model-hold",
                   origin: "fixture",
                   prompt: "fixture"
                 })

               Txn.q(txn, "UPDATE turns SET status='failed',model=?2 WHERE seq=?1", [seq, model])

               :ok =
                 ModelRateLimit.record_in_txn(txn, %{
                   harness: "codex",
                   host: "build-host",
                   model: model,
                   session_key: @main,
                   assignment_id: nil,
                   turn_seq: seq,
                   observed_at: observed,
                   cause: cause,
                   principal: "process:tightbeam"
                 })

               seq
             end)

    assert reconcile(ctx) == nil
    assert [%{question: question}] = requests(ctx)
    assert question =~ "codex on build-host has 1 held."
    assert question =~ "Known provider resets: Aug 15 00:00 UTC."

    assert %{observed_at: ^observed, cause: ^cause, released_at: nil} =
             ModelRateLimit.for_turn(ctx.db, seq)

    for table_query <- [
          "SELECT 1 FROM wakes WHERE consumer='rate_limit_reset'",
          "SELECT 1 FROM harness_park_fences",
          "SELECT 1 FROM harness_health_incidents",
          "SELECT 1 FROM health_redelivery_attempts",
          "SELECT 1 FROM turns WHERE status='queued'"
        ] do
      assert {:ok, []} = DB.query(ctx.db, table_query)
    end
  end

  defp reconcile(ctx, at \\ @at), do: CoordinatorHoldDecisions.reconcile(ctx.db, fn -> at end)

  defp reconcile_accounts(ctx, at \\ @at),
    do: CoordinatorHoldDecisions.reconcile(ctx.db, fn -> at end, true)

  defp configure_switching(ctx, value) do
    assert {:ok, :changed} =
             DB.transaction(
               ctx.db,
               &AccountSelection.set_switching_in_txn(&1, "claude", value, false)
             )

    :ok
  end

  defp signed_in_accounts(ctx, host, labels) do
    for label <- labels do
      assert {:ok, %{"id" => id}} =
               ProviderAccounts.onboarding_target(
                 ctx.db,
                 host,
                 "anthropic",
                 "claude",
                 "new",
                 label
               )

      assert {:ok, :ok} =
               ProviderAccounts.mark_signed_in(ctx.db, id, %{"identityReason" => "not_checked"})

      id
    end
  end

  defp limit_accounts(ctx, accounts, at \\ @at) do
    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Enum.each(
                 accounts,
                 &AccountSelection.record_exhaustion_in_txn(
                   txn,
                   &1,
                   at,
                   "authoritative-provider",
                   nil,
                   at + @interval
                 )
               )
             end)
  end

  defp start_fixture_account_check(ctx, incident, cycle, route, at) do
    key = RecoveryCheck.route_key(route)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO harness_health_recovery_checks
                 (holdId,cycleId,routeKey,routeJson,harness,host,sharedAccount,model,startedAt,outcome,eventId,org)
               VALUES (?1,?2,?3,?4,'claude','build-host',?5,?6,?7,'running',?8,?9)
               """,
               [
                 incident,
                 cycle,
                 key,
                 JSON.encode!(route),
                 route["sharedAccount"],
                 @model,
                 at,
                 "fixture:" <> route["accountId"],
                 @owner
               ]
             )

    key
  end

  defp requests(ctx, status \\ "open") do
    handler = Gateway.handlers(%{db: ctx.db, wake_tick_ms: 1_000})["decision-requests"]
    assert %{decision_requests: requests} = handler.(user_call(%{status: status}))
    requests
  end

  defp rule(ctx, id, decision) do
    Escalation.operator_rule(ctx.db, user_call(%{request_id: id, decision: decision}))
  end

  defp user_call(params),
    do: %{origin: "user:" <> @owner, principal: {:user, @owner}, params: params}

  defp session(db, key, archetype, host, harness \\ "claude") do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: @owner,
      kind: if(key == @main, do: "main", else: "custom"),
      origin: "test",
      archetype: archetype,
      harness: harness,
      provider: if(harness == "claude", do: "anthropic", else: "fixture_provider"),
      host: host,
      model: Model.new(@model)
    })
  end

  defp model_hold(db, key, host, account_id \\ nil) do
    assert {:ok, :recorded} =
             DB.transaction(db, fn txn ->
               ModelRateLimit.record_in_txn(txn, %{
                 harness: "claude",
                 host: host,
                 model: @model,
                 account_id: account_id,
                 compaction_attempt_key: key <> "/fixture-attempt",
                 observed_at: @at,
                 cause: "fixture 429",
                 principal: "process:tightbeam"
               })
             end)
  end

  defp load_recovery_policy(ctx) do
    seed = Path.join(:code.priv_dir(:tightbeam), "seed/rules/harness-health-recovery.toml")
    File.cp!(seed, Path.join(ctx.rules_dir, Path.basename(seed)))
    Rules.load!(ctx.base_dir, [])
  end

  defp account_hold(ctx, session_key \\ @main, host \\ "build-host", opts \\ []) do
    {:ok, {:ok, seq}} =
      DB.transaction(ctx.db, fn txn ->
        {:ok, seq} =
          Ledger.enqueue_in_txn(txn, %{
            session_key: session_key,
            message_id: Tightbeam.Id.uuid4(),
            origin: "fixture",
            prompt: "fixture"
          })

        Txn.q(txn, "UPDATE turns SET status='failed',model=?2 WHERE seq=?1", [seq, @model])
        {:ok, seq}
      end)

    assert {:opened, %{id: incident_id}} =
             HarnessHealth.observe(ctx.db, %{
               correlation_id: "harness-turn:#{seq}:rate-limit-dead",
               session_key: session_key,
               harness: Keyword.get(opts, :harness, "claude"),
               host: host,
               failure_class: "rate-limit-dead",
               evidence_kind: "authoritative-provider",
               observed_at: Keyword.get(opts, :observed_at, @at),
               cause: "Fixture account limit",
               principal: "process:tightbeam"
             })

    incident_id
  end

  defp record_failed_check(ctx, incident, cycle, at, excerpt) do
    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               %{"routes" => [route]} = Snapshot.harness_health_hold(txn, incident)
               key = RecoveryCheck.route_key(route)

               Txn.q(
                 txn,
                 """
                 INSERT INTO harness_health_recovery_checks
                   (holdId,cycleId,routeKey,routeJson,harness,host,sharedAccount,model,startedAt,outcome,eventId,org)
                 VALUES (?1,?2,?3,?4,'claude','build-host','shared',?5,?6,'running','fixture-check',?7)
                 """,
                 [incident, cycle, key, JSON.encode!(route), @model, at, @owner]
               )

               RecoveryCheck.record_result_in_txn(
                 txn,
                 incident,
                 cycle,
                 key,
                 "failed",
                 excerpt,
                 at + 1
               )
             end)
  end

  defp install_successful_probe(base_dir) do
    bin = Path.join(base_dir, "bin")
    path = Path.join(bin, "claude")
    File.mkdir_p!(bin)

    File.write!(path, """
    #!/bin/sh
    case "$1" in
      --version) printf '2.1.337 (Claude Code)\\n' ;;
      --help) printf '%s\\n' '-p --tools --model --safe-mode --strict-mcp-config --no-session-persistence --output-format' ;;
      -p)
        test "$4" = "--model" || exit 2
        printf '%s\\n' "$5" >> "${0%/*}/fixture-probe.log"
        ;;
      *) exit 2 ;;
    esac
    """)

    File.chmod!(path, 0o700)

    login = Tightbeam.Credentials.credential_path(base_dir, "build-host", :anthropic)
    File.mkdir_p!(Path.dirname(login))
    File.write!(login, JSON.encode!(%{claudeAiOauth: %{accessToken: "synthetic-probe-token"}}))

    root = Path.join(base_dir, "adapters")
    installed = Claude.installed_adapter(root)
    package = Path.join(root, "node_modules/@agentclientprotocol/claude-agent-acp")
    entry = Path.join(package, "fixture-acp")
    File.mkdir_p!(package)
    File.mkdir_p!(Path.dirname(installed))
    File.write!(entry, "#!/bin/sh\nexit 1\n")
    File.chmod!(entry, 0o700)
    File.ln_s!(entry, installed)

    File.write!(
      Path.join(package, "package.json"),
      JSON.encode!(%{name: Claude.install_package(), version: Claude.adapter_version()})
    )

    Path.join(bin, "fixture-probe.log")
  end

  # Each check records its outcome before its task exits. Await the task instead of
  # polling against a fixed deadline: its few local process starts can be slow
  # under load, and RecoveryProbe bounds the check by the policy timeout anyway.
  defp await_recovery_checks(task_sup) do
    for pid <- Task.Supervisor.children(task_sup) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 50_000
    end
  end

  defp assert_filing_fact(ctx, id) do
    assert {:ok, [["process:tightbeam/coordinator-hold", "user:" <> @owner]]} =
             DB.query(
               ctx.db,
               """
               SELECT json_extract(payload,'$.raiserPrincipal'),json_extract(payload,'$.addressedPrincipal')
               FROM condition_facts WHERE kind='decision-request-filed' AND scope=?1
               """,
               [id]
             )
  end

  defp assert_no_notifications(ctx) do
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt'")
    refute_received {:harklight_called, _}
  end
end
