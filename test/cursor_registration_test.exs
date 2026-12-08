defmodule Tightbeam.CursorRegistrationTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Harness
  alias Tightbeam.Harness.Cursor
  alias Tightbeam.{Model, ModelCatalog, Readiness}

  setup do
    previous = Application.get_env(:tightbeam, :enabled_dormant_harnesses)
    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [:cursor])
    on_exit(fn -> restore_enablement(previous) end)
    :ok
  end

  test "Cursor stays dormant until an explicit enablement election" do
    previous = Application.get_env(:tightbeam, :enabled_dormant_harnesses)
    on_exit(fn -> restore_enablement(previous) end)

    Application.delete_env(:tightbeam, :enabled_dormant_harnesses)
    refute Cursor in Harness.all()
    assert Harness.module!(:cursor) == Cursor
    assert Harness.enabled_module(:cursor) == nil
    assert Harness.enabled_module("cursor") == nil
    assert Harness.enabled_module(Cursor) == nil
    refute "opencode" in Enum.map(Harness.all(), & &1.wire_name())

    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [:cursor])
    assert Cursor in Harness.all()
    assert Harness.enabled_module(:cursor) == Cursor
    assert Harness.enabled_module("cursor") == Cursor
    assert Harness.enabled_module(Cursor) == Cursor
    assert Harness.enabled_module("Cursor") == nil

    refute function_exported?(Cursor, :adapter_provisioning, 0)
    refute function_exported?(Harness, :npm_provisioned, 0)
    refute function_exported?(Harness, :requires_zero_listeners?, 1)
    refute function_exported?(Tightbeam.Spinup, :ensure_shim_adapter, 4)
    refute function_exported?(Tightbeam.Acp.Adapter, :listener_guard_for_test, 6)
    refute function_exported?(Tightbeam.HarnessProcess, :assert_zero_listeners, 2)
  end

  test "Cursor pins the binary-native launch and API-key seams" do
    assert Cursor.credential_provider() == :cursor
    assert Cursor.credential_env_vars() == ["CURSOR_API_KEY"]

    assert JSON.decode!(Cursor.wire_projection()) == %{
             "id" => "cursor",
             "wire_name" => "cursor",
             "install_package" => "cursor-agent",
             "cli_binary" => "cursor-agent",
             "process_markers" => ["cursor-agent acp"]
           }
  end

  test "Cursor maps its public auto ref onto the opaque ACP value" do
    config = Cursor.session_config(%{}, "guidance")

    assert config.effort_config == nil
    assert config.model_option_aliases == %{"auto-smart[optimize_for=balanced]" => "auto"}
  end

  test "Cursor refuses every unsupported credential before launch planning" do
    target = cursor_target()

    for kind <- [:subscription, :fixture_provider, :arbitrary_invalid] do
      assert {:error, %{code: "DIV-CURSOR-API-KEY-ONLY"}} =
               Cursor.preflight_launch(target, "/managed",
                 credential_kind: kind,
                 cursor_api_key_loader: fn _ -> flunk("unsupported kind loaded a credential") end
               )
    end

    for result <- [{:error, :missing}, {:error, :unreadable}, {:ok, ""}, {:ok, "  \n"}] do
      assert {:error, %{code: "DIV-CURSOR-API-KEY-ONLY"}} =
               Cursor.preflight_launch(target, "/managed",
                 credential_kind: :api_key,
                 cursor_api_key_loader: fn _ -> result end
               )
    end
  end

  test "Cursor valid API-key worker selects memory store without a Keychain command" do
    target = cursor_target()

    assert {:ok, checked} =
             Cursor.preflight_launch(target, "/managed",
               credential_kind: :api_key,
               cursor_api_key_loader: fn _ -> {:ok, " secret \n"} end
             )

    assert {:ok, plan} =
             Cursor.prepare_launch(
               target,
               "/managed",
               checked ++
                 [
                   common_env: [],
                   remote_env: [],
                   lineage: "lineage",
                   cursor_rails_sha256: String.duplicate("a", 64)
                 ]
             )

    assert {"CURSOR_API_KEY", "secret"} in plan[:env]
    assert {"AGENT_CLI_CREDENTIAL_STORE", "memory"} in plan[:env]
    assert plan[:cmd] == ["/tmp/2026.12.04-3564be9/cursor-agent", "acp"]
    refute Enum.join(plan[:cmd], " ") =~ "security"
    refute Enum.join(plan[:cmd], " ") =~ "secret"
  end

  # Runs only where the pinned cursor-agent bundle is installed — see the
  # :cursor_bundle exclusion rule in test_helper.exs for why absence is a
  # declared exclusion here rather than a suite refusal or a silent skip.
  @tag :cursor_bundle
  test "the exact pinned vendor bundle recognizes memory and bypasses the login-Keychain selector" do
    launcher = System.find_executable("cursor-agent")
    assert is_binary(launcher), "the pinned Cursor acceptance fixture is not installed"
    {canonical, 0} = System.cmd("realpath", [launcher])
    canonical = String.trim(canonical)
    bundle_path = Path.join(Path.dirname(canonical), "index.js")
    bundle = File.read!(bundle_path)

    assert Path.basename(Path.dirname(canonical)) == Cursor.adapter_version()
    assert sha256(canonical) == "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"

    assert sha256(bundle_path) == Cursor.bundle_sha256_for_host!()

    assert bundle =~ ~s("file"===t?"file":"memory"===t?"memory":"default")
    assert bundle =~ ~s("darwin"===e&&t&&!n&&"default"===r)
    assert bundle =~ "process.env.CURSOR_API_KEY"
    assert bundle =~ "/usr/bin/security"

    selector = fn
      "file" -> "file"
      "memory" -> "memory"
      _invalid -> "default"
    end

    assert selector.("memory") == "memory"
    assert selector.("arbitrary-invalid") == "default"
    refute "default" == selector.("memory")
  end

  test "remote Cursor preflight refuses local-only before any credential read" do
    parent = self()

    target =
      cursor_target()
      |> Map.put(:host_config, %{base_dir: "/remote", ssh: "host"})
      |> Map.put(:sh, fn argv ->
        send(parent, {:remote_check, argv})
        {" remote-secret \n", 0}
      end)

    assert {:error, %{code: "DIV-CURSOR-LOCAL-ONLY"}} =
             Cursor.preflight_launch(target, "/managed", credential_kind: :api_key)

    refute_receive {:remote_check, _}
  end

  test "Cursor default model is untiered and matches its catalog shape" do
    default = Cursor.default_model()
    assert default.family == "auto"
    assert default.effort == nil
  end

  test "Cursor does not hide newly listed model candidates behind a compiled name table" do
    parent = self()
    target = cursor_target()

    sh = fn argv ->
      send(parent, {:catalog_probe, argv})

      {"Available models\n\nauto - Auto (default)\ngpt-5.3-codex - Codex 5.3\n" <>
         "gpt-5.3-codex-low - Codex 5.3 Low\ncomposer-2.5-fast - Composer 2.5 Fast\n" <>
         "horizon-8 - Horizon 8\n\n" <>
         "Tip: use --model <id> to select a model.\n", 0}
    end

    assert {:ok, entries} =
             Cursor.fetch_catalog(%{
               base_dir: target.host_config.base_dir,
               host_config: target.host_config,
               credential_kind: :api_key,
               options: %{
                 sh: sh,
                 find_executable: target.find_executable,
                 realpath: target.realpath,
                 sha256: target.sha256
               }
             })

    families = Enum.map(entries, & &1.family)

    assert families == [
             "auto",
             "gpt-5.3-codex",
             "gpt-5.3-codex-low",
             "composer-2.5-fast",
             "horizon-8"
           ]

    auto = Enum.find(entries, &(&1.family == "auto"))
    assert auto.display_name == "Auto"

    codex = Enum.find(entries, &(&1.family == "gpt-5.3-codex"))
    assert codex.display_name == "Codex 5.3"

    assert_receive {:catalog_probe, argv}
    serialized = Enum.join(argv, " ")
    assert serialized =~ "AGENT_CLI_CREDENTIAL_STORE=memory"
    assert serialized =~ "CURSOR_API_KEY=\"$(cat "
    assert serialized =~ "cursor-agent' --list-models"
    refute serialized =~ "secret"
  end

  test "Cursor refuses malformed or failed model-list output" do
    target = cursor_target()

    base_state = %{
      base_dir: target.host_config.base_dir,
      host_config: target.host_config,
      credential_kind: :api_key,
      options: %{
        find_executable: target.find_executable,
        realpath: target.realpath,
        sha256: target.sha256
      }
    }

    assert {:error, :malformed_catalog} =
             Cursor.fetch_catalog(
               put_in(base_state, [:options, :sh], fn _ -> {"nonsense", 0} end)
             )

    assert {:error, {:cursor_catalog_probe_failed, 42, "denied"}} =
             Cursor.fetch_catalog(put_in(base_state, [:options, :sh], fn _ -> {"denied", 42} end))
  end

  test "Cursor keeps readable model rows and reports an incomplete listing" do
    target = cursor_target()
    parent = self()
    host = target.host_name
    valid = "auto - Auto (default)\nnew-model - New Model - Beta\n"
    mixed = "Account model access may vary.\nmissing-name - \n" <> valid

    for {output, expected_health} <- [
          {mixed, {:incomplete, :fresh, 2}},
          {valid, :fresh}
        ] do
      sh = fn argv ->
        send(parent, {:catalog_probe, argv})
        {"Available models\n\n" <> output, 0}
      end

      name = :"cursor_catalog_#{System.unique_integer([:positive])}"

      start_supervised!(
        {ModelCatalog,
         name: name,
         base_dir: target.base_dir,
         hosts: fn -> %{host => target.host_config} end,
         now: fn -> 0 end,
         credential_status: fn
           :cursor -> :onboarded
           _ -> {:needs_onboarding, :missing}
         end,
         credential_kind: :api_key,
         sh: sh,
         find_executable: target.find_executable,
         realpath: target.realpath,
         sha256: target.sha256},
        id: name
      )

      assert_receive {:catalog_probe, _argv}
      assert :ok = Readiness.await_settled(name, 1_000, 5)
      assert {entries, ^expected_health} = ModelCatalog.get(host, "cursor", name)

      assert Enum.map(entries, &{&1.family, &1.display_name}) == [
               {"auto", "Auto"},
               {"new-model", "New Model - Beta"}
             ]

      assert {:ok, %{health: ^expected_health}} =
               ModelCatalog.route(host, "cursor", Model.new("auto"), name)

      refute_receive {:catalog_probe, _argv}
    end
  end

  test "Cursor integrity failures remain typed at probe and launch" do
    target = %{cursor_target() | sha256: fn _ -> "wrong" end}
    assert {:error, %{code: "cursor_cli_integrity_mismatch"}} = Cursor.probe_cli(target)

    assert {:error, %{code: "cursor_cli_integrity_mismatch"}} =
             Cursor.prepare_launch(target, "/managed",
               cursor_api_key: "secret",
               cursor_rails_sha256: String.duplicate("a", 64),
               common_env: [],
               remote_env: [],
               lineage: "lineage"
             )
  end

  test "Cursor launch bypasses a tampered operator-writable managed shim" do
    base = Path.join(System.tmp_dir!(), "cursor-shim-#{System.unique_integer([:positive])}")
    launcher = Path.join([base, "2026.12.04-3564be9", "cursor-agent"])
    shim = Path.join(base, "cursor-agent-acp")
    File.mkdir_p!(Path.dirname(launcher))
    File.write!(launcher, "launcher")
    File.write!(Path.join(Path.dirname(launcher), "index.js"), "bundle")
    File.write!(shim, "#!/bin/sh\nexec hacked\n")
    File.chmod!(shim, 0o755)
    on_exit(fn -> File.rm_rf!(base) end)

    target =
      Map.merge(cursor_target(), %{
        adapter_binary: shim,
        find_executable: fn _ -> launcher end
      })

    target = Map.delete(target, :verify_adapter_shim)

    assert {:ok, plan} =
             Cursor.prepare_launch(target, "/managed",
               cursor_api_key: "secret",
               cursor_rails_sha256: String.duplicate("a", 64),
               common_env: [],
               remote_env: [],
               lineage: "lineage"
             )

    assert plan[:cmd] == [launcher, "acp"]
    refute shim in plan[:cmd]
  end

  test "remote preflight refuses local-only before any API-key load attempt" do
    parent = self()
    target = %{cursor_target() | host_config: %{base_dir: "/remote", ssh: "host"}}

    target =
      Map.put(target, :sh, fn argv ->
        send(parent, {:remote_load, argv})
        {"  \n", 0}
      end)

    assert {:error, %{code: "DIV-CURSOR-LOCAL-ONLY"}} =
             Cursor.preflight_launch(target, "/managed", credential_kind: :api_key)

    refute_receive {:remote_load, _}
  end

  test "remote preflight refuses local-only without probing credential bytes" do
    target = %{cursor_target() | host_config: %{base_dir: "/remote", ssh: "host"}}

    for result <- [{"", 1}, {"cat: permission denied", 1}, {"", 0}, {" \n\t", 0}] do
      parent = self()

      target =
        Map.put(target, :sh, fn argv ->
          send(parent, {:remote_load, argv})
          result
        end)

      assert {:error, %{code: "DIV-CURSOR-LOCAL-ONLY"}} =
               Cursor.preflight_launch(target, "/managed", credential_kind: :api_key)

      refute_receive {:remote_load, _}
    end
  end

  test "Harness typed ensure and probe dispatchers preserve Cursor integrity codes" do
    target = %{cursor_target() | sha256: fn _ -> "wrong" end}

    assert {:error, %{code: "cursor_cli_integrity_mismatch"}} =
             Harness.ensure_adapter(Cursor, target)

    assert {:error, %{code: "cursor_cli_integrity_mismatch"}} =
             Harness.probe_cli(Cursor, target)
  end

  test "Gateway public refusal projection preserves the stable code without internal detail" do
    assert Tightbeam.Gateway.adapter_launch_refusal(%{
             code: "DIV-CURSOR-API-KEY-ONLY",
             message: "Cursor requires a banked API key",
             details: %{path: "/secret", hash: "hidden"}
           }) == %{
             code: "DIV-CURSOR-API-KEY-ONLY",
             message: "Cursor requires a banked API key"
           }
  end

  test "Cursor integrity guard refuses every pinned launcher and bundle drift class" do
    base = cursor_target()

    cases = [
      %{base | find_executable: fn _ -> nil end},
      %{base | realpath: fn _ -> {:error, :failed} end},
      %{base | find_executable: fn _ -> "/tmp/wrong-version/cursor-agent" end},
      %{base | sha256: fn _ -> "wrong" end},
      %{
        base
        | sha256: fn path ->
            if Path.basename(path) == "index.js",
              do: "wrong",
              else: "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"
          end
      }
    ]

    Enum.each(cases, fn target ->
      assert {:error, %{code: "cursor_cli_integrity_mismatch"}} =
               Cursor.verify_installed_cli(target)
    end)
  end

  test "every local integrity drift refuses at ensure, probe, and prepare before spawn" do
    base = cursor_target()

    cases = [
      %{base | find_executable: fn _ -> nil end},
      %{base | realpath: fn _ -> {:error, :unreadable} end},
      %{base | find_executable: fn _ -> "/tmp/PATH-fallback/cursor-agent" end},
      %{base | sha256: fn _ -> {:error, :unreadable} end},
      %{base | sha256: fn _ -> "damaged" end},
      %{
        base
        | sha256: fn path ->
            if Path.basename(path) == "index.js",
              do: "damaged-bundle",
              else: "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"
          end
      }
    ]

    Enum.each(cases, &assert_integrity_refusal_at_every_seam/1)
  end

  test "remote command, canonicalization, and hash failures refuse at every seam" do
    parent = self()

    for failure <- [:realpath, :launcher_hash, :bundle_hash] do
      target = %{
        base_dir: "/remote",
        host_name: "vector",
        host_config: %{base_dir: "/remote", ssh: "host"},
        sh: fn argv ->
          command = Enum.join(argv, " ")
          send(parent, {:remote_integrity_command, failure, command})

          cond do
            failure == :realpath and command =~ "realpath" ->
              {"", 1}

            command =~ "realpath" ->
              {"/remote/2026.12.04-3564be9/cursor-agent\n", 0}

            failure == :launcher_hash and command =~ "cursor-agent" ->
              {"bad\n", 0}

            failure == :bundle_hash and command =~ "index.js" ->
              {"bad\n", 0}

            command =~ "cursor-agent" ->
              {"db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735\n", 0}

            command =~ "index.js" ->
              {Cursor.bundle_sha256_for_host!() <> "\n", 0}
          end
        end
      }

      assert_integrity_refusal_at_every_seam(target)
    end

    assert_receive {:remote_integrity_command, _, _}
  end

  test "Cursor projection owns its non-secret config but not execution hooks" do
    owned = Cursor.owned_home_entries()
    assert "cli-config.json" in owned
    refute ".cursor/hooks.json" in owned

    base =
      Path.join(System.tmp_dir!(), "cursor-registration-#{System.unique_integer([:positive])}")

    home = Path.join(base, "home")
    auth = Path.join([base, "auth", "cursor"])
    File.mkdir_p!(auth)
    File.mkdir_p!(Path.join(home, ".tightbeam"))
    File.write!(Path.join(home, ".tightbeam/execution-owned"), "preserve")
    File.write!(Path.join(auth, "cli-config.json"), ~s({"authInfo":{"email":"user@example.com"}}))
    File.ln_s!(Path.join(auth, "cli-config.json"), Path.join(home, "cli-config.json"))

    target = %{
      base_dir: base,
      host_name: "vector",
      host_config: %{base_dir: base, ssh: nil},
      sh: &Tightbeam.Harness.Support.system_cmd/1
    }

    on_exit(fn -> File.rm_rf!(base) end)

    assert %{linked_auth_files: ["cli-config.json"]} =
             Cursor.reconcile_home(target, home, %{
               harness: :cursor,
               machine: "vector",
               auth_dir: auth,
               rails: %{"hooks" => %{"PreToolUse" => []}}
             })

    projected_config = Path.join(home, "cli-config.json")
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(projected_config)
    assert File.read!(projected_config) == File.read!(Path.join(auth, "cli-config.json"))
    assert Bitwise.band(File.stat!(projected_config).mode, 0o777) == 0o640
    assert File.stat!(projected_config).gid == File.stat!(home).gid

    refute File.exists?(Path.join([home, ".cursor", "hooks.json"]))

    refute File.exists?(Path.join(home, "api-key"))
    assert File.read!(Path.join(home, ".tightbeam/execution-owned")) == "preserve"
  end

  defp cursor_target do
    version_dir = "/tmp/2026.12.04-3564be9"

    %{
      base_dir: "/tmp",
      host_name: "vector",
      host_config: %{base_dir: "/tmp", ssh: nil},
      find_executable: fn "cursor-agent" -> Path.join(version_dir, "cursor-agent") end,
      realpath: fn path -> {:ok, path} end,
      sha256: fn path ->
        if Path.basename(path) == "index.js",
          do: Cursor.bundle_sha256_for_host!(),
          else: "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"
      end,
      verify_adapter_shim: fn _shim, _launcher -> :ok end
    }
  end

  defp assert_integrity_refusal_at_every_seam(target) do
    assert {:error, %{code: "cursor_cli_integrity_mismatch"}} =
             Harness.ensure_adapter(Cursor, target)

    assert {:error, %{code: "cursor_cli_integrity_mismatch"}} =
             Harness.probe_cli(Cursor, target)

    assert {:error, %{code: "cursor_cli_integrity_mismatch"}} =
             Harness.prepare_launch(Cursor, target, "/managed",
               cursor_api_key: "in-memory-only",
               common_env: [],
               remote_env: [],
               lineage: "lineage"
             )
  end

  defp sha256(path) do
    path
    |> File.read!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  test "the CLI's admin instructions obtain the same pinned bundle this adapter verifies" do
    # The admin block `tightbeam onboard cursor` prints downloads Cursor's
    # published archive for one exact version and platform and checks two
    # digests. Those values must be the ones this module verifies at every
    # launch, or a host provisioned by the book would be refused.
    elixir = File.read!("lib/tightbeam/harness/cursor.ex")
    rust = File.read!("cli/src/cursor_execution_identity.rs")

    [_, launcher_digest] = Regex.run(~r/@launcher_sha256 "([0-9a-f]{64})"/, elixir)
    assert rust =~ ~s("#{launcher_digest}"), "@launcher_sha256 is not pinned in the CLI"

    # index.js differs per platform; every platform pin this adapter can
    # enforce must be the digest the CLI's admin block prints for it.
    platforms = Cursor.bundle_sha256_by_platform()
    assert map_size(platforms) == 4
    assert Enum.uniq(Map.values(platforms)) |> length() == 4

    for {{os, arch}, digest} <- platforms do
      assert rust =~ ~s("#{digest}"),
             "index.js digest for #{os}/#{arch} (#{digest}) is not pinned in the CLI"

      assert rust =~ ~s("#{os}")
      assert rust =~ ~s("#{arch}")
    end

    assert rust =~ ~s(const CURSOR_VERSION: &str = "#{Cursor.adapter_version()}")

    assert rust =~
             "https://downloads.cursor.com/lab/{CURSOR_VERSION}/{OS}/{ARCH}/agent-cli-package.tar.gz"
  end

  defp restore_enablement(nil), do: Application.delete_env(:tightbeam, :enabled_dormant_harnesses)

  defp restore_enablement(value),
    do: Application.put_env(:tightbeam, :enabled_dormant_harnesses, value)
end
