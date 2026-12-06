defmodule Tightbeam.HarnessLaunchRecoveryTest do
  use Tightbeam.TestCase, async: false
  @moduletag tmp_dir: true
  alias Tightbeam.{DB, EventLog, HarnessProcess}
  alias Tightbeam.Acp.Conn
  @helper Path.expand("../cli/target/release/tightbeam", __DIR__)
  @key {:claude, "shared", "fixture-host"}
  @key_name "claude:shared@fixture-host"

  setup %{tmp_dir: tmp} do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = HarnessProcess.ensure_schema(db)
    :ok = EventLog.ensure_schema(db)
    %{db: db, tmp: tmp}
  end

  defp eventually(check, attempts \\ 200)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.(),
      do: true,
      else:
        (
          Process.sleep(10)
          eventually(check, attempts - 1)
        )
  end

  defp prepare(ctx, opts \\ []) do
    options =
      HarnessProcess.prepare_launch(
        Keyword.merge(
          [
            cmd: [System.find_executable("true")],
            process_helper: @helper,
            process_identity_dir: ctx.tmp
          ],
          opts
        ),
        ctx.db,
        @key
      )

    row =
      Enum.find(
        HarnessProcess.list(ctx.db),
        &(&1.launch_id == options[:harness_process_launch_id])
      )

    {row, options}
  end

  defp terminal(row, status \\ 1) do
    File.write!(
      row.identity_path <> ".failed",
      "tightbeam-launch-failed-v1\t#{row.launch_id}\tboot\t#{status}\n"
    )
  end

  defp settle(ctx, row, receipt \\ nil),
    do: HarnessProcess.settle(ctx.db, row.launch_id, row.adapter_key, "fixture-operator", receipt)

  test "empty partial and invalid identities fail within a finite deadline and retain attribution",
       ctx do
    {row, _} = prepare(ctx)

    for bytes <- ["", "12\t12", "x\tx\tboot\t#{row.launch_id}\n", "12\t12\t\t#{row.launch_id}\n"] do
      File.write!(row.identity_path, bytes)
      before = System.monotonic_time(:millisecond)

      assert {:error, {:launch_identity_failed, id, :identity_file_invalid} = reason} =
               HarnessProcess.capture_identity(ctx.db, row.launch_id, 30)

      assert System.monotonic_time(:millisecond) - before < 2_000
      assert id == row.launch_id
      assert [%{last_error: error, resolved_at: nil}] = HarnessProcess.list(ctx.db)
      assert error == inspect(reason)
      assert HarnessProcess.fenced?(ctx.db, @key)
    end

    assert_raise FunctionClauseError, fn ->
      HarnessProcess.capture_identity(ctx.db, row.launch_id, :infinity)
    end
  end

  test "unanswered identity stays pending without replacing durable launch state", ctx do
    {row, _} = prepare(ctx)

    assert {:pending, :identity_not_answered} =
             HarnessProcess.capture_identity(ctx.db, row.launch_id, 30)

    assert [%{state: "launching", resolved_at: nil, last_error: nil}] =
             HarnessProcess.list(ctx.db)

    assert HarnessProcess.fenced?(ctx.db, @key)
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM harness_park_fences")

    terminal(row)

    assert {:error, {:launch_identity_failed, _, {:launcher_failed, _}}} =
             HarnessProcess.capture_identity(ctx.db, row.launch_id, 30)

    assert HarnessProcess.fenced?(ctx.db, @key)
  end

  test "remote identity and terminal-record timeouts stay pending", ctx do
    {row, _} = prepare(ctx)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE harness_processes SET ssh = 'fixture' WHERE launchId = ?1", [
        row.launch_id
      ])

    fake_ssh = Path.join(ctx.tmp, "ssh")
    File.write!(fake_ssh, "#!/bin/sh\nIFS= read -r _\n")
    File.chmod!(fake_ssh, 0o755)
    System.put_env("PATH", ctx.tmp <> ":" <> System.fetch_env!("PATH"))

    assert {:pending, :identity_read_timeout} =
             HarnessProcess.capture_identity(ctx.db, row.launch_id, 30)

    [unchanged] = HarnessProcess.list(ctx.db)
    assert unchanged.state == "launching"
    assert unchanged.last_error == nil

    assert {:pending, :identity_read_timeout} =
             HarnessProcess.Recovery.terminal_record(unchanged)

    assert {:error, _} = settle(ctx, unchanged)
  end

  test "exact connection exit is attributed before the identity deadline", ctx do
    {row, _} = prepare(ctx)
    File.write!(row.identity_path, "")

    conn =
      start_supervised!(
        {Conn,
         cmd: ["/bin/sh", "-c", "exit 17"],
         subscriber: self(),
         harness_process_launch_id: row.launch_id,
         harness_process_direct_launcher: false}
      )

    assert_receive {:acp_exit, 17}, 2_000
    before = System.monotonic_time(:millisecond)

    assert {:error, {:launch_identity_failed, _, {:launcher_exited, 17, _}}} =
             HarnessProcess.capture_identity(ctx.db, row.launch_id, 5_000, conn)

    assert System.monotonic_time(:millisecond) - before < 2_000
    assert {:error, _} = settle(ctx, row, Conn.launch_exit(conn, 100))
    assert HarnessProcess.fenced?(ctx.db, @key)
  end

  test "terminal record settles exactly once and preserves the prior error", ctx do
    {row, _} = prepare(ctx)
    File.write!(row.identity_path, "")
    terminal(row)
    assert {:error, failure} = HarnessProcess.capture_identity(ctx.db, row.launch_id, 30)
    assert {:ok, %{proof: :terminal_pre_identity}} = settle(ctx, row)
    assert [%{resolved_at: at, last_error: error}] = HarnessProcess.list(ctx.db)
    assert is_integer(at)
    assert error == inspect(failure)
    assert :already_resolved = settle(ctx, row)
    refute File.exists?(row.identity_path)
    refute HarnessProcess.fenced?(ctx.db, @key)

    assert {:ok, [[detail]]} =
             DB.query(
               ctx.db,
               "SELECT detail FROM lifecycle_events WHERE kind='harness_launch_settled'"
             )

    assert detail =~ row.launch_id
    assert detail =~ "fixture-operator"
  end

  test "contradictory exit or wrong key refuses without any change", ctx do
    {row, _} = prepare(ctx)
    terminal(row)
    before = HarnessProcess.list(ctx.db)

    assert {:error, :launcher_exit_mismatch} =
             settle(ctx, row, %{launch_id: row.launch_id, status: 2})

    assert {:error, :adapter_key_mismatch} =
             HarnessProcess.settle(ctx.db, row.launch_id, "other", "fixture")

    assert HarnessProcess.list(ctx.db) == before
    assert File.exists?(row.identity_path <> ".failed")
  end

  test "missing identity without observed launcher exit stays fenced and can still launch", ctx do
    {row, options} = prepare(ctx)
    assert {:error, _} = settle(ctx, row)
    refute File.exists?(row.identity_path)
    [exe | args] = options[:cmd]
    assert {_, 0} = System.cmd(exe, args)
    assert {:ok, %{proof: :process_group_absent}} = settle(ctx, row)
  end

  test "only direct local launcher exit plus absence of both files proves never started", ctx do
    {row, _} = prepare(ctx)
    receipt = %{launch_id: row.launch_id, status: 1, direct_launcher: true}
    File.write!(row.identity_path <> ".authority", "retained")
    assert {:error, _} = settle(ctx, row, receipt)
    assert File.read!(row.identity_path <> ".authority") == "retained"
    File.rm!(row.identity_path <> ".authority")
    assert {:error, _} = settle(ctx, row, %{receipt | direct_launcher: false})
    assert {:ok, %{proof: :launcher_exited_without_start}} = settle(ctx, row, receipt)
  end

  test "scheduled reconcile settles a kill_failed launch that never started", ctx do
    {row, _} = prepare(ctx)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE harness_processes SET state='kill_failed' WHERE launchId=?1", [
        row.launch_id
      ])

    assert HarnessProcess.fenced?(ctx.db, @key)
    assert {:ok, _} = HarnessProcess.reconcile_failed_parks(ctx.db)
    assert [%{resolved_at: at}] = HarnessProcess.list(ctx.db)
    assert is_integer(at)
    refute HarnessProcess.fenced?(ctx.db, @key)
  end

  test "scheduled reconcile settles a never-started satellite launch and keeps a started one",
       ctx do
    {row, _} = prepare(ctx)

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET state='kill_failed', ssh='fixture' WHERE launchId=?1",
        [row.launch_id]
      )

    original_path = System.fetch_env!("PATH")
    on_exit(fn -> System.put_env("PATH", original_path) end)
    fake_ssh = Path.join(ctx.tmp, "ssh")

    File.write!(
      fake_ssh,
      "#!/bin/sh\necho 'cat: no such: No such file or directory'\nexit 1\n"
    )

    File.chmod!(fake_ssh, 0o755)
    System.put_env("PATH", ctx.tmp <> ":" <> original_path)

    assert {:ok, _} = HarnessProcess.reconcile_failed_parks(ctx.db)
    assert [%{resolved_at: at}] = HarnessProcess.list(ctx.db)
    assert is_integer(at)
    refute HarnessProcess.fenced?(ctx.db, @key)
  end

  test "scheduled reconcile does not settle a kill_failed launch whose identity file exists",
       ctx do
    {row, _} = prepare(ctx)
    File.write!(row.identity_path, "")

    {:ok, _} =
      DB.query(ctx.db, "UPDATE harness_processes SET state='kill_failed' WHERE launchId=?1", [
        row.launch_id
      ])

    assert {:ok, _} = HarnessProcess.reconcile_failed_parks(ctx.db)
    assert [%{resolved_at: nil}] = HarnessProcess.list(ctx.db)
    assert HarnessProcess.fenced?(ctx.db, @key)
  end

  test "boot identity is inserted before spawn and failure refuses before a row or fence", ctx do
    assert_raise RuntimeError, ~r/preparation failed.*fixture-host.*boot_identity/, fn ->
      prepare(ctx, process_helper: System.find_executable("false"))
    end

    assert HarnessProcess.list(ctx.db) == []
    refute HarnessProcess.fenced?(ctx.db, @key)
    {row, _} = prepare(ctx)
    assert {:ok, boot} = HarnessProcess.local_boot_identity(row)
    assert row.preparation_boot_identity == boot
    refute File.exists?(row.identity_path)
  end

  test "local reboot proof handles absent and empty identity through both recovery routes", ctx do
    for content <- [:absent, ""] do
      {row, _} = prepare(ctx)
      if is_binary(content), do: File.write!(row.identity_path, content)
      assert {:error, _} = settle(ctx, row)

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE harness_processes SET preparationBootIdentity='previous-boot' WHERE launchId=?1",
          [row.launch_id]
        )

      if content == :absent do
        assert {:ok, %{proof: :reboot_since_preparation}} = settle(ctx, row)
      else
        assert :ok = HarnessProcess.reconcile(ctx.db)
      end

      refute HarnessProcess.fenced?(ctx.db, @key)
    end
  end

  test "legacy null preparation identity is not reboot proof", ctx do
    {row, _} = prepare(ctx)

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET preparationBootIdentity=NULL WHERE launchId=?1",
        [row.launch_id]
      )

    assert {:error, _} = settle(ctx, row)
    assert HarnessProcess.fenced?(ctx.db, @key)
  end

  test "a remote launch is never reboot proof", ctx do
    {row, _} =
      prepare(ctx,
        cmd: ["ssh", "remote.invalid", "claude", "acp"],
        process_ssh: "remote.invalid",
        process_helper: "/satellite/bin/tightbeam",
        process_identity_dir: "/satellite/tmp"
      )

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET preparationBootIdentity='previous-boot' WHERE launchId=?1",
        [row.launch_id]
      )

    assert {:error, _} = settle(ctx, row)
    assert HarnessProcess.fenced?(ctx.db, @key)
  end

  test "a persistence fault rolls the row fence and lifecycle event back together", ctx do
    {row, _} = prepare(ctx)
    terminal(row)
    HarnessProcess.begin_park(ctx.db, @key)
    before = HarnessProcess.list(ctx.db)

    :ok =
      DB.execute(
        ctx.db,
        "CREATE TRIGGER fail_settlement BEFORE INSERT ON lifecycle_events WHEN NEW.kind='harness_launch_settled' BEGIN SELECT RAISE(ABORT,'injected persistence fault'); END"
      )

    assert {:error, {:settlement_persistence_failed, _}} = settle(ctx, row)
    assert HarnessProcess.list(ctx.db) == before
    assert HarnessProcess.parked?(ctx.db, @key)
    assert File.exists?(row.identity_path <> ".failed")
  end

  test "successor blocks stale recovery and concurrent ordinary launches admit one row", ctx do
    {row, _} = prepare(ctx)
    terminal(row)
    assert {:ok, _} = settle(ctx, row)

    results =
      1..2
      |> Enum.map(fn _ ->
        Task.async(fn ->
          try do
            prepare(ctx)
            :created
          rescue
            RuntimeError -> :fenced
          end
        end)
      end)
      |> Enum.map(&Task.await/1)

    assert Enum.sort(results) == [:created, :fenced]
    assert :already_resolved = settle(ctx, row)
    assert length(HarnessProcess.list(ctx.db)) == 2
    assert HarnessProcess.fenced?(ctx.db, @key)
  end

  test "a fence write during proof commits at once and settlement detects the new instance",
       ctx do
    for existing? <- [true, false] do
      {row, _} = prepare(ctx)
      File.write!(row.identity_path, "")
      if existing?, do: HarnessProcess.begin_park(ctx.db, @key)

      {:ok, old_fence} =
        DB.query(ctx.db, "SELECT requestedAt FROM harness_park_fences WHERE adapterKey=?1", [
          @key_name
        ])

      at =
        case old_fence do
          [[at]] -> at
          [] -> 123
        end

      signal = Path.join(ctx.tmp, "proof-#{row.launch_id}")
      release = signal <> ".release"
      helper = signal <> ".sh"

      File.write!(
        helper,
        "#!/bin/sh\necho observed > '#{signal}'\ni=0; while [ ! -f '#{release}' ] && [ $i -lt 200 ]; do sleep 0.01; i=$((i+1)); done\necho after-reboot\n"
      )

      File.chmod!(helper, 0o755)

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE harness_processes SET helperPath=?2,preparationBootIdentity='before-reboot' WHERE launchId=?1",
          [row.launch_id, helper]
        )

      recovery = Task.async(fn -> settle(ctx, row) end)
      assert eventually(fn -> File.exists?(signal) end)
      assert File.read!(signal) == "observed\n"

      # Replace the fence with an identical-content row while the proof probe
      # still runs: the write must commit immediately, not wait on the probe.
      replacement = "replacement-#{row.launch_id}"

      {:ok, _} =
        DB.transaction(ctx.db, fn txn ->
          DB.Txn.q(txn, "DELETE FROM harness_park_fences WHERE adapterKey=?1", [@key_name])

          DB.Txn.q(
            txn,
            "INSERT INTO harness_park_fences(adapterKey,requestedAt,generation) VALUES(?1,?2,?3)",
            [@key_name, at, replacement]
          )
        end)

      refute File.exists?(release)
      File.write!(release, "continue\n")

      # Settlement detects the instance change even with equal contents,
      # changes nothing, and names the failed guard. The launch stays
      # unresolved and the replacement fence is left intact.
      assert {:error, :fence_changed_since_observation} = Task.await(recovery)

      assert [%{launch_id: launch_id}] =
               Enum.filter(HarnessProcess.list(ctx.db), &is_nil(&1.resolved_at))

      assert launch_id == row.launch_id

      assert {:ok, [[^at, ^replacement]]} =
               DB.query(
                 ctx.db,
                 "SELECT requestedAt, generation FROM harness_park_fences WHERE adapterKey=?1",
                 [@key_name]
               )

      # A retry observes the current fence instance, proves the reboot again
      # and settles, releasing the fence once no unresolved launch remains.
      assert {:ok, %{proof: :reboot_since_preparation}} = settle(ctx, row)
      refute HarnessProcess.fenced?(ctx.db, @key)
    end
  end

  test "unproved crash cleanup never calls the signal helper or touches an unrelated process",
       ctx do
    helper = Path.join(ctx.tmp, "observed-helper")
    calls = helper <> ".calls"

    File.write!(
      helper,
      "#!/bin/sh\necho \"$1\" >> '#{calls}'\n[ \"$1\" = boot-identity ] && echo fixture-boot\nexit 0\n"
    )

    File.chmod!(helper, 0o755)
    {row, _} = prepare(ctx, process_helper: helper)
    File.write!(row.identity_path, "")

    unrelated =
      Port.open({:spawn_executable, ~c"/bin/sh"}, [
        :binary,
        :exit_status,
        {:args, ["-c", "read value", row.launch_id]}
      ])

    Application.put_env(:tightbeam, :harness_process_identity_wait_ms, 0)
    assert {:error, _} = HarnessProcess.settle_proven_dead(ctx.db, @key)
    assert {:error, _} = HarnessProcess.park(ctx.db, row)
    assert {:error, _} = settle(ctx, row)
    assert [%{resolved_at: nil}] = HarnessProcess.list(ctx.db)
    assert HarnessProcess.fenced?(ctx.db, @key)
    refute File.read!(calls) =~ "harness-group"
    assert Port.info(unrelated, :os_pid) != nil
    Port.command(unrelated, "done\n")
    assert_receive {^unrelated, {:exit_status, 0}}, 2_000
  end
end
