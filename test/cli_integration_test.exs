defmodule Tightbeam.CliIntegrationTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Model

  @moduletag :cli_integration

  alias Tightbeam.{
    Assets,
    Archetypes,
    Assignments,
    CliCompatibility,
    ConditionFacts,
    DB,
    Devices,
    Escalation,
    EventLog,
    Gateway,
    Idempotency,
    Ledger,
    NoticeBatcher,
    Org,
    Projection,
    RailRemedy,
    Rails,
    Roles,
    Rules,
    Wakes,
    WorkItems,
    WorkState
  }

  alias Tightbeam.TestSupport.DBFailureReportingFixture
  alias Tightbeam.Wire.Router

  setup_all do
    cli_dir = Path.expand("../cli", __DIR__)
    target_dir = Path.join(cli_dir, "target/cli-integration")
    binary = Path.join(target_dir, "release/tightbeam")

    # Other suites rebuild target/release. This suite owns its parser executable.
    {output, status} =
      System.cmd("cargo", ["build", "--release"],
        cd: cli_dir,
        env: [{"CARGO_TARGET_DIR", target_dir}],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("CLI integration build failed:\n#{output}")

    unless File.exists?(binary) do
      raise "CLI integration build did not produce #{binary}"
    end

    {:ok, binary: binary}
  end

  setup %{binary: binary} = test do
    db = :"cli_integration_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    base_dir =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-cli-integration-#{System.unique_integer([:positive])}"
      )

    workdir = Path.join(base_dir, "work/session/nested")
    outside = Path.join(base_dir, "outside")
    File.mkdir_p!(workdir)
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(base_dir) end)

    # Delegate to the ONE canonical schema list. A hand-kept copy here is how
    # this test ran without one of the schema modules: three lists had to agree and
    # did not.
    :ok = Tightbeam.Schema.ensure_all(db)

    register_hosts(db, %{"testhost" => %{ssh: nil, base_dir: base_dir, cli_bin: nil}})

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1)"
      )

    session =
      Org.create(db, %{
        session_key: "cli-holder",
        display_name: "CLI Holder",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(db, "cli-holder", "carla", session.session_key)

    worker =
      Org.create(db, %{
        session_key: "cli-worker",
        display_name: "CLI Worker",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(db, "cli-worker", "carla", worker.session_key)

    gateway_config = %{
      db: db,
      base_dir: base_dir,
      cwd: base_dir,
      default_harness: :claude,
      default_model: Model.new("fable"),
      wake_tick_ms: 1_000
    }

    gateway_config =
      if test[:artifact_pin_store] do
        root = Path.join(base_dir, "artifact-blobs")

        store =
          start_supervised!(
            {Tightbeam.ArtifactBlobStore,
             root: root, budget_bytes: 140_006, floor_bytes: 0, floor_percent: 0}
          )

        receiver = self()

        capture_runner = fn argv, collector ->
          send(receiver, {:remote_artifact_capture, argv})
          {Enum.into([:binary.copy(<<0, 255>>, 70_000)], collector), 0}
        end

        Map.merge(gateway_config, %{
          artifact_blob_root: root,
          artifact_blob_store: store,
          artifact_capture_runner: capture_runner
        })
      else
        gateway_config
      end

    Archetypes.load!(base_dir)
    real_handlers = Gateway.handlers(gateway_config)
    Rules.load!(base_dir, Map.keys(real_handlers))
    test_pid = self()

    handlers =
      Map.new(real_handlers, fn
        {"tune", _handler} ->
          {"tune",
           fn call ->
             send(test_pid, {:cli_call, call})

             if call.params[:setting] == "rename" do
               real_handlers["tune"].(call)
             else
               %{ok: false, code: "same_harness", message: "omit --harness"}
             end
           end}

        {verb, handler} ->
          {verb,
           fn call ->
             send(test_pid, {:cli_call, call})
             handler.(call)
           end}
      end)

    capacity_server =
      if test[:provider_accounts_enabled] do
        :ok = Tightbeam.ProviderAccounts.ensure_schema(db)
        :ok = Tightbeam.Capacity.Store.ensure_schema(db)
        tasks = start_supervised!({Task.Supervisor, []})

        start_supervised!(
          {Tightbeam.Capacity.Refresh,
           entry: &Tightbeam.Capacity.Store.entry(db, &1),
           task_supervisor: tasks,
           collect: fn _, _ -> raise "fresh fixture must not probe a provider" end}
        )
      end

    router_opts =
      Router.init(
        db: db,
        base_dir: base_dir,
        handlers: handlers,
        artifact_blob_store: gateway_config[:artifact_blob_store],
        cli_token: "tbc_cli_integration",
        provider_accounts_enabled: test[:provider_accounts_enabled] || false,
        capacity_server: capacity_server,
        session_status: fn _ -> nil end
      )

    bandit =
      start_supervised!(
        {Bandit, plug: {Router, router_opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

    File.write!(
      Path.join(base_dir, "work/session/.tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: session.cli_token,
        sessionKey: session.session_key
      })
    )

    %{
      base_dir: base_dir,
      binary: binary,
      db: db,
      handlers: handlers,
      artifact_blob_store: gateway_config[:artifact_blob_store],
      port: port,
      session: session,
      worker: worker,
      workdir: workdir,
      outside: outside
    }
  end

  @tag provider_accounts_enabled: true
  test "session discovery reads existing accounts and capacity through the real CLI", ctx do
    :ok = Tightbeam.ProviderAccounts.ensure_schema(ctx.db)
    :ok = Tightbeam.Capacity.Store.ensure_schema(ctx.db)

    assert {:ok, :ok} =
             Tightbeam.ProviderAccounts.record_existing_shared(
               ctx.db,
               "testhost",
               "openai",
               "codex",
               "subscription",
               "signed_in",
               "ok",
               System.system_time(:millisecond)
             )

    id = Tightbeam.ProviderAccounts.shared_id(ctx.db, "codex", "testhost")

    now = System.system_time(:millisecond)

    sample = %{
      observed_at: now,
      plan: "pro",
      diagnostics: [],
      subscription: %{},
      windows: [
        %{
          id: "primary",
          name: "Primary",
          used_percent: 42,
          window_seconds: 18000,
          scope: "account",
          model: nil,
          resets_at: now + 60_000
        }
      ]
    }

    account = Tightbeam.ProviderAccounts.get(ctx.db, id)

    assert {:ok, _, _} =
             Tightbeam.Capacity.Collector.record(ctx.db, account, {:ok, sample}, now, now)

    # The nested working directory discovers only the fixture session credential.
    run = fn args ->
      System.cmd(ctx.binary, args ++ ["--json"], cd: ctx.workdir, stderr_to_stdout: true)
    end

    assert {output, 0} = run.(["accounts", "list"])
    assert %{"accounts" => [%{"id" => ^id}]} = JSON.decode!(output)
    assert {output, 0} = run.(["accounts", "show", id])
    assert %{"id" => ^id, "harness" => "codex"} = JSON.decode!(output)
    assert {output, 0} = run.(["capacity"])

    assert %{
             "results" => [
               %{"accountId" => ^id, "sample" => %{"windows" => [%{"usedPercent" => 42}]}}
             ]
           } = JSON.decode!(output)

    assert {output, 1} = run.(["accounts", "show", "missing"])
    assert output =~ "HTTP 404 ACCOUNT_NOT_FOUND"
  end

  test "session discovery preserves disabled account and capacity 503 responses", ctx do
    for {args, code} <- [
          {["accounts", "list"], "PROVIDER_ACCOUNTS_DISABLED"},
          {["accounts", "show", "fixture-account"], "PROVIDER_ACCOUNTS_DISABLED"},
          {["capacity"], "CAPACITY_DISABLED"}
        ] do
      assert {output, 1} =
               System.cmd(ctx.binary, args ++ ["--json"], cd: ctx.workdir, stderr_to_stdout: true)

      assert output =~ "HTTP 503 #{code}"
    end
  end

  test "HolderProd CLI settings change live scan cadence and admission limits", ctx do
    scheduler = Tightbeam.HolderProd.Scheduler
    scan_interval = "holder-prod-scan-interval-seconds"
    per_scan_cap = "holder-prod-per-scan-cap"

    run = fn args ->
      System.cmd(ctx.binary, ["config" | args] ++ ["--as-user", ctx.session.owner_user_id],
        cd: ctx.outside,
        env: [
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
          {"TIGHTBEAM_TOKEN", "tbc_cli_integration"}
        ],
        stderr_to_stdout: true
      )
    end

    get = fn setting ->
      assert {output, 0} = run.(["get", setting])
      JSON.decode!(output)
    end

    set = fn setting, value ->
      assert {output, 0} = run.(["set", setting, to_string(value)])
      assert %{"value" => ^value, "source" => "persisted"} = JSON.decode!(output)
    end

    assert %{"value" => 60, "source" => "default"} = get.(scan_interval)
    assert %{"value" => 16, "source" => "default"} = get.(per_scan_cap)
    assert %{"value" => "off", "source" => "default"} = get.("holder-prod-mode")
    assert %{"value" => 16, "source" => "default"} = get.("holder-prod-hourly-cap")
    assert %{"value" => 30, "source" => "default"} = get.("holder-prod-quiet-minutes")

    for setting <- [scan_interval, per_scan_cap] do
      assert {message, 1} = run.(["set", setting, "0"])
      assert message =~ "#{setting} must be a positive integer"
    end

    pending = fn ->
      assert {:ok, [[count]]} =
               DB.query(ctx.db, """
               SELECT COUNT(*) FROM assignment_holder_prod_attempts a
               JOIN wakes w ON w.wakeId=a.wakeId WHERE w.state='pending'
               """)

      count
    end

    pid = start_supervised!({scheduler, db: ctx.db})
    assert %{timer: nil} = :sys.get_state(pid)
    set.(scan_interval, 86_400)
    set.(per_scan_cap, 1)
    set.("holder-prod-hourly-cap", 5)
    assert pending.() == 0

    set.("holder-prod-mode", "sending")
    assert %{timer: initial_timer} = :sys.get_state(pid)
    assert is_reference(initial_timer)

    opened = System.system_time(:millisecond) - :timer.hours(1)

    for fixture <- 1..8 do
      holder = "prod-holder-#{fixture}"

      Org.create(ctx.db, %{
        session_key: holder,
        display_name: "Prod holder #{fixture}",
        owner_user_id: ctx.session.owner_user_id,
        origin: "user:#{ctx.session.owner_user_id}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
                 VALUES (?1,'Fixture work',?2,?3,?4,'open')
                 """,
                 ["asg_#{holder}", holder, ctx.session.session_key, opened]
               )
    end

    at = System.system_time(:millisecond)

    for offset <- 0..3 do
      assert {:ok, {"sending", 1}} = Tightbeam.HolderProd.sweep(ctx.db, at + offset)
      assert pending.() == offset + 1
    end

    counts =
      1..4
      |> Task.async_stream(fn _ -> Tightbeam.HolderProd.sweep(ctx.db, at + 4) end)
      |> Enum.map(fn {:ok, {:ok, {"sending", count}}} -> count end)

    assert Enum.sum(counts) == 1
    assert pending.() == 5
    assert {:ok, {"sending", 0}} = Tightbeam.HolderProd.sweep(ctx.db, at + 5)

    set.(per_scan_cap, 2)
    :sys.get_state(pid)
    assert pending.() == 5

    set.("holder-prod-hourly-cap", 8)
    :sys.get_state(pid)
    assert pending.() == 7

    :erlang.trace(pid, true, [:receive])
    :ok = :sys.suspend(pid)

    short_timer =
      try do
        set.(scan_interval, 1)
        db = Process.whereis(ctx.db)
        :ok = :sys.suspend(db)

        try do
          # The CLI write has committed. Defer the scheduler's first read at the real DB boundary.
          for _ <- 1..128,
              do: send(db, {:"$gen_call", {self(), make_ref()}, {:query, "SELECT 1", []}})

          assert DB.overloaded?(db)
          :ok = :sys.resume(pid)
          assert %{timer: timer} = :sys.get_state(pid)
          timer
        after
          :sys.resume(db)
        end
      after
        :sys.resume(pid)
      end

    assert short_timer != initial_timer
    assert_receive {:trace, ^pid, :receive, {:timeout, ^short_timer, {:scan, _due_at}}}, 5_000
    :erlang.trace(pid, false, [:receive])
    assert %{timer: next_timer} = :sys.get_state(pid)
    assert next_timer != short_timer
    assert pending.() == 8
    assert %{"value" => 1, "source" => "persisted"} = get.(scan_interval)
    assert %{"value" => 2, "source" => "persisted"} = get.(per_scan_cap)
  end

  test "rule set, show, and withdraw reach the gateway as the active role holder", ctx do
    previous = Application.get_env(:tightbeam, :subtree_rules)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :subtree_rules),
        else: Application.put_env(:tightbeam, :subtree_rules, previous)
    end)

    Application.put_env(:tightbeam, :subtree_rules, true)
    file = Path.join(ctx.workdir, "saved.toml")

    File.write!(file, """
    [[rule]]
    name = "example-rule"
    verb = "work-item-close"
    text = "Example refusal"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "agent" }]
    """)

    run = fn args ->
      System.cmd(ctx.binary, ["rule" | args], cd: ctx.workdir, stderr_to_stdout: true)
    end

    assert {saved, 0} = run.(["set", "--role", "cli-holder", "--file", "saved.toml"])

    assert %{"rules" => [%{"name" => "example-rule", "revision" => revision}]} =
             JSON.decode!(saved)

    assert_receive {:cli_call, %{verb: "rule-set", principal: {:session, "cli-holder"}}}

    assert {shown, 0} = run.(["show", "--role", "cli-holder", "--session", "cli-holder"])

    assert %{"rules" => [%{"name" => "example-rule", "revision" => ^revision}]} =
             JSON.decode!(shown)

    assert {outside, 0} =
             run.(["show", "--role", "cli-holder", "--session", ctx.worker.session_key])

    assert %{"rules" => []} = JSON.decode!(outside)

    assert {withdrawn, 0} = run.(["withdraw", "--role", "cli-holder", "--name", "example-rule"])
    assert %{"name" => "example-rule"} = JSON.decode!(withdrawn)

    assert {empty, 0} = run.(["show"])
    assert %{"rules" => []} = JSON.decode!(empty)

    Application.put_env(:tightbeam, :subtree_rules, false)
    assert {disabled, 1} = run.(["show"])
    assert disabled =~ "feature_disabled"
  end

  test "session-connect composes explicit organization identity with automatic session identity",
       ctx do
    start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    env = [
      {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
      {"TIGHTBEAM_TOKEN", "tbc_cli_integration"}
    ]

    args = ["session-connect", "--session", ctx.worker.session_key]

    assert {error, 1} =
             System.cmd(ctx.binary, args, cd: ctx.outside, env: env, stderr_to_stdout: true)

    assert error =~ "organization credential requires exactly one of --as-user or --as-process"
    refute_received {:cli_call, _}

    for {cwd, flags, origin, principal} <- [
          {ctx.workdir, [], "agent:cli-holder", {:session, "cli-holder"}},
          {ctx.outside, ["--as-user", "carla"], "user:carla", {:user, "carla"}},
          {ctx.outside, ["--as-process", "external-client"], "process:external-client",
           {:process, "external-client"}}
        ] do
      port =
        Port.open({:spawn_executable, ctx.binary}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:line, 1_048_576},
          {:cd, cwd},
          {:args, args ++ flags},
          {:env,
           Enum.map(env, fn {key, value} ->
             # Automatic session identity uses the fixture marker; an explicit
             # organization endpoint must win even when cwd has that marker.
             {String.to_charlist(key),
              if(flags == [], do: false, else: String.to_charlist(value))}
           end)}
        ])

      try do
        session_connect_frame(port, "ready")

        Port.command(
          port,
          JSON.encode!(%{
            type: "send",
            protocolVersion: 1,
            requestId: "identity",
            content: "identity composition"
          }) <> "\n"
        )

        assert %{"wakeId" => wake_id} = session_connect_frame(port, "send.accepted")
        assert_receive {:cli_call, %{verb: "wake", origin: ^origin, principal: ^principal}}
        assert %{origin: ^origin} = Wakes.get(ctx.db, wake_id)
      after
        if Port.info(port), do: Port.close(port)
      end
    end
  end

  defp session_connect_frame(port, wanted) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        frame = JSON.decode!(line)
        refute frame["type"] in ["fatal", "send.rejected"], inspect(frame)
        if frame["type"] == wanted, do: frame, else: session_connect_frame(port, wanted)

      {^port, {:exit_status, status}} ->
        flunk("session-connect exited with #{status} before #{wanted}")
    after
      5_000 -> flunk("session-connect did not emit #{wanted}")
    end
  end

  test "retirement withdrawal crosses the CLI wire and requires a reason", ctx do
    run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end

    target =
      Org.create(ctx.db, %{
        session_key: "retirement-target",
        display_name: "Retirement target",
        owner_user_id: "carla",
        origin: "user:carla",
        spawned_by: "cli-holder",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    protected =
      Org.create(ctx.db, %{
        session_key: "retirement-child",
        display_name: "Protected child",
        owner_user_id: "carla",
        origin: "user:carla",
        spawned_by: target.session_key,
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(ctx.db, "retirement-role", "carla", protected.session_key)
    assert {refused, 1} = run.(["retire", "--session", target.session_key])
    assert refused =~ "open_descendants"
    assert {_, 1} = run.(["retire-withdraw", "--session", target.session_key])
    assert {_, 1} = run.(["retire-withdraw", "--session", target.session_key, "--reason", " "])

    assert {withdrawn, 0} =
             run.([
               "retire-withdraw",
               "--session",
               target.session_key,
               "--reason",
               "still needed"
             ])

    assert JSON.decode!(withdrawn)["state"] == "withdrawn"
    assert Org.get(ctx.db, target.session_key).state == "active"
    assert Org.get(ctx.db, protected.session_key).state == "active"

    assert {:ok, [["withdrawn", "still needed", "session:cli-holder"]]} =
             DB.query(
               ctx.db,
               "SELECT state,withdrawalReason,withdrawnBy FROM unfinished_retirements WHERE targetSessionKey=?1",
               [target.session_key]
             )
  end

  for as_user <- [false, true] do
    @custody_as_user as_user
    test "session custody transfer retains caller with as-user=#{as_user}", ctx do
      run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end
      assert {created, 0} = run.(["work-item-create", "--title", "custody wire"])
      item = JSON.decode!(created)["id"]

      assert {assigned, 0} =
               run.([
                 "assign",
                 "--session",
                 "cli-holder",
                 "--subject",
                 "existing custody",
                 "--effect-kind",
                 "coordination",
                 "--work-item",
                 item
               ])

      assignment = JSON.decode!(assigned)["id"]

      args = [
        "session-custody-transfer",
        "--from",
        "cli-holder",
        "--to",
        "cli-worker",
        "--parent",
        "cli-worker",
        "--key",
        "wire-custody"
      ]

      args = if @custody_as_user, do: args ++ ["--as-user", "carla"], else: args
      assert {transferred, 0} = run.(args)
      result = JSON.decode!(transferred)
      assert result["principal"] == "session:cli-holder"

      assert_receive {:cli_call,
                      %{verb: "session-custody-transfer", principal: {:session, "cli-holder"}}}

      assert {replayed, 0} = run.(args)
      assert JSON.decode!(replayed) == result

      assert {:ok, [["cli-worker", "cli-holder", "cli-worker", "open"]]} =
               DB.query(
                 ctx.db,
                 "SELECT holderKey,openedBySession,currentOpenerSessionKey,state FROM assignments WHERE id=?1",
                 [assignment]
               )

      assert {:ok, [["session", "session:cli-holder"]]} =
               DB.query(
                 ctx.db,
                 "SELECT principalKind,principalRef FROM session_reparent_events WHERE assignmentId=?1",
                 [assignment]
               )
    end
  end

  test "session reparent crosses the real CLI wire and preserves assignment continuity", ctx do
    run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end

    assert {created, 0} =
             run.(["work-item-create", "--title", "reparent wire", "--as-user", "carla"])

    item = JSON.decode!(created)["id"]

    assert {assigned, 0} =
             run.([
               "assign",
               "--session",
               "cli-holder",
               "--subject",
               "existing work",
               "--effect-kind",
               "coordination",
               "--work-item",
               item,
               "--as-user",
               "carla"
             ])

    assignment = JSON.decode!(assigned)["id"]

    args = [
      "session-reparent",
      "--session",
      "cli-holder",
      "--parent",
      "cli-worker",
      "--assignment",
      assignment,
      "--key",
      "wire-reparent"
    ]

    assert {corrected, 0} = run.(args)
    result = JSON.decode!(corrected)
    assert result["session"]["currentParent"] == "cli-worker"
    assert result["session"]["originParent"] == nil
    assert_receive {:cli_call, %{verb: "session-reparent", principal: {:session, "cli-holder"}}}
    assert {retried, 0} = run.(args)
    assert JSON.decode!(retried) == result

    assert {:ok, [[nil]]} =
             DB.query(ctx.db, "SELECT spawnedBy FROM sessions WHERE sessionKey='cli-holder'")

    assert {:ok, [[nil, "cli-holder", "cli-holder", "open"]]} =
             DB.query(
               ctx.db,
               "SELECT openedByUser,openedBySession,holderKey,state FROM assignments WHERE id=?1",
               [assignment]
             )

    assert {finished, 0} =
             run.([
               "attest",
               assignment,
               "--kind",
               "completion",
               "--note",
               "existing work completed"
             ])

    assert JSON.decode!(finished)["assignment"]["state"] == "closed"

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='cli-worker'")
  end

  test "session rename uses stable keys and preserves history, assignment, and ownership", ctx do
    run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end
    owner_id = ctx.session.owner_user_id

    {:appended, history} =
      Projection.append(ctx.db, %{
        session_key: ctx.worker.session_key,
        role: "user",
        content: "history before rename"
      })

    assert {created, 0} =
             run.(["work-item-create", "--title", "rename wire", "--as-user", owner_id])

    work_item_id = JSON.decode!(created)["id"]

    assert {assigned, 0} =
             run.([
               "assign",
               "--session",
               "cli-worker",
               "--subject",
               "existing work",
               "--effect-kind",
               "coordination",
               "--work-item",
               work_item_id,
               "--as-user",
               owner_id
             ])

    assignment_id = JSON.decode!(assigned)["id"]

    # Prove this is the existing same-owner path, not an administrator shortcut.
    {:ok, _} =
      DB.query(ctx.db, "UPDATE users SET isAdmin=0 WHERE userId=?1", [owner_id])

    {renamed_output, rename_status} =
      run.([
        "session-rename",
        "--session",
        "cli-worker",
        "--display-name",
        "  New Worker  "
      ])

    assert_receive {:cli_call,
                    %{
                      verb: "tune",
                      session_key: "cli-worker",
                      principal: {:session, "cli-holder"},
                      params: %{setting: "rename", display_name: "  New Worker  "}
                    }}

    assert rename_status == 0, renamed_output
    assert JSON.decode!(renamed_output)["stream"]["displayName"] == "  New Worker  "

    assert Org.get(ctx.db, "cli-worker").display_name == "  New Worker  "
    assert Org.get(ctx.db, "  New Worker  ") == nil
    assert {:ok, "cli-worker", false} = Roles.resolve(ctx.db, "cli-worker")

    assert {:ok, [["cli-worker", "open"]]} =
             DB.query(
               ctx.db,
               "SELECT holderKey,state FROM assignments WHERE id=?1",
               [assignment_id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM messages WHERE id=?1 AND sessionKey='cli-worker'",
               [history.id]
             )

    # A session owned by another user remains protected by the existing tune
    # authorization rule, even though the CLI command accepts its stable key.
    outsider_id = "rename-outsider"

    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES (?1, 0, 1)", [
        outsider_id
      ])

    other =
      Org.create(ctx.db, %{
        session_key: "other-owner-worker",
        display_name: "Other Worker",
        owner_user_id: outsider_id,
        origin: "user:" <> outsider_id,
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    {collision, status} =
      run.(["session-rename", "--session", "cli-worker", "--display-name", " other worker "])

    assert status != 0
    assert %{"code" => "display_name_taken", "ok" => false} = JSON.decode!(collision)
    assert Org.get(ctx.db, "cli-worker").display_name == "  New Worker  "

    {empty_name, status} =
      run.(["session-rename", "--session", "cli-worker", "--display-name", "  \t "])

    assert status != 0
    assert %{"code" => "display_name_empty", "ok" => false} = JSON.decode!(empty_name)
    assert Org.get(ctx.db, "cli-worker").display_name == "  New Worker  "

    {denied, status} =
      run.([
        "session-rename",
        "--session",
        other.session_key,
        "--display-name",
        "Changed by owner"
      ])

    assert status != 0
    assert %{"code" => "not_found", "ok" => false} = JSON.decode!(denied)
    assert Org.get(ctx.db, other.session_key).display_name == "Other Worker"

    assert {self_renamed, 0} =
             run.([
               "session-rename",
               "--session",
               "cli-holder",
               "--display-name",
               "Renamed Holder"
             ])

    assert JSON.decode!(self_renamed)["stream"]["sessionKey"] == "cli-holder"
    assert Org.get(ctx.db, "cli-holder").display_name == "Renamed Holder"

    {empty_name, status} =
      run.(["session-rename", "--session", "cli-worker", "--display-name", "  "])

    assert status != 0
    assert %{"code" => "display_name_empty", "ok" => false} = JSON.decode!(empty_name)
    assert Org.get(ctx.db, "cli-worker").display_name == "  New Worker  "
  end

  test "real CLI fact-get reads without recording and condition says that it records", ctx do
    test_pid = self()

    start_supervised!(
      {Wakes,
       db: ctx.db,
       name: Tightbeam.WakeScheduler,
       tick_ms: 60_000,
       deliver: fn delivery -> send(test_pid, {:fact_wake_delivery, delivery}) end}
    )

    # Stdout only: the CLI may add wait advice on stderr.
    run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir) end

    facts = fn ->
      {:ok, [[count]]} =
        DB.query(ctx.db, "SELECT count(*) FROM condition_facts WHERE kind='build.ready'")

      count
    end

    read = fn args ->
      assert {output, 0} = run.(["fact-get", "--kind", "build.ready"] ++ args)
      JSON.decode!(output)
    end

    assert {waiting, 0} =
             run.([
               "wake",
               "--session",
               "cli-holder",
               "--when-fact",
               "build.ready",
               "--when-scope",
               "app",
               "--fallback-after",
               "2h",
               "--wait-reason",
               "Waiting for the build",
               "--prompt",
               "read the build"
             ])

    wake_id = JSON.decode!(waiting)["wakeId"]

    assert read.(["--scope", "app"]) == %{"exists" => false, "fact" => nil}
    assert read.([]) == %{"exists" => false, "fact" => nil}
    assert facts.() == 0
    assert Wakes.get(ctx.db, wake_id).state == "pending"

    assert {filed, 0} = run.(["condition", "--kind", "build.ready", "--scope", "app"])
    assert %{"factId" => fact_id, "ts" => ts, "message" => message} = JSON.decode!(filed)

    assert message ==
             "recorded fact #{fact_id} (kind build.ready, scope app); " <>
               "waiters on this kind/scope will wake"

    assert Wakes.get(ctx.db, wake_id).state == "fired"

    recorded = %{
      "exists" => true,
      "fact" => %{
        "id" => fact_id,
        "ts" => ts,
        "kind" => "build.ready",
        "scope" => "app",
        "origin" => "agent:cli-holder",
        "payload" => nil
      }
    }

    assert read.(["--scope", "app"]) == recorded
    assert read.([]) == recorded
    assert read.(["--scope", "other"]) == %{"exists" => false, "fact" => nil}
    assert facts.() == 1

    assert {help, 0} = run.(["help", "condition"])
    assert help =~ "RECORDS a fact"
    assert help =~ "use fact-get"
    assert {read_help, 0} = run.(["fact-get", "--help"])
    assert read_help =~ "Read-only: it records nothing."
    assert facts.() == 1
  end

  test "typed consequence crosses the real CLI wire with authenticated assignment custody", ctx do
    start_supervised!(
      {Wakes,
       db: ctx.db,
       name: Tightbeam.WakeScheduler,
       tick_ms: 60_000,
       deliver: fn _ -> flunk("wire admission must not deliver an unrelated wake") end}
    )

    run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end

    assert {assigned, 0} =
             run.(["assign", "--session", "cli-holder", "--subject", "R1 wire proof"])

    assignment = JSON.decode!(assigned)["id"]
    assert is_binary(assignment)

    assert {attested, 0} =
             run.([
               "attest",
               assignment,
               "--kind",
               "progress",
               "--note",
               "Wire consequence evidence"
             ])

    evidence = JSON.decode!(attested)["attest"]["id"]
    assert is_binary(evidence)

    payload = %{
      "assignmentId" => assignment,
      "consequenceKey" => "release",
      "revision" => "wire-one",
      "attentionRequestId" => "wire-attention-one",
      "evidenceAttestId" => evidence,
      "explicitAttention" => true
    }

    args = [
      "condition",
      "--kind",
      "obligation-consequence-changed",
      "--scope",
      assignment,
      "--payload",
      JSON.encode!(payload)
    ]

    assert {filed, 0} = run.(args)
    fact_id = JSON.decode!(filed)["factId"]
    assert is_integer(fact_id) and fact_id > 0

    assert_receive {:cli_call,
                    %{
                      verb: "condition",
                      principal: {:session, "cli-holder"},
                      params: %{payload: ^payload, scope: ^assignment}
                    }}

    assert {:ok, [[encoded, origin]]} =
             DB.query(
               ctx.db,
               "SELECT payload,origin FROM condition_facts WHERE id=?1 AND scope=?2",
               [fact_id, assignment]
             )

    assert JSON.decode!(encoded) == payload
    assert origin == "agent:cli-holder"
    assert {replay, 0} = run.(args)
    assert JSON.decode!(replay)["factId"] == fact_id

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM condition_facts WHERE kind='obligation-consequence-changed' AND scope=?1",
               [assignment]
             )

    other_dir = session_workdir!(ctx, ctx.worker)
    assert {refused, 1} = System.cmd(ctx.binary, args, cd: other_dir, stderr_to_stdout: true)
    assert refused =~ "not_authorized"

    assert {malformed, 1} =
             run.([
               "condition",
               "--kind",
               "obligation-consequence-changed",
               "--scope",
               assignment,
               "--payload",
               "[]"
             ])

    assert malformed =~ "payload"

    assert {:ok, [[^encoded, ^origin]]} =
             DB.query(
               ctx.db,
               "SELECT payload,origin FROM condition_facts WHERE id=?1 AND scope=?2",
               [fact_id, assignment]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM condition_facts WHERE kind='obligation-consequence-changed' AND scope=?1",
               [assignment]
             )

    assert {:ok, [[state]]} =
             DB.query(ctx.db, "SELECT reminderState FROM assignments WHERE id=?1", [assignment])

    assert JSON.decode!(state)["currentConsequence"] == payload

    assert {read, 0} =
             run.([
               "fact-get",
               "--kind",
               "obligation-consequence-changed",
               "--scope",
               assignment
             ])

    assert %{"exists" => true, "fact" => %{"id" => ^fact_id, "payload" => ^payload}} =
             JSON.decode!(read)
  end

  # Regression: a cannot-proceed release tuple names its principal as
  # `session:<key>`, while that session's `condition` records origin
  # `agent:<key>`. The matcher compared the two strings, so the named principal's
  # release fact never settled the block and completion stayed refused.
  test "real CLI release fact from the named session principal settles cannot-proceed", ctx do
    holder = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end
    worker_dir = session_workdir!(ctx, ctx.worker)
    worker = fn args -> System.cmd(ctx.binary, args, cd: worker_dir, stderr_to_stdout: true) end

    assert {assigned, 0} =
             holder.([
               "assign",
               "--session",
               ctx.worker.session_key,
               "--subject",
               "release fact principal",
               "--effect-kind",
               "coordination"
             ])

    assignment = JSON.decode!(assigned)["id"]

    assert {_filed, 0} =
             worker.([
               "attest",
               assignment,
               "--kind",
               "cannot-proceed",
               "--note",
               "waiting for sign-in",
               "--release-fact-kind",
               "signin-ready",
               "--release-fact-scope",
               assignment,
               "--release-fact-principal-ref",
               "session:" <> ctx.session.session_key
             ])

    assert {refused, 1} =
             worker.(["attest", assignment, "--kind", "completion", "--note", "done"])

    assert refused =~ "cannot_proceed_standing"

    assert {fact, 0} =
             holder.(["condition", "--kind", "signin-ready", "--scope", assignment])

    fact_id = JSON.decode!(fact)["factId"]

    assert {:ok, [["settled", "release-fact", ^fact_id]]} =
             DB.query(
               ctx.db,
               "SELECT state, settlementKind, settlementFactId FROM assignment_cannot_proceed WHERE assignmentId=?1",
               [assignment]
             )

    assert {checked, 0} =
             holder.(["assignment-get", assignment, "--fact-id", Integer.to_string(fact_id)])

    assert %{"matcherPredicate" => true} = JSON.decode!(checked)["releaseFactCheck"]

    assert {_completed, 0} =
             worker.(["attest", assignment, "--kind", "completion", "--note", "done"])
  end

  test "real CLI scheduled wakes retain their assignment link", ctx do
    {assignment_output, 0} =
      System.cmd(
        ctx.binary,
        ["assign", "--session", "cli-holder", "--subject", "scheduled wake link"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assignment = JSON.decode!(assignment_output)["id"]
    at = Integer.to_string(System.system_time(:millisecond) + 3_600_000)

    forms = [
      {"after", ["--after", "1h"]},
      {"at", ["--at", at]},
      {"fact",
       [
         "--when-fact",
         "build-finished",
         "--when-scope",
         "build-1",
         "--fallback-after",
         "1h"
       ]}
    ]

    for {name, timing_args} <- forms do
      prompt = "scheduled wake link: #{name}"

      {output, 0} =
        System.cmd(
          ctx.binary,
          ["wake", "--session", "cli-holder", "--assignment", assignment] ++
            timing_args ++
            ["--prompt", prompt, "--wait-reason", "Waiting on the fixture checkpoint"],
          cd: ctx.workdir
        )

      assert_receive {:cli_call, %{verb: "wake", params: wire_params}}
      assert wire_params.assignment_id == assignment

      wake = Wakes.get(ctx.db, JSON.decode!(output)["wakeId"])
      assert wake.assignment_id == assignment
      assert wake.prompt == prompt
      assert is_nil(wake.wait_mode)

      case name do
        "after" ->
          assert wake.due_at > System.system_time(:millisecond)

        "at" ->
          assert wake.due_at == String.to_integer(at)

        "fact" ->
          assert wake.condition_kind == "build-finished"
          assert wake.condition_scope == "build-1"
      end
    end
  end

  test "real CLI sends an invalid immediate assignment reference to the gateway", ctx do
    {output, status} =
      System.cmd(
        ctx.binary,
        [
          "wake",
          "--session",
          "cli-worker",
          "--assignment",
          "missing-immediate-reference",
          "--prompt",
          "check the named work"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert status != 0
    assert output =~ "unknown_assignment"

    assert_receive {:cli_call,
                    %{
                      verb: "wake",
                      principal: {:session, "cli-holder"},
                      params: %{assignment_id: "missing-immediate-reference"}
                    }}

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId='missing-immediate-reference'"
             )
  end

  test "holder's dated CLI wake admits one exact assignment continuation", ctx do
    {assignment_output, 0} =
      System.cmd(
        ctx.binary,
        ["assign", "--session", "cli-holder", "--subject", "dated continuation"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assignment = JSON.decode!(assignment_output)["id"]
    future = Integer.to_string(System.system_time(:millisecond) + 3_600_000)
    reason = "Waiting for the external deadline"

    {refusal, 1} =
      System.cmd(
        ctx.binary,
        [
          "wake",
          "--session",
          "cli-holder",
          "--assignment",
          assignment,
          "--after",
          "1h",
          "--prompt",
          "continue the same assignment"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert refusal =~ "Recording a wait requires a nonblank --wait-reason"

    for timing <- [["--after", "1h"], ["--at", future]] do
      {output, 0} =
        System.cmd(
          ctx.binary,
          ["wake", "--session", "cli-holder", "--assignment", assignment] ++
            timing ++ ["--prompt", "continue the same assignment", "--wait-reason", reason],
          cd: ctx.workdir,
          stderr_to_stdout: true
        )

      wake = Wakes.get(ctx.db, JSON.decode!(output)["wakeId"])
      assert wake.assignment_id == assignment
      assert wake.obligation_ref == assignment
      assert wake.creator_session_key == "cli-holder"
      assert wake.wait_reason == reason
      assert wake.wait_mode == nil
      assert wake.due_at > wake.created_at

      assert {:ok, [["pending"]]} =
               DB.query(
                 ctx.db,
                 "SELECT controllerState FROM supervision_liveness_sidecar WHERE wakeId=?1 AND controllerOrigin='holder_continuation'",
                 [wake.wake_id]
               )
    end

    {output, 0} =
      System.cmd(
        ctx.binary,
        [
          "wake",
          "--session",
          "cli-worker",
          "--assignment",
          assignment,
          "--after",
          "1h",
          "--prompt",
          "ordinary reminder"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    [warning, json] = String.split(output, "\n", parts: 2)
    reply = JSON.decode!(json)
    assert [%{"code" => "missing_wait_reason", "message" => ^warning}] = reply["warnings"]
    other_target = Wakes.get(ctx.db, reply["wakeId"])
    assert other_target.assignment_id == assignment
    assert other_target.obligation_ref == nil

    {output, 0} =
      System.cmd(
        ctx.binary,
        [
          "wake",
          "--session",
          "cli-holder",
          "--assignment",
          assignment,
          "--at",
          "1",
          "--prompt",
          "past reminder"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    past = Wakes.get(ctx.db, JSON.decode!(output)["wakeId"])
    assert past.assignment_id == assignment
    assert past.obligation_ref == nil
  end

  test "manual obligation continuation examples register rows and deliver intact prompts", ctx do
    {help, 0} = System.cmd(ctx.binary, ["wake", "--help"])
    assert help =~ "--after-turn"
    assert help =~ "--predicate"
    assert help =~ "--fallback-after"
    # Stop at the durable notification boundary; do not start an agent/provider lane.
    lane =
      spawn_link(fn ->
        receive_loop = fn receive_loop ->
          receive do
            {:"$gen_call", from, {:ensure_lane, _key}} ->
              GenServer.reply(from, :ok)
              receive_loop.(receive_loop)
          end
        end

        receive_loop.(receive_loop)
      end)

    on_exit(fn -> Process.exit(lane, :kill) end)

    start_supervised!(
      {Wakes,
       db: ctx.db,
       name: Tightbeam.WakeScheduler,
       tick_ms: 60_000,
       deliver: fn wake ->
         Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
           db: ctx.db,
           wake_id: wake.wake_id,
           sender: wake.origin,
           target_gate: if(wake.target_gate == 0, do: nil, else: wake),
           fire_wake_in_txn: wake.origin == "process:tightbeam",
           lane_manager: lane
         )
       end,
       delivery_opts: [lane_manager: lane]}
    )

    ids =
      for {key, subject} <- [{"cli-holder", "A"}, {"cli-worker", "R"}, {"cli-worker", "V"}] do
        {output, 0} =
          System.cmd(ctx.binary, ["assign", "--session", key, "--subject", subject],
            cd: ctx.workdir,
            stderr_to_stdout: true
          )

        JSON.decode!(output)["id"]
      end

    [assignment, resolver, verifier] = ids

    schedule_assignment_wake = fn timing_args, prompt ->
      {output, 0} =
        System.cmd(
          ctx.binary,
          ["wake", "--session", "cli-holder", "--assignment", assignment] ++
            timing_args ++ ["--prompt", prompt],
          cd: ctx.workdir
        )

      assert_receive {:cli_call, %{verb: "wake", params: %{assignment_id: ^assignment}}}

      wake = Wakes.get(ctx.db, JSON.decode!(output)["wakeId"])
      assert wake.assignment_id == assignment
      wake
    end

    immediate_prompt = "The assignment is ready for review"

    {immediate_output, 0} =
      System.cmd(
        ctx.binary,
        [
          "wake",
          "--session",
          "cli-worker",
          "--assignment",
          assignment,
          "--prompt",
          immediate_prompt
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert_receive {:cli_call,
                    %{
                      verb: "wake",
                      principal: {:session, "cli-holder"},
                      params: %{assignment_id: ^assignment}
                    }}

    immediate_id = JSON.decode!(immediate_output)["wakeId"]
    immediate_wake = Wakes.get(ctx.db, immediate_id)
    assert immediate_wake.assignment_id == assignment
    assert immediate_wake.session_key == "cli-worker"
    assert immediate_wake.prompt == immediate_prompt
    assert is_nil(immediate_wake.wait_mode)
    assert is_nil(immediate_wake.obligation_ref)
    assert is_nil(immediate_wake.resolver_id)
    assert is_nil(immediate_wake.verification_assignment_id)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM supervision_liveness_sidecar WHERE wakeId=?1",
               [immediate_id]
             )

    Wakes.fire_due(Tightbeam.WakeScheduler)

    assert [
             %{delivery_wake_id: immediate_delivery_id, batch_state: "delivered"}
           ] = NoticeBatcher.source_refs(ctx.db, immediate_id)

    assert {:ok, [["cli-worker", ^assignment, delivered_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,assignmentId,prompt FROM turns WHERE wakeId=?1",
               [immediate_delivery_id]
             )

    assert delivered_prompt =~ immediate_prompt
    assert Wakes.get(ctx.db, immediate_id).state == "fired"

    {timed_output, 0} =
      System.cmd(
        ctx.binary,
        [
          "wake",
          "--session",
          "cli-worker",
          "--assignment",
          assignment,
          "--after",
          "1h",
          "--prompt",
          "timed assignment reminder"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert_receive {:cli_call,
                    %{
                      verb: "wake",
                      principal: {:session, "cli-holder"},
                      params: %{assignment_id: ^assignment, after_ms: 3_600_000}
                    }}

    [warning, json] = String.split(timed_output, "\n", parts: 2)
    reply = JSON.decode!(json)
    assert [%{"code" => "missing_wait_reason", "message" => ^warning}] = reply["warnings"]
    timed_id = reply["wakeId"]
    assert Wakes.get(ctx.db, timed_id).assignment_id == assignment

    fact_wake =
      schedule_assignment_wake.(
        [
          "--wait-reason",
          "Waiting for the build",
          "--when-fact",
          "build-finished",
          "--when-scope",
          "build-1",
          "--fallback-after",
          "1h"
        ],
        "fact-conditioned assignment reminder"
      )

    assert fact_wake.condition_kind == "build-finished"
    assert fact_wake.condition_scope == "build-1"
    assert fact_wake.wait_reason == "Waiting for the build"

    {:ok, _} =
      Ledger.enqueue(ctx.db, %{
        session_key: "cli-holder",
        message_id: "manual-turn",
        origin: "agent:fixture",
        prompt: "current turn"
      })

    {:ok, turn} = Ledger.claim_next(ctx.db, "cli-holder", "fixture")

    after_prompt = "D3 manual: continue the named assignment"

    after_wake =
      schedule_assignment_wake.(
        ["--after-turn", "--wait-reason", "Waiting for this turn to end"],
        after_prompt
      )

    after_id = after_wake.wake_id
    assert after_wake.assignment_id == assignment
    assert after_wake.obligation_ref == assignment
    assert after_wake.creator_session_key == "cli-holder"
    assert after_wake.originating_turn_seq == turn.seq
    assert after_wake.wait_mode == "after-turn"
    assert after_wake.wait_reason == "Waiting for this turn to end"
    assert after_wake.prompt == after_prompt

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [after_id])

    predicate = %{
      "conditions" => [%{"fact" => "assignment.state", "op" => "eq", "value" => "closed"}],
      "bindings" => %{"assignmentId" => resolver},
      "resolverRef" => %{"kind" => "assignment", "id" => resolver},
      "necessity" => "The resolver owns the required output.",
      "verificationRef" => %{"kind" => "assignment", "id" => verifier}
    }

    dependency_prompt = "D3 manual: read the resolver disposition before acting"

    dependency =
      schedule_assignment_wake.(
        [
          "--predicate",
          JSON.encode!(predicate),
          "--fallback-after",
          "1h",
          "--wait-reason",
          "Waiting for the resolver disposition"
        ],
        dependency_prompt
      )

    dependency_id = dependency.wake_id
    assert dependency.assignment_id == assignment
    assert dependency.obligation_ref == assignment
    assert dependency.creator_session_key == "cli-holder"
    assert dependency.wait_reason == "Waiting for the resolver disposition"
    assert dependency.originating_turn_seq == turn.seq
    assert dependency.verification_assignment_id == nil
    assert dependency.verification_state == nil
    assert dependency.selected_policy_name == nil
    assert dependency.verification_notice_wake_id == nil
    assert dependency.resolver_id == resolver
    assert dependency.due_at > System.system_time(:millisecond)
    assert dependency.prompt == dependency_prompt

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM supervision_liveness_sidecar WHERE assignmentId=?1 AND controllerOrigin='holder_continuation'",
               [assignment]
             )

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [dependency_id])

    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    Wakes.fire_due(Tightbeam.WakeScheduler)

    assert [
             %{delivery_wake_id: after_delivery_wake_id, batch_state: "delivered"}
           ] = NoticeBatcher.source_refs(ctx.db, after_id)

    assert Wakes.get(ctx.db, after_id).state == "fired"

    assert {:ok, [[after_delivered]]} =
             DB.query(ctx.db, "SELECT prompt FROM turns WHERE wakeId=?1", [after_delivery_wake_id])

    assert after_delivered =~ after_prompt

    assert {:ok, after_turn_carrier_turn} =
             Ledger.claim_next(ctx.db, "cli-holder", "manual-obligation-test")

    assert :ok =
             Ledger.finish(ctx.db, after_turn_carrier_turn.seq, "delivered", nil,
               owner_lease: after_turn_carrier_turn.owner_lease
             )

    {_, 0} =
      System.cmd(ctx.binary, ["revoke-assignment", resolver, "--reason", "Resolver disposition"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    Wakes.fire_due(Tightbeam.WakeScheduler)

    assert [
             %{delivery_wake_id: dependency_delivery_wake_id, batch_state: "delivered"}
           ] = NoticeBatcher.source_refs(ctx.db, dependency_id)

    assert Wakes.get(ctx.db, dependency_id).state == "fired"

    assert {:ok, [[dependency_delivered]]} =
             DB.query(
               ctx.db,
               "SELECT prompt FROM turns WHERE wakeId=?1",
               [dependency_delivery_wake_id]
             )

    assert dependency_delivered =~ dependency_prompt

    Wakes.fire_due(Tightbeam.WakeScheduler)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [
               after_delivery_wake_id
             ])

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE wakeId=?1",
               [dependency_delivery_wake_id]
             )
  end

  test "real CLI states its built version when it connects", ctx do
    {version, 0} = System.cmd(ctx.binary, ["version"])
    version = String.trim(version)

    {listed, 0} = System.cmd(ctx.binary, ["list"], cd: ctx.workdir, stderr_to_stdout: true)

    assert version != ""
    assert listed =~ "cli-holder"
    assert_receive {:cli_call, %{verb: "inspect"}}
  end

  test "list passes through the scoped model catalog partial marker", ctx do
    outside_host = "outside-inspect-scope"
    host_config = %{base_dir: ctx.base_dir, ssh: nil}
    hosts = %{"testhost" => host_config, outside_host => host_config}
    model_ids = ["second-model", "first-model"]

    entries =
      Enum.map(model_ids, fn id ->
        %{
          family: id,
          context: nil,
          display_name: id,
          efforts: [],
          max_input_tokens: nil,
          capabilities: %{},
          provider: :anthropic
        }
      end)

    catalog =
      start_supervised!(
        {Tightbeam.ModelCatalog,
         base_dir: ctx.base_dir,
         hosts: fn -> hosts end,
         now: fn -> 0 end,
         credential_status: fn _ -> {:needs_onboarding, :missing} end}
      )

    complete_cache = %{
      entries: entries,
      derived_at: 0,
      attempted_at: 0,
      reason: nil,
      refreshing: false
    }

    put_cache = fn host, cache ->
      key = {host, "claude"}

      :sys.replace_state(catalog, fn state ->
        state
        |> put_in([:entries, key], cache)
        |> update_in([:versions, key], &((&1 || 0) + 1))
      end)
    end

    put_cache.(outside_host, Map.put(complete_cache, :omitted, 1))
    put_cache.("testhost", complete_cache)

    list = fn ->
      assert {output, 0} = System.cmd(ctx.binary, ["list"], cd: ctx.workdir)
      assert_receive {:cli_call, %{verb: "inspect"}}
      JSON.decode!(output)
    end

    complete = list.()
    refute Map.has_key?(complete, "modelCatalogPartial")
    refute Map.has_key?(complete["models"], outside_host)
    assert Enum.map(complete["models"]["testhost"]["claude"], & &1["model"]) == model_ids

    put_cache.("testhost", Map.put(complete_cache, :omitted, 2))

    :erlang.trace(catalog, true, [:receive])

    partial =
      try do
        list.()
      after
        :erlang.trace(catalog, false, [:receive])
      end

    assert_receive {:trace, ^catalog, :receive, {:"$gen_call", _, :snapshot}}
    refute_received {:trace, ^catalog, :receive, {:"$gen_call", _, _}}

    assert partial ==
             Map.put(complete, "modelCatalogPartial", %{"testhost" => %{"claude" => true}})

    put_cache.("testhost", %{complete_cache | entries: []})

    # With no live entries the list offers the known models instead of nothing.
    known =
      Application.app_dir(:tightbeam, "priv/known-models-v1.json")
      |> File.read!()
      |> JSON.decode!()
      |> get_in(["harnesses", "claude"])
      |> Map.keys()

    unavailable = list.()
    unavailable_ids = Enum.map(unavailable["models"]["testhost"]["claude"], & &1["id"])
    assert unavailable_ids != []
    assert Enum.sort(unavailable_ids) == Enum.sort(known)
    refute Map.has_key?(unavailable, "modelCatalogPartial")
  end

  test "real CLI build is the exact gateway-required version", ctx do
    {version, 0} = System.cmd(ctx.binary, ["version"])
    version = String.trim(version)

    assert version == CliCompatibility.required_version()
  end

  test "real CLI captures and fetches assignment-produced bytes", ctx do
    item =
      ctx.handlers["work-item-create"].(%{
        verb: "work-item-create",
        origin: "user:carla",
        principal: {:user, "carla"},
        params: %{title: "Captured result"}
      })

    assignment =
      ctx.handlers["assign"].(%{
        verb: "assign",
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: ctx.session.session_key,
        target_role: nil,
        role_fallback: false,
        params: %{subject: "Record observed result", work_item_id: item.id}
      })

    bytes = <<0, 1, 255>>
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    {recorded, 0} =
      System.cmd(
        ctx.binary,
        [
          "artifact-record",
          "--kind",
          "report",
          "--title",
          "Observed result",
          "--path",
          "missing-result.bin",
          "--work-item",
          item.id,
          "--produced-by-assignment",
          assignment.id,
          "--content-base64",
          Base.encode64(bytes)
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    recorded = JSON.decode!(recorded)
    assert recorded["contentSha256"] == digest
    assert recorded["producedByAssignmentId"] == assignment.id

    {fetched, 0} =
      System.cmd(ctx.binary, ["artifact-content-fetch", recorded["artifactId"]],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert JSON.decode!(fetched) == %{
             "artifactId" => recorded["artifactId"],
             "contentSha256" => digest,
             "contentSize" => byte_size(bytes),
             "contentBase64" => Base.encode64(bytes)
           }

    assert {:ok, [[payload]]} =
             DB.query(
               ctx.db,
               "SELECT payload FROM events WHERE verb='artifact-content-fetch' ORDER BY id DESC LIMIT 1"
             )

    assert JSON.decode!(payload) == nil
    refute payload =~ Base.encode64(bytes)
  end

  @tag artifact_pin_store: true
  test "real CLI tombstones shared pins and restores them through recapture", ctx do
    bytes = String.duplicate("retired content", 100)
    path = Path.join(ctx.workdir, "tombstone.bin")
    File.write!(path, bytes)

    item =
      ctx.handlers["work-item-create"].(%{
        principal: {:user, "carla"},
        params: %{title: "Tombstone fixture"}
      })

    run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end

    record = [
      "artifact-record",
      "--kind",
      "data",
      "--title",
      "Captured",
      "--path",
      path,
      "--work-item",
      item.id
    ]

    {first, 0} = run.(record)
    {second, 0} = run.(record)
    first = JSON.decode!(first)
    second = JSON.decode!(second)

    {removed, 0} =
      run.(["artifact-content-tombstone", first["contentSha256"], "--reason", "obsolete"])

    assert %{"tombstone" => %{"who" => who, "when" => at, "why" => "obsolete", "size" => size}} =
             JSON.decode!(removed)

    assert who == "session:" <> ctx.session.session_key
    assert is_integer(at)
    assert size == byte_size(bytes)

    for id <- [first["artifactId"], second["artifactId"]] do
      {unavailable, 1} = run.(["artifact-content-fetch", id])
      assert unavailable =~ "artifact_tombstoned"
      assert unavailable =~ "tombstoned: obsolete"
      assert unavailable =~ who
      assert unavailable =~ Integer.to_string(at)
    end

    {again, 0} =
      run.(["artifact-content-tombstone", first["contentSha256"], "--reason", "different"])

    assert JSON.decode!(again) == JSON.decode!(removed)
    {capacity, 0} = run.(["artifact-content-capacity"])
    assert JSON.decode!(capacity)["usedBytes"] < byte_size(bytes)

    {unknown, 1} =
      run.(["artifact-content-tombstone", String.duplicate("f", 64), "--reason", "obsolete"])

    assert unknown =~ "unknown blob SHA-256"
    {_, 0} = run.(record)
    {restored, 0} = run.(["artifact-content-fetch", first["artifactId"]])
    assert Base.decode64!(JSON.decode!(restored)["contentBase64"]) == bytes
    # Organization credentials may use a bound role, which has no tuple principal.
    env = [
      {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
      {"TIGHTBEAM_TOKEN", "tbc_cli_integration"}
    ]

    {org_result, 0} =
      System.cmd(
        ctx.binary,
        [
          "artifact-content-tombstone",
          first["contentSha256"],
          "--reason",
          "organization cleanup",
          "--as",
          "cli-holder"
        ],
        cd: ctx.outside,
        env: env,
        stderr_to_stdout: true
      )

    assert JSON.decode!(org_result)["tombstone"]["who"] == "organization:agent:cli-holder"
    assert JSON.decode!(org_result)["tombstone"]["why"] == "organization cleanup"
  end

  @tag artifact_pin_store: true
  test "real CLI streams large pins, deduplicates, and makes the capacity fallback explicit",
       ctx do
    bytes = :binary.copy(<<0, 255>>, 70_000)
    path = Path.join(ctx.workdir, "artifact.bin")
    File.write!(path, bytes)

    item =
      ctx.handlers["work-item-create"].(%{
        principal: {:user, "carla"},
        params: %{title: "Pinned capture"}
      })

    run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end

    record = [
      "artifact-record",
      "--kind",
      "data",
      "--title",
      "Pinned",
      "--path",
      path,
      "--work-item",
      item.id
    ]

    {pinned, 0} = run.(record)
    pinned = JSON.decode!(pinned)
    assert pinned["custody"] == "pinned"
    assert pinned["contentSha256"] == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    # A second CLI capture must wait behind a busy store past GenServer's
    # default five-second timeout, then reuse the first capture's pin.
    store = ctx.artifact_blob_store
    :ok = :sys.suspend(store)
    duplicate_task = Task.async(fn -> run.(record) end)

    try do
      queued = fn queued, attempts ->
        {:messages, messages} = Process.info(store, :messages)

        if Enum.any?(messages, &match?({:"$gen_call", _, {:begin_upload, _}}, &1)) do
          :ok
        else
          assert attempts > 0, "CLI upload never reached the store"
          Process.sleep(20)
          queued.(queued, attempts - 1)
        end
      end

      queued.(queued, 250)
      assert Task.yield(duplicate_task, 5_500) == nil
    after
      :sys.resume(store)
    end

    {duplicate, 0} = Task.await(duplicate_task, 10_000)
    assert JSON.decode!(duplicate)["contentSha256"] == pinned["contentSha256"]
    {capacity, 0} = run.(["artifact-content-capacity"])
    assert JSON.decode!(capacity)["usedBytes"] == byte_size(bytes)

    assert {:ok, _} =
             Tightbeam.Placement.register_host(ctx.db, "capture-fixture", %{
               base_dir: "/remote/base",
               ssh: "fixture@capture-fixture"
             })

    remote_path = "capture-fixture:/remote/base/file with spaces"
    {remote, 0} = run.(List.replace_at(record, 6, remote_path))
    assert %{"custody" => "pinned", "contentSha256" => digest} = JSON.decode!(remote)
    assert digest == pinned["contentSha256"]
    assert_receive {:remote_artifact_capture, ["ssh" | args]}
    assert "fixture@capture-fixture" in args
    assert List.last(args) =~ "/remote/base/file with spaces"

    File.write!(path, "new version")
    {fetched, 0} = run.(["artifact-content-fetch", pinned["artifactId"]])

    assert %{"custody" => "pinned", "source" => "pinned_copy", "contentBase64" => encoded} =
             JSON.decode!(fetched)

    assert Base.decode64!(encoded) == bytes

    config = %{
      db: ctx.db,
      artifact_blob_root: Path.join(ctx.base_dir, "artifact-blobs"),
      artifact_archive_inline_limit_bytes: byte_size(bytes) - 1
    }

    limited =
      Gateway.handlers(config)["artifact-content-fetch"].(%{
        principal: {:session, ctx.session.session_key},
        rest_principal: %{kind: "session", id: ctx.session.session_key, is_admin: false},
        params: %{artifact_id: pinned["artifactId"]}
      })

    assert limited.verification_status == "match"
    assert limited.content_size == byte_size(bytes)
    assert limited.content_sha256 == pinned["contentSha256"]
    assert limited.content_unavailable_reason =~ "too large to return inline"
    refute Map.has_key?(limited, :content_base64)

    {mismatch, 1} = run.(record ++ ["--sha256", pinned["contentSha256"], "--allow-unpinned"])
    assert mismatch =~ "content_sha256_mismatch"
    {full, 1} = run.(record)
    assert full =~ "artifact_store_full"
    assert full =~ "--allow-unpinned"
    {unpinned, 0} = run.(record ++ ["--allow-unpinned"])
    assert %{"custody" => "unpinned", "warning" => _, "artifactId" => id} = JSON.decode!(unpinned)
    {unavailable, 1} = run.(["artifact-content-fetch", id])
    assert unavailable =~ "unpinned"

    {list, 0} = run.(["artifacts", "--work-item", item.id])
    native_artifacts = JSON.decode!(list)["artifacts"]

    assert Enum.any?(
             native_artifacts,
             &(&1["artifactId"] == id and &1["custody"] == "unpinned")
           )

    list_page = fn query ->
      url = ~c"http://127.0.0.1:#{ctx.port}/api/artifacts?workItemId=#{item.id}&#{query}"
      headers = [{~c"authorization", ~c"Bearer #{ctx.session.cli_token}"}]

      assert {:ok, {{_, 200, _}, _, body}} =
               :httpc.request(:get, {url, headers}, [], body_format: :binary)

      JSON.decode!(body)
    end

    first_page = list_page.("limit=1&tail=false")
    assert first_page["page"]["hasMoreAfter"]
    cursor = URI.encode_www_form(first_page["page"]["newestCursor"])
    last_page = list_page.("limit=500&after=" <> cursor)
    refute last_page["page"]["hasMoreAfter"]

    identity_and_custody = &{&1["artifactId"], &1["custody"]}

    assert Enum.map(first_page["items"] ++ last_page["items"], identity_and_custody) ==
             Enum.map(Enum.reverse(native_artifacts), identity_and_custody)

    {capacity, 0} = run.(["artifact-content-capacity"])

    assert %{"usedBytes" => 140_000, "stagedBytes" => 0, "effectiveLimitBytes" => 140_006} =
             JSON.decode!(capacity)

    legacy =
      Tightbeam.Artifacts.record(ctx.db, %{
        principal: {:session, ctx.session.session_key},
        session_key: ctx.session.session_key,
        params: %{
          kind: "data",
          title: "Legacy capture",
          origin_path: "legacy.bin",
          content_base64: Base.encode64(bytes),
          work_item_id: item.id
        }
      })

    {promoted, 0} = run.(["artifact-content-promote", legacy.artifact_id])
    assert JSON.decode!(promoted)["custody"] == "pinned"

    {directory, 1} = run.(List.replace_at(record, 6, ctx.workdir))
    assert directory =~ "artifact origin is a directory"

    encoded_inline = Base.encode64("inline")
    inline_sha = Base.encode16(:crypto.hash(:sha256, "inline"), case: :lower)

    for origin <- ["https://example.test/report", "tightbeam-transcript:example-session"] do
      {pointer, 0} = run.(List.replace_at(record, 6, origin))

      assert %{"custody" => "external_pointer", "originPath" => ^origin, "artifactId" => id} =
               JSON.decode!(pointer)

      {unavailable, 1} = run.(["artifact-content-fetch", id])
      assert unavailable =~ "external pointer"
      assert unavailable =~ "external_pointer"

      inline =
        List.replace_at(record, 6, origin) ++
          ["--content-base64", encoded_inline, "--sha256", inline_sha]

      {pinned_reference, 0} = run.(inline)

      assert %{"custody" => "pinned", "originPath" => ^origin, "artifactId" => pinned_id} =
               JSON.decode!(pinned_reference)

      {reference_bytes, 0} = run.(["artifact-content-fetch", pinned_id])
      assert %{"contentBase64" => ^encoded_inline} = JSON.decode!(reference_bytes)

      {bad_sha, 1} = run.(List.replace_at(inline, -1, String.duplicate("0", 64)))
      assert bad_sha =~ "content_sha256_mismatch"
    end

    origin = "https://example.test/streamed"
    {version, 0} = run.(["version"])

    metadata =
      %{
        verb: "artifact-record",
        params: %{
          kind: "data",
          title: "Streamed reference",
          originPath: origin,
          contentSha256: inline_sha,
          workItemId: item.id
        }
      }
      |> JSON.encode!()
      |> Base.url_encode64(padding: false)

    assert {:ok, {{_, 200, _}, _, response}} =
             :httpc.request(
               :post,
               {~c"http://127.0.0.1:#{ctx.port}/agent/dispatch",
                [
                  {~c"authorization", ~c"Bearer #{ctx.session.cli_token}"},
                  {~c"x-tightbeam-cli-version", version |> String.trim() |> String.to_charlist()},
                  {~c"x-tightbeam-artifact-record", String.to_charlist(metadata)}
                ], ~c"application/octet-stream", "inline"},
               [],
               body_format: :binary
             )

    assert %{"result" => %{"custody" => "pinned", "originPath" => ^origin}} =
             JSON.decode!(response)

    {empty, 0} = run.(List.replace_at(record, 6, origin) ++ ["--content-base64", ""])
    assert %{"custody" => "pinned", "artifactId" => empty_id} = JSON.decode!(empty)
    {empty_content, 0} = run.(["artifact-content-fetch", empty_id])
    assert %{"contentBase64" => "", "contentSize" => 0} = JSON.decode!(empty_content)

    unreadable = List.replace_at(record, 6, "unknown-fixture:/remote/file")
    {failure, 1} = run.(unreadable ++ ["--allow-unpinned"])
    assert failure =~ "unknown_artifact_host"
  end

  test "real CLI writes and reads declared record metadata", ctx do
    manifest = Path.join([ctx.base_dir, "identity", "kungfu", "example", "manifest.toml"])
    File.mkdir_p!(Path.dirname(manifest))

    File.write!(
      manifest,
      "[[mementos]]\nname = \"receipt\"\nrecords = [\"work_item\"]\nmany = false\n"
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers), revision: "test-identity-revision")

    item =
      ctx.handlers["work-item-create"].(%{
        verb: "work-item-create",
        origin: "user:carla",
        principal: {:user, "carla"},
        params: %{title: "Recorded metadata"}
      })

    record = "work_item:#{item.id}"

    {written, 0} =
      System.cmd(
        ctx.binary,
        ["memento-set", "--record", record, "--name", "example/receipt", "--value", "observed"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert JSON.decode!(written) == %{
             "record" => record,
             "mementos" => %{"example/receipt" => ["observed"]}
           }

    {read, 0} =
      System.cmd(ctx.binary, ["mementos", "--record", record],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert JSON.decode!(read) == JSON.decode!(written)
  end

  test "real CLI carries repeated inline metadata through lifecycle writes", ctx do
    manifest = Path.join([ctx.base_dir, "identity", "kungfu", "example", "manifest.toml"])
    File.mkdir_p!(Path.dirname(manifest))

    File.write!(
      manifest,
      "[[mementos]]\nname = \"receipt\"\nrecords = [\"work_item\", \"assignment\", \"attest\"]\nmany = true\n"
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers), revision: "test-identity-revision")
    run = fn args -> System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true) end

    assert {created, 0} =
             run.([
               "work-item-create",
               "--title",
               "Inline metadata",
               "--as-user",
               "carla",
               "--memento",
               "example/receipt=first",
               "--memento",
               "example/receipt=second"
             ])

    item_id = JSON.decode!(created)["id"]

    assert Tightbeam.Mementos.current(ctx.db, "work_item", item_id, "example/receipt") ==
             ["first", "second"]

    assert {assigned, 0} =
             run.([
               "assign",
               "--subject",
               "Inline assignment",
               "--session",
               ctx.session.session_key,
               "--work-item",
               item_id,
               "--as-user",
               "carla",
               "--memento",
               "example/receipt=assigned"
             ])

    assignment_id = JSON.decode!(assigned)["id"]

    assert Tightbeam.Mementos.current(ctx.db, "assignment", assignment_id, "example/receipt") ==
             ["assigned"]

    assert {dispatched, 0} =
             run.([
               "dispatch",
               "--holder",
               ctx.worker.session_key,
               "--subject",
               "Inline dispatch",
               "--brief",
               "Record the synthetic result.",
               "--memento",
               "example/receipt=dispatched"
             ])

    dispatched_id = JSON.decode!(dispatched)["id"]

    assert Tightbeam.Mementos.current(ctx.db, "assignment", dispatched_id, "example/receipt") ==
             ["dispatched"]

    assert {filed, 0} =
             run.([
               "attest",
               assignment_id,
               "--kind",
               "progress",
               "--note",
               "Observed progress",
               "--memento",
               "example/receipt=filed"
             ])

    attest_id = JSON.decode!(filed)["attest"]["id"]

    assert Tightbeam.Mementos.current(ctx.db, "attest", attest_id, "example/receipt") ==
             ["filed"]
  end

  test "cancel-turn cancels an owned unattributed turn and refuses another user's session", ctx do
    :ok = DB.execute(ctx.db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1)")
    :ok = DB.execute(ctx.db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('other',0,1)")

    make_session = fn session_key, owner_user_id ->
      Org.create(ctx.db, %{
        session_key: session_key,
        display_name: session_key,
        owner_user_id: owner_user_id,
        origin: "user:#{owner_user_id}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })
    end

    caller = make_session.("cancel-owner-main", "owner")
    target = make_session.("cancel-owner-worker", "owner")
    foreign = make_session.("cancel-other-worker", "other")
    owner_root = Path.join(ctx.base_dir, "owner-cli")
    owner_workdir = Path.join(owner_root, "work")
    File.mkdir_p!(owner_workdir)

    File.write!(
      Path.join(owner_root, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{ctx.port}",
        token: caller.cli_token,
        sessionKey: caller.session_key
      })
    )

    cancel_args = fn session_key ->
      ["cancel-turn", "--session", session_key, "--as-user", "owner"]
    end

    {foreign_output, foreign_status} =
      System.cmd(ctx.binary, cancel_args.(foreign.session_key),
        cd: ctx.outside,
        env: [
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
          {"TIGHTBEAM_TOKEN", "tbc_cli_integration"}
        ],
        stderr_to_stdout: true
      )

    assert foreign_status != 0
    assert foreign_output =~ "not_found"
    refute_receive {:cli_call, %{verb: "cancel"}}

    parent = self()

    runner = fn turn ->
      send(parent, {:cancel_target_started, turn.prompt})
      receive do: (:never -> {:ok, %{}})
    end

    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})

    {:ok, _seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: target.session_key,
        message_id: "cancel-unattributed",
        origin: "user:owner",
        prompt: "unattributed turn"
      })

    start_supervised!(
      {Tightbeam.SessionLane,
       session_key: target.session_key,
       db: ctx.db,
       task_sup: Tightbeam.TurnTaskSupervisor,
       runner: runner}
    )

    assert_receive {:cancel_target_started, "unattributed turn"}

    assert {:ok, [[nil, "running"]]} =
             DB.query(
               ctx.db,
               "SELECT assignmentId,status FROM turns WHERE messageId='cancel-unattributed'"
             )

    {canceled_output, 0} =
      System.cmd(ctx.binary, cancel_args.(target.session_key),
        cd: owner_workdir,
        stderr_to_stdout: true
      )

    assert JSON.decode!(canceled_output)["ok"]

    assert_receive {:cli_call,
                    %{
                      verb: "cancel",
                      origin: "agent:cancel-owner-main",
                      principal: {:session, "cancel-owner-main"},
                      session_key: "cancel-owner-worker",
                      params: %{}
                    }}

    assert {:ok, [[nil, "canceled"]]} =
             DB.query(
               ctx.db,
               "SELECT assignmentId,status FROM turns WHERE messageId='cancel-unattributed'"
             )

    {not_running_output, not_running_status} =
      System.cmd(ctx.binary, cancel_args.(target.session_key),
        cd: owner_workdir,
        stderr_to_stdout: true
      )

    assert not_running_status != 0
    assert not_running_output =~ "not_running"
    assert not_running_output =~ "no turn in flight"
  end

  test "real tune CLI uses session identity, typed fields, and structured refusals", ctx do
    {output, 1} =
      System.cmd(
        ctx.binary,
        [
          "tune",
          "--session",
          ctx.worker.session_key,
          "--harness",
          "claude",
          "--model",
          "fable"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert String.starts_with?(output, "{"), output
    assert %{"code" => "same_harness", "ok" => false} = JSON.decode!(output)

    assert_receive {:cli_call,
                    %{
                      verb: "tune",
                      origin: "agent:cli-holder",
                      session_key: "cli-worker",
                      params: %{setting: "set_harness", harness: "claude", model: "fable"}
                    }}

    {_effort, 1} =
      System.cmd(
        ctx.binary,
        ["tune", "--session", ctx.worker.session_key, "--effort", "high"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert_receive {:cli_call,
                    %{
                      verb: "tune",
                      session_key: "cli-worker",
                      params: %{setting: "set_reasoning", reasoningLevel: "high"}
                    }}

    {_fast, 1} =
      System.cmd(
        ctx.binary,
        ["tune", "--session", ctx.worker.session_key, "--fast", "on"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert_receive {:cli_call,
                    %{
                      verb: "tune",
                      session_key: "cli-worker",
                      params: %{setting: "set_fast_mode", fastMode: "on"}
                    }}

    {usage, 1} =
      System.cmd(
        ctx.binary,
        ["tune", "--session", ctx.worker.session_key, "--fast", "on", "--effort", "high"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert usage =~ "--fast is mutually exclusive"
    refute_receive {:cli_call, %{verb: "tune"}}
  end

  test "version refusal is distinguishable from auth and network failures", ctx do
    session_file = Path.join(ctx.base_dir, "work/session/.tightbeam-session")

    File.write!(
      session_file,
      JSON.encode!(%{
        url: "http://127.0.0.1:#{ctx.port}",
        token: "wrong-token",
        sessionKey: ctx.session.session_key
      })
    )

    {auth, 1} = System.cmd(ctx.binary, ["list"], cd: ctx.workdir, stderr_to_stdout: true)
    assert auth =~ "auth_failed"
    refute auth =~ "incompatible_cli"

    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, {_address, unused_port}} = :inet.sockname(listener)
    :ok = :gen_tcp.close(listener)

    File.write!(
      session_file,
      JSON.encode!(%{
        url: "http://127.0.0.1:#{unused_port}",
        token: ctx.session.cli_token,
        sessionKey: ctx.session.session_key
      })
    )

    {network, 1} = System.cmd(ctx.binary, ["list"], cd: ctx.workdir, stderr_to_stdout: true)
    refute network =~ "auth_failed"
    refute network =~ "incompatible_cli"
    assert network =~ "Connection refused" or network =~ "connection refused"
  end

  test "real CLI keeps a gateway reply's status and whole envelope on its machine line", ctx do
    session_file = Path.join(ctx.base_dir, "work/session/.tightbeam-session")
    sentinel = "sk-fixture-SENTINEL-0123456789abcdef"

    replies = [
      {502, "text/html", "<html>bad gateway key=#{sentinel}</html>"},
      {409, "application/json",
       JSON.encode!(%{
         "error" => %{
           "code" => "upstream_refused",
           "message" => "provider said no",
           "requestId" => "req_fixture",
           "diagnostic" => %{"cause" => %{"code" => "rate_limited", "phase" => "turn"}},
           "unknownUpstreamField" => %{"kept" => true}
         }
       })},
      {200, "application/json", ~s({"result":)}
    ]

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, {_address, port}} = :inet.sockname(listener)
    peer = Task.async(fn -> Enum.each(replies, &serve_one(listener, &1)) end)

    File.write!(
      session_file,
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: ctx.session.cli_token,
        sessionKey: ctx.session.session_key
      })
    )

    [html, nested, truncated] =
      Enum.map(replies, fn _reply ->
        {output, status} =
          System.cmd(ctx.binary, ["list"], cd: ctx.workdir, stderr_to_stdout: true)

        assert status != 0, output
        output
      end)

    Task.await(peer)
    :gen_tcp.close(listener)

    # The secret in a non-JSON body never reaches either reading.
    refute html =~ sentinel
    assert html =~ "gateway reply (HTTP 502) is not JSON"
    html_machine = machine_line!(html)
    assert html_machine["ok"] == false
    assert html_machine["httpStatus"] == 502
    assert html_machine["error"]["code"] == "response_undecodable"
    assert html_machine["error"]["body"] =~ "[REDACTED:token]"
    assert html_machine["error"]["body"] =~ "bad gateway"

    # A refusal keeps every field the peer sent, including ones the CLI does not know.
    assert nested =~ "upstream_refused: provider said no (req_fixture)"

    machine = machine_line!(nested)

    assert Map.drop(machine, ["attempt"]) == %{
             "ok" => false,
             "httpStatus" => 409,
             "error" => %{
               "code" => "upstream_refused",
               "message" => "provider said no",
               "requestId" => "req_fixture",
               "diagnostic" => %{"cause" => %{"code" => "rate_limited", "phase" => "turn"}},
               "unknownUpstreamField" => %{"kept" => true}
             }
           }

    assert_attempt_projection!(machine, "cli.list")

    # A cut-off 2xx body is a decode failure, not a success with no result.
    truncated_machine = machine_line!(truncated)
    assert truncated_machine["httpStatus"] == 200
    assert truncated_machine["error"]["code"] == "response_undecodable"
    assert truncated_machine["error"]["body"] == ~s({"result":)
  end

  test "real CLI masks every secret form a failure body carries and keeps the rest", ctx do
    session_file = Path.join(ctx.base_dir, "work/session/.tightbeam-session")

    html =
      "<p>login password=fixtureSENTINEL failed</p>\n" <>
        "<p>upstream https://svc:fixtureSENTINEL@db.test/x</p>\n" <>
        "Authorization: Basic Zml4dHVyZVNFTlRJTkVM\n" <>
        "Cookie: sid=fixtureSENTINEL; theme=dark\n" <>
        "-----BEGIN PRIVATE KEY-----\nfixtureSENTINEL\n-----END PRIVATE KEY-----\n<p>end</p>"

    replies = [
      {502, "text/html", html},
      {401, "application/json",
       JSON.encode!(%{
         "error" => %{
           "code" => "upstream_refused",
           "message" => "rejected password=fixtureSENTINEL",
           "clientSecret" => "fixtureSENTINEL",
           "diagnostic" => %{"headers" => %{"Set-Cookie" => "fixtureSENTINEL", "x-trace" => "t1"}}
         }
       })},
      {403, "application/json",
       JSON.encode!(%{"detail" => "denied", "access_token" => "fixtureSENTINEL"})}
    ]

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, {_address, port}} = :inet.sockname(listener)
    peer = Task.async(fn -> Enum.each(replies, &serve_one(listener, &1)) end)

    File.write!(
      session_file,
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: ctx.session.cli_token,
        sessionKey: ctx.session.session_key
      })
    )

    [undecodable, refusal, bare] =
      Enum.map(replies, fn _reply ->
        {output, status} =
          System.cmd(ctx.binary, ["list"], cd: ctx.workdir, stderr_to_stdout: true)

        assert status != 0, output
        refute output =~ "SENTINEL"
        output
      end)

    Task.await(peer)
    :gen_tcp.close(listener)

    body = machine_line!(undecodable)["error"]["body"]
    assert body =~ "<p>login password=[REDACTED:secret_field] failed</p>"
    assert body =~ "<p>upstream https://[REDACTED:userinfo]@db.test/x</p>"
    assert body =~ "Authorization: Basic [REDACTED:secret_field]\n"
    assert body =~ "Cookie: [REDACTED:secret_field]; theme=dark\n"
    assert body =~ "[REDACTED:private_key]\n<p>end</p>"

    assert refusal =~ "upstream_refused: rejected password=[REDACTED:secret_field]"

    machine = machine_line!(refusal)

    assert Map.drop(machine, ["attempt"]) == %{
             "ok" => false,
             "httpStatus" => 401,
             "error" => %{
               "code" => "upstream_refused",
               "message" => "rejected password=[REDACTED:secret_field]",
               "clientSecret" => "[REDACTED:secret_field]",
               "diagnostic" => %{
                 "headers" => %{"Set-Cookie" => "[REDACTED:secret_field]", "x-trace" => "t1"}
               }
             }
           }

    assert_attempt_projection!(machine, "cli.list")

    bare_machine = machine_line!(bare)

    assert Map.drop(bare_machine, ["attempt"]) == %{
             "ok" => false,
             "httpStatus" => 403,
             "body" => %{"detail" => "denied", "access_token" => "[REDACTED:secret_field]"}
           }

    assert_attempt_projection!(bare_machine, "cli.list")
  end

  test "real CLI prints a gateway handler crash with its secrets masked", ctx do
    raising = fn _call ->
      raise MatchError,
        term: %{creds: %{"password" => "fixtureSENTINEL"}, echo: "password=fixtureSENTINEL"}
    end

    router_opts =
      Router.init(
        db: ctx.db,
        base_dir: ctx.base_dir,
        handlers: Map.put(ctx.handlers, "work-item-create", raising),
        cli_token: "tbc_cli_integration",
        session_status: fn _ -> nil end
      )

    bandit =
      start_supervised!(
        {Bandit, plug: {Router, router_opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false},
        id: :raising_router
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

    File.write!(
      Path.join(ctx.base_dir, "work/session/.tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: ctx.session.cli_token,
        sessionKey: ctx.session.session_key
      })
    )

    {output, status} =
      System.cmd(ctx.binary, ["work-item-create", "--title", "crash", "--as-user", "carla"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert status != 0, output
    refute output =~ "SENTINEL"
    assert output =~ "server_error: no match of right hand side value"

    machine = machine_line!(output)
    assert machine["httpStatus"] == 500
    assert machine["error"]["code"] == "server_error"
    assert machine["error"]["message"] =~ ~s("password" => "[REDACTED:secret_field]")
    assert machine["error"]["message"] =~ "password=[REDACTED:secret_field]"

    assert %{"kind" => "exception", "operation" => "work-item-create"} =
             machine["error"]["diagnostic"]

    {:ok, [[payload]]} =
      DB.query(ctx.db, "SELECT payload FROM events WHERE verb='work-item-create'")

    assert payload =~ "[REDACTED:secret_field]"
    refute payload =~ "SENTINEL"
  end

  test "real CLI preserves a DB failure and failed rollback through the gateway", ctx do
    sentinel = "cli-db-failure-sentinel"
    handler = DBFailureReportingFixture.handler(ctx.db, self(), sentinel)

    router_opts =
      Router.init(
        db: ctx.db,
        base_dir: ctx.base_dir,
        handlers: Map.put(ctx.handlers, "work-item-create", handler),
        cli_token: "tbc_cli_integration",
        session_status: fn _ -> nil end
      )

    bandit =
      start_supervised!(
        {Bandit, plug: {Router, router_opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false},
        id: :db_failure_router
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

    File.write!(
      Path.join(ctx.base_dir, "work/session/.tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: ctx.session.cli_token,
        sessionKey: ctx.session.session_key
      })
    )

    {output, status} =
      System.cmd(
        ctx.binary,
        ["work-item-create", "--title", "db-failure", "--as-user", "carla"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert status != 0, output
    refute output =~ sentinel

    machine = machine_line!(output)
    assert machine["httpStatus"] == 500
    assert machine["error"]["code"] == "server_error"

    assert machine["error"]["message"] ==
             "primary DB failure password=[REDACTED:secret_field]"

    assert %{
             "kind" => "exception",
             "operation" => "db.transaction",
             "origin" => "db_owner",
             "phase" => "callback",
             "exception" => %{"stacktrace" => stacktrace},
             "cleanup" => %{
               "kind" => "cleanup",
               "status" => "unverified",
               "operation" => "db.rollback",
               "phase" => "rollback",
               "resultClass" => "sqlite_error"
             }
           } = machine["error"]["diagnostic"]

    assert Enum.any?(stacktrace, &String.contains?(&1, "db_failure_reporting_fixture.ex"))
    assert_receive {:db_failure_reporting_handler_called, handler_pid} when is_pid(handler_pid)
    refute_receive {:db_failure_reporting_handler_called, _handler_pid}, 0
    assert_receive {:db_failure_reporting_callback_called, db_pid} when is_pid(db_pid)
    refute_receive {:db_failure_reporting_callback_called, _db_pid}, 0
  end

  defp serve_one(listener, {status, content_type, body}) do
    {:ok, socket} = :gen_tcp.accept(listener, 10_000)
    :ok = read_request(socket, "")

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 #{status} Fixture\r\n",
        "content-type: #{content_type}\r\n",
        "content-length: #{byte_size(body)}\r\n",
        "connection: close\r\n\r\n",
        body
      ])

    :gen_tcp.close(socket)
  end

  defp read_request(socket, acc) do
    complete? =
      case String.split(acc, "\r\n\r\n", parts: 2) do
        [head, rest] ->
          case Regex.run(~r/content-length:\s*(\d+)/i, head) do
            [_, length] -> byte_size(rest) >= String.to_integer(length)
            nil -> true
          end

        [_partial] ->
          false
      end

    if complete? do
      :ok
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 10_000)
      read_request(socket, acc <> data)
    end
  end

  defp machine_line!(output) do
    output |> String.trim_trailing() |> String.split("\n") |> List.last() |> JSON.decode!()
  end

  defp assert_attempt_projection!(machine, operation) do
    assert %{
             "requestId" => request_id,
             "operation" => ^operation,
             "listenerGeneration" => nil,
             "diagnostic" => nil,
             "receipt" => "not_applicable"
           } = machine["attempt"]

    assert is_binary(request_id)
    assert String.starts_with?(request_id, "req_")
  end

  test "real CLI discovers a session token, dispatches, and loses access at retire", ctx do
    {listed, 0} = System.cmd(ctx.binary, ["list"], cd: ctx.workdir, stderr_to_stdout: true)
    assert listed =~ "cli-holder"
    assert_receive {:cli_call, %{origin: "agent:cli-holder", principal: {:session, "cli-holder"}}}

    {outside, 1} =
      System.cmd(ctx.binary, ["list"], cd: ctx.outside, stderr_to_stdout: true)

    assert outside =~ "identity required"
    assert outside =~ ".tightbeam-session"
    assert outside =~ ctx.outside

    {woken, 0} =
      System.cmd(
        ctx.binary,
        ["wake", "--session", "cli-holder", "--prompt", "hello", "--after", "1h"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert woken =~ "\"wakeId\": \"w_"

    assert_receive {:cli_call,
                    %{
                      verb: "wake",
                      origin: "agent:cli-holder",
                      principal: {:session, "cli-holder"},
                      params: %{after_ms: 3_600_000}
                    }}

    {_listed_as_owner, 0} =
      System.cmd(ctx.binary, ["list", "--as-user", "carla"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert_receive {:cli_call, %{origin: "agent:cli-holder", principal: {:session, "cli-holder"}}}

    Org.retire(ctx.db, ctx.session.session_key, "user:carla", 1_000)
    {refused, 1} = System.cmd(ctx.binary, ["list"], cd: ctx.workdir, stderr_to_stdout: true)
    assert refused =~ "auth_failed"
  end

  test "session-auth --as-user retains agent attribution for verdicts and revocation",
       ctx do
    Tightbeam.TerminalReactionFixture.load!(ctx.base_dir, Map.keys(ctx.handlers))

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('other', 0, 1)"
      )

    other =
      Org.create(ctx.db, %{
        session_key: "cli-other",
        display_name: "CLI Other",
        owner_user_id: "other",
        origin: "user:other",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(ctx.db, "cli-other", "other", other.session_key)
    other_dir = session_workdir!(ctx, other)

    {assigned, 0} =
      System.cmd(
        ctx.binary,
        ["assign", "--subject", "admin revocation", "--session", "cli-worker"],
        cd: other_dir,
        stderr_to_stdout: true
      )

    assignment_id = JSON.decode!(assigned)["id"]

    assert_receive {:cli_call,
                    %{
                      verb: "assign",
                      principal: {:session, "cli-other"},
                      session_key: "cli-worker"
                    }}

    {verdicted, 0} =
      System.cmd(
        ctx.binary,
        [
          "attest",
          assignment_id,
          "--kind",
          "verdict",
          "--verdict",
          "tests-passed",
          "--as-user",
          "carla"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert verdicted =~ "tests-passed"

    assert_receive {:cli_call,
                    %{
                      verb: "attest",
                      origin: "agent:cli-holder",
                      principal: {:session, "cli-holder"}
                    }}

    assert {:ok, [[nil, "cli-holder"]]} =
             DB.query(
               ctx.db,
               "SELECT byUser, bySession FROM attests WHERE assignmentId = ?1 AND verdictKind = 'tests-passed'",
               [assignment_id]
             )

    {revoked, 0} =
      System.cmd(
        ctx.binary,
        ["revoke-assignment", assignment_id, "--reason", "CLI disposition", "--as-user", "carla"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert revoked =~ "revoked"

    assert {:ok, [["cli-other", "cli-worker", nil, "cli-holder", nil, "cli-holder"]]} =
             DB.query(
               ctx.db,
               "SELECT a.openedBySession,a.holderKey,a.closedByUser,a.closedBySession,r.revokedByUser,r.revokedBySession FROM assignments a JOIN assignment_revocations r ON r.assignmentId=a.id WHERE a.id=?1",
               [assignment_id]
             )

    assert {:ok, [["other", "cli-other"]]} =
             DB.query(
               ctx.db,
               "SELECT ownerUserId,sessionKey FROM wakes WHERE assignmentId=?1 AND obligationRef=?2",
               [assignment_id, "terminal-child-owner-notification:" <> assignment_id]
             )

    assert_receive {:cli_call,
                    %{
                      verb: "revoke-assignment",
                      origin: "agent:cli-holder",
                      principal: {:session, "cli-holder"}
                    }}

    assert {:ok, [["closed", "revoked"]]} =
             DB.query(ctx.db, "SELECT state, outcome FROM assignments WHERE id = ?1", [
               assignment_id
             ])
  end

  test "real CLI round-trips assign, dispatch, and attest through gateway handlers", ctx do
    {assigned, 0} =
      System.cmd(
        ctx.binary,
        [
          "assign",
          "--subject",
          "ship",
          "--session",
          "cli-holder",
          "--effect-kind",
          "coordination",
          "--key",
          "assign-cli"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assignment_id = JSON.decode!(assigned)["id"]
    assert "asg_" <> _ = assignment_id

    assert_receive {:cli_call,
                    %{
                      verb: "assign",
                      session_key: "cli-holder",
                      params: %{
                        subject: "ship",
                        idempotency_key: "assign-cli"
                      }
                    }}

    {dispatched, 0} =
      System.cmd(
        ctx.binary,
        [
          "dispatch",
          "--holder",
          "cli-worker",
          "--subject",
          "investigate",
          "--brief",
          "Investigate the restored CLI path.",
          "--key",
          "dispatch-cli",
          "--parent-assignment",
          assignment_id
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    dispatch_id = JSON.decode!(dispatched)["id"]
    assert "asg_" <> _ = dispatch_id
    assert JSON.decode!(dispatched)["parentAssignmentId"] == assignment_id

    assert_receive {:cli_call,
                    %{
                      verb: "dispatch",
                      session_key: "cli-worker",
                      principal: {:session, "cli-holder"},
                      params: %{
                        subject: "investigate",
                        brief: "Investigate the restored CLI path.",
                        idempotency_key: "dispatch-cli",
                        parent_assignment_id: ^assignment_id
                      }
                    }}

    {attested, 0} =
      System.cmd(ctx.binary, ["attest", assignment_id, "--kind", "completion", "--note", "ready"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert attested =~ "completion"

    assert_receive {:cli_call,
                    %{
                      verb: "attest",
                      params: %{
                        assignment_id: ^assignment_id,
                        kind: "completion",
                        note: "ready"
                      }
                    }}

    {attests, 0} =
      System.cmd(ctx.binary, ["attests", assignment_id],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert attests =~ assignment_id
    assert_receive {:cli_call, %{verb: "attests", params: %{assignment_id: ^assignment_id}}}

    {verdicted, 0} =
      System.cmd(
        ctx.binary,
        ["attest", dispatch_id, "--kind", "verdict", "--verdict", "tests-passed"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert verdicted =~ "tests-passed"

    assert_receive {:cli_call,
                    %{
                      verb: "attest",
                      params: %{
                        assignment_id: ^dispatch_id,
                        kind: "verdict",
                        verdict_kind: "tests-passed"
                      }
                    }}

    {revoked, 0} =
      System.cmd(ctx.binary, ["revoke-assignment", dispatch_id, "--reason", "CLI disposition"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert revoked =~ "revoked"

    assert_receive {:cli_call,
                    %{verb: "revoke-assignment", params: %{assignment_id: ^dispatch_id}}}

    {listed, 0} =
      System.cmd(ctx.binary, ["assignments", "--session", "cli-worker", "--state", "all"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert listed =~ dispatch_id

    assert_receive {:cli_call,
                    %{
                      verb: "assignments",
                      session_key: "cli-worker",
                      params: %{state: "all"}
                    }}
  end

  # verification-papertrail-v1 A7 (macOS half): A1/A2 walked end to end through
  # the real Bandit/Router stack and the real release CLI, against the shipped
  # statutes exactly as relearn delivers them.
  #
  # EVERY hop is the CLI now — work item, coder assignment, the review link, the
  # review verdict, both denials, both wakes, the verification verdict, the
  # report artifact, and the final completion. The two that used to be carved out
  # are both closed: the artifact, because artifact-record refused over the wire
  # for want of a firing messages.id until the carrier ruling made it fail open;
  # and the review link, because `--reviews` reached the handler under a name no
  # handler read until the router learned to alias it (#112).
  test "real CLI walks the verification papertrail end to end (A1/A2)", ctx do
    # A real bundle import, not a fixture copy: under neutral-seed-v1 the org
    # is born empty and the bundle arrives ONLY by an explicit learn — so this
    # walk now exercises that real arrival path, and fails if learn stops
    # delivering rules/.
    assert :initialized = Archetypes.init_identity!(ctx.base_dir)

    assert {:ok, _revision} =
             Tightbeam.Identity.learn!(ctx.base_dir, "agentic-engineering", "operator")

    Archetypes.load!(ctx.base_dir)

    for file <- ["engineering.toml", "verification.toml"] do
      assert File.exists?(
               Path.join([
                 ctx.base_dir,
                 "identity",
                 "kungfu",
                 "agentic-engineering",
                 "rules",
                 file
               ])
             ),
             "learn did not deliver the receipt-owned rule #{file} into the org's identity tree"
    end

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    start_supervised!(
      {Wakes,
       db: ctx.db,
       delivery_opts: [lane_manager: Tightbeam.LaneManager],
       deliver: fn _wake -> flunk("normal papertrail used the legacy delivery callback") end,
       tick_ms: 60_000,
       name: Tightbeam.WakeScheduler}
    )

    coder =
      Org.create(ctx.db, %{
        session_key: "cli-coder",
        display_name: "CLI Coder",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    reviewer =
      Org.create(ctx.db, %{
        session_key: "cli-reviewer",
        display_name: "CLI Reviewer",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.reviewer-code",
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("test")
      })

    product_owner =
      Org.create(ctx.db, %{
        session_key: "cli-product-owner",
        display_name: "CLI Product Owner",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.product-owner",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    product_owner_dir = session_workdir!(ctx, product_owner)

    Roles.create!(ctx.db, "cli-coder", "carla", coder.session_key)
    Roles.create!(ctx.db, "cli-reviewer", "carla", reviewer.session_key)
    coder_dir = session_workdir!(ctx, coder)
    reviewer_dir = session_workdir!(ctx, reviewer)

    {created, 0} =
      System.cmd(
        ctx.binary,
        ["work-item-create", "--title", "papertrail e2e", "--as-user", "carla"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    item_id = JSON.decode!(created)["id"]

    Roles.create!(ctx.db, "product-owner:papertrail", "carla", product_owner.session_key)

    assert {association_output, 0} =
             System.cmd(
               ctx.binary,
               [
                 "session-po-set",
                 "--session",
                 ctx.session.session_key,
                 "--po-role",
                 "product-owner:papertrail",
                 "--key",
                 "papertrail-association",
                 "--as-user",
                 "carla"
               ],
               cd: ctx.workdir,
               stderr_to_stdout: true
             )

    assert {_owner_output, 0} =
             System.cmd(
               ctx.binary,
               [
                 "work-item-update",
                 item_id,
                 "--delivery-owner",
                 ctx.session.session_key,
                 "--as-user",
                 "carla"
               ],
               cd: ctx.workdir,
               stderr_to_stdout: true
             )

    assert :ok = Wakes.fire_due(Tightbeam.WakeScheduler)
    association_source_id = JSON.decode!(association_output)["association"]["noticeWakeId"]

    association_delivery =
      assert_cli_source_delivery!(ctx.db, association_source_id, "cli-holder")

    association_wake = association_delivery.source
    assert association_wake.prompt =~ "Your addressed PO is `product-owner:papertrail`"
    finish_cli_delivery!(ctx.db, "cli-holder", association_delivery.seq)

    {topology, 0} =
      System.cmd(
        ctx.binary,
        [
          "assign",
          "--subject",
          "decide the papertrail topology",
          "--session",
          product_owner.session_key,
          "--effect-kind",
          "coordination",
          "--work-item",
          item_id,
          "--as",
          "cli-holder"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    topology_id = JSON.decode!(topology)["id"]

    assert {_verdict, 0} =
             System.cmd(
               ctx.binary,
               [
                 "attest",
                 topology_id,
                 "--kind",
                 "verdict",
                 "--verdict",
                 "topology-decided"
               ],
               cd: product_owner_dir,
               stderr_to_stdout: true
             )

    # The verdict remains durable, but R01 keeps unlinked ordinary verdicts quiet.
    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM attests WHERE assignmentId=?1 AND verdictKind='topology-decided'",
               [topology_id]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT wakeId FROM wakes WHERE assignmentId=?1 AND sessionKey='cli-holder' AND prompt LIKE 'Attest %'",
               [topology_id]
             )

    # The posture gate refuses a coder card on an unpostured work item, so the
    # slice is ruled first, through the same real CLI.
    {_postured, 0} =
      System.cmd(
        ctx.binary,
        [
          "attest",
          topology_id,
          "--kind",
          "verdict",
          "--verdict",
          "posture-light",
          "--note",
          "e2e: the input is the spec",
          "--as-user",
          "carla"
        ],
        cd: ctx.outside,
        env: [
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
          {"TIGHTBEAM_TOKEN", "tbc_cli_integration"}
        ],
        stderr_to_stdout: true
      )

    # The posture verdict is durable and satisfies the gate, but remains quiet
    # because it is an unlinked ordinary verdict under R01.
    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM attests WHERE assignmentId=?1 AND verdictKind='posture-light'",
               [topology_id]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT wakeId FROM wakes WHERE assignmentId=?1 AND sessionKey='cli-holder' AND prompt LIKE 'Attest %'",
               [topology_id]
             )

    {assigned, 0} =
      System.cmd(
        ctx.binary,
        [
          "assign",
          "--subject",
          "implement the feature",
          "--session",
          "cli-coder",
          "--effect-kind",
          "code",
          "--work-item",
          item_id,
          "--as",
          "cli-holder"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    work_id = JSON.decode!(assigned)["id"]

    repo = Path.expand("..", __DIR__)
    {commit, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: repo)

    commit_refs =
      JSON.encode!([
        %{
          "repo" => "#{Tightbeam.Placement.local_host_name()}:#{repo}",
          "commit" => String.trim(commit)
        }
      ])

    {_receipt, 0} =
      System.cmd(
        ctx.binary,
        [
          "attest",
          work_id,
          "--kind",
          "verdict",
          "--verdict",
          "tests-passed",
          "--note",
          "#{Tightbeam.Placement.local_host_name()}:#{repo} #{String.trim(commit)}; " <>
            "mise exec -- mix test test/cli_integration_test.exs; passed"
        ],
        cd: coder_dir,
        stderr_to_stdout: true
      )

    # The review link, through the real CLI. This was the last hop that was not:
    # `--reviews` reached the handler as the wire word `reviews`, which no
    # handler reads, so a CLI-created review link was silently dropped (#112).
    # The router aliases it to `:reviews_assignment_id` now, so the bypass that
    # stood in for it is gone.
    {reviewed, 0} =
      System.cmd(
        ctx.binary,
        [
          "assign",
          "--subject",
          "review of the feature",
          "--session",
          "cli-reviewer",
          "--work-item",
          item_id,
          "--reviews",
          work_id,
          "--as-user",
          "carla"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    # The link is what the CLI is on trial for here: an assignment that came back
    # without it would still parse, and would still be a silently dropped edge.
    assert_receive {:cli_call, %{verb: "assign", params: %{reviews_assignment_id: ^work_id}}}

    review_id = JSON.decode!(reviewed)["id"]

    {_verdict, 0} =
      System.cmd(
        ctx.binary,
        [
          "attest",
          review_id,
          "--kind",
          "verdict",
          "--verdict",
          "reviewed-clean",
          "--commit-refs",
          commit_refs
        ],
        cd: reviewer_dir,
        stderr_to_stdout: true
      )

    assert Assignments.qualifying_review_verdict_kinds(
             ctx.db,
             work_id,
             "cli-coder",
             JSON.decode!(commit_refs)
           ) == ["reviewed-clean"]

    completion_args = [
      "attest",
      work_id,
      "--kind",
      "completion",
      "--commit-refs",
      commit_refs
    ]

    # A1 first denial: the completion is refused and the wake names the
    # missing verification verdict. The ordinary tests-passed receipt is
    # durable but does not create an R01 opener notice.
    {denied, denied_status} =
      System.cmd(ctx.binary, completion_args,
        cd: coder_dir,
        stderr_to_stdout: true
      )

    assert denied_status != 0
    assert denied =~ "completion-requires-verification"

    assert %{status: "live", producer_key: verification_source_id} =
             RailRemedy.episode(
               ctx.db,
               "agentic-engineering.completion-requires-verification",
               work_id
             )

    verification_delivery =
      assert_cli_source_delivery!(ctx.db, verification_source_id, "cli-coder")

    verification_wake = verification_delivery.source
    assert verification_wake.prompt =~ "no verification verdict is filed"
    assert verification_wake.prompt =~ work_id

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM attests WHERE assignmentId=?1 AND verdictKind='tests-passed'",
               [work_id]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT wakeId FROM wakes WHERE assignmentId=?1 AND sessionKey='cli-holder' AND prompt LIKE 'Attest %'",
               [work_id]
             )

    {_verified, 0} =
      System.cmd(
        ctx.binary,
        [
          "attest",
          work_id,
          "--kind",
          "verdict",
          "--verdict",
          "verified",
          "--commit-refs",
          commit_refs
        ],
        cd: coder_dir,
        stderr_to_stdout: true
      )

    finish_cli_delivery!(ctx.db, "cli-coder", verification_delivery.seq)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM attests WHERE assignmentId=?1 AND verdictKind='verified'",
               [work_id]
             )

    # A1 second denial: the artifact statute prods next, naming its own record.
    {denied_again, denied_again_status} =
      System.cmd(ctx.binary, completion_args,
        cd: coder_dir,
        stderr_to_stdout: true
      )

    assert denied_again_status != 0
    assert denied_again =~ "completion-requires-results-artifact"

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT wakeId FROM wakes WHERE assignmentId=?1 AND sessionKey='cli-holder' AND prompt LIKE 'Attest %'",
               [work_id]
             )

    assert %{status: "live", producer_key: artifact_source_id} =
             RailRemedy.episode(
               ctx.db,
               "agentic-engineering.completion-requires-results-artifact",
               work_id
             )

    artifact_delivery = assert_cli_source_delivery!(ctx.db, artifact_source_id, "cli-coder")
    artifact_wake = artifact_delivery.source
    assert artifact_wake.prompt =~ "no artifact is recorded on its work item"
    finish_cli_delivery!(ctx.db, "cli-coder", artifact_delivery.seq)

    # The report artifact, through the REAL CLI. This hop used to call the
    # handler directly with a `recorded_message_id` no wire client can send,
    # because over the wire the verb refused unconditionally — so the suite drove
    # a path that did not exist and the live defect stayed invisible to it.
    #
    # The whole chain runs here: the substrate-reserved PreToolUse hook fires
    # against a real tool-call payload, execs the real CLI, which posts to the
    # real gateway, which captures the turn that is running right now.
    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: "cli-coder",
        role: "user",
        content: "write up the verification results"
      })

    {:ok, observation_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "cli-coder",
        message_id: message.id,
        origin: "user:carla",
        prompt: "write up the verification results"
      })

    assert {:ok, %{seq: ^observation_seq, message_id: observation_message_id}} =
             Ledger.claim_next(ctx.db, "cli-coder", "cli-integration")

    assert observation_message_id == message.id

    assert fire_observation_hook(
             ctx,
             coder_dir,
             "tightbeam artifact-record --kind report --title 'verification results'"
           ) == 0

    {recorded, 0} =
      System.cmd(
        ctx.binary,
        [
          "artifact-record",
          "--kind",
          "report",
          "--title",
          "verification results",
          "--path",
          "results.txt",
          "--work-item",
          item_id
        ],
        cd: coder_dir,
        stderr_to_stdout: true
      )

    recorded = JSON.decode!(recorded)
    assert recorded["recordedMessageId"] == message.id
    assert recorded["recordedTurnEvidence"] == "tool-call-observed"

    # A2: the papertrail stands — the completion passes and the episodes close.
    {completed, 0} =
      System.cmd(ctx.binary, completion_args,
        cd: coder_dir,
        stderr_to_stdout: true
      )

    assert completed =~ "closed"

    assert {:ok, [["closed", "completed"]]} =
             DB.query(ctx.db, "SELECT state, outcome FROM assignments WHERE id = ?1", [work_id])

    assert %{status: "closed"} =
             RailRemedy.episode(
               ctx.db,
               "agentic-engineering.completion-requires-verification",
               work_id
             )

    assert %{status: "closed"} =
             RailRemedy.episode(
               ctx.db,
               "agentic-engineering.completion-requires-results-artifact",
               work_id
             )

    # An absent work item is refused by name over the real wire, never as the
    # insert's foreign-key MatchError.
    {refused, status} =
      System.cmd(
        ctx.binary,
        [
          "artifact-record",
          "--kind",
          "report",
          "--title",
          "stray",
          "--path",
          "results.txt",
          "--work-item",
          "wi_absent"
        ],
        cd: coder_dir,
        stderr_to_stdout: true
      )

    assert status != 0
    assert refused =~ "unknown_work_item"
    assert refused =~ "unknown work item: wi_absent"
    refute refused =~ "no match of right hand side"
    refute refused =~ "FOREIGN KEY"

    # The machine line carries the real gateway's status and envelope.
    assert %{
             "ok" => false,
             "httpStatus" => 404,
             "error" => %{
               "code" => "unknown_work_item",
               "message" => "unknown work item: wi_absent"
             }
           } = machine_line!(refused)
  end

  # Substrate evidence checks report missing facts without refusing completion;
  # accepting the write creates no remedy episode or wake.
  test "real CLI records missing code completion evidence as FYIs on a rule-free org", ctx do
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    coder =
      Org.create(ctx.db, %{
        session_key: "cli-neutral-coder",
        display_name: "Neutral Coder",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(ctx.db, coder.session_key, "carla", coder.session_key)
    coder_dir = session_workdir!(ctx, coder)

    {created, 0} =
      System.cmd(
        ctx.binary,
        ["work-item-create", "--title", "neutral e2e", "--as-user", "carla"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    item_id = JSON.decode!(created)["id"]

    {assigned, 0} =
      System.cmd(
        ctx.binary,
        [
          "assign",
          "--subject",
          "neutral bare completion",
          "--session",
          coder.session_key,
          "--work-item",
          item_id,
          "--as-user",
          "carla"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    work_id = JSON.decode!(assigned)["id"]

    {accepted, accepted_status} =
      System.cmd(ctx.binary, ["attest", work_id, "--kind", "completion"],
        cd: coder_dir,
        stderr_to_stdout: true
      )

    assert accepted_status == 0
    result = JSON.decode!(accepted)

    expected = [
      "FYI: this code assignment has no verified verdict from its holder; decide for yourself whether that is acceptable",
      "FYI: this code assignment has no review conclusion; decide for yourself whether that is acceptable"
    ]

    assert result["fyi"] == expected
    assert result["attest"]["fyi"] == expected

    assert {:ok, [["closed", closing_attest_id]]} =
             DB.query(ctx.db, "SELECT state,closingAttestId FROM assignments WHERE id=?1", [
               work_id
             ])

    assert closing_attest_id == result["attest"]["id"]

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM attests WHERE assignmentId=?1 AND kind='completion'",
               [work_id]
             )

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM rail_remedy_episodes", [])

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM wakes WHERE origin LIKE 'remedy:%'",
               []
             )
  end

  # The other half of the hook contract, and the reason the papertrail test's
  # `tool-call-observed` means anything: without the hook the same record lands
  # `session-concurrent`, so the grep really is what separates the two classes.
  # It also pins the cost claim — a Bash call that is not an artifact-record must
  # exit before it ever reaches the gateway.
  test "the observation hook exits on every command that is not an artifact-record", ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO work_items (id, title, ownerUserId, createdByUser, createdAt) VALUES ('wi_hookgate', 'hook gate', 'carla', 'carla', 1)"
      )

    coder_dir = session_workdir!(ctx, ctx.session)

    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: ctx.session.session_key,
        role: "user",
        content: "build it"
      })

    {:ok, _seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: ctx.session.session_key,
        message_id: message.id,
        origin: "user:carla",
        prompt: "build it"
      })

    {:ok, _turn} = Ledger.claim_next(ctx.db, ctx.session.session_key, "cli-integration")

    assert fire_observation_hook(ctx, coder_dir, "ls -la && make build") == 0

    {recorded, 0} =
      System.cmd(
        ctx.binary,
        [
          "artifact-record",
          "--kind",
          "report",
          "--title",
          "wrapped in a script",
          "--path",
          "out.txt",
          "--work-item",
          "wi_hookgate"
        ],
        cd: coder_dir,
        stderr_to_stdout: true
      )

    recorded = JSON.decode!(recorded)
    assert recorded["recordedMessageId"] == message.id
    assert recorded["recordedTurnEvidence"] == "session-concurrent"
  end

  defp assert_cli_source_delivery!(db, source_id, expected_target) do
    # A CLI reply confirms the write; the event-driven delivery pass follows it.
    assert :ok = Wakes.fire_due(Tightbeam.WakeScheduler)
    source = Wakes.get(db, source_id)
    assert source.state == "fired"
    assert source.session_key == expected_target

    assert [%{delivery_wake_id: carrier_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, source_id)

    refute carrier_id == source_id
    assert Wakes.get(db, carrier_id).state == "fired"

    assert {:ok, [[seq, "queued", ^expected_target, content]]} =
             DB.query(
               db,
               "SELECT t.seq,t.status,t.sessionKey,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert content =~ source_id
    assert content =~ source.prompt

    assert {:ok, [[payload]]} =
             DB.query(
               db,
               "SELECT payload FROM notice_batch_members WHERE sourceWakeId=?1 AND state='included'",
               [source_id]
             )

    assert payload == source.prompt
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [source_id])
    assert {:ok, before_turns} = DB.query(db, "SELECT * FROM turns WHERE wakeId=?1", [carrier_id])

    assert {:ok, before_messages} =
             DB.query(
               db,
               "SELECT * FROM messages WHERE id IN (SELECT messageId FROM turns WHERE wakeId=?1)",
               [carrier_id]
             )

    assert :ok = Wakes.fire_due(Tightbeam.WakeScheduler)

    assert {:ok, ^before_turns} =
             DB.query(db, "SELECT * FROM turns WHERE wakeId=?1", [carrier_id])

    assert {:ok, ^before_messages} =
             DB.query(
               db,
               "SELECT * FROM messages WHERE id IN (SELECT messageId FROM turns WHERE wakeId=?1)",
               [carrier_id]
             )

    assert Wakes.get(db, source_id).prompt == source.prompt
    %{source: source, carrier_id: carrier_id, seq: seq}
  end

  defp finish_cli_delivery!(db, target, expected_seq) do
    assert {:ok, %{seq: ^expected_seq, owner_lease: lease}} =
             Ledger.claim_next(db, target, "cli-papertrail-readiness")

    assert :ok = Ledger.finish(db, expected_seq, "delivered", nil, owner_lease: lease)
  end

  # Runs the compiled hook EXACTLY as a harness runs it: the command string
  # `Rails.observation_entry/0` projects into settings.json / hooks.json, with a
  # real PreToolUse payload on stdin and the CLI reachable on PATH the way
  # placement puts it there. Nothing about the hook's shape is restated here — a
  # change to the grep or to the verb it execs has to survive this.
  defp fire_observation_hook(ctx, cwd, command_text) do
    %{"hooks" => [%{"command" => hook_command}]} = Rails.observation_entry()

    payload =
      JSON.encode!(%{
        "tool_name" => "Bash",
        "tool_input" => %{"command" => command_text}
      })

    payload_path = Path.join(cwd, "pre-tool-use.json")
    File.write!(payload_path, payload)

    {_output, status} =
      System.cmd("sh", ["-c", "cat #{payload_path} | #{hook_command}"],
        cd: cwd,
        stderr_to_stdout: true,
        env: [{"PATH", Path.dirname(ctx.binary) <> ":" <> System.get_env("PATH")}]
      )

    status
  end

  defp open_request?(db, id) do
    {:ok, rows} =
      DB.query(db, "SELECT 1 FROM decision_requests WHERE id = ?1 AND status = 'open'", [id])

    rows == [[1]]
  end

  defp session_workdir!(ctx, session) do
    dir = Path.join([ctx.base_dir, "work", session.session_key])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{ctx.port}",
        token: session.cli_token,
        sessionKey: session.session_key
      })
    )

    dir
  end

  # Regression, found by smoke group 12. `Dispatch.dispatch/3` declares three
  # returns and the router's dispatch_response served two, so an escalating verb
  # reached `case` with no clause: CaseClauseError, an empty body from Bandit,
  # and the CLI dying on EOF. The EFFECT had already applied — the
  # decision-request opens and the handler does not run — so a test asserting on
  # the DB stayed green while every real caller of an escalating verb hard-failed.
  # That is why this one runs the REAL binary and asserts on what it PRINTS.
  test "real CLI renders an escalated verb as decision_pending instead of dying on EOF", ctx do
    {cli_version, 0} = System.cmd(ctx.binary, ["version"])
    cli_version = String.trim(cli_version)

    File.mkdir_p!(Path.join([ctx.base_dir, "identity", "rules"]))

    File.write!(
      Path.join([ctx.base_dir, "identity", "rules", "escalate.toml"]),
      """
      [[rule]]
      name = "assignments-need-a-ruling"
      verb = "assignments"
      archetypes = ["*"]
      text = "listing assignments is an owner decision in this fixture org"
      effect = "escalate"
      deny_when = [{ fact = "caller.origin_class", op = "eq", value = "agent" }]
      """
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    # THE WIRE CONTRACT ITSELF, off the real Bandit socket. Asserting only on what
    # the CLI printed would leave the router free to drift to a 200, or to a
    # 400 error envelope carrying the same three fields, with every test still
    # green — the rendered text is identical either way, and both drifts change
    # what a non-CLI client sees. So the status and the WHOLE envelope are pinned
    # here, exactly, rather than by substring.
    {:ok, {{_version, http_status, _reason}, _headers, raw_body}} =
      :httpc.request(
        :post,
        {~c"http://127.0.0.1:#{ctx.port}/agent/dispatch",
         [
           {~c"authorization", ~c"Bearer #{ctx.session.cli_token}"},
           {~c"x-tightbeam-cli-version", String.to_charlist(cli_version)}
         ], ~c"application/json",
         JSON.encode!(%{
           "verb" => "assignments",
           "params" => %{"sessionKey" => "cli-holder"}
         })},
        [],
        []
      )

    assert http_status == 202
    envelope = raw_body |> to_string() |> JSON.decode!()

    # Exactly one top-level key: not a result, not an error, no companions.
    assert Map.keys(envelope) == ["decisionPending"]
    pending = envelope["decisionPending"]
    assert Enum.sort(Map.keys(pending)) == ["code", "decisionRequestId", "message"]
    assert pending["code"] == "decision_pending"

    {output, status} =
      System.cmd(ctx.binary, ["assignments", "--session", "cli-holder"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    # It does NOT crash, and it says what happened in words the agent can act on.
    assert status != 0
    assert output =~ "decision_pending"
    assert output =~ "needs an owner decision"
    refute output =~ "EOF"
    refute output =~ "CaseClauseError"

    # The id each caller was told is a row that is actually open — without that,
    # the message is unactionable prose. Checked per caller rather than against a
    # single row: dedup keys on (raiserId, statuteName, actionKey), and these two
    # callers send different params, so two open requests here is correct and
    # asserting one would be asserting a coincidence.
    assert [request_id] = Regex.run(~r/dr_[0-9a-f-]+/, output)
    assert open_request?(ctx.db, request_id)
    assert open_request?(ctx.db, pending["decisionRequestId"])

    # THE EFFECT-APPLIES PROPERTY, which the fix must leave exactly alone: the
    # request opened and the handler never ran. Only the response changed.
    refute_receive {:cli_call, %{verb: "assignments"}}
  end

  test "real CLI retired verbs are unknown commands", ctx do
    for verb <- ["run-tests", "run-smoke", "cancel-producer-job", "effort-rule"] do
      {output, status} =
        System.cmd(ctx.binary, [verb, "asg_1"],
          cd: ctx.workdir,
          stderr_to_stdout: true
        )

      assert status != 0
      assert output =~ "unknown command"
    end
  end

  test "packaged decision catch-up prints unwrapped pages and round-trips nextCursor", ctx do
    file = fn key, at ->
      assert {:ok, request} =
               DB.transaction(ctx.db, fn txn ->
                 Escalation.file_coordinator_hold_in_txn(
                   txn,
                   "carla",
                   key,
                   "Retain the hold?",
                   ["Keep", "Release"],
                   at
                 )
               end)

      request.id
    end

    first = file.("first", 100)
    last = file.("next", 200)
    args = ["decision-requests-catchup", "--as-user", "carla", "--limit", "1"]

    run = fn extra ->
      System.cmd(ctx.binary, args ++ extra,
        cd: ctx.outside,
        env: [
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
          {"TIGHTBEAM_TOKEN", "tbc_cli_integration"}
        ]
      )
    end

    assert {bytes, 0} = run.([])

    assert %{
             "decisionRequests" => [%{"id" => ^first, "sourceVersion" => 1}],
             "nextCursor" => %{"raisedAt" => 100, "requestId" => ^first} = cursor
           } = JSON.decode!(bytes)

    assert {bytes, 0} = run.(["--cursor", JSON.encode!(cursor)])
    assert %{"decisionRequests" => [%{"id" => ^last}], "nextCursor" => nil} = JSON.decode!(bytes)
  end

  test "an allowlisted relay program passes on an exact coordinator-hold choice through the real CLI",
       ctx do
    for key <- [:decision_request_relay_enabled, :decision_relay_processes] do
      previous = Application.fetch_env(:tightbeam, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, key, value)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)

      Application.delete_env(:tightbeam, key)
    end

    hold = fn key ->
      assert {:ok, request} =
               DB.transaction(ctx.db, fn txn ->
                 Escalation.file_coordinator_hold_in_txn(
                   txn,
                   "carla",
                   key,
                   "Retain the hold?",
                   ["Wait", "Capacity is restored, retry now"],
                   100
                 )
               end)

      request.id
    end

    cli = fn args ->
      System.cmd(ctx.binary, args,
        cd: ctx.outside,
        stderr_to_stdout: true,
        env: [
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
          {"TIGHTBEAM_TOKEN", "tbc_cli_integration"}
        ]
      )
    end

    relay_rule = fn id, process, choice ->
      cli.([
        "operator-rule",
        id,
        "--decision",
        choice,
        "--as-process",
        process,
        "--harklight-message",
        "item_relay_1",
        "--harklight-revision",
        "3",
        "--harklight-answered-at",
        "2026-12-09T04:00:00Z"
      ])
    end

    read = fn id ->
      {bytes, 0} = cli.(["decision-request", "--request", id, "--as-user", "carla"])
      JSON.decode!(bytes)["decisionRequest"]
    end

    refused! = fn {output, status}, code ->
      assert status != 0
      assert %{"ok" => false, "error" => %{"code" => ^code}} = machine_line!(output)
    end

    id = hold.("relay")

    # Empty by default: the bundled program is refused until the relay is enabled.
    refused!.(relay_rule.(id, "decision-request-relay", "Wait"), "not_owner")
    assert %{"status" => "open"} = read.(id)

    Application.put_env(:tightbeam, :decision_request_relay_enabled, true)

    # Enabling the bundled relay allows only the bundled program.
    refused!.(relay_rule.(id, "other-relay", "Wait"), "not_owner")

    # Only an exact choice label is recorded; typed text is not interpreted.
    for choice <- ["wait", " Wait", "Wait please"] do
      refused!.(relay_rule.(id, "decision-request-relay", choice), "invalid_decision")
    end

    refused!.(
      cli.([
        "operator-rule",
        id,
        "--response",
        "Wait",
        "--as-process",
        "decision-request-relay",
        "--harklight-message",
        "item_relay_1",
        "--harklight-revision",
        "3",
        "--harklight-answered-at",
        "2026-12-09T04:00:00Z"
      ]),
      "invalid_decision"
    )

    assert %{"status" => "open"} = open_hold = read.(id)
    assert open_hold["decision"] == nil

    # Only the coordinator-hold kind: an ordinary operator request is refused.
    ordinary =
      Escalation.operator_ask(ctx.db, %{
        origin: "agent:cli-holder",
        principal: {:session, ctx.session.session_key},
        params:
          Tightbeam.TestSupport.OperatorAskFixture.link(ctx.db, ctx.session.session_key, %{
            question: "ship it?",
            options: [%{label: "ship"}, %{label: "hold"}]
          })
      })

    refused!.(relay_rule.(ordinary.id, "decision-request-relay", "ship"), "invalid")
    assert %{"status" => "open"} = read.(ordinary.id)

    assert {_output, 0} = relay_rule.(id, "decision-request-relay", "Wait")

    expected_rationale =
      "Passed on by the program decision-request-relay, with no agent, from a Harklight answer. " <>
        "Harklight recorded the exact choice \"Wait\" from the owner, on message item_relay_1 " <>
        "revision 3, at 2026-12-09T04:00:00Z. The relay did not interpret typed text."

    assert %{
             "status" => "ruled",
             "decision" => "Wait",
             "rationale" => ^expected_rationale,
             "rulingAttribution" => %{
               "onBehalfOf" => "user:carla",
               "performer" => %{
                 "principal" => %{"state" => "known", "value" => "process:decision-request-relay"},
                 "session" => %{"state" => "none"}
               }
             }
           } = read.(id)

    # Any other program needs explicit allowlisting.
    other = hold.("explicit")
    refused!.(relay_rule.(other, "other-relay", "Wait"), "not_owner")
    Application.put_env(:tightbeam, :decision_relay_processes, "other-relay")
    assert {_output, 0} = relay_rule.(other, "other-relay", "Wait")

    assert %{
             "status" => "ruled",
             "decision" => "Wait",
             "rulingAttribution" => %{
               "performer" => %{"principal" => %{"value" => "process:other-relay"}}
             }
           } = read.(other)
  end

  test "real gateway dispatch preserves ruled list and exact response equality",
       ctx do
    request =
      Escalation.operator_ask(ctx.db, %{
        origin: "agent:cli-holder",
        principal: {:session, ctx.session.session_key},
        params:
          Tightbeam.TestSupport.OperatorAskFixture.link(ctx.db, ctx.session.session_key, %{
            question: "ship terminal parity?",
            options: [%{label: "ship"}, %{label: "hold"}]
          })
      })

    ruled =
      Escalation.operator_rule(ctx.db, %{
        origin: "user:carla",
        principal: {:user, "carla"},
        transport_session_key: ctx.session.session_key,
        params: %{request: request.id, decision: "ship"}
      })

    {detail_bytes, 0} =
      System.cmd(ctx.binary, ["decision-request", "--request", request.id],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    {list_bytes, 0} =
      System.cmd(ctx.binary, ["decision-requests", "--status", "ruled"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    detail = JSON.decode!(detail_bytes)["decisionRequest"]

    listed =
      JSON.decode!(list_bytes)["decisionRequests"]
      |> Enum.find(&(&1["id"] == request.id))

    parity_fields = ~w(
      id kind status question options raiserId raiserSessionKey ownerUserId
      assignmentId raisedAt deadlineAt decision rationale ruledBy
      ruledViaSessionKey ruledAt rulingFactId consumedAt rulingAttribution
    )

    assert Map.take(listed, parity_fields) == Map.take(detail, parity_fields)
    assert detail["rulingFactId"] == ruled.ruling_fact_id

    assert detail["rulingAttribution"] == %{
             "onBehalfOf" => "user:carla",
             "performer" => %{
               "principal" => %{"state" => "known", "value" => "user:carla"},
               "session" => %{"state" => "known", "key" => "cli-holder"}
             }
           }

    assert_receive {:cli_call, %{verb: "decision-request", params: %{request: request_id}}}

    assert request_id == request.id
    assert_receive {:cli_call, %{verb: "decision-requests", params: %{status: "ruled"}}}

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events (ts, kind, subject, detail) VALUES (?1, 'decision_request_ruled', ?2, NULL)",
               [System.system_time(:millisecond), request.id]
             )

    readable =
      Escalation.operator_ask(ctx.db, %{
        origin: "agent:cli-holder",
        principal: {:session, ctx.session.session_key},
        params:
          Tightbeam.TestSupport.OperatorAskFixture.link(ctx.db, ctx.session.session_key, %{
            question: "readable neighbor?"
          })
      })

    readable_id = readable.id

    {partial_bytes, 0} =
      System.cmd(ctx.binary, ["decision-requests", "--status", "all"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{
             "decisionRequests" => [%{"id" => ^readable_id}],
             "partial" => true,
             "omissions" => [%{"requestId" => ^request_id, "fields" => ["rulingLifecycleEvent"]}]
           } = JSON.decode!(partial_bytes)

    {refusal, exit_status} =
      System.cmd(ctx.binary, ["decision-request", "--request", request.id],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert exit_status != 0

    assert [human, _machine] = refusal |> String.trim() |> String.split("\n")

    expected_human =
      "decision_request_integrity_invalid: decision request integrity check failed (#{request.id})"

    assert [^expected_human, attempt_text] = String.split(human, "; attempt ", parts: 2)

    assert attempt_text =~
             ~r/^requestId=req_\S+ operation=cli\.decision_request listenerGeneration=unknown receipt=not_applicable; diagnostic=unknown$/

    machine = machine_line!(refusal)

    assert Map.drop(machine, ["attempt"]) == %{
             "ok" => false,
             "httpStatus" => 500,
             "error" => %{
               "code" => "decision_request_integrity_invalid",
               "message" => "decision request integrity check failed",
               "requestId" => request.id
             }
           }

    assert_attempt_projection!(machine, "cli.decision_request")
  end

  test "real CLI creates and gets work items and enforces spec-ref pairing", ctx do
    sha = String.duplicate("a", 64)

    {created, 0} =
      System.cmd(
        ctx.binary,
        [
          "work-item-create",
          "--title",
          "Ship",
          "--spec-ref",
          "spec.md",
          "--spec-sha256",
          sha
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    work_item_id = JSON.decode!(created)["id"]
    assert "wi_" <> _ = work_item_id

    assert_receive {:cli_call,
                    %{
                      verb: "work-item-create",
                      params: %{title: "Ship", spec_ref_name: "spec.md", spec_ref_sha256: ^sha}
                    }}

    {got, 0} =
      System.cmd(ctx.binary, ["work-item-get", work_item_id],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert got =~ work_item_id

    assert_receive {:cli_call, %{verb: "work-item-get", params: %{work_item_id: ^work_item_id}}}

    {pairing, 1} =
      System.cmd(ctx.binary, ["work-item-create", "--title", "x", "--spec-ref", "spec.md"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert pairing =~ "supplied together"
  end

  test "real CLI records an out-of-range priority as a gateway denial", ctx do
    {refusal, status} =
      System.cmd(
        ctx.binary,
        ["work-item-create", "--title", "Priority refusal", "--priority", "9"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert status != 0, refusal
    assert refusal =~ "invalid_priority"

    assert_receive {:cli_call, %{verb: "work-item-create", params: %{priority: 9}}}

    assert {:ok, [[payload]]} =
             DB.query(
               ctx.db,
               "SELECT payload FROM events WHERE kind='denied' AND verb='work-item-create' ORDER BY id DESC LIMIT 1"
             )

    assert payload =~ "invalid_priority"
  end

  test "real CLI records an unknown spawn harness as a gateway denial", ctx do
    {refusal, status} =
      System.cmd(
        ctx.binary,
        [
          "spawn",
          "--display",
          "Unknown harness",
          "--harness",
          "not-supported",
          "--key",
          "unknown-harness"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert status != 0, refusal
    assert refusal =~ "unknown_harness"

    assert_receive {:cli_call, %{verb: "spawn", params: %{harness: "not-supported"}}}

    assert {:ok, [[payload]]} =
             DB.query(
               ctx.db,
               "SELECT payload FROM events WHERE kind='denied' AND verb='spawn' ORDER BY id DESC LIMIT 1"
             )

    assert payload =~ "unknown_harness"
  end

  test "real CLI records Harklight user and process callers as gateway denials", ctx do
    File.write!(
      Path.join(ctx.base_dir, "gateway.json"),
      JSON.encode!(%{port: ctx.port, cliToken: "tbc_cli_integration"})
    )

    commands = [
      {"harklight-send",
       [
         "harklight-send",
         "--session",
         "new",
         "--sender-id",
         "owner",
         "--title",
         "Example",
         "--type",
         "request",
         "--reply"
       ]},
      {"harklight-revise",
       [
         "harklight-revise",
         "--message",
         "message-example",
         "--base-revision",
         "1",
         "--title",
         "Updated title"
       ]},
      {"harklight-retract", ["harklight-retract", "--message", "message-example"]},
      {"harklight-settle", ["harklight-settle", "--message", "message-example"]},
      {"harklight-follow", ["harklight-follow", "--message", "message-example"]},
      {"harklight-read", ["harklight-read", "--handle", "handle-example"]},
      {"harklight-ack",
       ["harklight-ack", "--handle", "handle-example", "--event", "event-example"]},
      {"harklight-reply",
       [
         "harklight-reply",
         "--handle",
         "handle-example",
         "--request",
         "request-example",
         "--in-reply-to",
         "event-example",
         "--body",
         "Example"
       ]},
      {"harklight-result",
       [
         "harklight-result",
         "--handle",
         "handle-example",
         "--request",
         "request-example",
         "--in-reply-to",
         "event-example",
         "--status",
         "received"
       ]}
    ]

    for {flag, identity, principal} <- [
          {"--as-user", "owner", {:user, "owner"}},
          {"--as-process", "worker", {:process, "worker"}}
        ],
        {verb, args} <- commands do
      {refusal, status} =
        System.cmd(
          ctx.binary,
          args ++ [flag, identity],
          cd: ctx.outside,
          env: [
            {"TIGHTBEAM_BASE_DIR", ctx.base_dir},
            {"TIGHTBEAM_URL", nil},
            {"TIGHTBEAM_TOKEN", nil}
          ],
          stderr_to_stdout: true
        )

      assert status != 0, refusal
      assert refusal =~ "harklight_origin_unavailable"

      assert_receive {:cli_call, %{verb: ^verb, principal: ^principal}}

      assert {:ok, [[payload]]} =
               DB.query(
                 ctx.db,
                 "SELECT payload FROM events WHERE kind='denied' AND verb='#{verb}' ORDER BY id DESC LIMIT 1"
               )

      assert payload =~ "harklight_origin_unavailable"
    end
  end

  test "real CLI dispatches Harklight retry for authenticated identities", ctx do
    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO users (userId,isAdmin,createdAt) VALUES('fixture-user',0,1)"
             )

    File.write!(
      Path.join(ctx.base_dir, "gateway.json"),
      JSON.encode!(%{port: ctx.port, cliToken: "tbc_cli_integration"})
    )

    calls = [
      {ctx.workdir, [], "agent:cli-holder", {:session, "cli-holder"}},
      {ctx.outside, ["--as-user", "fixture-user"], "user:fixture-user", {:user, "fixture-user"}},
      {ctx.outside, ["--as-process", "fixture-process"], "process:fixture-process",
       {:process, "fixture-process"}}
    ]

    for {cwd, flags, origin, principal} <- calls do
      {output, 0} =
        System.cmd(
          ctx.binary,
          ["harklight-retry", "--all"] ++ flags,
          cd: cwd,
          env: [
            {"TIGHTBEAM_BASE_DIR", ctx.base_dir},
            {"TIGHTBEAM_URL", nil},
            {"TIGHTBEAM_TOKEN", nil}
          ],
          stderr_to_stdout: true
        )

      assert JSON.decode!(output) == %{
               "selector" => "all",
               "results" => [],
               "counts" => %{
                 "inProgress" => 0,
                 "notFailed" => 0,
                 "skippedClosed" => 0,
                 "listening" => 0,
                 "failed" => 0
               }
             }

      assert_receive {:cli_call,
                      %{
                        verb: "harklight-retry",
                        origin: ^origin,
                        principal: ^principal,
                        params: %{all: true}
                      }}
    end
  end

  test "real CLI harklight-briefings-catchup retains the authenticated caller through the router",
       ctx do
    Org.set_host(ctx.db, ctx.session.session_key, Tightbeam.Placement.local_host_name())

    {catchup_output, 0} =
      System.cmd(ctx.binary, ["harklight-briefings-catchup"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{"ok" => true, "listed" => 0} = JSON.decode!(catchup_output)

    assert_receive {:cli_call,
                    %{
                      verb: "harklight-briefings-catchup",
                      session_key: "cli-holder",
                      principal: {:session, "cli-holder"},
                      transport_session_key: "cli-holder"
                    }}
  end

  test "real CLI keeps explicit Harklight identities local with session credentials",
       ctx do
    commands = [
      {"harklight-send",
       [
         "harklight-send",
         "--session",
         "new",
         "--sender-id",
         "owner",
         "--title",
         "Example",
         "--type",
         "request",
         "--reply"
       ], "harklight-send requires the authenticated session or one of its roles"},
      {"harklight-revise",
       [
         "harklight-revise",
         "--message",
         "message-example",
         "--base-revision",
         "1",
         "--title",
         "Updated title"
       ], "invalid Harklight command flags"},
      {"harklight-retract", ["harklight-retract", "--message", "message-example"],
       "invalid Harklight command flags"},
      {"harklight-settle", ["harklight-settle", "--message", "message-example"],
       "invalid Harklight command flags"},
      {"harklight-follow", ["harklight-follow", "--message", "message-example"],
       "invalid Harklight command flags"},
      {"harklight-listener-restore", ["harklight-listener-restore", "--handle", "handle-example"],
       "invalid Harklight command flags"},
      {"harklight-read", ["harklight-read", "--handle", "handle-example"],
       "invalid Harklight command flags"},
      {"harklight-ack",
       ["harklight-ack", "--handle", "handle-example", "--event", "event-example"],
       "invalid Harklight command flags"},
      {"harklight-reply",
       [
         "harklight-reply",
         "--handle",
         "handle-example",
         "--request",
         "request-example",
         "--in-reply-to",
         "event-example",
         "--body",
         "Example"
       ], "invalid Harklight command flags"},
      {"harklight-result",
       [
         "harklight-result",
         "--handle",
         "handle-example",
         "--request",
         "request-example",
         "--in-reply-to",
         "event-example",
         "--status",
         "received"
       ], "invalid Harklight command flags"}
    ]

    endpoint = "http://127.0.0.1:#{ctx.port}"

    for credential_source <- [
          {ctx.workdir, []},
          {ctx.outside,
           [
             {"TIGHTBEAM_URL", endpoint},
             {"TIGHTBEAM_TOKEN", ctx.session.cli_token}
           ]}
        ],
        {flag, identity} <- [{"--as-user", "owner"}, {"--as-process", "worker"}],
        {verb, args, local_refusal} <- commands do
      {cwd, env} = credential_source

      {refusal, status} =
        System.cmd(ctx.binary, args ++ [flag, identity],
          cd: cwd,
          env: env,
          stderr_to_stdout: true
        )

      assert status != 0, refusal
      assert refusal =~ local_refusal
      refute_receive {:cli_call, %{verb: ^verb}}, 0
    end
  end

  test "real CLI composes priority and metadata in one work-item update", ctx do
    sha = String.duplicate("a", 64)
    sha2 = String.duplicate("b", 64)

    {created, 0} =
      System.cmd(
        ctx.binary,
        [
          "work-item-create",
          "--title",
          "Before",
          "--spec-ref",
          "governing.md",
          "--spec-sha256",
          sha,
          "--priority",
          "4"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    work_item_id = JSON.decode!(created)["id"]
    assert_receive {:cli_call, %{verb: "work-item-create"}}

    {priority_only, 0} =
      System.cmd(ctx.binary, ["work-item-update", work_item_id, "--priority", "5"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{
             "title" => "Before",
             "priority" => 5,
             "specRefName" => "governing.md",
             "specRefSha256" => ^sha
           } = JSON.decode!(priority_only)

    assert_receive {:cli_call,
                    %{
                      verb: "work-item-update",
                      params: %{work_item_id: ^work_item_id, priority: 5}
                    }}

    {metadata_only, 0} =
      System.cmd(ctx.binary, ["work-item-update", work_item_id, "--title", "After"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{"title" => "After", "priority" => 5, "specRefSha256" => ^sha} =
             JSON.decode!(metadata_only)

    assert_receive {:cli_call,
                    %{
                      verb: "work-item-update",
                      params: %{work_item_id: ^work_item_id, title: "After"}
                    }}

    {combined, 0} =
      System.cmd(
        ctx.binary,
        ["work-item-update", work_item_id, "--spec-sha256", sha2, "--priority", "6"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{
             "title" => "After",
             "priority" => 6,
             "specRefName" => "governing.md",
             "specRefSha256" => ^sha2
           } = JSON.decode!(combined)

    assert_receive {:cli_call,
                    %{
                      verb: "work-item-update",
                      params: %{
                        work_item_id: ^work_item_id,
                        spec_ref_sha256: ^sha2,
                        priority: 6
                      }
                    }}

    {noop, 0} =
      System.cmd(ctx.binary, ["work-item-update", work_item_id],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert JSON.decode!(noop) == JSON.decode!(combined)

    assert_receive {:cli_call,
                    %{verb: "work-item-update", params: %{work_item_id: ^work_item_id}}}

    {cleared, 0} =
      System.cmd(ctx.binary, ["work-item-update", work_item_id, "--clear-spec-ref"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{"priority" => 6, "specRefName" => nil, "specRefSha256" => nil} =
             JSON.decode!(cleared)

    assert_receive {:cli_call,
                    %{
                      verb: "work-item-update",
                      params: %{
                        work_item_id: ^work_item_id,
                        spec_ref_name: nil,
                        spec_ref_sha256: nil
                      }
                    }}

    {incomplete, 1} =
      System.cmd(ctx.binary, ["work-item-update", work_item_id, "--spec-ref", "next.md"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert incomplete =~ "invalid_spec_ref"

    assert_receive {:cli_call,
                    %{
                      verb: "work-item-update",
                      params: %{work_item_id: ^work_item_id, spec_ref_name: "next.md"}
                    }}

    {set, 0} =
      System.cmd(
        ctx.binary,
        [
          "work-item-update",
          work_item_id,
          "--spec-ref",
          "next.md",
          "--spec-sha256",
          sha
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{"specRefName" => "next.md", "specRefSha256" => ^sha} = JSON.decode!(set)

    assert_receive {:cli_call,
                    %{
                      verb: "work-item-update",
                      params: %{
                        work_item_id: ^work_item_id,
                        spec_ref_name: "next.md",
                        spec_ref_sha256: ^sha
                      }
                    }}

    {replayed, 0} =
      System.cmd(
        ctx.binary,
        [
          "work-item-update",
          work_item_id,
          "--spec-ref",
          "next.md",
          "--spec-sha256",
          sha
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert JSON.decode!(replayed) == JSON.decode!(set)
    assert_receive {:cli_call, %{verb: "work-item-update"}}

    {conflict, 1} =
      System.cmd(
        ctx.binary,
        ["work-item-update", work_item_id, "--clear-spec-ref", "--spec-ref", "next.md"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert conflict =~ "conflicts"
    refute_receive {:cli_call, %{verb: "work-item-update"}}, 50

    {got, 0} =
      System.cmd(ctx.binary, ["work-item-get", work_item_id],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{
             "workItem" => %{
               "priority" => 6,
               "specRefName" => "next.md",
               "specRefSha256" => ^sha
             }
           } = JSON.decode!(got)

    assert_receive {:cli_call, %{verb: "work-item-get"}}

    {combined, 0} =
      System.cmd(
        ctx.binary,
        [
          "work-item-update",
          work_item_id,
          "--title",
          "Together",
          "--spec-ref",
          "combined.md",
          "--spec-sha256",
          sha2,
          "--priority",
          "7"
        ],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{
             "title" => "Together",
             "specRefName" => "combined.md",
             "specRefSha256" => ^sha2,
             "priority" => 7
           } = JSON.decode!(combined)

    assert_receive {:cli_call,
                    %{
                      verb: "work-item-update",
                      params: %{
                        work_item_id: ^work_item_id,
                        title: "Together",
                        spec_ref_name: "combined.md",
                        spec_ref_sha256: ^sha2,
                        priority: 7
                      }
                    }}
  end

  test "real CLI rejects closed or retired Topline shapes before router dispatch", ctx do
    for args <- [
          ["topline-create", "--title", "Ship", "--key", "closed-key", "--bogus", "ignored"],
          ["toplines", "--tree"],
          ["topline", "tl_probe", "--under", "wi_probe"],
          ["topline-placement-list", "--history"]
        ] do
      {output, status} = System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true)
      assert status != 0
      assert output =~ "does not accept"
      refute_receive {:cli_call, _call}
    end
  end

  test "real CLI returns typed breathing answers with the exact exit contract", ctx do
    :ok =
      DB.execute(
        ctx.db,
        "INSERT INTO turns (sessionKey,messageId,origin,prompt,status,adapterGen,createdAt,startedAt) VALUES ('cli-holder','m_breathing','user:carla','work','running',4,10,11)"
      )

    {output, 0} =
      System.cmd(ctx.binary, ["breathing", "session", "cli-holder"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{
             "schema" => "breathing-v1",
             "target" => %{"kind" => "session", "id" => "cli-holder"},
             "breathing" => true,
             "reason" => "running_turn",
             "evidence" => %{"turn" => %{"seq" => _}}
           } = JSON.decode!(output)

    assert_receive {:cli_call,
                    %{
                      verb: "breathing",
                      params: %{target_kind: "session", target_id: "cli-holder"}
                    }}

    sql =
      "SELECT payload FROM events WHERE kind='verb' AND verb='breathing' ORDER BY id DESC LIMIT 1"

    deadline = System.monotonic_time(:millisecond) + 2_000

    wait = fn wait ->
      case DB.query(ctx.db, sql) do
        {:ok, [[payload]]} ->
          payload

        other ->
          assert System.monotonic_time(:millisecond) < deadline, inspect(other)
          Process.sleep(10)
          wait.(wait)
      end
    end

    payload = wait.(wait)

    assert payload == "null"

    refute payload =~ "running_turn"
    refute payload =~ ~s("breathing":true)

    {missing, 0} =
      System.cmd(ctx.binary, ["breathing", "session", "missing"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert %{"breathing" => false, "reason" => "session_missing"} = JSON.decode!(missing)

    {usage, 1} =
      System.cmd(ctx.binary, ["breathing", "session"],
        cd: ctx.workdir,
        stderr_to_stdout: true
      )

    assert usage =~ "usage: tightbeam breathing session|assignment|work-item <id>"
  end
end
