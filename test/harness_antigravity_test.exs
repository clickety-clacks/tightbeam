defmodule Tightbeam.Harness.AntigravityTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Harness, HarnessProcess}
  alias Tightbeam.Harness.Antigravity

  test "the production harness registry keeps Antigravity off by default" do
    assert Antigravity in Harness.known()
    refute Antigravity in Harness.all()
    assert_raise ArgumentError, fn -> Harness.parse!("antigravity") end

    target = %{
      host_config: %{base_dir: "/unused", ssh: nil},
      antigravity_provision: fn _, _ -> flunk("disabled Antigravity must not provision") end
    }

    assert {:error, %{code: "antigravity_interactive_disabled"}} =
             Antigravity.native_onboarding(target)
  end

  @tag :tmp_dir
  test "onboarding, runtime and probe use the owning host paths", %{tmp_dir: local} do
    old = Application.get_env(:tightbeam, :antigravity_interactive)
    Application.put_env(:tightbeam, :antigravity_interactive, true)

    on_exit(fn ->
      if is_nil(old),
        do: Application.delete_env(:tightbeam, :antigravity_interactive),
        else: Application.put_env(:tightbeam, :antigravity_interactive, old)
    end)

    paths = Antigravity.managed_paths("/fixture-target")
    destination = "fixture@target"

    target = %{
      host_config: %{base_dir: "/fixture-target", ssh: destination},
      base_dir: local,
      antigravity_provision: fn ^destination, request ->
        assert request.binary == paths.binary
        assert request.home == paths.home
        assert map_size(request.releases) == 3
        {:ok, %{}}
      end,
      sh: fn argv ->
        assert destination in argv
        request = Enum.join(argv, " ")
        assert request =~ paths.home
        assert request =~ paths.binary
        {~s({"version":"1.5.22"}), 0}
      end
    }

    binary = paths.binary
    home = paths.home

    assert {:ok, %{status: "native_login", binary: ^binary, home: ^home}} =
             Antigravity.native_onboarding(target)

    assert {:ok, %{bin: ^binary, version: "1.5.22"}} = Antigravity.probe_cli(target)
    assert {:ok, launch} = Antigravity.prepare_launch(target, local, [])
    assert %{binary: ^binary, home: ^home} = launch[:antigravity_cli]
  end

  test "runtime pins distinguish Linux and Darwin execution architectures" do
    assert Antigravity.runtime_platform({:unix, :darwin}, "aarch64-apple-darwin") ==
             :darwin_arm64

    assert Antigravity.runtime_platform({:unix, :linux}, "x86_64-pc-linux-gnu") == :linux_x86_64

    assert Antigravity.runtime_platform({:unix, :linux}, "aarch64-unknown-linux-gnu") ==
             :linux_arm64

    assert Antigravity.runtime_platform({:unix, :darwin}, "x86_64-apple-darwin") == nil
  end

  @tag :tmp_dir
  test "managed provisioning accepts a pinned archive and rejects a mismatched one", %{
    tmp_dir: root
  } do
    alias Tightbeam.Harness.Antigravity.Target

    paths = Antigravity.managed_paths(root)
    archive = Path.join(root, "fixture.tgz")
    source = Path.join(root, "archive-input")
    File.mkdir!(source)
    script = Path.join(source, "antigravity")
    content = "#!/bin/sh\nexit 0\n"
    File.write!(script, content)
    {_, 0} = System.cmd("tar", ["-czf", archive, "-C", source, "antigravity"])

    hash = fn algorithm, bytes ->
      :crypto.hash(algorithm, bytes) |> Base.encode16(case: :lower)
    end

    {os, 0} = System.cmd("uname", ["-s"])
    {cpu, 0} = System.cmd("uname", ["-m"])
    cpu = String.trim(cpu)
    cpu = if cpu == "aarch64", do: "arm64", else: cpu
    platform = String.downcase(String.trim(os)) <> "_" <> cpu
    binary_hash = hash.(:sha256, content)
    pin = %{platform: platform, version: "1.5.22", args: ["acp"]}
    release = Map.merge(pin, %{url: "file://" <> archive, sha256: binary_hash})
    release = Map.put(release, :sha512, hash.(:sha512, File.read!(archive)))
    request = Map.merge(paths, %{pins: %{binary_hash => pin}, releases: %{platform => release}})
    wrong = put_in(request, [:releases, platform, :sha512], String.duplicate("0", 128))

    assert {:error, {:unverified_antigravity_target, detail}} = Target.provision(nil, wrong)
    assert detail =~ "archive checksum mismatch"
    refute File.exists?(paths.binary)
    assert {:ok, %{}} = Target.provision(nil, request)
    assert File.read!(paths.binary) == content
    assert {:ok, %{}} = Target.provision(nil, wrong)
  end

  @tag :tmp_dir
  test "removing the old identity hook keeps native hooks on local and remote hosts", %{
    tmp_dir: root
  } do
    alias Tightbeam.Harness.Antigravity.Target

    hooks_path = fn cwd -> Path.join([cwd, ".agents", "hooks.json"]) end
    native = %{"native-fixture" => %{"PreInvocation" => []}}
    legacy = %{"tightbeam-identity" => %{"PreInvocation" => [%{"type" => "command"}]}}

    mixed = Path.join(root, "mixed")
    File.mkdir_p!(Path.dirname(hooks_path.(mixed)))
    File.write!(hooks_path.(mixed), JSON.encode!(Map.merge(native, legacy)))

    assert :ok = Antigravity.discard_identity_hook(nil, mixed)
    assert JSON.decode!(File.read!(hooks_path.(mixed))) == native
    assert :ok = Antigravity.discard_identity_hook(nil, mixed)
    assert JSON.decode!(File.read!(hooks_path.(mixed))) == native

    owned_only = Path.join(root, "owned-only")
    File.mkdir_p!(Path.dirname(hooks_path.(owned_only)))
    File.write!(hooks_path.(owned_only), JSON.encode!(legacy))

    destination = "fixture@worker"

    run = fn argv ->
      [_destination, "exec" | command] = Enum.drop_while(argv, &(&1 != destination))
      System.cmd("/bin/sh", ["-c", "exec " <> Enum.join(command, " ")])
    end

    assert {:ok, %{}} =
             Target.run(destination, "discard_identity_hook", %{cwd: owned_only}, run)

    refute File.exists?(hooks_path.(owned_only))
    assert File.dir?(Path.dirname(hooks_path.(owned_only)))

    untouched = Path.join(root, "untouched")
    File.mkdir!(untouched)
    assert :ok = Antigravity.discard_identity_hook(nil, untouched)
    refute File.exists?(Path.join(untouched, ".agents"))
  end

  @tag :tmp_dir
  test "cold Antigravity placement bypasses generic credential-owner metadata", %{tmp_dir: root} do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    assert :ok = Tightbeam.Placement.ensure_schema(db)

    config = %{
      base_dir: root,
      db: db,
      credential_kind: fn _provider -> flunk("native profile has no generic credential kind") end
    }

    key = {:antigravity, "shared", Tightbeam.Placement.local_host_name()}
    assert [credential_kind: :subscription] = Tightbeam.Placement.adapter_context(config, key)

    assert {:error, %{code: "antigravity_interactive_disabled"}} =
             Tightbeam.Placement.adapter_opts(config, key)

    refute File.exists?(Path.join(root, "homes"))
  end

  @tag :tmp_dir
  test "managed launch requires the exact durable local wrapper", %{tmp_dir: root} do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    assert :ok = HarnessProcess.ensure_schema(db)

    helper = Path.join(root, "tightbeam")
    File.write!(helper, "#!/bin/sh\nprintf 'fixture-boot\\n'\n")
    File.chmod!(helper, 0o700)
    expected = ["/usr/bin/env", "-i", "/fixture/agy", "acp"]

    prepared =
      HarnessProcess.prepare_launch(
        [cmd: expected, process_helper: helper, process_identity_dir: root],
        db,
        {:antigravity, "shared", "local"}
      )

    id = prepared[:harness_process_launch_id]
    identity = Path.join([root, "harness-processes", id <> ".identity"])
    assert prepared[:cmd] == [helper, "harness-exec", identity, id, "--" | expected]

    assert HarnessProcess.verify_direct_launch(db, prepared, "antigravity", expected) ==
             {:ok, prepared[:cmd]}

    for invalid <- [
          Keyword.delete(prepared, :harness_process_launch_id),
          Keyword.put(prepared, :harness_process_launch_id, Tightbeam.Id.ulid()),
          Keyword.put(prepared, :cmd, expected),
          Keyword.update!(prepared, :cmd, &List.replace_at(&1, 2, root)),
          Keyword.update!(prepared, :cmd, &List.replace_at(&1, 3, "wrong-launch"))
        ] do
      assert HarnessProcess.verify_direct_launch(db, invalid, "antigravity", expected) ==
               {:error, :unverified_direct_launch}
    end
  end

  @tag :tmp_dir
  test "the dedicated CLI profile accepts omitted default-false booleans and runtime fields while refusing security violations with concrete reasons",
       %{tmp_dir: root} do
    home = Path.join(root, "home")
    gemini = Path.join(home, ".gemini")
    config = Path.join(gemini, "antigravity-cli")
    settings = Path.join(config, "settings.json")

    for path <- [home, gemini, config] do
      File.mkdir!(path)
      File.chmod!(path, 0o700)
    end

    assert :ok = Antigravity.prepare_cli_home(home)

    assert JSON.decode!(File.read!(settings)) == %{
             "agentMode" => "",
             "allowNonWorkspaceAccess" => false,
             "enableTerminalSandbox" => false,
             "toolPermission" => "strict"
           }

    assert :ok = Antigravity.prepare_cli_home(home)

    # agy omits default-false booleans (and empty agentMode) via Go omitempty
    for omitted <- [
          ~s({"agentMode":"","toolPermission":"strict"}),
          ~s({"toolPermission":"strict"})
        ] do
      File.write!(settings, omitted)
      assert :ok = Antigravity.prepare_cli_home(home)
      assert File.read!(settings) == omitted
    end

    # agy also persists normal runtime fields alongside the required security settings
    with_runtime_fields =
      %{
        "agentMode" => "",
        "toolPermission" => "strict",
        "selectedModel" => "gemini-test",
        "ui" => %{"theme" => "dark"}
      }
      |> JSON.encode!()

    File.write!(settings, with_runtime_fields)
    assert :ok = Antigravity.prepare_cli_home(home)
    assert File.read!(settings) == with_runtime_fields

    # Genuine security violations fail with the exact offending key and preserve the file
    for {payload, expected_key} <- [
          {~s({"agentMode":"auto","toolPermission":"strict"}), "agentMode"},
          {~s({"agentMode":"","toolPermission":"auto"}), "toolPermission"},
          {~s({"agentMode":""}), "toolPermission"},
          {~s({"agentMode":"","toolPermission":"strict","allowNonWorkspaceAccess":true}),
           "allowNonWorkspaceAccess"},
          {~s({"agentMode":"","toolPermission":"strict","enableTerminalSandbox":true}),
           "enableTerminalSandbox"},
          {~s({"agentMode":"","toolPermission":"strict","allowNonWorkspaceAccess":"false"}),
           "allowNonWorkspaceAccess"},
          {~s({"agentMode":"","toolPermission":"strict","enableTerminalSandbox":0}),
           "enableTerminalSandbox"}
        ] do
      File.write!(settings, payload)

      assert {:error, {:antigravity_cli_settings_unverified, detail}} =
               Antigravity.prepare_cli_home(home)

      assert detail =~ expected_key
      assert File.read!(settings) == payload
    end

    # Invalid JSON and non-object JSON report their concrete failure reason
    File.write!(settings, "{not-json")

    assert {:error, {:antigravity_cli_settings_unverified, invalid_json}} =
             Antigravity.prepare_cli_home(home)

    assert invalid_json =~ "invalid JSON"

    File.write!(settings, "[]")

    assert {:error, {:antigravity_cli_settings_unverified, non_object}} =
             Antigravity.prepare_cli_home(home)

    assert non_object =~ "JSON object"

    # Symlink settings.json is refused as a symlink
    real_target = Path.join(root, "real-settings.json")
    File.write!(real_target, ~s({"toolPermission":"strict"}))
    File.rm!(settings)
    File.ln_s!(real_target, settings)

    assert {:error, {:antigravity_cli_settings_unverified, symlink_detail}} =
             Antigravity.prepare_cli_home(home)

    assert symlink_detail =~ "symlink"
    File.rm!(settings)

    # Non-private permissions report the exact path and octal mode
    File.chmod!(config, 0o755)

    assert {:error, {:antigravity_cli_settings_unverified, perm_detail}} =
             Antigravity.prepare_cli_home(home)

    assert perm_detail =~ config
    assert perm_detail =~ "0755"
    File.chmod!(config, 0o700)

    # Non-absolute / unconfigured home reports the concrete cause
    assert {:error, {:antigravity_cli_settings_unverified, rel_detail}} =
             Antigravity.prepare_cli_home("relative/home")

    assert rel_detail =~ "absolute"

    # verify_native_home (the local native_ready profile check) surfaces concrete refusal messages
    File.write!(settings, ~s({"agentMode":"","toolPermission":"strict","extraField":123}))
    assert :ok = Antigravity.verify_native_home(home)

    File.write!(settings, ~s({"agentMode":"","toolPermission":"auto"}))

    assert {:error, %{code: "unverified_antigravity_native_home", message: msg}} =
             Antigravity.verify_native_home(home)

    assert msg =~ "toolPermission"
    assert msg =~ ~s("auto")

    File.chmod!(config, 0o755)

    assert {:error, %{code: "unverified_antigravity_native_home", message: perm_msg}} =
             Antigravity.verify_native_home(home)

    assert perm_msg =~ "0755"
    assert perm_msg =~ config
    File.chmod!(config, 0o700)

    assert {:error, %{code: "unverified_antigravity_native_home", message: missing_msg}} =
             Antigravity.verify_native_home(Path.join(root, "missing-home"))

    assert missing_msg =~ "does not exist"

    assert {:error, %{code: "unverified_antigravity_native_home", message: unconfigured_msg}} =
             Antigravity.verify_native_home(nil)

    assert unconfigured_msg =~ "not configured"
  end

  @tag :tmp_dir
  test "satellite probe and prepare_login share settings tolerance and surface concrete failure reasons",
       %{tmp_dir: root} do
    alias Tightbeam.Harness.Antigravity.Target

    old_interactive = Application.get_env(:tightbeam, :antigravity_interactive)
    Application.put_env(:tightbeam, :antigravity_interactive, true)

    on_exit(fn ->
      if is_nil(old_interactive),
        do: Application.delete_env(:tightbeam, :antigravity_interactive),
        else: Application.put_env(:tightbeam, :antigravity_interactive, old_interactive)
    end)

    paths = Antigravity.managed_paths(root)
    home = paths.home
    config = Path.join([home, ".gemini", "antigravity-cli"])
    settings = Path.join(config, "settings.json")

    for dir <- [Path.dirname(paths.binary), home, Path.dirname(config), config] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    content = "#!/bin/sh\nexit 0\n"
    File.write!(paths.binary, content)
    File.chmod!(paths.binary, 0o700)

    {os, 0} = System.cmd("uname", ["-s"])
    {cpu, 0} = System.cmd("uname", ["-m"])
    cpu = String.trim(cpu)
    cpu = if cpu == "aarch64", do: "arm64", else: cpu
    platform = String.downcase(String.trim(os)) <> "_" <> cpu
    digest = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

    request = %{
      binary: paths.binary,
      home: home,
      pins: %{digest => %{platform: platform, version: "1.5.22", args: ["acp"]}},
      settings: %{
        "agentMode" => "",
        "allowNonWorkspaceAccess" => false,
        "enableTerminalSandbox" => false,
        "toolPermission" => "strict"
      }
    }

    destination = "fixture@worker"

    local_exec = fn argv ->
      [_destination, "exec" | command] = Enum.drop_while(argv, &(&1 != destination))
      System.cmd("/bin/sh", ["-c", "exec " <> Enum.join(command, " ")])
    end

    # Omitted default-false booleans + normal runtime fields pass probe and prepare_login
    rewritten = ~s({"agentMode":"","toolPermission":"strict","selectedModel":"gemini-test"})
    File.write!(settings, rewritten)
    assert {:ok, %{"version" => "1.5.22"}} = Target.run(destination, "probe", request, local_exec)
    assert {:ok, %{}} = Target.run(destination, "prepare_login", request, local_exec)
    assert File.read!(settings) == rewritten

    # Genuine security violation surfaces exact key in error detail
    File.write!(settings, ~s({"toolPermission":"strict","enableTerminalSandbox":true}))

    assert {:error, {:unverified_antigravity_target, sandbox_detail}} =
             Target.run(destination, "probe", request, local_exec)

    assert sandbox_detail =~ "enableTerminalSandbox"

    # Invalid JSON surfaces concrete reason
    File.write!(settings, "{invalid")

    assert {:error, {:unverified_antigravity_target, json_detail}} =
             Target.run(destination, "probe", request, local_exec)

    assert json_detail =~ "invalid JSON"

    # Symlink settings.json surfaces symlink reason
    real_target = Path.join(root, "linked-settings.json")
    File.write!(real_target, ~s({"toolPermission":"strict"}))
    File.rm!(settings)
    File.ln_s!(real_target, settings)

    assert {:error, {:unverified_antigravity_target, link_detail}} =
             Target.run(destination, "probe", request, local_exec)

    assert link_detail =~ "symlink"
    File.rm!(settings)

    # Non-private directory surfaces octal mode and path, and native_ready surfaces it in message
    File.chmod!(config, 0o755)

    assert {:error, {:unverified_antigravity_target, mode_detail}} =
             Target.run(destination, "probe", request, local_exec)

    assert mode_detail =~ config
    assert mode_detail =~ "0755"

    satellite_target = %{
      host_config: %{base_dir: root, ssh: destination},
      sh: fn _argv -> {JSON.encode!(%{error: mode_detail}), 1} end
    }

    assert {:error, %{code: "unverified_antigravity_target", message: satellite_msg}} =
             Antigravity.native_ready(satellite_target)

    assert satellite_msg =~ "0755"
    assert satellite_msg =~ config
    File.chmod!(config, 0o700)
  end

  test "the real interactive CLI launch is off by default" do
    assert {:error, :antigravity_interactive_disabled} =
             Antigravity.interactive_cli_launch("/fixture/agy", "/fixture/home")
  end

  test "launch_environment threads host PATH, base_dir and GH_CONFIG_DIR while keeping home isolation" do
    argv =
      Antigravity.satellite_command(%{
        destination: "fixture@worker",
        binary: "/fixture/agy",
        home: "/fixture/antigravity/home",
        cli_bin: "/fixture/base/bin",
        base_dir: "/fixture/base",
        path: "/fixture/base/bin:/fixture/tools/bin:/usr/local/bin:/usr/bin:/bin"
      })

    request =
      argv
      |> List.last()
      |> String.slice(1..-2//1)
      |> String.replace("'\\''", "'")
      |> JSON.decode!()

    env = request["environment"]

    assert env["PATH"] == "/fixture/base/bin:/fixture/tools/bin:/usr/local/bin:/usr/bin:/bin"
    assert env["TIGHTBEAM_BASE_DIR"] == "/fixture/base"
    assert env["TIGHTBEAM_HOME"] == "/fixture/base"
    assert env["GH_CONFIG_DIR"] == "/fixture/base/auth/github/gh"
    assert env["HOME"] == "/fixture/antigravity/home"
    assert env["XDG_CONFIG_HOME"] == "/fixture/antigravity/home/config"
    assert env["XDG_CACHE_HOME"] == "/fixture/antigravity/home/cache"
    assert env["XDG_STATE_HOME"] == "/fixture/antigravity/home/state"
    assert env["XDG_DATA_HOME"] == "/fixture/antigravity/home/data"
    assert env["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true"
    assert env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "true"
  end

  @tag :tmp_dir
  test "prepare_launch threads host adapter PATH, TIGHTBEAM_BASE_DIR and GH_CONFIG_DIR on satellites",
       %{tmp_dir: local} do
    old = Application.get_env(:tightbeam, :antigravity_interactive)
    Application.put_env(:tightbeam, :antigravity_interactive, true)

    on_exit(fn ->
      if is_nil(old),
        do: Application.delete_env(:tightbeam, :antigravity_interactive),
        else: Application.put_env(:tightbeam, :antigravity_interactive, old)
    end)

    destination = "fixture@worker"
    remote_base = "/fixture-remote/base"
    remote_path = "/fixture-remote/bin:/fixture-remote/.local/bin:/usr/local/bin:/usr/bin:/bin"

    target = %{
      host_config: %{
        base_dir: remote_base,
        ssh: destination,
        cli_bin: "/fixture-remote/bin",
        toolchain_dirs: ["/fixture-remote/.local/bin"]
      },
      base_dir: local,
      sh: fn _argv -> {~s({"version":"1.5.22"}), 0} end
    }

    opts = [
      common_env: [
        {"TIGHTBEAM_HOME", local},
        {"PATH", remote_path},
        {"GH_CONFIG_DIR", Tightbeam.GithubAuth.config_dir(local)}
      ],
      remote_env: [
        "TIGHTBEAM_HOME=#{remote_base}",
        "PATH=#{remote_path}",
        "GH_CONFIG_DIR='#{Tightbeam.GithubAuth.config_dir(remote_base)}'"
      ]
    ]

    assert {:ok, launch} = Antigravity.prepare_launch(target, nil, opts)
    cli = launch[:antigravity_cli]
    assert cli.base_dir == remote_base
    assert cli.path == remote_path
    assert cli.gh_config_dir == Tightbeam.GithubAuth.config_dir(remote_base)

    request =
      launch[:cmd]
      |> List.last()
      |> String.slice(1..-2//1)
      |> String.replace("'\\''", "'")
      |> JSON.decode!()

    assert request["environment"]["PATH"] == remote_path
    assert request["environment"]["TIGHTBEAM_BASE_DIR"] == remote_base
    assert request["environment"]["TIGHTBEAM_HOME"] == remote_base
    assert request["environment"]["GH_CONFIG_DIR"] == Tightbeam.GithubAuth.config_dir(remote_base)
    assert request["environment"]["HOME"] == Antigravity.managed_paths(remote_base).home
  end

  test "resolve_launch_path preserves adapter PATH and ensures cli_bin is present" do
    assert Antigravity.resolve_launch_path(
             "/fixture/cli/bin",
             "/fixture/cli/bin:/fixture/tools/bin:/usr/bin:/bin"
           ) == "/fixture/cli/bin:/fixture/tools/bin:/usr/bin:/bin"

    assert Antigravity.resolve_launch_path(
             "/fixture/cli/bin",
             "/fixture/tools/bin:/usr/bin:/bin"
           ) == "/fixture/cli/bin:/fixture/tools/bin:/usr/bin:/bin"

    assert Antigravity.resolve_launch_path("/fixture/cli/bin", "/fixture/cli/bin:") ==
             "/fixture/cli/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    assert Antigravity.resolve_launch_path("/fixture/cli/bin", nil) ==
             "/fixture/cli/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  end

  test "agy launches read the sign-in token from file storage, not the OS keyring" do
    argv =
      Antigravity.satellite_command(%{
        destination: "fixture@worker",
        binary: "/fixture/agy",
        home: "/fixture/home",
        cli_bin: nil
      })

    request =
      argv
      |> List.last()
      |> String.slice(1..-2//1)
      |> String.replace("'\\''", "'")
      |> JSON.decode!()

    assert request["environment"]["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "true"
    assert request["environment"]["HOME"] == "/fixture/home"
  end

  test "served identity travels as the ACP system prompt append" do
    guidance = "fixture identity"

    assert %{guidance: ^guidance, meta: meta} = Antigravity.session_config(%{cwd: "/w"}, guidance)
    assert meta == %{antigravity: %{systemPrompt: %{append: guidance}}}

    assert Tightbeam.Harness.session_load_meta(Antigravity, %{cwd: "/w"}, guidance) == meta

    %{guidance: rendered, meta: rendered_meta} =
      Antigravity.session_config(%{identity: true}, guidance)

    assert rendered =~ "Antigravity system prompt"
    assert String.ends_with?(rendered, "\n\n" <> guidance)
    assert rendered_meta == %{antigravity: %{systemPrompt: %{append: rendered}}}
    assert Antigravity.session_config(%{identity: true}, rendered).guidance == rendered
  end

  test "reads only the advertised initialize capabilities" do
    initialize = %{
      "protocolVersion" => 1,
      "agentCapabilities" => %{
        "loadSession" => true,
        "sessionCapabilities" => %{"resume" => %{}},
        "_meta" => %{"antigravity" => %{"systemPrompt" => %{"append" => true}}}
      }
    }

    assert {:ok, %{load: true, resume: true, append_system_prompt: true}} =
             Antigravity.capabilities(initialize)

    assert {:ok, %{load: false, resume: false, append_system_prompt: false}} =
             Antigravity.capabilities(%{"protocolVersion" => 1, "agentCapabilities" => %{}})

    assert {:error, :invalid_antigravity_initialize} =
             Antigravity.capabilities(%{"protocolVersion" => 2})
  end

  test "catalog probe names why a signed-out or empty session yields no models" do
    root =
      Path.join(System.tmp_dir!(), "antigravity-catalog-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    script = Path.join(root, "adapter.py")

    File.write!(script, """
    import json, sys
    mode = sys.argv[1]
    for line in sys.stdin:
        msg = json.loads(line)
        if "id" not in msg:
            continue
        method, reply = msg["method"], {"jsonrpc": "2.0", "id": msg["id"]}
        if method == "initialize":
            reply["result"] = {"protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"close": {}}}}
        elif method == "session/new" and mode == "signed-out":
            reply["error"] = {"code": -32000, "message": "Authentication required"}
        elif method == "session/new":
            reply["result"] = {"sessionId": "s1", "configOptions": []}
        else:
            reply["result"] = {}
        print(json.dumps(reply), flush=True)
    """)

    for {mode, expected} <- [
          {"signed-out", {:error, {:needs_onboarding, :antigravity_sign_in_required}}},
          {"empty", {:error, {:antigravity_catalog_unavailable, :no_listed_models}}}
        ] do
      {:ok, conn} = Tightbeam.Acp.Conn.start_link(cmd: ["python3", "-I", script, mode])

      try do
        assert ^expected = Antigravity.Catalog.probe(conn, root)
      after
        Tightbeam.Acp.Conn.close(conn)
      end
    end
  end

  test "catalog offers only canonical ACP options and does not borrow effort tiers" do
    session = %{
      "configOptions" => [
        %{
          "id" => "model",
          "currentValue" => "gemini-test-one",
          "options" => [
            %{"value" => "gemini-test-one", "name" => "First fixture"},
            %{"value" => "gemini-test-two", "name" => "Second fixture"},
            %{"value" => "claude-test-one", "name" => "Third fixture"},
            %{"value" => "opaque", "name" => "Gemini 3"},
            %{"value" => "opaque-hyphenated", "name" => "opaque-hyphenated"}
          ]
        },
        %{"id" => "effort", "options" => [%{"value" => "max"}]},
        %{"id" => "thought_level", "options" => [%{"value" => "low"}, %{"value" => "high"}]}
      ]
    }

    assert [
             %{family: "gemini-test-one", efforts: ["low", "high"], provider: :antigravity},
             %{family: "gemini-test-two", efforts: [], provider: :antigravity},
             %{family: "claude-test-one", efforts: [], provider: :antigravity}
           ] = Tightbeam.Acp.Adapter.antigravity_catalog_entries(session)

    # Each model's offered thinking levels appear in the session model list as
    # `<model>-<level>`, the shape a signed-in Antigravity session returns.
    session =
      Map.put(session, "models", %{
        "availableModels" => [
          %{"modelId" => "gemini-test-two-low", "name" => "Second fixture (Low)"},
          %{"modelId" => "claude-test-one-high", "name" => "Third fixture (High)"},
          %{"modelId" => "claude-test-one-max", "name" => "Third fixture (Max)"}
        ]
      })

    assert [
             %{family: "gemini-test-one", efforts: ["low", "high"]},
             %{family: "gemini-test-two", efforts: ["low"]},
             %{family: "claude-test-one", efforts: ["high"]}
           ] = Tightbeam.Acp.Adapter.antigravity_catalog_entries(session)
  end

  test "synthetic workspace projects owned skills and preserves native material" do
    workspace =
      Path.join(System.tmp_dir!(), "antigravity-skills-#{System.unique_integer([:positive])}")

    relative_skills = ".agents/skills"
    root = Path.join(workspace, relative_skills)
    File.mkdir_p!(Path.join(root, "native"))
    File.mkdir_p!(Path.join(root, "tightbeam__retired"))
    File.write!(Path.join(root, "native/SKILL.md"), "native")
    on_exit(fn -> File.rm_rf!(workspace) end)

    snapshot = %{skills: %{"fixture" => "owned"}}
    target = %{host_config: %{ssh: nil}}

    assert ^snapshot = Antigravity.materialize_skills(target, workspace, snapshot)

    assert File.read!(Path.join(root, "native/SKILL.md")) == "native"
    assert File.read!(Path.join(root, "tightbeam__fixture/SKILL.md")) == "owned"
    refute File.exists?(Path.join(root, "tightbeam__retired"))
  end

  test "runtime discovery refuses relative paths and changed executable bytes" do
    path =
      Path.join(System.tmp_dir!(), "antigravity-discovery-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm(path) end)
    File.write!(path, "#!/bin/sh\nexit 0\n")
    File.chmod!(path, 0o755)

    for distribution <- [:cli, :registry] do
      assert {:error, :unverified_antigravity_runtime} = Antigravity.runtime(distribution, path)
      assert {:error, :unverified_antigravity_runtime} = Antigravity.runtime(distribution, "agy")
    end
  end

  test "runtime discovery logs why an executable could not be read" do
    path =
      Path.join(System.tmp_dir!(), "antigravity-unreadable-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm(path) end)
    File.write!(path, "#!/bin/sh\nexit 0\n")
    File.chmod!(path, 0o111)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unverified_antigravity_runtime} = Antigravity.runtime(:cli, path)
      end)

    assert log =~ "Antigravity runtime verification could not read the file (eacces)"
    refute log =~ path
  end
end
