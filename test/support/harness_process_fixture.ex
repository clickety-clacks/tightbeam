defmodule Tightbeam.HarnessProcessFixture do
  @moduledoc false
  import ExUnit.Assertions
  import Tightbeam.TestCase, only: [ensure_all_schemas: 1]
  alias Tightbeam.{AdapterCoordinator, DB, EventLog, HarnessProcess, HarnessProcessCensus}
  @helper Path.expand("../../cli/target/release/tightbeam", __DIR__)
  @absent_local_pid 999_999_999
  @fake_adapter ~S"""
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\n");
  rl.on("line", (line) => {
    const m = JSON.parse(line);
    if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1 } });
  });
  """

  def run!(tmp, scenario) do
    %{executable: executable, args: args, env: env} =
      Tightbeam.GuardRuntimeFixture.prepare!(tmp, "harness_process_runtime.exs")

    {output, status} =
      System.cmd(executable, args ++ [Integer.to_string(scenario)],
        env: env,
        stderr_to_stdout: true
      )

    File.write!(Path.join(tmp, "runtime.log"), output)
    assert status == 0, output
    assert output =~ "harness-process-case: #{scenario}: ok"
  end

  def run_case!(scenario, base) do
    test_dir = Path.join(base, "harness-process-#{System.pid()}-1")
    assert File.exists?(@helper)

    {:ok, db} =
      DB.start_link(path: Path.join(base, "state.db"), name: nil, guard_inputs: [])

    File.mkdir_p!(test_dir)

    {:ok, fixtures} = Supervisor.start_link([], strategy: :one_for_one)
    Process.put({__MODULE__, :supervisor}, fixtures)
    Process.put({__MODULE__, :on_exit}, [])
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    start_supervised!({Tightbeam.RailEpisodes, name: Tightbeam.RailEpisodes})
    start_supervised!({Tightbeam.TurnObservations, name: Tightbeam.TurnObservations})
    Tightbeam.Rules.load!(Path.join(base, "absent-rules"), [])

    try do
      :ok = ensure_all_schemas(db)
      :ok = DB.assert_base_admitted!(db, base)
      scenario(scenario, %{db: db, sup: sup, test_dir: test_dir})
    after
      if Process.alive?(fixtures), do: Supervisor.stop(fixtures)

      try do
        assert :ok = kill_fixture_groups(test_dir)
        for callback <- Process.get({__MODULE__, :on_exit}, []), do: callback.()
      after
        if Process.alive?(db), do: GenServer.stop(db)
      end
    end

    {:ok, cleanup_db} =
      DB.start_link(path: Path.join(base, "state.db"), name: nil, guard_inputs: [])

    try do
      :ok = DB.assert_base_admitted!(cleanup_db, base)

      HarnessProcess.list(cleanup_db)
      |> Enum.filter(&is_integer(&1.resolved_at))
      |> Enum.each(&File.rm(&1.identity_path))

      assert HarnessProcessCensus.capture_for_root(test_dir).count == 0
    after
      GenServer.stop(cleanup_db)
    end

    IO.puts("harness-process-case: #{scenario}: ok")
  end

  defp start_supervised!(child) do
    {:ok, pid} = Supervisor.start_child(Process.get({__MODULE__, :supervisor}), child)
    pid
  end

  defp on_exit(callback) do
    Process.put({__MODULE__, :on_exit}, [callback | Process.get({__MODULE__, :on_exit}, [])])
    :ok
  end

  defp scenario(0, _ctx) do
    assert {:ok, path} = HarnessProcess.resolve_executable_for_test("sh")
    assert String.starts_with?(path, "/"), "must resolve to a real path, got: #{path}"
    assert File.exists?(path)
  end

  defp scenario(1, _ctx) do
    assert {:ok, "/bin/sh"} = HarnessProcess.resolve_executable_for_test("/bin/sh")
    assert :error = HarnessProcess.resolve_executable_for_test("/nonexistent/tb-probe")
  end

  defp scenario(2, _ctx) do
    assert :error = HarnessProcess.resolve_executable_for_test("tightbeam-no-such-binary")
  end

  defp scenario(3, _ctx) do
    old_db = :"old_harness_process_db_#{System.unique_integer([:positive])}"

    start_supervised!(Supervisor.child_spec({DB, path: ":memory:", name: old_db}, id: old_db))

    :ok =
      DB.execute(old_db, """
      CREATE TABLE harness_processes (
        launchId TEXT PRIMARY KEY,
        adapterKey TEXT NOT NULL,
        state TEXT NOT NULL
      )
      """)

    assert_raise DB.Error,
                 ~r/pre-release harness_processes shape.*not upgraded by design.*Reset the database/,
                 fn -> HarnessProcess.ensure_schema(old_db) end

    assert {:ok, [[0]]} =
             DB.query(
               old_db,
               "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'harness_park_fences'"
             )
  end

  defp scenario(4, ctx) do
    path = Path.join(ctx.test_dir, "adapter.js")
    File.write!(path, @fake_adapter)
    key = {:claude, "shared", "testhost"}

    coordinator =
      start_supervised!({
        AdapterCoordinator,
        # Wait bound, not the subject: 50ms was enough for the fake adapter to
        # exit gracefully on quiet hosts and NOT on a loaded CI runner, where
        # the park killed it and the row read "killed" (run 30941227365). The
        # graceful path exits promptly; this only bounds a genuinely-slow one.
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            stderr_path: Path.join(ctx.test_dir, "adapter.stderr"),
            process_identity_dir: ctx.test_dir,
            process_helper: @helper
          ]
        end,
        park_grace_ms: 5_000,
        db: ctx.db,
        name: :identity_integration_coordinator
      })

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    assert Process.alive?(adapter)

    assert eventually(fn ->
             match?(
               [%{state: "running", os_pid: pid, process_group_id: pid}],
               AdapterCoordinator.harness_processes(coordinator)
             )
           end)

    assert :ok = AdapterCoordinator.close_adapter(coordinator, key)

    assert [
             %{
               state: "closed_gracefully",
               resolved_at: resolved_at,
               identity_path: identity_path
             }
           ] =
             AdapterCoordinator.harness_processes(coordinator)

    assert is_integer(resolved_at)
    refute File.exists?(identity_path)
    refute File.exists?(identity_path <> ".authority")
  end

  defp scenario(5, ctx) do
    {_port, row} = launch_stubborn(ctx, {:codex, "shared", "testhost"})

    assert row.state == "running"
    assert :ok = HarnessProcess.reconcile(ctx.db)
    assert [%{state: "killed"}] = HarnessProcess.list(ctx.db)
    refute File.exists?(row.identity_path)
    refute File.exists?(row.identity_path <> ".authority")
  end

  defp scenario(6, ctx) do
    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: ["ssh", "-o", "BatchMode=yes", "worker", "exec", "env", "A=B", "adapter"],
          process_ssh: "worker",
          process_helper: "/srv/tightbeam/bin/tightbeam",
          process_identity_dir: "/srv/tightbeam"
        ],
        ctx.db,
        {:claude, "shared", "worker"}
      )

    assert [
             "ssh",
             "-o",
             "BatchMode=yes",
             "worker",
             "exec",
             "/srv/tightbeam/bin/tightbeam",
             "harness-exec",
             identity_path,
             launch_id,
             "--",
             "env",
             "A=B",
             "adapter"
           ] = Keyword.fetch!(opts, :cmd)

    assert identity_path =~ "/harness-processes/"
    assert is_binary(launch_id)
  end

  defp scenario(7, ctx) do
    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: [System.find_executable("false")],
          stderr_path: Path.join(ctx.test_dir, "resolved-capture.stderr"),
          process_helper: @helper
        ],
        ctx.db,
        {:claude, "shared", "testhost"}
      )

    launch_id = Keyword.fetch!(opts, :harness_process_launch_id)
    [row] = HarnessProcess.list(ctx.db)
    # Forged identities MUST carry an unallocatable pgid: teardown raw-kills
    # every identity-recorded group it discovers, and 999999123 exceeds every
    # OS pid ceiling (macOS ~99998, linux default 4194304), so the kill is
    # ESRCH by construction and can never reach a real process. Never forge a
    # low number here.
    File.write!(row.identity_path, "999999123\t999999123\t0\t0\tboot-marker\t#{launch_id}\n")

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        UPDATE harness_processes
           SET state = 'exited', resolvedAt = 42, lastError = 'terminal'
         WHERE launchId = ?1
        """,
        [launch_id]
      )

    [resolved] = HarnessProcess.list(ctx.db)
    assert :ok = HarnessProcess.capture_identity(ctx.db, launch_id)
    assert HarnessProcess.list(ctx.db) == [resolved]
  end

  defp scenario(8, ctx) do
    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: [System.find_executable("false")],
          stderr_path: Path.join(ctx.test_dir, "unbounded-capture.stderr"),
          process_helper: @helper
        ],
        ctx.db,
        {:claude, "shared", "testhost"}
      )

    launch_id = Keyword.fetch!(opts, :harness_process_launch_id)
    [row] = HarnessProcess.list(ctx.db)
    # See the forged-pgid note above: 999999123 is unallocatable by construction.
    File.write!(row.identity_path, "999999123\t999999123\t0\t0\tboot-marker\t#{launch_id}\n")

    assert_raise FunctionClauseError, fn ->
      HarnessProcess.capture_identity(ctx.db, launch_id, :infinity)
    end
  end

  defp scenario(9, ctx) do
    {_port, row} = launch_stubborn(ctx, {:claude, "shared", "testhost"})
    assert {:ok, fenced} = HarnessProcess.begin_park(ctx.db, {:claude, "shared", "testhost"})
    failing_helper = System.find_executable("false")

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET helperPath = ?2 WHERE launchId = ?1",
        [row.launch_id, failing_helper]
      )

    fenced = %{fenced | helper_path: failing_helper}

    assert {:error, {:kill_failed, {:sigkill_not_delivered, 1, ""}}} =
             HarnessProcess.park(ctx.db, fenced)

    assert HarnessProcess.fenced?(ctx.db, {:claude, "shared", "testhost"})
    assert [%{state: "kill_failed"}] = HarnessProcess.list(ctx.db)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE harness_processes SET helperPath = ?2 WHERE launchId = ?1", [
        row.launch_id,
        @helper
      ])

    assert :ok = HarnessProcess.reconcile(ctx.db)
    assert [%{state: "killed"}] = HarnessProcess.list(ctx.db)
    refute HarnessProcess.fenced?(ctx.db, {:claude, "shared", "testhost"})
  end

  defp scenario(10, ctx) do
    {_port, row} = launch_stubborn(ctx, {:claude, "shared", "testhost"})
    hanging = grouped_helper(ctx, "hanging-helper", "exec sleep 30")
    Application.put_env(:tightbeam, :harness_process_command_timeout_ms, 50)

    assert {:ok, fenced} = HarnessProcess.begin_park(ctx.db, {:claude, "shared", "testhost"})

    {:ok, _} =
      DB.query(ctx.db, "UPDATE harness_processes SET helperPath = ?2 WHERE launchId = ?1", [
        row.launch_id,
        hanging
      ])

    fenced = %{fenced | helper_path: hanging}

    assert {:error, {:kill_failed, :sigkill_delivery_unconfirmed}} =
             HarnessProcess.park(ctx.db, fenced)

    assert HarnessProcess.fenced?(ctx.db, {:claude, "shared", "testhost"})
    assert [%{state: "kill_failed", resolved_at: nil}] = HarnessProcess.list(ctx.db)
  end

  defp scenario(11, ctx) do
    {_port, row} = launch_stubborn(ctx, {:claude, "shared", "testhost"})
    noisy = grouped_helper(ctx, "noisy-helper", "while :; do printf x; done")
    Application.put_env(:tightbeam, :harness_process_command_timeout_ms, 50)

    assert {:ok, fenced} = HarnessProcess.begin_park(ctx.db, {:claude, "shared", "testhost"})

    {:ok, _} =
      DB.query(ctx.db, "UPDATE harness_processes SET helperPath = ?2 WHERE launchId = ?1", [
        row.launch_id,
        noisy
      ])

    started_at = System.monotonic_time(:millisecond)

    assert {:error, {:kill_failed, :sigkill_delivery_unconfirmed}} =
             HarnessProcess.park(ctx.db, %{fenced | helper_path: noisy})

    assert System.monotonic_time(:millisecond) - started_at < 1_000

    assert eventually(fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count >= 2 end)
    assert :ok = kill_fixture_groups(ctx.test_dir)
    assert eventually(fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0 end)
  end

  defp scenario(12, ctx) do
    {_port, _row} = launch_stubborn(ctx, {:claude, "shared", "testhost"})

    assert HarnessProcess.fenced?(ctx.db, {:claude, "shared", "testhost"})

    assert_raise RuntimeError, ~r/adapter park in progress/, fn ->
      HarnessProcess.prepare_launch(
        [
          cmd: [System.find_executable("false")],
          stderr_path: Path.join(ctx.test_dir, "replacement.stderr"),
          process_helper: @helper
        ],
        ctx.db,
        {:claude, "shared", "testhost"}
      )
    end
  end

  defp scenario(13, ctx) do
    for {launch_id, sequence} <- [{"zz_old", 1}, {"aa_new", 2}] do
      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO harness_processes
            (launchId, adapterKey, harness, preset, host, helperPath, identityPath,
             launchSequence, state, createdAt)
          VALUES (?1, 'claude:shared@testhost', 'claude', 'shared', 'testhost',
                  ?2, ?3, ?4, 'launching', 100)
          """,
          [launch_id, @helper, Path.join(ctx.test_dir, launch_id <> ".identity"), sequence]
        )
    end

    assert {:ok, %{launch_id: "aa_new", state: "park_requested"}} =
             HarnessProcess.begin_park(ctx.db, {:claude, "shared", "testhost"})
  end

  defp scenario(14, ctx) do
    key = {:codex, "shared", "testhost"}

    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: ["sh", "-c", "trap '' HUP TERM; while :; do sleep 1; done"],
          stderr_path: Path.join(ctx.test_dir, "delayed.stderr"),
          process_helper: @helper
        ],
        ctx.db,
        key
      )

    owner = self()

    launcher =
      Task.async(fn ->
        Process.sleep(100)
        [executable | args] = Keyword.fetch!(opts, :cmd)
        port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, {:args, args}])
        send(owner, {:delayed_port, port})

        receive do
          :done -> :ok
        end
      end)

    assert :ok = HarnessProcess.reconcile(ctx.db)
    assert_receive {:delayed_port, _port}
    assert [%{state: "killed"}] = HarnessProcess.list(ctx.db)
    send(launcher.pid, :done)
    assert Task.await(launcher) == :ok
  end

  defp scenario(15, ctx) do
    key = {:codex, "shared", "testhost"}

    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, key)
    assert HarnessProcess.fenced?(ctx.db, key)

    assert :ok = HarnessProcess.reconcile(ctx.db)
    refute HarnessProcess.fenced?(ctx.db, key)
    retry_key = {:claude, "shared", "retry-testhost"}
    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, retry_key)
    assert HarnessProcess.fenced?(ctx.db, retry_key)
    close_key = {:claude, "shared", "closing-testhost"}
    assert {:ok, :no_launch} = HarnessProcess.begin_close(ctx.db, close_key)

    assert {:ok, ["claude:shared@retry-testhost"]} =
             HarnessProcess.reconcile_failed_parks(ctx.db)

    refute HarnessProcess.fenced?(ctx.db, retry_key)
    assert HarnessProcess.fenced?(ctx.db, close_key)
    assert :ok = HarnessProcess.finish_close(ctx.db, close_key, :no_launch, :ok)
    refute HarnessProcess.fenced?(ctx.db, close_key)
  end

  defp scenario(16, ctx) do
    key = {:claude, "shared", "testhost"}
    {_port, row} = launch_stubborn(ctx, key)

    assert :ok = HarnessProcess.reconcile_key(ctx.db, key)
    assert [%{state: "exited", kill_sent_at: sent_at}] = HarnessProcess.list(ctx.db)
    assert is_integer(sent_at)
    assert row.process_group_id > 0
  end

  defp scenario(17, ctx) do
    fixture_path =
      Path.expand("../fixtures/harness_process/dead_missing_identity_repair.json", __DIR__)

    rows = fixture_path |> File.read!() |> JSON.decode!()
    prior_identity_wait = Application.get_env(:tightbeam, :harness_process_identity_wait_ms)
    Application.put_env(:tightbeam, :harness_process_identity_wait_ms, 0)

    on_exit(fn ->
      if prior_identity_wait,
        do:
          Application.put_env(
            :tightbeam,
            :harness_process_identity_wait_ms,
            prior_identity_wait
          ),
        else: Application.delete_env(:tightbeam, :harness_process_identity_wait_ms)
    end)

    for fixture <- rows do
      [harness, preset, host] = String.split(fixture["adapter_key"], ~r/[:@]/)
      key = {String.to_existing_atom(harness), preset, host}
      identity_path = Path.join(ctx.test_dir, fixture["launch_id"] <> ".identity")

      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO harness_processes
            (launchId, adapterKey, harness, preset, host, helperPath, identityPath,
             launchSequence, osPid, state, createdAt, killAttemptedAt, lastError)
          VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 'kill_failed', 1, ?10,
                  'identity material unavailable')
          """,
          [
            fixture["launch_id"],
            fixture["adapter_key"],
            harness,
            preset,
            host,
            @helper,
            identity_path,
            fixture["launch_sequence"],
            fixture["recorded_pid"],
            fixture["kill_attempted_at"]
          ]
        )

      assert {:error, {:kill_failed, _}} = HarnessProcess.settle_proven_dead(ctx.db, key)
      assert HarnessProcess.fenced?(ctx.db, key)
      unresolved = Enum.find(HarnessProcess.list(ctx.db), &(&1.launch_id == fixture["launch_id"]))
      assert unresolved.resolved_at == nil
      assert unresolved.os_pid == fixture["recorded_pid"]
      assert unresolved.kill_attempted_at == fixture["kill_attempted_at"]
      assert unresolved.kill_sent_at == fixture["kill_sent_at"]
      assert unresolved.last_error == "identity material unavailable"
    end
  end

  defp scenario(18, ctx) do
    key = {:claude, "shared", "testhost"}
    {_port, row} = launch_stubborn(ctx, key)
    refusing_helper = Path.join(ctx.test_dir, "refusing-helper")

    File.write!(
      refusing_helper,
      "#!/bin/sh\necho 'harness cleanup incomplete: harness session leader disappeared during cleanup' >&2\nexit 1\n"
    )

    File.chmod!(refusing_helper, 0o755)

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET helperPath = ?2 WHERE launchId = ?1",
        [row.launch_id, refusing_helper]
      )

    assert {:error,
            {:kill_failed,
             {:signal_refused,
              "harness cleanup incomplete: harness session leader disappeared during cleanup"}}} =
             HarnessProcess.reconcile_key(ctx.db, key)

    assert [
             %{
               state: "kill_failed",
               kill_attempted_at: attempted_at,
               kill_sent_at: nil,
               resolved_at: nil
             }
           ] = HarnessProcess.list(ctx.db)

    assert is_integer(attempted_at)
    assert HarnessProcess.fenced?(ctx.db, key)
  end

  defp scenario(19, ctx) do
    key = {:claude, "shared", "testhost"}
    {_port, row} = launch_stubborn(ctx, key)
    gate_dir = Path.join(ctx.test_dir, "reconcile-race")
    racing_helper = Path.join(ctx.test_dir, "racing-helper")
    File.mkdir_p!(gate_dir)

    File.write!(
      racing_helper,
      """
      #!/bin/sh
      # The reconciler asks for the current boot identity before it kills;
      # that call is not part of this race's choreography — pass it through.
      case "$1" in boot-identity|harness-check) exec #{@helper} "$@" ;; esac
      if mkdir #{gate_dir}/first 2>/dev/null; then
        touch #{gate_dir}/first-started
        while [ ! -f #{gate_dir}/release-first ]; do sleep 0.01; done
        exec #{@helper} "$@"
      else
        touch #{gate_dir}/second-started
        while [ -e "$3" ]; do sleep 0.01; done
        exec #{@helper} "$@"
      fi
      """
    )

    File.chmod!(racing_helper, 0o755)

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET helperPath = ?2 WHERE launchId = ?1",
        [row.launch_id, racing_helper]
      )

    first = Task.async(fn -> HarnessProcess.reconcile_key(ctx.db, key) end)
    assert eventually(fn -> File.exists?(Path.join(gate_dir, "first-started")) end)

    second = Task.async(fn -> HarnessProcess.reconcile_key(ctx.db, key) end)
    assert eventually(fn -> File.exists?(Path.join(gate_dir, "second-started")) end)
    File.touch!(Path.join(gate_dir, "release-first"))

    assert Task.await(first) == :ok
    assert Task.await(second) == :already_resolved

    assert [%{state: "exited", resolved_at: resolved_at, last_error: nil}] =
             HarnessProcess.list(ctx.db)

    assert is_integer(resolved_at)
    refute File.exists?(row.identity_path)
    refute HarnessProcess.fenced?(ctx.db, key)
  end

  defp scenario(20, ctx) do
    path = Path.join(ctx.test_dir, "planned-close-adapter.js")
    File.write!(path, @fake_adapter)
    key = {:claude, "shared", "testhost"}

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             stderr_path: Path.join(ctx.test_dir, "planned-close.stderr"),
             process_identity_dir: ctx.test_dir,
             process_helper: @helper
           ]
         end,
         park_grace_ms: 50,
         db: ctx.db,
         name: :failed_planned_close_coordinator}
      )

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    assert Process.alive?(adapter)

    assert eventually(fn ->
             match?([%{state: "running"}], AdapterCoordinator.harness_processes(coordinator))
           end)

    [%{launch_id: launch_id}] = AdapterCoordinator.harness_processes(coordinator)

    # A GENUINE cannot-identify (a corrupted identity file the signal helper
    # refuses to act on). This test once faked the row's bootIdentity, but a
    # recorded-boot mismatch is now proof of a reboot orphan and RESOLVES —
    # reality cannot produce a row that disagrees with the file it was
    # captured from.
    identity_path = Path.join([ctx.test_dir, "harness-processes", launch_id <> ".identity"])
    File.write!(identity_path, "not\tan\tidentity\n")

    assert {:error, {:kill_failed, {:signal_refused, refusal}}} =
             AdapterCoordinator.close_adapter(coordinator, key)

    assert refusal =~ "identity"

    assert [%{state: "kill_failed", resolved_at: nil}] =
             AdapterCoordinator.harness_processes(coordinator)

    assert HarnessProcess.fenced?(ctx.db, key)
  end

  defp scenario(21, ctx) do
    # The whole schema: a death is now told to the sessions it halted.
    :ok = ensure_all_schemas(ctx.db)
    path = Path.join(ctx.test_dir, "failed-reconcile-adapter.js")
    File.write!(path, @fake_adapter)
    key = {:claude, "shared", "testhost"}
    owner = self()
    starts = :atomics.new(1, signed: false)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           attempt = :atomics.add_get(starts, 1, 1)
           send(owner, {:adapter_started, attempt})

           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             stderr_path: Path.join(ctx.test_dir, "failed-reconcile.stderr"),
             process_identity_dir: ctx.test_dir,
             process_helper: @helper
           ]
         end,
         backoff_base_ms: 500,
         db: ctx.db,
         name: :surviving_failed_reconcile_coordinator}
      )

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    assert_receive {:adapter_started, 1}

    assert eventually(fn ->
             match?([%{state: "running"}], AdapterCoordinator.harness_processes(coordinator))
           end)

    [%{launch_id: launch_id}] = AdapterCoordinator.harness_processes(coordinator)

    # A GENUINE cannot-identify: corrupt the identity file the signal helper
    # verifies before it will authorize a kill. With identity unproved and
    # termination unproved, every cleanup path fails closed: the launch stays
    # unresolved, its fence stays, and no successor may start until an
    # operator settles the launch with proof.
    identity_path = Path.join([ctx.test_dir, "harness-processes", launch_id <> ".identity"])
    File.write!(identity_path, "not	an	identity
")

    Process.exit(adapter, :kill)

    assert eventually(fn ->
             match?(
               [%{state: "kill_failed", resolved_at: nil}],
               AdapterCoordinator.harness_processes(coordinator)
             )
           end)

    assert eventually(fn ->
             match?(%{generation: 2, pid: nil}, :sys.get_state(coordinator).adapters[key])
           end)

    send(coordinator, {:restart_adapter, key, 2})
    send(coordinator, {:restart_adapter, key, 2})

    checkouts =
      for _ <- 1..4 do
        Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
      end

    assert [{:error, {:park_fenced, "claude:shared@testhost"}}] =
             checkouts
             |> Enum.map(&Task.await(&1, 2_000))
             |> Enum.uniq()

    refute_receive {:adapter_started, 2}, 700

    assert [failed] = HarnessProcess.list(ctx.db)
    assert failed.launch_id == launch_id
    assert failed.state == "kill_failed"
    assert failed.resolved_at == nil
    assert failed.last_error =~ "signal_refused"

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM harness_park_fences WHERE adapterKey = ?1",
               ["claude:shared@testhost"]
             )
  end

  defp scenario(22, ctx) do
    # The whole schema: a death is now told to the sessions it halted.
    :ok = ensure_all_schemas(ctx.db)
    path = Path.join(ctx.test_dir, "cleanup-failure-adapter.js")
    cleanup_failing_helper = Path.join(ctx.test_dir, "cleanup-failing-helper")
    File.write!(path, @fake_adapter)

    File.write!(
      cleanup_failing_helper,
      """
      #!/bin/sh
      #{@helper} "$@"
      status=$?
      # Sabotage ONLY the harness-group (kill/cleanup) mode: under harness-exec
      # $3 is the launch ULID, not a path, and mutating it litters the cwd with
      # <ULID>/residual directories (two were once committed by mistake).
      if [ "$status" -eq 0 ] && [ "$1" = "harness-group" ]; then
        rm -f "$3"
        mkdir "$3"
        touch "$3/residual"
      fi
      exit "$status"
      """
    )

    File.chmod!(cleanup_failing_helper, 0o755)
    key = {:claude, "shared", "testhost"}
    owner = self()
    starts = :atomics.new(1, signed: false)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           attempt = :atomics.add_get(starts, 1, 1)
           send(owner, {:adapter_started, attempt})

           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             stderr_path: Path.join(ctx.test_dir, "cleanup-failure.stderr"),
             process_identity_dir: ctx.test_dir,
             process_helper: if(attempt == 1, do: cleanup_failing_helper, else: @helper)
           ]
         end,
         backoff_base_ms: 1,
         db: ctx.db,
         name: :cleanup_failure_restart_coordinator}
      )

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    assert_receive {:adapter_started, 1}

    assert eventually(fn ->
             match?([%{state: "running"}], AdapterCoordinator.harness_processes(coordinator))
           end)

    # Reconciliation may settle the launch on a termination proof (probed via
    # harness-check, so the wrapper sabotage above never fires) or kill it
    # through the helper, depending on how fast the adapter process dies. A
    # directory at the terminal-record path makes identity removal fail on
    # both routes.
    [%{identity_path: identity_path}] = AdapterCoordinator.harness_processes(coordinator)
    File.mkdir!(identity_path <> ".failed")
    File.write!(Path.join(identity_path <> ".failed", "residual"), "")

    Process.exit(adapter, :kill)

    assert_receive {:adapter_started, 2}, 2_000

    assert eventually(fn ->
             case :sys.get_state(coordinator).adapters[key].pid do
               pid when is_pid(pid) -> Process.alive?(pid)
               _ -> false
             end
           end)

    assert eventually(fn ->
             Enum.any?(AdapterCoordinator.harness_processes(coordinator), &(&1.state == "exited"))
           end)

    resolved =
      Enum.find(AdapterCoordinator.harness_processes(coordinator), &(&1.state == "exited"))

    assert is_integer(resolved.resolved_at)
    assert resolved.last_error == nil

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM harness_park_fences WHERE adapterKey = ?1",
               ["claude:shared@testhost"]
             )

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "identity_remove_failed" and
               event.subject == "claude:shared@testhost"
           end)

    File.rm_rf!(resolved.identity_path)
  end

  defp scenario(23, ctx) do
    key = {:claude, "shared", "testhost"}
    owner = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn ^key ->
           send(owner, {:context_started, self()})

           receive do
             :release_context -> []
           end
         end,
         adapter_opts: fn _, _ ->
           send(owner, :adapter_started)
           []
         end,
         db: ctx.db,
         name: :pending_checkout_park_coordinator}
      )

    checkout = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive {:context_started, context_worker}
    assert :ok = AdapterCoordinator.close_adapter(coordinator, key)
    assert Task.await(checkout) == {:error, {:parked, "claude:shared@testhost"}}

    send(context_worker, :release_context)
    refute_receive :adapter_started
    refute HarnessProcess.fenced?(ctx.db, key)
  end

  defp scenario(24, ctx) do
    key = {:claude, "shared", "testhost"}

    _opts =
      HarnessProcess.prepare_launch(
        [
          cmd: [System.find_executable("false")],
          stderr_path: Path.join(ctx.test_dir, "unreadable-identity.stderr"),
          process_helper: @helper
        ],
        ctx.db,
        key
      )

    assert [%{identity_path: identity_path, os_pid: nil}] = HarnessProcess.list(ctx.db)
    File.write!(identity_path, "this names no process\n")
    on_exit(fn -> File.rm(identity_path) end)

    assert {:ok, %{state: "park_requested"}} = HarnessProcess.begin_park(ctx.db, key)
    owner = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           send(owner, :adapter_started)
           []
         end,
         db: ctx.db,
         name: :durable_fence_coordinator}
      )

    assert {:error, {:park_fenced, "claude:shared@testhost"}} =
             AdapterCoordinator.adapter_for(coordinator, key)

    refute_receive :adapter_started
    assert [%{state: "kill_failed"}] = AdapterCoordinator.harness_processes(coordinator)
  end

  defp scenario(25, ctx) do
    key = {:claude, "shared", "testhost"}

    HarnessProcess.prepare_launch(
      [
        cmd: [System.find_executable("false")],
        stderr_path: Path.join(ctx.test_dir, "never-launched.stderr"),
        process_helper: @helper
      ],
      ctx.db,
      key
    )

    assert [%{state: "launching", os_pid: nil, identity_path: identity_path}] =
             HarnessProcess.list(ctx.db)

    refute File.exists?(identity_path)

    assert :ok = HarnessProcess.reconcile(ctx.db)

    assert [%{state: "kill_failed", resolved_at: nil, last_error: error}] =
             HarnessProcess.list(ctx.db)

    assert error =~ "identity_unavailable"
    assert HarnessProcess.fenced?(ctx.db, key)
  end

  defp scenario(26, ctx) do
    key = {:claude, "shared", "testhost"}

    HarnessProcess.prepare_launch(
      [
        cmd: [System.find_executable("false")],
        stderr_path: Path.join(ctx.test_dir, "reboot-orphan.stderr"),
        process_helper: @helper
      ],
      ctx.db,
      key
    )

    assert [%{identity_path: identity_path, launch_id: launch_id}] =
             HarnessProcess.list(ctx.db)

    # The identity file exactly as the launcher writes it — pid, pgid, leader
    # start time, boot identity, launch id — but with a boot identity no running kernel has.
    File.mkdir_p!(Path.dirname(identity_path))
    File.write!(identity_path, "999999	999999	0	0	boot-that-ended	#{launch_id}
")

    assert :ok = HarnessProcess.reconcile(ctx.db)

    assert [%{state: "exited", last_error: nil, resolved_at: resolved_at}] =
             HarnessProcess.list(ctx.db)

    assert is_integer(resolved_at)
    refute HarnessProcess.fenced?(ctx.db, key)

    assert Enum.any?(
             EventLog.lifecycle_events(ctx.db),
             &(&1.kind == "harness_launch_settled" and
                 &1.subject == "claude:shared@testhost" and &1.detail =~ "identity_boot_ended")
           )
  end

  defp scenario(27, ctx) do
    key = {:claude, "shared", "testhost"}

    HarnessProcess.prepare_launch(
      [
        cmd: [System.find_executable("false")],
        stderr_path: Path.join(ctx.test_dir, "never-launched-reboot.stderr"),
        process_helper: @helper
      ],
      ctx.db,
      key
    )

    assert {:ok, %{state: "park_requested"}} = HarnessProcess.begin_park(ctx.db, key)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE harness_processes SET preparationBootIdentity='previous-boot'")

    owner = self()

    # The successor coordinator reconciles at init, exactly as the rebooted
    # gateway does.
    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           send(owner, :adapter_started)
           []
         end,
         db: ctx.db,
         name: :unlaunched_recovery_coordinator}
      )

    refute HarnessProcess.fenced?(ctx.db, key)
    assert [%{state: "exited"}] = AdapterCoordinator.harness_processes(coordinator)

    AdapterCoordinator.adapter_for(coordinator, key)
    assert_receive :adapter_started
  end

  defp scenario(28, ctx) do
    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: ["unused"],
          home: ctx.test_dir,
          stderr_path: Path.join(ctx.test_dir, "legacy-four-field.stderr"),
          process_identity_dir: ctx.test_dir,
          process_helper: @helper
        ],
        ctx.db,
        {:claude, "shared", "legacy-four-field"}
      )

    launch_id = Keyword.fetch!(opts, :harness_process_launch_id)
    [row] = HarnessProcess.list(ctx.db)
    File.write!(row.identity_path, "999999123\t999999123\tboot-marker\t#{launch_id}\n")

    assert {:error, {:launch_identity_failed, ^launch_id, {:identity_authority_unproved, _}}} =
             HarnessProcess.capture_identity(ctx.db, launch_id)

    assert [%{os_pid: nil, process_group_id: nil, resolved_at: nil}] = HarnessProcess.list(ctx.db)
    assert HarnessProcess.fenced?(ctx.db, {:claude, "shared", "legacy-four-field"})
  end

  defp scenario(29, ctx) do
    marker = Path.join(ctx.test_dir, "legacy-harness-group-entered")
    legacy_helper = Path.join(ctx.test_dir, "legacy-helper")

    File.write!(
      legacy_helper,
      """
      #!/bin/sh
      if [ "$1" = "boot-identity" ]; then
        echo boot-marker
        exit 0
      fi
      if [ "$1" = "harness-group" ]; then
        # The legacy binary requires the command plus exactly four arguments.
        # It reaches numeric killpg only after this argument-count gate.
        [ "$#" -eq 5 ] || exit 64
        touch "#{marker}"
        exit 0
      fi
      exit 64
      """
    )

    File.chmod!(legacy_helper, 0o755)
    key = {:claude, "shared", "legacy-helper-skew"}

    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: ["unused"],
          process_identity_dir: ctx.test_dir,
          process_helper: legacy_helper
        ],
        ctx.db,
        key
      )

    launch_id = Keyword.fetch!(opts, :harness_process_launch_id)
    [row] = HarnessProcess.list(ctx.db)
    File.write!(row.identity_path, "999999123\t999999123\tboot-marker\t#{launch_id}\n")

    assert {:error, {:launch_identity_failed, ^launch_id, {:identity_authority_unproved, _}}} =
             HarnessProcess.capture_identity(ctx.db, launch_id)

    refute File.exists?(row.identity_path <> ".authority")

    assert {:error, {:kill_failed, {:identity_authority_unproved, _}}} =
             HarnessProcess.reconcile_key(ctx.db, key)

    refute File.exists?(marker), "legacy helper reached its numeric group-signal body"

    assert [%{state: "kill_failed", resolved_at: nil, kill_sent_at: nil}] =
             HarnessProcess.list(ctx.db)

    assert HarnessProcess.fenced?(ctx.db, key)
  end

  defp scenario(32, ctx) do
    helper = Path.join(ctx.test_dir, "boot-unreadable-helper")

    File.write!(
      helper,
      """
      #!/bin/sh
      if [ "$1" = "boot-identity" ]; then
        echo "boot id source unreadable"
        exit 3
      fi
      exit 64
      """
    )

    File.chmod!(helper, 0o755)
    key = {:claude, "shared", "boot-unreadable"}

    assert_raise RuntimeError, ~r/boot_identity_unavailable.*boot id source unreadable/, fn ->
      HarnessProcess.prepare_launch(
        [cmd: ["unused"], process_identity_dir: ctx.test_dir, process_helper: helper],
        ctx.db,
        key
      )
    end

    assert HarnessProcess.list(ctx.db) == []
    refute HarnessProcess.fenced?(ctx.db, key)
  end

  defp scenario(33, ctx) do
    key = {:claude, "shared", "testhost"}
    parent = self()
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    task_sup = start_supervised!({Task.Supervisor, []})

    manager =
      start_supervised!(
        {Tightbeam.LaneManager,
         name: :failed_park_recovery_manager,
         db: ctx.db,
         lane_sup: ctx.sup,
         task_sup: task_sup,
         runner: fn turn ->
           send(parent, {:recovered_turn, turn.seq})
           {:ok, %{text: "done"}}
         end}
      )

    assert eventually(fn -> :sys.get_state(manager).park_recovery == nil end)

    :ok =
      DB.execute(ctx.db, """
      INSERT INTO sessions
        (sessionKey,displayName,ownerUserId,origin,spawnedBy,archetype,
         harness,provider,model,thinkingLevel,host,createdAt,updatedAt)
      VALUES ('parked-session','Parked','fixture','user:fixture','parked-session','default',
              'claude','anthropic','claude-sonnet-5','medium','testhost',1,1)
      """)

    script = Path.join(ctx.test_dir, "vanished-leader.js")

    File.write!(script, ~S"""
    const fs = require("node:fs");
    const path = require("node:path");
    const [mode, root] = process.argv.slice(2);
    if (mode === "leader") {
      const child = require("node:child_process").spawn(process.execPath,
        [__filename, "child", root], {stdio: "ignore"});
      child.unref();
      fs.writeFileSync(path.join(root, "child-pid"), String(child.pid));
      setInterval(() => {
        if (fs.existsSync(path.join(root, "leave-leader"))) process.exit(0);
      }, 10);
    } else {
      fs.writeFileSync(path.join(root, "child-ready"), "ready");
      setInterval(() => {
        if (fs.existsSync(path.join(root, "leave-child"))) process.exit(0);
      }, 10);
    }
    """)

    {port, row} =
      launch(
        ctx,
        key,
        [System.find_executable("node"), script, "leader", ctx.test_dir]
      )

    assert eventually(fn -> File.exists?(Path.join(ctx.test_dir, "child-ready")) end)
    child = File.read!(Path.join(ctx.test_dir, "child-pid"))
    File.touch!(Path.join(ctx.test_dir, "leave-leader"))
    assert_receive {^port, {:exit_status, 0}}, 5_000
    assert {:ok, parked} = HarnessProcess.begin_park(ctx.db, key)

    assert {:error, {:kill_failed, {:signal_refused, reason}}} =
             HarnessProcess.park(ctx.db, parked)

    assert reason =~ "group left unsignalled"
    serving_key = {:claude, "serving", "testhost"}
    {_serving_port, serving} = launch_stubborn(ctx, serving_key)
    assert :ok = Tightbeam.LaneManager.reconcile(manager)
    assert eventually(fn -> :sys.get_state(manager).park_recovery == nil end)
    assert HarnessProcess.parked?(ctx.db, key)
    assert {_, 0} = System.cmd("/bin/kill", ["-0", child], stderr_to_stdout: true)

    assert %{state: "kill_failed", resolved_at: nil, kill_sent_at: nil} =
             Enum.find(HarnessProcess.list(ctx.db), &(&1.launch_id == row.launch_id))

    assert %{state: "running", resolved_at: nil} =
             Enum.find(HarnessProcess.list(ctx.db), &(&1.launch_id == serving.launch_id))

    assert {_, 0} =
             System.cmd("/bin/kill", ["-0", Integer.to_string(serving.os_pid)],
               stderr_to_stdout: true
             )

    {:ok, seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "parked-session",
        message_id: "held-turn",
        origin: "user:fixture",
        prompt: "continue after cleanup"
      })

    assert :ok = Tightbeam.LaneManager.ensure_lane(manager, "parked-session")
    assert {:ok, [["queued"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
    refute_receive {:recovered_turn, _}, 100

    File.touch!(Path.join(ctx.test_dir, "leave-child"))

    assert eventually(fn ->
             elem(System.cmd("/bin/kill", ["-0", child], stderr_to_stdout: true), 1) != 0
           end)

    assert :ok = Tightbeam.LaneManager.reconcile(manager)
    assert eventually(fn -> not HarnessProcess.parked?(ctx.db, key) end)
    assert_receive {:recovered_turn, ^seq}, 5_000

    assert eventually(fn ->
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq]) ==
               {:ok, [["delivered"]]}
           end)

    assert Process.alive?(manager)

    assert %{launch_id: launch_id, state: "exited", resolved_at: resolved_at} =
             Enum.find(HarnessProcess.list(ctx.db), &(&1.launch_id == row.launch_id))

    assert launch_id == row.launch_id
    assert is_integer(resolved_at)

    assert Enum.any?(
             EventLog.lifecycle_events(ctx.db),
             &(&1.kind == "harness_failed_park_reconciled")
           )

    assert {:ok, serving_park} = HarnessProcess.begin_park(ctx.db, serving_key)
    assert :ok = HarnessProcess.park(ctx.db, serving_park)
    assert :ok = HarnessProcess.complete_park(ctx.db, serving_key)
  end

  defp scenario(30, ctx) do
    helper = grouped_helper(ctx, "boot-mismatch.sh", "while :; do sleep 60; done")
    {port, row} = launch(ctx, {:claude, "shared", "boot-mismatch"}, [helper])

    assert eventually(fn -> match?({^port, _}, {port, %{state: "running"}}) end)

    {output, exit} =
      System.cmd(
        @helper,
        [
          "harness-group",
          Integer.to_string(row.process_group_id),
          row.identity_path,
          "boot-that-ended",
          row.launch_id
        ],
        stderr_to_stdout: true
      )

    assert exit != 0
    assert output =~ "boot identity"

    Port.close(port)
  end

  defp scenario(31, ctx) do
    launch_id = "same-group-#{System.unique_integer([:positive, :monotonic])}"

    identity_path =
      Path.join([ctx.test_dir, "helper", "harness-processes", launch_id <> ".identity"])

    File.mkdir_p!(Path.dirname(identity_path))

    helper = Path.join(ctx.test_dir, "same-group-inner.sh")

    File.write!(
      helper,
      """
      #!/bin/sh
      exec "#{@helper}" harness-exec "#{identity_path}" "#{launch_id}" -- /bin/sh -c '
        while :; do
          if [ -f "#{identity_path}" ]; then
            pgid=$(awk -F"\\t" "{print \\$2}" "#{identity_path}")
            exec "#{@helper}" harness-group "$pgid" "#{identity_path}" "$("#{@helper}" boot-identity)" "#{launch_id}"
          fi
          sleep 0.05
        done
      '
      """
    )

    File.chmod!(helper, 0o755)

    task =
      Task.async(fn ->
        System.cmd("/bin/sh", [helper], stderr_to_stdout: true)
      end)

    assert {:ok, {_output, _exit}} =
             Task.yield(task, 20_000) ||
               flunk("same-group harness-group timed out — caller frozen")
  end

  defp scenario(34, ctx) do
    key = {:claude, "shared", "testhost"}

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ -> [] end,
         db: ctx.db,
         name: nil}
      )

    script = Path.join(ctx.test_dir, "credential-cleanup-leader.js")

    File.write!(script, ~S"""
    const fs = require("node:fs");
    const path = require("node:path");
    const { spawn } = require("node:child_process");
    const [mode, root] = process.argv.slice(2);
    if (mode === "leader") {
      const sameGroup = spawn(process.execPath, [__filename, "same-group", root],
        {stdio: "ignore"});
      const detached = spawn(process.execPath, [__filename, "detached", root],
        {stdio: "ignore", detached: true});
      sameGroup.unref();
      detached.unref();
      fs.writeFileSync(path.join(root, "same-group-pid"), String(sameGroup.pid));
      fs.writeFileSync(path.join(root, "detached-pid"), String(detached.pid));
      setInterval(() => {
        if (fs.existsSync(path.join(root, "leave-leader"))) process.exit(0);
      }, 10);
    } else {
      fs.writeFileSync(path.join(root, `${mode}-ready`), "ready");
      setInterval(() => {}, 1000);
    }
    """)

    {port, row} =
      launch(ctx, key, [System.find_executable("node"), script, "leader", ctx.test_dir])

    assert eventually(fn ->
             File.exists?(Path.join(ctx.test_dir, "same-group-ready")) and
               File.exists?(Path.join(ctx.test_dir, "detached-ready")) and
               File.exists?(Path.join(ctx.test_dir, "same-group-pid")) and
               File.exists?(Path.join(ctx.test_dir, "detached-pid"))
           end)

    same_group = File.read!(Path.join(ctx.test_dir, "same-group-pid"))
    detached = File.read!(Path.join(ctx.test_dir, "detached-pid"))
    File.touch!(Path.join(ctx.test_dir, "leave-leader"))
    assert_receive {^port, {:exit_status, 0}}, 5_000

    {:ok, credentials} =
      Tightbeam.Credentials.start_link(
        name: Tightbeam.Credentials,
        base_dir: ctx.test_dir,
        machine: "testhost",
        gate: fn _provider -> :ok end,
        stop: fn :anthropic ->
          AdapterCoordinator.close_adapter(coordinator, key, :credential_replacement)
        end,
        start: fn :anthropic, :subscription -> :ok end,
        resume: fn _provider -> :ok end,
        capture_sessions: fn _provider -> [] end,
        publish_sessions: fn _captured, _transition -> :ok end,
        sh: fn _argv -> {"", 0} end
      )

    on_exit(fn ->
      if Process.alive?(credentials), do: GenServer.stop(credentials)
    end)

    {:ok, staging, lease_id} =
      Tightbeam.Credentials.begin_onboard(:anthropic, Tightbeam.Credentials)

    File.write!(Path.join(staging, ".credentials.json"), "synthetic credential")

    assert :ok =
             Tightbeam.Credentials.finish_onboard(
               :anthropic,
               :subscription,
               lease_id,
               Tightbeam.Credentials
             )

    assert Tightbeam.Credentials.status(:anthropic, Tightbeam.Credentials) == :onboarded
    assert Tightbeam.Credentials.kind(:anthropic, Tightbeam.Credentials) == :subscription
    refute HarnessProcess.parked?(ctx.db, key)
    refute HarnessProcess.fenced?(ctx.db, key)

    metadata =
      Path.join([ctx.test_dir, "homes", "testhost", "claude", ".tightbeam", "credential.json"])
      |> File.read!()
      |> JSON.decode!()

    assert metadata["onboarded"]
    refute Map.has_key?(metadata, "present_but_unverified")

    assert eventually(fn ->
             elem(System.cmd("/bin/kill", ["-0", same_group], stderr_to_stdout: true), 1) != 0
           end)

    assert {_, 0} = System.cmd("/bin/kill", ["-0", detached], stderr_to_stdout: true)

    assert %{state: "killed", resolved_at: resolved_at} =
             Enum.find(HarnessProcess.list(ctx.db), &(&1.launch_id == row.launch_id))

    assert is_integer(resolved_at)
    System.cmd("/bin/kill", ["-KILL", detached], stderr_to_stdout: true)
  end

  defp scenario(35, ctx) do
    key = {:claude, "shared", "legacy-absent-host"}
    orphan_fence = {:codex, "shared", "independent-host"}
    fake_bin = Path.join(ctx.test_dir, "legacy-satellite-bin")
    fake_ssh = Path.join(fake_bin, "ssh")
    unsupported_command = Path.join(ctx.test_dir, "unsupported-satellite-command")
    File.mkdir_p!(fake_bin)

    File.write!(
      fake_ssh,
      """
      #!/bin/sh
      shift 4
      destination="$1"
      shift
      case "$1" in
        ps)
          shift
          exec /bin/ps "$@"
          ;;
        rm)
          exit 0
          ;;
        *tightbeam*)
          shift
          if [ "$1" = "harness-group" ]; then touch '#{unsupported_command}'; fi
          echo 'unknown subcommand: harness-group' >&2
          exit 2
          ;;
        *)
          echo "unexpected remote command" >&2
          exit 64
          ;;
      esac
      """
    )

    File.chmod!(fake_ssh, 0o755)
    prior_path = System.get_env("PATH")
    System.put_env("PATH", fake_bin <> ":" <> (prior_path || ""))

    on_exit(fn ->
      if prior_path, do: System.put_env("PATH", prior_path), else: System.delete_env("PATH")
    end)

    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: ["ssh", "legacy-satellite", "claude", "acp"],
          process_ssh: "legacy-satellite",
          process_helper: "/satellite/bin/tightbeam",
          process_identity_dir: "/satellite/tmp"
        ],
        ctx.db,
        key
      )

    launch_id = Keyword.fetch!(opts, :harness_process_launch_id)
    [legacy] = Enum.filter(HarnessProcess.list(ctx.db), &(&1.launch_id == launch_id))

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        UPDATE harness_processes
           SET osPid = ?2, processGroupId = ?2, state = 'kill_failed',
               killAttemptedAt = 77, lastError = 'legacy helper refused missing authority'
         WHERE launchId = ?1
        """,
        [launch_id, @absent_local_pid]
      )

    unrelated_opts =
      HarnessProcess.prepare_launch(
        [
          cmd: [System.find_executable("false")],
          process_identity_dir: ctx.test_dir,
          process_helper: @helper
        ],
        ctx.db,
        {:gemini, "shared", "history-host"}
      )

    unrelated_id = Keyword.fetch!(unrelated_opts, :harness_process_launch_id)

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET state = 'exited', resolvedAt = 42, lastError = 'kept history' WHERE launchId = ?1",
        [unrelated_id]
      )

    assert {:ok, :no_launch} = HarnessProcess.begin_park(ctx.db, orphan_fence)
    assert HarnessProcess.fenced?(ctx.db, orphan_fence)
    refute File.exists?(legacy.identity_path)
    refute File.exists?(legacy.identity_path <> ".authority")

    boot_coordinator_once(ctx)

    resolved = Enum.find(HarnessProcess.list(ctx.db), &(&1.launch_id == launch_id))
    assert resolved.state == "exited"
    assert resolved.launch_id == legacy.launch_id
    assert resolved.adapter_key == legacy.adapter_key
    assert resolved.launch_sequence == legacy.launch_sequence
    assert is_integer(resolved.resolved_at)
    assert resolved.os_pid == @absent_local_pid
    assert resolved.process_group_id == @absent_local_pid
    assert resolved.kill_attempted_at == 77
    assert resolved.kill_sent_at == nil
    assert resolved.last_error == "legacy helper refused missing authority"
    refute HarnessProcess.fenced?(ctx.db, key)
    refute HarnessProcess.fenced?(ctx.db, orphan_fence)
    refute File.exists?(unsupported_command)

    kept = Enum.find(HarnessProcess.list(ctx.db), &(&1.launch_id == unrelated_id))
    assert kept.state == "exited"
    assert kept.resolved_at == 42
    assert kept.last_error == "kept history"

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "harness_launch_process_absent" and event.detail =~ launch_id
           end) == 1

    boot_coordinator_once(ctx)

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "harness_launch_process_absent" and event.detail =~ launch_id
           end) == 1

    assert Enum.find(HarnessProcess.list(ctx.db), &(&1.launch_id == launch_id)) == resolved
    refute HarnessProcess.fenced?(ctx.db, orphan_fence)
    refute File.exists?(unsupported_command)
  end

  defp scenario(36, ctx) do
    key = {:claude, "shared", "legacy-recovered-identity"}

    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: [System.find_executable("false")],
          process_identity_dir: ctx.test_dir,
          process_helper: @helper
        ],
        ctx.db,
        key
      )

    launch_id = Keyword.fetch!(opts, :harness_process_launch_id)
    [legacy] = Enum.filter(HarnessProcess.list(ctx.db), &(&1.launch_id == launch_id))
    {boot_identity, 0} = System.cmd(@helper, ["boot-identity"])

    File.write!(
      legacy.identity_path,
      "#{@absent_local_pid}\t#{@absent_local_pid}\t#{String.trim(boot_identity)}\t#{launch_id}\n"
    )

    refute File.exists?(legacy.identity_path <> ".authority")

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET state = 'kill_failed', killAttemptedAt = 77, lastError = 'old authority refusal' WHERE launchId = ?1",
        [launch_id]
      )

    boot_coordinator_once(ctx)

    assert [
             %{
               state: "exited",
               os_pid: @absent_local_pid,
               process_group_id: @absent_local_pid,
               kill_attempted_at: 77,
               kill_sent_at: nil,
               last_error: "old authority refusal",
               resolved_at: resolved_at
             }
           ] = HarnessProcess.list(ctx.db)

    assert is_integer(resolved_at)
    refute HarnessProcess.fenced?(ctx.db, key)

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "harness_launch_process_absent" and
               event.detail =~ launch_id and
               event.detail =~ "complete_process_snapshot_absent"
           end)
  end

  defp scenario(37, ctx) do
    key = {:claude, "shared", "atomic-reconciliation"}
    adapter_key = "claude:shared@atomic-reconciliation"

    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: [System.find_executable("false")],
          process_identity_dir: ctx.test_dir,
          process_helper: @helper
        ],
        ctx.db,
        key
      )

    launch_id = Keyword.fetch!(opts, :harness_process_launch_id)
    assert {:ok, %{launch_id: ^launch_id}} = HarnessProcess.begin_close(ctx.db, key)

    assert {:ok, [[generation]]} =
             DB.query(ctx.db, "SELECT generation FROM harness_park_fences WHERE adapterKey=?1", [
               adapter_key
             ])

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET osPid = ?2, processGroupId = ?2, state = 'kill_failed', lastError = 'preserved cleanup history' WHERE launchId = ?1",
        [launch_id, @absent_local_pid]
      )

    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER fail_reconciled_fence_release
      BEFORE DELETE ON harness_park_fences
      WHEN OLD.adapterKey = '#{adapter_key}'
      BEGIN
        SELECT RAISE(ABORT, 'simulated interrupted fence release');
      END;
      """)

    boot_coordinator_once(ctx)

    assert [%{state: "kill_failed", resolved_at: nil, last_error: "preserved cleanup history"}] =
             HarnessProcess.list(ctx.db)

    assert HarnessProcess.fenced?(ctx.db, key)

    assert {:ok, [[^generation]]} =
             DB.query(ctx.db, "SELECT generation FROM harness_park_fences WHERE adapterKey=?1", [
               adapter_key
             ])

    refute Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "harness_launch_process_absent" and event.detail =~ launch_id
           end)

    :ok = DB.execute(ctx.db, "DROP TRIGGER fail_reconciled_fence_release")
    boot_coordinator_once(ctx)

    assert [%{state: "exited", resolved_at: resolved_at, last_error: "preserved cleanup history"}] =
             HarnessProcess.list(ctx.db)

    assert is_integer(resolved_at)
    refute HarnessProcess.fenced?(ctx.db, key)

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "harness_launch_process_absent" and event.detail =~ launch_id
           end) == 1
  end

  defp scenario(38, ctx) do
    key = {:claude, "shared", "legacy-live"}
    {_port, row} = launch_stubborn(ctx, key)
    File.rm!(row.identity_path <> ".authority")

    boot_coordinator_once(ctx)

    assert [%{state: "kill_failed", last_error: error}] = HarnessProcess.list(ctx.db)
    assert error =~ "harness identity authority could not be opened"
    assert HarnessProcess.fenced?(ctx.db, key)
    assert process_alive?(row.os_pid)
  end

  defp scenario(39, ctx) do
    key = {:codex, "shared", "legacy-capability"}
    {_port, row} = launch_stubborn(ctx, key)
    old_helper = Path.join(ctx.test_dir, "old-satellite-helper")
    group_command = Path.join(ctx.test_dir, "old-helper-group-command")

    File.write!(
      old_helper,
      """
      #!/bin/sh
      if [ "$1" = "harness-group" ]; then touch '#{group_command}'; fi
      echo "unknown subcommand: $1" >&2
      exit 2
      """
    )

    File.chmod!(old_helper, 0o755)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE harness_processes SET helperPath = ?2 WHERE launchId = ?1", [
        row.launch_id,
        old_helper
      ])

    boot_coordinator_once(ctx)

    assert [%{state: "kill_failed", last_error: error}] = HarnessProcess.list(ctx.db)
    assert error =~ "unknown subcommand: harness-group"
    assert HarnessProcess.fenced?(ctx.db, key)
    assert process_alive?(row.os_pid)
    assert File.exists?(group_command)
  end

  defp scenario(40, ctx) do
    key = {:claude, "shared", "reused-pid"}
    {_port, row} = launch_stubborn(ctx, key)
    authority_path = row.identity_path <> ".authority"
    fields = authority_path |> File.read!() |> String.trim() |> String.split("\t")
    assert length(fields) == 7
    {start_seconds, ""} = Integer.parse(Enum.at(fields, 3))

    File.write!(
      authority_path,
      (fields |> List.replace_at(3, Integer.to_string(start_seconds + 1)) |> Enum.join("\t")) <>
        "\n"
    )

    boot_coordinator_once(ctx)

    assert [%{state: "kill_failed", last_error: error}] = HarnessProcess.list(ctx.db)
    assert error =~ "pid/pgid reuse"
    assert HarnessProcess.fenced?(ctx.db, key)
    assert process_alive?(row.os_pid)
  end

  defp scenario(41, ctx) do
    key = {:codex, "shared", "uncertain-remote"}
    {_port, row} = launch_stubborn(ctx, key)
    fake_bin = Path.join(ctx.test_dir, "unreachable-bin")
    fake_ssh = Path.join(fake_bin, "ssh")
    File.mkdir_p!(fake_bin)
    File.write!(fake_ssh, "#!/bin/sh\necho 'ssh: connection unavailable' >&2\nexit 255\n")
    File.chmod!(fake_ssh, 0o755)

    prior_path = System.get_env("PATH")
    System.put_env("PATH", fake_bin <> ":" <> (prior_path || ""))

    on_exit(fn ->
      if prior_path, do: System.put_env("PATH", prior_path), else: System.delete_env("PATH")
    end)

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET ssh = 'unreachable-host', lastError = 'prior cleanup refusal' WHERE launchId = ?1",
        [row.launch_id]
      )

    boot_coordinator_once(ctx)

    assert [%{state: "kill_failed", last_error: "prior cleanup refusal"}] =
             HarnessProcess.list(ctx.db)

    assert HarnessProcess.fenced?(ctx.db, key)
    assert process_alive?(row.os_pid)

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "harness_launch_process_state_uncertain" and
               event.detail =~ row.launch_id and event.detail =~ "process_snapshot_failed"
           end)
  end

  defp scenario(42, ctx) do
    key = {:claude, "shared", "terminal-before-identity"}

    HarnessProcess.prepare_launch(
      [
        cmd: [System.find_executable("false")],
        stderr_path: Path.join(ctx.test_dir, "terminal-before-identity.stderr"),
        process_helper: @helper
      ],
      ctx.db,
      key
    )

    assert [%{launch_id: launch_id, identity_path: identity_path}] = HarnessProcess.list(ctx.db)

    File.write!(
      identity_path <> ".failed",
      "tightbeam-launch-failed-v1\t#{launch_id}\tfork\t1\n"
    )

    boot_coordinator_once(ctx)

    assert [%{state: "exited", resolved_at: resolved_at}] = HarnessProcess.list(ctx.db)
    assert is_integer(resolved_at)
    refute HarnessProcess.fenced?(ctx.db, key)

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "harness_launch_settled" and
               event.subject == "claude:shared@terminal-before-identity" and
               event.detail =~ "terminal_pre_identity"
           end)
  end

  defp scenario(43, ctx) do
    key = {:claude, "shared", "live-identity-nil-pid"}
    {_port, row} = launch_stubborn(ctx, key)

    assert row.state == "running"
    assert process_alive?(row.os_pid)
    assert File.exists?(row.identity_path)
    assert File.exists?(row.identity_path <> ".authority")

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_processes SET osPid = NULL, processGroupId = NULL WHERE launchId = ?1",
        [row.launch_id]
      )

    assert [%{os_pid: nil, process_group_id: nil, state: "running"}] =
             HarnessProcess.list(ctx.db)

    boot_coordinator_once(ctx)

    assert [
             %{
               state: "killed",
               os_pid: pid,
               process_group_id: process_group_id,
               kill_sent_at: sent_at,
               resolved_at: resolved_at
             }
           ] = HarnessProcess.list(ctx.db)

    assert pid == row.os_pid
    assert process_group_id == row.process_group_id
    assert is_integer(sent_at)
    assert is_integer(resolved_at)
    refute process_alive?(pid)
    refute HarnessProcess.fenced?(ctx.db, key)
    refute File.exists?(row.identity_path)
    refute File.exists?(row.identity_path <> ".authority")
  end

  defp scenario(44, ctx) do
    :ok = Tightbeam.AccountWriter.ensure_schema(ctx.db)
    key = {:claude, "shared", "writer-launch-fixture"}
    adapter_key = "claude:shared@writer-launch-fixture"
    lock = Tightbeam.Homes.account_writer_lock(ctx.test_dir)
    File.mkdir_p!(Path.dirname(lock))
    script = Path.join(ctx.test_dir, "orphan-engine.js")

    File.write!(script, ~S"""
    const fs = require("node:fs");
    const path = require("node:path");
    const root = process.argv[2];
    const child = require("node:child_process").spawn("/bin/sleep", ["120"], {stdio: "ignore"});
    child.unref();
    fs.writeFileSync(path.join(root, "engine-pid"), String(child.pid));
    setInterval(() => {
      if (fs.existsSync(path.join(root, "exit-leader"))) process.exit(0);
    }, 10);
    """)

    {port, row} =
      launch(ctx, key, [System.find_executable("node"), script, ctx.test_dir],
        account_writer_lock: lock
      )

    child_file = Path.join(ctx.test_dir, "engine-pid")
    assert eventually(fn -> File.exists?(child_file) end)
    child = child_file |> File.read!() |> String.to_integer()
    File.touch!(Path.join(ctx.test_dir, "exit-leader"))
    assert_receive {^port, {:exit_status, 0}}, 5_000
    assert process_alive?(child)
    assert [%{resolved_at: nil}] = HarnessProcess.list(ctx.db)

    assert {:ok, {:error, :adapter_unresolved}} =
             Tightbeam.AccountWriter.reserve(ctx.db, adapter_key)

    assert :ok = HarnessProcess.settle_proven_dead(ctx.db, key)
    assert [%{launch_id: id, state: "exited", resolved_at: at}] = HarnessProcess.list(ctx.db)
    assert id == row.launch_id
    assert is_integer(at)
    refute HarnessProcess.fenced?(ctx.db, key)
    assert {:ok, {:ok, _lease}} = Tightbeam.AccountWriter.reserve(ctx.db, adapter_key)
  end

  # A satellite's identity file is missing when the coordinator boots. The
  # remote `cat` answers on stderr, which reaches the port as {:data, _}. When
  # that answer lands after the read's deadline, while the port is being
  # stopped, it used to stay in the coordinator's mailbox and crash
  # handle_info/2. A zero command budget and a slow local `ps` (which the
  # stop path runs) make that ordering certain instead of rare.
  defp scenario(45, ctx) do
    key = {:claude, "shared", "missing-identity-satellite"}
    satellite_dir = Path.join(ctx.test_dir, "satellite-base")
    fake_bin = Path.join(ctx.test_dir, "missing-identity-bin")
    File.mkdir_p!(satellite_dir)
    File.mkdir_p!(fake_bin)

    # Stands in for ssh by running the remote command line on this machine,
    # as the satellite's shell would, without the slow `ps` below.
    File.write!(Path.join(fake_bin, "ssh"), """
    #!/bin/sh
    while [ "$1" = "-o" ]; do shift 2; done
    shift
    PATH=/usr/bin:/bin exec /bin/sh -c "$*"
    """)

    File.write!(Path.join(fake_bin, "ps"), """
    #!/bin/sh
    sleep 0.5
    PATH=/usr/bin:/bin exec ps "$@"
    """)

    File.chmod!(Path.join(fake_bin, "ssh"), 0o755)
    File.chmod!(Path.join(fake_bin, "ps"), 0o755)
    prior_path = System.get_env("PATH")
    System.put_env("PATH", fake_bin <> ":" <> (prior_path || ""))

    on_exit(fn ->
      if prior_path, do: System.put_env("PATH", prior_path), else: System.delete_env("PATH")
    end)

    for {name, value} <- [
          harness_process_command_timeout_ms: 0,
          harness_process_identity_wait_ms: 200
        ] do
      prior = Application.fetch_env(:tightbeam, name)
      Application.put_env(:tightbeam, name, value)

      on_exit(fn ->
        case prior do
          {:ok, value} -> Application.put_env(:tightbeam, name, value)
          :error -> Application.delete_env(:tightbeam, name)
        end
      end)
    end

    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: ["ssh", "missing-identity-satellite", "claude", "acp"],
          process_ssh: "missing-identity-satellite",
          process_helper: Path.join(satellite_dir, "bin/tightbeam"),
          process_identity_dir: satellite_dir
        ],
        ctx.db,
        key
      )

    launch_id = Keyword.fetch!(opts, :harness_process_launch_id)
    [row] = HarnessProcess.list(ctx.db)
    assert row.launch_id == launch_id
    assert row.os_pid == nil
    refute File.exists?(row.identity_path)

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ -> [] end,
        db: ctx.db,
        name: nil
      )

    # Everything already in the coordinator's mailbox is handled before this
    # call is answered.
    _ = :sys.get_state(coordinator)
    assert Process.alive?(coordinator)

    {:messages, messages} = Process.info(coordinator, :messages)
    refute Enum.any?(messages, &match?({port, _} when is_port(port), &1))

    GenServer.stop(coordinator)

    # The satellite's own answer is what the row records: the existing
    # identity-unavailable path, with the adapter kept fenced.
    assert [
             %{
               launch_id: ^launch_id,
               state: "kill_failed",
               os_pid: nil,
               resolved_at: nil,
               kill_sent_at: nil,
               last_error: last_error
             }
           ] = HarnessProcess.list(ctx.db)

    assert last_error =~ ":identity_unavailable, 1,"
    assert last_error =~ "No such file or directory"
    assert HarnessProcess.fenced?(ctx.db, key)
  end

  # A satellite that never answers: ssh hangs past the read's deadline and is
  # killed. The kill's own exit (status 137) can reach the caller before the
  # port closes. That exit is not the satellite's answer, so every such read
  # is a timeout, and none of the port's messages stay behind. The exit lands
  # early only some of the time, hence the repetition.
  defp scenario(46, ctx) do
    key = {:claude, "shared", "hung-satellite"}
    satellite_dir = Path.join(ctx.test_dir, "satellite-base")
    fake_bin = Path.join(ctx.test_dir, "hung-satellite-bin")
    File.mkdir_p!(satellite_dir)
    File.mkdir_p!(fake_bin)

    File.write!(Path.join(fake_bin, "ssh"), """
    #!/bin/sh
    exec sleep 30
    """)

    File.chmod!(Path.join(fake_bin, "ssh"), 0o755)
    prior_path = System.get_env("PATH")
    System.put_env("PATH", fake_bin <> ":" <> (prior_path || ""))

    on_exit(fn ->
      if prior_path, do: System.put_env("PATH", prior_path), else: System.delete_env("PATH")
    end)

    _opts =
      HarnessProcess.prepare_launch(
        [
          cmd: ["ssh", "hung-satellite", "claude", "acp"],
          process_ssh: "hung-satellite",
          process_helper: Path.join(satellite_dir, "bin/tightbeam"),
          process_identity_dir: satellite_dir
        ],
        ctx.db,
        key
      )

    [row] = HarnessProcess.list(ctx.db)
    reads = for _ <- 1..100, do: HarnessProcess.read_identity_file(row, 100)

    assert Enum.frequencies(reads) == %{{:pending, :identity_read_timeout} => 100}

    {:messages, messages} = Process.info(self(), :messages)
    refute Enum.any?(messages, &match?({port, _} when is_port(port), &1))
  end

  defp boot_coordinator_once(ctx) do
    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ -> [] end,
        db: ctx.db,
        name: nil
      )

    GenServer.stop(coordinator)
  end

  defp process_alive?(pid) when is_integer(pid) do
    case System.cmd("/bin/kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true) do
      {_, 0} -> true
      _ -> false
    end
  end

  defp launch_stubborn(ctx, key) do
    launch(ctx, key, ["sh", "-c", "trap '' HUP TERM; while :; do sleep 1; done"])
  end

  defp launch(ctx, key, cmd, extra \\ []) do
    opts =
      HarnessProcess.prepare_launch(
        [
          cmd: cmd,
          stderr_path: Path.join(ctx.test_dir, "adapter.stderr"),
          process_helper: @helper
        ] ++ extra,
        ctx.db,
        key
      )

    [executable | args] = Keyword.fetch!(opts, :cmd)

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        {:args, args}
      ])

    :ok =
      HarnessProcess.capture_identity(
        ctx.db,
        Keyword.fetch!(opts, :harness_process_launch_id)
      )

    [row | _] = HarnessProcess.list(ctx.db)
    {port, row}
  end

  defp kill_fixture_groups(test_dir) do
    if eventually(fn -> kill_censused_fixture_groups(test_dir) end) do
      :ok
    else
      snapshot = HarnessProcessCensus.capture_for_root(test_dir)
      {:error, [{:fixture_processes_survived, HarnessProcessCensus.format(snapshot)}]}
    end
  end

  defp kill_censused_fixture_groups(test_dir) do
    test_dir
    |> HarnessProcessCensus.capture_for_root()
    |> Map.fetch!(:processes)
    |> Enum.map(& &1.pgid)
    |> Enum.uniq()
    |> Enum.each(&kill_fixture_group/1)

    HarnessProcessCensus.capture_for_root(test_dir).count == 0
  end

  defp grouped_helper(ctx, name, command) do
    helper = Path.join(ctx.test_dir, name)
    launch_id = "#{name}-#{System.unique_integer([:positive, :monotonic])}"

    identity_path =
      Path.join([ctx.test_dir, "helper", "harness-processes", launch_id <> ".identity"])

    File.mkdir_p!(Path.dirname(identity_path))

    File.write!(
      helper,
      "#!/bin/sh\nexec \"#{@helper}\" harness-exec \"#{identity_path}\" \"#{launch_id}\" -- sh -c '#{command}'\n"
    )

    File.chmod!(helper, 0o755)
    helper
  end

  defp kill_fixture_group(process_group_id) do
    System.cmd("/bin/kill", ["-KILL", "--", "-#{process_group_id}"], stderr_to_stdout: true)
    :ok
  end

  defp eventually(fun, attempts \\ 200)

  defp eventually(fun, attempts) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(fun, attempts - 1)
    end
  end
end
