defmodule Tightbeam.DBOverloadOwedWorkTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{
    AdapterCoordinator,
    DB,
    EventLog,
    LaneManager,
    Ledger,
    ListenerLifecycle,
    Schema,
    SessionLane
  }

  defmodule Owing do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      Process.flag(:trap_exit, true)
      DB.owed_work()
      {:ok, opts}
    end

    @impl true
    def handle_info(:work, state) do
      send(state.parent, :working)
      result = DB.transaction(state.db, fn _ -> :ok end)
      {:noreply, Map.put(state, :result, result)}
    end
  end

  # A :logger handler that hands the test each warning with the pid that logged
  # it. An owed call reports its wait from its own process, so these are the
  # events that show a caller reached its database call and is waiting on it.
  defmodule LogSignal do
    def log(%{msg: msg, meta: meta}, %{config: %{test: test}}) do
      send(test, {:logged, Map.get(meta, :pid), text(msg)})
    end

    defp text({:string, chardata}), do: IO.chardata_to_string(chardata)
    defp text({:report, report}), do: inspect(report)
    defp text({format, args}), do: format |> :io_lib.format(args) |> IO.chardata_to_string()
  end

  defmodule HealthPlug do
    def init(opts), do: opts
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "ok")
  end

  @fake_harness ~S"""
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\n");
  rl.on("line", (line) => {
    const m = JSON.parse(line);
    if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1 } });
  });
  """

  setup do
    db = :"overload_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = ensure_all_schemas(db)

    for index <- 1..8 do
      :ok =
        DB.execute(db, """
        INSERT INTO sessions
          (sessionKey,displayName,ownerUserId,origin,spawnedBy,archetype,
           harness,provider,model,thinkingLevel,host,createdAt,updatedAt)
        VALUES
          ('k#{index}','K#{index}','t','user:t','k1','default','claude','anthropic',
           'claude-sonnet-5','medium','testhost',#{index},#{index});
        """)
    end

    on_exit(fn ->
      case Process.whereis(db) do
        pid when is_pid(pid) -> :sys.resume(pid)
        _ -> :ok
      end
    end)

    %{db: db}
  end

  # Hold the owner still with its queue at the fixed limit: every new call is
  # refused exactly as it is when the owner is busy behind a slow transaction.
  defp overload!(db) do
    owner = Process.whereis(db)
    :sys.suspend(owner)

    for _ <- 1..128,
        do: send(owner, {:"$gen_call", {self(), make_ref()}, {:query, "SELECT 1", []}})

    assert DB.overloaded?(db)
    owner
  end

  # Accept every new call and answer none, past the ordinary client timeout.
  defp stall!(db) do
    previous = Application.fetch_env(:tightbeam, :db_call_timeout_ms)
    Application.put_env(:tightbeam, :db_call_timeout_ms, 100)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :db_call_timeout_ms, value)
        :error -> Application.delete_env(:tightbeam, :db_call_timeout_ms)
      end
    end)

    :sys.suspend(Process.whereis(db))
    refute DB.overloaded?(db)
  end

  defp relieve!(db), do: :sys.resume(Process.whereis(db))

  defp waiting_lines(log, operation, pid) do
    log
    |> String.split("\n")
    |> Enum.filter(&(&1 =~ "database has not answered owed #{operation} " and &1 =~ "pid=#{pid}"))
  end

  defp enqueue!(db, session_key, prompt) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: "m_#{System.unique_integer([:positive])}",
        origin: "user:t",
        prompt: prompt
      })

    seq
  end

  # The probe only observes the lanes, so the overload under test must not be
  # able to refuse it or, after a stall lowered the client timeout, time it out
  # while the owner drains the backlog. Like owed work it waits its turn.
  defp status(db, seq) do
    {:ok, [[status]]} =
      DB.owed_work(fn -> DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq]) end)

    status
  end

  # Bound for waits on work that, if broken, never happens: it only bounds how
  # long that failure takes to report, so a loaded runner cannot reach it.
  @progress_ms 30_000

  # A lane reports a terminal turn only after the terminal write commits, so
  # this waits on that event and then reads the durable status back.
  defp await_delivered!(db, seqs) do
    deadline = System.monotonic_time(:millisecond) + @progress_ms

    for seq <- List.wrap(seqs) do
      assert_receive {:lane_terminal, _key, ^seq},
                     max(deadline - System.monotonic_time(:millisecond), 0)

      assert status(db, seq) == "delivered"
    end
  end

  defp signal_logs! do
    id = :"overload_log_signal_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(id, LogSignal, %{level: :warning, config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  # Request-start barriers. An owed call that the owner has been sent but not
  # answered reports from its own process once it is past the client timeout;
  # one the overload refused before sending reports at once. Each needs
  # `signal_logs!/0`.
  defp await_owed_wait!(pid) do
    assert_receive {:logged, ^pid, "database has not answered owed " <> _}, @progress_ms
  end

  # Drops reports already received, so the next barrier waits for a new call.
  # Use it after an event the reported calls happened before.
  defp flush_logs do
    receive do
      {:logged, _, _} -> flush_logs()
    after
      0 -> :ok
    end
  end

  defp await_refused_send!(pid) do
    assert_receive {:logged, ^pid, "database overloaded; owed work is waiting to send " <> _},
                   @progress_ms
  end

  # Only for state that emits no event (the adapter coordinator's restart
  # generation): a bounded poll of the real condition under a monotonic deadline.
  defp eventually(fun) do
    poll(fun, System.monotonic_time(:millisecond) + @progress_ms)
  end

  defp poll(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        poll(fun, deadline)
    end
  end

  defp start_lane_parts do
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})

    task_sup =
      start_supervised!({Task.Supervisor, name: :"tsup_#{System.unique_integer([:positive])}"})

    lane_sup =
      start_supervised!(
        {DynamicSupervisor,
         strategy: :one_for_one, name: :"lsup_#{System.unique_integer([:positive])}"}
      )

    %{task_sup: task_sup, lane_sup: lane_sup}
  end

  defp start_lane(db, parts, session_key, runner) do
    test = self()

    {:ok, lane} =
      DynamicSupervisor.start_child(
        parts.lane_sup,
        {SessionLane,
         session_key: session_key,
         db: db,
         task_sup: parts.task_sup,
         runner: runner,
         on_terminal: fn key, seq -> send(test, {:lane_terminal, key, seq}) end}
      )

    lane
  end

  test "the shared adapter persists an assistant segment after overload without raising", %{
    db: db
  } do
    seq = enqueue!(db, "k1", "hello")

    state = %Tightbeam.Acp.Adapter{
      db: db,
      harness: :claude,
      chunks: %{"sid" => []},
      tool_turns: %{"sid" => %{session_key: "k1", turn_seq: seq}}
    }

    notification =
      {:acp_notification, "session/update",
       %{
         "sessionId" => "sid",
         "update" => %{
           "sessionUpdate" => "agent_message_chunk",
           "messageId" => "message-1",
           "content" => %{"type" => "text", "text" => "kept"}
         }
       }}

    overload!(db)
    parent = self()

    waiter =
      Task.async(fn ->
        send(parent, :receiving_segment)
        result = Tightbeam.Acp.Adapter.handle_info(notification, state)
        # The scope must not mark the adapter's unrelated calls as owed work.
        send(parent, {:scope_restored, DB.owed_work?()})
        result
      end)

    assert_receive :receiving_segment
    assert Task.yield(waiter, 300) == nil
    assert {:message_queue_len, 128} = Process.info(Process.whereis(db), :message_queue_len)
    relieve!(db)
    assert {:noreply, updated} = Task.await(waiter, @progress_ms)
    assert updated.chunks["sid"] != []
    assert_receive {:scope_restored, false}
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turn_events WHERE turnSeq=?1", [seq])
  end

  describe "the owed-work scope" do
    test "waits out a refused call and sends it once the queue has room", %{db: db} do
      overload!(db)
      test = self()

      log =
        capture_log(fn ->
          waiter =
            Task.async(fn ->
              DB.owed_work(fn ->
                send(test, :asking)

                DB.transaction(db, fn txn ->
                  DB.Txn.q(txn, "SELECT 41 + 1")
                end)
              end)
            end)

          assert_receive :asking
          # Nothing was sent: the owner's queue is exactly as full as before.
          assert Task.yield(waiter, 300) == nil
          assert {:message_queue_len, 128} = Process.info(Process.whereis(db), :message_queue_len)

          relieve!(db)
          assert {:ok, [[42]]} = Task.await(waiter, @progress_ms)
        end)

      assert log =~ "database overloaded; owed work is waiting to send db.transaction"
    end

    test "leaves every other caller, and every deadline call, refused", %{db: db} do
      overload!(db)

      assert {:error, %DB.Overloaded{}} = DB.transaction(db, fn _ -> flunk("must not run") end)

      # The scope ends with the function that opened it.
      assert :done = DB.owed_work(fn -> :done end)
      assert {:error, %DB.Overloaded{}} = DB.transaction(db, fn _ -> flunk("must not run") end)

      deadline = System.monotonic_time(:millisecond) + 2_000

      assert {:error, %DB.Overloaded{}} =
               DB.owed_work(fn ->
                 DB.transaction_until(db, fn _ -> flunk("must not run") end, deadline)
               end)
    end

    test "does not resend a call whose own work reported the overload", %{db: db} do
      ran = :counters.new(1, [])

      assert {:error, %DB.Overloaded{}} =
               DB.owed_work(fn ->
                 DB.transaction(db, fn _txn ->
                   :counters.add(ran, 1, 1)
                   raise DB.Overloaded
                 end)
               end)

      assert :counters.get(ran, 1) == 1
    end
  end

  describe "a session lane" do
    test "nudged while the owner is overloaded keeps running and then starts the turn",
         %{db: db} do
      parts = start_lane_parts()
      seq = enqueue!(db, "k1", "hello")
      overload!(db)
      signal_logs!()

      capture_log(fn ->
        lane = start_lane(db, parts, "k1", fn turn -> {:ok, %{text: turn.prompt}} end)
        ref = Process.monitor(lane)

        # The lane's first act is to claim. On an overloaded owner that used to
        # be a MatchError, an immediate restart, and the same crash again.
        await_refused_send!(lane)
        refute_receive {:DOWN, ^ref, :process, _, _}, 300
        assert Process.alive?(parts.lane_sup)
        assert [{^lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")

        relieve!(db)
        await_delivered!(db, seq)
        assert [{^lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
      end)
    end

    test "records a turn that finishes during the overload once the overload passes",
         %{db: db} do
      parts = start_lane_parts()
      seq = enqueue!(db, "k1", "hello")
      test = self()

      runner = fn turn ->
        send(test, {:running, self()})

        receive do
          :finish -> {:ok, %{text: turn.prompt}}
        end
      end

      signal_logs!()

      capture_log(fn ->
        lane = start_lane(db, parts, "k1", runner)
        ref = Process.monitor(lane)
        assert_receive {:running, task}, @progress_ms
        assert status(db, seq) == "running"

        overload!(db)
        send(task, :finish)

        await_refused_send!(lane)
        refute_receive {:DOWN, ^ref, :process, _, _}, 300
        relieve!(db)

        await_delivered!(db, seq)
        assert [{^lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
      end)
    end

    test "does not fail a turn whose own database call meets the overload", %{db: db} do
      parts = start_lane_parts()
      seq = enqueue!(db, "k1", "hello")
      test = self()

      runner = fn turn ->
        send(test, {:running, self()})

        receive do
          :write -> :ok
        end

        {:ok, [[1]]} = DB.transaction(db, fn txn -> DB.Txn.q(txn, "SELECT 1") end)
        {:ok, %{text: turn.prompt}}
      end

      signal_logs!()

      capture_log(fn ->
        start_lane(db, parts, "k1", runner)
        assert_receive {:running, task}, @progress_ms

        overload!(db)
        send(task, :write)
        await_refused_send!(task)
        assert Process.alive?(task)

        relieve!(db)
        await_delivered!(db, seq)
      end)
    end
  end

  describe "a stalled owner, past the ordinary client timeout" do
    test "still times out every caller that owes nothing", %{db: db} do
      stall!(db)
      assert_raise DB.Timeout, fn -> DB.query(db, "SELECT 1") end
      assert_raise DB.Timeout, fn -> DB.transaction(db, fn _ -> :ok end) end
      deadline = System.monotonic_time(:millisecond) + 100

      assert {:error, %DB.DeadlineExceeded{}} =
               DB.owed_work(fn -> DB.query_until(db, "SELECT 1", [], deadline) end)
    end

    test "logs a waiting owed call before its answer, and runs it once", %{db: db} do
      stall!(db)
      signal_logs!()
      ran = :counters.new(1, [])

      waiting =
        Task.async(fn ->
          DB.owed_work(fn ->
            {DB.transaction(db, fn _txn -> :counters.add(ran, 1, 1) end)}
          end)
        end)

      # Two reports, each logged by the waiting process itself, rather than
      # whatever a fixed window happens to hold on a loaded runner.
      {lines, _log} =
        with_log(fn ->
          lines = for _ <- 1..2, do: elem(await_owed_wait!(waiting.pid), 2)
          assert Task.yield(waiting, 0) == nil
          lines
        end)

      pid = inspect(waiting.pid)
      assert length(waiting_lines(Enum.join(lines, "\n"), "db.transaction", pid)) == 2
      assert Enum.all?(lines, &(&1 =~ ~r/caller=.*Tightbeam\.DBOverloadOwedWorkTest/))
      assert :counters.get(ran, 1) == 0

      relieve!(db)
      assert {{:ok, :ok}} = Task.await(waiting, @progress_ms)
      :sys.get_state(db, @progress_ms)
      assert :counters.get(ran, 1) == 1
    end

    test "logs a waiting call every 30 s however long the client timeout is" do
      previous = Application.fetch_env(:tightbeam, :db_call_timeout_ms)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, :db_call_timeout_ms, value)
          :error -> Application.delete_env(:tightbeam, :db_call_timeout_ms)
        end
      end)

      Application.put_env(:tightbeam, :db_call_timeout_ms, 300_000)
      assert DB.owed_report_ms() == 30_000
    end

    test "ends an owed call when the owner dies", %{db: db} do
      stall!(db)
      signal_logs!()
      owner = Process.whereis(db)

      {waiting, ref} =
        spawn_monitor(fn -> DB.owed_work(fn -> DB.transaction(db, fn _ -> :ok end) end) end)

      capture_log(fn -> await_owed_wait!(waiting) end)
      refute_receive {:DOWN, ^ref, :process, ^waiting, _}, 300
      capture_log(fn -> Process.exit(owner, :kill) end)
      assert_receive {:DOWN, ^ref, :process, ^waiting, {:killed, _}}, @progress_ms
    end

    for shape <- [:stalled, :overloaded] do
      test "lets a process that traps exits stop while its owed call waits (#{shape})",
           %{db: db} do
        {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
        test = self()

        child = %{
          id: :owing,
          # Without a limit of its own, the call alone decides when this stops.
          shutdown: :infinity,
          start: {Tightbeam.DBOverloadOwedWorkTest.Owing, :start_link, [%{db: db, parent: test}]}
        }

        {:ok, owing} = Supervisor.start_child(sup, child)
        ref = Process.monitor(owing)
        stall!(db)
        signal_logs!()

        if unquote(shape) == :overloaded,
          do:
            for(
              _ <- 1..128,
              do:
                send(
                  Process.whereis(db),
                  {:"$gen_call", {self(), make_ref()}, {:query, "SELECT 1", []}}
                )
            )

        capture_log(fn ->
          send(owing, :work)
          assert_receive :working, @progress_ms

          # The stop must find the call already waiting, sent or refused.
          if unquote(shape) == :overloaded,
            do: await_refused_send!(owing),
            else: await_owed_wait!(owing)

          refute_receive {:DOWN, ^ref, :process, _, _}, 400
          stopping = Task.async(fn -> Supervisor.terminate_child(sup, :owing) end)
          assert_receive {:DOWN, ^ref, :process, ^owing, _}, @progress_ms
          assert :ok = Task.await(stopping, @progress_ms)
        end)
      end
    end

    test "keeps the lane, and the claim and finish of its turn", %{db: db} do
      parts = start_lane_parts()
      test = self()

      runner = fn turn ->
        send(test, {:running, self()})

        receive do
          :write -> :ok
        end

        {:ok, _} = DB.transaction(db, fn _txn -> :ok end)
        send(test, :wrote)

        receive do
          :finish -> {:ok, %{text: turn.prompt}}
        end
      end

      signal_logs!()

      capture_log(fn ->
        seq = enqueue!(db, "k1", "hello")
        stall!(db)
        lane = start_lane(db, parts, "k1", runner)
        ref = Process.monitor(lane)
        # Each step waits until the call it stalls has been sent and has
        # outlived the client timeout, then checks its caller is still there.
        await_owed_wait!(lane)
        refute_receive {:DOWN, ^ref, :process, _, _}, 400

        relieve!(db)
        assert_receive {:running, task}, @progress_ms

        :sys.suspend(Process.whereis(db))
        task_ref = Process.monitor(task)
        send(task, :write)
        await_owed_wait!(task)
        refute_receive {:DOWN, ^task_ref, :process, _, _}, 400
        relieve!(db)
        # The task writes after the lane's claim was answered, and reports :wrote
        # after its own write was: every earlier report has arrived.
        assert_receive :wrote, @progress_ms
        flush_logs()

        :sys.suspend(Process.whereis(db))
        send(task, :finish)
        await_owed_wait!(lane)
        refute_receive {:DOWN, ^ref, :process, _, _}, 400
        relieve!(db)

        await_delivered!(db, seq)
      end)
    end

    test "keeps the lane that serves a cancel, and answers the caller", %{db: db} do
      parts = start_lane_parts()
      seq = enqueue!(db, "k1", "hello")
      test = self()

      runner = fn _turn ->
        send(test, :running)
        Process.sleep(:infinity)
      end

      signal_logs!()

      capture_log(fn ->
        lane = start_lane(db, parts, "k1", runner)
        ref = Process.monitor(lane)
        assert_receive :running, @progress_ms
        # The claim was answered before the turn ran; drop any slow-claim report.
        flush_logs()

        stall!(db)
        cancel = Task.async(fn -> SessionLane.cancel_current("k1") end)
        await_owed_wait!(lane)
        refute_receive {:DOWN, ^ref, :process, _, _}, 400
        assert Task.yield(cancel, 0) == nil

        relieve!(db)
        assert {:ok, _} = Task.await(cancel, @progress_ms)
        assert status(db, seq) == "canceled"
      end)
    end

    test "keeps the lane supervisor with more waiting lanes than its restart limit", %{db: db} do
      parts = start_lane_parts()
      ref = Process.monitor(parts.lane_sup)

      keys =
        for index <- 1..60 do
          key = "stalled#{index}"

          :ok =
            DB.execute(db, """
            INSERT INTO sessions
              (sessionKey,displayName,ownerUserId,origin,spawnedBy,archetype,
               harness,provider,model,thinkingLevel,host,createdAt,updatedAt)
            VALUES
              ('#{key}','K','t','user:t','k1','default','claude','anthropic',
               'claude-sonnet-5','medium','testhost',1,1);
            """)

          key
        end

      seqs = for key <- keys, do: enqueue!(db, key, "burst")

      signal_logs!()

      capture_log(fn ->
        stall!(db)

        lanes =
          for key <- keys,
              do: start_lane(db, parts, key, fn turn -> {:ok, %{text: turn.prompt}} end)

        # Every lane is waiting on a sent call past the client timeout.
        Enum.each(lanes, &await_owed_wait!/1)
        refute_receive {:DOWN, ^ref, :process, _, _}, 500
        assert %{active: 60} = DynamicSupervisor.count_children(parts.lane_sup)

        relieve!(db)
        await_delivered!(db, seqs)
      end)
    end

    test "does not raise in the shared adapter", %{db: db} do
      seq = enqueue!(db, "k1", "hello")

      state = %Tightbeam.Acp.Adapter{
        db: db,
        harness: :claude,
        chunks: %{"sid" => []},
        tool_turns: %{"sid" => %{session_key: "k1", turn_seq: seq}}
      }

      notification =
        {:acp_notification, "session/update",
         %{
           "sessionId" => "sid",
           "update" => %{
             "sessionUpdate" => "agent_message_chunk",
             "messageId" => "message-1",
             "content" => %{"type" => "text", "text" => "kept"}
           }
         }}

      stall!(db)
      signal_logs!()
      waiter = Task.async(fn -> Tightbeam.Acp.Adapter.handle_info(notification, state) end)
      capture_log(fn -> await_owed_wait!(waiter.pid) end)
      assert Task.yield(waiter, 400) == nil
      relieve!(db)
      assert {:noreply, _} = Task.await(waiter, @progress_ms)
    end
  end

  describe "slow reads on every read connection" do
    @tag :tmp_dir
    test "make owed reads wait and still time out every other read", %{tmp_dir: tmp} do
      prepared = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "schema_shape_runtime.exs")
      db = :"overload_file_db_#{System.unique_integer([:positive])}"

      owner =
        start_supervised!(
          {DB,
           path: Path.join(prepared.base, "state.db"),
           name: db,
           guard_inputs: [],
           payload_root: prepared.payload},
          id: db
        )

      previous = Application.fetch_env(:tightbeam, :db_call_timeout_ms)
      Application.put_env(:tightbeam, :db_call_timeout_ms, 100)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, :db_call_timeout_ms, value)
          :error -> Application.delete_env(:tightbeam, :db_call_timeout_ms)
        end
      end)

      readers = :persistent_term.get({DB, owner})
      assert length(readers) == 4
      for reader <- readers, do: :sys.suspend(reader)

      assert_raise DB.Timeout, fn -> DB.query(db, "SELECT 1") end

      ran = :counters.new(1, [])
      signal_logs!()

      query = Task.async(fn -> DB.owed_work(fn -> DB.query(db, "SELECT 1") end) end)

      snapshot =
        Task.async(fn ->
          DB.owed_work(fn ->
            DB.read_transaction(db, fn txn ->
              :counters.add(ran, 1, 1)
              DB.Txn.q(txn, "SELECT 2")
            end)
          end)
        end)

      # Each read's own report that it is still waiting past the client timeout,
      # rather than whatever a fixed window happens to hold on a loaded runner.
      {[query_line, snapshot_line], _log} =
        with_log(fn ->
          lines = [elem(await_owed_wait!(query.pid), 2), elem(await_owed_wait!(snapshot.pid), 2)]
          assert Task.yield(query, 0) == nil
          assert Task.yield(snapshot, 0) == nil
          lines
        end)

      assert waiting_lines(query_line, "db.query", inspect(query.pid)) != []
      assert waiting_lines(snapshot_line, "db.read_transaction", inspect(snapshot.pid)) != []

      for reader <- readers, do: :sys.resume(reader)
      assert {:ok, [[1]]} = Task.await(query, @progress_ms)
      assert {:ok, [[2]]} = Task.await(snapshot, @progress_ms)
      assert :counters.get(ran, 1) == 1
    end
  end

  describe "a request the lane serves for a caller" do
    test "still gets the refusal: a cancel during the overload answers at once", %{db: db} do
      parts = start_lane_parts()
      seq = enqueue!(db, "k1", "hello")
      test = self()

      runner = fn turn ->
        send(test, {:running, self()})

        receive do
          :finish -> {:ok, %{text: turn.prompt}}
        end
      end

      capture_log(fn ->
        start_lane(db, parts, "k1", runner)
        assert_receive {:running, task}, @progress_ms

        overload!(db)
        assert {:error, %DB.Overloaded{}} = SessionLane.cancel_current("k1")
        assert Process.alive?(task)

        relieve!(db)
        send(task, :finish)
        await_delivered!(db, seq)
      end)
    end
  end

  describe "the adapter coordinator" do
    @tag :tmp_dir
    test "survives an adapter death during the overload and records it afterwards",
         %{db: db, tmp_dir: tmp} do
      path = Path.join(tmp, "fake_harness.js")
      File.write!(path, @fake_harness)

      adapter_sup =
        start_supervised!(
          {DynamicSupervisor,
           strategy: :one_for_one, name: :"asup_#{System.unique_integer([:positive])}"}
        )

      coordinator =
        start_supervised!(
          {AdapterCoordinator,
           adapter_sup: adapter_sup,
           adapter_context: fn _ -> [] end,
           adapter_opts: fn _, _ ->
             [harness: :claude, cmd: [System.find_executable("node"), path], home: tmp, cwd: tmp]
           end,
           db: db,
           name: :"coordinator_#{System.unique_integer([:positive])}"}
        )

      key = {:claude, "default", "testhost"}
      assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)

      generation = fn ->
        coordinator |> :sys.get_state(@progress_ms) |> get_in([:adapters, key, :generation])
      end
      ref = Process.monitor(coordinator)

      capture_log(fn ->
        overload!(db)
        Process.exit(adapter, :kill)

        # Recording the death needs the database. The coordinator used to crash
        # on the refusal, and its shutdown took every other adapter with it.
        refute_receive {:DOWN, ^ref, :process, _, _}, 300

        relieve!(db)

        assert eventually(fn -> generation.() == 2 end)

        assert [%{kind: "adapter_down", subject: "claude:default@testhost"}] =
                 EventLog.lifecycle_events(db)

        refute_received {:DOWN, ^ref, :process, _, _}

        # The same death with the owner stalled past the client timeout.
        assert {:ok, adapter, 2} = AdapterCoordinator.adapter_for(coordinator, key)
        stall!(db)
        Process.exit(adapter, :kill)
        refute_receive {:DOWN, ^ref, :process, _, _}, 400
        relieve!(db)

        assert eventually(fn -> generation.() == 3 end)
      end)
    end
  end

  test "Harklight feed keeps its worker-owned readiness retry", %{db: db} do
    manager = start_supervised!({Tightbeam.HarklightWakes, db: db})
    worker = self()
    :sys.get_state(manager)
    :sys.replace_state(manager, fn state -> %{state | workers: %{"attachment" => worker}} end)
    overload!(db)

    try do
      assert {:error, "feed_state_unavailable"} =
               GenServer.call(manager, {:feed_ready, "attachment"}, 500)

      assert MapSet.new() == GenServer.call(manager, {:unlistened_handles, []}, 500)
    after
      relieve!(db)
      :sys.replace_state(manager, fn state -> %{state | workers: %{}} end)
    end
  end

  describe "the full application runtime" do
    @tag :tmp_dir
    @tag timeout: 120_000
    test "retains every runtime child and delivers a deferred wake once", %{tmp_dir: tmp} do
      fixture = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "full_runtime_overload.exs")

      {output, status} =
        System.cmd(fixture.executable, fixture.args,
          env: [{"MIX_ENV", "test"} | fixture.env],
          stderr_to_stdout: true
        )

      File.write!(Path.join(tmp, "runtime.log"), output)
      assert status == 0, output
      assert output =~ "full-runtime-overload: listener survived; durable wake delivered once"
      assert output =~ "full-runtime-overload: startup recovery waits without restart cascade"
    end

    @tag :tmp_dir
    @tag timeout: 120_000
    test "delivers a wake whose adapter launch preflight meets the overload", %{tmp_dir: tmp} do
      fixture = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "full_runtime_overload.exs")

      {output, status} =
        System.cmd(fixture.executable, fixture.args ++ ["adapter-readiness-overload"],
          env: [{"MIX_ENV", "test"} | fixture.env],
          stderr_to_stdout: true
        )

      File.write!(Path.join(tmp, "runtime.log"), output)
      assert status == 0, output

      assert output =~
               "full-runtime-overload: wake delivered after its adapter preflight met the overload"
    end
  end

  describe "the process tree" do
    test "keeps its listener, lanes and supervisors through an overload burst", %{db: db} do
      # The production shape: lanes sit under their own supervisor ahead of the
      # runtime services, in one rest-for-one root, with production's limits.
      lane_supervisor =
        Enum.find(
          Tightbeam.Application.children(%{base_dir: "unused"}),
          &match?({DynamicSupervisor, _}, &1)
        )

      {DynamicSupervisor, lane_opts} = lane_supervisor
      assert lane_opts[:name] == Tightbeam.LaneSupervisor
      task_sup = :"tsup_#{System.unique_integer([:positive])}"
      manager = :"manager_#{System.unique_integer([:positive])}"
      test = self()

      runtime = [
        {LaneManager,
         db: db,
         lane_sup: Tightbeam.LaneSupervisor,
         task_sup: task_sup,
         runner: fn turn -> {:ok, %{text: turn.prompt}} end,
         on_terminal: fn key, seq -> send(test, {:lane_terminal, key, seq}) end,
         interval: 3_600_000,
         name: manager},
        ListenerLifecycle.listener_spec(
          plug: {HealthPlug, %{}},
          port: 0,
          ip: {127, 0, 0, 1},
          startup_log: false
        )
      ]

      root =
        start_supervised!(%{
          id: :overload_root,
          start:
            {Supervisor, :start_link,
             [
               [
                 {Registry, keys: :unique, name: Tightbeam.LaneRegistry},
                 {Task.Supervisor, name: task_sup},
                 lane_supervisor,
                 Tightbeam.Application.runtime_child(runtime)
               ],
               Keyword.delete(Tightbeam.Application.root_opts(), :name)
             ]}
        })

      pids = fn ->
        runtime_sup = Process.whereis(Tightbeam.RuntimeSupervisor)

        listener =
          Enum.find_value(Supervisor.which_children(runtime_sup), fn
            {{Bandit, _ref}, pid, _, _} -> pid
            {Bandit, pid, _, _} -> pid
            _ -> nil
          end)

        %{
          root: root,
          lanes: Process.whereis(Tightbeam.LaneSupervisor),
          runtime: runtime_sup,
          manager: Process.whereis(manager),
          listener: listener
        }
      end

      before = pids.()
      {:ok, {_address, port}} = ThousandIsland.listener_info(before.listener)
      assert http_status(port) == "200"

      seqs = for index <- 1..8, do: enqueue!(db, "k#{index}", "burst #{index}")
      overload!(db)

      capture_log(fn ->
        # Every session's lane is started and rung while the owner refuses work.
        for index <- 1..8, do: GenServer.cast(manager, {:ensure_lane, "k#{index}"})
        # The manager has handled every cast before it answers this.
        :sys.get_state(manager, @progress_ms)

        for _ <- 1..10 do
          assert http_status(port) == "200"
          Process.sleep(50)
        end

        assert pids.() == before
        assert Enum.all?(Map.values(before), &Process.alive?/1)
        assert %{active: 8} = DynamicSupervisor.count_children(Tightbeam.LaneSupervisor)

        relieve!(db)
        await_delivered!(db, seqs)
      end)

      assert pids.() == before
      assert http_status(port) == "200"
    end
  end

  defp http_status(port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], @progress_ms) do
      {:ok, socket} ->
        :ok =
          :gen_tcp.send(socket, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

        status =
          case :gen_tcp.recv(socket, 0, @progress_ms) do
            {:ok, <<"HTTP/1.1 ", status::binary-size(3), _::binary>>} -> status
            other -> inspect(other)
          end

        :gen_tcp.close(socket)
        status

      {:error, reason} ->
        "connect:" <> inspect(reason)
    end
  end
end
