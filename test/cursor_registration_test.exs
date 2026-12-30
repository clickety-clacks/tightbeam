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
    assert plan[:cmd] == ["/tmp/2026.12.29-c9d2c23/cursor-agent", "acp"]
    refute Enum.join(plan[:cmd], " ") =~ "security"
    refute Enum.join(plan[:cmd], " ") =~ "secret"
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

  test "Cursor launch bypasses a tampered operator-writable managed shim" do
    base = Path.join(System.tmp_dir!(), "cursor-shim-#{System.unique_integer([:positive])}")
    launcher = Path.join([base, "2026.12.29-c9d2c23", "cursor-agent"])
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
              {"/remote/2026.12.29-c9d2c23/cursor-agent\n", 0}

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
    version_dir = "/tmp/2026.12.29-c9d2c23"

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
