defmodule Tightbeam.RecognitionRetryTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureLog
  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  defmodule DeleteRefusal do
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, %{db: db, refused: false}}

    def handle_call({:transaction, _}, _from, %{refused: false} = state),
      do: {:reply, {:error, %DB.Overloaded{}}, %{state | refused: true}}

    def handle_call(request, _from, state), do: {:reply, GenServer.call(state.db, request), state}
  end

  defmodule ScheduleRefusal do
    use GenServer
    def start_link(args), do: GenServer.start_link(__MODULE__, args)
    def init({db, parent}), do: {:ok, %{db: db, parent: parent, refused: false}}

    def handle_call({:query, "SELECT MIN(nextAt)" <> _, _}, _from, %{refused: false} = state) do
      send(state.parent, {:deadline_query_failed, System.monotonic_time(:millisecond)})
      {:reply, {:error, %DB.Overloaded{}}, %{state | refused: true}}
    end

    def handle_call({:query, "SELECT MIN(nextAt)" <> _, _} = request, _from, state) do
      send(state.parent, {:deadline_query_retried, System.monotonic_time(:millisecond)})
      {:reply, GenServer.call(state.db, request), state}
    end

    def handle_call(request, _from, state), do: {:reply, GenServer.call(state.db, request), state}
  end

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = DB.execute(db, "CREATE TABLE recognized_rows(id INTEGER PRIMARY KEY)")
    %{db: db, retry: :sys.get_state(db).retry}
  end

  test "a slow boot migration keeps pending recognition uncounted until commit" do
    parent = self()
    root = Path.join(System.tmp_dir!(), "recognition-boot-#{Tightbeam.Id.uuid4()}")
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(root, "schema_shape_runtime.exs")
    path = Path.join(prepared.base, "state.db")
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, initial} =
      DB.start_link(path: path, name: nil, guard_inputs: [], payload_root: prepared.payload)

    :ok = Tightbeam.Schema.ensure_all(initial)

    {:ok, _} =
      DB.transaction(initial, fn txn ->
        pending =
          Tightbeam.Recognition.record(
            txn,
            fn txn, _ ->
              Txn.q(txn, "INSERT INTO recognized_rows VALUES(1)")
              send(parent, :boot_recognized)
            end,
            :committed,
            [],
            []
          )

        Txn.q(txn, "UPDATE pending_recognition SET nextAt=0 WHERE id=?1", [pending.id])
      end)

    :ok = GenServer.stop(initial)

    {:ok, db} =
      DB.start_link(path: path, name: nil, guard_inputs: [], payload_root: prepared.payload)

    on_exit(fn -> if Process.alive?(db), do: GenServer.stop(db) end)
    retry = :sys.get_state(db).retry

    :ok = Tightbeam.Schema.ensure_all(db)

    # Boot still has migrations to run. Repeated due signals must not consume
    # the five-attempt budget while the callback's table is unavailable.
    for _ <- 1..5 do
      send(retry, :retry)
      :sys.get_state(retry)
    end

    assert {:ok, [[0, 0]]} =
             DB.query(db, "SELECT attempts,flagged FROM pending_recognition")

    assert {:ok, :committed} =
             DB.transaction(db, fn txn ->
               Process.sleep(300)
               Txn.exec(txn, "CREATE TABLE recognized_rows(id INTEGER PRIMARY KEY)")
               :committed
             end)

    assert {:ok, [[0, 0]]} =
             DB.query(db, "SELECT attempts,flagged FROM pending_recognition")

    :ok = Tightbeam.Recognition.activate(db)
    assert_receive :boot_recognized, 1_500
    :sys.get_state(retry)
    assert {:ok, [[1]]} = DB.query(db, "SELECT id FROM recognized_rows")
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  test "arity two returns the committed value, rolls back recognition and retries it", %{
    db: db,
    retry: retry
  } do
    log =
      capture_log(fn ->
        assert {:ok, {:committed, []}} =
                 DB.transaction_then(
                   db,
                   fn txn ->
                     Txn.q(txn, "INSERT INTO recognized_rows VALUES(1)")
                     :committed
                   end,
                   fn txn, :committed ->
                     Txn.q(txn, "INSERT INTO recognized_rows VALUES(2)")

                     if Txn.q(txn, "SELECT id FROM recognized_rows WHERE id=3") == [],
                       do: raise("retry me")

                     :recognized
                   end,
                   fallback: fn result -> {result, []} end
                 )
      end)

    assert log =~ "post-commit recognition failed"
    assert {:ok, [[1]]} = DB.query(db, "SELECT id FROM recognized_rows")
    assert {:ok, [[0, 0]]} = DB.query(db, "SELECT attempts,flagged FROM pending_recognition")
    :ok = DB.execute(db, "INSERT INTO recognized_rows VALUES(3)")
    retry_now(db, retry)
    assert {:ok, [[1], [2], [3]]} = DB.query(db, "SELECT id FROM recognized_rows ORDER BY id")
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  test "arity one retries its persisted callback after the retry process restarts", %{
    db: db,
    retry: retry
  } do
    parent = self()
    gate = Path.join(System.tmp_dir!(), "recognition-gate-" <> Tightbeam.Id.uuid4())
    on_exit(fn -> File.rm(gate) end)

    assert {:ok, :committed} =
             DB.transaction_then(db, fn _ -> :committed end, fn :committed ->
               if not File.exists?(gate), do: throw(:not_yet)
               send(parent, :recognized)
               :recognized
             end)

    assert {:ok, [[_]]} = DB.query(db, "SELECT id FROM pending_recognition")
    # Replace only the retry process. It reconstructs the operation from SQL,
    # with no in-memory callback registry.
    :ok = GenServer.stop(retry)
    {:ok, replacement} = Tightbeam.Recognition.start_link(db)
    on_exit(fn -> if Process.alive?(replacement), do: GenServer.stop(replacement) end)
    File.write!(gate, "ready")
    retry_now(db, replacement)
    assert_receive :recognized
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  test "arity one retries a refused delete without republishing", %{db: db} do
    proxy = start_supervised!({DeleteRefusal, db})
    parent = self()

    assert {:ok, :published} =
             DB.transaction_then(proxy, fn _ -> :committed end, fn _ ->
               send(parent, :published_once)
               :published
             end)

    assert_receive :published_once
    refute_receive :published_once
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  test "both callback arities contain throw and exit and flag after five retry attempts", %{
    db: db,
    retry: retry
  } do
    assert {:ok, :one} =
             DB.transaction_then(db, fn _ -> :one end, fn _ -> exit(:bad_publication) end)

    assert {:ok, :two} =
             DB.transaction_then(db, fn _ -> :two end, fn _, _ -> throw(:bad_recognition) end)

    for _ <- 1..5 do
      {:ok, before_rows} = DB.query(db, "SELECT id,attempts FROM pending_recognition")
      before_attempts = Map.new(before_rows, fn [id, attempts] -> {id, attempts} end)
      started = System.system_time(:millisecond)
      retry_now(db, retry)
      {:ok, after_rows} = DB.query(db, "SELECT id,attempts,nextAt FROM pending_recognition")

      changed = Enum.filter(after_rows, fn [id, attempt, _] -> attempt > before_attempts[id] end)
      assert length(changed) == 2

      for [_id, attempt, next_at] <- changed do
        assert next_at >= started + trunc(:math.pow(2, attempt - 1)) * 1_000
      end
    end

    assert {:ok, [[5, 1], [5, 1]]} =
             DB.query(db, "SELECT attempts,flagged FROM pending_recognition ORDER BY id")

    assert Process.alive?(retry)
    assert Process.alive?(db)
  end

  test "recognition deadline failure cannot replace a primary commit near its deadline", %{
    db: db,
    retry: retry
  } do
    # This case isolates the inline deadline. Automatic retry has its own cases.
    GenServer.stop(retry)
    parent = self()
    old = Application.get_env(:tightbeam, :db_call_timeout_ms)
    Application.put_env(:tightbeam, :db_call_timeout_ms, 500)

    on_exit(fn ->
      if old,
        do: Application.put_env(:tightbeam, :db_call_timeout_ms, old),
        else: Application.delete_env(:tightbeam, :db_call_timeout_ms)
    end)

    assert {:ok, :committed} =
             DB.transaction_then(
               db,
               fn txn ->
                 Txn.q(txn, "INSERT INTO recognized_rows VALUES(1)")
                 send(parent, {:primary_deadline, txn.deadline})
                 Process.sleep(100)
                 :committed
               end,
               fn txn, _ ->
                 send(parent, {:recognition_deadline, txn.deadline})
                 Process.sleep(600)
                 Txn.q(txn, "INSERT INTO recognized_rows VALUES(2)")
               end
             )

    assert_receive {:primary_deadline, primary_deadline}
    assert_receive {:recognition_deadline, recognition_deadline}
    assert recognition_deadline <= primary_deadline
    assert {:ok, [[1]]} = DB.query(db, "SELECT id FROM recognized_rows")
    assert {:ok, [[0]]} = DB.query(db, "SELECT flagged FROM pending_recognition")
  end

  test "recognition returning an error is rolled back and leaves pending work", %{db: db} do
    assert {:ok, :committed} =
             DB.transaction_then(db, fn _ -> :committed end, fn txn, _ ->
               Txn.q(txn, "INSERT INTO recognized_rows VALUES(2)")
               {:error, :recognition_failed}
             end)

    assert {:ok, []} = DB.query(db, "SELECT id FROM recognized_rows")
    assert {:ok, [[0]]} = DB.query(db, "SELECT flagged FROM pending_recognition")
  end

  test "the retry worker never overlaps an active inline publication", %{db: db, retry: retry} do
    parent = self()

    caller =
      Task.async(fn ->
        DB.transaction_then(db, fn _ -> :committed end, fn _ ->
          send(parent, {:publication, self()})
          receive do: (:release -> :published)
        end)
      end)

    assert_receive {:publication, pid}
    assert pid == caller.pid
    send(retry, :retry)
    :sys.get_state(retry)
    refute_receive {:publication, _}, 30
    send(caller.pid, :release)
    assert {:ok, :published} = Task.await(caller)
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  test "a failed inline callback arms its retry from the committed row", %{db: db, retry: retry} do
    parent = self()
    gate = Path.join(System.tmp_dir!(), "automatic-recognition-" <> Tightbeam.Id.uuid4())
    on_exit(fn -> File.rm(gate) end)
    old = Application.get_env(:tightbeam, :db_call_timeout_ms)
    Application.put_env(:tightbeam, :db_call_timeout_ms, 500)

    on_exit(fn ->
      if old,
        do: Application.put_env(:tightbeam, :db_call_timeout_ms, old),
        else: Application.delete_env(:tightbeam, :db_call_timeout_ms)
    end)

    assert {:ok, :committed} =
             DB.transaction_then(db, fn _ -> :committed end, fn _ ->
               if not File.exists?(gate), do: raise("first attempt")
               send(parent, :automatic_retry)
               :recognized
             end)

    state = :sys.get_state(retry)
    assert state.timer != nil
    assert {:ok, [[next_at]]} = DB.query(db, "SELECT nextAt FROM pending_recognition")
    assert next_at <= System.system_time(:millisecond) + 500
    File.write!(gate, "ready")
    assert_receive :automatic_retry, 1_500
    assert :sys.get_state(retry).timer == nil
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  test "a failed deadline query schedules another attempt within a second", %{
    db: db,
    retry: retry
  } do
    parent = self()

    # Finish the boot scheduling pass before inserting due work, so it cannot
    # recognize the row before the deliberately failed deadline query.
    assert %{timer: nil, due_at: nil} = :sys.get_state(retry, :infinity)

    {:ok, _} =
      DB.transaction(db, fn txn ->
        pending =
          Tightbeam.Recognition.record(
            txn,
            fn _ -> send(parent, {:query_retried, System.monotonic_time(:millisecond)}) end,
            :value,
            [],
            []
          )

        Txn.q(txn, "UPDATE pending_recognition SET nextAt=0 WHERE id=?1", [pending.id])
      end)

    proxy = start_supervised!({ScheduleRefusal, {db, parent}})
    :sys.replace_state(retry, &%{&1 | db: proxy})

    # A private trace session observes the real timer call in this worker only;
    # it neither changes other tests' tracing nor requires us to run before expiry.
    trace = :trace.session_create(:recognition_retry_timer, self(), [])
    :trace.function(trace, {:erlang, :send_after, 3}, [{:_, [], [{:return_trace}]}], [])
    :trace.process(trace, retry, true, [:call, :receive])

    on_exit(fn ->
      :trace.session_destroy(trace)
      if Process.alive?(retry), do: :sys.replace_state(retry, &%{&1 | db: db}, :infinity)
    end)

    GenServer.cast(retry, :reschedule)

    # Observation is bounded by ExUnit's test timeout. "Within a second" is the
    # interval the worker arms on failure, read from its real send_after call;
    # elapsed wall time between processes only measures host scheduling load.
    failed_at = receive do: ({:deadline_query_failed, at} -> at)

    interval =
      receive do
        {:trace, ^retry, :call, {:erlang, :send_after, [interval, ^retry, :reschedule]}} ->
          interval
      end

    assert interval == 1_000

    timer =
      receive do
        {:trace, ^retry, :return_from, {:erlang, :send_after, 3}, timer} -> timer
      end

    assert is_reference(timer)
    # The armed timer, not some other wake-up, drives the second attempt.
    receive do: ({:trace, ^retry, :receive, :reschedule} -> :ok)
    retried_at = receive do: ({:deadline_query_retried, at} -> at)
    assert retried_at >= failed_at

    # The retried deadline query finds the already-due row and arms its retry
    # immediately, so recognition adds no delay beyond the one-second backoff.
    due_interval =
      receive do
        {:trace, ^retry, :call, {:erlang, :send_after, [interval, ^retry, {:retry, 0}]}} ->
          interval
      end

    assert due_interval == 0
    receive do: ({:trace, ^retry, :receive, {:retry, 0}} -> :ok)
    recognized_at = receive do: ({:query_retried, at} -> at)
    assert recognized_at >= retried_at

    :sys.get_state(retry, :infinity)
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
    :sys.replace_state(retry, &%{&1 | db: db}, :infinity)
  end

  test "successful inline recognition does not request timer recomputation", %{
    db: db,
    retry: retry
  } do
    :sys.get_state(retry)
    :erlang.trace(retry, true, [:receive])

    assert {:ok, :recognized} =
             DB.transaction_then(db, fn _ -> :value end, fn _ -> :recognized end)

    :sys.get_state(retry)
    refute_receive {:trace, ^retry, :receive, {:"$gen_cast", :reschedule}}, 50
    :erlang.trace(retry, false, [:receive])
  end

  test "idle retries make no database calls between events", %{db: db, retry: retry} do
    assert :sys.get_state(retry).timer == nil
    :erlang.trace(db, true, [:receive])
    refute_receive {:trace, ^db, :receive, {:"$gen_call", _, _}}, 1_200
    :erlang.trace(db, false, [:receive])
  end

  test "a committed retry moves the deadline timer earlier and fires without polling", %{
    db: db,
    retry: retry
  } do
    parent = self()

    assert {:ok, pending} =
             DB.transaction(db, fn txn ->
               pending =
                 Tightbeam.Recognition.record(
                   txn,
                   fn _ -> send(parent, :timer_recognized) end,
                   :value,
                   [],
                   []
                 )

               Txn.q(txn, "UPDATE pending_recognition SET nextAt=?1 WHERE id=?2", [
                 System.system_time(:millisecond) + 200,
                 pending.id
               ])

               pending
             end)

    GenServer.cast(retry, :reschedule)
    assert :sys.get_state(retry).due_at != nil
    assert_receive :timer_recognized, 1_000
    assert :sys.get_state(retry).timer == nil

    assert {:ok, []} =
             DB.query(db, "SELECT id FROM pending_recognition WHERE id=?1", [pending.id])
  end

  test "a caller that exits during its commit still gets its follow-up at the row's due time",
       %{db: db, retry: retry} do
    parent = self()
    previous = Application.fetch_env(:tightbeam, :db_call_timeout_ms)
    Application.put_env(:tightbeam, :db_call_timeout_ms, 1_000)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :db_call_timeout_ms, value)
        :error -> Application.delete_env(:tightbeam, :db_call_timeout_ms)
      end
    end)

    :sys.get_state(retry)
    :erlang.trace(retry, true, [:receive])

    caller =
      spawn(fn ->
        DB.transaction_then(
          db,
          fn _txn ->
            send(parent, {:committing, self()})
            receive do: (:commit -> :value)
          end,
          fn _ -> send(parent, :recognized) end
        )

        send(parent, :caller_returned)
      end)

    assert_receive {:committing, writer}
    ref = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    send(writer, :commit)

    # The writer hands the new row's due time to the worker at commit.
    assert_receive {:trace, ^retry, :receive, {:"$gen_cast", {:due, due_at}}}, 5_000
    :erlang.trace(retry, false, [:receive])
    assert {:ok, [[id, ^due_at]]} = DB.query(db, "SELECT id, nextAt FROM pending_recognition")

    # No inline attempt and no consistency check: the worker's timer replays it.
    assert_receive :recognized, 5_000
    refute_received :caller_returned
    :sys.get_state(retry)
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition WHERE id=?1", [id])
  end

  test "a committed due time arms the worker only when it is earlier, without a read", %{
    db: db,
    retry: retry
  } do
    now = System.system_time(:millisecond)
    later = now + 60_000
    earlier = now + 30_000
    :erlang.trace(db, true, [:receive])

    GenServer.cast(retry, {:due, later})
    assert %{due_at: ^later, timer: later_timer} = :sys.get_state(retry)
    assert is_integer(Process.read_timer(later_timer))

    # A later due time leaves the armed timer alone.
    GenServer.cast(retry, {:due, later + 1})
    assert %{due_at: ^later, timer: ^later_timer} = :sys.get_state(retry)

    # An earlier one replaces it with a shorter live timer.
    GenServer.cast(retry, {:due, earlier})
    assert %{due_at: ^earlier, timer: earlier_timer} = :sys.get_state(retry)
    assert earlier_timer != later_timer
    assert Process.read_timer(later_timer) == false
    remaining = Process.read_timer(earlier_timer)
    assert is_integer(remaining) and remaining <= earlier - now and remaining > 20_000

    # Every trace message the database received so far is in the mailbox.
    trace_ref = :erlang.trace_delivered(db)
    assert_receive {:trace_delivered, ^db, ^trace_ref}
    refute_received {:trace, ^db, :receive, {:"$gen_call", _, _}}
    :erlang.trace(db, false, [:receive])
  end

  test "a row whose commit-time signal was lost is replayed after the database restarts" do
    parent = self()
    root = Path.join(System.tmp_dir!(), "recognition-lost-signal-#{Tightbeam.Id.uuid4()}")
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(root, "schema_shape_runtime.exs")
    path = Path.join(prepared.base, "state.db")
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, initial} =
      DB.start_link(path: path, name: nil, guard_inputs: [], payload_root: prepared.payload)

    :ok = Tightbeam.Schema.ensure_all(initial)
    :ok = DB.execute(initial, "CREATE TABLE recognized_rows(id INTEGER PRIMARY KEY)")

    # The worker never processes the commit's handoff: it is suspended, then
    # killed with the writer, as if the writer exited before sending it.
    initial_retry = :sys.get_state(initial).retry
    :ok = :sys.suspend(initial_retry)
    due_at = System.system_time(:millisecond) + 300

    {:ok, _} =
      DB.transaction(initial, fn txn ->
        Tightbeam.Recognition.record(
          txn,
          fn txn, _ ->
            Txn.q(txn, "INSERT INTO recognized_rows VALUES(1)")
            send(parent, :lost_signal_recognized)
          end,
          :committed,
          [],
          next_at: due_at
        )
      end)

    Process.unlink(initial)
    Process.exit(initial_retry, :kill)
    Process.exit(initial, :kill)

    {:ok, db} =
      DB.start_link(path: path, name: nil, guard_inputs: [], payload_root: prepared.payload)

    on_exit(fn -> if Process.alive?(db), do: GenServer.stop(db) end)
    :ok = Tightbeam.Schema.ensure_all(db)
    assert {:ok, [[^due_at]]} = DB.query(db, "SELECT nextAt FROM pending_recognition")

    # Activation reads the earliest due time; nothing else signals the worker.
    :ok = Tightbeam.Recognition.activate(db)
    assert_receive :lost_signal_recognized, 5_000
    :sys.get_state(:sys.get_state(db).retry)
    assert {:ok, [[1]]} = DB.query(db, "SELECT id FROM recognized_rows")
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  test "a restarted worker replays a pending row at its due time without a nudge", %{
    db: db,
    retry: retry
  } do
    parent = self()
    due_at = System.system_time(:millisecond) + 300

    {:ok, _} =
      DB.transaction(db, fn txn ->
        Tightbeam.Recognition.record(
          txn,
          fn _ -> send(parent, :restart_recognized) end,
          :value,
          [],
          next_at: due_at
        )
      end)

    # The worker that received the commit's due time goes away; its
    # replacement learns of the row only from its own start-up read.
    :ok = GenServer.stop(retry)
    {:ok, replacement} = Tightbeam.Recognition.start_link(db)
    on_exit(fn -> if Process.alive?(replacement), do: GenServer.stop(replacement) end)
    assert %{due_at: ^due_at} = :sys.get_state(replacement)

    assert_receive :restart_recognized, 5_000
    :sys.get_state(replacement)
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  defp retry_now(db, retry) do
    :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0")
    send(retry, :retry)
    :sys.get_state(retry)
  end
end
