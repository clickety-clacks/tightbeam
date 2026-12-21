defmodule Tightbeam.HarnessProcessTest do
  use Tightbeam.TestCase, async: false
  @moduletag tmp_dir: true
  @moduletag timeout: 120_000

  alias Tightbeam.{DB, Diagnostics, HarnessProcess}
  @helper Path.expand("../cli/target/release/tightbeam", __DIR__)

  test "a bare executable name is resolved to a path rather than handed over unresolved", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 0)
  end

  test "an absolute path is taken as given, not looked up on PATH", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 1)
  end

  test "an unresolvable name is refused rather than raised on", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 2)
  end

  test "an old harness process schema is refused without partial DDL", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 3)
  end

  test "the coordinator records group identity during real adapter boot", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 4)
  end

  test "boot reconciliation kills a recorded orphan without a live monitor", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 5)
  end

  test "remote launch wraps the harness with the same session helper", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 6)
  end

  test "satellite parking uses the shared identity-fenced command", %{tmp_dir: tmp} do
    db = start_process_db()
    capture = Path.join(tmp, "satellite-group-args-#{System.unique_integer([:positive])}")
    install_fake_ssh(tmp, capture, "exit 0")
    row = remote_park_row(db)

    assert :ok = HarnessProcess.park(db, row)

    args = File.read!(capture) |> String.split("\n", trim: true)
    group_command = Enum.drop_while(args, &(&1 != "harness-group"))
    identity_path = row.identity_path

    assert ["harness-group" | _] = group_command

    assert Enum.take(group_command, 6) == [
             "harness-group",
             "4242",
             identity_path,
             "satellite-boot",
             "satellite-launch",
             "tightbeam-harness-identity-v2"
           ]

    refute "--tracked-group-only" in group_command
    assert Enum.count(args, &(&1 == "harness-group")) == 1
  end

  test "process-table warnings leave the credential cleanup fallback and refusal intact" do
    warning = "process identity: invalid stat parent PID (InvalidDigit)"

    refusal =
      "harness session leader 4242 disappeared while process group still has members; group left unsignalled"

    for scope <- [:credential_replacement, :process_tree] do
      db = start_process_db()
      row = remote_park_row(db)

      runner = fn "ssh", args, _timeout ->
        case Enum.drop_while(args, &(&1 != "harness-group")) do
          ["harness-group", "4242" | _] ->
            send(self(), {:process_tree_command, scope})
            {"#{warning}\n#{refusal}\n", 1}

          ["harness-group", "--tracked-group-only", "4242" | _] ->
            send(self(), {:tracked_group_command, scope})
            {"", 4}
        end
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:kill_failed, {:signal_refused, ^refusal}}} =
                   HarnessProcess.park(db, Map.put(row, :command_runner, runner), scope)
        end)

      assert_received {:process_tree_command, ^scope}
      assert length(:binary.matches(log, warning)) == 1

      if scope == :credential_replacement do
        assert_received {:tracked_group_command, ^scope}
      else
        refute_received {:tracked_group_command, ^scope}
      end

      assert [%{state: "kill_failed", resolved_at: nil, kill_sent_at: nil}] =
               HarnessProcess.list(db)

      assert HarnessProcess.fenced?(db, {:claude, "shared", "satellite-fixture"})
    end
  end

  test "satellite command usage failures report the host and keep the park fenced", %{
    tmp_dir: tmp
  } do
    db = start_process_db()
    capture = Path.join(tmp, "satellite-group-usage-#{System.unique_integer([:positive])}")

    usage =
      "usage: tightbeam harness-group <process-group-id> <identity-path> " <>
        "<boot-identity> <launch-id>"

    install_fake_ssh(
      tmp,
      capture,
      "printf '%s\\n' '#{usage}' >&2\nexit 2"
    )

    row = remote_park_row(db)

    assert {:error,
            {:kill_failed,
             {:satellite_command_version_mismatch, "satellite-fixture", "harness-group"}}} =
             HarnessProcess.park(db, row)

    assert HarnessProcess.fenced?(db, {:claude, "shared", "satellite-fixture"})

    assert [%{state: "kill_failed", resolved_at: nil, kill_sent_at: nil}] =
             HarnessProcess.list(db)

    args = File.read!(capture) |> String.split("\n", trim: true)
    assert Enum.count(args, &(&1 == "harness-group")) == 1
  end

  test "identity capture cannot mutate an already-resolved launch", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 7)
  end

  test "writer admission survives transport loss until the owning host returns its receipt", %{
    tmp_dir: tmp
  } do
    db = start_supervised!({DB, path: ":memory:", name: :writer_receipt_fixture})
    :ok = HarnessProcess.ensure_schema(db)
    :ok = Tightbeam.AccountWriter.ensure_schema(db)
    key = "claude:shared@testhost"

    stdout_runner = fn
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
        "/bin/true"
      ] ->
        send(self(), {:writer_started, lease, receipt})
        {"transport lost", 255}
    end

    target = %{
      host_config: %{ssh: nil},
      cli_bin: tmp,
      sh: fn
        ["cat", path] ->
          case File.read(path) do
            {:ok, bytes} -> {bytes, 0}
            {:error, :enoent} -> {"absent", 1}
          end
      end
    }

    assert {:error, :account_writer_target_changed} =
             Tightbeam.AccountWriter.run(db, key, target, tmp, fn ->
               assert {:ok, {:error, :credential_writer_active}} =
                        Tightbeam.AccountWriter.reserve(db, key)

               {:error, :account_writer_target_changed}
             end, run_command: fn _argv -> flunk("stale writer must never start") end)

    assert {:error, :unconfirmed_writer_settlement} =
             Tightbeam.AccountWriter.run(db, key, target, tmp, ["/bin/true"],
               run_command: stdout_runner
             )

    assert_receive {:writer_started, lease, receipt}
    assert {:ok, {:error, :credential_writer_active}} = Tightbeam.AccountWriter.reserve(db, key)
    File.mkdir_p!(Path.dirname(receipt))
    File.write!(receipt, "tightbeam-account-writer-v1\t#{lease}\t0\n")
    assert :settled = Tightbeam.AccountWriter.reconcile(db, key, target, tmp)
    assert {:ok, {:ok, new_lease}} = Tightbeam.AccountWriter.reserve(db, key)
    refute new_lease == lease

    failure_receipt = Path.join(Path.dirname(receipt), new_lease <> ".done.identity.failed")
    File.write!(failure_receipt, "tightbeam-launch-failed-v1\t#{new_lease}\twriter_lock\t1\n")
    assert :settled = Tightbeam.AccountWriter.reconcile(db, key, target, tmp)
  end

  test "remote adapter launch carries its owning-host writer lock", %{tmp_dir: tmp} do
    db = start_supervised!({DB, path: ":memory:", name: :writer_launch_fixture})
    :ok = HarnessProcess.ensure_schema(db)
    :ok = Tightbeam.AccountWriter.ensure_schema(db)
    key = {:claude, "acct_fixture", "testhost"}
    key_name = "claude:acct_fixture@testhost"

    assert {:ok, {:ok, lease}} = Tightbeam.AccountWriter.reserve(db, key_name)

    assert {:ok, {:error, :credential_writer_active}} =
             Tightbeam.AccountWriter.reserve(db, key_name)

    assert {:ok, false} = Tightbeam.AccountWriter.settle(db, key_name, "stale-lease")

    prepare = fn ->
      HarnessProcess.prepare_launch(
        [
          cmd: ["ssh", "fixture-host", "exec", "/bin/true"],
          process_ssh: "fixture-host",
          process_helper: "/fixture/bin/tightbeam",
          process_identity_dir: tmp,
          account_writer_lock: "/fixture/account home/.tightbeam/account-writer.lock"
        ],
        db,
        key
      )
    end

    assert_raise RuntimeError, ~r/credential writer active/, prepare

    assert {:error, :unconfirmed_writer_settlement} =
             Tightbeam.AccountWriter.settle_from_receipt(db, key_name, lease, "partial receipt")

    assert {:ok, true} =
             Tightbeam.AccountWriter.settle_from_receipt(
               db,
               key_name,
               lease,
               "tightbeam-account-writer-v1\t#{lease}\t0\n"
             )

    opts = prepare.()
    assert {:ok, {:error, :adapter_unresolved}} = Tightbeam.AccountWriter.reserve(db, key_name)

    assert [
             "ssh",
             "fixture-host",
             "exec",
             "/fixture/bin/tightbeam",
             "harness-exec",
             _identity_path,
             _launch_id,
             "--writer-lock",
             "'/fixture/account home/.tightbeam/account-writer.lock'",
             "--",
             "/bin/true"
           ] = opts[:cmd]
  end

  test "a Pi session's process and its shared login's writer keep each other out", %{tmp_dir: tmp} do
    alias Tightbeam.AccountWriter

    alias Tightbeam.ProviderAccounts

    db = start_supervised!({DB, path: ":memory:", name: :writer_shared_home_fixture})
    :ok = Tightbeam.Schema.ensure_all(db, provider_accounts_enabled: true)
    home = "pi:shared@testhost"

    assert {:ok, :ok} =
             ProviderAccounts.record_existing_shared(
               db,
               "testhost",
               :opencode_go,
               :pi,
               :api_key,
               "signed_in",
               "ok",
               1
             )

    %{"id" => account} = ProviderAccounts.for_slot(db, "testhost", :pi, "shared")

    launch = fn session ->
      HarnessProcess.prepare_launch(
        [
          cmd: ["ssh", "fixture-host", "exec", "/bin/true"],
          process_ssh: "fixture-host",
          process_helper: "/fixture/bin/tightbeam",
          process_identity_dir: tmp,
          account_writer_shared_home: true
        ],
        db,
        {:pi, "pi-session:" <> session, "testhost"}
      )
    end

    assert {:ok, {:ok, lease}} = AccountWriter.reserve(db, home)
    assert_raise RuntimeError, ~r/credential writer active/, fn -> launch.("one") end
    assert {:ok, true} = AccountWriter.settle(db, home, lease)

    # Both run at once, without the launcher's one-process lock file.
    for session <- ["one", "two"], do: refute("--writer-lock" in launch.(session)[:cmd])
    assert {:ok, {:error, :adapter_unresolved}} = AccountWriter.reserve(db, home)
    assert {:ok, {:error, :account_in_use}} = ProviderAccounts.remove(db, account)
    assert {:ok, {:ok, _}} = AccountWriter.reserve(db, "pi:acct_other@testhost")

    :ok = DB.execute(db, "UPDATE harness_processes SET state='exited',resolvedAt=1")
    assert {:ok, {:ok, lease}} = AccountWriter.reserve(db, home)
    assert {:ok, true} = AccountWriter.settle(db, home, lease)
    assert {:ok, :ok} = ProviderAccounts.remove(db, account)
  end

  test "an orphan writer lease is retired only with owning-host revocation proof", %{tmp_dir: tmp} do
    alias Tightbeam.AccountWriter
    db = start_supervised!({DB, path: ":memory:", name: :writer_orphan_fixture})
    :ok = HarnessProcess.ensure_schema(db)
    :ok = AccountWriter.ensure_schema(db)
    key = "claude:shared@testhost"

    assert {:ok, {:ok, lease}} = AccountWriter.reserve(db, key)
    assert :ok = DB.execute(db, "UPDATE account_writer_leases SET acquiredAt=0")

    for {status, expected} <- [{1, :unconfirmed}, {255, :unconfirmed}, {0, :settled}] do
      target = %{
        host_config: %{ssh: nil},
        cli_bin: tmp,
        sh: fn
          ["cat", _path] ->
            {"absent", 1}

          [_, "harness-writer-revoke", lock, receipt] ->
            assert lock == Tightbeam.Homes.account_writer_lock(tmp)
            assert Path.basename(receipt) == lease <> ".done"
            {"", status}
        end
      }

      assert AccountWriter.reconcile(db, key, target, tmp) == expected
    end

    assert {:ok, {:ok, successor}} = AccountWriter.reserve(db, key)
    refute successor == lease
  end

  test "shared credential replacement reserves the slot while the old adapter settles", %{
    tmp_dir: tmp
  } do
    alias Tightbeam.AccountWriter

    db = start_supervised!({DB, path: ":memory:", name: :replacement_writer_fixture})
    :ok = HarnessProcess.ensure_schema(db)
    :ok = AccountWriter.ensure_schema(db)
    key = {:claude, "shared", "testhost"}
    key_name = "claude:shared@testhost"

    launch = fn credential_opts ->
      HarnessProcess.prepare_launch(
        [
          cmd: ["ssh", "fixture-host", "exec", "/bin/true"],
          process_ssh: "fixture-host",
          process_helper: "/fixture/bin/tightbeam",
          process_identity_dir: tmp,
          home: tmp
        ] ++ credential_opts,
        db,
        key
      )
    end

    target = %{
      host_config: %{ssh: nil},
      cli_bin: tmp,
      sh: fn
        [_helper, "harness-exec", _identity, lease, _, _, _, receipt, _, "/bin/true"] ->
          send(self(), {:replacement_started, lease, receipt})
          {"transport lost", 255}

        ["cat", path] ->
          case File.read(path) do
            {:ok, bytes} -> {bytes, 0}
            {:error, :enoent} -> {"absent", 1}
          end
      end
    }

    subscription = [account_writer_lock: Path.join(tmp, "writer.lock")]
    launch.(subscription)
    assert {:ok, lease} = AccountWriter.reserve_replacement(db, key_name, target, tmp)
    assert {:ok, %{state: "park_requested"}} = HarnessProcess.begin_park(db, key)
    refute HarnessProcess.parked?(db, key)
    assert_raise RuntimeError, ~r/credential writer active/, fn -> launch.(subscription) end
    assert_raise RuntimeError, ~r/credential writer active/, fn -> launch.([]) end

    assert {:error, :adapter_unresolved} =
             AccountWriter.run_replacement(db, key_name, target, tmp, lease, ["/bin/true"])

    assert :ok =
             DB.execute(db, """
             UPDATE harness_processes SET state='exited',resolvedAt=1
             WHERE adapterKey='claude:shared@testhost'
             """)

    assert {:error, :unconfirmed_writer_settlement} =
             AccountWriter.run_replacement(db, key_name, target, tmp, lease, ["/bin/true"])

    assert_receive {:replacement_started, ^lease, receipt}

    assert {:error, :unconfirmed_writer_settlement} =
             AccountWriter.reserve_replacement(db, key_name, target, tmp)

    File.mkdir_p!(Path.dirname(receipt))
    File.write!(receipt, "tightbeam-account-writer-v1\t#{lease}\t0\n")
    assert :unconfirmed = AccountWriter.reconcile(db, key_name, target, tmp)
    assert_raise RuntimeError, ~r/credential writer active/, fn -> launch.(subscription) end
    assert {:ok, retry} = AccountWriter.reserve_replacement(db, key_name, target, tmp)
    refute retry == lease
    assert {:ok, true} = AccountWriter.settle(db, key_name, retry)
    launch.([])
  end

  test "local Cursor launch switches identity before the session helper records it", %{
    tmp_dir: tmp
  } do
    db = String.to_atom("cursor_harness_process_#{System.unique_integer([:positive])}")
    start_supervised!(Supervisor.child_spec({DB, path: ":memory:", name: db}, id: db))
    :ok = HarnessProcess.ensure_schema(db)

    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: [Path.join(tmp, "adapters/cursor-agent"), "acp"],
          cursor_execution_identity: true,
          cursor_rails_sha256: String.duplicate("a", 64),
          process_helper: @helper,
          process_identity_dir: tmp
        ],
        db,
        {:cursor, "shared", "testhost"}
      )

    assert [
             "/usr/bin/sudo",
             "-n",
             "-H",
             "-u",
             "tightbeam-cursor",
             "--",
             "/usr/local/libexec/tightbeam-cursor-launcher",
             "cursor-exec",
             "launch",
             base,
             org_base,
             operator_uid,
             operator_home,
             rails_sha256,
             "--",
             identity_path,
             launch_id,
             "--",
             adapter,
             "acp"
           ] = Keyword.fetch!(opts, :cmd)

    assert base == Tightbeam.Harness.Cursor.execution_base(nil)
    assert org_base == @helper |> Path.dirname() |> Path.dirname()
    assert operator_uid == System.cmd("/usr/bin/id", ["-u"]) |> elem(0) |> String.trim()
    assert operator_home == System.user_home!()
    assert rails_sha256 == String.duplicate("a", 64)
    assert identity_path =~ "/harness-processes/"
    assert is_binary(launch_id)
    assert adapter == Path.join(tmp, "adapters/cursor-agent")
    assert Bitwise.band(File.stat!(Path.dirname(identity_path)).mode, 0o7777) == 0o2770
  end

  test "Cursor execution identity refuses an SSH launch before wrapping it" do
    db = String.to_atom("remote_cursor_harness_process_#{System.unique_integer([:positive])}")
    start_supervised!(Supervisor.child_spec({DB, path: ":memory:", name: db}, id: db))
    :ok = HarnessProcess.ensure_schema(db)

    assert_raise ArgumentError, ~r/local-only; SSH hosts are unsupported/, fn ->
      HarnessProcess.prepare_launch(
        [
          cmd: ["ssh", "worker", "cursor-agent", "acp"],
          process_ssh: "worker",
          cursor_execution_identity: true,
          cursor_rails_sha256: String.duplicate("a", 64),
          process_helper: @helper,
          process_identity_dir: "/remote/cursor"
        ],
        db,
        {:cursor, "shared", "worker"}
      )
    end
  end

  test "launch checks use the schema prepared at startup", %{tmp_dir: tmp} do
    start_supervised!({Diagnostics, notify: self()})
    db = String.to_atom("harness_process_schema_#{System.unique_integer([:positive])}")
    start_supervised!(Supervisor.child_spec({DB, path: ":memory:", name: db}, id: db))
    :ok = HarnessProcess.ensure_schema(db)
    before = length(Diagnostics.records())

    refute HarnessProcess.parked?(db, {:claude, "shared", "testhost"})
    refute HarnessProcess.fenced?(db, {:claude, "shared", "testhost"})

    HarnessProcess.prepare_launch(
      [cmd: ["/bin/true"], process_helper: @helper, process_identity_dir: tmp],
      db,
      {:claude, "shared", "testhost"}
    )

    transactions =
      Diagnostics.records()
      |> Enum.drop(before)
      |> Enum.filter(&(&1.event == "db_server_completed" and &1.operation == "db.transaction"))

    assert length(transactions) == 1
  end

  test "identity capture refuses an unbounded wait", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 8)
  end

  test "kill delivery failure remains fenced and the reconcile sweep retries it", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 9)
  end

  test "a kill command that never returns is bounded and remains kill_failed", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 10)
  end

  test "continuous helper output cannot starve the absolute command deadline", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 11)
  end

  test "every unresolved launch fences a replacement before DOWN reconciliation", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 12)
  end

  test "park selection follows durable launch sequence, not clock or ULID order", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 13)
  end

  test "boot reconciliation waits for a launcher identity that appears after row insertion", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 14)
    # The not-yet-written identity is the ordinary boot shape, not a failure.
    refute File.read!(Path.join(tmp, "runtime.log")) =~ "boot identity first read failed"
  end

  test "boot reconciliation clears a fence with no unresolved launch", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 15)
  end

  test "DOWN reconciliation authorizes and signals the recorded group", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 16)
  end

  test "owner death leaves missing-identity rows unresolved without termination proof",
       %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 17)
  end

  test "leader disappearance with a captured survivor stays unresolved and fenced", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 18)
  end

  test "writer-managed adapter death settles its surviving group before writer admission", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 44)
  end

  test "a second reconciler losing the terminal race cannot corrupt the resolved row", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 19)
  end

  test "planned close returns reconciliation failure and keeps the launch fenced", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 20)
  end

  test "a proven-dead cleanup refusal stays fenced and refuses a successor", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 21)
  end

  test "identity removal failure is cleanup and does not suppress the scheduled restart", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 22)
  end

  test "a park with no launch fences and cancels a pending checkout", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 23)
  end

  test "a kill_failed durable park fences checkout after coordinator recreation", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 24)
  end

  test "a launch without identity or observed termination remains fenced", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 25)
  end

  test "a launch from a previous OS boot is resolved as a reboot orphan, not fenced", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 26)
  end

  test "a key whose launch never minted a process is launchable again after reboot", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 27)
  end

  test "identity capture refuses a legacy four-field record without authority", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 28)
  end

  test "new coordinator cannot dispatch an authority-less record to a legacy helper", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 29)
  end

  test "harness-group refuses a boot identity mismatch at signal time", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 30)
  end

  test "harness-group run from inside the recorded group does not hang the caller", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 31)
  end

  test "an unreadable preparation boot identity refuses before inserting a launch", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 32)
  end

  test "credential replacement finishes after killing only the tracked group", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 34)
  end

  test "a failed park waits for a vanished leader's survivor group", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 33)
  end

  test "boot settles absent legacy records despite an old satellite helper and preserves history",
       %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 35)
  end

  test "boot censuses a recovered old-format identity without authority", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 36)
  end

  test "boot retries atomic terminal and fence settlement after a storage interruption",
       %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 37)
  end

  test "boot keeps a live pre-authority process group fenced without signalling", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 38)
  end

  test "boot treats an old helper without cleanup support as uncertain live state", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 39)
  end

  test "boot refuses a reused PID with mismatched start authority", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 40)
  end

  test "boot preserves uncertainty when a remote process census cannot complete", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 41)
  end

  test "boot settles a launcher terminal record before identity capture", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 42)
  end

  test "boot recovers a live identity from a nil-PID row before cleanup", %{tmp_dir: tmp} do
    Tightbeam.HarnessProcessFixture.run!(tmp, 43)
  end

  test "boot survives a satellite answering late that its identity file is missing", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 45)
  end

  test "a satellite read killed at its deadline is a timeout, never the kill's exit status", %{
    tmp_dir: tmp
  } do
    Tightbeam.HarnessProcessFixture.run!(tmp, 46)
  end

  defp start_process_db do
    db = String.to_atom("satellite_harness_process_#{System.unique_integer([:positive])}")
    start_supervised!(Supervisor.child_spec({DB, path: ":memory:", name: db}, id: db))
    :ok = HarnessProcess.ensure_schema(db)
    db
  end

  defp remote_park_row(db) do
    key = {:claude, "shared", "satellite-fixture"}

    HarnessProcess.prepare_launch(
      [
        cmd: ["ssh", "remote.example", "claude", "acp"],
        process_ssh: "remote.example",
        process_helper: "/satellite/bin/tightbeam",
        process_identity_dir: "/satellite/tmp"
      ],
      db,
      key
    )

    [row] = HarnessProcess.list(db)

    {:ok, _} =
      DB.query(
        db,
        """
        UPDATE harness_processes
           SET osPid = 4242, processGroupId = 4242,
               bootIdentity = 'satellite-boot', identityToken = 'satellite-launch'
         WHERE launchId = ?1
        """,
        [row.launch_id]
      )

    {:ok, row} = HarnessProcess.begin_park(db, key)
    row
  end

  defp install_fake_ssh(tmp, capture, result) do
    fake_bin = Path.join(tmp, "fake-ssh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(fake_bin)
    ssh = Path.join(fake_bin, "ssh")

    File.write!(
      ssh,
      "#!/bin/sh\nprintf '%s\\n' \"$@\" >> #{Tightbeam.Harness.Support.shell_quote(capture)}\n#{result}\n"
    )

    File.chmod!(ssh, 0o755)
    prior_path = System.get_env("PATH") || ""
    System.put_env("PATH", fake_bin <> ":" <> prior_path)
    on_exit(fn -> System.put_env("PATH", prior_path) end)
  end
end
