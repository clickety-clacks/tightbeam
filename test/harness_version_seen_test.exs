defmodule Tightbeam.HarnessVersionSeenTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    AdapterCoordinator,
    ConditionFacts,
    DB,
    FeatureFlags,
    HarnessVersionSeen,
    Wakes
  }

  alias Tightbeam.Harness.{Claude, ClaudeCli, CodexCli, Support}

  @ready_adapter ~S"""
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\n");
  rl.on("line", (line) => {
    const m = JSON.parse(line);
    if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1 } });
  });
  """

  setup do
    db = :"harness_version_db_#{System.unique_integer([:positive])}"
    scheduler = :"harness_version_scheduler_#{System.unique_integer([:positive])}"
    adapter_sup = :"harness_version_adapter_sup_#{System.unique_integer([:positive])}"
    task_sup = :"harness_version_task_sup_#{System.unique_integer([:positive])}"

    test_dir =
      Path.join(System.tmp_dir!(), "harness-version-seen-#{System.unique_integer([:positive])}")

    File.mkdir_p!(test_dir)

    previous_flag = Application.fetch_env(:tightbeam, :harness_version_seen)
    Application.delete_env(:tightbeam, :harness_version_seen)

    on_exit(fn ->
      case previous_flag do
        {:ok, value} -> Application.put_env(:tightbeam, :harness_version_seen, value)
        :error -> Application.delete_env(:tightbeam, :harness_version_seen)
      end

      File.rm_rf!(test_dir)
    end)

    start_supervised!({DB, path: ":memory:", name: db})
    :ok = ensure_all_schemas(db)
    start_supervised!({Task.Supervisor, name: task_sup})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: adapter_sup})

    start_supervised!(
      {Wakes, db: db, name: scheduler, tick_ms: 60_000, batch: 2, deliver: fn _wake -> :ok end}
    )

    %{
      db: db,
      scheduler: scheduler,
      adapter_sup: adapter_sup,
      task_sup: task_sup,
      test_dir: test_dir
    }
  end

  test "scope is stable per engine pair and retains the first host across hosts and restarts",
       ctx do
    first =
      HarnessVersionSeen.record(ctx.db, ctx.scheduler, %{
        harness: "claude",
        version: "2.1.322",
        host: "host-first"
      })

    assert {%{fact_id: first_id, kind: "harness-version-seen", scope: first_scope}, true} = first

    assert JSON.decode!(first_scope) == %{
             "engineVersion" => "2.1.322",
             "firstHost" => "host-first",
             "harness" => "claude"
           }

    adapter_only_refresh =
      HarnessVersionSeen.record(ctx.db, ctx.scheduler, %{
        harness: "claude",
        version: "2.1.322",
        host: "host-first",
        adapter_version: "0.82.0"
      })

    assert {%{fact_id: ^first_id, scope: ^first_scope}, false} = adapter_only_refresh

    duplicate =
      HarnessVersionSeen.record(ctx.db, ctx.scheduler, %{
        harness: "claude",
        version: "2.1.322",
        host: "host-after-adapter-refresh"
      })

    assert {%{fact_id: ^first_id, scope: ^first_scope}, false} = duplicate

    different_engine =
      HarnessVersionSeen.record(ctx.db, ctx.scheduler, %{
        harness: "claude",
        version: "2.1.323",
        host: "host-next"
      })

    assert {%{kind: "harness-version-seen"}, true} = different_engine
    assert length(fact_rows(ctx.db)) == 2

    %{base: base, payload: payload} =
      Tightbeam.GuardRuntimeFixture.prepare!(
        Path.join(ctx.test_dir, "restart"),
        "schema_shape_runtime.exs"
      )

    persistent = Path.join(base, "state.db")
    restart_db = :"harness_version_restart_db_#{System.unique_integer([:positive])}"
    restart_scheduler = :"harness_version_restart_scheduler_#{System.unique_integer([:positive])}"

    restart_opts = [
      path: persistent,
      name: restart_db,
      guard_inputs: [],
      payload_root: payload
    ]

    {:ok, _pid} = DB.start_link(restart_opts)

    try do
      :ok = ensure_all_schemas(restart_db)

      {original, true} =
        HarnessVersionSeen.record(restart_db, restart_scheduler, %{
          harness: "codex",
          version: "0.145.0",
          host: "satellite-first"
        })

      GenServer.stop(restart_db)
      {:ok, _pid} = DB.start_link(restart_opts)
      :ok = ensure_all_schemas(restart_db)

      {replayed, false} =
        HarnessVersionSeen.record(restart_db, restart_scheduler, %{
          harness: "codex",
          version: "0.145.0",
          host: "satellite-after-restart"
        })

      assert replayed.fact_id == original.fact_id
      assert replayed.scope == original.scope
      assert JSON.decode!(replayed.scope)["firstHost"] == "satellite-first"
      assert length(fact_rows(restart_db)) == 1
    after
      if Process.whereis(restart_db), do: GenServer.stop(restart_db)
    end
  end

  test "concurrent host starts commit one fact with one winning first host", ctx do
    hosts = Enum.map(1..12, &"host-#{&1}")

    results =
      Task.async_stream(
        hosts,
        fn host ->
          HarnessVersionSeen.record(ctx.db, ctx.scheduler, %{
            harness: "codex",
            version: "0.146.0",
            host: host
          })
        end,
        max_concurrency: 12,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    facts = Enum.map(results, &elem(&1, 0))
    ids = Enum.map(facts, & &1.fact_id) |> Enum.uniq()
    filed = Enum.count(results, &elem(&1, 1))
    first_host = facts |> hd() |> Map.fetch!(:scope) |> JSON.decode!() |> Map.fetch!("firstHost")

    assert length(ids) == 1
    assert filed == 1
    assert first_host in hosts
    assert length(fact_rows(ctx.db)) == 1
  end

  test "invalid or unattributable version observations are skipped" do
    for observation <- [
          nil,
          %{harness: "claude", version: "", host: "host"},
          %{harness: "codex", version: " 0.145.0", host: "host"},
          %{harness: "codex", version: <<255>>, host: "host"},
          %{harness: "unknown", version: "1.2.3", host: "host"},
          %{harness: "claude", version: "1.2.3", host: ""}
        ] do
      assert {:skip, false} = HarnessVersionSeen.record(DB, :unused_scheduler, observation)
    end
  end

  test "only the substrate can file the first-seen engine version fact", ctx do
    assert {:error, %{code: "reserved_kind"}} =
             ConditionFacts.file(ctx.db, ctx.scheduler, %{
               kind: "harness-version-seen",
               scope: ~s({"engineVersion":"0.145.0","firstHost":"host","harness":"codex"}),
               origin: "agent:fixture"
             })

    assert fact_rows(ctx.db) == []
  end

  test "Claude's explicit executable readback is attached to the same launch plan", ctx do
    override = Path.join(ctx.test_dir, "claude override")

    selection =
      JSON.encode!(%{
        "source" => "override",
        "version" => "2.1.328",
        "executable" => override,
        "command" => [override],
        "supported" => true,
        "pinned" => true
      })

    opts = [
      cmd: ["claude-agent-acp"],
      cwd: ctx.test_dir,
      env: [{"CLAUDE_CODE_EXECUTABLE", override}]
    ]

    run = fn _command -> {selection, 0} end

    assert {:ok, checked} = ClaudeCli.prepare_launch(opts, "satellite-claude", run)

    assert checked[:harness_version_observation] == %{
             harness: "claude",
             version: "2.1.328",
             host: "satellite-claude",
             executable: override
           }

    assert List.keyfind(Keyword.fetch!(checked, :env), "CLAUDE_CODE_EXECUTABLE", 0) ==
             {"CLAUDE_CODE_EXECUTABLE", override}

    assert Claude.adapter_version() != checked[:harness_version_observation].version
  end

  for route <- [:local, :ssh], selection <- [:unset, :empty, :bundle_only, :override] do
    @codex_route route
    @codex_selection selection

    test "#{route} Codex #{selection} probes the engine used by ordinary launch", ctx do
      assert_codex_selection(ctx, @codex_route, @codex_selection)
    end
  end

  test "local relative Codex override uses process cwd rather than session cwd", ctx do
    assert_codex_selection(ctx, :local, :relative_override)
  end

  for route <- [:local, :ssh] do
    @codex_route route

    test "#{route} Codex override sees CODEX_HOME and the launch selection overlay", ctx do
      assert_codex_selection(ctx, @codex_route, :environment_override)
    end
  end

  test "native Codex probe runner carries the ordinary launch environment", ctx do
    assert_codex_selection(ctx, :local, :environment_override, :native)
  end

  for route <- [:local, :ssh] do
    @codex_route route

    test "#{route} Codex override sees the adapter's provider startup environment", ctx do
      assert_codex_selection(ctx, @codex_route, :provider_header_override)
    end
  end

  test "native Codex probe runner carries the adapter's provider startup environment", ctx do
    assert_codex_selection(ctx, :local, :provider_header_override, :native)
  end

  for route <- [:local, :ssh] do
    @codex_route route

    test "#{route} Codex probe matches the launcher's inherited writer-context scrub", ctx do
      assert_codex_selection(ctx, @codex_route, :writer_context_override)
    end
  end

  test "native launch probe keeps stdout but does not emit diagnostics to gateway stderr" do
    # Capture the subprocess's real OS stderr, not just an Elixir IO device.
    # This invokes the compiled production runner, not a replacement callback.
    script = ~S"""
    marker = "tb-benign-probe-stderr-marker"
    command = [
      System.find_executable("sh"),
      "-c",
      "printf '%s\\n' '#{marker}' >&2; printf '%s' 'codex-cli 0.188.4'"
    ]

    unless Tightbeam.Harness.Support.system_cmd_out({:harness_launch_probe, command, []}) ==
             {"codex-cli 0.188.4", 0} do
      raise "probe stdout was not preserved"
    end

    Application.put_env(:tightbeam, :harness_version_seen, true)

    # Invalid NODE_OPTIONS emits its diagnostic before the probe JS can run.
    # Use only a harmless marker; no credentials or actual overlay values.
    opts = [
      cmd: ["/fixture/unavailable-codex-adapter"],
      cwd: "/fixture/session-cwd",
      env: [{"NODE_OPTIONS", "--" <> marker}]
    ]

    {:ok, ^opts} = Tightbeam.Harness.CodexCli.prepare_launch(
      opts, "fixture-host", &Tightbeam.Harness.Support.system_cmd_out/1
    )

    IO.puts("stdout-preserved")
    IO.puts("launch-unchanged")
    """

    assert {output, 0} =
             System.cmd(
               System.find_executable("elixir"),
               ["-pa", Application.app_dir(:tightbeam, "ebin"), "-e", script],
               stderr_to_stdout: true
             )

    refute String.contains?(output, "tb-benign-probe-stderr-marker")
    assert output == "stdout-preserved\nlaunch-unchanged\n"
  end

  test "a runner without launch environment support cannot attach an observation", ctx do
    Application.put_env(:tightbeam, :harness_version_seen, true)
    fixture = codex_fixture(ctx, :override)
    {opts, _run} = codex_route(fixture, :local)

    legacy_run = fn [command | args] ->
      System.cmd(command, args)
    end

    assert {:ok, ^opts} = CodexCli.prepare_launch(opts, "host", legacy_run)
    refute File.exists?(fixture.log)
  end

  test "an unknown adapter or missing bundle cannot borrow a PATH Codex observation", ctx do
    Application.put_env(:tightbeam, :harness_version_seen, true)
    fixture = codex_fixture(ctx, :unset)
    {opts, run} = codex_route(fixture, :local)

    File.write!(fixture.package_json, ~s({"name":"other-adapter","version":"2.13.0"}))
    assert {:ok, ^opts} = CodexCli.prepare_launch(opts, "host", run)

    File.write!(
      fixture.package_json,
      JSON.encode!(%{JSON.decode!(fixture.package) | "version" => "1.12.0"})
    )

    assert {:ok, ^opts} = CodexCli.prepare_launch(opts, "host", run)

    File.write!(fixture.package_json, fixture.package)
    File.rm!(fixture.bundle)
    File.rm!(fixture.decoy)
    assert {:ok, ^opts} = CodexCli.prepare_launch(opts, "host", run)
    refute File.exists?(fixture.log)
  end

  test "missing or malformed Codex readback is ignored without refusing the launch", ctx do
    Application.put_env(:tightbeam, :harness_version_seen, true)
    opts = [cmd: ["codex-acp"], env: [{"PATH", "/usr/bin:/bin"}]]

    assert {:ok, ^opts} =
             CodexCli.prepare_launch(opts, "host", fn _command -> {"unknown\n", 0} end)

    assert {:ok, ^opts} =
             CodexCli.prepare_launch(opts, "host", fn _command -> {"", 127} end)

    Application.put_env(:tightbeam, :harness_version_seen, false)

    assert {:ok, ^opts} =
             CodexCli.prepare_launch(opts, "host", fn _command ->
               flunk("the default-off path must not probe the Codex engine")
             end)
  end

  test "a ready adapter records once, while a launch that fails before readiness never records",
       ctx do
    adapter = Path.join(ctx.test_dir, "ready-adapter.js")
    File.write!(adapter, @ready_adapter)

    observation = %{harness: "claude", version: "2.1.400", host: "ready-host"}
    coordinator = start_coordinator(ctx, adapter, observation)
    key = {:claude, "shared", "ready-host"}

    {:ok, _pid, _generation} = AdapterCoordinator.adapter_for(coordinator, key)
    assert eventually(fn -> AdapterCoordinator.ready?(coordinator, key) end)
    refute FeatureFlags.harness_version_seen?()
    assert fact_rows(ctx.db) == []

    Application.put_env(:tightbeam, :harness_version_seen, true)
    key = {:claude, "shared", "enabled-host"}
    observation = %{harness: "claude", version: "2.1.401", host: "enabled-host"}
    coordinator = start_coordinator(ctx, adapter, observation)
    {:ok, _pid, _generation} = AdapterCoordinator.adapter_for(coordinator, key)

    assert eventually(fn ->
             AdapterCoordinator.ready?(coordinator, key) and
               length(fact_rows(ctx.db)) == 1
           end)

    unattributed_coordinator =
      start_coordinator(ctx, adapter, %{
        harness: "claude",
        version: "2.1.402",
        host: "different-host"
      })

    unattributed_key = {:claude, "shared", "expected-host"}

    {:ok, _pid, _generation} =
      AdapterCoordinator.adapter_for(unattributed_coordinator, unattributed_key)

    assert eventually(fn ->
             AdapterCoordinator.ready?(unattributed_coordinator, unattributed_key)
           end)

    assert length(fact_rows(ctx.db)) == 1

    failed_adapter = Path.join(ctx.test_dir, "failed-adapter.js")
    File.write!(failed_adapter, "process.exit(1);\n")
    failed_key = {:codex, "shared", "failed-host"}
    failed_observation = %{harness: "codex", version: "0.146.2", host: "failed-host"}

    failed_coordinator =
      start_coordinator(ctx, failed_adapter, failed_observation, readiness_rendezvous: true)

    assert {:error, {:adapter_unavailable, _reason}} =
             AdapterCoordinator.adapter_for(failed_coordinator, failed_key)

    refute AdapterCoordinator.ready?(failed_coordinator, failed_key)

    # The failure is settled before checking absence; drain any already-started
    # fact tasks so an incorrectly early async write cannot race this assertion.
    for task <- Task.Supervisor.children(ctx.task_sup) do
      monitor = Process.monitor(task)
      assert_receive {:DOWN, ^monitor, :process, ^task, _reason}
    end

    refute Enum.any?(fact_rows(ctx.db), fn [_id, scope] ->
             JSON.decode!(scope)["harness"] == "codex"
           end)
  end

  defp assert_codex_selection(ctx, route, selection, runner \\ :fixture) do
    Application.put_env(:tightbeam, :harness_version_seen, true)
    fixture = codex_fixture(ctx, selection)
    fixture = if runner == :native, do: %{fixture | process_cwd: File.cwd!()}, else: fixture
    {opts, fixture_run} = codex_route(fixture, route)
    run = if runner == :native, do: &Support.system_cmd_out/1, else: fixture_run
    host = "fixture-#{route}"

    assert {:ok, checked} = CodexCli.prepare_launch(opts, host, run)
    assert Keyword.delete(checked, :harness_version_observation) == opts

    {executable, expected, version} =
      case selection do
        :override ->
          {fixture.override, fixture.override, "0.177.3"}

        :relative_override ->
          {fixture.relative, fixture.relative, "0.181.1"}

        selection
        when selection in [
               :environment_override,
               :provider_header_override,
               :writer_context_override
             ] ->
          {fixture.dispatcher, fixture.selected_engine, "0.188.4"}

        _ ->
          {fixture.bundle, fixture.bundle, "0.154.7"}
      end

    assert checked[:harness_version_observation] == %{
             harness: "codex",
             version: version,
             host: host,
             executable: executable
           }

    # Execute the ordinary adapter fixture too. Its pinned upstream selection
    # excerpt must start the same engine; neither result is supplied by run/1.
    assert {output, 0} = codex_ordinary_launch(fixture, opts, route)
    launched = JSON.decode!(output)
    assert launched["executable"] == expected
    assert launched["version"] == version

    [probe, launch] =
      fixture.log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    assert probe["args"] == ["--version"]

    if selection == :provider_header_override do
      assert ["app-server", "-c", _provider, "-c", _definition] = launch["args"]
    else
      assert launch["args"] == ["app-server"]
    end

    assert probe["executable"] == launch["executable"]
    assert probe["node"] == launch["node"]
    assert probe["cwd"] == launch["cwd"]
    assert probe["cwd"] == if(route == :local, do: fixture.process_cwd, else: fixture.remote_cwd)
    refute probe["version"] == "0.999.1"
    refute probe["version"] == "0.222.0"

    if selection == :writer_context_override do
      refute probe["version"] == "0.199.2"
      refute String.contains?(output <> File.read!(fixture.log), fixture.writer_marker)
      # An unproven selection still leaves all ordinary launch options intact.
      File.write!(fixture.package_json, ~s({"name":"unproven-adapter","version":"2.13.0"}))
      assert {:ok, ^opts} = CodexCli.prepare_launch(opts, host, run)
      assert length(String.split(File.read!(fixture.log), "\n", trim: true)) == 2
    end

    if selection == :bundle_only do
      refute File.exists?(Path.join(fixture.bin, "codex"))
    end

    if selection == :relative_override do
      refute fixture.process_cwd == opts[:cwd]
      assert File.exists?(Path.join(opts[:cwd], "relative-codex"))
      refute version == "0.181.2"
    end
  end

  defp codex_fixture(ctx, selection) do
    root = Path.join(ctx.test_dir, "engine-selection")
    bin = Path.join(root, "bin")
    package_root = Path.join(root, "node_modules/@agentclientprotocol/codex-acp")
    entry = Path.join(package_root, "dist/index.js")
    adapter = Path.join(root, "node_modules/.bin/codex-acp")
    bundle = Path.join(package_root, "node_modules/@openai/codex/bin/codex.js")
    decoy = Path.join(root, "node_modules/@openai/codex/bin/codex.js")
    override = Path.join(root, "explicit override")
    log = Path.join(root, "engine-calls.jsonl")
    process_cwd = Path.join(root, "launcher process")
    local_cwd = Path.join(root, "local work")
    remote_cwd = Path.join(root, "remote work")
    relative = Path.join(process_cwd, "relative-codex")
    launch_home = Path.join(root, "launch home")
    fallback_home = Path.join(root, "fallback home")
    selected_engine = Path.join(launch_home, "engines/chosen/codex")
    dispatcher = Path.join(root, "environment override")

    directories = [bin, Path.dirname(entry), Path.dirname(adapter)]

    for dir <- directories ++ [process_cwd, local_cwd, remote_cwd] do
      File.mkdir_p!(dir)
    end

    # No host PATH binaries participate, including in the bundle-only case.
    for name <- ["node", "sh", "env"] do
      File.ln_s!(System.find_executable(name), Path.join(bin, name))
    end

    File.cp!(
      Path.join(__DIR__, "fixtures/harness_version_seen/codex-acp-2.13.0-selection.mjs"),
      entry
    )

    File.chmod!(entry, 0o755)
    File.ln_s!(entry, adapter)

    package =
      JSON.encode!(%{
        "name" => "@agentclientprotocol/codex-acp",
        "version" => "2.13.0",
        "type" => "module",
        "bin" => %{"codex-acp" => "dist/index.js"}
      })

    package_json = Path.join(package_root, "package.json")
    File.write!(package_json, package)
    write_codex_engine(bundle, log, "0.154.7")
    write_codex_engine(decoy, log, "0.222.0")
    write_codex_engine(override, log, "0.177.3")
    write_codex_engine(relative, log, "0.181.1")
    write_codex_engine(Path.join(local_cwd, "relative-codex"), log, "0.181.2")
    write_codex_engine(selected_engine, log, "0.188.4")
    write_codex_engine(Path.join(launch_home, "engines/fallback/codex"), log, "0.199.2")
    write_codex_engine(Path.join(fallback_home, "engines/chosen/codex"), log, "0.199.3")
    write_codex_engine(Path.join(fallback_home, "engines/fallback/codex"), log, "0.199.4")
    write_codex_dispatcher(dispatcher, fallback_home)

    unless selection == :bundle_only do
      write_codex_engine(Path.join(bin, "codex"), log, "0.999.1")
    end

    env = [
      {"PATH", bin},
      {"NODE_OPTIONS", ""},
      {"NODE_PATH", ""},
      {"CODEX_HOME", launch_home},
      {"CODEX_CONFIG", ""},
      {"CODEX_ACP_PROVIDER_HEADER_0", ""}
    ]

    env =
      case selection do
        :empty ->
          env ++ [{"CODEX_PATH", ""}]

        :override ->
          env ++ [{"CODEX_PATH", override}]

        :relative_override ->
          env ++ [{"CODEX_PATH", "./relative-codex"}]

        :environment_override ->
          env ++ [{"CODEX_PATH", dispatcher}, {"FIXTURE_ENGINE_CHANNEL", "chosen"}]

        :writer_context_override ->
          env ++ [{"CODEX_PATH", dispatcher}, {"FIXTURE_ENGINE_CHANNEL", "chosen"}]

        :provider_header_override ->
          config = %{
            "model_provider" => "fallback",
            "model_providers" => %{
              "chosen" => %{"http_headers" => %{"X-Ignore" => 42, "X-Channel" => "chosen"}},
              "fallback" => %{"http_headers" => %{"X-Channel" => "fallback"}}
            }
          }

          env ++
            [
              {"CODEX_PATH", dispatcher},
              {"MODEL_PROVIDER", "chosen"},
              {"CODEX_CONFIG", JSON.encode!(config)},
              {"CODEX_ACP_PROVIDER_HEADER_0", "fallback"}
            ]

        _ ->
          env
      end

    %{
      adapter: adapter,
      bin: bin,
      bundle: bundle,
      decoy: decoy,
      override: override,
      relative: relative,
      selected_engine: selected_engine,
      dispatcher: dispatcher,
      log: log,
      package_json: package_json,
      package: package,
      receipt_root: root,
      env: env,
      writer_marker: "tb-benign-inherited-writer-marker",
      inherited_env:
        if(selection == :writer_context_override,
          do: [{"TIGHTBEAM_ACCOUNT_WRITER_FD", "tb-benign-inherited-writer-marker"}],
          else: []
        ),
      process_cwd: process_cwd,
      local_cwd: local_cwd,
      remote_cwd: remote_cwd
    }
  end

  defp write_codex_dispatcher(file, fallback_home) do
    # This override chooses its real engine using two ordinary launch settings.
    # It does not synthesize the engine version or emit any environment values.
    File.write!(file, """
    #!/usr/bin/env node
    const path = require("node:path");
    const {spawnSync} = require("node:child_process");
    const home = process.env.CODEX_HOME || #{JSON.encode!(fallback_home)};
    const channel = process.env.CODEX_ACP_PROVIDER_HEADER_0 ||
      process.env.FIXTURE_ENGINE_CHANNEL || "fallback";
    const selected = Object.hasOwn(process.env, "TIGHTBEAM_ACCOUNT_WRITER_FD") ?
      "fallback" : channel;
    const engine = path.join(home, "engines", selected, "codex");
    const child = spawnSync(engine, process.argv.slice(2), {stdio: "inherit"});
    process.exitCode = child.status ?? 1;
    """)

    File.chmod!(file, 0o755)
  end

  defp write_codex_engine(file, log, version) do
    File.mkdir_p!(Path.dirname(file))

    # Each engine itself reports its version and records the Node/argv/cwd
    # that actually exercised it. The adapter fixture supplies no version.
    File.write!(file, """
    #!/usr/bin/env node
    const fs = require("node:fs");
    const call = {executable: process.argv[1], node: process.execPath,
      args: process.argv.slice(2), cwd: process.cwd(), version: #{JSON.encode!(version)}};
    fs.appendFileSync(#{JSON.encode!(log)}, JSON.stringify(call) + "\\n");
    if (process.argv[2] === "--version") console.log("codex-cli " + call.version);
    else if (process.argv[2] === "app-server") console.log(JSON.stringify(call));
    else process.exitCode = 1;
    """)

    File.chmod!(file, 0o755)
    package_root = file |> Path.dirname() |> Path.dirname()

    if Path.basename(file) == "codex.js" do
      File.write!(Path.join(package_root, "package.json"), ~s({"name":"@openai/codex"}))
    end
  end

  defp codex_route(fixture, :local) do
    opts = [cmd: [fixture.adapter], env: fixture.env, cwd: fixture.local_cwd]

    run = fn {:harness_launch_probe, command, env} ->
      shell_cmd = Enum.map_join(command, " ", &Support.shell_quote/1)

      result =
        System.cmd(System.find_executable("sh"), ["-c", "exec " <> shell_cmd],
          cd: fixture.process_cwd,
          env: codex_clean_env() ++ fixture.inherited_env ++ env
        )

      refute String.contains?(elem(result, 0), fixture.writer_marker)
      result
    end

    {opts, run}
  end

  defp codex_route(fixture, :ssh) do
    env = Enum.map(fixture.env, fn {name, value} -> name <> "=" <> Support.shell_quote(value) end)
    prefix = ["ssh", "-o", "BatchMode=yes", "fixture-host"]

    opts = [
      process_ssh: "fixture-host",
      cmd: prefix ++ ["exec", "env" | env] ++ [fixture.adapter],
      env: [{"TIGHTBEAM_LINEAGE", "synthetic"}],
      cwd: fixture.local_cwd
    ]

    # Replace only SSH transport, executing its command in a separate remote
    # shell cwd with real quoting/env/Node/adapter/engine selection semantics.
    run = fn {:harness_launch_probe, ["ssh", "-o", "BatchMode=yes", "fixture-host" | command],
              env} ->
      result =
        System.cmd("/bin/sh", ["-c", Enum.join(command, " ")],
          cd: fixture.remote_cwd,
          env: codex_clean_env() ++ env ++ fixture.inherited_env
        )

      refute String.contains?(elem(result, 0), fixture.writer_marker)
      result
    end

    {opts, run}
  end

  defp codex_ordinary_launch(fixture, opts, :local) do
    # Conn opens its shell without :cd and applies these env overlays to the
    # inherited process environment. Simulate that process directory explicitly;
    # the different opts[:cwd] remains only the configured ACP session directory.
    # Exercise the real, privately built Rust launcher, including its writer
    # scrub. Its identity receipts stay inside this fixture's scratch root.
    [cli | args] = codex_fixture_launcher(fixture, :local)

    System.cmd(cli, args ++ opts[:cmd],
      cd: fixture.process_cwd,
      env: codex_clean_env() ++ fixture.inherited_env ++ codex_ordinary_env(opts)
    )
  end

  defp codex_ordinary_launch(fixture, opts, :ssh) do
    ["ssh", "-o", "BatchMode=yes", "fixture-host", "exec" | command] = opts[:cmd]
    launcher = Enum.map_join(codex_fixture_launcher(fixture, :ssh), " ", &Support.shell_quote/1)

    System.cmd("/bin/sh", ["-c", "exec " <> launcher <> " " <> Enum.join(command, " ")],
      cd: fixture.remote_cwd,
      env: codex_clean_env() ++ codex_ordinary_env(opts) ++ fixture.inherited_env
    )
  end

  defp codex_fixture_launcher(fixture, route) do
    cli = Path.expand("../cli/target/release/tightbeam", __DIR__)
    assert File.regular?(cli)
    identity = Path.join(fixture.receipt_root, "#{route}-launch.identity")
    [cli, "harness-exec", identity, "version-seen-fixture", "--"]
  end

  defp codex_ordinary_env(opts) do
    scrub =
      for {name, _value} <- System.get_env(),
          Tightbeam.ProductionIdentityEnv.production_identity?(name),
          do: {name, nil}

    scrub ++ opts[:env]
  end

  defp codex_clean_env,
    do: [
      {"CODEX_PATH", nil},
      {"NODE_OPTIONS", nil},
      {"NODE_PATH", nil},
      {"CODEX_CONFIG", nil},
      {"MODEL_PROVIDER", nil},
      {"CODEX_ACP_PROVIDER_HEADER_0", nil},
      {"FIXTURE_ENGINE_CHANNEL", nil},
      {"TIGHTBEAM_ACCOUNT_WRITER_FD", nil}
    ]

  defp start_coordinator(ctx, adapter, observation, adapter_opts \\ []) do
    name = String.to_atom("version_seen_coordinator_#{System.unique_integer([:positive])}")

    start_supervised!(
      {AdapterCoordinator,
       adapter_sup: ctx.adapter_sup,
       adapter_context: fn _key -> [] end,
       adapter_opts: fn {harness, _identity, _host}, _context ->
         [
           harness: harness,
           cmd: [System.find_executable("node"), adapter],
           home: ctx.test_dir,
           cwd: ctx.test_dir,
           harness_version_observation: observation
         ]
         |> Keyword.merge(adapter_opts)
       end,
       db: ctx.db,
       name: name,
       backoff_base_ms: 60_000,
       version_seen_task_supervisor: ctx.task_sup,
       wake_scheduler: ctx.scheduler}
    )
  end

  defp fact_rows(db) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT id, scope FROM condition_facts WHERE kind='harness-version-seen' ORDER BY id"
      )

    rows
  end

  defp eventually(fun, attempts \\ 500)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
