defmodule Tightbeam.Harness.AntigravityTest do
  use ExUnit.Case, async: true

  alias Tightbeam.{DB, Harness, HarnessProcess}
  alias Tightbeam.Harness.Antigravity

  test "the production harness registry keeps Antigravity off by default" do
    assert Antigravity in Harness.known()
    refute Antigravity in Harness.all()
    assert_raise ArgumentError, fn -> Harness.parse!("antigravity") end
  end

  test "runtime pins distinguish Linux and Darwin execution architectures" do
    assert Antigravity.runtime_platform({:unix, :darwin}, "aarch64-apple-darwin") ==
             :darwin_arm64

    assert Antigravity.runtime_platform({:unix, :linux}, "x86_64-pc-linux-gnu") == :linux_x86_64
    assert Antigravity.runtime_platform({:unix, :linux}, "aarch64-unknown-linux-gnu") == :linux_arm64
    assert Antigravity.runtime_platform({:unix, :darwin}, "x86_64-apple-darwin") == nil
  end

  @tag :tmp_dir
  test "target identity projection checks the bound workspace and current digest", %{tmp_dir: root} do
    alias Tightbeam.Harness.Antigravity.Target

    home = Path.join(root, "native")
    cwd = Path.join(root, "workspace")
    config = Path.join([home, ".gemini", "antigravity-cli"])
    File.mkdir_p!(config)
    File.mkdir!(cwd)

    for directory <- [home, Path.dirname(config), config], do: File.chmod!(directory, 0o700)

    destination = "fixture@worker"

    run = fn argv ->
      [_destination, "exec" | command] = Enum.drop_while(argv, &(&1 != destination))
      System.cmd("/bin/sh", ["-c", "exec " <> Enum.join(command, " ")])
    end

    guidance = "fixture identity"

    request = %{
      home: home,
      cwd: cwd,
      guidance: guidance,
      digest: Antigravity.identity_digest(guidance),
      hook: Antigravity.identity_hook_source()
    }

    assert {:ok, %{}} = Target.run(destination, "project", request, run)
    assert {:ok, %{}} = Target.run(destination, "check", request, run)

    stale = %{request | digest: Antigravity.identity_digest("stale identity")}
    assert {:error, :unverified_antigravity_target} = Target.run(destination, "check", stale, run)

    other = %{request | cwd: root}
    assert {:error, :unverified_antigravity_target} = Target.run(destination, "check", other, run)
  end

  @tag :tmp_dir
  test "streamed identity supports large guidance and rebinds a copied managed hook", %{
    tmp_dir: root
  } do
    alias Tightbeam.Harness.Antigravity.Target

    home = Path.join(root, "native")
    source = Path.join(root, "source")
    destination = Path.join(root, "destination")
    config = Path.join([home, ".gemini", "antigravity-cli"])
    File.mkdir_p!(config)

    for directory <- [home, Path.dirname(config), config], do: File.chmod!(directory, 0o700)
    File.mkdir_p!(Path.join(source, ".agents"))

    hook_path = Path.join([source, ".agents", "hooks.json"])
    unrelated = %{"unrelated" => %{"PreInvocation" => []}}
    File.write!(hook_path, JSON.encode!(unrelated))
    guidance = String.duplicate("fixture guidance ", 12_000)

    request = %{
      home: home,
      cwd: source,
      guidance: guidance,
      digest: Antigravity.identity_digest(guidance),
      hook: Antigravity.identity_hook_source()
    }

    assert {:ok, %{}} = Target.stream(nil, "project", request)
    assert {:ok, %{}} = Target.stream(nil, "check", Map.delete(request, :guidance))
    File.cp_r!(source, destination)

    move = %{home: home, source: source, cwd: destination, hook: request.hook}
    assert {:ok, %{}} = Target.stream(nil, "discard_moved_hook", move)
    assert JSON.decode!(File.read!(Path.join([destination, ".agents", "hooks.json"]))) == unrelated
    assert {:ok, %{}} = Target.stream(nil, "project", %{request | cwd: destination})
    assert {:ok, %{}} = Target.stream(nil, "check", %{request | cwd: destination})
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
  test "the dedicated CLI profile is sandbox-off with review and preserves conflicting settings",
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
    original = ~s({"agentMode":"auto","enableTerminalSandbox":true})
    File.write!(settings, original)

    assert {:error, :antigravity_cli_settings_unverified} = Antigravity.prepare_cli_home(home)
    assert File.read!(settings) == original

    superset =
      %{
        "agentMode" => "",
        "allowNonWorkspaceAccess" => false,
        "enableTerminalSandbox" => false,
        "toolPermission" => "strict",
        "permissions" => %{"allow" => ["command(fixture)"]}
      }
      |> JSON.encode!()

    File.write!(settings, superset)
    assert {:error, :antigravity_cli_settings_unverified} = Antigravity.prepare_cli_home(home)
    assert File.read!(settings) == superset
  end

  test "the real interactive CLI launch is off by default" do
    assert {:error, :antigravity_interactive_disabled} =
             Antigravity.interactive_cli_launch("/fixture/agy", "/fixture/home")
  end

  @tag :tmp_dir
  test "managed identity refresh preserves native hooks and rejects a foreign reserved hook",
       %{tmp_dir: root} do
    cwd = Path.join(root, "workspace")
    home = Path.join(root, "home")
    agents = Path.join(cwd, ".agents")
    hooks_path = Path.join(agents, "hooks.json")
    native = %{"native-fixture" => %{"PreInvocation" => []}}
    File.mkdir!(home)
    File.chmod!(home, 0o700)
    File.mkdir_p!(agents)
    File.write!(hooks_path, JSON.encode!(native))

    python = System.find_executable("python3")
    assert is_binary(python)
    opts = [python: python]
    wiring = %{Antigravity.identity_wiring(home, cwd) | python: python}

    assert :ok = Antigravity.project_identity(home, cwd, "first identity", opts)
    first = Antigravity.identity_digest("first identity")
    second = Antigravity.identity_digest("second identity")
    assert :ok = Antigravity.check_identity_wiring(cwd, wiring, first)

    assert :ok = Antigravity.project_identity(home, cwd, "second identity", opts)
    assert :ok = Antigravity.check_identity_wiring(cwd, wiring, second)
    assert {:error, :antigravity_identity_hook_unverified} =
             Antigravity.check_identity_wiring(cwd, wiring, first)

    current = JSON.decode!(File.read!(hooks_path))
    assert Map.drop(current, ["tightbeam-identity"]) == native
    forged = Map.put(native, "tightbeam-identity", %{"PreInvocation" => []})
    File.write!(hooks_path, JSON.encode!(forged))

    assert {:error, :antigravity_identity_hook_unverified} =
             Antigravity.project_identity(home, cwd, "third identity", opts)

    assert JSON.decode!(File.read!(hooks_path)) == forged
    assert File.read!(wiring.identity) == "second identity"

    File.rm!(hooks_path)
    assert :ok = File.ln_s(wiring.identity, hooks_path)
    assert {:error, :antigravity_identity_hook_unverified} =
             Antigravity.project_identity(home, cwd, "third identity", opts)

    assert File.read_link!(hooks_path) == wiring.identity
    assert File.read!(wiring.identity) == "second identity"

    File.rm!(hooks_path)
    File.write!(hooks_path, JSON.encode!(native))

    for {name, source} <- [{"failed", "exit 9"}, {"nonmap", "echo '[]'"}] do
      definition = Path.join(root, name)
      File.write!(definition, "#!/bin/sh\n#{source}\n")
      File.chmod!(definition, 0o700)

      assert {:error, :antigravity_identity_hook_unverified} =
               Antigravity.project_identity(home, cwd, "third identity", python: definition)

      assert JSON.decode!(File.read!(hooks_path)) == native
      assert File.read!(wiring.identity) == "second identity"
    end

    assert :ok = Antigravity.project_identity(home, cwd, "third identity", opts)
  end

  test "direct classification is bound to the current durable turn" do
    direct = %{
      origin: "user:fixture-owner",
      trigger_source: "human",
      direct_device_post: true,
      wake_id: nil,
      assignment_id: nil,
      job_ref: nil,
      request_ref: nil
    }

    assert {:error, {:antigravity_unavailable, :interactive}} = Antigravity.admit_live(direct)

    for change <- [
          %{direct_device_post: false},
          %{wake_id: "wake"},
          %{assignment_id: "assignment"},
          %{job_ref: "job"},
          %{request_ref: "request"},
          %{trigger_source: "batch"},
          %{trigger_source: "other"},
          %{origin: "agent:fixture-delegate"}
        ] do
      assert {:error, {:antigravity_unavailable, :background}} =
               Antigravity.admit_live(Map.merge(direct, change))
    end

    assert :background = Antigravity.profile(Map.delete(direct, :wake_id))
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
        %{"id" => "effort", "options" => [%{"value" => "low"}, %{"value" => "high"}]}
      ]
    }

    assert [
             %{family: "gemini-test-one", efforts: ["low", "high"], provider: :antigravity},
             %{family: "gemini-test-two", efforts: [], provider: :antigravity},
             %{family: "claude-test-one", efforts: [], provider: :antigravity}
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

  test "launch refuses absent or changed identity wiring and preserves native hooks" do
    root =
      Path.join(System.tmp_dir!(), "antigravity-identity-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(root) end)
    python = System.find_executable("python3")
    wrapper = Path.join(root, "pre_invocation.py")
    identity = Path.join(root, "identity")
    hooks = Path.join(root, ".agents/hooks.json")
    File.mkdir_p!(Path.dirname(hooks))
    File.write!(wrapper, Antigravity.identity_hook_source())

    wiring = %{python: python, wrapper: wrapper, identity: identity}
    guidance = "fixture identity"
    digest = Antigravity.identity_digest(guidance)
    File.write!(identity, guidance)

    assert {:error, :antigravity_identity_hook_unverified} =
             Antigravity.check_identity_wiring(root, wiring, digest)

    {body, 0} =
      System.cmd(python, ["-I", wrapper, "definition", python, root, identity, digest])

    native = %{"native" => %{"enabled" => false}}
    configured = Map.merge(native, JSON.decode!(body))
    File.write!(hooks, JSON.encode!(configured))

    assert :ok = Antigravity.check_identity_wiring(root, wiring, digest)
    assert JSON.decode!(File.read!(hooks)) == configured

    invoke = fn ->
      request = JSON.encode!(%{hookEventName: "PreInvocation", cwd: root})

      {result, 0} =
        System.cmd("/bin/sh", [
          "-c",
          ~S/printf '%s' "$1" | "$2" -I "$3" invoke "$4" "$5" "$6"/,
          "hook-fixture",
          request,
          python,
          wrapper,
          root,
          identity,
          digest
        ])

      JSON.decode!(result)
    end

    assert %{"injectSteps" => [%{"systemMessage" => %{"systemMessage" => ^guidance}}]} =
             invoke.()

    File.write!(identity, "stale guidance")
    assert %{"terminationBehavior" => "terminate"} = invoke.()

    assert {:error, :antigravity_identity_hook_unverified} =
             Antigravity.check_identity_wiring(root, wiring, digest)

    File.write!(identity, guidance)
    File.write!(hooks, JSON.encode!(put_in(configured, ["tightbeam-identity", "enabled"], false)))

    assert {:error, :antigravity_identity_hook_unverified} =
             Antigravity.check_identity_wiring(root, wiring, digest)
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
end
