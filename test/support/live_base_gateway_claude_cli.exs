import ExUnit.Assertions
alias Tightbeam.{AdapterCoordinator, Gateway, Placement, Readiness}
alias Tightbeam.Harness.{Claude, Support}

write_executable = fn path, body ->
  File.write!(path, "#!/bin/sh\n#{body}\n")
  File.chmod!(path, 0o755)
end

Tightbeam.GuardGatewayFixture.run!(fn %{base: base, config: config, db: db} ->
  System.delete_env("CLAUDE_CODE_EXECUTABLE")
  {node, 0} = System.cmd("node", ["-p", "process.execPath"])
  node = node |> String.trim() |> Support.shell_quote()
  bin = Path.join(base, "toolchain")
  File.mkdir_p!(bin)
  File.ln_s!(System.find_executable("git"), Path.join(bin, "git"))

  write_executable.(Path.join(bin, "node"), """
  echo 'fixture version probe warning' >&2
  exec #{node} "$@"
  """)

  path_cli = Path.join(bin, "claude")

  root = Path.join(base, "adapters")
  installed = Claude.installed_adapter(root)
  package = Path.join(root, "node_modules/@agentclientprotocol/claude-agent-acp")
  dist = Path.join(package, "dist")
  File.mkdir_p!(dist)
  File.mkdir_p!(Path.dirname(installed))

  manifest = Path.join(package, "package.json")

  manifest_contents = fn version ->
    JSON.encode!(%{
      name: Claude.install_package(),
      version: version,
      type: "module"
    })
  end

  File.write!(manifest, manifest_contents.(Claude.adapter_version()))

  bundled_cli = Path.join(package, "claude")
  write_executable.(bundled_cli, "echo '2.1.207 (Claude Code)'")

  resolver = """
  export function claudeCliPath() {
    return #{JSON.encode!(bundled_cli)};
  }
  """

  File.write!(Path.join(dist, "claude-cli.js"), resolver)
  File.write!(Path.join(dist, "acp-agent.js"), resolver)

  observed_cli = Path.join(base, "launched-claude")
  protocol = Path.join(dist, "fixture.cjs")

  File.write!(protocol, """
  const fs = require('node:fs');
  const input = require('node:readline').createInterface({input: process.stdin});
  input.on('line', line => {
    const request = JSON.parse(line);
    if (request.method === 'initialize') {
      fs.writeFileSync(#{JSON.encode!(observed_cli)}, process.env.CLAUDE_CODE_EXECUTABLE || '');
      process.stdout.write(JSON.stringify({
        jsonrpc: '2.0', id: request.id, result: {protocolVersion: 1}
      }) + '\\n');
    }
  });
  """)

  entry = Path.join(dist, "index.js")
  write_executable.(entry, "exec #{node} #{Support.shell_quote(protocol)}")
  File.ln_s!(entry, installed)

  guarded_path = System.fetch_env!("PATH")
  System.put_env("PATH", bin)
  cold_config = Map.delete(config, :db)
  fresh_base = Path.join(base, "fresh")
  fresh = %{cold_config | base_dir: fresh_base}
  refute System.find_executable("claude")

  assert {:error, {:no_harness_cli, missing}} = Gateway.preflight(fresh)
  assert missing =~ "no usable harness CLI is installed"
  assert missing =~ "ensure it is on PATH"
  refute File.exists?(Path.join(fresh_base, "state.db"))

  write_executable.(path_cli, "echo '2.1.337 (Claude Code)'")
  assert {:ok, [:claude]} = Gateway.preflight(fresh)
  File.rm!(path_cli)
  refute File.exists?(Path.join(fresh_base, "state.db"))

  codex = Path.join(bin, "codex")
  write_executable.(codex, "echo 'codex-cli 1.2.3'")
  assert {:ok, [:codex]} = Gateway.preflight(fresh)

  assert %{default_harness: :codex, default_model: codex_model} =
           Tightbeam.Application.apply_installed_defaults(fresh, [:codex])

  assert codex_model == Tightbeam.Harness.Codex.default_model()
  File.rm!(codex)

  # The installed launch path works without a standalone Claude on PATH.
  write_executable.(bundled_cli, "echo '2.1.337 (Claude Code)'")
  assert {:ok, [:claude]} = Gateway.preflight(cold_config)

  assert {:ok, %{bin: ^bundled_cli, version: "2.1.337"}} =
           Placement.harness_binary_probe(:claude, cold_config)

  assert %{binary: :runnable, adapter: :present} =
           config
           |> Readiness.summary(:no_fixture_catalog)
           |> Map.fetch!(:harnesses)
           |> Enum.find(&(&1.harness == "claude"))

  # The same adapter override used by launch also makes this install visible.
  File.rm!(installed)
  override_target = Map.put(cold_config, :harness_target_overrides, %{adapter_binary: entry})
  assert {:ok, [:claude]} = Gateway.preflight(override_target)

  assert %{binary: :runnable, adapter: :present} =
           override_target
           |> Map.put(:db, db)
           |> Readiness.summary(:no_fixture_catalog)
           |> Map.fetch!(:harnesses)
           |> Enum.find(&(&1.harness == "claude"))

  File.ln_s!(entry, installed)

  write_executable.(path_cli, "echo '2.1.337 (Claude Code)'")

  missing_override =
    put_in(override_target.harness_target_overrides.adapter_binary, entry <> ".missing")

  assert_raise RuntimeError, ~r/claude_cli_unready/, fn ->
    Gateway.preflight(missing_override)
  end

  old = Path.join(base, "old-claude")
  write_executable.(old, "echo '2.1.207 (Claude Code)'")

  System.put_env("CLAUDE_CODE_EXECUTABLE", old)

  assert_raise RuntimeError,
               ~r/CLAUDE_CODE_EXECUTABLE override reports 2.1.207.*2.1.328 or newer/,
               fn ->
                 Gateway.preflight(cold_config)
               end

  System.delete_env("CLAUDE_CODE_EXECUTABLE")

  # Preflight has no database owner parameter. It uses the same stored
  # host-local toolchain and executable override that the running summary uses.
  assert {:ok, _} = Placement.set_toolchain_dirs(db, "testhost", [bin], "test")

  assert {:ok, _} =
           Placement.set_env_overlay(
             db,
             "testhost",
             "claude",
             "CLAUDE_CODE_EXECUTABLE",
             "./old-claude",
             "test"
           )

  write_executable.(codex, "echo 'codex-cli 1.2.3'")
  assert {:ok, [:codex]} = Gateway.preflight(cold_config)

  summary = Readiness.summary(config, :no_fixture_catalog)

  assert %{binary: {:broken, %{message: denied}}} =
           Enum.find(summary.harnesses, &(&1.harness == "claude"))

  assert denied =~ "CLAUDE_CODE_EXECUTABLE override reports 2.1.207"
  assert Enum.any?(Readiness.render(summary, config), &(&1 =~ denied))
  Placement.unset_env_overlay(db, "testhost", "claude", "CLAUDE_CODE_EXECUTABLE")
  File.rm!(codex)

  # Check the registered toolchain even when ambient PATH cannot find Node.
  System.put_env("PATH", "")
  assert {:ok, [:claude]} = Gateway.preflight(cold_config)
  System.put_env("PATH", bin)

  children = Gateway.children(%{config | port: 0})
  {AdapterCoordinator, opts} = Enum.find(children, &match?({AdapterCoordinator, _}, &1))

  write_executable.(path_cli, "echo '2.1.207 (Claude Code)'")
  write_executable.(bundled_cli, "echo '2.1.207 (Claude Code)'")

  {:ok, supervisor} =
    DynamicSupervisor.start_link(strategy: :one_for_one, name: Tightbeam.AdapterSupervisor)

  {:ok, coordinator} = AdapterCoordinator.start_link(opts)
  key = {:claude, "shared", "testhost"}

  try do
    assert {:error, {:launch_refused, %{code: "claude_cli_unready", message: message}}} =
             AdapterCoordinator.adapter_for(coordinator, key)

    assert message =~ "bundled Claude Code executable reports 2.1.207"
    assert AdapterCoordinator.harness_processes(coordinator) == []
    refute File.exists?(observed_cli)

    # Historical managed pins can boot to the installer with a usable
    # standalone CLI. Running readiness still requires the current pin.
    write_executable.(path_cli, "echo '2.1.337 (Claude Code)'")
    reconcile = "must be reconciled to #{Claude.adapter_version()}"

    for version <- ~w(0.59.0 0.66.0 0.73.0 0.79.0 0.81.0 0.102.0) do
      File.write!(manifest, manifest_contents.(version))
      assert {:ok, [:claude]} = Gateway.preflight(cold_config)

      assert {:error, %{code: "claude_cli_unready", message: upgrade}} =
               Placement.harness_binary_probe(:claude, cold_config)

      assert upgrade =~ reconcile
    end

    File.write!(manifest, manifest_contents.("0.99.0"))

    assert_raise RuntimeError, ~r/claude_cli_unready.*must be reconciled/, fn ->
      Gateway.preflight(cold_config)
    end

    File.write!(manifest, manifest_contents.("0.79.0"))
    alternate = Path.join(base, "alternate-acp")
    File.mkdir_p!(alternate)
    File.write!(Path.join(alternate, "package.json"), manifest_contents.("0.66.0"))
    alternate_entry = Path.join(alternate, "entry")
    write_executable.(alternate_entry, "exit 0")
    File.rm!(installed)
    File.ln_s!(alternate_entry, installed)

    assert_raise RuntimeError, ~r/claude_cli_unready.*must be reconciled/, fn ->
      Gateway.preflight(cold_config)
    end

    File.rm!(installed)
    File.ln_s!(entry, installed)

    assert_raise RuntimeError, ~r/claude_cli_unready.*must be reconciled/, fn ->
      Gateway.preflight(override_target)
    end

    assert {:error, {:launch_refused, %{code: "claude_cli_unready", message: upgrade}}} =
             AdapterCoordinator.adapter_for(coordinator, key)

    assert upgrade =~ reconcile
    assert AdapterCoordinator.harness_processes(coordinator) == []
    refute File.exists?(observed_cli)

    System.put_env("CLAUDE_CODE_EXECUTABLE", old)

    assert_raise RuntimeError, ~r/CLAUDE_CODE_EXECUTABLE override reports 2.1.207/, fn ->
      Gateway.preflight(cold_config)
    end

    System.delete_env("CLAUDE_CODE_EXECUTABLE")
    assert {:ok, _} = Placement.set_toolchain_dirs(db, "testhost", [], "test")
    File.rm!(path_cli)
    write_executable.(bundled_cli, "echo '2.1.280 (Claude Code)'")

    assert_raise RuntimeError, ~r/claude_cli_unready.*must be reconciled/, fn ->
      Gateway.preflight(cold_config)
    end

    for version <- ~w(0.81.0 0.102.0) do
      File.write!(manifest, manifest_contents.(version))
      assert {:ok, [:claude]} = Gateway.preflight(cold_config)
    end

    assert_raise RuntimeError, ~r/claude_cli_unready.*must be reconciled/, fn ->
      Gateway.preflight(override_target)
    end

    target = %{
      host_name: "testhost",
      host_config: %{ssh: nil, base_dir: base},
      sh: fn ["/bin/sh", "-c", command] ->
        assert command =~ "#{Claude.install_package()}@#{Claude.adapter_version()}"
        File.write!(manifest, manifest_contents.(Claude.adapter_version()))
        write_executable.(bundled_cli, "echo '2.1.337 (Claude Code)'")
        {"fixture upgraded managed package", 0}
      end
    }

    assert {:ok, "deployed adapters"} =
             Tightbeam.Spinup.ensure_adapter(target, Claude, installed,
               verify_version: Claude.adapter_version()
             )

    assert {:ok, [:claude]} = Gateway.preflight(cold_config)

    assert {:ok, %{bin: ^bundled_cli, version: "2.1.337"}} =
             Placement.harness_binary_probe(:claude, cold_config)

    write_executable.(path_cli, "echo '2.1.337 (Claude Code)'")
    assert {:ok, _} = Placement.set_toolchain_dirs(db, "testhost", [bin], "test")
    System.put_env("PATH", guarded_path)
    assert {:ok, adapter, _generation} = AdapterCoordinator.adapter_for(coordinator, key)
    assert is_pid(Tightbeam.Acp.Adapter.conn(adapter))
    assert File.read!(observed_cli) == path_cli
  after
    GenServer.stop(coordinator)
    Supervisor.stop(supervisor)
  end
end)

IO.puts("guarded-gateway-claude-cli: ok")
