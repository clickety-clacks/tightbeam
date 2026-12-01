defmodule Tightbeam.RecoveryProbeStdinTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{Credentials, DB, Harness, Homes, Placement}
  alias Tightbeam.Harness.{Claude, ClaudeCli, Support}

  @codex_help ~w(--ephemeral --ignore-user-config --ignore-rules --skip-git-repo-check -C -m -s -c
                 --disable --output-schema --json)
  @codex_features ~w(shell_tool unified_exec code_mode_host multi_agent apps plugins hooks
                     browser_use browser_use_external computer_use in_app_browser image_generation
                     view_image sleep_tool goals tool_suggest skill_search memories
                     workspace_dependencies skill_mcp_dependency_install)
  @claude_help ~w(-p --tools --model --safe-mode --strict-mcp-config --no-session-persistence
                  --output-format)

  setup do
    db = :"recovery_probe_stdin_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    {:ok, db: db}
  end

  # Every CLI call reads standard input to end of file before answering, as
  # `codex exec` does. The check call also fails unless that input is empty.
  defp fake_cli!(dir, name, help, features, version \\ "2.1.322", request \\ ":") do
    path = Path.join(dir, name)

    File.write!(path, """
    #!/bin/sh
    input=$(cat)
    [ -z "$input" ] || { echo "unexpected stdin" >&2; exit 9; }
    case "$1 $2" in
      "--version ") echo "#{version} (Claude Code)" ;;
      "exec --help"|"--help ") echo "#{Enum.join(help, " ")}" ;;
      "features list") echo "#{Enum.join(features, " ")}" ;;
      *) printf '%s\\n' "$@" > "$0.called"; #{request} ;;
    esac
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp fake_ssh!(dir, warning \\ "", login_env \\ []) do
    # Like ssh: skip the options and host, give the rest to a shell, keep stdin open.
    path = Path.join(dir, "ssh")
    warning = if warning == "", do: "", else: warning <> "\n"

    login_env =
      Enum.map_join(login_env, "\n", fn {name, value} ->
        "export #{name}=#{Support.shell_quote(value)}"
      end)

    File.write!(path, """
    #!/bin/sh
    printf %s #{Support.shell_quote(warning)} >&2
    while [ "$1" = "-o" ]; do shift 2; done
    shift
    #{login_env}
    exec sh -c "$*"
    """)

    File.chmod!(path, 0o755)
  end

  defp run(ctx, harness, binary, ssh, timeout_ms) do
    dir = ctx.tmp_dir
    host = "stdinhost"
    assert {:ok, _} = Placement.register_host(ctx.db, host, %{ssh: ssh, base_dir: dir})

    pin_name = if harness == "codex", do: "CODEX_PATH", else: "CLAUDE_CODE_EXECUTABLE"

    if binary do
      assert {:ok, _} = Placement.set_env_overlay(ctx.db, host, harness, pin_name, binary, "test")
    end

    route = %{
      "harness" => harness,
      "host" => host,
      "model" => "fixture-model",
      "sharedAccount" => "shared"
    }

    started = System.monotonic_time(:millisecond)
    result = Harness.run_recovery_probe(dir, ctx.db, route, timeout_ms)
    {result, System.monotonic_time(:millisecond) - started}
  end

  @tag :tmp_dir
  test "a Codex check uses real Node and finishes when the CLI waits for end of input", ctx do
    File.ln_s!(real_node!(), Path.join(ctx.tmp_dir, "node"))
    with_fixture_path(ctx.tmp_dir)

    binary = fake_cli!(ctx.tmp_dir, "codex", @codex_help, @codex_features)
    assert {{:succeeded, nil}, elapsed} = run(ctx, "codex", binary, nil, 20_000)
    assert elapsed < 15_000
    assert File.read!(binary <> ".called") =~ "-m\nfixture-model\n-s\nread-only\n"
  end

  test "recovery capability follows the registered adapter and requires a complete shared route" do
    route = %{
      "harness" => "codex",
      "host" => "stdinhost",
      "model" => "m",
      "sharedAccount" => "shared"
    }

    assert Harness.recovery_probe_supported?(route)
    assert Harness.recovery_probe_supported?(%{route | "harness" => "claude"})
    assert Harness.recovery_probe_harnesses(:openai) == ["codex"]
    assert Harness.recovery_probe_harnesses(:anthropic) == ["claude"]
    assert Harness.recovery_probe_harnesses(:opencode_go) == []

    for unsupported <- [
          %{route | "harness" => "pi"},
          %{route | "harness" => "unknown"},
          %{route | "host" => ""},
          %{route | "sharedAccount" => "other"},
          Map.delete(route, "model")
        ] do
      refute Harness.recovery_probe_supported?(unsupported)

      assert {:uncheckable, "the constituent route cannot be resolved"} =
               Harness.run_recovery_probe("unused", :unused_db, unsupported, 1_000)
    end
  end

  @tag :tmp_dir
  test "Codex probe failure is bounded and a spent deadline is inconclusive", ctx do
    with_fixture_path(ctx.tmp_dir)
    over_limit = String.duplicate("x", 600)

    binary =
      fake_cli!(
        ctx.tmp_dir,
        "codex",
        @codex_help,
        @codex_features,
        "fixture version",
        "printf '%s' '#{over_limit}' >&2; exit 17"
      )

    assert {{:inconclusive, "recovery check timed out during binary selection"}, _} =
             run(ctx, "codex", binary, nil, 0)

    refute File.exists?(binary <> ".called")

    assert {{:failed, excerpt}, _} = run(ctx, "codex", binary, nil, 20_000)
    assert excerpt == String.duplicate("x", 512)
  end

  @tag :tmp_dir
  test "SSH recovery resolves Node with the target host's login PATH and HOME", ctx do
    remote_bin = Path.join(ctx.tmp_dir, "remote-bin")
    remote_home = Path.join(ctx.tmp_dir, "remote-home")
    File.mkdir_p!(remote_bin)
    File.mkdir_p!(remote_home)
    shim = Path.join(remote_bin, "node")
    marker = Path.join(ctx.tmp_dir, "shim-ran")

    File.write!(shim, """
    #!/bin/sh
    [ "$HOME" = #{Support.shell_quote(remote_home)} ] || exit 1
    printf '%s\\n' "$1" >> #{Support.shell_quote(marker)}
    exec #{Support.shell_quote(real_node!())} "$@"
    """)

    File.chmod!(shim, 0o755)

    fake_ssh!(ctx.tmp_dir, "", [
      {"HOME", remote_home},
      {"PATH", remote_bin <> ":" <> System.fetch_env!("PATH")}
    ])

    with_fixture_path(ctx.tmp_dir)

    fake_claude_adapter!(ctx.tmp_dir)
    binary = fake_cli!(ctx.tmp_dir, "claude", @claude_help, [])
    assert {{:succeeded, nil}, _} = run(ctx, "claude", binary, "fixture@remote", 20_000)
    assert File.read!(marker) == "-p\n"
    assert File.exists?(binary <> ".called")
  end

  @tag :tmp_dir
  test "recovery distinguishes missing Node from an unavailable harness CLI", ctx do
    binary = fake_cli!(ctx.tmp_dir, "codex", @codex_help, @codex_features)
    with_path(ctx.tmp_dir)

    assert {{:uncheckable, "Node.js is unavailable for the recovery check"}, _} =
             run(ctx, "codex", binary, nil, 20_000)

    refute File.exists?(binary <> ".called")
  end

  @tag :tmp_dir
  test "recovery rejects a Node executable that cannot run under the probe HOME", ctx do
    shim = Path.join(ctx.tmp_dir, "node")

    File.write!(shim, """
    #!/bin/sh
    [ "$HOME" = #{Support.shell_quote(System.fetch_env!("HOME"))} ] || exit 1
    printf '%s\\n' #{Support.shell_quote(shim)}
    """)

    File.chmod!(shim, 0o755)
    with_fixture_path(ctx.tmp_dir)

    binary = fake_cli!(ctx.tmp_dir, "codex", @codex_help, @codex_features)

    assert {{:uncheckable, "Node.js is unavailable for the recovery check"}, _} =
             run(ctx, "codex", binary, nil, 20_000)

    refute File.exists?(binary <> ".called")
  end

  @tag :tmp_dir
  test "a Claude check still succeeds with no stdin", ctx do
    fake_claude_adapter!(ctx.tmp_dir)
    binary = fake_cli!(ctx.tmp_dir, "claude", @claude_help, [])
    assert {{:succeeded, nil}, _} = run(ctx, "claude", binary, nil, 20_000)
    assert File.read!(binary <> ".called") =~ "--model\nfixture-model\n--safe-mode\n"
  end

  @tag :tmp_dir
  test "Claude injects a key only for its stored API-key kind", ctx do
    fake_claude_adapter!(ctx.tmp_dir)
    home = Homes.home_path(ctx.tmp_dir, "stdinhost", :claude)
    metadata = Path.join(home, ".tightbeam/credential.json")
    File.mkdir_p!(Path.dirname(metadata))
    File.write!(Path.join(home, ".credentials.json"), "fixture-key")
    File.write!(metadata, JSON.encode!(%{kind: "api_key"}))

    server = Credentials.server("stdinhost")
    start_supervised!({Credentials, name: server, base_dir: ctx.tmp_dir, machine: "stdinhost"})
    assert Credentials.kind(:anthropic, server) == :api_key

    binary =
      fake_cli!(
        ctx.tmp_dir,
        "claude",
        @claude_help,
        [],
        "2.1.322",
        ~S([ "$CLAUDE_CONFIG_DIR" = "$HOME" ] && [ "$ANTHROPIC_API_KEY" = "fixture-key" ])
      )

    assert {{:succeeded, nil}, _} = run(ctx, "claude", binary, nil, 20_000)

    File.write!(metadata, JSON.encode!(%{kind: "subscription"}))
    assert Credentials.kind(:anthropic, server) == :subscription
    assert {{:failed, ""}, _} = run(ctx, "claude", binary, nil, 20_000)
  end

  @tag :tmp_dir
  test "Claude launch and recovery select the same PATH CLI when the bundle is obsolete", ctx do
    bundle = fake_claude_adapter!(ctx.tmp_dir, "2.1.207")
    path_cli = fake_cli!(ctx.tmp_dir, "claude", @claude_help, [])
    configure_claude_toolchain!(ctx)

    selected = launch_executable!(ctx)
    assert selected == path_cli
    assert {{:succeeded, nil}, _} = run(ctx, "claude", nil, nil, 20_000)
    assert File.exists?(selected <> ".called")
    refute File.exists?(bundle <> ".called")
  end

  @tag :tmp_dir
  test "Claude launch and recovery select the same bundle when the PATH CLI is obsolete", ctx do
    bundle = fake_claude_adapter!(ctx.tmp_dir)
    path_cli = fake_cli!(ctx.tmp_dir, "claude", @claude_help, [], "2.1.207")
    configure_claude_toolchain!(ctx)

    selected = launch_executable!(ctx)
    assert selected == bundle
    assert {{:succeeded, nil}, _} = run(ctx, "claude", nil, nil, 20_000)
    assert File.exists?(selected <> ".called")
    refute File.exists?(path_cli <> ".called")
  end

  @tag :tmp_dir
  test "Claude recovery honors an inherited override containing spaces", ctx do
    fake_claude_adapter!(ctx.tmp_dir)
    binary = fake_cli!(ctx.tmp_dir, "custom claude", @claude_help, [])
    with_claude_override(binary)
    assert {{:succeeded, nil}, _} = run(ctx, "claude", nil, nil, 20_000)
  end

  @tag :tmp_dir
  test "Claude recovery reads JSON separately from SSH warnings", ctx do
    fake_ssh!(ctx.tmp_dir, "fixture SSH warning")
    with_fixture_path(ctx.tmp_dir)
    fake_claude_adapter!(ctx.tmp_dir)
    binary = fake_cli!(ctx.tmp_dir, "custom claude", @claude_help, [])
    assert {{:succeeded, nil}, _} = run(ctx, "claude", binary, "fixture@remote", 20_000)
    assert File.exists?(binary <> ".called")
  end

  @tag :tmp_dir
  test "a remote Codex check gets no stdin through ssh", ctx do
    fake_ssh!(ctx.tmp_dir)
    binary = fake_cli!(ctx.tmp_dir, "codex", @codex_help, @codex_features)
    with_fixture_path(ctx.tmp_dir)

    assert {{:succeeded, nil}, elapsed} = run(ctx, "codex", binary, "fixture@remote", 20_000)
    assert elapsed < 15_000
  end

  defp fake_claude_adapter!(dir, version \\ "2.1.280") do
    root = Path.join(dir, "adapters")
    package = Path.join(root, "node_modules/@agentclientprotocol/claude-agent-acp")
    adapter = Claude.installed_adapter(root)
    File.mkdir_p!(Path.join(package, "dist"))
    File.mkdir_p!(Path.dirname(adapter))
    entry = fake_cli!(package, "cli", [], [])
    File.ln_s!(entry, adapter)

    File.write!(
      Path.join(package, "package.json"),
      JSON.encode!(%{
        name: Claude.install_package(),
        version: Claude.adapter_version(),
        type: "module"
      })
    )

    bundle = fake_cli!(package, "bundled-claude", @claude_help, [], version)

    File.write!(Path.join(package, "dist/acp-agent.js"), """
    export function claudeCliPath() {
      return #{JSON.encode!(bundle)};
    }
    """)

    bundle
  end

  defp configure_claude_toolchain!(ctx) do
    assert {:ok, _} =
             Placement.register_host(ctx.db, "stdinhost", %{ssh: nil, base_dir: ctx.tmp_dir})

    node_dir = Path.dirname(real_node!())

    assert {:ok, _} =
             Placement.set_toolchain_dirs(ctx.db, "stdinhost", [ctx.tmp_dir, node_dir], "test")

    with_claude_override(nil)
  end

  defp real_node! do
    {node, 0} = System.cmd("node", ["-p", "process.execPath"])
    String.trim(node)
  end

  defp launch_executable!(ctx) do
    path = Placement.toolchain_path_preview(%{base_dir: ctx.tmp_dir, db: ctx.db}, "stdinhost")
    adapter = Claude.installed_adapter(Path.join(ctx.tmp_dir, "adapters"))
    opts = [cmd: [adapter], cwd: ctx.tmp_dir, env: [{"PATH", path}]]

    assert {:ok, launch_opts} =
             ClaudeCli.prepare_launch(opts, "stdinhost", &Support.system_cmd_out/1)

    {"CLAUDE_CODE_EXECUTABLE", executable} =
      List.keyfind(launch_opts[:env], "CLAUDE_CODE_EXECUTABLE", 0)

    executable
  end

  defp with_fixture_path(dir) do
    with_path(dir <> ":" <> System.fetch_env!("PATH"))
  end

  defp with_path(fixture_path) do
    path = System.fetch_env!("PATH")
    System.put_env("PATH", fixture_path)
    on_exit(fn -> System.put_env("PATH", path) end)
  end

  defp with_claude_override(value) do
    env = "CLAUDE_CODE_EXECUTABLE"
    previous = System.get_env(env)
    set_override(env, value)
    on_exit(fn -> set_override(env, previous) end)
  end

  defp set_override(name, nil), do: System.delete_env(name)
  defp set_override(name, value), do: System.put_env(name, value)
end
