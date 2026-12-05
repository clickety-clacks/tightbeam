defmodule Tightbeam.CodexCliSelectionTest do
  use ExUnit.Case, async: true

  alias Tightbeam.{Credentials, DB, Placement, Schema}
  alias Tightbeam.Harness.{Codex, CodexCli}

  @tag :tmp_dir
  test "launch and readiness execute the same explicit, PATH or bundled engine", %{tmp_dir: dir} do
    {adapter, bundle, native, pinned, blank_bin, broken_bin} = fixture!(dir)
    node = node_bin!(dir)

    for {bin, override, selected, version} <- [
          {dir, nil, native, "0.201.0"},
          {dir, pinned, pinned, "0.202.0"},
          {dir, "", bundle, "0.200.0"},
          {blank_bin, nil, bundle, "0.200.0"},
          {broken_bin, nil, bundle, "0.200.0"}
        ] do
      marker = Path.join(dir, "engine-invocation")
      env = [{"PATH", bin <> ":" <> node}, {"CODEX_PATH", override}, {"CODEX_MARKER", marker}]
      target = target(adapter, dir, env)

      assert {:ok, %{bin: ^selected, version: "codex-cli " <> ^version}} = Codex.probe_cli(target)
      assert JSON.decode!(File.read!(marker)) == [selected, "--version"]

      File.rm!(marker)
      [command | args] = CodexCli.launch_command(adapter, false, override == "")
      assert System.cmd(command, args, env: env) == {"", 0}
      assert JSON.decode!(File.read!(marker)) == [selected, "app-server"]

      # SSH joins these words and lets the target shell parse them.
      File.rm!(marker)
      remote = Enum.join(CodexCli.launch_command(adapter, true), " ")
      remote = if override == "", do: "CODEX_PATH='' " <> remote, else: remote
      assert System.cmd("/bin/sh", ["-c", remote], env: env) == {"", 0}
      assert JSON.decode!(File.read!(marker)) == [selected, "app-server"]
      File.rm!(marker)
    end

    File.rm!(bundle)
    env = [{"PATH", blank_bin <> ":" <> node}, {"CODEX_PATH", ""}]
    assert {:error, {:exec_failed, detail}} = Codex.probe_cli(target(adapter, dir, env))
    assert detail =~ "bundled Codex executable could not be resolved"

    File.write!(bundle, ~s|console.error("bundle is broken"); process.exit(3);|)
    assert {:error, {:exec_failed, detail}} = Codex.probe_cli(target(adapter, dir, env))
    assert detail =~ "bundle is broken"

    missing = Path.join(dir, "missing")
    env = [{"PATH", dir <> ":" <> node}, {"CODEX_PATH", missing}]
    [command | args] = CodexCli.launch_command(adapter, false)
    assert {"", 127} = System.cmd(command, args, env: env)
    assert {:error, {:exec_failed, _}} = Codex.probe_cli(target(adapter, dir, env))
  end

  @tag :tmp_dir
  test "readiness reuses the discovered PATH version", %{tmp_dir: dir} do
    {adapter, _, native, _, _, _} = fixture!(dir)
    node = node_bin!(dir)
    marker = Path.join(dir, "engine-invocation")
    version_calls = Path.join(dir, "version-calls")

    env = [
      {"PATH", dir <> ":" <> node},
      {"CODEX_PATH", nil},
      {"CODEX_MARKER", marker},
      {"CODEX_VERSION_CALLS", version_calls}
    ]

    assert {:ok, %{bin: ^native, version: "codex-cli 0.201.0"}} =
             Codex.probe_cli(target(adapter, dir, env))

    assert File.read!(version_calls) == native <> "\n"
    assert JSON.decode!(File.read!(marker)) == [native, "--version"]
  end

  @tag :tmp_dir
  test "immediate PATH failure leaves time for bundled readiness at the production budget", %{
    tmp_dir: dir
  } do
    {adapter, bundle, _, _, _, broken_bin} = fixture!(dir)
    node = node_bin!(dir)
    marker = Path.join(dir, "engine-invocation")
    env = [{"PATH", broken_bin <> ":" <> node}, {"CODEX_PATH", nil}, {"CODEX_MARKER", marker}]
    target = target(adapter, dir, env, 2_000)
    test_pid = self()

    probe = %{
      target
      | run: fn argv ->
          [script | _] = Enum.reverse(argv)
          send(test_pid, {:probe_script, script, System.monotonic_time(:millisecond)})
          target.run.(argv)
        end
    }

    started_at = System.monotonic_time(:millisecond)
    assert {:ok, %{bin: ^bundle, version: "codex-cli 0.200.0"}} = Codex.probe_cli(probe)
    assert JSON.decode!(File.read!(marker)) == [bundle, "--version"]
    assert_received {:probe_script, discovery, _}
    assert discovery =~ "tightbeam_codex_discovery_timeout=1200"
    assert_received {:probe_script, fallback, entered_at}

    # Time consumed before the fallback runner starts bounds how much could
    # already have elapsed when its child timeout was computed.
    minimum = min(1_200, max(2_000 - (entered_at - started_at) - 200, 1))
    assert bundle_timeout!(fallback) in minimum..1_200
  end

  test "late discovery reduces the bundled version allowance within the same budget" do
    test_pid = self()
    discovery_delay = 900

    probe = %{
      cwd: File.cwd!(),
      timeout: 2_000,
      run: fn argv ->
        [script | _] = Enum.reverse(argv)

        if String.contains?(script, "tightbeam_codex_discovery_timeout=1200") do
          Process.sleep(discovery_delay)
          {"", 125}
        else
          send(test_pid, {:fallback_script, script})
          {"/fixture/bundle\ncodex-cli 0.200.0\n", 0}
        end
      end
    }

    assert {:ok, %{bin: "/fixture/bundle", version: "codex-cli 0.200.0"}} =
             CodexCli.probe("/fixture/adapter", probe, [])

    assert_received {:fallback_script, fallback}
    assert bundle_timeout!(fallback) in 1..(2_000 - discovery_delay - 200)
  end

  @tag :tmp_dir
  test "readiness falls back after discovery times out and bounds a stalled bundle", %{
    tmp_dir: dir
  } do
    {adapter, bundle, _, _, _, _} = fixture!(dir)
    node = node_bin!(dir)
    marker = Path.join(dir, "engine-invocation")

    stalled_path = [
      {"PATH", dir <> ":" <> node},
      {"CODEX_PATH", nil},
      {"CODEX_MARKER", marker},
      {"CODEX_NATIVE_VERSION_DELAY", "3000"}
    ]

    # Leave room for process startup in these fixtures. Each subprocess still
    # receives the production version limit.
    assert {:ok, %{bin: ^bundle, version: "codex-cli 0.200.0"}} =
             Codex.probe_cli(target(adapter, dir, stalled_path))

    assert JSON.decode!(File.read!(marker)) == [bundle, "--version"]

    stalled_bundle =
      stalled_path
      |> List.keyreplace("CODEX_PATH", 0, {"CODEX_PATH", ""})
      |> Kernel.++([{"CODEX_BUNDLE_VERSION_DELAY", "3000"}])

    assert {:error, {:exec_failed, detail}} =
             Codex.probe_cli(target(adapter, dir, stalled_bundle))

    assert detail =~ "bundled Codex executable failed to report its version"
  end

  test "readiness stops waiting when the command runner exceeds the probe budget" do
    probe = %{cwd: File.cwd!(), timeout: 20, run: fn _ -> Process.sleep(:infinity) end}

    assert {:error, {:exec_failed, "timed out after 20ms"}} =
             CodexCli.probe("/unused/adapter", probe, [])
  end

  @tag :tmp_dir
  test "catalogs use the selected native app-server and bundled client version", %{tmp_dir: dir} do
    {adapter, bundle, native, pinned, _, _} = fixture!(dir)
    host = Placement.local_host_name()
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    cli_bin = Path.join(dir, "bin")
    managed_bin = Path.join(dir, "adapters/node_modules/.bin")
    File.mkdir_p!(cli_bin)
    File.mkdir_p!(managed_bin)
    File.ln_s!(native, Path.join(cli_bin, "codex"))
    File.ln_s!(adapter, Path.join(managed_bin, "codex-acp"))

    auth = Credentials.credential_path(dir, host, :openai)
    File.mkdir_p!(Path.dirname(auth))
    File.write!(auth, ~s({"OPENAI_API_KEY":"synthetic","tokens":{"access_token":"synthetic"}}))

    # The provider route is synthetic; the native model-list program runs as emitted.
    executable!(Path.join(cli_bin, "curl"), ~S"""
    #!/bin/sh
    for arg do
      case "$arg" in
        https:*) printf '%s' "$arg" > "$CODEX_REQUEST" ;;
      esac
    done
    printf '{"models":[{"slug":"gpt-6-astra","display_name":"Astra","supported_reasoning_levels":[]}]}\n200 0.200.0\n'
    """)

    marker = Path.join(dir, "engine-invocation")
    request = Path.join(dir, "subscription-request")

    fixture_env = [
      {"PATH", cli_bin <> ":" <> node_bin!(dir)},
      {"CODEX_PATH", nil},
      {"CODEX_RPC", "1"},
      {"CODEX_MARKER", marker},
      {"CODEX_REQUEST", request}
    ]

    sh = fn [command | args] = argv ->
      if Enum.any?(argv, &String.contains?(&1, "api.openai.com/v1/models")) do
        {~s({"data":[{"id":"gpt-6-astra"}]}) <> "\n200", 0}
      else
        System.cmd(command, args, env: fixture_env)
      end
    end

    state = %{base_dir: dir, host_name: host, options: %{db: db, sh: sh}}

    for {override, selected, version} <- [
          {nil, native, "0.201.0"},
          {pinned, pinned, "0.202.0"},
          {"", bundle, "0.200.0"}
        ] do
      if override != nil do
        assert {:ok, _} =
                 Placement.set_env_overlay(db, host, "codex", "CODEX_PATH", override, "test")
      end

      assert {:ok, [%{family: "gpt-6-astra"}]} =
               Codex.fetch_catalog(Map.put(state, :credential_kind, :api_key))

      assert JSON.decode!(File.read!(marker)) == [selected, "app-server"]

      File.rm!(marker)

      assert {:ok, [%{family: "gpt-6-astra"}]} =
               Codex.fetch_catalog(Map.put(state, :credential_kind, :subscription))

      assert JSON.decode!(File.read!(marker)) == [selected, "--version"]
      assert File.read!(request) =~ "client_version=#{version}"
      File.rm!(request)
    end

    # Auto-discovery can fall back only after the PATH engine fails.
    assert %{removed: true} = Placement.unset_env_overlay(db, host, "codex", "CODEX_PATH")
    File.rm!(Path.join(cli_bin, "codex"))
    executable!(Path.join(cli_bin, "codex"), "#!/bin/sh\nexit 127\n")
    File.rm!(marker)

    assert {:ok, [%{family: "gpt-6-astra"}]} =
             Codex.fetch_catalog(Map.put(state, :credential_kind, :subscription))

    assert JSON.decode!(File.read!(marker)) == [bundle, "--version"]
    assert File.read!(request) =~ "client_version=0.200.0"
  end

  test "readiness refuses an unrecognized command runner result" do
    probe = %{
      cwd: File.cwd!(),
      timeout: 2_000,
      run: fn _ -> {:error, :fixture_transport} end
    }

    assert {:error, {:exec_failed, "could not execute the selected Codex CLI"}} =
             CodexCli.probe("/unused/adapter", probe, [])
  end

  defp bundle_timeout!(script) do
    assert [_, timeout] = Regex.run(~r/ report-path (\d+)$/m, script)
    String.to_integer(timeout)
  end

  defp target(adapter, cwd, env, timeout \\ 5_000) do
    %{
      adapter_binary: adapter,
      cwd: cwd,
      timeout: timeout,
      local_probe_env: fn names ->
        Enum.filter(env, fn {key, value} -> key in names and value end)
      end,
      run: fn [command | args] -> System.cmd(command, args, env: env) end
    }
  end

  defp node_bin!(dir) do
    bin = Path.join(dir, "node-only")
    File.mkdir!(bin)
    File.ln_s!(System.find_executable("node"), Path.join(bin, "node"))
    bin
  end

  defp fixture!(dir) do
    pkg = Path.join(dir, "adapter package")
    bundle = Path.join(pkg, "node_modules/@openai/codex/bin/codex.js")
    File.mkdir_p!(Path.dirname(bundle))
    File.write!(bundle, ~s(process.env.ENGINE_LABEL = "0.200.0";\n) <> engine())
    adapter = Path.join(pkg, "index.js")

    # The package reports its own version before normal ACP startup.
    executable!(adapter, """
    #!/usr/bin/env node
    if (process.argv.includes("--version")) { console.log("codex-acp 1.12.0"); process.exit(0); }
    const {spawnSync} = require("node:child_process");
    const path = process.env.CODEX_PATH;
    const bundled = require.resolve("@openai/codex/bin/codex.js");
    const child = spawnSync(path || process.execPath, path ? ["app-server"] : [bundled, "app-server"],
      {stdio: "inherit"});
    process.exit(child.status ?? 127);
    """)

    native = executable!(Path.join(dir, "codex"), native_engine("0.201.0"))
    pinned = executable!(Path.join(dir, "pinned codex"), native_engine("0.202.0"))
    blank_bin = Path.join(dir, "blank")
    broken_bin = Path.join(dir, "broken")
    File.mkdir!(blank_bin)
    File.mkdir!(broken_bin)
    executable!(Path.join(broken_bin, "codex"), "#!/bin/sh\nexit 127\n")
    {adapter, bundle, native, pinned, blank_bin, broken_bin}
  end

  defp native_engine(version),
    do: "#!/usr/bin/env node\nprocess.env.ENGINE_LABEL = #{inspect(version)};\n" <> engine()

  defp engine do
    ~S"""
    const fs = require("node:fs");
    const arg = process.argv[2];
    fs.writeFileSync(process.env.CODEX_MARKER,
      JSON.stringify([fs.realpathSync(process.argv[1]), ...process.argv.slice(2)]));
    if (arg === "--version") {
      if (process.env.CODEX_VERSION_CALLS)
        fs.appendFileSync(process.env.CODEX_VERSION_CALLS, fs.realpathSync(process.argv[1]) + "\n");
      const delay = process.env.ENGINE_LABEL === "0.200.0"
        ? process.env.CODEX_BUNDLE_VERSION_DELAY : process.env.CODEX_NATIVE_VERSION_DELAY;
      if (delay) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, Number(delay));
      console.log("codex-cli " + process.env.ENGINE_LABEL);
    } else if (arg !== "app-server") process.exit(2);
    else if (process.env.CODEX_RPC === "1") {
      require("node:readline").createInterface({input: process.stdin}).on("line", line => {
        const request = JSON.parse(line);
        if (request.method === "initialize") {
          console.log(JSON.stringify({id: request.id, result: {
            userAgent: "codex/" + process.env.ENGINE_LABEL
          }}));
        } else if (request.method === "model/list") {
          console.log(JSON.stringify({id: request.id, result: {
            data: [{id: "gpt-6-astra", hidden: false, supportedReasoningEfforts: []}]
          }}));
        }
      });
    }
    """
  end

  defp executable!(path, body) do
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end
end
