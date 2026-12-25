defmodule Tightbeam.PlacementTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  @release_binary Path.expand("../cli/target/release/tightbeam", __DIR__)

  alias Tightbeam.{
    Archetypes,
    Credentials,
    DB,
    Harness,
    HarnessHealth,
    Homes,
    Identity,
    Org,
    Placement,
    Rails
  }

  setup do
    base_dir = Path.join(System.tmp_dir!(), "tb-placement-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base_dir)
    File.write!(Path.join(base_dir, "gateway.json"), JSON.encode!(%{cliToken: "tbc_test"}))
    db = :"placement_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    Archetypes.load!(base_dir)
    Rails.load!(base_dir)

    old_url = Application.get_env(:tightbeam, :advertised_url)

    on_exit(fn ->
      File.rm_rf!(base_dir)
      :persistent_term.erase(Tightbeam.Rails)

      if old_url,
        do: Application.put_env(:tightbeam, :advertised_url, old_url),
        else: Application.delete_env(:tightbeam, :advertised_url)
    end)

    %{base_dir: base_dir, db: db}
  end

  test "account adapter context and projection follow the selected slot", %{
    base_dir: base_dir,
    db: db
  } do
    host = Placement.local_host_name()
    alias Tightbeam.ProviderAccounts
    :ok = ProviderAccounts.ensure_schema(db)
    :ok = ProviderAccounts.ensure_home_schema(db)

    {:ok, account} =
      ProviderAccounts.onboarding_target(db, host, "openai", "codex", "new", "Second")

    id = account["id"]
    key = {:codex, id, host}
    config = %{base_dir: base_dir, db: db, provider_accounts_enabled: true}

    assert Placement.adapter_context(config, key) == [credential_kind: :none]
    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(db, id, %{"identityKey" => "fixture-key"})
    assert Placement.adapter_context(config, key) == [credential_kind: :subscription]

    assert Placement.adapter_context(%{config | provider_accounts_enabled: false}, key) ==
             [credential_kind: :none]

    home = Placement.deliver_home(config, key)
    assert home == Homes.home_path(base_dir, host, :codex, id)

    assert File.read_link!(Path.join(home, "sessions")) ==
             Path.join(Homes.home_path(base_dir, host, :codex), "sessions")
  end

  test "account targets resolve against the owning host", %{base_dir: base_dir, db: db} do
    register_hosts(db, %{
      "remote" => %{ssh: "worker", base_dir: "/srv/tightbeam", cli_bin: "/srv/bin"}
    })

    config = %{base_dir: base_dir, db: db}
    slot = "acct_" <> Tightbeam.Id.uuid4()
    account = %{"host" => "remote", "harness" => "claude", "slot" => slot}

    assert {:ok, %{target: target, home: home}} = Credentials.account_target(config, account)
    assert target.host_config.ssh == "worker"
    assert home == Path.join("/srv/tightbeam/homes/remote/claude-accounts", slot)

    assert {:error, :unknown_host} =
             Credentials.account_target(config, %{account | "host" => "absent"})
  end

  test "a published shared Claude home is projected using flag-off metadata", %{
    base_dir: base_dir,
    db: db
  } do
    host = Placement.local_host_name()
    config = %{base_dir: base_dir, db: db, provider_accounts_enabled: false}
    canonical = Homes.home_path(base_dir, host, :claude)
    home = Homes.login_home(canonical, "fixture")
    metadata = Path.join([canonical, ".tightbeam", "credential.json"])
    File.mkdir_p!(Path.dirname(metadata))

    assert Placement.deliver_home(config, {:claude, "shared", host}) == canonical

    File.write!(
      metadata,
      JSON.encode!(%{"nativeHome" => %{"epoch" => "fixture", "path" => home}})
    )

    assert Placement.deliver_home(config, {:claude, "shared", host}) == home
    assert File.read_link!(Path.join(home, "projects")) == Path.join(canonical, "projects")
  end

  test "harness binary probe resolves versions and classifies missing and failed executables", %{
    base_dir: base_dir
  } do
    cli_bin = Path.join(base_dir, "bin")
    shim = Path.join(cli_bin, "codex")
    File.mkdir_p!(cli_bin)
    File.write!(shim, "#!/bin/sh\n")

    parent = self()

    assert {:ok, %{bin: ^shim, version: "codex-cli 1.2.3"}} =
             Placement.harness_binary_probe(:codex, cli_bin,
               find_executable: fn _ -> flunk("projected codex shim was not preferred") end,
               run: fn command ->
                 send(parent, {:probe_command, command})
                 {"codex-cli 1.2.3\n", 0}
               end
             )

    assert_receive {:probe_command, [^shim, "--version"]}

    assert {:error, :not_found} =
             Placement.harness_binary_probe(:claude, cli_bin,
               find_executable: fn "claude" -> nil end,
               run: fn _ -> flunk("missing executable must not run") end
             )

    assert {:error, {:exec_failed, detail}} =
             Placement.harness_binary_probe(:claude, cli_bin,
               find_executable: fn "claude" -> "/fake/claude" end,
               run: fn ["/fake/claude", "--version"] -> {"broken install\n", 9} end
             )

    assert detail =~ "exit=9"
    assert detail =~ "broken install"

    assert {:error, {:exec_failed, "timed out after 10ms"}} =
             Placement.harness_binary_probe(:claude, cli_bin,
               find_executable: fn "claude" -> "/fake/claude" end,
               run: fn _ -> Process.sleep(100) end,
               timeout: 10
             )

    # A run that raises is reported as the exception it was, and neither it nor the
    # probe output carries a secret onward.
    assert {:error, {:exec_failed, "raised: exec saw [REDACTED:token]"}} =
             Placement.harness_binary_probe(:claude, cli_bin,
               find_executable: fn "claude" -> "/fake/claude" end,
               run: fn _ -> raise "exec saw sk-fixture-SENTINEL-0123456789abcdef" end
             )

    assert {:error, {:exec_failed, detail}} =
             Placement.harness_binary_probe(:claude, cli_bin,
               find_executable: fn "claude" -> "/fake/claude" end,
               run: fn _ -> {"bad key sk-fixture-SENTINEL-0123456789abcdef\n", 3} end
             )

    assert detail == ~s(exit=3 output="bad key [REDACTED:token]")
  end

  test "standalone Antigravity probe has local context when enabled", %{base_dir: base_dir} do
    settings = [:antigravity_interactive, :antigravity_cli, :antigravity_native_home]
    prior = Map.new(settings, &{&1, Application.fetch_env(:tightbeam, &1)})

    on_exit(fn ->
      Enum.each(prior, fn
        {name, {:ok, value}} -> Application.put_env(:tightbeam, name, value)
        {name, :error} -> Application.delete_env(:tightbeam, name)
      end)
    end)

    Application.put_env(:tightbeam, :antigravity_interactive, true)
    Application.put_env(:tightbeam, :antigravity_cli, Path.join(base_dir, "missing-agy"))
    Application.put_env(:tightbeam, :antigravity_native_home, Path.join(base_dir, "native"))

    assert {:error, %{code: code}} =
             Placement.harness_binary_probe(:antigravity, Path.join(base_dir, "bin"))

    assert code in [
             "unsupported_antigravity_interactive_runtime",
             "unverified_antigravity_runtime"
           ]
  end

  test "Antigravity readiness and the durable wrapper use the selected satellite", %{
    base_dir: base_dir,
    db: db
  } do
    alias Tightbeam.Harness.{Antigravity, Support}
    alias Tightbeam.HarnessProcess

    for {key, value} <- [
          antigravity_interactive: true,
          antigravity_cli: "/provisioned/agy",
          antigravity_native_home: "/provisioned/native"
        ] do
      previous = Application.fetch_env(:tightbeam, key)
      Application.put_env(:tightbeam, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, key, value)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)
    end

    destination = "fixture@worker"
    ssh_prefix = ["ssh" | Support.ssh_opts()] ++ [destination, "exec"]
    test_pid = self()

    run = fn argv ->
      send(test_pid, {:probe, argv})
      {~s({"version":"1.5.22"}), 0}
    end

    target = %{host_config: %{ssh: destination, cli_bin: "/target/bin"}, sh: run}

    assert :ok = Antigravity.native_ready(target)
    assert_receive {:probe, argv}
    assert Enum.take(argv, length(ssh_prefix)) == ssh_prefix
    assert "'probe'" in argv

    assert {:error, %{code: "unverified_antigravity_target"}} =
             Antigravity.native_ready(%{target | sh: fn _ -> {"", 1} end})

    assert {:ok, launch} = Antigravity.prepare_launch(target, nil, [])
    assert launch[:antigravity_cli].destination == destination
    assert launch[:antigravity_cli].home == "/provisioned/native"
    assert Enum.take(launch[:cmd], length(ssh_prefix)) == ssh_prefix
    assert "'launch'" in launch[:cmd]

    prepared =
      launch
      |> Keyword.merge(
        process_ssh: destination,
        process_helper: "/target/bin/tightbeam",
        process_identity_dir: base_dir
      )
      |> HarnessProcess.prepare_launch(db, {:antigravity, "shared", "worker"})

    assert {:ok, wrapped} =
             HarnessProcess.verify_satellite_launch(
               db,
               prepared,
               "antigravity",
               launch[:cmd],
               destination
             )

    assert "harness-exec" in wrapped

    assert {:error, :unverified_satellite_launch} =
             HarnessProcess.verify_satellite_launch(
               db,
               Keyword.put(prepared, :cmd, launch[:cmd]),
               "antigravity",
               launch[:cmd],
               destination
             )
  end

  test "hosts registers the gateway machine under its real name; nothing redefines it", %{
    base_dir: base_dir,
    db: db
  } do
    register_hosts(db, %{
      "remote" => %{ssh: "worker", base_dir: "/srv/tightbeam", cli_bin: "/srv/bin"},
      "testhost" => %{ssh: "forbidden", base_dir: "/wrong", cli_bin: "/wrong/bin"}
    })

    hosts = Placement.hosts(base_dir, db)
    assert Placement.local_host_name() == "testhost"
    assert hosts["testhost"] == %{ssh: nil, base_dir: base_dir, cli_bin: nil}
    refute Map.has_key?(hosts, "local")
    assert hosts["remote"].ssh == "worker"
  end

  test "harness env overlay schema is exact and a fresh store has zero rows", %{db: db} do
    assert {:ok,
            [
              [0, "host", "TEXT", 1, nil, 1],
              [1, "harness", "TEXT", 1, nil, 2],
              [2, "name", "TEXT", 1, nil, 3],
              [3, "value", "TEXT", 1, nil, 0],
              [4, "setBy", "TEXT", 1, nil, 0],
              [5, "setAt", "INTEGER", 1, nil, 0]
            ]} = DB.query(db, "PRAGMA table_info(harness_env_overlays)")

    assert Placement.env_overlays(db) == []
  end

  test "resolve defaults to first allowed host and explains denials" do
    archetype = %{Archetypes.builtin_default() | where: ["work-1", "work-2"]}
    hosts = %{"work-1" => %{ssh: "e", base_dir: "/e"}}

    assert Placement.resolve(archetype, nil, hosts) == {:ok, "work-1"}
    assert Placement.resolve(archetype, "work-1", hosts) == {:ok, "work-1"}

    assert {:error, %{code: "host_not_allowed", message: message}} =
             Placement.resolve(archetype, "lab2", hosts)

    assert message =~ "lab2"
    assert message =~ "work-1, work-2"

    assert {:error, %{code: "unknown_host", message: unknown}} =
             Placement.resolve(archetype, "work-2", hosts)

    assert unknown =~ "work-2"
  end

  test "adapter context refuses an unreadable credential kind with its cause", %{
    base_dir: base_dir,
    db: db
  } do
    host = "unreadable-#{System.unique_integer([:positive])}"
    store = Homes.home_path(base_dir, host, :claude)
    target = Path.join(base_dir, "credential-target")
    File.mkdir_p!(target)
    File.mkdir_p!(Path.dirname(store))
    File.ln_s!(target, store)

    server = Credentials.server(host)

    start_supervised!(%{
      id: server,
      start: {Credentials, :start_link, [[name: server, base_dir: base_dir, machine: host]]}
    })

    reason =
      {:credential_store_unreadable, %{path: store, found: :symlink, expected: :directory}}

    config = %{base_dir: base_dir, db: db}

    error =
      assert_raise Placement.Refusal, fn ->
        Placement.adapter_context(config, {:claude, "shared", host})
      end

    assert error.code == "credential_store_unreadable"
    assert error.host == host
    assert error.harness == "claude"
    assert error.message =~ inspect(reason)
  end

  test "Pi adapter context accepts a named local provider when OpenCode is absent", %{
    base_dir: base_dir,
    db: db
  } do
    config = %{
      base_dir: base_dir,
      db: db,
      credential_kind: fn
        :opencode_go, "testhost" -> {:error, :missing}
        :local_openai, "testhost" -> :api_key
      end
    }

    assert [credential_kind: :api_key] =
             Placement.adapter_context(config, {:pi, "shared", "testhost"})
  end

  test "workdir_path names a disappeared host instead of falling back to the gateway", %{
    base_dir: base_dir,
    db: db
  } do
    register_hosts(db, %{
      "worker1" => %{ssh: "worker1", base_dir: "/srv/tightbeam", cli_bin: nil}
    })

    session = %{
      session_key: "remote-session",
      host: "worker1",
      harness: "claude",
      cli_token: "secret"
    }

    remote_workdir = Placement.workdir_path(%{base_dir: base_dir, db: db}, session)
    assert String.starts_with?(remote_workdir, "/srv/tightbeam/work/")

    :ok = DB.execute(db, "DELETE FROM hosts WHERE name='worker1'")

    {error, stacktrace} =
      try do
        Placement.workdir_path(%{base_dir: base_dir, db: db}, session)
        flunk("workdir_path accepted a disappeared host")
      rescue
        error in Placement.Refusal -> {error, __STACKTRACE__}
      end

    assert error.code == "unknown_host"
    assert error.host == "worker1"
    assert error.harness == "claude"
    assert error.message =~ "host worker1 is not configured for claude"
    assert error.message =~ "tightbeam assimilate <ssh-dest> --name worker1"
    assert {Placement, :workdir_path, 2, _location} = Enum.at(stacktrace, 1)
    refute File.exists?(Path.join(base_dir, "work"))
  end

  test "holder_workdir independently names a disappeared host instead of falling back", %{
    base_dir: base_dir,
    db: db
  } do
    register_hosts(db, %{
      "worker1" => %{ssh: "worker1", base_dir: "/srv/tightbeam", cli_bin: nil}
    })

    session = %{
      session_key: "remote-holder",
      host: "worker1",
      harness: "codex",
      cli_token: "secret"
    }

    :ok = DB.execute(db, "DELETE FROM hosts WHERE name='worker1'")

    {error, stacktrace} =
      try do
        Placement.holder_workdir(%{base_dir: base_dir, db: db, port: 4000}, session)
        flunk("holder_workdir accepted a disappeared host")
      rescue
        error in Placement.Refusal -> {error, __STACKTRACE__}
      end

    assert error.code == "unknown_host"
    assert error.host == "worker1"
    assert error.harness == "codex"
    assert error.message =~ "host worker1 is not configured for codex"
    assert error.message =~ "tightbeam assimilate <ssh-dest> --name worker1"
    assert {Placement, :holder_workdir, 2, _location} = Enum.at(stacktrace, 1)
    refute File.exists?(Path.join(base_dir, "work"))
  end

  test "holder_workdir writes the current qualified archetype scope beside the session", %{
    base_dir: base_dir,
    db: db
  } do
    register_hosts(db, %{
      "testhost" => %{ssh: nil, base_dir: base_dir, cli_bin: nil}
    })

    rails_dir = Path.join([base_dir, "identity", "rails"])
    File.mkdir_p!(rails_dir)

    File.write!(Path.join(rails_dir, "scoped.toml"), """
    [[statute]]
    name = "coder-only"
    on = "tool-call"
    archetypes = ["agentic-engineering.coder"]
    tool = "Bash"
    pattern = "protected"
    text = "Coder-only law"
    """)

    Rails.load!(base_dir)

    session = %{
      session_key: "scope-holder",
      host: "testhost",
      harness: "codex",
      archetype: "agentic-engineering.coder",
      cli_token: "test-token"
    }

    path = Placement.holder_workdir(%{base_dir: base_dir, db: db, port: 4321}, session)
    scope_path = Path.join(path, Rails.session_scope_filename())
    scope = File.read!(scope_path) |> JSON.decode!()

    assert scope == %{
             "archetype" => "agentic-engineering.coder",
             "statutes" => ["coder-only"]
           }

    assert Bitwise.band(File.stat!(scope_path).mode, 0o777) == 0o644
    assert File.read!(Path.join(path, ".tightbeam-session")) =~ "test-token"
    refute File.read!(scope_path) =~ "test-token"

    Placement.holder_workdir(
      %{base_dir: base_dir, db: db, port: 4321},
      %{session | archetype: "agentic-engineering.reviewer-code"}
    )

    updated_scope = File.read!(scope_path) |> JSON.decode!()

    assert updated_scope == %{
             "archetype" => "agentic-engineering.reviewer-code",
             "statutes" => []
           }
  end

  test "remote holder_workdir stages the current archetype without the session token", %{
    base_dir: base_dir,
    db: db
  } do
    register_hosts(db, %{
      "worker" => %{ssh: "worker", base_dir: "/srv/tightbeam", cli_bin: nil}
    })

    Application.put_env(:tightbeam, :advertised_url, "https://gateway.example")
    parent = self()

    sh_out = fn command ->
      send(parent, {:remote_scope_read, command})
      if "cat" in command, do: {"", 1}, else: {"", 0}
    end

    sh = fn command ->
      case command do
        ["rsync" | _] ->
          stage_file = Enum.at(command, -2)

          send(
            parent,
            {:staged_workdir_file, Path.basename(stage_file), File.read!(stage_file),
             Bitwise.band(File.stat!(stage_file).mode, 0o777), command}
          )

        ["ssh" | _] ->
          send(parent, {:remote_scope_chmod, command})
      end

      {"", 0}
    end

    session = %{
      session_key: "remote-scope-holder",
      host: "worker",
      harness: "codex",
      archetype: "agentic-engineering.coder",
      cli_token: "test-token"
    }

    path =
      Placement.holder_workdir(
        %{base_dir: base_dir, db: db, port: 4321, sh: sh, sh_out: sh_out},
        session
      )

    assert_receive {:staged_workdir_file, ".tightbeam-session", token_content, 0o600, _}
    assert token_content =~ "test-token"

    assert_receive {:staged_workdir_file, ".tightbeam-rail-scope.json", scope_content, 0o644,
                    scope_rsync}

    assert scope_content == Rails.session_scope_content("agentic-engineering.coder")
    refute scope_content =~ "test-token"
    assert List.last(scope_rsync) == "worker:#{path}/"

    assert_receive {:remote_scope_chmod, chmod}
    assert List.last(chmod) == Path.join(path, Rails.session_scope_filename())
    assert Enum.at(chmod, -2) == "644"
  end

  test "materialize_identity names a disappeared session host", %{
    base_dir: base_dir,
    db: db
  } do
    session = %{
      session_key: "vanished-materialization",
      host: "worker1",
      harness: "codex",
      cli_token: "secret"
    }

    expected =
      "host worker1 is not configured for codex; run tightbeam assimilate <ssh-dest> " <>
        "--name worker1"

    error =
      assert_raise Placement.Refusal, fn ->
        Placement.materialize_identity(
          %{base_dir: base_dir, db: db},
          session,
          %{revision: "abc", skills: %{}}
        )
      end

    assert error.code == "unknown_host"
    assert error.message == expected
  end

  test "move_workdir copies local to local", %{base_dir: base_dir, db: db} do
    old_base = Path.join(base_dir, "old-local")
    new_base = Path.join(base_dir, "new-local")

    register_hosts(db, %{
      "old-local" => %{ssh: nil, base_dir: old_base, cli_bin: nil},
      "new-local" => %{ssh: nil, base_dir: new_base, cli_bin: nil}
    })

    source = test_workdir(old_base, "session-1")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "memory.md"), "remember")
    File.write!(Path.join(source, ".tightbeam-session"), "secret")

    assert :ok =
             Placement.move_workdir(
               %{base_dir: base_dir, db: db},
               "session-1",
               "old-local",
               "new-local"
             )

    assert File.read!(Path.join(test_workdir(new_base, "session-1"), "memory.md")) == "remember"
    refute File.exists?(Path.join(source, ".tightbeam-session"))

    assert File.read!(Path.join(test_workdir(new_base, "session-1"), ".tightbeam-session")) ==
             "secret"
  end

  test "ensure_workdir converges local content, mode, and git exclude", %{base_dir: base_dir} do
    path = Path.join(base_dir, "local-work")
    content = JSON.encode!(%{url: "http://127.0.0.1:4321", token: "tbs_secret", sessionKey: "s1"})

    assert :ok = Placement.ensure_workdir(%{ssh: nil, base_dir: base_dir}, path, content, [])
    file = Path.join(path, ".tightbeam-session")
    assert File.read!(file) == content
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    refute File.exists?(Path.join(path, ".git"))

    File.mkdir_p!(Path.join([path, ".git", "info"]))
    exclude = Path.join([path, ".git", "info", "exclude"])
    File.write!(exclude, "*.beam")
    assert :ok = Placement.ensure_workdir(%{ssh: nil, base_dir: base_dir}, path, content, [])

    assert File.read!(exclude) ==
             "*.beam\n.tightbeam-session\n.tightbeam-rail-scope.json\n"

    assert :ok = Placement.ensure_workdir(%{ssh: nil, base_dir: base_dir}, path, content, [])
    assert length(Regex.scan(~r/^\.tightbeam-session$/m, File.read!(exclude))) == 1
    assert length(Regex.scan(~r/^\.tightbeam-rail-scope\.json$/m, File.read!(exclude))) == 1

    File.write!(file, "tampered")
    assert :ok = Placement.ensure_workdir(%{ssh: nil, base_dir: base_dir}, path, content, [])
    assert File.read!(file) == content

    File.chmod!(file, 0o644)
    assert :ok = Placement.ensure_workdir(%{ssh: nil, base_dir: base_dir}, path, content, [])
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
  end

  test "ensure_workdir remote compare uses stdout-only pinned probe and stages on mismatch", %{
    base_dir: base_dir
  } do
    path = "/remote/tb/work/digest"
    content = ~s({"url":"https://gateway","token":"tbs_secret","sessionKey":"s1"})
    parent = self()

    sh_out = fn command ->
      send(parent, {:sh_out, command})
      {"", 0}
    end

    sh = fn command ->
      stage_file = Enum.at(command, -2)

      send(
        parent,
        {:stage, File.read!(stage_file), Bitwise.band(File.stat!(stage_file).mode, 0o777)}
      )

      send(parent, {:sh, command})
      {"", 0}
    end

    assert :ok =
             Placement.ensure_workdir(
               %{ssh: "worker", base_dir: "/remote/tb"},
               path,
               content,
               base_dir: base_dir,
               sh: sh,
               sh_out: sh_out
             )

    assert_receive {:sh_out, compare}
    command = List.last(compare)
    assert command =~ "mkdir -p #{path} &&"
    assert command =~ "find #{path}/.tightbeam-session -maxdepth 0 -perm 600 -print"
    assert command =~ "| grep -q . && cat #{path}/.tightbeam-session"
    assert command =~ "for entry in .tightbeam-session .tightbeam-rail-scope.json"
    assert_receive {:stage, ^content, 0o600}
    assert_receive {:sh, rsync}
    assert List.last(rsync) == "worker:#{path}/"
    refute Enum.any?(compare ++ rsync, &String.contains?(&1, "tbs_secret"))
    refute File.exists?(Path.join([base_dir, "staging", "session-files", "digest"]))

    converged_out = fn command ->
      send(parent, {:converged, command})
      {content, 0}
    end

    assert :ok =
             Placement.ensure_workdir(
               %{ssh: "worker", base_dir: "/remote/tb"},
               path,
               content,
               base_dir: base_dir,
               sh: fn command -> flunk("unexpected command: #{inspect(command)}") end,
               sh_out: converged_out
             )

    assert_receive {:converged, _}
  end

  test "ensure_workdir remote failures raise and always remove staging", %{base_dir: base_dir} do
    path = "/remote/tb/work/failure"

    assert_raise RuntimeError, ~r/remote workdir ensure failed/, fn ->
      Placement.ensure_workdir(
        %{ssh: "worker", base_dir: "/remote/tb"},
        path,
        "tbs_content",
        base_dir: base_dir,
        sh_out: fn _ -> {"", 255} end
      )
    end

    assert_raise RuntimeError, ~r/command failed/, fn ->
      Placement.ensure_workdir(
        %{ssh: "worker", base_dir: "/remote/tb"},
        path,
        "tbs_content",
        base_dir: base_dir,
        sh_out: fn _ -> {"", 0} end,
        sh: fn _ -> {"", 1} end
      )
    end

    refute File.exists?(Path.join([base_dir, "staging", "session-files", "failure"]))
  end

  test "provision_endpoint writes only to satellites and always cleans its staging", %{
    base_dir: base_dir
  } do
    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:11373")
    parent = self()

    sh = fn command ->
      send(parent, {:sh, command})
      {"", 0}
    end

    # The gateway's own machine is not a satellite: hosts/1 shadows its registry
    # entry with the synthetic local one, and its gateway.json is boot-owned.
    assert :ok =
             Placement.provision_endpoint(
               base_dir,
               Placement.local_host_name(),
               %{ssh: "dev@#{Placement.local_host_name()}", base_dir: "/remote/tb"},
               sh: fn command -> flunk("unexpected command: #{inspect(command)}") end
             )

    assert :ok =
             Placement.provision_endpoint(base_dir, "gateway-host", %{
               ssh: nil,
               base_dir: base_dir
             })

    assert :ok =
             Placement.provision_endpoint(
               base_dir,
               "worker",
               %{ssh: "dev@worker", base_dir: "~/.tightbeam"},
               sh: sh
             )

    assert_receive {:sh, mkdir}
    assert mkdir == ["ssh"] ++ ssh_opts() ++ ["dev@worker", "mkdir", "-p", "~/.tightbeam"]
    assert_receive {:sh, rsync}
    assert List.last(rsync) == "dev@worker:~/.tightbeam/"
    refute File.exists?(Path.join([base_dir, "staging", "gateway-files", "worker"]))

    assert_raise RuntimeError, ~r/command failed/, fn ->
      Placement.provision_endpoint(
        base_dir,
        "worker",
        %{ssh: "dev@worker", base_dir: "/remote/tb"},
        sh: fn _ -> {"", 255} end
      )
    end

    refute File.exists?(Path.join([base_dir, "staging", "gateway-files", "worker"]))
  end

  defp ssh_opts, do: ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]

  test "move_workdir fails on a real local token removal error", %{base_dir: base_dir, db: db} do
    old_base = Path.join(base_dir, "old-remove-error")
    new_base = Path.join(base_dir, "new-remove-error")

    register_hosts(db, %{
      "old-remove-error" => %{ssh: nil, base_dir: old_base, cli_bin: nil},
      "new-remove-error" => %{ssh: nil, base_dir: new_base, cli_bin: nil}
    })

    source = test_workdir(old_base, "remove-error")
    File.mkdir_p!(Path.join(source, ".tightbeam-session"))

    assert {:error, message} =
             Placement.move_workdir(
               %{base_dir: base_dir, db: db},
               "remove-error",
               "old-remove-error",
               "new-remove-error"
             )

    assert message =~ "source session token removal failed"
  end

  test "move_workdir rsyncs local to remote", %{base_dir: base_dir, db: db} do
    old_base = Path.join(base_dir, "old-local")

    register_hosts(db, %{
      "old-local" => %{ssh: nil, base_dir: old_base, cli_bin: nil},
      "remote" => %{ssh: "remote", base_dir: "/remote/tb", cli_bin: nil}
    })

    source = test_workdir(old_base, "session-2")
    destination = test_workdir("/remote/tb", "session-2")
    File.mkdir_p!(source)
    parent = self()

    sh = fn command ->
      send(parent, {:command, command})
      {"", 0}
    end

    assert :ok =
             Placement.move_workdir(
               %{base_dir: base_dir, db: db, sh: sh},
               "session-2",
               "old-local",
               "remote"
             )

    assert [mkdir, rsync] = collect_commands([])

    assert mkdir == [
             "ssh",
             "-o",
             "BatchMode=yes",
             "-o",
             "ConnectTimeout=5",
             "remote",
             "mkdir",
             "-p",
             destination
           ]

    assert rsync == [
             "rsync",
             "-a",
             "-e",
             "ssh -o BatchMode=yes -o ConnectTimeout=5",
             source <> "/",
             "remote:#{destination}/"
           ]
  end

  test "verified moves copy equal path strings across different hosts", %{
    base_dir: base_dir,
    db: db
  } do
    register_hosts(db, %{
      "source" => %{ssh: nil, base_dir: base_dir, cli_bin: nil},
      "remote" => %{ssh: "remote", base_dir: base_dir, cli_bin: nil}
    })

    path = test_workdir(base_dir, "same-path-session")
    File.mkdir_p!(path)
    parent = self()

    sh = fn command ->
      send(parent, {:command, command})
      {"", 0}
    end

    config = %{base_dir: base_dir, db: db, sh: sh}
    assert :ok = Placement.move_workdir(config, "same-path-session", "source", "remote")
    assert [] = collect_commands([])

    assert :ok =
             Placement.move_workdir(
               config,
               "same-path-session",
               "source",
               "remote",
               fn ^path, ^path -> :ok end
             )

    assert [_mkdir, rsync] = collect_commands([])
    assert List.last(rsync) == "remote:#{path}/"
  end

  test "move_workdir rsyncs remote to local", %{base_dir: base_dir, db: db} do
    new_base = Path.join(base_dir, "new-local")

    register_hosts(db, %{
      "remote" => %{ssh: "remote", base_dir: "/remote/tb", cli_bin: nil},
      "new-local" => %{ssh: nil, base_dir: new_base, cli_bin: nil}
    })

    source = test_workdir("/remote/tb", "session-3")
    destination = test_workdir(new_base, "session-3")
    parent = self()

    sh = fn command ->
      send(parent, {:command, command})
      {"", 0}
    end

    assert :ok =
             Placement.move_workdir(
               %{base_dir: base_dir, db: db, sh: sh},
               "session-3",
               "remote",
               "new-local"
             )

    assert [probe, rsync, cleanup] = collect_commands([])

    assert probe == [
             "ssh",
             "-o",
             "BatchMode=yes",
             "-o",
             "ConnectTimeout=5",
             "remote",
             "test",
             "-d",
             source
           ]

    assert rsync == [
             "rsync",
             "-a",
             "-e",
             "ssh -o BatchMode=yes -o ConnectTimeout=5",
             "remote:#{source}/",
             destination <> "/"
           ]

    assert cleanup == [
             "ssh",
             "-o",
             "BatchMode=yes",
             "-o",
             "ConnectTimeout=5",
             "remote",
             "rm",
             "-f",
             Path.join(source, ".tightbeam-session")
           ]
  end

  test "move_workdir stages remote to remote through the gateway", %{base_dir: base_dir, db: db} do
    register_hosts(db, %{
      "old-remote" => %{ssh: "old-remote", base_dir: "/old/tb", cli_bin: nil},
      "new-remote" => %{ssh: "new-remote", base_dir: "/new/tb", cli_bin: nil}
    })

    source = test_workdir("/old/tb", "session-4")
    destination = test_workdir("/new/tb", "session-4")
    stage = Path.join([base_dir, "staging", "workdir-moves", Path.basename(source)])
    parent = self()

    sh = fn command ->
      send(parent, {:command, command})
      {"", 0}
    end

    assert :ok =
             Placement.move_workdir(
               %{base_dir: base_dir, db: db, sh: sh},
               "session-4",
               "old-remote",
               "new-remote"
             )

    assert [probe, pull, mkdir, push, cleanup] = collect_commands([])

    assert probe == [
             "ssh",
             "-o",
             "BatchMode=yes",
             "-o",
             "ConnectTimeout=5",
             "old-remote",
             "test",
             "-d",
             source
           ]

    assert Enum.at(pull, -2) == "old-remote:#{source}/"
    assert List.last(pull) == stage <> "/"

    assert mkdir == [
             "ssh",
             "-o",
             "BatchMode=yes",
             "-o",
             "ConnectTimeout=5",
             "new-remote",
             "mkdir",
             "-p",
             destination
           ]

    assert Enum.at(push, -2) == stage <> "/"
    assert List.last(push) == "new-remote:#{destination}/"
    assert List.last(cleanup) == Path.join(source, ".tightbeam-session")
    assert Enum.at(cleanup, -3) == "rm"
    assert Enum.at(cleanup, -2) == "-f"
    refute File.exists?(stage)
  end

  # #46: the local adapter must resolve under the host's OWN base_dir for EVERY
  # harness. This existed only for codex, so restoring claude's sibling-checkout
  # path passed the whole suite — the exact regression the ticket is about.
  test "every harness resolves its local adapter under base_dir, never a sibling checkout",
       %{base_dir: base_dir, db: db} do
    place_pi_adapter!(base_dir)
    execution_home = Path.join(base_dir, "cursor-execution-test-home")
    File.mkdir_p!(execution_home)

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: Path.join(base_dir, "bin"),
      cursor_execution_home: execution_home,
      cursor_rails_publisher: @release_binary,
      credential_kind: :api_key,
      harness_target_overrides: %{
        find_executable: fn _ -> Path.join([base_dir, "2026.12.23-045d656", "cursor-agent"]) end,
        realpath: fn path -> {:ok, path} end,
        sha256: fn path ->
          if Path.basename(path) == "index.js",
            do: Tightbeam.Harness.Cursor.bundle_sha256_for_host!(),
            else: "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"
        end,
        verify_adapter_shim: fn _shim, _launcher -> :ok end
      }
    }

    cursor_auth = Path.join([base_dir, "auth", "cursor"])
    File.mkdir_p!(cursor_auth)
    File.write!(Path.join(cursor_auth, "api-key"), "fixture-cursor-key\n")

    # A harness that runs the host's own program has no adapter to resolve.
    for module <- Tightbeam.Harness.all(),
        is_nil(Tightbeam.Harness.adapter_path(module, config)) do
      opts = Placement.adapter_opts!(config, {module.id(), "shared", "testhost"})
      binary = hd(opts[:cmd])

      if module.id() == :cursor do
        assert opts[:cmd] == [binary, "acp"]
        assert Path.basename(Path.dirname(binary)) == "2026.12.23-045d656"
      else
        assert String.ends_with?(
                 binary,
                 Path.join(["adapters", "node_modules", ".bin", Path.basename(binary)])
               ),
               "#{module.wire_name()} local adapter is not under <base_dir>/adapters: #{binary}"
      end

      # The base_dir's unique final segment, rather than a prefix compare: macOS
      # resolves /var through /private and the two sides disagree on which form.
      assert String.contains?(binary, Path.basename(base_dir)),
             "#{module.wire_name()} local adapter is not inside this org's base_dir: #{binary}"

      refute binary =~ "src/tightbeam/node_modules",
             "#{module.wire_name()} still resolves to the retired sibling checkout: #{binary}"
    end
  end

  test "Cursor kind refusal precedes toolchain and home side effects", %{
    base_dir: base_dir,
    db: db
  } do
    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: Path.join(base_dir, "bin"),
      credential_kind: :arbitrary_invalid,
      sh: fn _ -> flunk("credential refusal executed a target command") end,
      harness_target_overrides: %{
        find_executable: fn _ -> flunk("credential refusal resolved an executable") end
      }
    }

    assert {:error, %{code: "DIV-CURSOR-API-KEY-ONLY"}} =
             Placement.adapter_opts(config, {:cursor, "shared", "testhost"})

    refute File.exists?(Tightbeam.Homes.home_path(base_dir, "testhost", :cursor))
  end

  test "Cursor launch keeps the digest returned by the rails projection", %{
    base_dir: base_dir,
    db: db
  } do
    execution_home = Path.join(base_dir, "cursor-execution-test-home")
    hooks_path = Path.join(execution_home, ".cursor/hooks.json")
    File.mkdir_p!(execution_home)

    expected_digest =
      Rails.hook_settings(:cursor)
      |> Tightbeam.Harness.CursorRails.compile(
        path:
          Tightbeam.Harness.Cursor.helper_path_dir() <>
            ":" <> Path.join(base_dir, "bin") <> ":" <> (System.get_env("PATH") || "")
      )
      |> JSON.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: Path.join(base_dir, "bin"),
      cursor_execution_home: execution_home,
      cursor_rails_publisher: @release_binary,
      credential_kind: :api_key,
      harness_target_overrides: %{
        find_executable: fn _ -> Path.join([base_dir, "2026.12.23-045d656", "cursor-agent"]) end,
        realpath: fn path -> {:ok, path} end,
        sha256: fn path ->
          File.write!(hooks_path, "tampered-after-projection")

          if Path.basename(path) == "index.js",
            do: Tightbeam.Harness.Cursor.bundle_sha256_for_host!(),
            else: "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"
        end,
        verify_adapter_shim: fn _shim, _launcher -> :ok end
      }
    }

    cursor_auth = Path.join([base_dir, "auth", "cursor"])
    File.mkdir_p!(cursor_auth)
    File.write!(Path.join(cursor_auth, "api-key"), "fixture-cursor-key\n")

    opts = Placement.adapter_opts!(config, {:cursor, "shared", "testhost"})

    assert File.read!(hooks_path) == "tampered-after-projection"
    assert opts[:cursor_rails_sha256] == expected_digest

    refute opts[:cursor_rails_sha256] ==
             Base.encode16(:crypto.hash(:sha256, "tampered-after-projection"), case: :lower)
  end

  test "Cursor rails delivery refuses a planted leaf symlink and preserves its target", %{
    base_dir: base_dir,
    db: db
  } do
    execution_home = Path.join(base_dir, "cursor-execution-leaf-symlink")
    cursor_dir = Path.join(execution_home, ".cursor")
    File.mkdir_p!(cursor_dir)
    external = Path.join(base_dir, "operator-hooks-target")
    File.write!(external, "operator bytes")
    File.chmod!(external, 0o600)
    File.ln_s!(external, Path.join(cursor_dir, "hooks.json"))

    cursor_auth = Path.join([base_dir, "auth", "cursor"])
    File.mkdir_p!(cursor_auth)
    File.write!(Path.join(cursor_auth, "api-key"), "fixture-cursor-key\n")

    error =
      assert_raise ArgumentError, fn ->
        Placement.adapter_opts!(
          cursor_config(base_dir, db, execution_home),
          {:cursor, "shared", "testhost"}
        )
      end

    assert error.message =~ "hooks.json is not a regular file"
    assert File.read!(external) == "operator bytes"
    assert Bitwise.band(File.stat!(external).mode, 0o777) == 0o600
  end

  test "Cursor rails delivery refuses a planted parent symlink and preserves its target", %{
    base_dir: base_dir,
    db: db
  } do
    execution_home = Path.join(base_dir, "cursor-execution-parent-symlink")
    external = Path.join(base_dir, "operator-cursor-target")
    File.mkdir_p!(execution_home)
    File.mkdir_p!(external)
    File.write!(Path.join(external, "hooks.json"), "operator bytes")
    File.ln_s!(external, Path.join(execution_home, ".cursor"))

    cursor_auth = Path.join([base_dir, "auth", "cursor"])
    File.mkdir_p!(cursor_auth)
    File.write!(Path.join(cursor_auth, "api-key"), "fixture-cursor-key\n")

    error =
      assert_raise ArgumentError, fn ->
        Placement.adapter_opts!(
          cursor_config(base_dir, db, execution_home),
          {:cursor, "shared", "testhost"}
        )
      end

    assert error.message =~ ".cursor is not a no-follow directory"
    assert File.read!(Path.join(external, "hooks.json")) == "operator bytes"
  end

  test "Cursor rail refresh does not follow a projection-home parent symlink", %{
    base_dir: base_dir,
    db: db
  } do
    execution_home = Path.join(base_dir, "cursor-execution-projection-parent")
    File.mkdir_p!(execution_home)

    cursor_auth = Path.join([base_dir, "auth", "cursor"])
    File.mkdir_p!(cursor_auth)
    File.write!(Path.join(cursor_auth, "api-key"), "fixture-cursor-key\n")

    config = cursor_config(base_dir, db, execution_home)
    home = Placement.deliver_home(config, {:cursor, "shared", "testhost"})
    initial_execution_hooks = File.read!(Path.join(execution_home, ".cursor/hooks.json"))
    refute File.exists?(Path.join(home, ".cursor"))

    external = Path.join(base_dir, "operator-projection-parent")
    target = Path.join(external, "hooks.json")
    File.mkdir_p!(external)
    File.write!(target, "operator sentinel")
    File.chmod!(target, 0o600)
    File.ln_s!(external, Path.join(home, ".cursor"))

    install_statute(base_dir, "refreshed rail sentinel")
    Rails.load!(base_dir)
    opts = Placement.adapter_opts!(config, {:cursor, "shared", "testhost"})

    assert File.read!(target) == "operator sentinel"
    assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o600
    assert File.lstat!(Path.join(home, ".cursor")).type == :symlink

    execution_hooks = File.read!(Path.join(execution_home, ".cursor/hooks.json"))
    refute execution_hooks == initial_execution_hooks

    assert opts[:cursor_rails_sha256] ==
             Base.encode16(:crypto.hash(:sha256, execution_hooks), case: :lower)
  end

  defp cursor_config(base_dir, db, execution_home) do
    %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: Path.join(base_dir, "bin"),
      cursor_execution_home: execution_home,
      cursor_rails_publisher: @release_binary,
      credential_kind: :api_key,
      harness_target_overrides: %{
        find_executable: fn _ -> Path.join([base_dir, "2026.12.23-045d656", "cursor-agent"]) end,
        realpath: fn path -> {:ok, path} end,
        sha256: fn path ->
          if Path.basename(path) == "index.js",
            do: Tightbeam.Harness.Cursor.bundle_sha256_for_host!(),
            else: "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"
        end,
        verify_adapter_shim: fn _shim, _launcher -> :ok end
      }
    }
  end

  test "Cursor launch keeps GH_CONFIG_DIR on the canonical bank and carries the root-owned helper dir first",
       %{base_dir: base_dir, db: db} do
    execution_home = Path.join(base_dir, "cursor-execution-test-home")
    File.mkdir_p!(execution_home)
    banked = Tightbeam.GithubAuth.config_dir(base_dir)
    File.mkdir_p!(banked)
    File.write!(Path.join(banked, "hosts.yml"), "github.com:\n  oauth_token: fixture\n")
    File.chmod!(Path.join(base_dir, "auth"), 0o700)
    File.chmod!(Path.join([base_dir, "auth", "github"]), 0o700)
    File.chmod!(banked, 0o700)

    cursor_auth = Path.join([base_dir, "auth", "cursor"])
    File.mkdir_p!(cursor_auth)
    File.write!(Path.join(cursor_auth, "api-key"), "fixture-cursor-key\n")

    opts =
      Placement.adapter_opts!(
        cursor_config(base_dir, db, execution_home),
        {:cursor, "shared", "testhost"}
      )

    # Path-only credential rule: no copy of the GitHub config anywhere in the projection.
    assert {"GH_CONFIG_DIR", banked} in opts[:env]
    home = Tightbeam.Homes.home_path(base_dir, "testhost", :cursor)
    refute File.exists?(Path.join(home, "gh"))

    # Unprovisioned test host (no tightbeam-workspace on the execution home): the
    # bank is left exactly as onboarding keeps it.
    assert Bitwise.band(File.stat!(banked).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(Path.join(base_dir, "auth")).mode, 0o777) == 0o700

    # The wrapped rails resolve `tightbeam` from the root-owned helper dir before
    # anything under the operator's base, then the harness PATH for `gh`.
    hooks = JSON.decode!(File.read!(Path.join(execution_home, ".cursor/hooks.json")))

    expected_path =
      Tightbeam.Harness.Cursor.helper_path_dir() <>
        ":" <> Path.join(base_dir, "bin") <> ":" <> (System.get_env("PATH") || "")

    for %{"command" => command} <- hooks["hooks"]["beforeShellExecution"] do
      assert String.starts_with?(command, "PATH='#{expected_path}':\"$PATH\"; export PATH; ")
    end
  end

  test "Cursor projection never harvests the home-side cli-config back into the bank",
       %{base_dir: base_dir, db: db} do
    execution_home = Path.join(base_dir, "cursor-execution-test-home")
    File.mkdir_p!(execution_home)
    cursor_auth = Path.join([base_dir, "auth", "cursor"])
    File.mkdir_p!(cursor_auth)
    File.write!(Path.join(cursor_auth, "api-key"), "fixture-cursor-key\n")
    File.write!(Path.join(cursor_auth, "cli-config.json"), ~s({"version":1,"trusted":false}))

    config = cursor_config(base_dir, db, execution_home)
    Placement.adapter_opts!(config, {:cursor, "shared", "testhost"})

    # An execution-controlled replacement of the projected copy (the projection
    # root is group-writable by uid 503) must never reach the operator store.
    home = Tightbeam.Homes.home_path(base_dir, "testhost", :cursor)
    projected = Path.join(home, "cli-config.json")
    File.rm!(projected)
    File.write!(projected, ~s({"version":1,"trusted":true,"planted":true}))

    Placement.adapter_opts!(config, {:cursor, "shared", "testhost"})

    assert File.read!(Path.join(cursor_auth, "cli-config.json")) ==
             ~s({"version":1,"trusted":false})

    # ...and the projection is re-materialized from the bank, not the planted file.
    assert File.read!(projected) == ~s({"version":1,"trusted":false})
  end

  test "Cursor cli-config projection does not write through a planted symlink",
       %{base_dir: base_dir, db: db} do
    execution_home = Path.join(base_dir, "cursor-execution-test-home")
    File.mkdir_p!(execution_home)
    cursor_auth = Path.join([base_dir, "auth", "cursor"])
    File.mkdir_p!(cursor_auth)
    File.write!(Path.join(cursor_auth, "api-key"), "fixture-cursor-key\n")
    File.write!(Path.join(cursor_auth, "cli-config.json"), ~s({"version":1}))

    home = Tightbeam.Homes.home_path(base_dir, "testhost", :cursor)
    File.mkdir_p!(home)
    external = Path.join(base_dir, "external-target")
    File.write!(external, "untouched")
    File.ln_s!(external, Path.join(home, "cli-config.json"))

    Placement.adapter_opts!(
      cursor_config(base_dir, db, execution_home),
      {:cursor, "shared", "testhost"}
    )

    assert File.read!(external) == "untouched"
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(Path.join(home, "cli-config.json"))
    assert File.read!(Path.join(home, "cli-config.json")) == ~s({"version":1})
  end

  test "Cursor home delivery with a gateway-shaped config (no :cli_bin) derives the helper PATH",
       %{base_dir: base_dir, db: db} do
    # Turn-boundary / set_harness deliveries use the plain gateway config, which
    # has no :cli_bin. The wrapper PATH must resolve to the gateway's own
    # <base>/bin rather than crash.
    execution_home = Path.join(base_dir, "cursor-execution-test-home")
    File.mkdir_p!(execution_home)

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cursor_execution_home: execution_home,
      cursor_rails_publisher: @release_binary,
      harness_target_overrides: %{
        find_executable: fn _ -> Path.join([base_dir, "2026.12.23-045d656", "cursor-agent"]) end,
        realpath: fn path -> {:ok, path} end,
        sha256: fn path ->
          if Path.basename(path) == "index.js",
            do: Tightbeam.Harness.Cursor.bundle_sha256_for_host!(),
            else: "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"
        end,
        verify_adapter_shim: fn _shim, _launcher -> :ok end
      }
    }

    refute Map.has_key?(config, :cli_bin)
    home = Placement.deliver_home(config, {:cursor, "shared", "testhost"})

    hooks = JSON.decode!(File.read!(Path.join(execution_home, ".cursor/hooks.json")))

    expected_path =
      Tightbeam.Harness.Cursor.helper_path_dir() <>
        ":" <> Path.join(base_dir, "bin") <> ":" <> (System.get_env("PATH") || "")

    assert hooks["version"] == 1

    for %{"command" => command} <- hooks["hooks"]["beforeShellExecution"] do
      assert String.starts_with?(command, "PATH='#{expected_path}':\"$PATH\"; export PATH; ")
    end

    refute File.exists?(Path.join(home, ".cursor/hooks.json"))
  end

  test "remote Cursor adapter_opts refuses local-only before credential kind read", %{
    base_dir: base_dir,
    db: db
  } do
    parent = self()

    register_hosts(db, %{
      "worker" => %{ssh: "cursor@worker", base_dir: "/srv/tb", cli_bin: "/srv/tb/bin"}
    })

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: Path.join(base_dir, "bin"),
      sh: fn _ -> flunk("remote cursor adapter_opts ran target command") end,
      credential_kind: fn provider, _host ->
        send(parent, {:credential_kind_read, provider})
        :api_key
      end
    }

    assert {:error, %{code: "DIV-CURSOR-LOCAL-ONLY"}} =
             Placement.adapter_opts(config, {:cursor, "shared", "worker"})

    refute_receive {:credential_kind_read, _}
  end

  test "adapter launch and credential writer use the same logical slot home", %{
    base_dir: base_dir,
    db: db
  } do
    :ok = Tightbeam.ProviderAccounts.ensure_schema(db)
    :ok = Tightbeam.ProviderAccounts.ensure_home_schema(db)
    host = Placement.local_host_name()

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      provider_accounts_enabled: true,
      sh: &inventory_shell/1,
      sh_out: &inventory_shell/1
    }

    for slot <- ["shared", "acct_fixture"] do
      opts = Placement.adapter_opts!(config, {:codex, slot, host})

      assert {:ok, %{slot_home: slot_home}} =
               Credentials.account_target(config, %{
                 "host" => host,
                 "harness" => "codex",
                 "slot" => slot
               })

      assert opts[:account_writer_home] == slot_home
      assert opts[:account_writer_lock] == Homes.account_writer_lock(slot_home)
    end
  end

  test "a satellite whose CLI rejected the writer lock launches without it", %{
    base_dir: base_dir,
    db: db
  } do
    :ok = Tightbeam.ProviderAccounts.ensure_schema(db)
    :ok = Tightbeam.ProviderAccounts.ensure_home_schema(db)

    register_hosts(db, %{
      "worker" => %{ssh: "worker", base_dir: "/srv/tightbeam", cli_bin: nil}
    })

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      provider_accounts_enabled: true,
      sh: &inventory_shell/1,
      sh_out: &inventory_shell/1
    }

    on_exit(fn -> Tightbeam.SatelliteWriterLock.clear("worker") end)

    assert Keyword.has_key?(
             Placement.adapter_opts!(config, {:codex, "shared", "worker"}),
             :account_writer_lock
           )

    :ok = Tightbeam.SatelliteWriterLock.mark_unsupported("worker")
    opts = Placement.adapter_opts!(config, {:codex, "shared", "worker"})
    refute Keyword.has_key?(opts, :account_writer_lock)
    assert opts[:process_ssh] == "worker"
  end

  test "adapter_opts preserves the pre-placement local shape", %{base_dir: base_dir, db: db} do
    parent = self()

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable"),
      sh: fn command ->
        if "node" not in command, do: send(parent, {:unexpected_sh, command})
        inventory_shell(command)
      end,
      sh_out: &inventory_shell/1
    }

    opts = Placement.adapter_opts!(config, {:codex, "default", "testhost"})

    # The adapter lives under the host's OWN base_dir, not a sibling checkout (#46).
    expected_binary =
      Path.join([base_dir, "adapters", "node_modules", ".bin", "codex-acp"])

    expected_home = Path.join([base_dir, "homes", "testhost", "codex"])

    assert opts[:harness] == :codex
    assert opts[:cmd] == [expected_binary]
    assert opts[:home] == expected_home
    assert opts[:cwd] == "/work"
    assert is_function(opts[:on_auth_event], 2)
    assert {"TIGHTBEAM_LINEAGE", "tb1-Y29kZXhAdGVzdGhvc3Q"} in opts[:env]

    # The identity hook is mandatory even when this org has no statutes.
    assert opts[:probe_cwd] == Path.join(base_dir, "work/gate-probe")
    refute Keyword.has_key?(opts, :probe_model)
    assert {"CODEX_CONFIG", inventory_config()} in opts[:env]
    refute Enum.any?(opts[:env], fn {key, _value} -> key == "CODEX_PATH" end)
    refute_receive {:unexpected_sh, _}
  end

  test "adapter_opts passes configured synthetic model data to launch preparation", %{
    base_dir: base_dir,
    db: db
  } do
    config = fn model ->
      %{
        base_dir: base_dir,
        db: db,
        cwd: "/work",
        cli_bin: "/local/bin",
        default_model: model,
        sh: &inventory_shell/1,
        sh_out: &inventory_shell/1
      }
    end

    synthetic_models = [
      Model.new("synthetic-alpha", effort: "low"),
      Model.new("synthetic-beta", effort: "high")
    ]

    parent = self()
    :erlang.trace_pattern({Tightbeam.Harness.Fixture, :prepare_launch, 3}, true)

    try do
      for model <- synthetic_models ++ [nil] do
        worker =
          spawn(fn ->
            send(parent, {:placement_worker_ready, self()})

            receive do
              :run ->
                result =
                  Placement.adapter_opts!(config.(model), {:fixture, "default", "testhost"})

                send(parent, {:placement_worker_done, self(), result})
            end
          end)

        assert_receive {:placement_worker_ready, ^worker}
        :erlang.trace(worker, true, [:call])
        send(worker, :run)

        assert_receive {:trace, ^worker, :call,
                        {Tightbeam.Harness.Fixture, :prepare_launch,
                         [_target, _home, launch_opts]}},
                       1_000

        assert_receive {:placement_worker_done, ^worker, _opts}, 1_000
        assert Keyword.fetch!(launch_opts, :model) == model
      end
    after
      :erlang.trace_pattern({Tightbeam.Harness.Fixture, :prepare_launch, 3}, false)
    end
  end

  test "a terminal provider callback opens one authoritative auth incident", %{
    base_dir: base_dir,
    db: db
  } do
    unless Process.whereis(Tightbeam.TurnTaskSupervisor) do
      start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    end

    Org.create(db, %{
      session_key: Org.personal_session_key("carla"),
      display_name: "Main",
      kind: "main",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "operator-host",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5")
    })

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      sh: &inventory_shell/1,
      sh_out: &inventory_shell/1
    }

    handler = Placement.adapter_opts!(config, {:codex, "default", "testhost"})[:on_auth_event]
    handler.(:transient, %{"authMode" => "chatgpt"})
    refute eventually(fn -> HarnessHealth.active(db) != [] end, 4)

    handler.(:terminal, %{"authMode" => nil, "planType" => nil})

    assert eventually(fn ->
             match?(
               [%{failureClass: "auth-dead", harness: "codex", host: "testhost"}],
               HarnessHealth.active(db)
             )
           end)

    assert Enum.any?(
             Tightbeam.EventLog.lifecycle_events(db),
             &(&1.kind == "harness_health_auth_blocker")
           )

    claude_handler =
      Placement.adapter_opts!(config, {:claude, "default", "testhost"})[:on_auth_event]

    claude_handler.(:terminal, %{"authStatus" => %{"kind" => "none"}})

    refute eventually(fn ->
             Enum.any?(HarnessHealth.active(db), fn incident ->
               incident.failureClass == "auth-dead" and
                 incident.harness == "claude"
             end)
           end)

    assert match?(
             [%{failureClass: "auth-dead", harness: "codex", host: "testhost"}],
             HarnessHealth.active(db)
           )
  end

  test "adapter_opts appends a local overlay and absent rows leave env unchanged", %{
    base_dir: base_dir,
    db: db
  } do
    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable")
    }

    baseline = Placement.adapter_opts!(config, {:claude, "default", "testhost"})[:env]
    refute {"EXAMPLE_OVERLAY_VAR", "example-local"} in baseline

    assert {:ok, _row} =
             Placement.set_env_overlay(
               db,
               "testhost",
               "claude",
               "EXAMPLE_OVERLAY_VAR",
               "example-local",
               "agent:test"
             )

    assert Placement.adapter_opts!(config, {:claude, "default", "testhost"})[:env] ==
             baseline ++ [{"EXAMPLE_OVERLAY_VAR", "example-local"}]
  end

  test "host toolchain rows construct local PATH in order and clearing them restores bytes", %{
    base_dir: base_dir,
    db: db
  } do
    first = Path.join(base_dir, "toolchain-one")
    second = Path.join(base_dir, "toolchain-two")
    File.mkdir_p!(first)
    File.mkdir_p!(second)

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable")
    }

    assert {:ok, []} = DB.query(db, "SELECT host FROM host_toolchain_dirs")
    refute Map.has_key?(Placement.hosts(base_dir, db)["testhost"], :toolchain_dirs)

    baseline = Placement.adapter_opts!(config, {:claude, "default", "testhost"})[:env]

    assert {:ok, %{dirs: [^first, ^second]}} =
             Placement.set_toolchain_dirs(
               db,
               "testhost",
               [first, second],
               "user:operator"
             )

    assert Placement.hosts(base_dir, db)["testhost"].toolchain_dirs == [first, second]

    configured = Placement.adapter_opts!(config, {:claude, "default", "testhost"})[:env]

    assert {"PATH", "/local/bin:#{first}:#{second}:/usr/local/bin:/usr/bin:/bin"} in configured

    refute {"PATH", "/local/bin:" <> (System.get_env("PATH") || "")} in configured

    assert {:ok, %{dirs: []}} =
             Placement.set_toolchain_dirs(db, "testhost", [], "user:operator")

    refute Map.has_key?(Placement.hosts(base_dir, db)["testhost"], :toolchain_dirs)
    assert Placement.adapter_opts!(config, {:claude, "default", "testhost"})[:env] == baseline
  end

  test "host toolchain rows use the same constructed PATH for ssh adapters", %{
    base_dir: base_dir,
    db: db
  } do
    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:4000")

    assert {:ok, _} =
             Placement.register_host(db, "worker", %{
               ssh: "codex@worker",
               base_dir: "/srv/tb",
               cli_bin: "/srv/tb/bin"
             })

    assert {:ok, _} =
             Placement.set_toolchain_dirs(
               db,
               "worker",
               ["/tools/one", "/tools/two"],
               "user:operator"
             )

    parent = self()

    sh = fn command ->
      send(parent, {:toolchain_sh, command})

      if Enum.any?(command, &String.contains?(&1, "credential-harvest")) and
           Enum.any?(command, &String.contains?(&1, "cat")),
         do: {"", 42},
         else: inventory_shell(command)
    end

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable"),
      sh: sh,
      sh_out: &inventory_shell/1
    }

    command = Placement.adapter_opts!(config, {:codex, "default", "worker"})[:cmd]

    assert "PATH=/srv/tb/bin:/tools/one:/tools/two:/usr/local/bin:/usr/bin:/bin" in command
    refute "PATH=/srv/tb/bin:$PATH" in command

    assert_receive {:toolchain_sh,
                    [
                      "ssh",
                      "-o",
                      "BatchMode=yes",
                      "-o",
                      "ConnectTimeout=5",
                      "codex@worker",
                      "test",
                      "-d",
                      "/tools/one"
                    ]}

    assert_receive {:toolchain_sh,
                    [
                      "ssh",
                      "-o",
                      "BatchMode=yes",
                      "-o",
                      "ConnectTimeout=5",
                      "codex@worker",
                      "test",
                      "-d",
                      "/tools/two"
                    ]}
  end

  test "a configured but unavailable toolchain directory refuses adapter start loudly", %{
    base_dir: base_dir,
    db: db
  } do
    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable")
    }

    missing = Path.join(base_dir, "missing-toolchain")

    assert {:ok, _} =
             Placement.set_toolchain_dirs(db, "testhost", [missing], "user:operator")

    assert_raise RuntimeError,
                 "host testhost toolchain directory is unavailable at adapter start: #{missing}",
                 fn -> Placement.adapter_opts!(config, {:claude, "default", "testhost"}) end

    assert {:ok, _} =
             Placement.register_host(db, "worker", %{
               ssh: "codex@worker",
               base_dir: "/srv/tb",
               cli_bin: "/srv/tb/bin"
             })

    assert {:ok, _} =
             Placement.set_toolchain_dirs(db, "worker", ["/missing-remote"], "user:operator")

    remote = Map.put(config, :sh, fn _command -> {"", 1} end)

    assert_raise RuntimeError,
                 "host worker toolchain directory is unavailable at adapter start (exit 1): /missing-remote",
                 fn -> Placement.adapter_opts!(remote, {:codex, "default", "worker"}) end
  end

  test "adapter_opts always pins GH_CONFIG_DIR at the banked github dir", %{
    base_dir: base_dir,
    db: db
  } do
    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable")
    }

    # Unconditional even before onboarding: an absent banked dir makes gh
    # answer needs_onboarding, where ambient fallback would let a keyring
    # credential agents cannot read answer "live".
    gh_dir = Path.join([base_dir, "auth", "github", "gh"])
    refute File.dir?(gh_dir)

    {:ok, []} =
      DB.query(
        db,
        "INSERT INTO harness_env_overlays (host, harness, name, value, setBy, setAt) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        [Placement.local_host_name(), "claude", "GH_CONFIG_DIR", "/stale/gh", "user:operator", 1]
      )

    projected =
      config
      |> Placement.adapter_opts!({:claude, "default", "testhost"})
      |> Keyword.fetch!(:env)
      |> Enum.filter(fn {name, _value} -> name == "GH_CONFIG_DIR" end)

    assert projected == [{"GH_CONFIG_DIR", gh_dir}]
  end

  test "adapter_opts appends an ssh overlay to remote_env", %{base_dir: base_dir, db: db} do
    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:4000")

    assert {:ok, _} =
             Placement.register_host(db, "worker", %{
               ssh: "codex@worker",
               base_dir: "/srv/tb",
               cli_bin: "/srv/tb/bin"
             })

    assert {:ok, _row} =
             Placement.set_env_overlay(
               db,
               "worker",
               "codex",
               "EXAMPLE_OVERLAY_VAR",
               "example remote",
               "user:operator"
             )

    {:ok, []} =
      DB.query(
        db,
        "INSERT INTO harness_env_overlays (host, harness, name, value, setBy, setAt) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        ["worker", "codex", "GH_CONFIG_DIR", "/stale/gh", "user:operator", 1]
      )

    sh = fn command ->
      if Enum.any?(command, &String.contains?(&1, "credential-harvest")) and
           Enum.any?(command, &String.contains?(&1, "cat")),
         do: {"", 42},
         else: inventory_shell(command)
    end

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable"),
      sh: sh,
      sh_out: &inventory_shell/1
    }

    command = Placement.adapter_opts!(config, {:codex, "default", "worker"})[:cmd]
    assignment = "EXAMPLE_OVERLAY_VAR='example remote'"
    assert assignment in command

    assert Enum.filter(command, &String.starts_with?(&1, "GH_CONFIG_DIR=")) == [
             "GH_CONFIG_DIR='/srv/tb/auth/github/gh'"
           ]

    assert Enum.find_index(command, &(&1 == assignment)) >
             Enum.find_index(command, &String.starts_with?(&1, "TIGHTBEAM_LINEAGE="))
  end

  test "an overlay is isolated by both host and harness", %{base_dir: base_dir, db: db} do
    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:4000")

    for host <- ["node-a", "other-host"] do
      assert {:ok, _} =
               Placement.register_host(db, host, %{
                 ssh: host,
                 base_dir: "/srv/#{host}",
                 cli_bin: "/srv/#{host}/bin"
               })
    end

    assert {:ok, _row} =
             Placement.set_env_overlay(
               db,
               "node-a",
               "claude",
               "EXAMPLE_OVERLAY_VAR",
               "isolated",
               "user:operator"
             )

    sh = fn command ->
      if Enum.any?(command, &String.contains?(&1, "credential-harvest")) and
           Enum.any?(command, &String.contains?(&1, "cat")),
         do: {"", 42},
         else: inventory_shell(command)
    end

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable"),
      sh: sh,
      sh_out: &inventory_shell/1
    }

    node_a_claude = Placement.adapter_opts!(config, {:claude, "default", "node-a"})[:cmd]
    node_a_codex = Placement.adapter_opts!(config, {:codex, "default", "node-a"})[:cmd]
    other_claude = Placement.adapter_opts!(config, {:claude, "default", "other-host"})[:cmd]

    assert "EXAMPLE_OVERLAY_VAR='isolated'" in node_a_claude
    refute Enum.any?(node_a_codex, &String.starts_with?(&1, "EXAMPLE_OVERLAY_VAR="))
    refute Enum.any?(other_claude, &String.starts_with?(&1, "EXAMPLE_OVERLAY_VAR="))
  end

  test "adapter_opts prepares a local codex gate probe with the trust-bypass CODEX_CONFIG", %{
    base_dir: base_dir,
    db: db
  } do
    install_statute(base_dir)
    Rails.load!(base_dir)

    probe_cwd = Path.join(base_dir, "work/gate-probe")
    File.mkdir_p!(probe_cwd)
    File.write!(Path.join(probe_cwd, "stale"), "remove me")

    cli_bin = Path.join(base_dir, "bin")
    File.mkdir_p!(cli_bin)

    # Resolve version-manager shims before the probe uses the fixture HOME.
    {node, 0} = System.cmd("node", ["-p", "process.execPath"])
    node = String.trim(node)
    shim = Path.join(cli_bin, "node")

    File.write!(
      shim,
      "#!/bin/sh\nprintf 'synthetic Node warning\\n' >&2\nexec " <>
        Tightbeam.Harness.Support.shell_quote(node) <> " \"$@\"\n"
    )

    File.chmod!(shim, 0o755)

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: cli_bin,
      default_model: Model.new("fable")
    }

    personal_home = Path.join(base_dir, "personal home'quoted")
    personal = Path.join([personal_home, ".agents", "skills", "example", "SKILL.md"])
    legacy = Path.join([personal_home, ".codex", "skills", "legacy", "SKILL.md"])
    retained = Path.join([personal_home, ".agents", "skills", "lavish", "SKILL.md"])
    typesafe = Path.join([personal_home, ".codex", "skills", "typesafe-ai", "SKILL.md"])
    workspace = Path.join([base_dir, "work", ".codex", "skills", "example", "SKILL.md"])

    for document <- [personal, legacy, retained, typesafe, workspace] do
      File.mkdir_p!(Path.dirname(document))
      File.write!(document, "synthetic skill")
    end

    File.ln_s!(Path.dirname(retained), Path.join([personal_home, ".codex", "skills", "alias"]))

    assert {:ok, _} =
             Placement.set_env_overlay(
               db,
               "testhost",
               "codex",
               "HOME",
               personal_home,
               "agent:test"
             )

    opts = Placement.adapter_opts!(config, {:codex, "default", "testhost"})

    read_config = fn launch ->
      {"CODEX_CONFIG", json} = List.keyfind(launch[:env], "CODEX_CONFIG", 0)
      JSON.decode!(json)
    end

    # The Codex inventory resolves each skill with fs.realpathSync. On macOS
    # that canonicalizes the /var temp-directory alias to /private/var.
    canonical_paths = fn paths ->
      script =
        "const fs = require('fs'); for (const path of process.argv.slice(1)) console.log(fs.realpathSync(path))"

      {output, 0} = System.cmd(node, ["-e", script] ++ paths)
      output |> String.split("\n", trim: true) |> Enum.sort()
    end

    expected_paths = canonical_paths.([personal, legacy])
    actual = read_config.(opts)
    assert actual["bypass_hook_trust"] == true

    assert actual["skills"]["config"] ==
             Enum.map(expected_paths, &%{"path" => &1, "enabled" => false})

    added = Path.join([personal_home, ".agents", "skills", "added", "SKILL.md"])
    File.mkdir_p!(Path.dirname(added))
    File.write!(added, "added after first launch preparation")
    refreshed = Placement.adapter_opts!(config, {:codex, "default", "testhost"}) |> read_config.()

    assert Enum.sort(Enum.map(refreshed["skills"]["config"], & &1["path"])) ==
             canonical_paths.([personal, legacy, added])

    assert File.read!(workspace) == "synthetic skill"
    assert File.read!(retained) == "synthetic skill"
    assert File.read!(typesafe) == "synthetic skill"

    assert_raise RuntimeError, "Codex personal skill inventory failed with exit 9", fn ->
      failed = Map.put(config, :sh_out, fn _ -> {inventory_config(), 9} end)
      Placement.adapter_opts!(failed, {:codex, "default", "testhost"})
    end

    assert_raise JSON.DecodeError, fn ->
      invalid = Map.put(config, :sh_out, fn _ -> {"invalid stdout", 0} end)
      Placement.adapter_opts!(invalid, {:codex, "default", "testhost"})
    end

    refute Enum.any?(opts[:env], fn {key, _value} -> key == "CODEX_PATH" end)
    assert opts[:probe_cwd] == probe_cwd
    refute Keyword.has_key?(opts, :probe_model)
    refute File.exists?(Path.join(probe_cwd, "stale"))

    claude_opts = Placement.adapter_opts!(config, {:claude, "default", "testhost"})
    refute Keyword.has_key?(claude_opts, :probe_cwd)
    refute Keyword.has_key?(claude_opts, :probe_model)
    refute Enum.any?(claude_opts[:env], fn {key, _value} -> key == "CODEX_CONFIG" end)
    refute Enum.any?(claude_opts[:env], fn {key, _value} -> key == "CODEX_PATH" end)
  end

  test "adapter_opts injects the org's claude token env when the store holds one", %{
    base_dir: base_dir,
    db: db
  } do
    token_dir = Path.join([base_dir, "auth", "claude"])
    File.mkdir_p!(token_dir)

    File.write!(
      Path.join(token_dir, ".credentials.json"),
      ~s({"claudeAiOauth":{"accessToken":"sk-ant-oat01-test"}})
    )

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable")
    }

    # A subscription credential reaches the harness as a FILE in its home, never as an
    # environment variable: it carries a refresh token that Claude Code rotates in place,
    # and an env var has nowhere to keep one.
    claude_env = Placement.adapter_opts!(config, {:claude, "default", "testhost"})[:env]
    refute Enum.any?(claude_env, fn {k, _} -> k == "CLAUDE_CODE_OAUTH_TOKEN" end)
    assert Enum.any?(claude_env, fn {k, _} -> k == "CLAUDE_CONFIG_DIR" end)

    # And no secret is smuggled in by another name.
    refute inspect(claude_env) =~ "sk-ant-oat01-test"
  end

  test "adapter_opts embeds every remote agent env in the ssh command", %{
    base_dir: base_dir,
    db: db
  } do
    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:4000")

    register_hosts(db, %{
      "worker" => %{
        ssh: "codex@worker",
        base_dir: "/srv/tb",
        cli_bin: "/srv/tb/bin",
        adapter_bin_dir: "/opt/acp"
      }
    })

    sh = fn command ->
      if Enum.any?(command, &String.contains?(&1, "credential-harvest")) and
           Enum.any?(command, &String.contains?(&1, "cat")),
         do: {"", 42},
         else: inventory_shell(command)
    end

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable"),
      sh: sh,
      sh_out: &inventory_shell/1
    }

    opts = Placement.adapter_opts!(config, {:codex, "default", "worker"})
    remote_home = "/srv/tb/homes/worker/codex"

    assert opts[:cmd] == [
             "ssh",
             "-o",
             "BatchMode=yes",
             "-o",
             "ConnectTimeout=5",
             "codex@worker",
             "exec",
             "env",
             "CODEX_HOME=#{remote_home}",
             "TIGHTBEAM_HOME=/srv/tb",
             "TIGHTBEAM_MACHINE=worker",
             "PATH=/srv/tb/bin:$PATH",
             "TIGHTBEAM_LINEAGE=tb1-Y29kZXhAd29ya2Vy",
             "GH_CONFIG_DIR='/srv/tb/auth/github/gh'",
             "CODEX_CONFIG=#{Tightbeam.Harness.Support.shell_quote(inventory_config())}",
             "/srv/tb/adapters/node_modules/.bin/codex-acp"
           ]

    # Exercise the CLI with the launcher's actual endpoint-related environment.
    # A session marker owns both URL and credential; a partial explicit URL here
    # would refuse before the CLI can reach this synthetic listener.
    refute Enum.any?(opts[:cmd], &String.starts_with?(&1, "TIGHTBEAM_URL="))
    refute Enum.any?(opts[:cmd], &String.starts_with?(&1, "TIGHTBEAM_TOKEN="))
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    peer =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)

        :ok =
          :gen_tcp.send(
            socket,
            "HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
          )

        :gen_tcp.close(socket)
        request
      end)

    File.write!(
      Path.join(base_dir, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: "synthetic-session",
        sessionKey: "fixture"
      })
    )

    launch_env =
      for arg <- opts[:cmd], String.starts_with?(arg, "TIGHTBEAM_") do
        [name, value] = String.split(arg, "=", parts: 2)
        {name, value}
      end

    {output, status} =
      System.cmd(@release_binary, ["list"],
        cd: base_dir,
        env: launch_env ++ [{"TIGHTBEAM_URL", nil}, {"TIGHTBEAM_TOKEN", nil}],
        stderr_to_stdout: true
      )

    request = Task.await(peer, 10_000)
    assert request =~ "POST /agent/dispatch HTTP/1.1"
    assert status != 0, output
    refute output =~ "explicit gateway settings require both"

    assert opts[:home] == remote_home
    assert opts[:stderr_path] == Path.join(base_dir, "adapter-codex:default@worker.stderr.log")
    assert opts[:env] == [{"TIGHTBEAM_LINEAGE", "tb1-Y29kZXhAd29ya2Vy"}]

    lineage_assignment = Enum.find(opts[:cmd], &String.starts_with?(&1, "TIGHTBEAM_LINEAGE="))
    assert lineage_assignment == "TIGHTBEAM_LINEAGE=tb1-Y29kZXhAd29ya2Vy"
    refute Enum.any?(opts[:cmd], &String.contains?(&1, "'TIGHTBEAM_LINEAGE="))

    claude_opts = Placement.adapter_opts!(config, {:claude, "default", "worker"})

    # No credential expansion for a subscription: the remote reads its own home file.
    refute Enum.any?(claude_opts[:cmd], &String.contains?(&1, "CLAUDE_CODE_OAUTH_TOKEN"))
    assert Enum.any?(claude_opts[:cmd], &String.contains?(&1, "CLAUDE_CONFIG_DIR="))

    # Harness-scoped: codex remote env never carries claude's token expansion.
    refute Enum.any?(opts[:cmd], &String.contains?(&1, "CLAUDE_CODE_OAUTH_TOKEN"))
  end

  test "adapter_opts prepares the remote codex probe with the trust-bypass CODEX_CONFIG", %{
    base_dir: base_dir,
    db: db
  } do
    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:4000")

    register_hosts(db, %{
      "worker" => %{ssh: "codex@worker", base_dir: "/srv/tb", cli_bin: "/srv/tb/bin"}
    })

    install_statute(base_dir)
    Rails.load!(base_dir)
    parent = self()

    sh = fn command ->
      send(parent, {:remote_gate_command, command})

      if Enum.any?(command, &String.contains?(&1, "credential-harvest")) and
           Enum.any?(command, &String.contains?(&1, "cat")),
         do: {"", 42},
         else:
           if("node" in command,
             do: {"synthetic SSH warning\n" <> inventory_config(), 0},
             else: {"", 0}
           )
    end

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable"),
      sh: sh,
      sh_out: &inventory_shell/1
    }

    opts = Placement.adapter_opts!(config, {:codex, "default", "worker"})

    assert "CODEX_CONFIG=#{Tightbeam.Harness.Support.shell_quote(inventory_config())}" in opts[
             :cmd
           ]

    assert opts[:probe_cwd] == "/srv/tb/work/gate-probe"
    refute Keyword.has_key?(opts, :probe_model)

    assert Enum.any?(collect_remote_gate_commands([]), fn command ->
             List.last(command) == "/srv/tb/work/gate-probe" and "rm" in command and
               "-rf" in command
           end)

    claude_opts = Placement.adapter_opts!(config, {:claude, "default", "worker"})
    refute Enum.any?(claude_opts[:cmd], &String.starts_with?(&1, "CODEX_CONFIG="))
    refute Keyword.has_key?(claude_opts, :probe_cwd)

    # Withdrawing statutes retains the identity witness gate and trust seed.
    File.rm_rf!(Path.join([base_dir, "identity", "rails"]))
    Rails.load!(base_dir)
    lawless_opts = Placement.adapter_opts!(config, {:codex, "default", "worker"})

    assert "CODEX_CONFIG=#{Tightbeam.Harness.Support.shell_quote(inventory_config())}" in lawless_opts[
             :cmd
           ]

    assert lawless_opts[:probe_cwd] == "/srv/tb/work/gate-probe"
    refute Keyword.has_key?(lawless_opts, :probe_model)
  end

  test "adapter lineage identifies the shared harness runtime", %{base_dir: base_dir, db: db} do
    archetypes_dir = Path.join([base_dir, "identity", "archetypes"])
    File.mkdir_p!(archetypes_dir)
    identity_name = "name with space:/@$('<é"
    File.write!(Path.join(archetypes_dir, "spaced.toml"), ~s(name = "#{identity_name}"\n))
    Archetypes.load!(base_dir)

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable")
    }

    opts = Placement.adapter_opts!(config, {:codex, identity_name, "testhost"})

    {"TIGHTBEAM_LINEAGE", "tb1-" <> encoded} =
      Enum.find(opts[:env], fn {key, _value} -> key == "TIGHTBEAM_LINEAGE" end)

    assert Base.url_decode64!(encoded, padding: false) == "codex@testhost"
  end

  test "Pi session keys resolve to stable private homes separate from placement readiness", %{
    base_dir: base_dir
  } do
    host = %{base_dir: base_dir}
    key_a = Harness.session_adapter_key(Harness.Pi, "session-a", "testhost")
    key_b = Harness.session_adapter_key(Harness.Pi, "session-b", "testhost")

    assert key_a == {:pi, "pi-session:session-a", "testhost"}
    assert key_b == {:pi, "pi-session:session-b", "testhost"}
    assert {:session, "session-a"} = Harness.adapter_key_scope(key_a)
    assert {:session, "session-b"} = Harness.adapter_key_scope(key_b)

    private_a = Harness.Pi.private_home(host, elem(key_a, 1))
    private_b = Harness.Pi.private_home(host, elem(key_b, 1))
    readiness = Harness.Pi.private_home(host, "shared")

    assert private_a ==
             Path.join([Placement.host_workdir_path(host, "session-a"), ".tightbeam", "pi-home"])

    assert private_b ==
             Path.join([Placement.host_workdir_path(host, "session-b"), ".tightbeam", "pi-home"])

    refute private_a == private_b
    refute private_a == readiness
    assert readiness == Path.join([base_dir, "work", "pi-readiness-home"])
    assert Placement.placement_adapter_key(key_a) == {:pi, "shared", "testhost"}
  end

  test "Pi adapter scope preserves stored opaque session key bytes" do
    for {identity, suffix} <- [
          {"pi-session:agent:fixture:session s_example", "agent:fixture:session s_example"},
          {"pi-session:pi-session:shared", "pi-session:shared"},
          {"pi-session:", ""}
        ] do
      stored = {:pi, identity, "worker"}
      assert {:session, ^suffix} = Harness.adapter_key_scope(stored)
      assert Harness.session_adapter_key(Harness.Pi, suffix, "worker") == stored
    end

    assert Harness.adapter_key_scope({:pi, "shared", "worker"}) == :readiness
    assert Harness.adapter_key_scope({:pi, "session-a", "worker"}) == :none
    assert Harness.adapter_key_scope({"pi", "pi-session:session-a", "worker"}) == :none
    assert Harness.adapter_key_scope({Harness.Pi, "pi-session:session-a", "worker"}) == :none
    assert Harness.adapter_key_scope({:fixture, "pi-session:session-a", "worker"}) == :none
    assert Harness.adapter_key_scope({:fixture, "shared", "worker"}) == :shared
  end

  test "Pi session launch homes stay private while coding-agent state stays shared", %{
    base_dir: base_dir,
    db: db
  } do
    place_pi_adapter!(base_dir)
    host = Placement.local_host_name()

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("opencode-go/gpt-5.6-luna"),
      credential_kind: fn _provider, _host -> :api_key end
    }

    opts_a =
      Placement.adapter_opts!(
        config,
        Harness.session_adapter_key(Harness.Pi, "session-a", host)
      )

    opts_b =
      Placement.adapter_opts!(
        config,
        Harness.session_adapter_key(Harness.Pi, "session-b", host)
      )

    env_a = Map.new(opts_a[:env])
    env_b = Map.new(opts_b[:env])

    assert env_a["PI_CODING_AGENT_DIR"] == env_b["PI_CODING_AGENT_DIR"]
    assert env_a["PI_CODING_AGENT_DIR"] == opts_a[:home]

    assert env_a["HOME"] ==
             Harness.Pi.private_home(%{base_dir: base_dir}, "pi-session:session-a")

    assert env_b["HOME"] ==
             Harness.Pi.private_home(%{base_dir: base_dir}, "pi-session:session-b")

    refute env_a["HOME"] == env_b["HOME"]
    assert env_a["PI_REAL_HOME"] == env_b["PI_REAL_HOME"]

    for private_home <- [env_a["HOME"], env_b["HOME"]] do
      assert private_home |> File.stat!() |> Map.fetch!(:mode) |> Bitwise.band(0o777) == 0o700
    end
  end

  test "deliver_home preserves the manifest and nested state with zero statutes", %{
    base_dir: base_dir,
    db: db
  } do
    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("fable")
    }

    home = Placement.deliver_home(config, {:codex, "default", "testhost"})
    stamp_path = Path.join([home, ".tightbeam", "manifest"])
    stamp_before = File.read!(stamp_path)
    marker = Path.join([home, "sessions", "nested-marker"])
    File.mkdir_p!(Path.dirname(marker))
    File.write!(marker, "keep")

    assert Placement.deliver_home(config, {:codex, "default", "testhost"}) == home
    assert File.read!(stamp_path) == stamp_before
    assert File.read!(marker) == "keep"
    refute File.exists?(Path.join(home, "settings.json"))

    # The compiled home hook map is sourced from the loaded seed and org statutes.
    hooks = File.read!(Path.join(home, "hooks.json")) |> JSON.decode!()

    assert hooks["hooks"]["PreToolUse"] ==
             get_in(Rails.hook_settings(:codex), ["hooks", "PreToolUse"])

    assert Map.keys(hooks["hooks"]) |> Enum.sort() == ["PreToolUse", "SessionStart"]
    assert [%{"hooks" => [handler]}] = hooks["hooks"]["SessionStart"]
    assert handler["type"] == "command"
    assert handler["additionalContextLimit"] == 0
    assert String.starts_with?(handler["command"], "node -e ")
  end

  test "local Cursor projection uses the dedicated account's real home" do
    expected_home =
      case :os.type() do
        {:unix, :darwin} -> "/Users/tightbeam-cursor"
        {:unix, _} -> "/home/tightbeam-cursor"
      end

    assert Tightbeam.Harness.Cursor.execution_home(nil) == expected_home

    assert Tightbeam.Harness.Cursor.execution_base(nil) ==
             Path.join(expected_home, ".tightbeam")

    assert Tightbeam.Harness.Cursor.execution_home("/test/cursor-home") ==
             "/test/cursor-home"
  end

  test "Cursor delivery keeps the Homes projection outside the execution account home", %{
    base_dir: base_dir,
    db: db
  } do
    execution_home = Path.join(base_dir, "dedicated-cursor-home")
    auth_dir = Path.join(base_dir, "auth/cursor")
    auth_file = Path.join(auth_dir, "cli-config.json")
    File.mkdir_p!(auth_dir)
    File.write!(auth_file, ~s({"authInfo":{"email":"cursor@example.com"}}))
    File.chmod!(auth_dir, 0o700)
    File.chmod!(auth_file, 0o600)
    File.mkdir_p!(Path.join(execution_home, ".cursor"))
    File.mkdir_p!(Path.join(execution_home, ".tightbeam"))
    sentinel = Path.join(execution_home, ".tightbeam/execution-owned")
    File.write!(sentinel, "preserve")

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("auto"),
      cursor_execution_home: execution_home,
      cursor_rails_publisher: @release_binary
    }

    projected = Placement.deliver_home(config, {:cursor, "default", "testhost"})

    assert projected == Homes.home_path(base_dir, "testhost", :cursor)
    refute projected == execution_home
    assert File.read!(sentinel) == "preserve"
    hooks = Path.join(execution_home, ".cursor/hooks.json")
    assert File.regular?(hooks)
    hooks_stat = File.stat!(hooks)
    assert Bitwise.band(hooks_stat.mode, 0o777) == 0o644
    assert hooks_stat.uid == File.stat!(execution_home).uid
    refute File.exists?(Path.join(execution_home, "cli-config.json"))

    projection_stat = File.stat!(projected)
    assert Bitwise.band(projection_stat.mode, 0o7777) == 0o2770
    refute File.exists?(Path.join(projected, "acp-sessions"))

    credential = Path.join(projected, "cli-config.json")
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(credential)
    assert File.read!(credential) == File.read!(auth_file)
    assert Bitwise.band(File.stat!(credential).mode, 0o777) == 0o640
    assert File.stat!(credential).gid == projection_stat.gid
    assert Bitwise.band(File.stat!(auth_dir).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(auth_file).mode, 0o777) == 0o600
  end

  test "Cursor delivery does not follow a planted runtime-directory symlink", %{
    base_dir: base_dir,
    db: db
  } do
    execution_home = Path.join(base_dir, "dedicated-cursor-home-runtime-custody")
    auth_dir = Path.join(base_dir, "auth/cursor")
    auth_file = Path.join(auth_dir, "cli-config.json")
    File.mkdir_p!(auth_dir)
    File.write!(auth_file, ~s({"authInfo":{"email":"cursor@example.com"}}))
    File.chmod!(auth_dir, 0o700)
    File.chmod!(auth_file, 0o600)
    File.mkdir_p!(Path.join(execution_home, ".cursor"))
    File.mkdir_p!(Path.join(execution_home, ".tightbeam"))

    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("auto"),
      cursor_execution_home: execution_home,
      cursor_rails_publisher: @release_binary
    }

    projected = Placement.deliver_home(config, {:cursor, "default", "testhost"})
    runtime_dir = Path.join(projected, "acp-sessions")
    external = Path.join(base_dir, "external-operator-directory")
    sentinel = Path.join(external, "operator-state")
    File.mkdir_p!(external)
    File.write!(sentinel, "operator-owned-bytes")
    File.chmod!(external, 0o700)
    File.chmod!(sentinel, 0o600)
    File.ln_s!(external, runtime_dir)

    directory_before = stat_identity(File.stat!(external))
    sentinel_before = stat_identity(File.stat!(sentinel))

    assert Placement.deliver_home(config, {:cursor, "default", "testhost"}) == projected
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(runtime_dir)
    assert File.read_link!(runtime_dir) == external
    assert File.read!(sentinel) == "operator-owned-bytes"
    assert stat_identity(File.stat!(external)) == directory_before
    assert stat_identity(File.stat!(sentinel)) == sentinel_before
    assert Bitwise.band(File.stat!(external).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(sentinel).mode, 0o777) == 0o600
  end

  # The adapter reads the projected home's settings.json model pin for each new
  # session. It offers and accepts the pinned model and rejects unrelated models.
  # The durable fix pins the SESSION'S RESOLVED model, not the fixed org default,
  # so acceptance tracks selection by construction. deliver_home must honour a
  # per-session :model; without it a session that SELECTED opus-5 gets a
  # sonnet-pinned home and every turn dies on "Invalid value for config option
  # model".
  test "deliver_home pins the session's selected model, not the org default", %{
    base_dir: base_dir,
    db: db
  } do
    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("claude-sonnet-5", effort: "medium")
    }

    selected = Model.new("claude-opus-5")

    home =
      Placement.deliver_home(config, {:claude, "shared", "testhost"}, model: selected)

    settings = home |> Path.join("settings.json") |> File.read!() |> JSON.decode!()
    assert settings["model"] == "claude-opus-5"
  end

  # Regression guard on the fallback: with no per-session model (adapter
  # cold-boot has no session context), the org default stays the baseline pin.
  test "deliver_home falls back to the org default model when no session model is given", %{
    base_dir: base_dir,
    db: db
  } do
    config = %{
      base_dir: base_dir,
      db: db,
      cwd: "/work",
      cli_bin: "/local/bin",
      default_model: Model.new("claude-sonnet-5", effort: "medium")
    }

    home = Placement.deliver_home(config, {:claude, "shared", "testhost"})

    settings = home |> Path.join("settings.json") |> File.read!() |> JSON.decode!()
    assert settings["model"] == "claude-sonnet-5"
  end

  defp inventory_config do
    JSON.encode!(%{
      "bypass_hook_trust" => true,
      "skills" => %{"config" => [%{"path" => "/personal/skill/SKILL.md", "enabled" => false}]}
    })
  end

  defp inventory_shell(command) do
    if "node" in command and "-e" in command,
      do: {inventory_config(), 0},
      else: {"", 0}
  end

  defp collect_commands(acc) do
    receive do
      {:command, command} -> collect_commands([command | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_remote_gate_commands(acc) do
    receive do
      {:remote_gate_command, command} -> collect_remote_gate_commands([command | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp test_workdir(base_dir, session_key) do
    digest =
      :crypto.hash(:sha256, session_key)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    Path.join([base_dir, "work", digest])
  end

  defp stat_identity(%File.Stat{} = stat) do
    Map.take(stat, [:type, :size, :mode, :links, :major, :minor, :inode, :uid, :gid, :mtime])
  end

  test "the hosts table is the one registry; register_host records and updates in place", %{
    base_dir: base_dir,
    db: db
  } do
    assert {:ok, entry} =
             Placement.register_host(db, "work-1", %{
               ssh: "work-1.example",
               base_dir: "/home/u/.tightbeam"
             })

    assert entry.ssh == "work-1.example"

    hosts = Placement.hosts(base_dir, db)
    assert hosts["work-1"].base_dir == "/home/u/.tightbeam"
    assert hosts["testhost"].ssh == nil

    # re-register updates in place
    assert {:ok, _} = Placement.register_host(db, "work-1", %{ssh: "w2", base_dir: "/z"})
    assert Placement.hosts(base_dir, db)["work-1"].ssh == "w2"
    assert Placement.hosts(base_dir, db)["work-1"].base_dir == "/z"
  end

  # Fail-before evidence, measured 2026-07-28 against the hosts.json registry
  # this table replaced (40 concurrent registrations of distinct hosts, 10
  # trials, through the same public API): 371 of 400 calls returned {:ok, entry}
  # to their caller and the host was then ABSENT from the registry — roughly 3
  # of 40 survived a trial — and one reader crashed on a torn read
  # (JSON.DecodeError at position 0; File.write! truncates before it writes).
  # The DB owner serializes the row upserts, so the same shape must now leave
  # every acknowledged host present, with a concurrent reader never observing a
  # torn or partial registry (host-registry-v1 acceptance 1 and 2).
  test "concurrent registrations all land and a concurrent reader never tears", %{
    base_dir: base_dir,
    db: db
  } do
    hosts = for index <- 1..40, do: "race-host-#{index}"

    # Every task blocks on a release message, so all 40 writers and the reader
    # are alive BEFORE any of them runs — without the barrier the reader could
    # drain its reads against an empty table before the first write existed.
    reader =
      Task.async(fn ->
        receive do: (:go -> :ok)
        # hosts/2 raises on a registry it cannot read whole, so surviving the
        # write burst IS the torn-read assertion.
        Enum.each(1..200, fn _ -> _ = Placement.hosts(base_dir, db) end)
        :ok
      end)

    writers =
      Enum.map(hosts, fn name ->
        Task.async(fn ->
          receive do: (:go -> :ok)
          Placement.register_host(db, name, %{ssh: "#{name}.example", base_dir: "/srv/tb"})
        end)
      end)

    Enum.each([reader | writers], &send(&1.pid, :go))

    results = Task.await_many(writers)
    assert Task.await(reader) == :ok
    assert Enum.all?(results, &match?({:ok, _}, &1))

    # Every caller that was told {:ok, _} finds its host present — the defect
    # was exactly an acknowledgement for a registration that then vanished.
    registered = Placement.hosts(base_dir, db)
    for name <- hosts, do: assert(registered[name].ssh == "#{name}.example")
  end

  test "where [\"*\"] grants any configured host; empty stays an error upstream" do
    anywhere = %{name: "roamer", where: ["*"], defaults: %{}, references: [], guidance: nil}

    hosts = %{
      "testhost" => %{ssh: nil, base_dir: "/b", cli_bin: nil},
      "work-1" => %{ssh: "w", base_dir: "/b", cli_bin: nil}
    }

    assert {:ok, "testhost"} = Placement.resolve(anywhere, nil, hosts)
    assert {:ok, "work-1"} = Placement.resolve(anywhere, "work-1", hosts)
    assert {:error, %{code: "unknown_host"}} = Placement.resolve(anywhere, "nope", hosts)
  end

  defp eventually(fun, tries \\ 60)

  defp eventually(fun, tries) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(25)
        eventually(fun, tries - 1)
    end
  end

  defp install_statute(base_dir, text \\ "History-rewriting git commands are forbidden here.") do
    rails_dir = Path.join([base_dir, "identity", "rails"])
    File.mkdir_p!(rails_dir)

    File.write!(Path.join(rails_dir, "law.toml"), """
    [[statute]]
    name = "no-history-rewrites"
    on = "tool-call"
    tool = "Bash"
    pattern = "git (reset|stash|rebase)"
    text = "#{text}"
    """)
  end

  defp codex_hooks_bytes do
    Rails.hook_settings(:codex) |> JSON.encode!()
  end

  defp put_skill!(base_dir, name, body) do
    Identity.init!(base_dir)
    Identity.edit!(base_dir, "default", {:skill, name, false}, body, "test")
    Archetypes.load!(base_dir)
    Path.join([base_dir, "identity", "skills", name, "SKILL.md"])
  end

  defp place_pi_adapter!(base) do
    package = Path.join([base, "adapters", "node_modules", "pi-acp"])
    adapter = Path.join([base, "adapters", "node_modules", ".bin", "pi-acp"])

    source =
      Path.join(__DIR__, "fixtures/pi_acp/pi-acp-0.0.36-dist-index.js.gz.b64")
      |> File.read!()
      |> String.replace(~r/\s+/u, "")
      |> Base.decode64!()
      |> :zlib.gunzip()

    File.mkdir_p!(Path.join(package, "dist"))
    File.mkdir_p!(Path.dirname(adapter))
    File.write!(Path.join(package, "package.json"), JSON.encode!(%{"version" => "0.0.36"}))
    File.write!(Path.join(package, "dist/index.js"), source)
    File.write!(adapter, "#!/bin/sh\nexit 0\n")
    File.chmod!(adapter, 0o755)
  end
end
