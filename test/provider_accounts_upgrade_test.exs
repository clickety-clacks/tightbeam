defmodule Tightbeam.ProviderAccountsUpgradeTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{Credentials, DB, Placement, ProviderAccounts, Schema, StateResources}

  setup do
    previous = Application.fetch_env(:tightbeam, :provider_accounts_enabled)
    Application.put_env(:tightbeam, :provider_accounts_enabled, true)

    on_exit(fn ->
      case previous do
        {:ok, enabled} -> Application.put_env(:tightbeam, :provider_accounts_enabled, enabled)
        :error -> Application.delete_env(:tightbeam, :provider_accounts_enabled)
      end
    end)
  end

  @host "test-host"
  # The second fixture is the same synthetic 0.1.16 DB opened by Schema.ensure_all/1
  # at 3123c3cb (pre-account 0.1.17 source), then dumped from SQLite.
  @fixtures [
    {"published_0_1_16_4283.sql.gz.b64", "artifact-process-attribution-v1-015"},
    {"pre_account_3123c3cb.sql.gz.b64", "holder-role-provenance-v1-0118"}
  ]

  for {fixture, stamp} <- @fixtures do
    test "upgrades #{fixture} and records the existing login without changing its files" do
      db = start_supervised!({DB, path: ":memory:", name: :provider_accounts_upgrade})
      load_predecessor(db, unquote(fixture))
      assert DB.query(db, "SELECT shape FROM schema_stamp") == {:ok, [[unquote(stamp)]]}
      refute "accountId" in turn_columns(db)
      {:ok, [_ | _] = original_turns} = DB.query(db, "SELECT seq, status FROM turns ORDER BY seq")

      base_dir = Path.join(System.tmp_dir!(), "account-upgrade-#{Tightbeam.Id.uuid4()}")
      on_exit(fn -> File.rm_rf!(base_dir) end)

      codex = store_fixture(base_dir, :openai, %{"kind" => "api_key"})

      claude =
        store_fixture(base_dir, :anthropic, %{"kind" => "subscription", "onboarded_at_ms" => 42})

      snapshot = credential_files([codex, claude])

      assert :ok = Schema.ensure_all(db)
      # Enabled startup/upgrade initializes the native binding slot before any
      # account lifecycle or capacity service starts; it needs no ordinary cache.
      assert {:ok, []} =
               DB.query(
                 db,
                 "SELECT accountId, groupId, revision, sample FROM account_allowance_bindings"
               )

      assert ProviderAccounts.list(db) == []
      assert DB.query(db, "SELECT seq,status FROM turns ORDER BY seq") == {:ok, original_turns}
      assert DB.query(db, "SELECT seq FROM turns WHERE accountId IS NOT NULL") == {:ok, []}

      start_owner(db, base_dir)

      assert [claude_account, codex_account] = ProviderAccounts.list(db)
      assert claude_account["harness"] == "claude"
      assert claude_account["kind"] == "subscription"
      assert claude_account["signedInAt"] == 42
      assert codex_account["harness"] == "codex"
      assert codex_account["kind"] == "api_key"
      assert codex_account["signedInAt"] == nil

      for account <- [claude_account, codex_account] do
        assert %{
                 "id" => "acct_" <> _,
                 "host" => @host,
                 "slot" => "shared",
                 "label" => "default",
                 "loginState" => "signed_in",
                 "loginReason" => "ok",
                 "identityKey" => nil,
                 "identityReason" => "not_checked",
                 "enabled" => true
               } = account

        id = account["id"]
        assert ProviderAccounts.get(db, id) == account

        assert StateResources.provider_account(
                 Map.put(account, "email", "fixture@example.invalid")
               ) ==
                 account

        assert %{"accountId" => ^id, "revision" => 1, "reason" => "initial"} =
                 serving = ProviderAccounts.serving(db, account["harness"], @host)

        assert StateResources.account_serving(serving) == serving
        assert ProviderAccounts.limits(db, id) == []
      end

      window_insert = """
      INSERT INTO capacity_windows
        (accountId, windowId, windowScope, model, usedPercent, observedAt, readAttemptAt, freshness)
      VALUES (?1, ?2, ?3, ?4, 50.5, 20, 10, 'live')
      """

      assert {:ok, []} =
               DB.query(db, window_insert, [
                 codex_account["id"],
                 "additional:unnamed:1",
                 "model",
                 nil
               ])

      assert {:error, _} =
               DB.query(db, window_insert, [
                 codex_account["id"],
                 "primary",
                 "account",
                 "fixture-model"
               ])

      assert credential_files([codex, claude]) == snapshot
      assert :ok = stop_supervised(Credentials)
      assert :ok = Schema.ensure_all(db)
      start_owner(db, base_dir)
      assert ProviderAccounts.list(db) == [claude_account, codex_account]
      assert credential_files([codex, claude]) == snapshot
      assert DB.query(db, "PRAGMA foreign_key_check") == {:ok, []}
    end
  end

  test "an unreachable remote backfill does not block credential-owner calls" do
    db = start_supervised!({DB, path: ":memory:", name: :remote_provider_accounts_upgrade})
    assert :ok = Schema.ensure_all(db)
    test = self()

    worker =
      start_supervised!(
        {Credentials,
         name: :remote_provider_account_fixture,
         machine: @host,
         base_dir: "/fixture",
         ssh: "unreachable.example.invalid",
         provider_accounts_db: db,
         sh: fn args ->
           if "sh" in args do
             send(test, {:backfill_probing, self()})

             receive do
               :offline -> {"fixture host unreachable", 255}
             end
           else
             {"fixture host unreachable", 255}
           end
         end,
         sh_out: fn _args -> {"fixture host unreachable", 255} end}
      )

    assert_receive {:backfill_probing, first}, 5_000
    assert_receive {:backfill_probing, second}, 5_000

    try do
      assert {:error, _} = GenServer.call(worker, {:kind, :openai}, 1_000)
      assert ProviderAccounts.list(db) == []

      first_ref = Process.monitor(first)
      second_ref = Process.monitor(second)
      assert :ok = stop_supervised(Credentials)
      assert_receive {:DOWN, ^first_ref, :process, ^first, :shutdown}, 5_000
      assert_receive {:DOWN, ^second_ref, :process, ^second, :shutdown}, 5_000
    after
      send(first, :offline)
      send(second, :offline)
    end
  end

  test "an in-flight backfill cannot publish after its host registration is replaced" do
    db = start_supervised!({DB, path: ":memory:", name: :moving_provider_accounts_upgrade})
    assert :ok = Schema.ensure_all(db)
    test = self()
    old = %{base_dir: "/fixture/old", ssh: "old.example.invalid"}
    new = %{base_dir: "/fixture/new", ssh: "new.example.invalid"}
    assert {:ok, _} = Placement.register_host(db, @host, old)

    runner = fn args ->
      case Enum.take(args, -3) do
        ["sh", "-c", script] ->
          if String.contains?(script, "codex/auth.json"), do: {"", 0}, else: {"", 1}

        ["test", "-d", _path] ->
          {"", 0}

        _ ->
          case Enum.take(args, -2) do
            ["cat", path] ->
              if String.starts_with?(path, old.base_dir) do
                send(test, {:old_metadata_read, self()})

                receive do
                  :finish_read -> :ok
                end
              end

              {JSON.encode!(%{"kind" => "subscription"}), 0}

            _ ->
              {"", 1}
          end
      end
    end

    start_one = fn config ->
      start_supervised!(
        {Credentials,
         name: :moving_provider_account_fixture,
         machine: @host,
         base_dir: config.base_dir,
         ssh: config.ssh,
         provider_accounts_db: db,
         provider_accounts_registration: {config.base_dir, config.ssh},
         sh: runner}
      )
    end

    _worker = start_one.(old)
    assert_receive {:old_metadata_read, reader}, 5_000
    old_ref = Process.monitor(reader)
    assert {:ok, _} = Placement.register_host(db, @host, new)
    send(reader, :finish_read)
    assert_receive {:DOWN, ^old_ref, :process, ^reader, :normal}, 5_000
    assert ProviderAccounts.list(db) == []

    assert :ok = stop_supervised(Credentials)
    worker = start_one.(new)

    for {_provider, pid} <- :sys.get_state(worker).shared_backfills do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    assert [%{"harness" => "codex", "kind" => "subscription", "slot" => "shared"}] =
             ProviderAccounts.list(db)
  end

  test "a failed account insert is logged without stopping the credential owner" do
    db = start_supervised!({DB, path: ":memory:", name: :failed_provider_accounts_upgrade})
    assert :ok = Schema.ensure_all(db)

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER reject_backfill BEFORE INSERT ON provider_accounts
             BEGIN SELECT RAISE(ABORT, 'fixture account insert refused'); END;
             """)

    base_dir = Path.join(System.tmp_dir!(), "account-upgrade-#{Tightbeam.Id.uuid4()}")
    on_exit(fn -> File.rm_rf!(base_dir) end)
    store_fixture(base_dir, :openai, %{"kind" => "api_key"})

    log = ExUnit.CaptureLog.capture_log(fn -> start_owner(db, base_dir) end)
    assert log =~ "fixture account insert refused"
    assert ProviderAccounts.list(db) == []
    assert Credentials.kind(:openai, :provider_account_fixture) == :api_key
  end

  test "a Claude-only credential store creates no Codex account" do
    db = start_supervised!({DB, path: ":memory:", name: :claude_only_provider_accounts_upgrade})
    assert :ok = Schema.ensure_all(db)
    base_dir = Path.join(System.tmp_dir!(), "account-upgrade-#{Tightbeam.Id.uuid4()}")
    on_exit(fn -> File.rm_rf!(base_dir) end)
    store_fixture(base_dir, :anthropic, %{"terminal" => true})

    start_owner(db, base_dir, :none)

    assert [%{"harness" => "claude", "loginReason" => "rejected_by_provider"}] =
             ProviderAccounts.list(db)
  end

  test "native home publication shares the account writer admission boundary" do
    alias Tightbeam.AccountWriter

    db = start_supervised!({DB, path: ":memory:", name: :native_home_publish_db})
    :ok = Schema.ensure_all(db)
    :ok = ProviderAccounts.ensure_schema(db)
    :ok = ProviderAccounts.ensure_home_schema(db)
    :ok = AccountWriter.ensure_schema(db)

    assert {:ok, :ok} =
             ProviderAccounts.record_existing_shared(
               db,
               @host,
               :anthropic,
               :claude,
               :subscription,
               "signed_in",
               "ok",
               1
             )

    account_id = ProviderAccounts.shared_id(db, :claude, @host)
    previous = ProviderAccounts.get(db, account_id)
    home = %{epoch: "fixture", path: "/fixture/claude/epoch"}
    adapter_key = "claude:shared@#{@host}"
    assert {:ok, {:ok, writer}} = AccountWriter.reserve(db, adapter_key)

    assert {:ok, {:error, :credential_writer_active}} =
             ProviderAccounts.publish_home(db, @host, :claude, "shared", home, nil)

    assert ProviderAccounts.committed_home(db, @host, :claude, "shared") == nil
    assert ProviderAccounts.get(db, account_id) == previous

    assert {:ok, true} = AccountWriter.settle(db, adapter_key, writer)

    assert {:ok, :ok} = ProviderAccounts.publish_home(db, @host, :claude, "shared", home, nil)
    assert ProviderAccounts.committed_home(db, @host, :claude, "shared") == home
    assert ProviderAccounts.get(db, account_id)["signedInAt"] > previous["signedInAt"]

    assert {:ok, {:ok, next_writer}} = AccountWriter.reserve(db, adapter_key)

    assert {:ok, {:error, :credential_writer_active}} =
             ProviderAccounts.retire_shared_home(db, @host, :claude)

    assert ProviderAccounts.committed_home(db, @host, :claude, "shared") == home
    assert {:ok, true} = AccountWriter.settle(db, adapter_key, next_writer)
    assert {:ok, :ok} = ProviderAccounts.retire_shared_home(db, @host, :claude)
    assert ProviderAccounts.committed_home(db, @host, :claude, "shared") == nil
  end

  test "new sign-in targets reserve a disabled slot bound to the selected host and harness" do
    db = start_supervised!({DB, path: ":memory:", name: :new_account_slot_fixture})
    assert :ok = Schema.ensure_all(db)

    assert {:ok, row} =
             ProviderAccounts.onboarding_target(db, @host, "openai", "codex", "new", "Second")

    assert %{
             "id" => id,
             "slot" => id,
             "loginState" => "needs_sign_in",
             "enabled" => false
           } = row

    assert {:ok, ^row} =
             ProviderAccounts.onboarding_target(db, @host, "openai", "codex", id, nil)

    assert {:error, :account_label_taken} =
             ProviderAccounts.onboarding_target(db, @host, "openai", "codex", "new", "Second")

    assert {:error, :account_not_available_for_sign_in} =
             ProviderAccounts.onboarding_target(db, "other-host", "openai", "codex", id, nil)

    assert {:error, :account_not_available_for_sign_in} =
             ProviderAccounts.onboarding_target(db, @host, "anthropic", "claude", id, nil)

    assert ProviderAccounts.serving(db, "codex", @host) == nil
  end

  test "identity preflight refuses replacement and duplicate accounts without writing rows" do
    db = start_supervised!({DB, path: ":memory:", name: :account_identity_fixture})
    assert :ok = Schema.ensure_all(db)

    {:ok, first} =
      ProviderAccounts.onboarding_target(db, @host, "openai", "codex", "new", "First")

    {:ok, second} =
      ProviderAccounts.onboarding_target(db, @host, "openai", "codex", "new", "Second")

    assert {:ok, []} =
             DB.query(
               db,
               "UPDATE provider_accounts SET identityKey='first',identityReason=NULL WHERE id=?1",
               [first["id"]]
             )

    id = first["id"]
    first = ProviderAccounts.get(db, id)
    before = ProviderAccounts.list(db)

    assert {:error, :account_identity_changed} =
             ProviderAccounts.check_sign_in_identity(db, first, %{"identityKey" => "different"})

    assert {:error, {:duplicate_account, ^id}} =
             ProviderAccounts.check_sign_in_identity(db, second, %{"identityKey" => "first"})

    assert {:ok, %{"identityKey" => "first", "identityUnverified" => true}} =
             ProviderAccounts.check_sign_in_identity(db, first, %{"identityKey" => nil})

    assert ProviderAccounts.list(db) == before
  end

  test "serving-account updates are revision checked and preserve the previous selection" do
    db = start_supervised!({DB, path: ":memory:", name: :serving_account_fixture})
    assert :ok = Schema.ensure_all(db)

    {:ok, first} =
      ProviderAccounts.onboarding_target(db, @host, "openai", "codex", "new", "First")

    {:ok, second} =
      ProviderAccounts.onboarding_target(db, @host, "openai", "codex", "new", "Second")

    first_id = first["id"]
    second_id = second["id"]
    identity = %{"identityKey" => nil, "identityReason" => "not_checked"}

    assert {:ok, {:error, :account_not_eligible}} = ProviderAccounts.use_account(db, first_id, 0)
    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(db, first_id, identity)
    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(db, second_id, identity)

    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first_id, 0)

    assert {:ok, {:error, :serving_revision_changed}} =
             ProviderAccounts.use_account(db, second_id, 0)

    assert {:ok, {:ok, 2}} = ProviderAccounts.use_account(db, second_id, 1)
    assert {:ok, {:ok, 2}} = ProviderAccounts.use_account(db, second_id, 2)

    assert %{
             "accountId" => ^second_id,
             "previousAccountId" => ^first_id,
             "revision" => 2,
             "reason" => "operator"
           } = ProviderAccounts.serving(db, "codex", @host)
  end

  test "a Claude login publishes its private home in the same account update" do
    db = start_supervised!({DB, path: ":memory:", name: :account_home_fixture})
    assert :ok = Schema.ensure_all(db, provider_accounts_enabled: false)

    assert {:ok, []} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE name='account_home_epochs'")

    assert :ok = Schema.ensure_all(db, provider_accounts_enabled: true)

    {:ok, %{"id" => id, "slot" => slot}} =
      ProviderAccounts.onboarding_target(db, @host, "anthropic", "claude", "new", "Claude")

    assert ProviderAccounts.committed_home(db, @host, :claude, slot) == nil

    identity = %{"identityReason" => "not_exposed_by_provider"}
    home = %{epoch: "epoch-1", path: "/fixture/claude/epoch-1"}

    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(db, id, identity, :subscription, home)
    assert ProviderAccounts.committed_home(db, @host, :claude, slot) == home
    refute Map.has_key?(ProviderAccounts.get(db, id), "path")

    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(db, id, identity)
    assert ProviderAccounts.committed_home(db, @host, :claude, slot) == home

    assert {:ok, :ok} = ProviderAccounts.remove(db, id)

    assert {:ok, {:error, :account_not_available_for_sign_in}} =
             ProviderAccounts.mark_signed_in(db, id, identity, :subscription, %{
               epoch: "epoch-2",
               path: "/fixture/claude/epoch-2"
             })

    assert {:ok, [["epoch-1"]]} =
             DB.query(db, "SELECT epoch FROM account_home_epochs WHERE accountId = ?1", [id])

    assert ProviderAccounts.committed_home(db, @host, :claude, slot) == nil
  end

  test "account management keeps attribution and refuses removal under writer custody" do
    db = start_supervised!({DB, path: ":memory:", name: :manage_account_fixture})
    assert :ok = Schema.ensure_all(db)

    {:ok, account} =
      ProviderAccounts.onboarding_target(db, @host, "openai", "codex", "new", "Before")

    id = account["id"]
    assert {:ok, :ok} = ProviderAccounts.rename(db, id, "After")

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(db, id, %{"identityReason" => "not_checked"})

    assert {:ok, :ok} = ProviderAccounts.set_enabled(db, id, false)
    assert {:ok, {:error, :account_not_eligible}} = ProviderAccounts.use_account(db, id, 0)
    assert {:ok, :ok} = ProviderAccounts.set_enabled(db, id, true)
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, id, 0)

    key = "codex:#{id}@#{@host}"
    assert {:ok, {:ok, lease}} = Tightbeam.AccountWriter.reserve(db, key)
    assert {:ok, {:error, :account_in_use}} = ProviderAccounts.remove(db, id)
    assert {:ok, true} = Tightbeam.AccountWriter.settle(db, key, lease)
    assert {:ok, :ok} = ProviderAccounts.remove(db, id)

    assert %{"label" => "After", "enabled" => false, "loginState" => "removed"} =
             ProviderAccounts.get(db, id)

    assert %{"accountId" => nil, "previousAccountId" => ^id, "reason" => "all_removed"} =
             ProviderAccounts.serving(db, "codex", @host)
  end

  defp load_predecessor(db, filename) do
    bytes =
      Path.join([__DIR__, "fixtures", filename])
      |> File.read!()
      |> String.trim()
      |> Base.decode64!()
      |> :zlib.gunzip()

    assert :ok = DB.execute(db, "DROP TABLE pending_recognition_waits")
    assert :ok = DB.execute(db, "DROP TABLE pending_recognition")
    assert :ok = DB.execute(db, bytes)
    assert :ok = DB.execute(db, "PRAGMA foreign_keys=ON")
  end

  defp turn_columns(db) do
    {:ok, columns} = DB.query(db, "PRAGMA table_info(turns)")
    Enum.map(columns, &Enum.at(&1, 1))
  end

  defp store_fixture(base_dir, provider, metadata) do
    path = Credentials.credential_path(base_dir, @host, provider)
    marker = Path.join([Path.dirname(path), ".tightbeam", "credential.json"])
    File.mkdir_p!(Path.dirname(marker))
    File.write!(path, ~s({"fixture":"synthetic-test-value"}))
    File.chmod!(path, 0o600)
    File.write!(marker, JSON.encode!(metadata))
    [path, marker]
  end

  defp credential_files(paths) do
    for path <- List.flatten(paths) do
      %{inode: inode, mode: mode, mtime: mtime, type: :regular} = File.lstat!(path)
      {path, File.read!(path), inode, mode, mtime}
    end
  end

  defp start_owner(db, base_dir, codex_kind \\ :api_key) do
    worker =
      start_supervised!(
        {Credentials,
         name: :provider_account_fixture,
         machine: @host,
         base_dir: base_dir,
         provider_accounts_db: db,
         onboarders: %{},
         stop: fn _ -> flunk("upgrade must not stop a harness") end,
         start: fn _, _ -> flunk("upgrade must not start a harness") end,
         sh: fn _ -> flunk("upgrade must not open a subprocess to inspect local credentials") end}
      )

    # Monitoring the off-owner tasks keeps the test independent of scheduler timing.
    for {_provider, pid} <- :sys.get_state(worker).shared_backfills do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    assert Credentials.kind(:openai, worker) == codex_kind
  end
end
