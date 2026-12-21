defmodule Tightbeam.RecoveryProbeStdinTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{Credentials, DB, Placement}
  alias Tightbeam.Harness.{Claude, ClaudeCli, RecoveryProbe, Support}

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
  defp fake_cli!(
         dir,
         name,
         help,
         features,
         version \\ "2.1.337",
         prompt_command \\ ~S(touch "$0.called")
       ) do
    path = Path.join(dir, name)

    File.write!(path, """
    #!/bin/sh
    input=$(cat)
    [ -z "$input" ] || { echo "unexpected stdin" >&2; exit 9; }
    case "$1 $2" in
      "--version ") echo "#{version} (Claude Code)" ;;
      "exec --help"|"--help ") echo "#{Enum.join(help, " ")}" ;;
      "features list") echo "#{Enum.join(features, " ")}" ;;
      *) #{prompt_command} ;;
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

    if harness == "claude" do
      path = Credentials.credential_path(dir, host, :anthropic)
      File.mkdir_p!(Path.dirname(path))

      File.write!(
        path,
        JSON.encode!(%{claudeAiOauth: %{accessToken: "synthetic-probe-token"}})
      )
    end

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
    result = RecoveryProbe.run_route(dir, ctx.db, route, timeout_ms)
    {result, System.monotonic_time(:millisecond) - started}
  end

  @tag :tmp_dir
  test "Claude recovery records the JSON error even when the result subtype says success", ctx do
    File.ln_s!(real_node!(), Path.join(ctx.tmp_dir, "node"))
    with_fixture_path(ctx.tmp_dir)
    fake_claude_adapter!(ctx.tmp_dir)

    error = "Failed to authenticate: OAuth session expired and could not be refreshed"
    result = JSON.encode!(%{type: "result", subtype: "success", is_error: true, result: error})
    prompt_command = "printf '%s\\n' #{Support.shell_quote(result)}; exit 1"
    binary = fake_cli!(ctx.tmp_dir, "claude", @claude_help, [], "2.1.337", prompt_command)

    assert {{:failed, ^error}, _} = run(ctx, "claude", binary, nil, 20_000)
  end

  @tag :tmp_dir
  test "a legacy Codex API-key route retries with a model from the platform catalog", ctx do
    File.ln_s!(real_node!(), Path.join(ctx.tmp_dir, "node"))
    with_fixture_path(ctx.tmp_dir)

    host = "stdinhost"
    auth = Credentials.credential_path(ctx.tmp_dir, host, :openai)
    metadata = Credentials.metadata_path(ctx.tmp_dir, host, :openai, "shared")
    File.mkdir_p!(Path.dirname(metadata))
    File.write!(auth, JSON.encode!(%{"OPENAI_API_KEY" => "synthetic-api-key"}))
    File.write!(metadata, JSON.encode!(%{"kind" => "api_key", "onboarded" => true}))

    server = Credentials.server(host)
    start_supervised!({Credentials, name: server, base_dir: ctx.tmp_dir, machine: host})
    assert Credentials.kind(:openai, server) == :api_key

    curl = Path.join(ctx.tmp_dir, "curl")
    File.write!(curl, """
    #!/bin/sh
    [ "$1" = "--disable" ] || exit 9
    case "$*" in
      *"synthetic-api-key"*) exit 9 ;;
    esac
    IFS= read -r header
    [ "$header" = "Authorization: Bearer synthetic-api-key" ] || exit 9
    case "$*" in
      *"/v1/models") printf '%s\\n' '{"data":[{"id":"offered-model"}]}' 200 ;;
      *) exit 9 ;;
    esac
    """)
    File.chmod!(curl, 0o755)

    error =
      "unexpected status 404 Not Found: " <>
        "The model `fixture-model` does not exist or you do not have access to it., " <>
        "url: https://api.openai.com/v1/responses, request id: req_fixture"

    event = JSON.encode!(%{type: "turn.failed", error: %{message: error}})

    prompt_command = """
    case " $* " in
      *" -m fixture-model "*) printf '%s\\n' #{Support.shell_quote(event)}; exit 1 ;;
      *" -m offered-model "*) exit 0 ;;
      *) exit 9 ;;
    esac
    """

    binary =
      fake_cli!(ctx.tmp_dir, "codex", @codex_help, @codex_features, "0.145.0", prompt_command)

    assert {{:succeeded, nil}, _} = run(ctx, "codex", binary, nil, 20_000)

    refute RecoveryProbe.model_not_offered?(
             "unexpected status 404 Not Found: Unknown endpoint, url: https://api.openai.com/v1/responses"
           )
  end

  @tag :tmp_dir
  test "a Codex check uses real Node and finishes when the CLI waits for end of input", ctx do
    File.ln_s!(real_node!(), Path.join(ctx.tmp_dir, "node"))
    with_fixture_path(ctx.tmp_dir)

    binary = fake_cli!(ctx.tmp_dir, "codex", @codex_help, @codex_features)
    assert {{:succeeded, nil}, elapsed} = run(ctx, "codex", binary, nil, 20_000)
    assert elapsed < 15_000
  end

  for ssh <- [nil, "fixture@remote"] do
    @tag :tmp_dir
    test "Codex recovery runs the engine sessions launch, ssh: #{inspect(ssh)}", ctx do
      if unquote(ssh), do: fake_ssh!(ctx.tmp_dir)
      bundled = fake_codex_adapter!(ctx.tmp_dir)
      on_path = fake_cli!(ctx.tmp_dir, "codex", @codex_help, @codex_features)
      with_fixture_path(ctx.tmp_dir)
      with_env("CODEX_PATH", nil)

      assert {{:succeeded, nil}, _} = run(ctx, "codex", nil, unquote(ssh), 20_000)
      assert File.exists?(bundled <> ".called")
      refute File.exists?(on_path <> ".called")
      File.rm!(bundled <> ".called")

      inherited = fake_cli!(ctx.tmp_dir, "inherited codex", @codex_help, @codex_features)
      with_env("CODEX_PATH", inherited)
      assert {{:succeeded, nil}, _} = run(ctx, "codex", nil, unquote(ssh), 20_000)
      assert File.exists?(inherited <> ".called")
      File.rm!(inherited <> ".called")

      set = fake_cli!(ctx.tmp_dir, "set-codex", @codex_help, @codex_features)
      assert {{:succeeded, nil}, _} = run(ctx, "codex", set, unquote(ssh), 20_000)
      assert File.exists?(set <> ".called")

      for other <- [bundled, on_path, inherited], do: refute(File.exists?(other <> ".called"))
    end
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
    expected_resolutions = if :os.type() == {:unix, :darwin}, do: "-p\n-p\n", else: "-p\n"
    assert File.read!(marker) == expected_resolutions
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

  defp fake_codex_adapter!(dir) do
    modules = Path.join(dir, "adapters/node_modules")
    entry = Path.join(modules, "@agentclientprotocol/codex-acp/dist/index.js")
    engine = Path.join(modules, "@openai/codex/bin/codex.js")
    adapter = Path.join(modules, ".bin/codex-acp")
    for path <- [entry, engine, adapter], do: File.mkdir_p!(Path.dirname(path))
    File.write!(entry, "")
    File.ln_s!(entry, adapter)

    File.write!(engine, """
    const fs = require("node:fs");
    const args = process.argv.slice(2);
    if (args[1] === "--help") console.log(#{JSON.encode!(Enum.join(@codex_help, " "))});
    else if (args[0] === "features") console.log(#{JSON.encode!(Enum.join(@codex_features, " "))});
    else fs.writeFileSync(__filename + ".called", "");
    """)

    engine
  end

  defp fake_claude_adapter!(dir, version \\ "2.1.337") do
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

    File.write!(Path.join(package, "dist/claude-cli.js"), """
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

  defp with_claude_override(value), do: with_env("CLAUDE_CODE_EXECUTABLE", value)

  defp with_env(env, value) do
    previous = System.get_env(env)
    set_override(env, value)
    on_exit(fn -> set_override(env, previous) end)
  end

  defp set_override(name, nil), do: System.delete_env(name)
  defp set_override(name, value), do: System.put_env(name, value)
end
