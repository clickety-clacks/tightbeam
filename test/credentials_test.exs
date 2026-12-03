defmodule Tightbeam.CredentialsTest do
  # Synchronous: the real-probe remote-status case shells out under the 5 s default
  # `GenServer.call`, terminal parking awaits onboarding across a pending edge, and
  # the hollow-home case boots a child BEAM. In the async phase they share the
  # runner with up to max_cases modules and test-file compilation.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Credentials
  alias Tightbeam.ErrorDiagnostic

  defp start_credentials(opts) do
    Credentials.start_link(Keyword.put(opts, :sh, credential_runner(opts)))
  end

  defp credential_runner(opts) do
    home =
      Tightbeam.Homes.home_path(
        Keyword.fetch!(opts, :base_dir),
        Keyword.fetch!(opts, :machine),
        :claude
      )

    warm = ["env", "CLAUDE_CONFIG_DIR=#{home}", "claude", "-p", "ok", "--model", "sonnet"]

    remote_warm =
      ["ssh" | Tightbeam.Harness.Support.ssh_opts()] ++
        [
          Keyword.get(opts, :ssh),
          Enum.map_join(warm, " ", &Tightbeam.Harness.Support.shell_quote/1)
        ]

    owner = self()
    delegate = Keyword.get(opts, :sh)

    fn argv ->
      cond do
        argv == warm or (Keyword.get(opts, :ssh) != nil and argv == remote_warm) ->
          send(owner, {:synthetic_credential_warm, home})
          {"", 0}

        true ->
          refute Enum.any?(argv, &String.contains?(&1, "CLAUDE_CONFIG_DIR")),
                 "unexpected vendor warm command must not reach the fixture shell"

          assert is_function(delegate, 1), "unexpected command without a synthetic runner"
          delegate.(argv)
      end
    end
  end

  setup do
    base = Path.join(System.tmp_dir!(), "tb-credentials-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base}
  end

  test "disabling accounts after native shared finish cannot expose an older credential", %{
    base: base
  } do
    alias Tightbeam.{DB, Homes, ProviderAccounts, Schema}

    previous = Application.fetch_env(:tightbeam, :provider_accounts_enabled)

    on_exit(fn ->
      case previous do
        {:ok, enabled} -> Application.put_env(:tightbeam, :provider_accounts_enabled, enabled)
        :error -> Application.delete_env(:tightbeam, :provider_accounts_enabled)
      end
    end)

    Application.put_env(:tightbeam, :provider_accounts_enabled, true)
    db = start_supervised!({DB, path: ":memory:", name: :native_opt_out_db})
    :ok = Schema.ensure_all(db)
    host = Tightbeam.Placement.local_host_name()
    status = start_supervised!({Agent, fn -> {"", 1} end})

    server =
      start_supervised!(
        {Credentials,
         name: :native_opt_out_credential_owner,
         machine: host,
         base_dir: base,
         provider_accounts_db: db,
         sh: fn _argv -> Agent.get(status, & &1) end}
      )

    assert {:ok, home, lease, "/fixture/claude"} =
             Credentials.begin_native_claude_onboard(server, "/fixture/claude")

    Agent.update(status, fn _ ->
      {JSON.encode!(%{
         "loggedIn" => true,
         "authMethod" => "claude.ai",
         "apiProvider" => "firstParty",
         "configDirectory" => home
       }), 0}
    end)

    assert :ok = Credentials.finish_native_claude_onboard(
               %{db: db, base_dir: base, provider_accounts_enabled: true},
               lease,
               server
             )
    assert ProviderAccounts.committed_claude_home(db, host, "shared") == %{epoch: lease, path: home}

    legacy = Path.join([Homes.home_path(base, host, :claude), ".tightbeam", "credential.json"])
    refute File.exists?(legacy)

    Application.put_env(:tightbeam, :provider_accounts_enabled, false)

    assert_raise Schema.ShapeError, ~r/managed Claude home is committed/, fn ->
      Schema.ensure_all(db)
    end

    assert File.dir?(home)
    assert ProviderAccounts.committed_claude_home(db, host, "shared") == %{epoch: lease, path: home}
    refute File.exists?(legacy)
  end

  test "credential redaction includes each account home but keeps metadata paths distinct", %{
    base: base
  } do
    host = "fixture-host"
    slot = "acct_" <> Tightbeam.Id.uuid4()
    shared = Credentials.credential_path(base, host, :openai)
    additional = Credentials.credential_path(base, host, :openai, slot)
    other_provider = Credentials.credential_path(base, host, :anthropic, slot)

    for path <- [shared, additional, other_provider] do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "synthetic")
    end

    assert Credentials.credential_path(base, host, :openai, "shared") == shared

    assert Credentials.metadata_path(base, host, :openai, slot) ==
             Path.join([Path.dirname(additional), ".tightbeam", "credential.json"])

    assert MapSet.new(Credentials.credential_secret_paths(base)) ==
             MapSet.new([shared, additional, other_provider])
  end

  test "native Claude preparation isolates a new home and cancellation preserves the old login",
       %{base: base} do
    host = "fixture-host"
    server =
      start_supervised!(
        {Credentials, name: :native_claude_fixture, machine: host, base_dir: base}
      )
    canonical = Tightbeam.Homes.home_path(base, host, :claude)
    old_path = Credentials.credential_path(base, host, :anthropic)
    File.mkdir_p!(canonical)
    File.write!(old_path, "prior synthetic login")

    assert {:ok, path, lease, "/fixture/claude"} =
             Credentials.begin_native_claude_onboard(server, "/fixture/claude")
    assert path == Tightbeam.Homes.claude_epoch_home(canonical, lease)
    assert File.read_link!(Path.join(path, "projects")) == Path.join(canonical, "projects")
    assert File.ls!(path) == ["projects"]
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o700

    prepared_credential = Path.join(path, ".credentials.json")
    File.write!(prepared_credential, "pending synthetic login")
    assert prepared_credential in Credentials.credential_secret_paths(base)

    assert {:error, :native_login_finish_required} =
             Credentials.finish_onboard(:anthropic, :subscription, lease, server)

    assert :ok = Credentials.cancel_onboard(:anthropic, lease, nil, server, :native_cli)
    refute File.exists?(path)
    assert File.read!(old_path) == "prior synthetic login"
    assert File.dir?(Path.join(canonical, "projects"))
  end

  test "a native shared login commits without a file and a failed re-sign keeps its home",
       %{base: base} do
    alias Tightbeam.Homes
    host = "fixture-host"
    status = start_supervised!({Agent, fn -> {"", 1} end})

    server =
      start_supervised!(
        {Credentials,
         name: :native_claude_finish_fixture,
         machine: host,
         base_dir: base,
         sh: fn argv ->
           assert Enum.any?(argv, &String.contains?(&1, "'auth' 'status' '--json'"))
           Agent.get(status, & &1)
         end}
      )

    canonical = Homes.home_path(base, host, :claude)
    metadata = Credentials.metadata_path(base, host, :anthropic, "shared")

    assert {:ok, first, lease, "/fixture/claude"} =
             Credentials.begin_native_claude_onboard(server, "/fixture/claude")
    assert {:error, :native_claude_login_not_ready} =
             Credentials.finish_native_claude_onboard(%{}, lease, server)

    refute File.exists?(metadata)

    ready = fn path ->
      {JSON.encode!(%{
         "loggedIn" => true,
         "authMethod" => "claude.ai",
         "apiProvider" => "firstParty",
         "configDirectory" => path
       }), 0}
    end

    Agent.update(status, fn _ -> ready.(first) end)
    assert :ok = Credentials.finish_native_claude_onboard(%{}, lease, server)
    assert File.dir?(first)
    refute File.exists?(Path.join(first, ".credentials.json"))
    assert Credentials.kind(:anthropic, server) == :subscription
    assert Credentials.status(:anthropic, server) == :onboarded

    committed = File.read!(metadata)
    assert %{"nativeHome" => %{"epoch" => ^lease, "path" => ^first}} = JSON.decode!(committed)

    assert {:ok, second, second_lease, "/fixture/claude"} =
             Credentials.begin_native_claude_onboard(server, "/fixture/claude")
    assert second != first
    assert Homes.claude_epoch_home(canonical, second_lease) == second

    assert {:error, :native_claude_login_not_ready} =
             Credentials.finish_native_claude_onboard(%{}, second_lease, server)

    assert {:error, :onboarding_lease_superseded} =
             Credentials.cancel_onboard(:anthropic, second_lease, server)

    assert :ok =
             Credentials.cancel_onboard(:anthropic, second_lease, nil, server, :native_cli)

    assert File.read!(metadata) == committed
    assert File.dir?(first)
    refute File.exists?(second)
  end

  test "native managed finish publishes the leased path without moving it", %{base: base} do
    alias Tightbeam.{DB, Placement, ProviderAccounts, Schema}

    db = start_supervised!({DB, path: ":memory:", name: :native_claude_account_db})
    :ok = Schema.ensure_all(db, provider_accounts_enabled: true)
    host = Placement.local_host_name()
    config = %{db: db, base_dir: base, provider_accounts_enabled: true}
    status = start_supervised!({Agent, fn -> nil end})

    server =
      start_supervised!(
        {Credentials,
         name: :native_claude_account_fixture,
         machine: host,
         base_dir: base,
         provider_accounts_db: db,
         sh: fn _argv -> Agent.get(status, & &1) end}
      )

    {:ok, %{"id" => id, "slot" => slot} = account} =
      ProviderAccounts.onboarding_target(db, host, "anthropic", "claude", "new", "Native")

    assert {:ok, home, lease, "/fixture/claude"} =
             Credentials.begin_account_onboard(
               :anthropic,
               account,
               server,
               {:native_cli, "/fixture/claude"}
             )

    assert ProviderAccounts.committed_claude_home(db, host, slot) == nil

    Agent.update(status, fn _ ->
      {JSON.encode!(%{
         "loggedIn" => true,
         "authMethod" => "claude.ai",
         "apiProvider" => "firstParty",
         "configDirectory" => home,
         "email" => nil,
         "orgId" => nil
       }), 0}
    end)

    assert {:error, :onboarding_lease_superseded} =
             Credentials.finish_account_onboard(:anthropic, id, lease, config, server)

    assert {:ok, %{identity_unverified: true}} =
             Credentials.finish_account_onboard(
               :anthropic,
               id,
               lease,
               config,
               server,
               :native_cli
             )

    assert ProviderAccounts.committed_claude_home(db, host, slot) == %{epoch: lease, path: home}
    assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, id)
    assert File.dir?(home)
    refute File.exists?(Path.join(home, ".credentials.json"))
    assert {:error, :native_claude_logout_required} =
             Credentials.remove_account(config, id, true)

    assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, id)
    assert File.dir?(home)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM account_writer_leases")
  end

  test "account staging is bound to its selected slot and cannot consume a legacy lease", %{
    base: base
  } do
    host = "fixture-host"

    server =
      start_supervised!(
        {Credentials, name: :account_stage_fixture, machine: host, base_dir: base}
      )

    account = fn ->
      id = "acct_" <> Tightbeam.Id.uuid4()

      %{
        "id" => id,
        "host" => host,
        "provider" => "openai",
        "kind" => "subscription",
        "slot" => id
      }
    end

    first = account.()
    second = account.()
    first_id = first["id"]
    second_id = second["id"]
    assert {:ok, shared_path, shared_lease} = Credentials.begin_onboard(:openai, server)

    assert {:ok, first_path, first_lease} =
             Credentials.begin_account_onboard(:openai, first, server)

    assert {:ok, second_path, second_lease} =
             Credentials.begin_account_onboard(:openai, second, server)

    assert length(Enum.uniq([shared_path, first_path, second_path])) == 3

    assert {:error, :onboarding_lease_superseded} =
             Credentials.account_onboarding_stage(:openai, second_id, first_lease, server)

    assert {:error, :onboarding_lease_superseded} =
             Credentials.cancel_account_onboard(:openai, first_id, shared_lease, server)

    assert {:ok, %{path: ^second_path, slot: ^second_id}} =
             Credentials.account_onboarding_stage(:openai, second_id, second_lease, server)

    assert :ok = Credentials.cancel_account_onboard(:openai, first_id, first_lease, server)
    refute File.exists?(first_path)
    assert File.dir?(shared_path)
    assert File.dir?(second_path)
    assert :ok = Credentials.cancel_account_onboard(:openai, second_id, second_lease, server)
    assert :ok = Credentials.cancel_onboard(:openai, shared_lease, server)
  end

  test "account finish holds its slot through publication and refuses a changed identity", %{
    base: base
  } do
    alias Tightbeam.{AccountWriter, DB, Placement, ProviderAccounts, Schema}

    db = start_supervised!({DB, path: ":memory:", name: :account_finish_fixture})
    assert :ok = Schema.ensure_all(db)
    assert :ok = ProviderAccounts.ensure_schema(db)
    assert :ok = Tightbeam.AccountWriter.ensure_schema(db)
    host = Placement.local_host_name()

    assert {:ok, account} =
             ProviderAccounts.onboarding_target(db, host, "openai", "codex", "new", "Second")

    id = account["id"]
    key = "codex:#{id}@#{host}"
    parent = self()
    identity_key = start_supervised!({Agent, fn -> "fixture-key" end})

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER fixture_signed_in_requires_writer
             BEFORE UPDATE OF loginState ON provider_accounts
             WHEN NEW.loginState='signed_in' AND NOT EXISTS (
               SELECT 1 FROM account_writer_replacements replacement
               JOIN account_writer_leases lease ON lease.leaseId=replacement.leaseId
               WHERE lease.adapterKey=NEW.harness || ':' || NEW.slot || '@' || NEW.host
             )
             BEGIN SELECT RAISE(ABORT, 'signed in outside replacement lease'); END;
             """)

    sh = fn
      ["sh", "-c", script] ->
        assert script =~ "account-identity"

        {JSON.encode!(%{
           "stagedSha256" => "fixture-digest",
           "identityKey" => Agent.get(identity_key, & &1),
           "identityReason" => nil
         }), 0}

      [
        _helper,
        "harness-exec",
        _identity,
        lease,
        "--writer-lock",
        _lock,
        "--writer-receipt",
        receipt,
        "--",
        _native,
        "account-promote",
        "openai",
        source,
        destination,
        "fixture-digest"
      ] ->
        assert AccountWriter.replacing?(db, key)
        refute AccountWriter.replacing?(db, "codex:shared@#{host}")
        File.cp!(source, destination)
        File.mkdir_p!(Path.dirname(receipt))
        File.write!(receipt, "tightbeam-account-writer-v1\t#{lease}\t0\n")
        send(parent, {:promoted, destination})
        {"", 0}

      [
        _helper,
        "harness-exec",
        _identity,
        lease,
        "--writer-lock",
        _lock,
        "--writer-receipt",
        receipt,
        "--",
        "/bin/rm",
        "-f",
        "--",
        destination
      ] ->
        assert {:ok, {:error, :credential_writer_active}} = AccountWriter.reserve(db, key)
        File.rm!(destination)
        File.write!(receipt, "tightbeam-account-writer-v1\t#{lease}\t0\n")
        send(parent, {:deleted, destination})
        {"", 0}

      ["cat", receipt] ->
        case File.read(receipt) do
          {:ok, bytes} -> {bytes, 0}
          {:error, :enoent} -> {"", 1}
        end
    end

    server =
      start_supervised!(
        {Credentials,
         name: :finish_account_fixture, machine: host, base_dir: base, provider_accounts_db: db}
      )

    assert {:ok, staging, lease} = Credentials.begin_account_onboard(:openai, account, server)
    File.write!(Path.join(staging, "auth.json"), "synthetic")

    config = %{
      base_dir: base,
      db: db,
      sh: sh,
      capacity_account_changed: fn ^id, event ->
        assert {:ok, []} =
                 DB.query(db, "SELECT 1 FROM account_writer_leases WHERE adapterKey=?1", [key])

        row = ProviderAccounts.get(db, id)
        assert row["loginState"] == if(event == :removed, do: "removed", else: "signed_in")
        send(parent, {:capacity_changed, id, event})
        :ok
      end
    }

    assert {:ok, %{identity_unverified: false}} =
             Credentials.finish_account_onboard(:openai, id, lease, config, server)

    destination = Credentials.credential_path(base, host, :openai, id)
    assert_receive {:promoted, ^destination}
    assert_receive {:capacity_changed, ^id, :signed_in}
    assert File.read!(destination) == "synthetic"
    refute File.exists?(Credentials.credential_path(base, host, :openai))

    assert %{"identityKey" => "fixture-key", "loginState" => "signed_in", "enabled" => true} =
             ProviderAccounts.get(db, id)

    refute AccountWriter.replacing?(db, key)

    assert {:error, :onboarding_lease_superseded} =
             Credentials.finish_account_onboard(:openai, id, lease, config, server)

    assert {:ok, staging, lease} = Credentials.begin_account_onboard(:openai, account, server)
    File.write!(Path.join(staging, "auth.json"), "re-signed synthetic credential")
    assert {:ok, _} = Credentials.finish_account_onboard(:openai, id, lease, config, server)
    assert_receive {:promoted, ^destination}
    assert_receive {:capacity_changed, ^id, :resigned_same_identity}

    Agent.update(identity_key, fn _ -> nil end)
    assert {:ok, staging, lease} = Credentials.begin_account_onboard(:openai, account, server)
    File.write!(Path.join(staging, "auth.json"), "re-signed synthetic credential")

    assert {:ok, %{identity_unverified: true}} =
             Credentials.finish_account_onboard(:openai, id, lease, config, server)

    assert_receive {:promoted, ^destination}
    assert_receive {:capacity_changed, ^id, :signed_in}

    assert {:ok, staging, lease} = Credentials.begin_account_onboard(:openai, account, server)
    File.write!(Path.join(staging, "auth.json"), "different synthetic credential")
    Agent.update(identity_key, fn _ -> "different-key" end)

    assert {:error, :account_identity_changed} =
             Credentials.finish_account_onboard(:openai, id, lease, config, server)

    refute_receive {:promoted, _}
    refute_received {:capacity_changed, _, _}
    refute AccountWriter.replacing?(db, key)
    assert File.read!(destination) == "re-signed synthetic credential"

    assert %{"identityKey" => "fixture-key", "loginState" => "signed_in"} =
             ProviderAccounts.get(db, id)

    shared = Credentials.credential_path(base, host, :openai)
    File.write!(shared, "synthetic shared")

    assert {:ok, :ok} = Credentials.remove_account(config, id, false)
    assert_receive {:capacity_changed, ^id, :removed}
    assert File.read!(destination) == "re-signed synthetic credential"

    assert {:ok, :ok} = Credentials.remove_account(config, id, true)
    assert_receive {:deleted, ^destination}
    assert_receive {:capacity_changed, ^id, :removed}
    refute File.exists?(destination)
    assert File.read!(shared) == "synthetic shared"
  end

  test "implicit sign-in changes credential kind under the shared slot writer lease", %{
    base: base
  } do
    alias Tightbeam.{AccountWriter, DB, Placement, ProviderAccounts, Schema}

    db = start_supervised!({DB, path: ":memory:", name: :implicit_shared_writer})
    assert :ok = Schema.ensure_all(db, provider_accounts_enabled: true)
    host = Placement.local_host_name()

    assert {:ok, :ok} =
             ProviderAccounts.record_existing_shared(
               db,
               host,
               :openai,
               :codex,
               :subscription,
               "signed_in",
               "ok",
               1
             )

    id = ProviderAccounts.shared_id(db, :codex, host)
    key = "codex:shared@#{host}"
    destination = Credentials.credential_path(base, host, :openai)
    File.mkdir_p!(Path.dirname(destination))
    File.write!(destination, "synthetic old")
    owner = self()

    sh = fn
      ["sh", "-c", script] ->
        assert script =~ "account-identity"

        identity =
          if script =~ "--api-key",
            do: %{"identityKey" => nil, "identityReason" => "not_exposed_by_provider"},
            else: %{"identityKey" => "fixture-key", "identityReason" => nil}

        {JSON.encode!(Map.put(identity, "stagedSha256", "fixture-digest")), 0}

      [
        _,
        "harness-exec",
        _,
        lease,
        "--writer-lock",
        _,
        "--writer-receipt",
        receipt,
        "--",
        _,
        "account-promote",
        "openai",
        source,
        ^destination,
        "fixture-digest" | kind_args
      ] ->
        assert AccountWriter.replacing?(db, key)
        assert %{"loginState" => "unknown"} = ProviderAccounts.get(db, id)
        assert kind_args in [[], ["--api-key"]]
        File.cp!(source, destination)
        File.mkdir_p!(Path.dirname(receipt))
        File.write!(receipt, "tightbeam-account-writer-v1\t#{lease}\t0\n")
        send(owner, :promoted_shared)
        {"", 0}

      ["cat", receipt] ->
        case File.read(receipt) do
          {:ok, bytes} -> {bytes, 0}
          {:error, :enoent} -> {"absent", 1}
        end
    end

    config = %{base_dir: base, db: db, sh: sh}

    server =
      start_supervised!(
        {Credentials,
         name: :implicit_shared_writer_credentials,
         machine: host,
         base_dir: base,
         provider_accounts_db: db,
         account_writer_config: config,
         on_credential_present: fn provider ->
           send(owner, {:present, provider})
           :ok
         end}
      )

    assert {:ok, {:ok, writer}} = AccountWriter.reserve(db, key)
    assert {:ok, stage, lease} = Credentials.begin_onboard(:openai, server)
    File.write!(Path.join(stage, "auth.json"), "synthetic retired attempt")

    assert {:error, :credential_writer_active} =
             Credentials.finish_onboard(:openai, :api_key, lease, server)

    assert File.read!(destination) == "synthetic old"
    refute_received :promoted_shared
    assert {:ok, true} = AccountWriter.settle(db, key, writer)

    for {kind, identity} <- [api_key: nil, subscription: "fixture-key"] do
      bytes = "synthetic #{kind}"
      assert {:ok, stage, lease} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(stage, "auth.json"), bytes)
      assert :ok = Credentials.finish_onboard(:openai, kind, lease, server)
      assert_receive :promoted_shared
      assert_receive {:present, :openai}
      assert File.read!(destination) == bytes

      assert %{"kind" => kind_name, "onboarded" => true} =
               Credentials.metadata_path(base, host, :openai, "shared")
               |> File.read!()
               |> JSON.decode!()

      assert kind_name == to_string(kind)

      assert %{
               "id" => ^id,
               "slot" => "shared",
               "kind" => ^kind_name,
               "identityKey" => ^identity,
               "loginState" => "signed_in"
             } =
               ProviderAccounts.for_slot(db, host, :codex, "shared")

      refute AccountWriter.replacing?(db, key)
    end
  end

  test "Claude warms only the selected home under its writer lock", %{base: base} do
    alias Tightbeam.{DB, Homes, Placement, Schema}

    db = start_supervised!({DB, path: ":memory:", name: :account_warm_fixture})
    assert :ok = Schema.ensure_all(db, provider_accounts_enabled: true)
    host = Placement.local_host_name()
    account = %{"host" => host, "harness" => "claude", "slot" => "acct_warm_fixture"}
    home = Homes.home_path(base, host, :claude, account["slot"])
    lock_path = Homes.account_writer_lock(home)
    config_dir = "CLAUDE_CONFIG_DIR=#{home}"

    sh = fn
      [
        _native,
        "harness-exec",
        _identity,
        lease,
        "--writer-lock",
        ^lock_path,
        "--writer-receipt",
        receipt,
        "--",
        "env",
        ^config_dir,
        _claude,
        "-p",
        "ok",
        "--model",
        "sonnet"
      ] ->
        File.mkdir_p!(Path.dirname(receipt))
        File.write!(receipt, "tightbeam-account-writer-v1\t#{lease}\t0\n")
        {"", 0}

      ["cat", receipt] ->
        {File.read!(receipt), 0}
    end

    config = %{base_dir: base, db: db, sh: sh}
    assert {:ok, %{target: target}} = Credentials.account_target(config, account)
    assert {:ok, {"", 0}} = Tightbeam.Harness.Claude.warm_account_home(config, account, target)
  end

  test "Cursor onboarding commands require the API-key ceremony" do
    assert Credentials.onboard_command(:cursor) ==
             "tightbeam onboard cursor --api-key"
  end

  test "credential fixture isolates exact local and remote warm commands", ctx do
    owner = self()

    delegate = fn argv ->
      send(owner, {:delegated, argv})
      {"fixture", 0}
    end

    for ssh <- [nil, "worker"] do
      runner = credential_runner(base_dir: ctx.base, machine: "worker", ssh: ssh, sh: delegate)
      home = Tightbeam.Homes.home_path(ctx.base, "worker", :claude)
      target = %{host_config: %{ssh: ssh}, sh: runner}
      assert :ok = Tightbeam.Harness.Claude.warm_home(target, home)
      assert_receive {:synthetic_credential_warm, ^home}
      refute_receive {:delegated, _}
      assert {"fixture", 0} = runner.(["fixture-filesystem-operation"])
      assert_receive {:delegated, ["fixture-filesystem-operation"]}

      assert_raise ExUnit.AssertionError, fn ->
        runner.(["env", "CLAUDE_CONFIG_DIR=#{home}", "claude", "-p", "unexpected"])
      end

      assert_raise ExUnit.AssertionError, fn ->
        runner.(["ssh", "worker", "env CLAUDE_CONFIG_DIR=#{home} claude -p unexpected"])
      end

      refute_receive {:delegated, _}
    end
  end

  test "onboard_command names a CLI-valid recovery for every provider" do
    # local-openai/opencode-go: the underscore atom form and a bare --as-user are rejected by
    # `tightbeam onboard` (cli/src/args.rs); the remedy must be hyphenated and carry the flags
    # each provider requires.
    assert Credentials.onboard_command(:local_openai) ==
             "tightbeam onboard local-openai --endpoint <endpoint-url> --name <provider-name>"

    assert Credentials.onboard_command(:opencode_go) ==
             "tightbeam onboard opencode-go --api-key"

    refute Credentials.onboard_command(:local_openai) =~ "local_openai"
    refute Credentials.onboard_command(:opencode_go) =~ "opencode_go"

    # Providers whose atom already equals the CLI name and need no extra flags are unchanged.
    assert Credentials.onboard_command(:anthropic) ==
             "tightbeam onboard anthropic"

    assert Credentials.onboard_command(:openai) == "tightbeam onboard openai"
  end

  test "onboarding commits before the credential-present callback and success publication", ctx do
    owner = self()

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarders: %{
          openai: fn _state ->
            send(owner, {:step, :obtain})
            {:ok, %{bytes: ~S({"token":"new"}), expires_at: nil}}
          end
        },
        gate: fn _ ->
          send(owner, {:step, :gate})
          :ok
        end,
        stop: fn _ ->
          send(owner, {:step, :stop})
          :ok
        end,
        start: fn _, _ ->
          assert File.read!(Credentials.credential_path(ctx.base, "lab1", :openai)) ==
                   ~S({"token":"new"})

          send(owner, {:step, :start})
          :ok
        end,
        on_credential_present: fn :openai ->
          metadata =
            Path.join([
              Tightbeam.Homes.home_path(ctx.base, "lab1", :codex),
              ".tightbeam",
              "credential.json"
            ])
            |> File.read!()
            |> JSON.decode!()

          assert metadata["onboarded"] == true
          send(owner, {:step, :credential_present})
          :ok
        end,
        resume: fn _ ->
          send(owner, {:step, :resume})
          :ok
        end
      )

    assert :ok = Credentials.onboard(:openai, server)

    steps =
      for _ <- 1..6 do
        assert_receive {:step, step}
        step
      end

    assert steps == [:gate, :stop, :obtain, :start, :credential_present, :resume]
    refute_receive {:step, :credential_present}

    store = Credentials.credential_path(ctx.base, "lab1", :openai)
    home = Tightbeam.Homes.home_path(ctx.base, "lab1", :codex)
    metadata = Path.join([home, ".tightbeam", "credential.json"])
    assert File.stat!(store).mode |> Bitwise.band(0o777) == 0o600
    assert File.stat!(metadata).mode |> Bitwise.band(0o777) == 0o600
    assert File.lstat!(store).type == :regular
    assert File.read!(store) == ~S({"token":"new"})
    refute File.exists?(Path.join(ctx.base, "auth"))
    assert Credentials.status(:openai, server) == :onboarded
  end

  test "failed onboarding stays stopped and never starts the revoked runtime", ctx do
    owner = self()

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarders: %{openai: fn _ -> {:error, :human_unavailable} end},
        gate: fn _ ->
          send(owner, :gate)
          :ok
        end,
        stop: fn _ ->
          send(owner, :stop)
          :ok
        end,
        start: fn _, _ ->
          send(owner, :forbidden_start)
          :ok
        end,
        resume: fn _ ->
          send(owner, :forbidden_resume)
          :ok
        end,
        publish_sessions: fn _captured, transition ->
          send(owner, {:forbidden_publish, transition})
        end
      )

    assert {:error, :human_unavailable} = Credentials.onboard(:openai, server)
    assert_receive :gate
    assert_receive :stop
    refute_receive :forbidden_start
    refute_receive :forbidden_resume
    refute_receive {:forbidden_publish, _}
    assert Credentials.status(:openai, server) == {:needs_onboarding, :missing}
  end

  test "a direct onboarding runtime failure keeps the installed credential unverified", ctx do
    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarders: %{
          openai: fn _ -> {:ok, %{bytes: "candidate", expires_at: nil}} end
        },
        start: fn :openai, :subscription -> {:error, :runtime_start_failed} end
      )

    assert {:error, :runtime_start_failed} = Credentials.onboard(:openai, server)

    assert {:needs_onboarding, {:present_but_unverified, cause}} =
             Credentials.status(:openai, server)

    assert cause["finish"] =~ "runtime_start_failed"
    assert File.read!(Credentials.credential_path(ctx.base, "lab1", :openai)) == "candidate"

    GenServer.stop(server)
    {:ok, restarted} = start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

    assert {:needs_onboarding, {:present_but_unverified, ^cause}} =
             Credentials.status(:openai, restarted)
  end

  test "an absent harness-home credential is missing", ctx do
    credential = Credentials.credential_path(ctx.base, "lab1", :openai)
    metadata = Path.join([Path.dirname(credential), ".tightbeam", "credential.json"])
    {:ok, server} = start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

    refute File.exists?(credential)
    assert Credentials.status(:openai, server) == {:needs_onboarding, :missing}

    File.mkdir_p!(Path.dirname(metadata))
    File.write!(metadata, JSON.encode!(%{"onboarded" => true, "kind" => "api_key"}))
    assert Credentials.kind_at(ctx.base, "lab1", :openai) == :none
  end

  test "kind metadata that exists but cannot be used logs why the fallback was taken", ctx do
    credential = Credentials.credential_path(ctx.base, "lab1", :openai)
    metadata = Path.join([Path.dirname(credential), ".tightbeam", "credential.json"])

    assert ExUnit.CaptureLog.capture_log(fn ->
             assert Credentials.kind_at(ctx.base, "lab1", :openai) == :none
           end) == ""

    File.mkdir_p!(Path.dirname(metadata))
    File.write!(metadata, ~s({"kind": x}))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Credentials.kind_at(ctx.base, "lab1", :openai) == :none
      end)

    assert log =~ "credential kind for openai fell back to none: #{metadata} is not valid JSON"
    assert log =~ "invalid byte at offset 9"

    File.rm!(metadata)
    File.mkdir_p!(metadata)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Credentials.kind_at(ctx.base, "lab1", :openai) == :none
      end)

    assert log =~ "#{metadata} could not be read: illegal operation on a directory"
  end

  test "a stale legacy store and a credential symlink are not authority", ctx do
    legacy = Path.join([ctx.base, "auth", "codex", "auth.json"])
    target = Path.join(ctx.base, "legacy-token")
    credential = Credentials.credential_path(ctx.base, "lab1", :openai)
    File.mkdir_p!(Path.dirname(legacy))
    File.write!(legacy, ~S({"token":"stale"}))
    File.write!(target, ~S({"token":"outside-home"}))
    File.mkdir_p!(Path.dirname(credential))
    File.ln_s!(target, credential)

    {:ok, server} = start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

    assert Credentials.status(:openai, server) == {:needs_onboarding, :missing}
    assert Credentials.kind(:openai, server) == :none
    assert File.read!(legacy) == ~S({"token":"stale"})
  end

  test "corrupt credential metadata refuses with its path and expected shape", ctx do
    store = Path.join([ctx.base, "homes", "lab1", "codex"])
    metadata = Path.join([store, ".tightbeam", "credential.json"])
    File.mkdir_p!(Path.dirname(metadata))
    File.write!(metadata, "not json")

    {:ok, server} = start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

    assert Credentials.status(:openai, server) ==
             {:needs_onboarding,
              {:credential_store_unreadable,
               %{path: metadata, found: :invalid_json, expected: :valid_json_object}}}
  end

  test "remote absence requires a positively traversable parent", ctx do
    parent = Path.join([ctx.base, "homes", "worker"])

    {:ok, server} = path_map_server(ctx.base, %{parent => :directory})

    assert Credentials.status(:openai, server) == {:needs_onboarding, :missing}
  end

  test "remote store below an untraversable parent refuses rather than guessing absence", ctx do
    parent = Path.join([ctx.base, "homes", "worker"])

    {:ok, server} = path_map_server(ctx.base, %{parent => :untraversable_directory})

    assert Credentials.status(:openai, server) ==
             {:needs_onboarding,
              {:credential_store_unreadable,
               %{path: parent, found: :untraversable, expected: :traversable_directory}}}
  end

  # The one remote-status case that runs the real `test` binary against a real
  # chmod, so the path-map fake above cannot drift from what `test -x` answers.
  test "remote store below an untraversable parent refuses through real probes", ctx do
    parent = Path.join([ctx.base, "homes", "worker"])
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o600)
    on_exit(fn -> File.chmod(parent, 0o700) end)

    {:ok, server} = remote_server(ctx.base)

    assert Credentials.status(:openai, server) ==
             {:needs_onboarding,
              {:credential_store_unreadable,
               %{path: parent, found: :untraversable, expected: :traversable_directory}}}
  end

  test "a blocked remote status stays pending while its owner remains responsive", ctx do
    parent = self()

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        sh: fn _command ->
          send(parent, {:status_probe_started, self()})
          receive do: (:release_status_probe -> {"", 1})
        end
      )

    caller =
      Task.async(fn ->
        GenServer.call(
          server,
          {:status, :openai, System.monotonic_time(:millisecond) + 5_000},
          6_000
        )
      end)

    assert_receive {:status_probe_started, worker}
    monitor = Process.monitor(worker)
    assert map_size(:sys.get_state(server).status_reads) == 1

    assert {:pending, nil} =
             Task.await(caller, 6_000)

    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 2_000
    assert :sys.get_state(server).status_reads == %{}
  end

  test "sequential remote probes share one status deadline", ctx do
    parent = self()

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        sh: fn command ->
          send(parent, {:status_command, self(), command})
          receive do: ({:status_command_result, result} -> result)
        end
      )

    caller =
      Task.async(fn ->
        GenServer.call(
          server,
          {:status, :openai, System.monotonic_time(:millisecond) + 5_000},
          6_000
        )
      end)

    for _ <- 1..3 do
      assert_receive {:status_command, worker, _command}
      send(worker, {:status_command_result, {"", 1}})
    end

    assert_receive {:status_command, stalled_worker, _command}
    monitor = Process.monitor(stalled_worker)

    assert {:pending, nil} = Task.await(caller, 6_000)
    assert_receive {:DOWN, ^monitor, :process, ^stalled_worker, _reason}, 1_000
    refute_receive {:status_command, _, _}
  end

  test "an unanswered first check retries and later timeouts retain a completed answer", ctx do
    calls = :atomics.new(1, [])

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        sh: fn command ->
          if :atomics.add_get(calls, 1, 1) == 1 do
            receive do: (:release_probe -> run_remote_command(command))
          else
            run_remote_command(command)
          end
        end
      )

    assert Credentials.status(:openai, server) == {:pending, nil}
    first = Credentials.status(:openai, server)
    assert match?({:needs_onboarding, _}, first)
    assert :atomics.get(calls, 1) > 1

    :sys.replace_state(server, fn state ->
      %{state | sh: fn _command -> receive do: (:release_probe -> {"", 1}) end}
    end)

    assert Credentials.status(:openai, server) == first
  end

  test "queueing behind a lifecycle call cannot start an expired status read", ctx do
    parent = self()
    machine = "status-queue-#{System.unique_integer([:positive])}"
    server_name = {:global, {Credentials, machine}}

    {:ok, server} =
      start_credentials(
        name: server_name,
        base_dir: ctx.base,
        machine: machine,
        gate: fn _provider ->
          send(parent, {:gate_entered, self()})
          receive do: (:release_gate -> :ok)
        end
      )

    lifecycle = Task.async(fn -> Credentials.begin_onboard(:openai, server_name) end)
    assert_receive {:gate_entered, ^server}

    caller = Task.async(fn -> Credentials.status(:openai, server_name) end)

    Process.sleep(5_100)
    send(server, :release_gate)
    assert {:ok, _staging, _lease_id} = Task.await(lifecycle, 1_000)
    assert {:pending, nil} = Task.await(caller, 6_000)
    assert :sys.get_state(server).status_reads == %{}
  end

  test "an expired queued status cannot sweep a remote lease after its caller leaves", ctx do
    parent = self()
    machine = "stale-status-#{System.unique_integer([:positive])}"
    server_name = {:global, {Credentials, machine}}
    staging = Path.join(ctx.base, "stale-staging")
    File.mkdir_p!(staging)
    calls = :atomics.new(1, [])

    {:ok, server} =
      start_credentials(
        name: server_name,
        base_dir: ctx.base,
        machine: machine,
        ssh: "worker",
        now: fn -> 1 end,
        sh: fn command ->
          if :atomics.add_get(calls, 1, 1) == 1 do
            send(parent, {:kind_probe_started, self()})
            receive do: (:release_kind_probe -> :ok)
          end

          run_remote_command(command)
        end
      )

    :sys.replace_state(server, fn state ->
      %{
        state
        | pending: Map.put(state.pending, :openai, %{id: "stale", path: staging, expires_at: 0})
      }
    end)

    kind = Task.async(fn -> GenServer.call(server_name, {:kind, :openai}, :infinity) end)
    assert_receive {:kind_probe_started, worker}

    caller =
      Task.async(fn ->
        try do
          GenServer.call(
            server_name,
            {:status, :openai, System.monotonic_time(:millisecond) + 5_000},
            5_000
          )
        catch
          :exit, {:timeout, _} -> :timed_out
        end
      end)

    assert :timed_out = Task.await(caller, 6_000)

    send(worker, :release_kind_probe)
    Task.await(kind, 1_000)
    assert File.exists?(staging)
    assert :sys.get_state(server).pending.openai.id == "stale"
  end

  test "remote transport refusal is unknown rather than missing", ctx do
    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        sh: fn _command -> {"connection closed", 255} end
      )

    assert Credentials.status(:openai, server) ==
             {:unavailable, %{host: "worker", provider: :openai, reason: {:transport, 255}}}
  end

  test "default remote runner preserves onboarded and missing after credential presence checks",
       ctx do
    script = Path.join(ctx.base, "synthetic-ssh")
    File.mkdir_p!(ctx.base)

    File.write!(
      script,
      "#!/bin/sh\nwhile [ \"$1\" = '-o' ]; do shift 2; done\nshift\nexec /bin/sh -c \"$*\"\n"
    )

    File.chmod!(script, 0o700)

    home = Tightbeam.Homes.home_path(ctx.base, "worker", :codex)
    File.mkdir_p!(home)
    credential = Path.join(home, "auth.json")
    File.write!(credential, "synthetic credential presence")

    {:ok, server} =
      Credentials.start_link(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        ssh_bin: script
      )

    assert Credentials.status(:openai, server) == :onboarded
    File.rm!(credential)
    assert Credentials.status(:openai, server) == {:needs_onboarding, :missing}
  end

  test "local-openai remote presence transport failure stays unavailable", ctx do
    home = Tightbeam.Homes.home_path(ctx.base, "worker", :pi)
    File.mkdir_p!(home)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        sh: fn command ->
          if Enum.any?(command, &String.contains?(&1, "/bin/ls -1")),
            do: {"synthetic transport refusal", 255},
            else: run_remote_command(command)
        end
      )

    assert Credentials.status(:local_openai, server) ==
             {:unavailable, %{host: "worker", provider: :local_openai, reason: {:transport, 255}}}
  end

  test "local-openai status cancellation stops its connected remote presence command", ctx do
    File.mkdir_p!(ctx.base)
    script = Path.join(ctx.base, "synthetic-ssh")
    fifo = Path.join(ctx.base, "stalled-presence")
    marker = Path.join(ctx.base, "presence-pid")
    {"", 0} = System.cmd("mkfifo", [fifo])

    File.write!(
      script,
      "#!/bin/sh\n" <>
        "while [ \"$1\" = '-o' ]; do shift 2; done\n" <>
        "shift\n" <>
        "case \"$*\" in\n" <>
        "  *'/bin/ls -1'*) printf '%s' \"$$\" > '#{marker}'; read line < '#{fifo}' ;;\n" <>
        "  *) exec /bin/sh -c \"$*\" ;;\n" <>
        "esac\n"
    )

    File.chmod!(script, 0o700)
    File.mkdir_p!(Tightbeam.Homes.home_path(ctx.base, "worker", :pi))

    {:ok, server} =
      Credentials.start_link(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        ssh_bin: script
      )

    caller = Task.async(fn -> Credentials.status(:local_openai, server) end)

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             File.exists?(marker)
           end)

    assert {:ok, _staging, _lease_id} = Credentials.begin_onboard(:local_openai, server)
    assert {:unavailable, %{reason: :lifecycle_changed}} = Task.await(caller, 1_000)

    pid = File.read!(marker)
    assert {_, code} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert code != 0
  end

  test "an expired remote lease is cleaned at the status read seam", ctx do
    clock = :counters.new(1, [])
    :counters.put(clock, 1, 1_000)
    File.mkdir_p!(Path.join([ctx.base, "homes", "worker"]))

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        sh: &run_remote_command/1,
        onboarding_lease_ms: 60_000,
        now: fn -> :counters.get(clock, 1) end
      )

    assert {:ok, staging, _lease_id} = Credentials.begin_onboard(:openai, server)
    assert Credentials.status(:openai, server) == {:needs_onboarding, :in_progress}

    :counters.add(clock, 1, 61)

    assert Credentials.status(:openai, server) == {:needs_onboarding, :missing}
    refute File.exists?(staging)
    assert :sys.get_state(server).pending == %{}
  end

  test "a lifecycle mutation cancels a remote status and ignores its late answer", ctx do
    parent = self()
    calls = :atomics.new(1, [])

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        sh: fn command ->
          if :atomics.add_get(calls, 1, 1) == 1 do
            send(parent, {:status_probe_started, self()})
            receive do: (:release_status_probe -> {"", 0})
          else
            run_remote_command(command)
          end
        end
      )

    caller = Task.async(fn -> Credentials.status(:openai, server) end)
    assert_receive {:status_probe_started, worker}
    monitor = Process.monitor(worker)
    [{ref, _read}] = Map.to_list(:sys.get_state(server).status_reads)

    assert {:ok, _staging, _lease_id} = Credentials.begin_onboard(:openai, server)
    assert {:unavailable, %{reason: :lifecycle_changed}} = Task.await(caller, 1_000)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 1_000

    send(server, {:status_result, ref, :onboarded})
    assert Credentials.status(:openai, server) == {:needs_onboarding, :in_progress}
  end

  test "a connected but stalled remote command is bounded and its owned port closes", ctx do
    script = Path.join(ctx.base, "synthetic-ssh")
    fifo = Path.join(ctx.base, "stalled-command")
    marker = Path.join(ctx.base, "command-pid")
    File.mkdir_p!(ctx.base)
    {"", 0} = System.cmd("mkfifo", [fifo])
    File.write!(script, "#!/bin/sh\nprintf '%s' \"$$\" > '#{marker}'\nread line < '#{fifo}'\n")
    File.chmod!(script, 0o700)

    {:ok, server} =
      Credentials.start_link(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        ssh_bin: script
      )

    caller =
      Task.async(fn ->
        GenServer.call(
          server,
          {:status, :openai, System.monotonic_time(:millisecond) + 5_000},
          6_000
        )
      end)

    read = await_status_read(server)
    monitor = Process.monitor(read.pid)

    assert {:pending, nil} =
             Task.await(caller, 6_000)

    assert_receive {:DOWN, ^monitor, :process, _, _reason}, 1_000

    assert File.exists?(marker)
    pid = File.read!(marker)
    assert {_, code} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert code != 0
    assert :sys.get_state(server).status_reads == %{}
  end

  test "Codex credential is never written while stop cannot confirm runtime exit", ctx do
    store = Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])
    File.mkdir_p!(Path.dirname(store))
    File.write!(store, "runtime-owned")

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarders: %{openai: fn _ -> flunk("onboarder ran while runtime was live") end},
        stop: fn :openai -> {:error, :runtime_live} end
      )

    assert {:error, :runtime_live} = Credentials.onboard(:openai, server)
    assert File.read!(store) == "runtime-owned"
  end

  test "stored expiry is never treated as credential health", ctx do
    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        sh: Tightbeam.CredentialWarmFixture.runner(ctx.base, "lab1"),
        now: fn -> 100 end,
        onboarders: %{
          anthropic: fn _ ->
            {:ok, %{bytes: "setup-token", expires_at: 101, subscription_status: "supported"}}
          end
        }
      )

    assert :ok = Credentials.onboard(:anthropic, server)
    assert Credentials.status(:anthropic, server) == :onboarded
    assert {:messages, []} = Process.info(server, :messages)

    :sys.replace_state(server, fn state -> %{state | now: fn -> 101 end} end)
    assert Credentials.status(:anthropic, server) == :onboarded
    assert {:messages, []} = Process.info(server, :messages)
  end

  test "terminal evidence delegates to the harness classifier", _ctx do
    terminal_capture = fixture("codex-account-updated-logged-out-0.145.0.json")
    terminal = terminal_capture["params"]
    logged_in = fixture("codex-account-updated-chatgpt-0.145.0.json")["params"]

    assert Credentials.terminal_evidence?(:openai, terminal)
    refute Credentials.terminal_evidence?(:openai, logged_in)
    refute Credentials.terminal_evidence?(:openai, terminal_capture)
    refute Credentials.terminal_evidence?(:anthropic, terminal)
    refute Credentials.terminal_evidence?(:openai, %{"classification" => "terminal"})

    for {provider, harness, evidence} <- [
          {:openai, Tightbeam.Harness.Codex, terminal},
          {:openai, Tightbeam.Harness.Codex, logged_in},
          {:anthropic, Tightbeam.Harness.Claude, terminal}
        ] do
      assert Credentials.terminal_evidence?(provider, evidence) ==
               (harness.classify_auth_event(evidence) == :terminal)
    end

    for name <- [
          "transient-401.json",
          "unknown-account-event.json",
          "reauthentication-required.json",
          "refresh-reason-unauthorized.json"
        ] do
      refute Credentials.terminal_evidence?(:openai, fixture(name))
    end
  end

  test "terminal mark parks without restart and replacement onboarding resumes on new bytes",
       ctx do
    owner = self()

    {:ok, park_receiver} =
      Tightbeam.CredentialParkTestReceiver.start_link(fn _provider ->
        send(owner, :park)
        :ok
      end)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarders: %{
          openai: fn _ -> {:ok, %{bytes: "replacement", expires_at: nil}} end
        },
        gate: fn _ ->
          send(owner, :gate)
          :ok
        end,
        park_edge: Tightbeam.CommandEdge.request_to(park_receiver),
        stop: fn _ ->
          send(owner, :stop)
          :ok
        end,
        start: fn _, _ ->
          send(
            owner,
            {:start, File.read!(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"]))}
          )

          :ok
        end,
        resume: fn _ ->
          send(owner, :resume)
          :ok
        end,
        capture_sessions: fn provider ->
          send(owner, {:capture, provider})
          [:captured_session]
        end,
        publish_sessions: fn captured, transition ->
          send(owner, {:publish, captured, transition})
          :ok
        end
      )

    evidence = fixture("codex-account-updated-logged-out-0.145.0.json")["params"]
    assert :ok = Credentials.mark_terminal(:openai, evidence, server)
    assert_receive :gate
    assert_receive {:capture, :openai}
    assert_receive :park
    assert_receive {:publish, [:captured_session], :terminal}
    refute_receive {:start, _}
    refute_receive :resume
    assert Credentials.status(:openai, server) == {:needs_onboarding, :revoked}

    assert :ok = Credentials.mark_terminal(:openai, evidence, server)
    refute_receive :gate
    refute_receive {:capture, :openai}
    refute_receive :park
    refute_receive {:publish, _, :terminal}

    assert :ok = Credentials.onboard(:openai, server)
    assert_receive :gate
    assert_receive :stop
    assert_receive {:start, "replacement"}
    assert_receive {:capture, :openai}
    assert_receive :resume
    assert_receive {:publish, [:captured_session], :onboarded}
    assert Credentials.status(:openai, server) == :onboarded
  end

  test "an unconfirmed park is returned as data and Credentials keeps the durable gate", ctx do
    owner = self()
    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    {:ok, park_receiver} =
      Tightbeam.CredentialParkTestReceiver.start_link(fn :openai ->
        case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
          0 -> {:error, {:park_unconfirmed, :identity_unavailable}}
          1 -> :ok
        end
      end)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        park_edge: Tightbeam.CommandEdge.request_to(park_receiver),
        capture_sessions: fn :openai -> [:captured_session] end,
        publish_sessions: fn captured, transition ->
          send(owner, {:publish, captured, transition})
          :ok
        end,
        log_event: fn kind, subject, detail ->
          send(owner, {:log_event, kind, subject, detail})
          :ok
        end
      )

    evidence = fixture("codex-account-updated-logged-out-0.145.0.json")["params"]

    assert {:error, {:park_unconfirmed, :identity_unavailable}} =
             Credentials.mark_terminal(:openai, evidence, server)

    assert Process.alive?(server)
    assert Credentials.status(:openai, server) == {:needs_onboarding, :revoked}
    assert_receive {:log_event, "credential_park_unconfirmed", "openai@lab1", detail}
    assert detail =~ "park_unconfirmed"
    refute_receive {:publish, _, _}

    assert :ok = Credentials.mark_terminal(:openai, evidence, server)
    assert_receive {:publish, [:captured_session], :terminal}
    assert Agent.get(attempts, & &1) == 2
  end

  test "terminal parking leaves Credentials responsive while the coordinator edge is pending",
       ctx do
    owner = self()

    {:ok, park_receiver} =
      Tightbeam.CredentialParkTestReceiver.start_link(fn :openai ->
        send(owner, {:park_edge_entered, self()})

        receive do
          :release_park -> :ok
        end
      end)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarders: %{openai: fn _ -> {:ok, %{bytes: "replacement", expires_at: nil}} end},
        park_edge: Tightbeam.CommandEdge.request_to(park_receiver)
      )

    evidence = fixture("codex-account-updated-logged-out-0.145.0.json")["params"]
    terminal = Task.async(fn -> Credentials.mark_terminal(:openai, evidence, server) end)
    assert_receive {:park_edge_entered, ^park_receiver}

    onboard = Task.async(fn -> Credentials.onboard(:openai, server) end)

    assert Credentials.status(:openai, server) == {:needs_onboarding, :revoked}
    assert Process.alive?(server)
    assert Task.yield(onboard, 20) == nil

    send(park_receiver, :release_park)
    assert Task.await(terminal, 60_000) == :ok
    assert Task.await(onboard, 60_000) == :ok
  end

  test "terminal capture remains immutable while the park mutates membership", ctx do
    owner = self()
    {:ok, membership} = Agent.start_link(fn -> [:before_one, :before_two] end)

    {:ok, park_receiver} =
      Tightbeam.CredentialParkTestReceiver.start_link(fn :openai ->
        Agent.update(membership, fn _ -> [:after] end)
        :ok
      end)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        capture_sessions: fn :openai -> Agent.get(membership, & &1) end,
        park_edge: Tightbeam.CommandEdge.request_to(park_receiver),
        publish_sessions: fn captured, transition ->
          send(owner, {:immutable_publish, captured, transition})
          :ok
        end
      )

    evidence = fixture("codex-account-updated-logged-out-0.145.0.json")["params"]
    assert :ok = Credentials.mark_terminal(:openai, evidence, server)
    assert_receive {:immutable_publish, [:before_one, :before_two], :terminal}
    assert Agent.get(membership, & &1) == [:after]
  end

  test "raising and exiting publishers do not change terminal or onboarding results", ctx do
    {:ok, park_receiver} =
      Tightbeam.CredentialParkTestReceiver.start_link(fn :openai -> :ok end)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarders: %{
          openai: fn _state -> {:ok, %{bytes: "replacement", expires_at: nil}} end
        },
        park_edge: Tightbeam.CommandEdge.request_to(park_receiver),
        capture_sessions: fn :openai -> [:session] end,
        publish_sessions: fn
          [:session], :terminal -> raise "publisher failed"
          [:session], :onboarded -> exit(:publisher_failed)
        end
      )

    evidence = fixture("codex-account-updated-logged-out-0.145.0.json")["params"]
    assert :ok = Credentials.mark_terminal(:openai, evidence, server)
    assert Credentials.status(:openai, server) == {:needs_onboarding, :revoked}
    assert :ok = Credentials.onboard(:openai, server)
    assert Credentials.status(:openai, server) == :onboarded
  end

  test "an established Claude subscription terminalizes a provider-confirmed auth failure", ctx do
    owner = self()

    park_receiver =
      start_supervised!(
        {Tightbeam.CredentialParkTestReceiver,
         fn :anthropic ->
           send(owner, :claude_credential_parked)
           :ok
         end}
      )

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        sh: fn _ -> {JSON.encode!(%{status: 401}), 0} end,
        park_edge: Tightbeam.CommandEdge.request_to(park_receiver)
      )

    home = Tightbeam.Homes.home_path(ctx.base, "lab1", :claude)
    metadata_path = Path.join([home, ".tightbeam", "credential.json"])
    File.mkdir_p!(Path.dirname(metadata_path))

    File.write!(
      metadata_path,
      JSON.encode!(%{
        "provider" => "anthropic",
        "kind" => "subscription",
        "onboarded" => true,
        "terminal" => false,
        "last_health" => "onboarded"
      })
    )

    File.write!(
      Tightbeam.Credentials.credential_path(ctx.base, "lab1", :anthropic),
      ~s({"claudeAiOauth":{"accessToken":"established-access","refreshToken":"fixture"}})
    )

    assert :ok =
             Credentials.mark_terminal(
               :anthropic,
               %{"authStatus" => %{"kind" => "none"}},
               server
             )

    assert_receive :claude_credential_parked
    assert Credentials.status(:anthropic, server) == {:needs_onboarding, :revoked}
  end

  test "Claude no-subscription is a stable unsupported status", ctx do
    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarders: %{anthropic: fn _ -> {:error, {:unsupported, :no_subscription}} end}
      )

    assert {:error, {:unsupported, :no_subscription}} =
             Credentials.onboard(:anthropic, server)

    assert Credentials.status(:anthropic, server) ==
             {:needs_onboarding, {:unsupported, :no_subscription}}
  end

  test "interactive phase keeps the old same-kind runtime serving until installed replacement",
       ctx do
    owner = self()
    {:ok, runtime} = Agent.start_link(fn -> {:serving, :subscription} end)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        gate: fn _ ->
          send(owner, :gate)
          :ok
        end,
        stop: fn :openai ->
          assert Agent.get(runtime, & &1) == {:serving, :subscription}

          assert File.read!(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])) ==
                   "device-code-result"

          assert credential_metadata(ctx.base, "codex", "lab1")["last_health"] ==
                   "present_but_unverified"

          Agent.update(runtime, fn _ -> {:stopped, :subscription} end)
          send(owner, {:finish_step, :stop})
          :ok
        end,
        start: fn :openai, :subscription ->
          assert Agent.get(runtime, & &1) == {:stopped, :subscription}

          assert File.read!(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])) ==
                   "device-code-result"

          Agent.update(runtime, fn _ -> {:serving, :subscription, :replacement} end)
          send(owner, {:finish_step, :start})
          :ok
        end,
        on_credential_present: fn :openai ->
          assert Agent.get(runtime, & &1) == {:serving, :subscription, :replacement}
          assert credential_metadata(ctx.base, "codex", "lab1")["onboarded"]
          send(owner, {:finish_step, :commit})
          :ok
        end,
        resume: fn _ ->
          send(owner, {:finish_step, :resume})
          :ok
        end
      )

    assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
    assert_receive :gate
    refute_receive {:finish_step, :stop}
    assert Agent.get(runtime, & &1) == {:serving, :subscription}
    assert {:messages, []} = Process.info(server, :messages)
    File.write!(Path.join(staging, "auth.json"), "device-code-result")
    refute_receive {:finish_step, :stop}

    assert :ok = Credentials.finish_onboard(:openai, :subscription, lease_id, server)

    steps =
      for _ <- 1..4 do
        assert_receive {:finish_step, step}
        step
      end

    assert steps == [:stop, :start, :commit, :resume]
    assert Agent.get(runtime, & &1) == {:serving, :subscription, :replacement}
    refute File.exists?(staging)

    assert File.read!(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])) ==
             "device-code-result"
  end

  test "failed and canceled interactive phases keep the prior runtime serving", ctx do
    owner = self()
    {:ok, prior_runtime} = Agent.start_link(fn -> :serving end)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        stop: fn provider ->
          Agent.update(prior_runtime, fn _ -> :parked end)
          send(owner, {:forbidden_stop, provider})
          :ok
        end,
        start: fn provider, _kind ->
          send(owner, {:forbidden_start, provider})
          :ok
        end
      )

    assert {:ok, failed_staging, failed_lease_id} =
             Credentials.begin_onboard(:openai, server)

    assert Agent.get(prior_runtime, & &1) == :serving
    refute_receive {:forbidden_stop, :openai}

    assert {:error, {:device_auth_failed, :enoent}} =
             Credentials.finish_onboard(
               :openai,
               :subscription,
               failed_lease_id,
               server
             )

    refute File.exists?(failed_staging)
    assert Agent.get(prior_runtime, & &1) == :serving
    refute_receive {:forbidden_stop, :openai}
    refute_receive {:forbidden_start, :openai}

    assert {:ok, canceled_staging, canceled_lease_id} =
             Credentials.begin_onboard(:anthropic, server)

    assert Agent.get(prior_runtime, & &1) == :serving
    refute_receive {:forbidden_stop, :anthropic}

    assert :ok = Credentials.cancel_onboard(:anthropic, canceled_lease_id, server)
    refute File.exists?(canceled_staging)
    assert Agent.get(prior_runtime, & &1) == :serving
    refute_receive {:forbidden_stop, :anthropic}
    refute_receive {:forbidden_start, :anthropic}
  end

  test "satellite onboarding installs entirely on that machine without credential transport",
       ctx do
    owner = self()

    sh = fn command ->
      send(owner, {:remote_credential_command, command})

      remote_command =
        command
        |> Enum.drop(6)
        |> Enum.join(" ")

      System.cmd("sh", ["-c", remote_command], stderr_to_stdout: true)
    end

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "worker",
        ssh: "worker",
        sh: sh
      )

    assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
    assert staging =~ "/staging/credential-onboarding/openai-"
    assert Credentials.status(:openai, server) == {:needs_onboarding, :in_progress}

    File.write!(Path.join(staging, "auth.json"), "satellite-only-secret")
    assert :ok = Credentials.finish_onboard(:openai, :subscription, lease_id, server)
    assert Credentials.status(:openai, server) == :onboarded

    store = Path.join([ctx.base, "homes", "worker", "codex", "auth.json"])
    home = Path.join([ctx.base, "homes", "worker", "codex", "auth.json"])
    assert File.read!(store) == "satellite-only-secret"
    assert File.lstat!(home).type == :regular

    commands = collect_remote_credential_commands([])
    refute Enum.any?(commands, &(Enum.join(&1, " ") =~ "satellite-only-secret"))
  end

  test "interactive Claude no-subscription cancellation persists unsupported health", ctx do
    owner = self()

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        publish_sessions: fn _captured, transition ->
          send(owner, {:forbidden_cancel_publish, transition})
        end
      )

    assert {:ok, staging, lease_id} = Credentials.begin_onboard(:anthropic, server)

    assert :ok =
             Credentials.cancel_onboard(
               :anthropic,
               lease_id,
               :unsupported_no_subscription,
               server
             )

    refute File.exists?(staging)

    assert Credentials.status(:anthropic, server) ==
             {:needs_onboarding, {:unsupported, :no_subscription}}

    refute_receive {:forbidden_cancel_publish, _}
  end

  test "a second begin supersedes the pending lease and its stale finish fails loudly", ctx do
    owner = self()

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        stop: fn provider ->
          send(owner, {:stop, provider})
          :ok
        end
      )

    assert {:ok, staging, stale_lease_id} = Credentials.begin_onboard(:openai, server)
    File.write!(Path.join(staging, "auth.json"), ~S({"token":"stale"}))
    refute_receive {:stop, :openai}

    assert {:ok, fresh, current_lease_id} = Credentials.begin_onboard(:openai, server)
    assert fresh != staging
    assert current_lease_id != stale_lease_id
    refute_receive {:stop, :openai}
    refute File.exists?(staging)
    File.write!(Path.join(fresh, "auth.json"), ~S({"token":"successor"}))

    assert {:error, :onboarding_lease_superseded} =
             Credentials.finish_onboard(:openai, :subscription, stale_lease_id, server)

    refute File.exists?(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"]))
    assert File.exists?(fresh)
  end

  test "a stale cancel does not cancel the successor's lease", ctx do
    {:ok, server} =
      start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

    assert {:ok, _abandoned, stale_lease_id} = Credentials.begin_onboard(:anthropic, server)
    assert {:ok, fresh, current_lease_id} = Credentials.begin_onboard(:anthropic, server)

    assert {:error, :onboarding_lease_superseded} =
             Credentials.cancel_onboard(:anthropic, stale_lease_id, server)

    assert File.exists?(fresh)
    assert Credentials.status(:anthropic, server) == {:needs_onboarding, :in_progress}
    assert :ok = Credentials.cancel_onboard(:anthropic, current_lease_id, server)
    refute File.exists?(fresh)
  end

  test "an operator whose CLI died can immediately begin again", ctx do
    {:ok, server} =
      start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

    assert {:ok, abandoned, _abandoned_id} = Credentials.begin_onboard(:anthropic, server)
    assert {:ok, fresh, _fresh_id} = Credentials.begin_onboard(:anthropic, server)
    assert fresh != abandoned
    refute File.exists?(abandoned)
  end

  test "an abandoned onboarding lease expires server-side at a read seam", ctx do
    owner = self()

    # A counter, not a sleep: the lease is compared at read seams against `now`,
    # so the test moves time instead of spending it (the module's stated posture).
    clock = :counters.new(1, [])
    :counters.put(clock, 1, 1_000)

    {:ok, server} =
      start_credentials(
        name: nil,
        base_dir: ctx.base,
        machine: "lab1",
        onboarding_lease_ms: 60_000,
        now: fn -> :counters.get(clock, 1) end,
        log_event: fn kind, subject, detail ->
          send(owner, {:event, kind, subject, detail})
        end
      )

    assert {:ok, staging, _lease_id} = Credentials.begin_onboard(:openai, server)
    assert Credentials.status(:openai, server) == {:needs_onboarding, :in_progress}

    # The CLI dies here — it never calls finish, and never calls cancel. Cancel is
    # client-driven, so nothing on this side has been told the ceremony is over.
    # Before the server-side lease this wedged as :in_progress until a gateway restart.
    :counters.add(clock, 1, 61)

    # A read seam (status) sweeps the expired lease: the provider heals into exactly
    # the condition an explicit cancel would have left — staging gone, pending cleared —
    # and the expiry is logged as its own lifecycle event carrying `lease_expired`.
    assert Credentials.status(:openai, server) == {:needs_onboarding, :missing}
    assert_received {:event, "credential_lease_expired", "openai@lab1", nil}
    refute File.exists?(staging)

    # And the next begin succeeds on fresh staging without a restart.
    assert {:ok, fresh, _fresh_id} = Credentials.begin_onboard(:openai, server)
    assert fresh != staging
  end

  describe "finish_onboard commit and rollback" do
    test "a stop refusal keeps the installed candidate unverified and never starts", ctx do
      owner = self()

      {:ok, server} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "lab1",
          stop: fn :openai ->
            assert File.read!(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])) ==
                     ~S({"token":"candidate"})

            refute credential_metadata(ctx.base, "codex", "lab1")["onboarded"]

            assert credential_metadata(ctx.base, "codex", "lab1")["last_health"] ==
                     "present_but_unverified"

            send(owner, :stop_refused)
            {:error, :runtime_stop_refused}
          end,
          start: fn _, _ -> send(owner, :forbidden_start) end,
          on_credential_present: fn _ -> send(owner, :forbidden_credential_present) end,
          resume: fn _ -> send(owner, :forbidden_resume) end,
          publish_sessions: fn _, _ -> send(owner, :forbidden_publish) end
        )

      assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
      refute_receive :stop_refused
      File.write!(Path.join(staging, "auth.json"), ~S({"token":"candidate"}))

      assert {:error, {:credential_cleanup_failed, :runtime_stop_refused}} =
               Credentials.finish_onboard(:openai, :subscription, lease_id, server)

      assert_receive :stop_refused

      assert File.read!(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])) ==
               ~S({"token":"candidate"})

      assert {:needs_onboarding, {:present_but_unverified, cause}} =
               Credentials.status(:openai, server)

      assert cause["finish"] =~ "runtime_stop_refused"
      assert cause["phase"] == "cleanup"
      assert cause["recovery"] =~ "retry onboarding"
      refute credential_metadata(ctx.base, "codex")["terminal"]
      refute credential_metadata(ctx.base, "codex", "lab1")["onboarded"]
      refute File.exists?(staging)
      refute_receive :forbidden_start
      refute_receive :forbidden_credential_present
      refute_receive :forbidden_resume
      refute_receive :forbidden_publish
    end

    test "success calls the credential-present callback once after durable state", ctx do
      owner = self()

      {:ok, server} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "lab1",
          start: fn :openai, :subscription ->
            send(owner, {:finish_step, :start})
            :ok
          end,
          on_credential_present: fn :openai ->
            assert File.read!(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])) ==
                     ~S({"token":"candidate"})

            assert credential_metadata(ctx.base, "codex", "lab1")["onboarded"] == true
            send(owner, {:finish_step, :credential_present})
            :ok
          end,
          capture_sessions: fn :openai ->
            send(owner, {:finish_step, :capture})
            [:session]
          end,
          resume: fn :openai ->
            send(owner, {:finish_step, :resume})
            :ok
          end,
          publish_sessions: fn [:session], :onboarded ->
            send(owner, {:finish_step, :publish})
            :ok
          end
        )

      assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(staging, "auth.json"), ~S({"token":"candidate"}))

      assert :ok = Credentials.finish_onboard(:openai, :subscription, lease_id, server)

      steps =
        for _ <- 1..5 do
          assert_receive {:finish_step, step}
          step
        end

      assert steps == [:start, :credential_present, :capture, :resume, :publish]
      refute_receive {:finish_step, :credential_present}
      refute File.exists?(staging)
    end

    test "a start failure KEEPS the new credential and refuses visibly", ctx do
      owner = self()

      {:ok, server} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "lab1",
          start: fn :openai, :subscription -> {:error, :runtime_start_failed} end,
          on_credential_present: fn _ -> send(owner, :forbidden_credential_present) end,
          resume: fn _ -> send(owner, :forbidden_resume) end,
          publish_sessions: fn _, _ -> send(owner, :forbidden_publish) end
        )

      assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(staging, "auth.json"), ~S({"token":"candidate"}))

      assert {:error, :runtime_start_failed} =
               Credentials.finish_onboard(:openai, :subscription, lease_id, server)

      # The operator's credential stays where they put it: the substrate holds no
      # opinion about a vendor login, and reverting one silently resumes spend on
      # an account the operator believes is disconnected (the operator, 2026-08-14).
      assert File.read!(Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])) ==
               ~S({"token":"candidate"})

      # ...and the org reads FAILED, matching what the operator just watched fail.
      assert {:needs_onboarding, {:present_but_unverified, cause}} =
               Credentials.status(:openai, server)

      assert cause["finish"] =~ "runtime_start_failed"

      refute File.exists?(staging)
      refute_receive :forbidden_credential_present
      refute_receive :forbidden_resume
      refute_receive :forbidden_publish
    end

    test "the refusal survives a restart — a failed login never looks healthy again",
         ctx do
      {:ok, server} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "lab1",
          start: fn :openai, :subscription -> {:error, :runtime_start_failed} end
        )

      assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(staging, "auth.json"), ~S({"token":"candidate"}))

      assert {:error, :runtime_start_failed} =
               Credentials.finish_onboard(:openai, :subscription, lease_id, server)

      # A fresh server reads only durable state: the marker, not the memory.
      {:ok, restarted} =
        start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

      assert {:needs_onboarding, {:present_but_unverified, cause}} =
               Credentials.status(:openai, restarted)

      assert cause["finish"] =~ "runtime_start_failed"
    end

    test "raised, exited, and thrown start failures refuse without leaking secrets",
         ctx do
      owner = self()

      failures = [
        {"raise", fn -> raise "runtime-start-crash" end,
         {:error, {:credential_start_failed, {:exception, RuntimeError, "runtime-start-crash"}}},
         "exception"},
        # The refusal is persisted, so a secret in the message is redacted.
        {"raise-secret",
         fn -> raise ArgumentError, "start saw sk-fixture-SENTINEL-0123456789abcdef" end,
         {:error,
          {:credential_start_failed, {:exception, ArgumentError, "start saw [REDACTED:token]"}}},
         "exception"},
        {"exit", fn -> exit(:runtime_start_exit) end,
         {:error, {:credential_start_failed, {:exit, :runtime_start_exit}}}, "exit"},
        {"throw-secret", fn -> throw("start saw sk-fixture-SENTINEL-0123456789abcdef") end,
         {:error, {:credential_start_failed, {:throw, "start saw [REDACTED:token]"}}}, "throw"}
      ]

      Enum.each(failures, fn {label, fail_start, expected, diagnostic_kind} ->
        base = Path.join(ctx.base, label)

        {:ok, server} =
          start_credentials(
            name: nil,
            base_dir: base,
            machine: "lab1",
            start: fn :openai, :subscription -> fail_start.() end,
            on_credential_present: fn _ -> send(owner, :forbidden_credential_present) end,
            resume: fn _ -> send(owner, :forbidden_resume) end,
            publish_sessions: fn _, _ -> send(owner, :forbidden_publish) end
          )

        assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
        File.write!(Path.join(staging, "auth.json"), ~S({"token":"candidate"}))

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            result = Credentials.finish_onboard(:openai, :subscription, lease_id, server)
            assert {:error, _diagnosed_failure} = result
            assert ErrorDiagnostic.classified(result) == expected

            assert %{"kind" => ^diagnostic_kind, "operation" => "credential_start"} =
                     ErrorDiagnostic.of(result)

            refute inspect(ErrorDiagnostic.of(result)) =~ "SENTINEL"
          end)

        refute log =~ "SENTINEL"

        if diagnostic_kind == "exception" do
          assert log =~ "credential start raised"
          assert log =~ "stacktrace"
        else
          assert log =~ "credential start caught"
          assert log =~ "stacktrace"
        end

        assert Process.alive?(server)

        # Crashing and exiting starts refuse like any other start failure: the
        # operator's credential stays, the org reads failed.
        assert File.read!(Path.join([base, "homes", "lab1", "codex", "auth.json"])) ==
                 ~S({"token":"candidate"})

        refute File.exists?(staging)

        assert {:needs_onboarding, {:present_but_unverified, cause}} =
                 Credentials.status(:openai, server)

        assert cause["finish"] =~ "credential_start_failed"
        refute cause["finish"] =~ "SENTINEL"

        durable_cause = credential_metadata(base, "codex")["present_but_unverified"]
        assert durable_cause == cause
        refute JSON.encode!(durable_cause) =~ "SENTINEL"
      end)

      refute_receive :forbidden_credential_present
      refute_receive :forbidden_resume
      refute_receive :forbidden_publish
    end

    # THE INCIDENT TEST (2026-08-14). The prior contract restored the previous
    # credential when activation failed, which meant an operator who watched a
    # login fail — and may have chosen to stay logged out, "I was running out of
    # tokens anyway" — silently kept spending on the account they believed was
    # disconnected. It also deadlocked recovery: activation cannot succeed while
    # the adapter circuit is latched, and the latch is guaranteed exactly when
    # the old credential has stopped working. A swap fails when you need it.
    test "a start failure DISPLACES the prior credential — no silent revival of old spend",
         ctx do
      owner = self()
      credential = Path.join([ctx.base, "homes", "lab1", "codex", "auth.json"])
      metadata = Path.join([ctx.base, "homes", "lab1", "codex", ".tightbeam", "credential.json"])
      prior_credential = ~S({"token":"prior","spacing":true}) <> "\n"
      prior_metadata = ~S( { "provider": "openai", "onboarded": true, "kind": "api_key" } )
      File.mkdir_p!(Path.dirname(metadata))
      File.write!(credential, prior_credential)
      File.write!(metadata, prior_metadata)

      {:ok, server} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "lab1",
          start: fn :openai, :subscription -> {:error, :runtime_start_failed} end,
          on_credential_present: fn _ -> send(owner, :forbidden_credential_present) end
        )

      assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(staging, "auth.json"), ~S({"token":"candidate"}))

      assert {:error, :runtime_start_failed} =
               Credentials.finish_onboard(:openai, :subscription, lease_id, server)

      # The prior credential is GONE — it cannot be revived to spend behind the
      # operator's back.
      assert File.read!(credential) == ~S({"token":"candidate"})
      refute File.read!(credential) == prior_credential

      # The prior metadata claimed `onboarded: true`. Leaving that would report a
      # healthy org describing a credential the operator thinks they replaced.
      refute File.read!(metadata) == prior_metadata

      assert {:needs_onboarding, {:present_but_unverified, cause}} =
               Credentials.status(:openai, server)

      assert cause["finish"] =~ "runtime_start_failed"

      refute File.exists?(staging)
      refute_receive :forbidden_credential_present
    end

    test "a satellite metadata failure refuses without transporting credential bytes", ctx do
      owner = self()

      # Seed a PRIOR onboarded credential, so the stale-health scenario Sol
      # named has something stale to leave behind if the ordering regresses.
      prior_credential = "prior-satellite-secret"
      credential_path = Path.join([ctx.base, "homes", "worker", "codex", "auth.json"])

      metadata_path =
        Path.join([ctx.base, "homes", "worker", "codex", ".tightbeam", "credential.json"])

      File.mkdir_p!(Path.dirname(metadata_path))
      File.write!(credential_path, prior_credential)
      File.write!(metadata_path, ~S({"provider":"openai","onboarded":true,"kind":"subscription"}))

      sh = fn command ->
        send(owner, {:remote_finish_command, command})
        text = Enum.join(command, " ")

        if text =~ "last_health" and text =~ "onboarded" do
          {"metadata refused", 1}
        else
          run_remote_command(command)
        end
      end

      {:ok, server} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "worker",
          ssh: "worker",
          sh: sh,
          on_credential_present: fn _ -> send(owner, :forbidden_credential_present) end
        )

      assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(staging, "auth.json"), "satellite-candidate-secret")

      # The marker commits BEFORE the credential is installed, so an unwritable
      # metadata path refuses with the store still untouched.
      assert {:error, {:credential_metadata_write_failed, message}} =
               Credentials.finish_onboard(:openai, :subscription, lease_id, server)

      assert inspect(message) =~ "metadata refused"
      refute File.exists?(staging)
      refute_receive :forbidden_credential_present

      # Nothing was installed, so the prior state stays coherent: the prior
      # credential and its prior metadata still describe each other. The stale
      # `onboarded: true` can never come to describe a candidate that was never
      # activated (Sol xhigh blocking 1).
      assert File.read!(Path.join([ctx.base, "homes", "worker", "codex", "auth.json"])) ==
               prior_credential

      # And a restarted gateway reads the same thing from disk, not from memory.
      {:ok, restarted} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "worker",
          ssh: "worker",
          sh: &run_remote_command/1
        )

      assert File.read!(Path.join([ctx.base, "homes", "worker", "codex", "auth.json"])) ==
               prior_credential

      # `:onboarded` is the CORRECT reading here, and the point of the ordering:
      # the refusal happened before anything was installed, so the prior
      # credential and its prior metadata still describe each other. A failed
      # onboarding is a clean no-op — nothing was silently restored, because
      # nothing was ever removed. The stale-health defect would show up as this
      # metadata describing a DIFFERENT credential; assert it does not.
      assert Credentials.status(:openai, restarted) == :onboarded

      # The property this test exists for, unchanged: credential bytes never
      # cross the ssh edge as command text.
      commands = collect_remote_finish_commands([])
      refute Enum.any?(commands, &(Enum.join(&1, " ") =~ "satellite-candidate-secret"))
    end

    test "a satellite start failure persists a present-but-unverified cause and keeps the candidate",
         ctx do
      owner = self()

      {:ok, server} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "worker",
          ssh: "worker",
          sh: &run_remote_command/1,
          start: fn :openai, :subscription -> {:error, :runtime_start_failed} end,
          on_credential_present: fn _ -> send(owner, :forbidden_credential_present) end,
          resume: fn _ -> send(owner, :forbidden_resume) end,
          publish_sessions: fn _, _ -> send(owner, :forbidden_publish) end
        )

      assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(staging, "auth.json"), "candidate-remains-present")

      assert {:error, :runtime_start_failed} =
               Credentials.finish_onboard(:openai, :subscription, lease_id, server)

      assert File.read!(Path.join([ctx.base, "homes", "worker", "codex", "auth.json"])) ==
               "candidate-remains-present"

      metadata = credential_metadata(ctx.base, "codex", "worker")
      assert metadata["onboarded"] == false
      assert metadata["last_health"] == "present_but_unverified"
      assert metadata["present_but_unverified"]["finish"] =~ "runtime_start_failed"

      assert {:needs_onboarding, {:present_but_unverified, cause}} =
               Credentials.status(:openai, server)

      assert cause == metadata["present_but_unverified"]
      refute File.exists?(staging)
      refute_receive :forbidden_credential_present
      refute_receive :forbidden_resume
      refute_receive :forbidden_publish
    end

    # The FAILURE marker write can itself fail. Status must still fail closed —
    # falling back to the durable pre-activation marker ("has not committed")
    # that `prepare_staged_activation` wrote before the start was attempted.
    test "a failure-marker write failure still makes status fail closed", ctx do
      owner = self()
      credential = Path.join([ctx.base, "homes", "worker", "codex", "auth.json"])

      metadata =
        Path.join([ctx.base, "homes", "worker", "codex", ".tightbeam", "credential.json"])

      File.mkdir_p!(Path.dirname(metadata))
      File.write!(credential, ~S({"token":"prior"}))
      File.write!(metadata, ~S({"provider":"openai","onboarded":true,"kind":"api_key"}))

      sh = fn command ->
        text = Enum.join(command, " ")

        if text =~ "present_but_unverified" and text =~ "runtime_start_failed" do
          {"marker refused", 1}
        else
          run_remote_command(command)
        end
      end

      {:ok, server} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "worker",
          ssh: "worker",
          sh: sh,
          start: fn :openai, :subscription -> {:error, :runtime_start_failed} end,
          on_credential_present: fn _ -> send(owner, :forbidden_credential_present) end,
          resume: fn _ -> send(owner, :forbidden_resume) end,
          publish_sessions: fn _, _ -> send(owner, :forbidden_publish) end
        )

      assert {:ok, staging, lease_id} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(staging, "auth.json"), ~S({"token":"candidate"}))

      assert {:error,
              {:onboarding_failed_and_marker_failed,
               %{
                 finish: {:error, :runtime_start_failed},
                 marker: {:credential_metadata_write_failed, message}
               }}} = Credentials.finish_onboard(:openai, :subscription, lease_id, server)

      assert message =~ "marker refused"
      assert File.read!(credential) == ~S({"token":"candidate"})

      durable_marker = JSON.decode!(File.read!(metadata))
      assert durable_marker["onboarded"] == false
      assert durable_marker["present_but_unverified"]["finish"] =~ "has not committed"

      assert {:needs_onboarding, {:present_but_unverified, cause}} =
               Credentials.status(:openai, server)

      assert cause["finish"] =~ "runtime_start_failed"
      assert Process.alive?(server)
      refute File.exists?(staging)

      GenServer.stop(server)

      {:ok, restarted} =
        start_credentials(
          name: nil,
          base_dir: ctx.base,
          machine: "worker",
          ssh: "worker",
          sh: sh
        )

      # DURABILITY, read from disk by a process that never saw the failure: the
      # detailed cause was refused, so what survives is the pre-activation
      # marker's generic text. Less specific than the vendor's own words, and
      # still fails closed — which is the property that matters.
      assert {:needs_onboarding, {:present_but_unverified, restarted_cause}} =
               Credentials.status(:openai, restarted)

      assert restarted_cause == durable_marker["present_but_unverified"]
      assert restarted_cause["finish"] =~ "credential activation has not committed"
      refute_receive :forbidden_credential_present
      refute_receive :forbidden_resume
      refute_receive :forbidden_publish
    end
  end

  test "machine contexts never share credential bytes", ctx do
    other = ctx.base <> "-other"
    on_exit(fn -> File.rm_rf!(other) end)

    {:ok, one} = server(ctx.base, "one", "machine-one")
    {:ok, two} = server(other, "two", "machine-two")
    assert :ok = Credentials.onboard(:openai, one)
    assert :ok = Credentials.onboard(:openai, two)

    assert File.read!(Path.join([ctx.base, "homes", "one", "codex", "auth.json"])) ==
             "machine-one"

    assert File.read!(Path.join([other, "homes", "two", "codex", "auth.json"])) == "machine-two"
  end

  defp server(base, name, bytes) do
    start_credentials(
      name: nil,
      base_dir: base,
      machine: name,
      onboarders: %{openai: fn _ -> {:ok, %{bytes: bytes, expires_at: nil}} end}
    )
  end

  describe "credential kind" do
    test "an API key banks with its kind recorded and no expiry", ctx do
      machine = Tightbeam.Placement.local_host_name()
      {:ok, server} = start_credentials(name: nil, base_dir: ctx.base, machine: machine)

      {:ok, staging, lease_id} = Credentials.begin_onboard(:anthropic, server)
      File.write!(Path.join(staging, ".credentials.json"), "sk-ant-api03-staged")
      assert :ok = Credentials.finish_onboard(:anthropic, :api_key, lease_id, server)

      metadata = credential_metadata(ctx.base, "claude", machine)

      assert metadata["kind"] == "api_key"
      assert metadata["onboarded"] == true

      # API keys are static: no rotation, no refresh. A synthetic expiry would
      # eventually have `credential_status` demand a re-onboard for a credential
      # that still works.
      assert metadata["expires_at"] == nil
      assert metadata["subscription_status"] == nil

      assert Credentials.status(:anthropic, server) == :onboarded
      assert Credentials.kind(:anthropic, server) == :api_key
      assert Credentials.kind_at(ctx.base, :anthropic) == :api_key
      assert Credentials.kind_at(ctx.base, machine, :anthropic) == :api_key
    end

    test "a subscription banks with its kind and no inferred expiry", ctx do
      {:ok, server} = start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

      {:ok, staging, lease_id} = Credentials.begin_onboard(:anthropic, server)

      File.write!(
        Path.join(staging, ".credentials.json"),
        ~s({"claudeAiOauth":{"accessToken":"sk-ant-oat01-staged"}})
      )

      assert :ok = Credentials.finish_onboard(:anthropic, :subscription, lease_id, server)

      metadata = credential_metadata(ctx.base, "claude")

      assert metadata["kind"] == "subscription"
      refute Map.has_key?(metadata, "expires_at")
      assert metadata["subscription_status"] == "supported"
      assert Credentials.kind(:anthropic, server) == :subscription
    end

    test "no credential is its own state, not a kind", ctx do
      {:ok, server} = start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

      assert Credentials.kind(:anthropic, server) == :none
      assert Credentials.kind(:openai, server) == :none
      assert Credentials.kind_at(ctx.base, :openai) == :none
    end

    test "one host holds a different kind per provider", ctx do
      {:ok, server} = start_credentials(name: nil, base_dir: ctx.base, machine: "lab1")

      {:ok, claude_staging, claude_lease_id} = Credentials.begin_onboard(:anthropic, server)
      File.write!(Path.join(claude_staging, ".credentials.json"), "sk-ant-api03-staged")
      :ok = Credentials.finish_onboard(:anthropic, :api_key, claude_lease_id, server)

      {:ok, codex_staging, codex_lease_id} = Credentials.begin_onboard(:openai, server)
      File.write!(Path.join(codex_staging, "auth.json"), ~s({"tokens":{"access_token":"t"}}))
      :ok = Credentials.finish_onboard(:openai, :subscription, codex_lease_id, server)

      assert Credentials.kind(:anthropic, server) == :api_key
      assert Credentials.kind(:openai, server) == :subscription
    end
  end

  # Cursor is api-key-only and env-injected: its key never lands in a harness
  # home, so the credential-park store IS the whole at-rest surface, and the
  # min-safe-store rec requires it owner-only (0700 dir, 0600 file).
  describe "cursor provider" do
    test "banks the api key owner-only, kind recorded, no key in metadata", ctx do
      machine = Tightbeam.Placement.local_host_name()
      {:ok, server} = Credentials.start_link(name: nil, base_dir: ctx.base, machine: machine)

      {:ok, staging, lease_id} = Credentials.begin_onboard(:cursor, server)
      # The ceremony stages the bare key under this exact name; a drift here is a
      # silent onboarding failure, which the Rust-side contract test also guards.
      File.write!(Path.join(staging, "api-key"), "cur-secret-key\n")
      assert :ok = Credentials.finish_onboard(:cursor, :api_key, lease_id, server)

      dir = Path.join([ctx.base, "auth", "cursor"])
      store = Path.join(dir, "api-key")

      assert String.trim(File.read!(store)) == "cur-secret-key"
      assert File.stat!(store).mode |> Bitwise.band(0o777) == 0o600
      # The bank DIRECTORY is 0700, not mkdir's 0755 — the finding this closes.
      assert File.stat!(dir).mode |> Bitwise.band(0o777) == 0o700

      metadata = credential_metadata(ctx.base, "cursor", machine)
      assert metadata["kind"] == "api_key"
      assert metadata["onboarded"] == true
      # An API key is static: no synthetic expiry that would demand re-onboard.
      assert metadata["expires_at"] == nil
      # The secret is banked in the store, never copied into the metadata record.
      refute metadata |> JSON.encode!() |> String.contains?("cur-secret-key")

      # kind_at reads the recorded metadata, so it reports the banked kind now.
      assert Credentials.kind_at(ctx.base, :cursor) == :api_key
      # kind/2 additionally cross-checks that the registered Cursor harness can
      # consume the banked key. The registry row now lands alongside this provider.
      assert Credentials.kind(:cursor, server) == :api_key
    end

    test "seeds canonical preferences before the planned restart restores a writable runtime copy",
         ctx do
      home = Path.join([ctx.base, "homes", "lab1", "cursor"])
      File.mkdir_p!(home)
      File.chmod!(home, 0o2770)
      owner = self()

      {:ok, server} =
        Credentials.start_link(
          name: nil,
          base_dir: ctx.base,
          machine: "lab1",
          stop: fn :cursor ->
            send(owner, :stopped)
            :ok
          end,
          start: fn :cursor, :api_key ->
            canonical = Path.join([ctx.base, "auth", "cursor", "cli-config.json"])
            projected = Path.join(home, "cli-config.json")

            assert File.read!(canonical) == Tightbeam.Harness.Cursor.initial_cli_config()
            assert File.read!(projected) == File.read!(canonical)
            assert Bitwise.band(File.stat!(projected).mode, 0o777) == 0o640

            # The fresh process owns this runtime replacement. The canonical
            # non-secret baseline stays private and is never harvested back.
            File.rm!(projected)
            File.write!(projected, ~s({"version":1,"runtime":true}))
            File.chmod!(projected, 0o660)
            send(owner, :started)
            :ok
          end,
          on_credential_present: fn :cursor -> :ok end,
          resume: fn :cursor -> :ok end
        )

      {:ok, staging, lease_id} = Credentials.begin_onboard(:cursor, server)
      File.write!(Path.join(staging, "api-key"), "cur-secret-key\n")
      assert :ok = Credentials.finish_onboard(:cursor, :api_key, lease_id, server)
      assert_receive :stopped
      assert_receive :started

      canonical = Path.join([ctx.base, "auth", "cursor", "cli-config.json"])
      projected = Path.join(home, "cli-config.json")
      assert File.read!(canonical) == ~s({"version":1})
      assert Bitwise.band(File.stat!(canonical).mode, 0o777) == 0o600
      assert File.read!(projected) == ~s({"version":1,"runtime":true})
      assert Bitwise.band(File.stat!(projected).mode, 0o777) == 0o660
      refute File.read!(canonical) =~ "cur-secret-key"
      refute File.read!(projected) =~ "cur-secret-key"
    end

    test "re-onboarding preserves existing canonical Cursor preferences", ctx do
      dir = Path.join([ctx.base, "auth", "cursor"])
      File.mkdir_p!(dir)
      canonical = Path.join(dir, "cli-config.json")
      File.write!(canonical, ~s({"version":1,"editor":{"vimMode":true}}))

      {:ok, server} = Credentials.start_link(name: nil, base_dir: ctx.base, machine: "lab1")
      {:ok, staging, lease_id} = Credentials.begin_onboard(:cursor, server)
      File.write!(Path.join(staging, "api-key"), "cur-secret-key\n")
      assert :ok = Credentials.finish_onboard(:cursor, :api_key, lease_id, server)

      assert File.read!(canonical) == ~s({"version":1,"editor":{"vimMode":true}})
    end

    test "refuses a blank cursor key and banks nothing", ctx do
      {:ok, server} = Credentials.start_link(name: nil, base_dir: ctx.base, machine: "lab1")

      {:ok, staging, lease_id} = Credentials.begin_onboard(:cursor, server)
      File.write!(Path.join(staging, "api-key"), "   \n")

      assert {:error, _reason} = Credentials.finish_onboard(:cursor, :api_key, lease_id, server)
      refute File.exists?(Path.join([ctx.base, "auth", "cursor", "api-key"]))
    end
  end

  # A HOLLOW CREDENTIAL IS DIRT, AND DIRT IS REPORTED, NOT BANKED.
  #
  # The incident these pin: a re-onboard left `accessToken: ""`, `refreshToken: ""`,
  # `expiresAt: 0` in BOTH tightbeam stores while the vendor's own credential was fine,
  # and every session afterwards read "expired", tried to refresh, and died
  # `authentication_failed`. Two coder sessions were killed by it before it was traced.
  #
  # The writer is never the ceremony. Claude Code owns the `.credentials.json` inside its
  # exact harness home and rotates it in place. Tightbeam validates onboarding input before
  # installing it there, and no later projection copies credential bytes between homes.
  # THE ARTIFACT, NOT AN IDEALISED VERSION OF IT.
  #
  # The seven-key shape follows the vendor's own writer. An earlier four-key
  # subset missed metadata that the guard must handle, so the test keeps the
  # complete shape while using cleared or synthetic values.
  #
  # PROVENANCE, stated exactly. File-verified from the incident: `accessToken` empty,
  # `refreshToken` empty, `expiresAt` 0. Captured from the vendor's live key set: the
  # remaining four keys and their types. The zeroed/emptied VALUES for those four are the
  # inference — a cleared record keeps its keys — and they are deliberately the part under
  # test, because the guard must not depend on which of them happen to be present.
  @hollow_vendor_record ~s({"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0,"refreshTokenExpiresAt":0,"scopes":[],"subscriptionType":"","rateLimitTier":""}})

  # The same seven keys, populated — so a test that expects harvesting to SUCCEED is not
  # quietly passing because it used a different shape from the one that must fail.
  @healthy_vendor_record ~s({"claudeAiOauth":{"accessToken":"sk-ant-oat01-fresh","refreshToken":"sk-ant-ort01-fresh","expiresAt":4102444800000,"refreshTokenExpiresAt":4102444800000,"scopes":["user:inference","user:sessions:claude_code"],"subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}})

  # Harvesting is retired. Admission validates bytes; projection never imports them.
  describe "banking refuses a hollow credential" do
    test "a hollow vendor record is refused, named, and cannot replace the home credential",
         ctx do
      assert_hollow_admission(ctx.base, @hollow_vendor_record, "accessToken")
    end

    test "a hollow home cannot poison a healthy home on another machine", ctx do
      for {machine, bytes} <- [{"aaa", @hollow_vendor_record}, {"zzz", @healthy_vendor_record}] do
        home = Tightbeam.Homes.home_path(ctx.base, machine, :claude)
        File.mkdir_p!(home)
        File.write!(Path.join(home, ".credentials.json"), bytes)

        assert %{home_path: ^home} =
                 Tightbeam.Homes.project(ctx.base, %{
                   harness: :claude,
                   machine: machine,
                   rails: nil
                 })

        assert File.read!(Path.join(home, ".credentials.json")) == bytes
      end

      assert {:error, {:hollow_credential, %{found: found}}} =
               Credentials.refuse_hollow(:anthropic, @hollow_vendor_record, "aaa")

      assert found =~ "accessToken"
      assert :ok = Credentials.refuse_hollow(:anthropic, @healthy_vendor_record, "zzz")
      refute File.exists?(Path.join(ctx.base, "auth"))
    end

    test "admission refuses hollow bytes rather than overwriting standing credentials", ctx do
      assert_hollow_admission(ctx.base, @hollow_vendor_record, "accessToken")
    end

    test "an empty credential file is refused too", ctx do
      assert_hollow_admission(ctx.base, "", "empty")
    end

    test "a bare api key is admitted without inventing an OAuth record", ctx do
      assert_valid_admission(ctx.base, :api_key, "sk-ant-api03-synthetic")
    end

    test "a healthy vendor record is admitted and remains authoritative during projection", ctx do
      assert_valid_admission(ctx.base, :subscription, @healthy_vendor_record)
    end

    @tag :tmp_dir
    test "a hollow home does not stop the gateway from composing its boot children", %{
      tmp_dir: tmp
    } do
      Tightbeam.GuardRuntimeFixture.run!(
        tmp,
        "guard_hollow_home_runtime.exs",
        "guarded-hollow-home-composition: ok"
      )
    end

    test "the onboarding ceremony refuses to bank a hollow credential", ctx do
      assert_hollow_admission(ctx.base, @hollow_vendor_record, "accessToken")
    end

    test "reconciling a home never copies its hollow credential over a legacy store", ctx do
      legacy = Path.join([ctx.base, "auth", "claude", ".credentials.json"])
      home = Tightbeam.Homes.home_path(ctx.base, "lab1", :claude)
      File.mkdir_p!(Path.dirname(legacy))
      File.mkdir_p!(home)
      File.write!(legacy, @healthy_vendor_record)
      entry = Path.join(home, ".credentials.json")
      File.write!(entry, @hollow_vendor_record)

      assert %{home_path: ^home} =
               Tightbeam.Homes.project(ctx.base, %{harness: :claude, machine: "lab1", rails: nil})

      assert File.read!(legacy) == @healthy_vendor_record
      assert File.read!(entry) == @hollow_vendor_record
      assert File.lstat!(entry).type == :regular

      assert_raise RuntimeError, ~r/accessToken/, fn ->
        Credentials.refuse_hollow!(:anthropic, File.read!(entry), entry)
      end
    end

    test "a claudeAiOauth key that is not an OAuth record is hollow", ctx do
      for {bytes, index} <-
            Enum.with_index([
              ~s({"claudeAiOauth":null}),
              ~s({"claudeAiOauth":""}),
              ~s({"claudeAiOauth":[]}),
              ~s({"claudeAiOauth":"sk-ant-oat01-looks-like-a-token"})
            ]) do
        assert_hollow_admission(
          Path.join(ctx.base, Integer.to_string(index)),
          bytes,
          "not an OAuth record"
        )
      end
    end
  end

  defp assert_hollow_admission(base, bytes, expected) do
    home = Tightbeam.Homes.home_path(base, "lab1", :claude)
    File.mkdir_p!(home)
    entry = Path.join(home, ".credentials.json")
    File.write!(entry, @healthy_vendor_record)
    server = start_supervised_credentials(name: nil, base_dir: base, machine: "lab1")
    assert {:ok, staging, lease_id} = Credentials.begin_onboard(:anthropic, server)
    File.write!(Path.join(staging, ".credentials.json"), bytes)

    assert {:error, {:hollow_credential, %{found: found, source: source, sentence: sentence}}} =
             Credentials.finish_onboard(:anthropic, :subscription, lease_id, server)

    assert found =~ expected
    assert source == "the onboarding ceremony"
    assert sentence =~ found
    assert Process.alive?(server)
    assert File.read!(entry) == @healthy_vendor_record
    assert File.lstat!(entry).type == :regular
    refute File.exists?(Path.join(base, "auth"))
    refute_receive {:synthetic_credential_warm, _}
  end

  defp start_supervised_credentials(opts) do
    start_supervised!(
      {Credentials, Keyword.put(opts, :sh, credential_runner(opts))},
      id: {:credentials, System.unique_integer([:positive])},
      restart: :temporary
    )
  end

  defp assert_valid_admission(base, kind, bytes) do
    {:ok, server} = start_credentials(name: nil, base_dir: base, machine: "lab1")
    on_exit(fn -> if Process.alive?(server), do: GenServer.stop(server) end)
    assert {:ok, staging, lease_id} = Credentials.begin_onboard(:anthropic, server)
    File.write!(Path.join(staging, ".credentials.json"), bytes)
    assert :ok = Credentials.finish_onboard(:anthropic, kind, lease_id, server)
    home = Tightbeam.Homes.home_path(base, "lab1", :claude)
    assert_receive {:synthetic_credential_warm, ^home}
    entry = Credentials.credential_path(base, "lab1", :anthropic)
    assert File.read!(entry) == String.trim(bytes) <> "\n"
    assert File.lstat!(entry).type == :regular
    assert Credentials.kind(:anthropic, server) == kind
    assert Credentials.status(:anthropic, server) == :onboarded
    Tightbeam.Homes.project(base, %{harness: :claude, machine: "lab1", rails: "updated"})
    assert File.read!(entry) == String.trim(bytes) <> "\n"
    refute File.exists?(Path.join(base, "auth"))
  end

  describe "daemon credential delivery" do
    test "stages a fixed OpenCode Go credential without returning a path", ctx do
      credentials_directory = Path.join(ctx.base, "daemon-credentials")
      File.mkdir_p!(credentials_directory)
      File.chmod!(credentials_directory, 0o700)
      source = Path.join(credentials_directory, "opencode-go-api-key")
      File.write!(source, "fake-daemon-key\n")
      File.chmod!(source, 0o600)

      {:ok, server} =
        Credentials.start_link(
          name: nil,
          base_dir: ctx.base,
          credentials_directory: credentials_directory,
          machine: "lab1"
        )

      assert {:ok, lease_id} = Credentials.begin_daemon_onboard(:opencode_go, server)
      assert is_binary(lease_id)
      staging = :sys.get_state(server, 60_000).pending.opencode_go.path
      assert File.dir?(staging)
      assert :ok = Credentials.finish_onboard(:opencode_go, :api_key, lease_id, server)
      refute File.exists?(staging)

      store = Credentials.credential_path(ctx.base, "lab1", :opencode_go)

      assert JSON.decode!(File.read!(store)) == %{
               "opencode-go" => %{"type" => "api_key", "key" => "fake-daemon-key"}
             }

      assert File.read!(source) == "fake-daemon-key\n"
      assert File.stat!(store).mode |> Bitwise.band(0o777) == 0o600
    end

    test "refuses a symlink or permissions visible to another user", ctx do
      credentials_directory = Path.join(ctx.base, "daemon-credentials")
      File.mkdir_p!(credentials_directory)
      File.chmod!(credentials_directory, 0o700)
      target = Path.join(ctx.base, "target-key")
      File.write!(target, "fake-daemon-key")
      File.chmod!(target, 0o600)
      source = Path.join(credentials_directory, "opencode-go-api-key")
      File.ln_s!(target, source)

      {:ok, server} =
        Credentials.start_link(
          name: nil,
          base_dir: ctx.base,
          credentials_directory: credentials_directory,
          machine: "lab1"
        )

      File.chmod!(credentials_directory, 0o750)

      assert {:error, {:daemon_credential_unavailable, :credentials_directory_not_private}} =
               Credentials.begin_daemon_onboard(:opencode_go, server)

      File.chmod!(credentials_directory, 0o700)

      assert {:error, {:daemon_credential_unavailable, {:credential_file_not_regular, :symlink}}} =
               Credentials.begin_daemon_onboard(:opencode_go, server)

      File.rm!(source)
      File.write!(source, "fake-daemon-key")
      File.chmod!(source, 0o640)

      assert {:error, {:daemon_credential_unavailable, :credential_file_not_private}} =
               Credentials.begin_daemon_onboard(:opencode_go, server)
    end

    test "refuses daemon delivery to a remote credential owner", ctx do
      credentials_directory = Path.join(ctx.base, "daemon-credentials")
      File.mkdir_p!(credentials_directory)
      File.chmod!(credentials_directory, 0o700)

      {:ok, server} =
        Credentials.start_link(
          name: nil,
          base_dir: ctx.base,
          credentials_directory: credentials_directory,
          machine: "worker",
          ssh: "worker"
        )

      assert {:error, :daemon_credential_requires_local_host} =
               Credentials.begin_daemon_onboard(:opencode_go, server)
    end
  end

  defp credential_metadata(base, harness, machine \\ "lab1") do
    [base, "homes", machine, harness, ".tightbeam", "credential.json"]
    |> Path.join()
    |> File.read!()
    |> JSON.decode!()
  end

  defp remote_server(base) do
    start_credentials(
      name: nil,
      base_dir: base,
      machine: "worker",
      ssh: "worker",
      sh: fn command ->
        [executable | args] = Enum.drop(command, 6)
        System.cmd(executable, args, stderr_to_stdout: true)
      end
    )
  end

  # A remote host whose filesystem is `paths`: `%{path => :directory |
  # :untraversable_directory | {:file, bytes}}`, anything unlisted absent. It
  # answers the status chain's `test` and `cat` probes, and the credential-file
  # `sh -c` check, without forking a process per probe.
  defp path_map_server(base, paths) do
    start_credentials(
      name: nil,
      base_dir: base,
      machine: "worker",
      ssh: "worker",
      sh: fn command ->
        [_host | remote] = Enum.drop_while(command, &(&1 != "worker"))
        path_map_reply(remote, paths)
      end
    )
  end

  defp path_map_reply(["test", operator, path], paths) do
    if path_map_test?(operator, Map.get(paths, path)), do: {"", 0}, else: {"", 1}
  end

  defp path_map_reply(["cat", path], paths) do
    case Map.get(paths, path) do
      {:file, bytes} -> {bytes, 0}
      _ -> {"cat: #{path}: No such file or directory\n", 1}
    end
  end

  defp path_map_reply(["sh", "-c", script], paths) do
    present? =
      Enum.any?(paths, fn
        {path, {:file, _bytes}} -> String.contains?(script, path)
        _ -> false
      end)

    if present?, do: {"", 0}, else: {"", 1}
  end

  defp path_map_test?("-L", _entry), do: false
  defp path_map_test?("-e", entry), do: entry != nil
  defp path_map_test?("-f", entry), do: match?({:file, _bytes}, entry)
  defp path_map_test?("-d", entry), do: entry in [:directory, :untraversable_directory]
  defp path_map_test?("-x", entry), do: entry == :directory

  defp await_status_read(server) do
    Enum.reduce_while(1..1_000, nil, fn _, _ ->
      case Map.values(:sys.get_state(server).status_reads) do
        [read] -> {:halt, read}
        _ -> {:cont, nil}
      end
    end) || flunk("status read did not start")
  end

  defp fixture(name) do
    "test/fixtures/credentials"
    |> Path.join(name)
    |> File.read!()
    |> JSON.decode!()
  end

  defp collect_remote_credential_commands(acc) do
    receive do
      {:remote_credential_command, command} ->
        collect_remote_credential_commands([command | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_remote_finish_commands(acc) do
    receive do
      {:remote_finish_command, command} ->
        collect_remote_finish_commands([command | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp run_remote_command(command) do
    remote_command = command |> Enum.drop(6) |> Enum.join(" ")
    System.cmd("sh", ["-c", remote_command], stderr_to_stdout: true)
  end
end
