defmodule Tightbeam.HarklightWakesTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{
    DB,
    Ephemeral,
    HarklightAgentActions,
    HarklightBounces,
    HarklightFeedCustody,
    HarklightFollows,
    HarklightItemIds,
    HarklightLifecycle,
    HarklightReceipts,
    HarklightSend,
    HarklightSendRecovery,
    HarklightWakes,
    Ledger,
    Model,
    Org,
    Placement,
    SchedulerMisses,
    TurnLifecycle,
    Wakes
  }

  # Serves one release's compatibility.json as the release download does.
  defmodule CompatibilityStatementPlug do
    def init(opts), do: opts

    def call(conn, {path, body, parent}) do
      send(parent, :statement_fetched)

      if body && URI.decode(conn.request_path) == path,
        do: Plug.Conn.send_resp(conn, 200, body),
        else: Plug.Conn.send_resp(conn, 404, "Not Found")
    end
  end

  # Refuses the listener's active-state write as an overloaded database would,
  # a given number of times, and forwards everything else to the real owner.
  defmodule FeedStateOverloadDB do
    use GenServer

    def start_link({db, parent, refusals}),
      do: GenServer.start_link(__MODULE__, %{db: db, parent: parent, refusals: refusals})

    def init(state), do: {:ok, state}

    def handle_call(
          {:query, "UPDATE harklight_wake_handles SET state='active'" <> _, _},
          _from,
          %{refusals: refusals} = state
        )
        when refusals > 0 do
      send(state.parent, :feed_state_refused)
      {:reply, {:error, %DB.Overloaded{}}, %{state | refusals: refusals - 1}}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  # Refuses every write transaction as an overloaded owner would while
  # `refusing` is set, recording when each refusal happened.
  defmodule OverloadedWritesDB do
    use GenServer

    def start_link({db, test}),
      do: GenServer.start_link(__MODULE__, %{db: db, test: test, refusing: false})

    def init(state), do: {:ok, state}

    def handle_call({:refusing, refusing?}, _from, state),
      do: {:reply, :ok, %{state | refusing: refusing?}}

    def handle_call({:transaction, _fun}, _from, %{refusing: true} = state) do
      send(state.test, {:write_refused, System.monotonic_time(:millisecond)})
      {:reply, {:error, %DB.Overloaded{}}, state}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  defmodule RefusingHarklightDB do
    use GenServer

    def start_link({db, test}), do: GenServer.start_link(__MODULE__, {db, test, []})
    def init(state), do: {:ok, state}

    def handle_call({:refuse, sql}, from, state),
      do: handle_call({:refuse, sql, %DB.Overloaded{}}, from, state)

    def handle_call({:refuse, sql, error}, _from, {db, test, pending}),
      do: {:reply, :ok, {db, test, pending ++ [{sql, error}]}}

    def handle_call({:query, sql, _} = request, _from, {db, test, [{next, error} | rest]} = state) do
      if String.contains?(sql, next) do
        send(test, {:refused_sql, next})
        {:reply, {:error, error}, {db, test, rest}}
      else
        {:reply, GenServer.call(db, request, :infinity), state}
      end
    end

    def handle_call(request, _from, {db, _, _} = state),
      do: {:reply, GenServer.call(db, request, :infinity), state}
  end

  # Forwards everything to the real owner and reports each transaction a
  # watched process asks for.
  defmodule WatchedTransactionsDB do
    use GenServer

    def start_link({db, test}),
      do: GenServer.start_link(__MODULE__, %{db: db, test: test, watched: nil})

    def init(state), do: {:ok, state}

    def handle_call({:watch, pid}, _from, state), do: {:reply, :ok, %{state | watched: pid}}

    def handle_call({:transaction, _fun} = request, {pid, _}, %{watched: pid} = state) do
      send(state.test, {:watched_transaction, pid})
      {:reply, GenServer.call(state.db, request, :infinity), state}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  # Reports each write transaction to the test and forwards every call.
  defmodule TransactionCountingDB do
    use GenServer

    def start_link({db, test}), do: GenServer.start_link(__MODULE__, {db, test})
    def init(state), do: {:ok, state}

    def handle_call({:transaction, _fun} = request, _from, {db, test} = state) do
      send(test, :write_transaction)
      {:reply, GenServer.call(db, request, :infinity), state}
    end

    def handle_call(request, _from, {db, _test} = state),
      do: {:reply, GenServer.call(db, request, :infinity), state}
  end

  defmodule BlockedRecoveryDB do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def init({db, test, handle}), do: {:ok, %{db: db, test: test, handle: handle, blocked: []}}

    def handle_call(
          {:query, "SELECT sessionKey,host,state FROM harklight_wake_handles WHERE handle=?1",
           [handle]} = request,
          {pid, _} = from,
          %{handle: handle} = state
        ) do
      send(state.test, {:recovery_read_blocked, pid})
      {:noreply, %{state | blocked: [{from, request} | state.blocked]}}
    end

    def handle_call(:release, _from, state) do
      for {caller, request} <- state.blocked do
        GenServer.reply(caller, GenServer.call(state.db, request, 5_000))
      end

      {:reply, :ok, %{state | handle: nil, blocked: []}}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, 5_000), state}
  end

  defmodule BlockedRetryMessagesDB do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init({db, test}), do: {:ok, %{db: db, test: test, held: nil, refuse_preparation: false}}

    def handle_call(
          {:query, "SELECT senderId,messageId FROM harklight_wake_requests" <> _, _} = request,
          from,
          %{held: nil} = state
        )
        when is_pid(state.test) do
      send(state.test, :retry_messages_blocked)
      {:noreply, %{state | held: {from, request}}}
    end

    def handle_call(:release, _from, %{held: {caller, request}} = state) do
      GenServer.reply(caller, GenServer.call(state.db, request, 30_000))
      {:reply, :ok, %{state | held: nil, test: nil}}
    end

    def handle_call({:refuse_preparation, refuse?}, _from, state),
      do: {:reply, :ok, %{state | refuse_preparation: refuse?}}

    def handle_call(
          {:query, "SELECT sessionKey,host,vendorSessionId,state," <> _, _},
          _from,
          %{refuse_preparation: true} = state
        ),
        do: {:reply, {:error, %DB.Overloaded{}}, state}

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, 30_000), state}
  end

  @handle "7d737f62-bbd7-4c51-978d-f6ff5b4d8146"
  @send_op "0bdb87a0-3a09-4f61-bff4-9a4a704324c8"
  @payload ~s({"request":{"protocol":2,"session_handle":"7d737f62-bbd7-4c51-978d-f6ff5b4d8146","message":{"sender_id":"sender","message_id":"request"}},"files":[]})
  @result ~s({"kind":"sent","session":"7d737f62-bbd7-4c51-978d-f6ff5b4d8146","sender_id":"sender","request":"request"})
  # How long a test waits for something it expects: the listener manager to
  # report a state, a retry to answer, or a polled outcome. Only a stuck run
  # comes near it.
  @manager_event_bound_ms 30_000

  setup tags do
    flag = :harklight_pending_open_enabled
    previous = Application.fetch_env(:tightbeam, flag)

    unless tags[:pending_open_disabled], do: Application.put_env(:tightbeam, flag, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, flag, value)
        :error -> Application.delete_env(:tightbeam, flag)
      end
    end)

    if tags[:shared_feed] do
      flag = :harklight_shared_feed
      previous = Application.fetch_env(:tightbeam, flag)
      Application.put_env(:tightbeam, flag, true)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, flag, value)
          :error -> Application.delete_env(:tightbeam, flag)
        end
      end)
    end

    db = :"harklight_wakes_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = ensure_all_schemas(db)
    custody = Path.join(System.tmp_dir!(), "#{db}-feed-custody")
    old_recovery_opts = Application.get_env(:tightbeam, :harklight_recovery_options, [])

    Application.put_env(
      :tightbeam,
      :harklight_recovery_options,
      Keyword.merge(old_recovery_opts, feed_custody_dir: custody, recovery_gather_ms: 0)
    )

    on_exit(fn ->
      Application.put_env(:tightbeam, :harklight_recovery_options, old_recovery_opts)
      File.rm_rf(custody)
    end)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users(userId,isAdmin,creationKind,createdAt) VALUES('owner',0,'admin_add',1)"
      )

    main =
      Org.create(db, %{
        session_key: Org.personal_session_key("owner"),
        display_name: "Main",
        kind: "main",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    session =
      Org.create(db, %{
        session_key: "agent:origin:one",
        display_name: "Origin",
        owner_user_id: "owner",
        origin: "user:owner",
        spawned_by: main.session_key,
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    if tags[:satellite_origin], do: Org.set_host(db, session.session_key, "satellite")

    call = %{
      session_key: session.session_key,
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params: %{
        harklight_handle: @handle,
        harklight_sender_id: "sender",
        harklight_message_id: "request"
      }
    }

    assert %{code: "harklight_send_pending"} = HarklightWakes.register(db, call)
    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, @send_op, @payload)

    assert %{state: "registered"} =
             HarklightWakes.bind_send(
               db,
               call,
               @send_op,
               @payload,
               @result,
               @handle,
               "sender",
               "request"
             )

    %{db: db, call: call, session: session, main: main}
  end

  defp set_origin_state!(db, session_key, state) do
    assert {:ok, _} =
             DB.query(db, "UPDATE sessions SET state=?2 WHERE sessionKey=?1", [session_key, state])

    if pid = Process.whereis(HarklightWakes),
      do: GenServer.cast(pid, {:origin_changed, session_key})
  end

  @tag satellite_origin: true
  test "satellite origin keeps Gateway journal custody and receives its correlated reply", %{
    db: db,
    call: call,
    session: session
  } do
    assert %{host: "satellite"} = Org.get(db, session.session_key)
    local_host = Placement.local_host_name()

    assert {:ok, [[^local_host]]} =
             DB.query(db, "SELECT host FROM harklight_wake_handles WHERE handle=?1", [@handle])

    assert {:ok, [[^local_host]]} =
             DB.query(db, "SELECT host FROM harklight_send_operations WHERE opId=?1", [@send_op])

    assert :ok =
             HarklightWakes.capture_line(db, @handle, event(1, "discussion", "satellite reply"))

    assert {:ok, [[wake, recipient]]} =
             DB.query(db, "SELECT wakeId,sessionKey FROM harklight_wake_deliveries")

    assert recipient == session.session_key

    # Put the captured wake on the scheduled route to exercise its placement filter.
    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE wakes SET dueAt=0,deliveryRule='turn-boundary-digest r1' WHERE wakeId=?1",
               [wake]
             )

    assert {:ok, due} = DB.query(db, Wakes.due_scan_sql(), [System.system_time(:millisecond)])
    assert Enum.any?(due, &(hd(&1) == wake))
    assert %{state: "registered"} = HarklightWakes.register(db, call)
  end

  test "a dispatched handoff resumes the same receipt after restart and refused DB writes", %{
    db: db,
    session: session
  } do
    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "chat")], :live)

    assert {:ok, [[wake]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    turn = deliver_discussion_turn!(db, wake, session.session_key)
    assert :ok = Ledger.stamp_adapter(db, turn.seq, 1)

    proxy = start_supervised!({RefusingHarklightDB, {db, self()}})
    test_pid = self()
    accepted = start_supervised!({Agent, fn -> nil end})

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "receipt-journal"})

      ["retry", "--op-id", op, "--journal-id", "receipt-journal"] ->
        if Agent.get(accepted, & &1) == op do
          send(test_pid, {:receipt_replayed, op})
          receipt_result(op)
        else
          {JSON.encode!(%{kind: "operation_absent", op_id: op, journal_id: "receipt-journal"}), 1}
        end

      [
        "receipt",
        "--item-id",
        "request",
        "--entry-id",
        "chat",
        "--agent",
        "Origin",
        "--op-id",
        op
      ] ->
        Agent.update(accepted, fn _ -> op end)
        send(test_pid, {:receipt_attempted, op})
        frame(%{kind: "outcome_unknown", operation: "receipt", op_id: op, status: 503}, 7)
    end

    opts = [db: proxy, runner: runner, retry_delay: 200]
    start_supervised!({Tightbeam.HarklightReceipts, opts})
    refute_receive {:receipt_attempted, _}, 30
    assert {:ok, []} = DB.query(db, "SELECT opId FROM harklight_handoff_receipts")
    assert :ok = stop_supervised(Tightbeam.HarklightReceipts)

    # Dispatch proof can survive a crash before the notification is sent.
    record_prompt_dispatched!(db, turn)
    refused = "SELECT argv,opId,journalId FROM harklight_handoff_receipts"
    assert :ok = GenServer.call(proxy, {:refuse, refused})
    start_supervised!({Tightbeam.HarklightReceipts, opts})
    assert_receive {:refused_sql, ^refused}, @manager_event_bound_ms
    assert_receive {:receipt_attempted, op}, @manager_event_bound_ms

    assert {:ok, [[^op, "receipt-journal", nil]]} =
             DB.query(db, "SELECT opId,journalId,completedAt FROM harklight_handoff_receipts")

    assert :ok = stop_supervised(Tightbeam.HarklightReceipts)

    refused = "UPDATE harklight_handoff_receipts SET completedAt"
    assert :ok = GenServer.call(proxy, {:refuse, refused})
    start_supervised!({Tightbeam.HarklightReceipts, opts})
    assert_receive {:receipt_replayed, ^op}, @manager_event_bound_ms
    assert_receive {:refused_sql, ^refused}, @manager_event_bound_ms
    assert_receive {:receipt_replayed, ^op}, @manager_event_bound_ms

    assert eventually(fn ->
             DB.query(
               db,
               "SELECT count(*) FROM harklight_handoff_receipts WHERE completedAt IS NOT NULL"
             ) ==
               {:ok, [[1]]}
           end)

    refute_receive {:receipt_attempted, _}, 30
  end

  for {failure, pause_recorded} <- [{"overload", true}, {"refused pause write", false}] do
    test "Round 26 holds a dispatched receipt through restart after #{failure}", context do
      assert_guarded_receipt(context, unquote(pause_recorded))
    end
  end

  defp assert_guarded_receipt(
         %{
           db: db,
           call: call,
           session: session,
           main: main
         },
         pause_recorded
       ) do
    :ok = HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "chat")], :live)
    assert {:ok, [[wake]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    turn = deliver_discussion_turn!(db, wake, session.session_key)
    assert :ok = Ledger.stamp_adapter(db, turn.seq, 1)
    record_prompt_dispatched!(db, turn)

    parent = self()

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "receipt-journal"})

      ["retry", "--op-id", op, "--journal-id", "receipt-journal"] ->
        send(parent, {:receipt_retry, op})
        frame(%{kind: "operation_absent", op_id: op, journal_id: "receipt-journal"}, 1)

      ["receipt" | _] = args ->
        op = List.last(args)
        send(parent, {:receipt_dispatched, op})
        projection_failure("receipt", op, "receipt-projection")
    end

    proxy = start_supervised!({RefusingHarklightDB, {db, self()}})
    refuse = "INSERT INTO harklight_operation_pauses"

    error =
      if pause_recorded,
        do: %DB.Overloaded{},
        else: %DB.Error{message: "database or disk is full"}

    assert :ok = GenServer.call(proxy, {:refuse, refuse, error})
    opts = [db: proxy, runner: runner, retry_delay: 10]
    start_supervised!({HarklightReceipts, opts})
    assert_receive {:receipt_dispatched, op}, @manager_event_bound_ms
    assert_received {:receipt_retry, ^op}
    assert_receive {:refused_sql, ^refuse}, @manager_event_bound_ms

    assert eventually(fn -> :sys.get_state(HarklightReceipts).task == nil end)
    assert {:ok, [[count]]} = DB.query(db, "SELECT count(*) FROM harklight_operation_pauses")
    assert count == if(pause_recorded, do: 1, else: 0)

    :ok = HarklightReceipts.dispatched(turn.seq)
    refute_receive {:receipt_retry, ^op}, 100
    assert {:ok, [[^op]]} = DB.query(db, "SELECT opId FROM harklight_operation_guards")
    previous = Process.whereis(HarklightReceipts)
    assert :ok = stop_supervised(HarklightReceipts)
    no_op = fn args -> flunk("automatic receipt recovery invoked #{inspect(args)}") end
    assert previous != start_supervised!({HarklightReceipts, Keyword.put(opts, :runner, no_op)})

    assert {:ok, false} = HarklightReceipts.drain(db, :all, runner: no_op)
    refute_receive {:receipt_dispatched, _}

    assert {:ok, [[^op, "receipt-journal", nil]]} =
             DB.query(db, "SELECT opId,journalId,completedAt FROM harklight_handoff_receipts")

    settle_call = %{call | params: %{op_id: op}}
    assert :unknown = HarklightReceipts.settle_paused(db, main.session_key, op, runner: no_op)

    assert %{outcome: "outcome_unknown", op_id: ^op} =
             HarklightSend.settle(db, settle_call,
               runner: fn ["retry", "--op-id", ^op, "--journal-id", "receipt-journal"] ->
                 frame(
                   %{kind: "outcome_unknown", operation: "receipt", op_id: op, status: 503},
                   7
                 )
               end
             )

    assert {:ok, false} = HarklightReceipts.drain(db, :all, runner: no_op)

    assert %{outcome: "committed", settled_command: "receipt", op_id: ^op} =
             HarklightSend.settle(db, settle_call,
               runner: fn ["retry", "--op-id", ^op, "--journal-id", "receipt-journal"] ->
                 receipt_result(op)
               end
             )

    assert {:ok, [[^op, "receipt-journal", completed]]} =
             DB.query(db, "SELECT opId,journalId,completedAt FROM harklight_handoff_receipts")

    assert is_integer(completed)
  end

  test "explicit receipt settlement starts the saved write after a pre-journal worker death", %{
    db: db,
    call: call,
    session: session
  } do
    :ok = HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "chat")], :live)
    assert {:ok, [[wake]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    turn = deliver_discussion_turn!(db, wake, session.session_key)
    assert :ok = Ledger.stamp_adapter(db, turn.seq, 1)
    record_prompt_dispatched!(db, turn)

    parent = self()
    journal = "receipt-journal"

    interrupted_runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: journal})

      ["retry", "--op-id", op, "--journal-id", ^journal] ->
        send(parent, {:before_agent_journal, self(), op})

        receive do
          :continue -> flunk("receipt worker should have died before journaling")
        end
    end

    manager = start_supervised!({HarklightReceipts, db: db, runner: interrupted_runner})
    assert_receive {:before_agent_journal, worker, op}, @manager_event_bound_ms
    assert {:ok, [[^op]]} = DB.query(db, "SELECT opId FROM harklight_operation_guards")

    monitor = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, @manager_event_bound_ms

    assert eventually(fn ->
             case Process.whereis(HarklightReceipts) do
               pid when is_pid(pid) and pid != manager -> true
               _ -> false
             end
           end)

    :ok = HarklightReceipts.dispatched(turn.seq)
    refute_receive {:before_agent_journal, _, ^op}, 100

    assert {:ok, [[^op, ^journal, nil]]} =
             DB.query(db, "SELECT opId,journalId,completedAt FROM harklight_handoff_receipts")

    absent = %{kind: "operation_absent", op_id: op, journal_id: journal}
    settle = %{call | params: %{op_id: op}}

    for response <- [
          frame(%{absent | journal_id: "different-journal"}, 1),
          frame(%{absent | op_id: "different-operation"}, 1),
          frame(Map.delete(absent, :journal_id), 1),
          frame(%{absent | kind: "operation_unresolved"}, 7),
          frame(absent, 7)
        ] do
      runner = fn
        ["retry", "--op-id", ^op, "--journal-id", ^journal] ->
          response

        args ->
          send(parent, {:unexpected_recovery_call, args})
          response
      end

      assert %{code: "harklight_receipt_unresolved", outcome: "outcome_unknown", op_id: ^op} =
               HarklightSend.settle(db, settle, runner: runner)

      refute_received {:unexpected_recovery_call, _}
      assert {:ok, [[^op]]} = DB.query(db, "SELECT opId FROM harklight_operation_guards")
    end

    assert %{outcome: "outcome_unknown", op_id: ^op, reason: reason} =
             HarklightSend.settle(db, settle,
               runner: fn
                 ["retry", "--op-id", ^op, "--journal-id", ^journal] ->
                   frame(absent, 1)

                 [
                   "receipt",
                   "--item-id",
                   "request",
                   "--entry-id",
                   "chat",
                   "--agent",
                   "Origin",
                   "--op-id",
                   ^op
                 ] = args ->
                   send(parent, {:saved_receipt, args})
                   projection_failure("receipt", op, "explicit-receipt-projection")
               end
             )

    assert_received {:saved_receipt, _}
    assert reason =~ "explicit-receipt-projection"
    assert {:ok, [[^op]]} = DB.query(db, "SELECT opId FROM harklight_operation_pauses")

    :ok = HarklightReceipts.dispatched(turn.seq)
    refute_receive {:before_agent_journal, _, ^op}, 100

    assert %{outcome: "committed", settled_command: "receipt", op_id: ^op} =
             HarklightSend.settle(db, settle,
               runner: fn ["retry", "--op-id", ^op, "--journal-id", ^journal] ->
                 receipt_result(op)
               end
             )

    assert {:ok, [[^op, ^journal, completed]]} =
             DB.query(db, "SELECT opId,journalId,completedAt FROM harklight_handoff_receipts")

    assert is_integer(completed)
  end

  for lineage <- [:restoration, :cycle_release] do
    @receipt_lineage lineage

    test "health redelivery through #{@receipt_lineage} owes handoff only after dispatch",
         %{db: db, call: call, main: main} do
      receiver = follower_session(db, main, "agent:follower:health-receipt")

      assert %{outcome: "committed"} =
               follow_for_test(
                 db,
                 follow_call(call, receiver, %{handle: @handle}),
                 runner: lifecycle_runner(db)
               )

      {wake, original, replacement} =
        health_receipt_redelivery!(db, receiver, @receipt_lineage)

      assert {:ok, false} =
               HarklightReceipts.drain(db, MapSet.new([original.seq, replacement]),
                 runner: fn argv -> send(self(), {:early_receipt, argv}) end
               )

      refute_received {:early_receipt, _}
      assert {:ok, []} = DB.query(db, "SELECT opId FROM harklight_handoff_receipts")

      assert {:ok, %{seq: ^replacement, wake_id: nil} = turn} =
               Ledger.claim_next(db, receiver.session_key, "replacement-receipt")

      assert :ok = Ledger.stamp_adapter(db, replacement, 1)
      record_prompt_dispatched!(db, turn, "Replacement display")

      assert :ok =
               Ledger.finish(db, replacement, "delivered", nil, owner_lease: turn.owner_lease)

      test_pid = self()
      accepted = start_supervised!({Agent, fn -> nil end})

      runner = fn
        ["journal-id"] ->
          frame(%{kind: "journal", journal_id: "fixture-journal"})

        ["retry", "--op-id", op, "--journal-id", "fixture-journal"] ->
          if Agent.get(accepted, & &1) == op do
            send(test_pid, {:health_receipt_replayed, op})
            receipt_result(op)
          else
            {JSON.encode!(%{kind: "operation_absent", op_id: op, journal_id: "fixture-journal"}),
             1}
          end

        ["receipt" | _] = argv ->
          op = List.last(argv)
          Agent.update(accepted, fn _ -> op end)
          send(test_pid, {:health_receipt_attempt, argv})
          {JSON.encode!(%{kind: "outcome_unknown", op_id: op}), 7}
      end

      opts = [db: db, runner: runner, retry_delay: 30_000]

      if @receipt_lineage == :restoration do
        # Exercise discovery by the replacement's live dispatch notification.
        assert {:ok, true} =
                 HarklightReceipts.drain(db, MapSet.new([replacement]), runner: runner)
      else
        # Startup also recovers a successful replacement whose notification was lost.
        start_supervised!({HarklightReceipts, opts})
      end

      assert_receive {:health_receipt_attempt,
                      [
                        "receipt",
                        "--item-id",
                        "request",
                        "--entry-id",
                        "health-chat",
                        "--agent",
                        "Replacement display",
                        "--rerouted",
                        "--op-id",
                        op
                      ]},
                     @manager_event_bound_ms

      assert {:ok, [[^wake, ^replacement, ^op, "fixture-journal", nil]]} =
               DB.query(
                 db,
                 "SELECT wakeId,turnSeq,opId,journalId,completedAt FROM harklight_handoff_receipts"
               )

      if @receipt_lineage == :cycle_release, do: assert(:ok = stop_supervised(HarklightReceipts))
      start_supervised!({HarklightReceipts, opts})
      assert_receive {:health_receipt_replayed, ^op}, @manager_event_bound_ms

      assert eventually(fn ->
               DB.query(
                 db,
                 "SELECT opId FROM harklight_handoff_receipts WHERE completedAt IS NOT NULL"
               ) == {:ok, [[op]]}
             end)

      refute_received {:health_receipt_attempt, _}
    end
  end

  test "startup discovery drains a backlog in short transactions with the same receipts",
       %{db: db, session: session} do
    turns =
      Enum.map(1..6, fn rev ->
        assert :ok =
                 HarklightWakes.capture_feed(
                   db,
                   @handle,
                   rev,
                   [feed_chat(rev, "request", "chat-#{rev}")],
                   :live
                 )

        assert {:ok, [[wake]]} =
                 DB.query(
                   db,
                   """
                   SELECT d.wakeId FROM harklight_wake_deliveries d
                   JOIN wakes w ON w.wakeId=d.wakeId WHERE w.deliveredTurnSeq IS NULL
                   """
                 )

        turn = deliver_discussion_turn!(db, wake, session.session_key)
        assert :ok = Ledger.stamp_adapter(db, turn.seq, 1)
        record_prompt_dispatched!(db, turn)
        assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
        turn.seq
      end)

    assert {:ok, [[first, last]]} = DB.query(db, "SELECT MIN(seq),MAX(seq) FROM turns")
    assert last - first + 1 >= length(turns)
    proxy = start_supervised!({TransactionCountingDB, {db, self()}})
    runner = fn _argv -> {"", 1} end
    receipts = "SELECT wakeId,turnSeq,argv FROM harklight_handoff_receipts ORDER BY wakeId"

    assert {:ok, true} =
             HarklightReceipts.drain(proxy, :all, runner: runner, discovery_batch_turns: 2)

    # One transaction per two turns, never one pass over the whole history.
    expected_batches = div(last - first + 2, 2)
    assert expected_batches >= 3
    for _ <- 1..expected_batches, do: assert_received(:write_transaction)
    refute_received :write_transaction

    assert {:ok, batched} = DB.query(db, receipts)
    assert batched |> Enum.map(&Enum.at(&1, 1)) |> Enum.sort() == turns

    # The same history discovered in one pass owes exactly the same receipts.
    assert {:ok, _} = DB.query(db, "DELETE FROM harklight_handoff_receipts")

    assert {:ok, true} =
             HarklightReceipts.drain(db, :all, runner: runner, discovery_batch_turns: 1_000_000)

    assert {:ok, ^batched} = DB.query(db, receipts)
  end

  test "a startup discovery range never scans every dispatch event", %{db: db} do
    sql = HarklightReceipts.discovery_sql("BETWEEN ?1 AND ?2")
    assert {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, [1, 500])
    details = Enum.map(plan, &List.last/1)

    refute Enum.any?(details, &(&1 =~ ~r/^SCAN (event|turn_lifecycle_events)\b/)),
           inspect(details)

    assert Enum.any?(details, &(&1 =~ ~r/^SEARCH event USING .*INDEX/)), inspect(details)
  end

  test "startup discovery batches keep the retry-root mapping and the lowest proving turn",
       %{db: db, session: session} do
    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "chat")], :live)

    assert {:ok, [[root]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    failed = deliver_discussion_turn!(db, root, session.session_key)
    assert :ok = Ledger.stamp_adapter(db, failed.seq, 1)
    record_prompt_dispatched!(db, failed)

    assert :ok =
             Ledger.finish(db, failed.seq, "failed_unknown", nil, owner_lease: failed.owner_lease)

    assert {:ok, [[retry]]} =
             DB.query(
               db,
               "SELECT w.wakeId FROM wakes w JOIN wake_retry_attempts r ON r.wakeId=w.wakeId WHERE r.rootWakeId=?1 AND w.state='pending'",
               [root]
             )

    retried = deliver_discussion_turn!(db, retry, session.session_key)
    assert :ok = Ledger.stamp_adapter(db, retried.seq, 1)
    record_prompt_dispatched!(db, retried)
    assert retried.seq > failed.seq

    runner = fn _argv -> {"", 1} end
    receipts = "SELECT wakeId,turnSeq,argv FROM harklight_handoff_receipts ORDER BY wakeId"

    assert {:ok, true} =
             HarklightReceipts.drain(db, :all, runner: runner, discovery_batch_turns: 1)

    assert {:ok, [[^root, seq, _argv]] = batched} = DB.query(db, receipts)
    assert seq == failed.seq
    assert {:ok, _} = DB.query(db, "DELETE FROM harklight_handoff_receipts")

    assert {:ok, true} =
             HarklightReceipts.drain(db, :all, runner: runner, discovery_batch_turns: 1_000_000)

    assert {:ok, ^batched} = DB.query(db, receipts)
  end

  for batch <- [:default, 1] do
    @receipt_batch batch

    test "one health redelivery receipt from both dispatch proofs, batch #{@receipt_batch}",
         %{db: db, session: session} do
      batch_opts =
        if @receipt_batch == :default, do: [], else: [discovery_batch_turns: @receipt_batch]

      test_original_and_replacement_receipt(db, session, batch_opts)
    end
  end

  defp test_original_and_replacement_receipt(db, session, batch_opts) do
    {wake, original, replacement} = health_receipt_redelivery!(db, session, :restoration, true)

    assert {:ok, %{seq: ^replacement, wake_id: nil} = turn} =
             Ledger.claim_next(db, session.session_key, "duplicate-receipt")

    assert :ok = Ledger.stamp_adapter(db, replacement, 1)
    record_prompt_dispatched!(db, turn, "Replacement display")

    runner =
      receipt_fixture_runner(fn args ->
        send(self(), {:unique_receipt, args})
        receipt_success()
      end)

    assert {:ok, false} = HarklightReceipts.drain(db, :all, [runner: runner] ++ batch_opts)

    assert_received {:unique_receipt,
                     [
                       "receipt",
                       "--item-id",
                       "request",
                       "--entry-id",
                       "health-chat",
                       "--agent",
                       "Original display"
                     ]}

    assert {:ok, false} =
             HarklightReceipts.drain(db, MapSet.new([original.seq, replacement]), runner: runner)

    assert {:ok, [[^wake, seq]]} =
             DB.query(db, "SELECT wakeId,turnSeq FROM harklight_handoff_receipts")

    assert seq == original.seq
    refute_received {:unique_receipt, _}
  end

  test "a definite receipt refusal retains the target and permits a new attempt", %{
    db: db,
    session: session
  } do
    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "chat")], :live)

    assert {:ok, [[wake]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    turn = deliver_discussion_turn!(db, wake, session.session_key)
    assert :ok = Ledger.stamp_adapter(db, turn.seq, 1)
    record_prompt_dispatched!(db, turn)

    test_pid = self()
    attempts = :atomics.new(1, [])

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "receipt-journal"})

      ["retry", "--op-id", op, "--journal-id", journal] ->
        {JSON.encode!(%{kind: "operation_absent", op_id: op, journal_id: journal}), 1}

      [
        "receipt",
        "--item-id",
        "request",
        "--entry-id",
        "chat",
        "--agent",
        "Origin",
        "--op-id",
        op
      ] ->
        send(test_pid, {:receipt_attempt, op})

        if :atomics.add_get(attempts, 1, 1) == 1 do
          {JSON.encode!(%{kind: "refused", operation: "receipt", op_id: op, error: "forbidden"}),
           2}
        else
          receipt_result(op)
        end
    end

    start_supervised!({Tightbeam.HarklightReceipts, db: db, runner: runner, retry_delay: 10})
    assert_receive {:receipt_attempt, first}, @manager_event_bound_ms
    assert_receive {:receipt_attempt, second}, @manager_event_bound_ms
    assert first != second

    assert eventually(fn ->
             DB.query(
               db,
               "SELECT opId FROM harklight_handoff_receipts WHERE completedAt IS NOT NULL"
             ) ==
               {:ok, [[second]]}
           end)
  end

  test "a refused follower eligibility read does not end an open feed", %{
    db: db,
    session: session,
    main: main
  } do
    follower = follower_session(db, main, "agent:feed:eligible")

    assert {:ok, _} =
             DB.query(
               db,
               """
               INSERT INTO harklight_wake_follows(followId,sessionKey,kind,handle,messageId,state,createdAt)
               VALUES('follower',?1,'conversation',?2,'','open',1)
               """,
               [follower.session_key, @handle]
             )

    assert {:ok, _} =
             DB.query(db, "UPDATE sessions SET host='other' WHERE sessionKey=?1", [
               session.session_key
             ])

    commands = fake_harklight_session_end_agent!()
    proxy = start_supervised!({RefusingHarklightDB, {db, self()}})
    prepare = "SELECT sessionKey,host,vendorSessionId,state"
    eligibility = "FROM harklight_wake_handles h"
    assert :ok = GenServer.call(proxy, {:refuse, prepare})
    assert :ok = GenServer.call(proxy, {:refuse, eligibility})
    test_pid = self()

    listener = fn manager, handle, _vendor ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, :follower_feed_started)
      receive do: (:stop -> :ok)
    end

    start_supervised!({HarklightWakes, db: proxy, listener: listener})
    assert_receive {:refused_sql, ^prepare}, @manager_event_bound_ms
    assert_receive {:refused_sql, ^eligibility}, @manager_event_bound_ms
    assert_receive :follower_feed_started, @manager_event_bound_ms
    refute File.exists?(commands)

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")
  end

  test "feed death keeps retry custody when the recovery read is refused", %{db: db} do
    proxy = start_supervised!({RefusingHarklightDB, {db, self()}})
    test_pid = self()

    listener = fn manager, handle, _vendor ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:feed_started, self()})
      receive do: (:exit_feed -> :ok)
    end

    start_supervised!({HarklightWakes, db: proxy, listener: listener, retry_delays: [10]})
    assert_receive {:feed_started, original}, @manager_event_bound_ms
    refused = "SELECT sessionKey,host,state FROM harklight_wake_handles WHERE handle"
    assert :ok = GenServer.call(proxy, {:refuse, refused})
    send(original, :exit_feed)
    assert_receive {:refused_sql, ^refused}, @manager_event_bound_ms
    assert_receive {:feed_started, restarted}, @manager_event_bound_ms
    assert original != restarted
  end

  test "Agent 0.2 filtered subprocess reopens from Tightbeam's checkpoint", %{db: db} do
    item = %{
      "item_id" => "server-item",
      "legacy_message_id" => "request",
      "sender" => "sender",
      "session" => @handle,
      "revision" => 1
    }

    chat =
      JSON.encode!(%{
        "kind" => "entry",
        "rev" => 14,
        "data" => %{
          "kind" => "reply",
          "author" => "person",
          "item_id" => "server-item",
          "entry_id" => "chat-1",
          "request_revision" => 1,
          "text" => "Resume me"
        }
      })

    lookup = JSON.encode!(%{"rev" => 14, "message" => item})

    fake_harklight_agent!("""
    case "$*" in
      'listen --follow --session #{@handle} --snapshot')
        printf '%s\n' '{"kind":"baseline","rev":12,"reason":"first_contact"}'
        printf '%s\n' '{"kind":"baseline_complete","rev":12}' '{"kind":"caught_up","rev":12}'
        exit 0
        ;;
      'listen --follow --session #{@handle} --after 12')
        printf '%s\\n' 'server returned HTTP 503: Some("retry_later") (request ID Some("transient-feed"))' >&2
        printf '%s\n' '#{chat}' '#{chat}' '{"kind":"caught_up","rev":15}'
        exec sleep 30
        ;;
      'message-get --item-id server-item')
        printf '%s\n' '#{lookup}'
        ;;
      *) exit 2 ;;
    esac
    """)

    start_supervised!({HarklightWakes, db: db, retry_delays: [20, 40]})

    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints WHERE handle=?1", [@handle]) ==
               {:ok, [[15]]}
           end)

    assert {:ok, [[line]]} = DB.query(db, "SELECT rawLine FROM harklight_wake_entries")
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_pauses")

    assert %{"session_handle" => @handle, "rev" => 14, "data" => %{"entry_id" => "chat-1"}} =
             JSON.decode!(line)
  end

  for mode <- [:batch, :sse] do
    test "Round 26 #{mode} keeps retrying the feed through restart from the committed cursor", %{
      db: db
    } do
      mode = unquote(mode)
      created_under_02!(db)
      chat = JSON.encode!(feed_chat(3, "request", "before-failure"))
      following = JSON.encode!(feed_chat(4, "request", "after-failure"))

      {first_frames, diagnostic, checkpoint, resume} = round26_feed_case(mode, chat)

      fake_harklight_agent!("""
      printf '%s\\n' "$*" >> "$0.calls"
      if [ ! -e "$0.resume" ]; then
        #{first_frames}
        printf '%s\\n' '#{diagnostic}' >&2
        exit 1
      fi
      [ "$*" = 'listen --follow --session #{@handle} #{resume}' ] || exit 2
      if [ '#{mode}' = batch ]; then
        printf '%s\\n' '{"kind":"baseline","rev":3}' '#{chat}' '{"kind":"baseline_complete","rev":3}'
      fi
      printf '%s\\n' '#{following}' '{"kind":"caught_up","rev":4}'
      exec sleep 30
      """)

      agent_path = System.find_executable("harklight-agent")
      calls = fn -> File.read!(agent_path <> ".calls") |> String.split("\n", trim: true) end
      opts = [db: db, retry_delays: [10, 20], feed_start_spacing_ms: 1]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          start_supervised!({HarklightWakes, opts})

          assert eventually(fn ->
                   File.exists?(agent_path <> ".calls") and length(calls.()) > 1
                 end)
        end)

      assert log =~ "internal_error"
      assert log =~ "#{mode}-request"
      assert log =~ "operation=listen"

      assert {:ok, [[error]]} = DB.query(db, "SELECT lastError FROM harklight_wake_handles")
      assert error =~ "internal_error"
      assert error =~ "#{mode}-request"
      assert {:ok, [[@handle]]} = DB.query(db, "SELECT handle FROM harklight_listener_outages")
      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_pauses")
      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
      assert {:ok, ^checkpoint} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

      assert :ok = stop_supervised(HarklightWakes)
      File.touch!(agent_path <> ".resume")
      start_supervised!({HarklightWakes, opts})

      assert eventually(fn ->
               DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[4]]}
             end)

      assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
      assert List.last(calls.()) == "listen --follow --session #{@handle} #{resume}"
    end
  end

  defp round26_feed_case(:batch, _chat) do
    {
      ":",
      ~s|listen: live updates paused: server returned HTTP 500: Some("internal_error") (request ID Some("batch-request"))|,
      [],
      "--snapshot"
    }
  end

  defp round26_feed_case(:sse, chat) do
    {
      "case \"$*\" in *--snapshot) printf '%s\\n' '{\"kind\":\"baseline\",\"rev\":2}' '{\"kind\":\"baseline_complete\",\"rev\":2}' '#{chat}' ;; esac",
      ~s|listen: live updates paused: internal_error (Request-Id Some("sse-request"))|,
      [[3]],
      "--after 3"
    }
  end

  @tag :pending_open_disabled
  test "default first open uses a snapshot without probing or creating pending state", %{db: db} do
    agent = fake_legacy_open_agent!()
    start_supervised!({HarklightWakes, db: db})
    assert_snapshot_open!(db, agent)
  end

  @tag :shared_feed
  @tag :pending_open_disabled
  test "flag-off opens an untouched shared conversation with pending delivery", %{db: db} do
    assert {:ok, [[0]]} =
             DB.query(db, "SELECT lastCursor FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])

    Application.put_env(:tightbeam, :harklight_shared_feed, false)

    assert {:ok, {:pending, {nil, nil}, nil}} =
             Tightbeam.HarklightFeedPosition.start(db, @handle, false)
  end

  for declaration <- [:missing, :other_sender] do
    @previous_declaration declaration
    @tag :shared_feed
    @tag :pending_open_disabled
    test "an empty shared read adopts an older named conversation with #{declaration} declaration",
         %{db: db} do
      with_hosted_account!()

      assert {:ok, _} =
               DB.query(db, "DELETE FROM harklight_scoped_resumes WHERE handle=?1", [@handle])

      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE harklight_send_operations SET payload=json_set(payload,'$.account','hosted') WHERE handle=?1",
                 [@handle]
               )

      if @previous_declaration == :other_sender do
        assert {:ok, _} =
                 DB.query(
                   db,
                   "INSERT INTO harklight_account_feeds(account,rev,owners) VALUES('hosted',8,?1)",
                   [JSON.encode!(["other"])]
                 )
      end

      assert :ok = HarklightWakes.ensure_schema(db)
      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_scoped_resumes")

      fake_harklight_agent!(
        """
        case "$*" in
          'read --all-sessions --pending --prepare --owner sender')
            printf '%s\\n' '{"kind":"baseline_prepared","answers":"all","rev":8,"token":"page"}'
            exit 0 ;;
          'read --all-sessions --pending --resume page --owner sender')
            printf '%s\\n' '{"kind":"baseline","rev":8}' '{"kind":"baseline_complete","rev":8}'
            exit 0 ;;
          'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
            printf '%s\\n' '{"kind":"caught_up","rev":8}' ;;
          *) exit 2 ;;
        esac
        exec sleep 30
        """,
        "0.2.34"
      )

      start_supervised!({HarklightWakes, db: db})

      assert eventually(fn ->
               DB.query(db, "SELECT account,owners,recoveryToken FROM harklight_account_feeds") ==
                 {:ok, [["hosted", JSON.encode!(["sender"]), nil]]} and
                 DB.query(db, "SELECT handle FROM harklight_scoped_resumes") == {:ok, [[@handle]]}
             end)

      assert {:ok, []} = DB.query(db, "SELECT eventId FROM harklight_wake_entries")
      :ok = stop_supervised(HarklightWakes)
      Application.put_env(:tightbeam, :harklight_shared_feed, false)

      assert {:ok, {:pending, {nil, nil}, nil}} =
               Tightbeam.HarklightFeedPosition.start(db, @handle, false)
    end
  end

  @tag :shared_feed
  test "a shared declaration and re-registration preserve a mixed legacy first-open hold", %{
    db: db,
    call: call
  } do
    restore_older_shared_state!(db)

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_wake_requests(senderId,messageId,handle) VALUES('sender','older',?1)",
               [@handle]
             )

    assert {:ok, _} =
             DB.transaction(db, fn txn ->
               Tightbeam.HarklightFeedPosition.adopt_shared_owners_in_txn(txn, "", ["sender"])
             end)

    assert %{state: "registered"} = HarklightWakes.register(db, call)
    Application.put_env(:tightbeam, :harklight_shared_feed, false)

    for pending_open? <- [false, true] do
      Application.put_env(:tightbeam, :harklight_pending_open_enabled, pending_open?)

      assert {:error, "harklight_first_open_pending", _} =
               HarklightWakes.first_open_pending(db, @handle)
    end
  end

  @tag :shared_feed
  @tag :pending_open_disabled
  test "a stale shared declaration does not change a later scoped first open", %{
    db: db,
    call: call
  } do
    restore_older_shared_state!(db)
    Application.put_env(:tightbeam, :harklight_shared_feed, false)

    handle = "2ee5963c-a355-4ec8-9478-38a329684a69"
    op = "7b376fa4-ecba-41ad-8336-0dc62028f160"

    payload =
      @payload
      |> JSON.decode!()
      |> put_in(["request", "session_handle"], handle)
      |> put_in(["request", "message", "message_id"], "other")
      |> JSON.encode!()

    result =
      @result
      |> JSON.decode!()
      |> Map.merge(%{"session" => handle, "request" => "other"})
      |> JSON.encode!()

    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, op, payload)

    assert %{state: "registered"} =
             HarklightWakes.bind_send(db, call, op, payload, result, handle, "sender", "other")

    assert :ok = HarklightWakes.ensure_schema(db)
    assert {:ok, :snapshot} = Tightbeam.HarklightFeedPosition.start(db, handle, false)
  end

  defp restore_older_shared_state!(db) do
    assert {:ok, _} =
             DB.query(db, "DELETE FROM harklight_scoped_resumes WHERE handle=?1", [@handle])

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_account_feeds(account,rev,owners) VALUES('',1,?1)",
               [
                 JSON.encode!(["sender"])
               ]
             )
  end

  @tag :pending_open_disabled
  test "default first-open hold still requires explicit retry for an older conversation", %{
    db: db
  } do
    migrated_from_01!(db)

    assert {:error, "harklight_first_open_pending", _} =
             HarklightWakes.first_open_pending(db, @handle)

    agent = fake_legacy_open_agent!()
    start_supervised!({HarklightWakes, db: db})
    assert %{counts: %{listening: 0}} = HarklightWakes.retry_command(db, %{params: %{all: true}})
    refute File.exists?(agent <> ".calls")

    # The startup check of the held conversation answers a retry as in
    # progress until it has ended.
    await_manager_state(HarklightWakes, &(&1.workers == %{} and &1.admission_queue == []))

    assert %{counts: %{listening: 1}} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    assert_snapshot_open!(db, agent)
  end

  defp fake_legacy_open_agent! do
    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        *--snapshot)
          printf '%s\n' '{"kind":"baseline","rev":3}' '{"kind":"baseline_complete","rev":3}'
          printf '%s\n' '{"kind":"caught_up","rev":3}'
          exec sleep 30
          ;;
        *) exit 2 ;;
      esac
      """,
      "0.2.5",
      log_version: true
    )

    System.find_executable("harklight-agent")
  end

  defp assert_snapshot_open!(db, agent) do
    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[3]]}
           end)

    # Every listener start asks an Agent it has not yet asked its version.
    assert File.read!(agent <> ".calls") ==
             "--version\nlisten --follow --session #{@handle} --snapshot\n"

    assert {:ok, []} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE name='harklight_pending_opens'")
  end

  test "startup preserves historical wakes and an explicit retry opens what is still waiting",
       %{db: db} do
    migrated_from_01!(db)
    historical = event(41, "discussion", "Historical wake")
    assert :ok = HarklightWakes.capture_line(db, @handle, historical)

    migrated_item = %{
      "item_id" => "migrated-item",
      "legacy_message_id" => "request",
      "sender" => "sender",
      "session" => @handle,
      "revision" => 1
    }

    message = JSON.encode!(%{"kind" => "message", "message" => migrated_item})
    chat = JSON.encode!(feed_chat(2, "migrated-item", "migrated-entry"))

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'read --session #{@handle} --pending --prepare')
          printf '%s\n' '{"answers":"all","kind":"baseline_prepared","rev":2,"session":"#{@handle}","token":"T"}'
          ;;
        'read --session #{@handle} --pending --resume T')
          printf '%s\n' '{"kind":"baseline","rev":2,"reason":"first_contact"}'
          printf '%s\n' '#{chat}' '{"kind":"baseline_complete","rev":2}'
          ;;
        'message-get --item-id migrated-item')
          printf '%s\n' '#{message}'
          ;;
        'listen --follow --session #{@handle} --after 2 --on-expired exit')
          printf '%s\n' '{"kind":"caught_up","rev":2}'
          exec sleep 30
          ;;
        *) exit 2 ;;
      esac
      """,
      "0.2.5"
    )

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db})
    refute eventually(fn -> File.exists?(agent <> ".calls") end, 60)

    assert %{counts: %{listening: 1}} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[2]]}
           end)

    assert {:ok, [["41", 41, ^historical], [id, 42, line]]} =
             DB.query(
               db,
               "SELECT eventId,feedCursor,rawLine FROM harklight_wake_entries ORDER BY feedCursor"
             )

    assert String.starts_with?(id, "v2_")

    assert %{
             "item_id" => "migrated-item",
             "request" => %{"message_id" => "request", "sender_id" => "sender"},
             "data" => %{"entry_id" => "migrated-entry"}
           } = JSON.decode!(line)
  end

  test "Agent 0.2 feed commits its baseline atomically and replays each wake once", %{
    db: db,
    session: session
  } do
    item = %{
      "item_id" => "server-item",
      "legacy_message_id" => "request",
      "sender" => "sender",
      "session" => @handle,
      "revision" => 1
    }

    chat = %{
      "kind" => "entry",
      "rev" => 8,
      "item" => item,
      "data" => %{
        "kind" => "reply",
        "author" => "person",
        "item_id" => "server-item",
        "entry_id" => "chat-1",
        "request_revision" => 1,
        "text" => "Continue"
      }
    }

    terminal = %{
      "kind" => "message",
      "rev" => 11,
      "data" =>
        Map.put(item, "terminal", %{"state" => "answered", "at_ms" => 12, "answer" => nil})
    }

    assert {:error, "unexpected_feed_record"} =
             HarklightWakes.capture_feed(db, @handle, 11, [chat, %{"rev" => 10}], :baseline)

    assert {:ok, []} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    assert {:ok, []} = DB.query(db, "SELECT eventId FROM harklight_wake_entries")

    assert :ok = HarklightWakes.capture_feed(db, @handle, 11, [terminal, chat], :baseline)
    assert :ok = HarklightWakes.capture_feed(db, @handle, 15, [%{terminal | "rev" => 15}], :live)
    assert :ok = HarklightWakes.capture_feed(db, @handle, 18, [], :live)
    assert {:ok, [[18]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

    assert {:ok, [[chat_line], [answer_line]]} =
             DB.query(db, "SELECT rawLine FROM harklight_wake_entries ORDER BY feedCursor")

    assert %{"data" => %{"entry_id" => "chat-1"}, "item_id" => "server-item"} =
             JSON.decode!(chat_line)

    assert %{"data" => %{"terminal" => %{"answer" => nil}}, "item_id" => "server-item"} =
             JSON.decode!(answer_line)

    turn = running_receipt_turn!(db, session.session_key)

    assert {:ok, _} =
             DB.query(
               db,
               """
               UPDATE wakes SET deliveredTurnSeq=?1
               WHERE wakeId IN (SELECT wakeId FROM harklight_wake_entries)
               """,
               [turn.seq]
             )

    parent = self()

    runner = fn argv ->
      send(parent, {:receipt, argv})

      {JSON.encode!(%{
         "kind" => "committed",
         "operation" => "receipt",
         "response" => %{"status" => "recorded"}
       }), 0}
    end

    assert :ok =
             receipt_for_test(
               db,
               turn.seq,
               session.session_key,
               "Origin",
               runner: runner
             )

    refute_received {:receipt, _}

    record_prompt_dispatched!(db, turn)

    assert :ok =
             receipt_for_test(
               db,
               turn.seq,
               session.session_key,
               "Origin",
               runner: runner
             )

    assert_received {:receipt,
                     [
                       "receipt",
                       "--item-id",
                       "server-item",
                       "--entry-id",
                       "chat-1",
                       "--agent",
                       "Origin"
                     ]}

    assert_received {:receipt, ["receipt", "--item-id", "server-item", "--agent", "Origin"]}
    refute_received {:receipt, _}
  end

  test "legacy Agent Progress settles as Progress and routes replies across updates", %{
    db: db,
    call: call
  } do
    assert_progress_send(db, call, "fyi", {"unknown option --local", 2})
  end

  test "Agent Progress capability selects native syntax and preserves settlement and Chat", %{
    db: db,
    call: call
  } do
    capabilities =
      JSON.encode!(%{
        "cli_features" => %{"progress_kind" => true},
        "progress_wire" => "legacy"
      })

    assert_progress_send(db, call, "progress", {capabilities, 0})
  end

  test "progress send forwards message fields and returns the Agent prepare refusal", %{
    db: db,
    call: call
  } do
    base = %{
      harklight_session: "new",
      sender_id: "sender",
      title: "Question",
      importance: "high",
      progress: 42,
      progress_stage: " Review "
    }

    cases = [
      {%{message_type: "request"}, ["--type", "request"], []},
      {%{message_kind: "progress"}, ["--kind", "progress"], []},
      {%{message_type: "fyi", choices: ["Proceed"]}, ["--type", "fyi"], ["--choice", "Proceed"]},
      {%{answer_ui: "cover.json"}, ["--answer-ui", "cover.json"], []},
      {%{message_type: "request", choices: ["Proceed"], reply: true}, ["--type", "request"],
       ["--choice", "Proceed"]}
    ]

    reason = "Harklight refused the supplied combination"

    for {fields, message_args, choices} <- cases do
      runner = fn
        ["journal-id"] ->
          {JSON.encode!(%{"kind" => "journal", "journal_id" => "journal-1"}), 0}

        ["send", "--prepare", "--op-id", key | args] ->
          {display_name_args, args} =
            Enum.split_with(args, &String.starts_with?(&1, "--display-name="))

          assert display_name_args == ["--display-name=Origin"]

          assert args ==
                   ["--session", "new", "--sender-id", "sender", "--title", "Question"] ++
                     message_args ++
                     ["--importance", "high"] ++
                     ["--progress", "42", "--progress-stage", " Review "] ++ choices

          {JSON.encode!(%{
             "kind" => "refused",
             "operation" => "send",
             "op_id" => key,
             "error" => "invalid_field",
             "reason" => reason
           }), 2}
      end

      assert %{outcome: "refused", code: "invalid_field", reason: ^reason} =
               HarklightSend.send_request(db, %{call | params: Map.merge(base, fields)},
                 runner: runner
               )
    end
  end

  test "progress send retains answer UI conflicts with choices and reply", %{db: db, call: call} do
    base = %{
      harklight_session: "new",
      sender_id: "sender",
      title: "Question",
      message_type: "request",
      answer_ui: "cover.json"
    }

    for progress <- [%{}, %{progress: 42, progress_stage: "Review"}],
        {controls, conflict} <- [
          {%{choices: ["Proceed"]}, "--choices-json"},
          {%{reply: true}, "--reply"},
          {%{choices: ["Proceed"], reply: true}, "--choices-json and --reply"}
        ] do
      params = base |> Map.merge(progress) |> Map.merge(controls)

      reason =
        "--answer-ui carries its own inputs: remove #{conflict}, or drop --answer-ui and use --choices-json/--reply"

      assert %{
               outcome: "failed",
               code: "harklight_answer_ui_has_answer_controls",
               reason: ^reason
             } =
               HarklightSend.send_request(db, %{call | params: params},
                 runner: fn _ -> flunk("conflicting answer controls reached the Agent") end
               )
    end
  end

  test "progress send still checks percent, stage and type presence before preparing", %{
    db: db,
    call: call
  } do
    params = %{harklight_session: "new", sender_id: "sender", title: "Update"}

    for fields <- [
          %{progress: 101, progress_stage: "Review"},
          %{progress: 42},
          %{progress: 42, progress_stage: " "},
          %{progress_stage: "Review"},
          %{progress_note: "Review"},
          %{message_type: "progress"}
        ] do
      assert %{outcome: "failed", code: "invalid_harklight_progress"} =
               HarklightSend.send_request(db, %{call | params: Map.merge(params, fields)},
                 runner: fn _ -> flunk("invalid progress reached the Agent") end
               )
    end
  end

  defp assert_progress_send(db, call, agent_type, capabilities) do
    new_handle = "a04e215a-59f6-45e9-801c-f28fff255dbd"

    metadata = %{
      "sender" => "sender",
      "session" => new_handle,
      "message" => %{
        "message_type" => "fyi",
        "title" => "A new send",
        "display_name" => "Origin",
        "progress" => %{"percent" => 4, "stage" => "Start"}
      },
      "files" => [],
      "supersedes" => nil,
      "supersedes_local" => []
    }

    runner = fn
      ["capabilities", "--local"] ->
        capabilities

      ["journal-id"] ->
        {JSON.encode!(%{"kind" => "journal", "journal_id" => "journal-1"}), 0}

      [
        "send",
        "--prepare",
        "--op-id",
        key,
        "--session",
        "new",
        "--sender-id",
        "sender",
        "--title",
        "A new send",
        "--type",
        ^agent_type,
        "--display-name=Origin",
        "--progress",
        "4",
        "--progress-stage",
        "Start"
      ] ->
        {JSON.encode!(%{
           "kind" => "prepared",
           "operation" => "send",
           "op_id" => key,
           "request_id" => key,
           "session_handle" => new_handle,
           "prepared" => metadata
         }), 0}

      ["send", "--execute", "--op-id", key] ->
        assert %{state: "pending", handle: ^new_handle, op_id: ^key} =
                 HarklightLifecycle.lookup(db, key)

        {JSON.encode!(%{"kind" => "outcome_unknown", "op_id" => key}), 7}

      [
        "progress",
        "--session",
        ^new_handle,
        "--request",
        "server-item",
        "--percent",
        "42",
        "--stage",
        "Review",
        "--op-id",
        key
      ] ->
        {JSON.encode!(%{
           "kind" => "committed",
           "operation" => "progress",
           "op_id" => key,
           "response" => %{"message" => %{"item_id" => "server-item", "revision" => 2}}
         }), 0}

      ["retry", "--op-id", key, "--journal-id", "journal-1"] ->
        {JSON.encode!(%{
           "kind" => "committed",
           "operation" => "send",
           "op_id" => key,
           "request_id" => key,
           "item_id" => "server-item",
           "prepared" => metadata,
           "response" => %{
             "rev" => 2,
             "message" => %{
               "item_id" => "server-item",
               "revision" => 1,
               "session" => new_handle,
               "sender" => "sender"
             }
           }
         }), 0}
    end

    params = %{
      harklight_session: "new",
      sender_id: "sender",
      title: "A new send",
      message_type: "progress",
      progress: 4,
      progress_stage: "Start",
      reply: true
    }

    assert %{outcome: "outcome_unknown", message_type: "progress", op_id: key} =
             pending = HarklightSend.send_request(db, %{call | params: params}, runner: runner)

    refute Map.has_key?(pending, :message_id)

    assert %{
             outcome: "committed",
             message_id: "server-item",
             wake_effect: "subscribed",
             message_type: "progress",
             message_type_label: "Progress",
             progress_chat_notice: notice
           } =
             settled = HarklightSend.settle(db, %{call | params: %{op_id: key}}, runner: runner)

    assert get_in(settled, [:result, "prepared", "message", "message_type"]) == "progress"

    assert %{
             state: "committed",
             message_id: "server-item",
             op_id: ^key,
             request: %{
               "message" => %{"message_type" => "progress"},
               "prepared" => ^metadata
             }
           } =
             HarklightLifecycle.lookup(db, "server-item")

    assert notice =~ "Sent as Progress"

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               new_handle,
               3,
               [feed_chat(3, "server-item", "before-update")],
               :live
             )

    update = %{call | params: %{message_id: "server-item", percent: 42, stage: "Review"}}

    assert %{outcome: "committed", message_type: "progress", revision: 2, wake_effect: "kept"} =
             HarklightSend.change_request(db, update, "progress", runner: runner)

    entry = put_in(feed_chat(5, "server-item", "after-update"), ["data", "request_revision"], 2)
    assert :ok = HarklightWakes.capture_feed(db, new_handle, 5, [entry], :live)

    assert {:ok, [["server-item", origin], ["server-item", origin]]} =
             DB.query(
               db,
               """
               SELECT entries.messageId, wakes.sessionKey FROM harklight_wake_entries entries
               JOIN wakes ON wakes.wakeId = entries.wakeId ORDER BY entries.feedCursor
               """
             )

    assert origin == call.session_key
  end

  test "Agent 0.2 Progress settles its exact operation against a migrated item", %{
    db: db,
    call: call
  } do
    migrated_from_01!(db)
    parent = self()
    call = %{call | params: %{message_id: "request", percent: 42, stage: "Review"}}

    runner = fn
      ["message-get", "--sender-id", "sender", "--message-id", "request"] ->
        {JSON.encode!(%{
           "message" => %{"sender" => "sender", "session" => @handle, "item_id" => "item-1"}
         }), 0}

      ["journal-id"] ->
        {JSON.encode!(%{"kind" => "journal", "journal_id" => "journal-1"}), 0}

      [
        "progress",
        "--session",
        @handle,
        "--request",
        "item-1",
        "--percent",
        "42",
        "--stage",
        "Review",
        "--op-id",
        key
      ] ->
        send(parent, {:progress_op, key})
        {JSON.encode!(%{"kind" => "outcome_unknown", "op_id" => key}), 7}

      ["retry", "--op-id", key, "--journal-id", "journal-1"] ->
        send(parent, {:retried_op, key})

        {JSON.encode!(%{
           "kind" => "committed",
           "operation" => "progress",
           "op_id" => key,
           "response" => %{"message" => %{"item_id" => "item-1", "revision" => 7}}
         }), 0}
    end

    assert %{outcome: "outcome_unknown", op_id: key} =
             HarklightSend.change_request(db, call, "progress", runner: runner)

    assert_received {:progress_op, ^key}

    assert %{state: "pending", item_id: "item-1", journal_id: "journal-1"} =
             HarklightLifecycle.lookup_change(db, "request")

    assert %{outcome: "committed", message_type: "progress", revision: 7, wake_effect: "kept"} =
             HarklightSend.settle(db, %{call | params: %{message_id: "request"}}, runner: runner)

    assert_received {:retried_op, ^key}
  end

  test "opaque matching persists bindings from markless pages and captures replies and answers without aliases",
       %{db: db} do
    enable_item_id_capture!(db)
    migrated_from_01!(db)
    refute HarklightItemIds.enabled?()
    assert {:ok, 1} = HarklightItemIds.capture_status(db)

    item = %{
      "item_id" => "opaque-item",
      "sender" => "sender",
      "session" => @handle,
      "revision" => 1
    }

    migration_row = Map.put(item, "legacy_message_id", "request")

    runner = fn
      ["messages"] ->
        {JSON.encode!(%{
           "messages" => [
             %{migration_row | "sender" => "another-sender", "item_id" => "wrong-sender"},
             %{migration_row | "session" => "another-session", "item_id" => "wrong-session"}
           ],
           "next_page" => "next"
         }), 0}

      ["messages", "--page", "next"] ->
        {JSON.encode!(%{"messages" => [migration_row]}), 0}
    end

    assert {:ok, _} = HarklightBounces.read_pass(db, runner: runner)
    assert {:ok, 0} = HarklightItemIds.capture_status(db)
    Application.delete_env(:tightbeam, :harklight_item_id_capture)
    enable_item_id_matching!(db)
    assert :ok = HarklightItemIds.ensure_handle(db, @handle)

    assert {:ok, [[@handle, "sender", "request", "opaque-item"]]} =
             DB.query(db, "SELECT handle,senderId,messageId,itemId FROM harklight_item_ids")

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               3,
               [
                 %{"kind" => "message", "rev" => 1, "data" => item},
                 feed_chat(2, "opaque-item", "opaque-reply"),
                 %{
                   "kind" => "message",
                   "rev" => 3,
                   "data" =>
                     Map.put(item, "terminal", %{
                       "state" => "answered",
                       "at_ms" => 50,
                       "answer" => nil
                     })
                 }
               ],
               :live
             )

    assert {:ok, [["request", "discussion"], ["request", "terminal"]]} =
             DB.query(
               db,
               "SELECT messageId,entryKind FROM harklight_wake_entries ORDER BY feedCursor"
             )
  end

  test "opaque account view uses the saved binding and preserves write refusals", %{
    db: db,
    call: call
  } do
    enable_item_id_capture!(db)
    migrated_from_01!(db)
    import_item_id!(db)
    Application.delete_env(:tightbeam, :harklight_item_id_capture)
    enable_item_id_matching!(db)
    call = %{call | params: %{message_id: "request", title: "Revised", base_revision: 1}}

    runner = fn
      ["message-get", "--item-id", "opaque-item"] ->
        account_item("sender")

      ["journal-id"] ->
        {JSON.encode!(%{"kind" => "journal", "journal_id" => "journal"}), 0}

      ["revise", "--item-id", "opaque-item" | args] ->
        key = List.last(args)

        {JSON.encode!(%{
           "kind" => "refused",
           "operation" => "revise",
           "op_id" => key,
           "status" => 404,
           "error" => "not_found"
         }), 2}
    end

    assert %{outcome: "refused", code: "not_found"} =
             HarklightSend.change_request(db, call, "revise", runner: runner)

    assert %{outcome: "refused", code: "harklight_result_mismatch"} =
             HarklightSend.change_request(db, call, "revise",
               runner: fn ["message-get", "--item-id", "opaque-item"] ->
                 account_item("another-sender")
               end
             )

    for {status, token} <- [{2, "ambiguous_message_id"}, {5, "unsupported"}] do
      assert %{outcome: "refused", code: ^token} =
               HarklightSend.change_request(db, call, "revise",
                 runner: fn ["message-get", "--item-id", "opaque-item"] ->
                   {JSON.encode!(%{
                      "kind" => "refused",
                      "operation" => "message-get",
                      "error" => token
                    }), status}
                 end
               )
    end

    wrong_session = put_in(call.params[:handle], "5365335c-b23c-4f66-8248-2c6f3bd7c03f")

    assert %{outcome: "refused", code: "harklight_session_mismatch"} =
             HarklightSend.change_request(db, wrong_session, "revise",
               runner: fn _ -> flunk("query after wrong session") end
             )
  end

  test "an uncaptured old message refuses before querying an Agent", %{db: db, call: call} do
    enable_item_id_matching!(db)
    migrated_from_01!(db)
    call = %{call | params: %{message_id: "request"}}

    assert %{
             code: "harklight_item_id_unmapped",
             outcome: "refused",
             message_id: "request",
             reason: reason
           } =
             HarklightSend.change_request(db, call, "retract",
               runner: fn _ -> flunk("uncaptured ID must not reach the Agent") end
             )

    assert reason =~ "message request"
    assert HarklightLifecycle.lookup_change(db, "request") == nil
  end

  defp enable_item_id_capture!(db) do
    Application.put_env(:tightbeam, :harklight_item_id_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :harklight_item_id_capture) end)
    assert :ok = HarklightItemIds.ensure_schema(db)
  end

  defp enable_item_id_matching!(db) do
    Application.put_env(:tightbeam, :harklight_item_id_matching, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :harklight_item_id_matching) end)
    assert :ok = HarklightItemIds.ensure_schema(db)
  end

  defp import_item_id!(db) do
    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               HarklightItemIds.import_in_txn(txn, [
                 %{
                   "item_id" => "opaque-item",
                   "legacy_message_id" => "request",
                   "sender" => "sender",
                   "session" => @handle
                 }
               ])
             end)
  end

  defp account_item(sender) do
    {JSON.encode!(%{
       "rev" => 1,
       "view" => "account",
       "item" => %{"item_id" => "opaque-item", "sender" => sender, "as" => "knock"}
     }), 0}
  end

  test "a missing migrated Progress item preserves the definite Agent refusal", %{
    db: db,
    call: call
  } do
    migrated_from_01!(db)
    call = %{call | params: %{message_id: "request", percent: 42, stage: "Review"}}

    runner = fn ["message-get", "--sender-id", "sender", "--message-id", "request"] ->
      missing_legacy_item()
    end

    assert %{outcome: "refused", code: "not_found", wake_effect: "none"} =
             HarklightSend.change_request(db, call, "progress", runner: runner)

    assert HarklightLifecycle.lookup_change(db, "request") == nil
  end

  test "custody successor receives future replies on the original handle", %{
    db: db,
    session: session,
    main: main
  } do
    successor =
      Org.create(db, %{
        session_key: "agent:successor:one",
        display_name: "Successor",
        owner_user_id: "owner",
        origin: "user:owner",
        spawned_by: main.session_key,
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    origin_key = session.session_key
    successor_key = successor.session_key

    assert %{"eventId" => _} =
             Tightbeam.Gateway.handlers(%{db: db})["session-custody-transfer"].(%{
               principal: {:user, "owner"},
               params: %{
                 from_session_key: origin_key,
                 to_session_key: successor_key,
                 idempotency_key: "receiver-succession"
               }
             })

    assert {:ok, [[^origin_key, ^successor_key]]} =
             DB.query(
               db,
               "SELECT sessionKey,currentReceiverSessionKey FROM harklight_wake_handles"
             )

    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "Later"))

    assert {:ok, [[^successor_key]]} =
             DB.query(db, "SELECT sessionKey FROM wakes WHERE origin='process:tightbeam'")

    assert {:ok, [[^successor_key]]} =
             DB.query(db, "SELECT sessionKey FROM harklight_wake_deliveries")

    assert {:ok, [[^origin_key, ^successor_key]]} =
             DB.query(
               db,
               "SELECT sessionKey,currentReceiverSessionKey FROM harklight_send_operations"
             )

    assert {:ok, {:origin_retired, ^successor_key, [@handle], []}} =
             DB.transaction(db, fn txn ->
               HarklightWakes.retirement_handoff_in_txn(txn, successor_key)
             end)
  end

  test "filtered feed replay delivers one wake to the custody successor", %{
    db: db,
    session: session,
    main: main
  } do
    successor = follower_session(db, main, "agent:feed:successor")

    assert %{"eventId" => _} =
             Tightbeam.Gateway.handlers(%{db: db})["session-custody-transfer"].(%{
               principal: {:user, "owner"},
               params: %{
                 from_session_key: session.session_key,
                 to_session_key: successor.session_key,
                 idempotency_key: "feed-successor"
               }
             })

    Org.retire(db, session.session_key, "user:owner", 60_000)
    chat = feed_chat(12, "request", "entry-1")
    assert :ok = HarklightWakes.capture_feed(db, @handle, 12, [chat], :live)
    assert :ok = HarklightWakes.capture_feed(db, @handle, 15, [%{chat | "rev" => 15}], :live)

    receiver = successor.session_key
    assert {:ok, [[^receiver]]} = DB.query(db, "SELECT sessionKey FROM harklight_wake_deliveries")
    assert {:ok, [[^receiver]]} = DB.query(db, "SELECT sessionKey FROM wakes")
  end

  test "filtered feed ignores an item without a registered send", %{db: db} do
    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               12,
               [feed_chat(12, "foreign", "entry-1")],
               :live
             )

    assert {:ok, [[12]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    assert {:ok, []} = DB.query(db, "SELECT eventId FROM harklight_wake_entries")
    assert {:ok, []} = DB.query(db, "SELECT wakeId FROM wakes")
  end

  test "filtered feed does not advance after retirement with no active receiver", %{
    db: db,
    session: session,
    main: main
  } do
    Org.retire(db, main.session_key, "user:owner", 60_000)
    Org.retire(db, session.session_key, "user:owner", 60_000)

    assert {:error, _reason} =
             HarklightWakes.capture_feed(
               db,
               @handle,
               12,
               [feed_chat(12, "request", "entry-1")],
               :live
             )

    assert {:ok, []} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    assert {:ok, []} = DB.query(db, "SELECT wakeId FROM wakes")
  end

  defp feed_superseded(rev, item) do
    %{
      "kind" => "message",
      "rev" => rev,
      "data" => %{
        "item_id" => item,
        "session" => @handle,
        "revision" => 1,
        "sender" => "sender",
        "terminal" => %{"state" => "superseded", "at_ms" => rev}
      }
    }
  end

  defp v2_chat_line(rev, text) do
    feed_chat(rev, "request", "entry-#{rev}")
    |> put_in(["data", "text"], text)
    |> Map.put("session_handle", @handle)
    |> JSON.encode!()
  end

  defp feed_chat(rev, item, entry) do
    %{
      "kind" => "entry",
      "rev" => rev,
      "data" => %{
        "item_id" => item,
        "entry_id" => entry,
        "request_revision" => 1,
        "kind" => "reply",
        "author" => "person",
        "text" => "Reply"
      }
    }
  end

  defp claimed_prompt(db, wake_id, prompt) do
    {:ok, decorated} =
      DB.transaction(db, &HarklightLifecycle.decorate_turn_in_txn(&1, wake_id, prompt))

    decorated
  end

  defp entry_wake(db, entry_kind) do
    {:ok, [[wake_id]]} =
      DB.query(db, "SELECT wakeId FROM harklight_wake_entries WHERE entryKind=?1", [entry_kind])

    wake_id
  end

  defp capture_late_chat(db, closes_at) do
    chat =
      feed_chat(1, "request", "late")
      |> put_in(["data", "chat_window"], %{"closes_at_ms" => closes_at, "minutes_left" => 99})

    assert :ok = HarklightWakes.capture_feed(db, @handle, 1, [chat], :live)
  end

  @postclose_clause "This chat was sent after the message closed. Chat closes in "

  test "a chat after the message closes carries the minutes left when the agent receives it", %{
    db: db
  } do
    capture_late_chat(db, System.system_time(:millisecond) + 6 * 60_000 + 30_000)
    prompt = claimed_prompt(db, entry_wake(db, "discussion"), "base")

    assert prompt =~
             "base\n\n" <>
               @postclose_clause <>
               "7 minutes; to continue after that, send a new Harklight."

    # A reclaimed turn keeps its first clause rather than stacking another.
    assert claimed_prompt(db, entry_wake(db, "discussion"), prompt) == prompt
  end

  test "a chat received after its window reports no minutes left", %{db: db} do
    capture_late_chat(db, System.system_time(:millisecond) - 5 * 60_000)

    assert claimed_prompt(db, entry_wake(db, "discussion"), "base") =~
             @postclose_clause <> "0 minutes;"
  end

  test "one minute left reads in the singular", %{db: db} do
    capture_late_chat(db, System.system_time(:millisecond) + 30_000)

    assert claimed_prompt(db, entry_wake(db, "discussion"), "base") =~
             @postclose_clause <> "1 minute; to continue after that, send a new Harklight."
  end

  test "a claimed batch and its retry each carry one fresh post-close clause", %{
    db: db,
    session: session
  } do
    alias Tightbeam.NoticeBatcher
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
    capture_late_chat(db, System.system_time(:millisecond) + 6 * 60_000 + 30_000)
    root = entry_wake(db, "discussion")

    assert [carrier] = NoticeBatcher.recover(db, System.system_time(:millisecond) + 1)
    assert {:ok, turn} = Ledger.claim_next(db, session.session_key, "postclose-test")
    assert turn.wake_id == carrier
    assert turn.prompt =~ @postclose_clause <> "7 minutes;"
    assert :ok = Ledger.finish(db, turn.seq, "failed", nil, owner_lease: turn.owner_lease)

    assert {:ok, [["wr_" <> _, retry_due]]} =
             DB.query(
               db,
               "SELECT r.wakeId,w.dueAt FROM wake_retry_attempts r JOIN wakes w ON w.wakeId=r.wakeId WHERE r.rootWakeId=?1 AND w.state='pending'",
               [root]
             )

    # The window moved on before the retry; its clause shows the new time left.
    {:ok, _} =
      DB.query(
        db,
        "UPDATE harklight_wake_entries SET rawLine=json_set(rawLine,'$.entry.chat_window.closes_at_ms',?1) WHERE wakeId=?2",
        [System.system_time(:millisecond) + 2 * 60_000 + 30_000, root]
      )

    assert [_retry_carrier] =
             NoticeBatcher.recover(db, max(retry_due, System.system_time(:millisecond)) + 1)

    assert {:ok, retry} = Ledger.claim_next(db, session.session_key, "postclose-test")
    assert retry.prompt =~ @postclose_clause <> "3 minutes;"

    assert length(String.split(retry.prompt, "This chat was sent after the message closed.")) ==
             2
  end

  test "a reused prompt's earlier clause is replaced with a fresh one", %{db: db} do
    capture_late_chat(db, System.system_time(:millisecond) + 60_000)

    stale =
      "base\n\n" <>
        @postclose_clause <> "9 minutes; to continue after that, send a new Harklight."

    assert claimed_prompt(db, entry_wake(db, "discussion"), stale) ==
             "base\n\n" <>
               @postclose_clause <> "1 minute; to continue after that, send a new Harklight."
  end

  test "a second recipient's delivery carries the clause; the agent's own reply does not", %{
    db: db,
    main: main
  } do
    follower = follower_session(db, main, "agent:postclose-follower")

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO harklight_wake_follows(followId,handle,sessionKey,kind,senderId,messageId,state,createdAt) VALUES('f-postclose',?1,?2,'conversation',NULL,'','open',1)",
        [@handle, follower.session_key]
      )

    capture_late_chat(db, System.system_time(:millisecond) + 60_000)

    assert {:ok, [[follower_wake]]} =
             DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries WHERE sessionKey=?1", [
               follower.session_key
             ])

    refute follower_wake == entry_wake(db, "discussion")
    assert claimed_prompt(db, follower_wake, "base") =~ @postclose_clause <> "1 minute;"

    {:ok, _} = DB.query(db, "UPDATE harklight_wake_entries SET entryAuthor='agent'")
    assert claimed_prompt(db, follower_wake, "base") == "base"
  end

  test "a chat without a chat window carries no post-close clause", %{db: db} do
    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "open")], :live)

    assert claimed_prompt(db, entry_wake(db, "discussion"), "base") == "base"
  end

  test "retirement transfers pending and later chats through a conversation follow", %{
    db: db,
    session: session,
    main: main
  } do
    line = v2_chat_line(1, "pending successor")
    assert :ok = HarklightWakes.capture_feed(db, @handle, 1, [JSON.decode!(line)], :live)
    assert %{state: "retired"} = Org.retire(db, session.session_key, "user:owner", 60_000)

    assert {:ok, [["conversation", "open"]]} =
             DB.query(db, "SELECT kind,state FROM harklight_wake_follows WHERE sessionKey=?1", [
               main.session_key
             ])

    assert {:ok, [[wake_id, prompt]]} =
             DB.query(
               db,
               "SELECT w.wakeId,w.prompt FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId WHERE d.sessionKey=?1",
               [main.session_key]
             )

    assert {:ok, [[stored]]} = DB.query(db, "SELECT rawLine FROM harklight_wake_entries")
    assert String.starts_with?(prompt, stored <> "\n\n")
    assert JSON.decode!(stored)["data"] == JSON.decode!(line)["data"]
    assert prompt =~ session.session_key
    assert prompt =~ "Origin"
    assert prompt =~ "has retired"
    refute prompt =~ "from your originating session"

    assert prompt =~
             "tightbeam harklight-reply --handle #{@handle} --request request --in-reply-to v2_"

    turn = deliver_discussion_turn!(db, wake_id, main.session_key)
    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               2,
               [JSON.decode!(v2_chat_line(2, "later successor"))],
               :live
             )

    assert {:ok, [[key]]} =
             DB.query(
               db,
               "SELECT d.sessionKey FROM harklight_wake_deliveries d JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId WHERE json_extract(e.rawLine, '$.data.entry_id')='entry-2'"
             )

    assert key == main.session_key
    assert {:ok, [["active"]]} = DB.query(db, "SELECT state FROM harklight_wake_handles")
  end

  test "failed discussion retry remains with the successor after retirement", %{
    db: db,
    session: session,
    main: main
  } do
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "failed chat"))
    assert {:ok, [[root]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    turn = deliver_discussion_turn!(db, root, session.session_key)
    assert :ok = Ledger.finish(db, turn.seq, "failed_unknown", nil, owner_lease: turn.owner_lease)
    Org.retire(db, session.session_key, "user:owner", 60_000)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_deliveries WHERE sessionKey=?1", [
               main.session_key
             ])

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM wakes w JOIN wake_retry_attempts r ON r.wakeId=w.wakeId WHERE r.rootWakeId=?1 AND w.state='pending'",
               [root]
             )
  end

  test "retiring an ordinary follower of a historical retiree passes custody along its own lineage",
       %{db: db, session: session, main: main, call: call} do
    parent = follower_session(db, main, "agent:next")
    follower = follower_session(db, parent, "agent:prior-follower")

    assert %{outcome: "committed"} =
             HarklightFollows.follow(
               db,
               follow_call(call, follower, %{handle: @handle}),
               runner: lifecycle_runner(db),
               activate: false
             )

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        session.session_key
      ])

    line = event(1, "discussion", "historical conversation")
    assert :ok = HarklightWakes.capture_line(db, @handle, line)
    Org.retire(db, follower.session_key, "user:owner", 60_000)

    assert {:ok, [[key, prompt]]} =
             DB.query(
               db,
               "SELECT d.sessionKey,w.prompt FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId WHERE d.sessionKey<>?1",
               [follower.session_key]
             )

    assert key == parent.session_key
    assert String.starts_with?(prompt, line <> "\n\n")
    assert prompt =~ session.session_key
    assert :ok = HarklightWakes.capture_line(db, @handle, event(2, "discussion", "next"))

    assert {:ok, [[^key]]} =
             DB.query(db, "SELECT sessionKey FROM harklight_wake_deliveries WHERE eventId='2'")

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_follows WHERE sessionKey=?1", [
               main.session_key
             ])
  end

  test "successor deliveries retry with identical authored payload and rerouted receipt", %{
    db: db,
    session: session,
    main: main
  } do
    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "1")], :live)

    Org.retire(db, session.session_key, "user:owner", 60_000)

    assert {:ok, [[root, prompt]]} =
             DB.query(
               db,
               "SELECT w.wakeId,w.prompt FROM wakes w JOIN harklight_wake_deliveries d ON d.wakeId=w.wakeId WHERE d.sessionKey=?1",
               [main.session_key]
             )

    turn = deliver_discussion_turn!(db, root, main.session_key)
    Ledger.stamp_adapter(db, turn.seq, 1)
    record_prompt_dispatched!(db, turn)

    assert :ok =
             receipt_for_test(
               db,
               turn.seq,
               main.session_key,
               main.display_name,
               runner: fn args ->
                 send(self(), {:receipt, args})
                 receipt_success()
               end
             )

    assert_received {:receipt,
                     [
                       "receipt",
                       "--item-id",
                       "request",
                       "--entry-id",
                       "1",
                       "--agent",
                       "Main",
                       "--rerouted"
                     ]}

    assert :ok = Ledger.finish(db, turn.seq, "failed_unknown", nil, owner_lease: turn.owner_lease)

    assert {:ok, [[^prompt]]} =
             DB.query(
               db,
               "SELECT w.prompt FROM wakes w JOIN wake_retry_attempts r ON r.wakeId=w.wakeId WHERE r.rootWakeId=?1 AND w.state='pending'",
               [root]
             )
  end

  test "successor lookup orders office, duty transfers and reporting lineage with cycle termination",
       %{db: db, session: session, main: main} do
    other = follower_session(db, main, "agent:duty")
    office = follower_session(db, main, "agent:office")
    insert_retirement_fixture(db, "retirement", session.session_key, main.session_key)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO retirement_owner_transfers(id,retirementId,formerOwnerSessionKey,newOwnerSessionKey,successorId,createdAt) VALUES(1,'retirement',?1,?2,'retirement',2)",
        [session.session_key, other.session_key]
      )

    assert successor(db, session.session_key).session_key == other.session_key
    Tightbeam.Roles.create!(db, "m-office", "owner", office.session_key)
    {:ok, _} = DB.query(db, "UPDATE roles SET createdAt=1 WHERE name='m-office'")

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO retirement_blockers(retirementId,kind,reference,sessionKey) VALUES('retirement','role','m-office',?1)",
        [session.session_key]
      )

    assert successor(db, session.session_key).session_key == office.session_key
    # A retired office holder passes on before the original holder's duty source.
    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [office.session_key])

    assert successor(db, session.session_key).session_key == main.session_key
    # A recreated office, including a same-millisecond creation, falls through.
    {:ok, _} = DB.query(db, "UPDATE roles SET createdAt=10 WHERE name='m-office'")
    assert successor(db, session.session_key).session_key == other.session_key
    {:ok, _} = DB.query(db, "UPDATE roles SET createdAt=11 WHERE name='m-office'")
    assert successor(db, session.session_key).session_key == other.session_key

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO retirement_owner_transfers(id,retirementId,formerOwnerSessionKey,newOwnerSessionKey,successorId,createdAt) VALUES(2,'retirement',?1,?2,'retirement',2)",
        [other.session_key, session.session_key]
      )

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey IN (?1,?2)", [
        other.session_key,
        session.session_key
      ])

    assert successor(db, session.session_key) == nil
  end

  test "a remote successor receives custody without falling back locally", %{
    db: db,
    session: session,
    main: main
  } do
    remote = follower_session(db, main, "agent:remote-successor")
    Org.set_host(db, remote.session_key, "other-host")
    insert_retirement_fixture(db, "remote-duty", session.session_key, main.session_key)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO retirement_owner_transfers(retirementId,formerOwnerSessionKey,newOwnerSessionKey,successorId,createdAt) VALUES('remote-duty',?1,?2,'remote-duty',2)",
        [session.session_key, remote.session_key]
      )

    assert successor(db, session.session_key).session_key == remote.session_key
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "remote"))
    Org.retire(db, session.session_key, "user:owner", 60_000)
    assert {:ok, [[key]]} = DB.query(db, "SELECT sessionKey FROM harklight_wake_follows")
    assert key == remote.session_key
    assert {:ok, rows} = DB.query(db, "SELECT sessionKey FROM harklight_wake_deliveries")
    assert [remote.session_key] in rows
  end

  for {state, error} <- [{"complete", nil}, {"unavailable", "origin_unavailable"}] do
    test "ended #{state}/#{error} conversation is not revived by follower retirement", %{
      db: db,
      session: session,
      main: main,
      call: call
    } do
      follower = follower_session(db, main, "agent:ended-follower")

      assert %{outcome: "committed"} =
               HarklightFollows.follow(
                 db,
                 follow_call(call, follower, %{handle: @handle}),
                 runner: lifecycle_runner(db),
                 activate: false
               )

      {:ok, _} =
        DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
          session.session_key
        ])

      {:ok, _} =
        DB.query(db, "UPDATE harklight_wake_handles SET state=?1,lastError=?2", [
          unquote(state),
          unquote(error)
        ])

      assert {:error, "harklight_origin_unavailable"} =
               HarklightWakes.capture_line(db, @handle, event(1, "discussion", "ended"))

      Org.retire(db, follower.session_key, "user:owner", 60_000)
      assert {:ok, [[key]]} = DB.query(db, "SELECT sessionKey FROM harklight_wake_follows")
      assert key == follower.session_key
      assert {:ok, []} = DB.query(db, "SELECT * FROM harklight_wake_deliveries")

      assert {:ok, [[unquote(state), unquote(error)]]} =
               DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")
    end
  end

  test "recoverable listener failure permits successor follow and pending delivery", %{
    db: db,
    session: session,
    main: main
  } do
    opened_under_02!(db)
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "recoverable"))

    {:ok, _} =
      DB.query(
        db,
        "UPDATE harklight_wake_handles SET state='unavailable',lastError='listener_exit_1'"
      )

    Org.retire(db, session.session_key, "user:owner", 60_000)
    assert {:ok, [[key]]} = DB.query(db, "SELECT sessionKey FROM harklight_wake_follows")
    assert key == main.session_key

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_deliveries WHERE sessionKey=?1", [
               key
             ])

    test_pid = self()

    listener = fn manager, handle, _ ->
      GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, :successor_listener_restored)

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive :successor_listener_restored, @manager_event_bound_ms

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")
  end

  test "a whole retiring set resolves directly to its first surviving receiver", %{
    db: db,
    session: session,
    main: main
  } do
    parent = follower_session(db, main, "agent:retiring-parent")

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET spawnedBy=?2 WHERE sessionKey=?1", [
        session.session_key,
        parent.session_key
      ])

    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "subtree"))

    assert {:ok, _} =
             DB.transaction(db, fn txn ->
               for key <- [session.session_key, parent.session_key] do
                 Org.retire_in_txn(txn, key, "user:owner", defer_harklight: true)
               end

               for key <- [session.session_key, parent.session_key] do
                 HarklightWakes.retirement_handoff_in_txn(txn, key)
               end
             end)

    assert {:ok, [[key]]} = DB.query(db, "SELECT sessionKey FROM harklight_wake_follows")
    assert key == main.session_key

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_deliveries WHERE sessionKey=?1", [
               parent.session_key
             ])

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_deliveries WHERE sessionKey=?1", [
               main.session_key
             ])
  end

  test "a terminal queued but not dispatched transfers, while a received discussion does not", %{
    db: db,
    session: session,
    main: main
  } do
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "received"))
    assert {:ok, [[discussion]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    received = deliver_discussion_turn!(db, discussion, session.session_key)
    Ledger.stamp_adapter(db, received.seq, 1)
    record_prompt_dispatched!(db, received)

    assert :ok =
             Ledger.finish(db, received.seq, "delivered", nil, owner_lease: received.owner_lease)

    assert :ok = HarklightWakes.capture_line(db, @handle, event(2, "terminal", "not dispatched"))

    assert {:ok, [[terminal]]} =
             DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries WHERE eventId='2'")

    # A carrying turn has been created, but no prompt-dispatched event exists.
    deliver_discussion_turn!(db, terminal, session.session_key)
    Org.retire(db, session.session_key, "user:owner", 60_000)

    assert {:ok, [["2"]]} =
             DB.query(db, "SELECT eventId FROM harklight_wake_deliveries WHERE sessionKey=?1", [
               main.session_key
             ])
  end

  for earlier_status <- ["pending", "running", "failed_unknown", "delivered"] do
    test "existing follower gets a contextual handoff after #{earlier_status} prior delivery", %{
      db: db,
      session: session,
      main: main,
      call: call
    } do
      assert %{outcome: "committed"} =
               HarklightFollows.follow(
                 db,
                 follow_call(call, main, %{handle: @handle}),
                 runner: lifecycle_runner(db),
                 activate: false
               )

      line = event(1, "discussion", "same event, new responsibility")
      assert :ok = HarklightWakes.capture_line(db, @handle, line)

      assert {:ok, [[old, old_prompt]]} =
               DB.query(
                 db,
                 "SELECT w.wakeId,w.prompt FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId WHERE d.sessionKey=?1",
                 [main.session_key]
               )

      earlier =
        if unquote(earlier_status) != "pending" do
          earlier = deliver_discussion_turn!(db, old, main.session_key)
          Ledger.stamp_adapter(db, earlier.seq, 1)
          record_prompt_dispatched!(db, earlier)

          if unquote(earlier_status) != "running" do
            assert :ok =
                     Ledger.finish(db, earlier.seq, unquote(earlier_status), nil,
                       owner_lease: earlier.owner_lease
                     )
          end

          earlier
        end

      Org.retire(db, session.session_key, "user:owner", 60_000)

      if unquote(earlier_status) == "running" do
        assert :ok =
                 Ledger.finish(db, earlier.seq, "failed_unknown", nil,
                   owner_lease: earlier.owner_lease
                 )
      end

      assert {:ok, [[handoff, prompt]]} =
               DB.query(
                 db,
                 "SELECT w.wakeId,w.prompt FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId WHERE d.sessionKey=?1",
                 [main.session_key]
               )

      refute handoff == old
      assert String.starts_with?(prompt, line <> "\n\n")
      assert prompt =~ "Origin (#{session.session_key}), who has retired"
      refute prompt =~ "from your originating session"

      assert {:ok, [[^old_prompt]]} =
               DB.query(db, "SELECT prompt FROM wakes WHERE wakeId=?1", [old])

      assert {:ok, [[0]]} =
               DB.query(
                 db,
                 "SELECT count(*) FROM wakes w LEFT JOIN wake_retry_attempts r ON r.wakeId=w.wakeId WHERE COALESCE(r.rootWakeId,w.wakeId)=?1 AND w.state='pending'",
                 [old]
               )

      carrying = deliver_discussion_turn!(db, handoff, main.session_key)
      Ledger.stamp_adapter(db, carrying.seq, 1)
      record_prompt_dispatched!(db, carrying)

      assert :ok =
               Ledger.finish(db, carrying.seq, "failed_unknown", nil,
                 owner_lease: carrying.owner_lease
               )

      assert {:ok, [[retry, ^prompt]]} =
               DB.query(
                 db,
                 "SELECT w.wakeId,w.prompt FROM wakes w JOIN wake_retry_attempts r ON r.wakeId=w.wakeId WHERE r.rootWakeId=?1 AND w.state='pending'",
                 [handoff]
               )

      received = deliver_discussion_turn!(db, retry, main.session_key)

      assert :ok =
               Ledger.finish(db, received.seq, "delivered", nil,
                 owner_lease: received.owner_lease
               )

      assert {:ok, [[0]]} =
               DB.query(
                 db,
                 "SELECT count(*) FROM wakes w JOIN wake_retry_attempts r ON r.wakeId=w.wakeId WHERE r.rootWakeId=?1 AND w.state='pending'",
                 [handoff]
               )

      assert {:ok, [[2]]} =
               DB.query(db, "SELECT count(*) FROM harklight_wake_deliveries WHERE eventId='1'")

      assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
      assert {:ok, [["active"]]} = DB.query(db, "SELECT state FROM harklight_wake_handles")
    end
  end

  defp successor(db, key) do
    {:ok, result} = DB.transaction(db, &HarklightWakes.successor_in_txn(&1, key))
    result
  end

  defp insert_retirement_fixture(db, id, target, owner) do
    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO unfinished_retirements(id,targetSessionKey,ownerSessionKey,principalRef,keepOpenDescendants,blockerKind,wakeId,state,createdAt) VALUES(?1,?2,?3,'user:owner',0,'work','fixture','retired',10)",
        [id, target, owner]
      )
  end

  test "a prepared send cannot bind through a different payload or origin", %{db: db, call: call} do
    assert %{code: "harklight_send_mismatch"} =
             HarklightWakes.prepare_send(db, call, @send_op, @payload <> " ")

    assert %{code: "harklight_origin_unavailable"} =
             HarklightWakes.bind_send(
               db,
               %{call | transport_session_key: "other"},
               @send_op,
               @payload,
               @result,
               @handle,
               "sender",
               "request"
             )

    assert %{code: "harklight_send_pending"} =
             HarklightWakes.register(db, put_in(call.params.harklight_message_id, "unbound"))

    assert %{state: "registered", op_id: @send_op} =
             HarklightWakes.bind_send(
               db,
               call,
               @send_op,
               @payload,
               @result,
               @handle,
               "sender",
               "request"
             )

    assert %{code: "harklight_send_mismatch"} =
             HarklightWakes.bind_send(
               db,
               call,
               @send_op,
               @payload,
               @result <> " ",
               @handle,
               "sender",
               "request"
             )
  end

  @tag satellite_origin: true
  test "authenticated send persists the prepared request before execute and binds its original result",
       %{
         db: db,
         call: call
       } do
    handle = "a1424ed8-763c-4b13-9a0d-55a70cd65b17"
    request_id = "request-new"
    hash = String.duplicate("a", 64)

    send_call = %{
      call
      | params: %{
          harklight_session: "new",
          message_type: "request",
          message_kind: "blocker",
          importance: "high",
          stake: "A one-week delay",
          by_when: "2026-11-02T17:00:00Z",
          reply: true,
          sender_id: "sender",
          title: "Question",
          choices: ["Approve", "Defer"],
          files: ["/tmp/request.txt"]
        }
    }

    file = %{name: "request.txt", size_bytes: 4, sha256: hash}

    prepared = %{
      sender: "sender",
      session: handle,
      message: %{title: "Question", message_type: "request"},
      files: [file],
      supersedes_local: []
    }

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "send-journal"})

      ["send", "--prepare", "--op-id", op | args] ->
        refute "--controller" in args
        refute "--route" in args
        refute "--reply" in args

        for pair <- [
              ["--type", "request"],
              ["--kind", "blocker"],
              ["--importance", "high"],
              ["--stake", "A one-week delay"],
              ["--by-when", "2026-11-02T17:00:00Z"],
              ["--choice", "Approve"],
              ["--choice", "Defer"],
              ["--file", "/tmp/request.txt"]
            ] do
          assert pair in Enum.chunk_every(args, 2, 1, :discard)
        end

        assert {:ok, [[0]]} =
                 DB.query(db, "SELECT count(*) FROM harklight_send_operations WHERE opId=?1", [op])

        send_prepared_frame(op, handle, prepared)

      ["send", "--execute", "--op-id", op] ->
        assert {:ok, [[session, payload, attempted_at]]} =
                 DB.query(
                   db,
                   "SELECT sessionKey,payload,attemptedAt FROM harklight_send_operations WHERE opId=?1",
                   [op]
                 )

        assert session == call.session_key
        assert is_integer(attempted_at)
        saved = JSON.decode!(payload)
        assert saved["request"]["message"]["message_id"] == op
        assert saved["request"]["prepared"] == JSON.decode!(JSON.encode!(prepared))
        assert saved["files"] == [JSON.decode!(JSON.encode!(file))]
        send_committed_frame(op, handle, "sender", request_id, prepared)
    end

    assert %{
             state: "registered",
             session_key: session,
             op_id: op_id,
             message_type: "request",
             message_type_label: "Request"
           } =
             HarklightSend.send_request(db, send_call, runner: runner)

    assert session == call.session_key

    assert {:ok, [[^op_id, ^session, ^handle, "sender", ^request_id, "bound"]]} =
             DB.query(
               db,
               "SELECT opId,sessionKey,handle,senderId,messageId,state FROM harklight_send_operations WHERE opId=?1",
               [op_id]
             )
  end

  test "typed send refusals explain a fix before preparing an operation", %{db: db, call: call} do
    assert {:ok, [[existing_operations]]} =
             DB.query(db, "SELECT count(*) FROM harklight_send_operations")

    valid = %{
      harklight_session: "new",
      sender_id: "sender",
      title: "Question",
      message_type: "request",
      reply: true
    }

    cases = [
      {Map.delete(valid, :message_type), "harklight_type_required", "--type is required"},
      {
        Map.put(valid, :message_type, "notice"),
        "harklight_type_invalid",
        "--type must be fyi, request, or progress"
      },
      {
        Map.merge(valid, %{message_type: "fyi", reply: false, choices: ["Ship"]}),
        "harklight_fyi_has_answer_controls",
        "remove --choices-json and --reply"
      },
      {
        Map.merge(valid, %{message_type: "fyi", reply: true}),
        "harklight_fyi_has_answer_controls",
        "remove --choices-json and --reply"
      },
      {Map.put(valid, :reply, false), "harklight_request_needs_answer_controls", "--reply"},
      {
        Map.put(valid, :answer_ui, "/tmp/answer-ui.json"),
        "harklight_answer_ui_has_answer_controls",
        "remove --reply"
      },
      {
        Map.merge(valid, %{reply: false, choices: ["Cover A"], answer_ui: "/tmp/answer-ui.json"}),
        "harklight_answer_ui_has_answer_controls",
        "remove --choices-json"
      },
      {
        Map.merge(valid, %{message_type: "fyi", reply: false, answer_ui: "/tmp/answer-ui.json"}),
        "harklight_answer_ui_requires_request",
        "--type request"
      },
      {
        Map.put(valid, :answer_ui, ""),
        "harklight_answer_ui_invalid",
        "non-empty path"
      },
      {Map.put(valid, :message_kind, "update"), "harklight_kind_invalid", "blocker or success"},
      {
        Map.put(valid, :importance, "urgent"),
        "harklight_importance_invalid",
        "low, normal, high, now"
      },
      {Map.put(valid, :stake, "  "), "harklight_stake_invalid", "non-empty text"},
      {Map.put(valid, :by_when, "tomorrow"), "harklight_by_when_invalid", "RFC 3339"}
    ]

    for {params, code, fix} <- cases do
      result =
        HarklightSend.send_request(db, %{call | params: params},
          runner: fn _args -> flunk("invalid message reached the Agent CLI") end
        )

      assert %{outcome: "failed", code: ^code, reason: reason} = result
      assert reason =~ fix
    end

    assert {:ok, [[^existing_operations]]} =
             DB.query(db, "SELECT count(*) FROM harklight_send_operations")
  end

  test "FYI send forwards the FYI type through the authenticated origin route", %{
    db: db,
    call: call
  } do
    handle = "b6a87513-b91d-4314-849a-cb8d80225864"
    message_id = "seen-notice"

    send_call = %{
      call
      | params: %{
          harklight_session: "new",
          message_type: "fyi",
          reply: false,
          sender_id: "sender",
          title: "Build finished",
          body: "The export is ready."
        }
    }

    prepared = %{
      sender: "sender",
      session: handle,
      message: %{title: "Build finished", body: "The export is ready.", message_type: "fyi"},
      files: [],
      supersedes_local: []
    }

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "send-journal"})

      ["send", "--prepare", "--op-id", op | args] ->
        assert ["--type", "fyi"] in Enum.chunk_every(args, 2, 1, :discard)
        refute "--reply" in args
        refute "--choice" in args
        refute "--controller" in args
        send_prepared_frame(op, handle, prepared)

      ["send", "--execute", "--op-id", op] ->
        assert {:ok, [[session, payload]]} =
                 DB.query(
                   db,
                   "SELECT sessionKey,payload FROM harklight_send_operations WHERE opId=?1",
                   [op]
                 )

        assert session == call.session_key
        assert JSON.decode!(payload)["request"]["session_handle"] == handle
        send_committed_frame(op, handle, "sender", message_id, prepared)
    end

    assert %{
             state: "registered",
             session_key: session,
             handle: ^handle,
             message_id: ^message_id,
             message_type: "fyi",
             message_type_label: "FYI"
           } = HarklightSend.send_request(db, send_call, runner: runner)

    assert session == call.session_key
  end

  test "answer UI path and image files pass through unchanged and V2 refusal reason is preserved",
       %{db: db, call: call} do
    answer_ui = "/tmp/cover assets/answer-ui.json"
    files = ["/tmp/cover-a.jpg", "/tmp/cover-b.jpg"]
    refusal_reason = "answer_ui names cover-c.jpg, which is absent from --files-json"

    prepared = %{
      sender: "sender",
      session: @handle,
      message: %{title: "Choose a cover", message_type: "request"},
      files:
        for(
          path <- files,
          do: %{name: Path.basename(path), size_bytes: 4, sha256: String.duplicate("a", 64)}
        ),
      supersedes_local: []
    }

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "send-journal"})

      ["send", "--prepare", "--op-id", op | args] ->
        pairs = Enum.chunk_every(args, 2, 1, :discard)
        assert ["--answer-ui", answer_ui] in pairs
        assert Enum.all?(files, &(["--file", &1] in pairs))
        refute "--reply" in args
        refute "--choice" in args
        send_prepared_frame(op, @handle, prepared)

      ["send", "--execute", "--op-id", op] ->
        {JSON.encode!(%{
           kind: "refused",
           operation: "send",
           op_id: op,
           error: "invalid_field",
           reason: refusal_reason
         }), 2}
    end

    result =
      HarklightSend.send_request(
        db,
        %{
          call
          | params: %{
              harklight_session: @handle,
              message_type: "request",
              answer_ui: answer_ui,
              sender_id: "sender",
              title: "Choose a cover",
              files: files
            }
        },
        runner: runner
      )

    assert %{outcome: "refused", reason: ^refusal_reason, wake_effect: "none"} = result
  end

  test "grouped questions reach the Agent as a file and the split refusal reaches the agent",
       %{db: db, call: call} do
    groups = [
      %{"id" => "day", "question" => "Which day?", "choices" => ["Tuesday", "Thursday"]},
      %{
        "id" => "place",
        "question" => "Where?",
        "choices" => [%{"id" => "office", "label" => "Office"}]
      }
    ]

    split =
      "A device or browser this person has used recently cannot show grouped questions. " <>
        "Send each question as its own request message instead."

    prepared = %{
      sender: "sender",
      session: @handle,
      message: %{title: "Plan the offsite", message_type: "request"},
      files: [],
      supersedes_local: []
    }

    test_pid = self()

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "send-journal"})

      ["send", "--prepare", "--op-id", op | args] ->
        assert [["--choice-groups-json", path]] =
                 Enum.filter(
                   Enum.chunk_every(args, 2, 1, :discard),
                   &match?(["--choice-groups-json", _], &1)
                 )

        assert JSON.decode!(File.read!(path)) == groups
        send(test_pid, {:groups_file, path})
        refute "--choice" in args
        send_prepared_frame(op, @handle, prepared)

      ["send", "--execute", "--op-id", op] ->
        {JSON.encode!(%{
           kind: "refused",
           operation: "send",
           op_id: op,
           status: 400,
           error: "unsupported",
           field: "answer_ui",
           reason: "grouped_choices_unsupported",
           message: split
         }), 2}
    end

    result =
      HarklightSend.send_request(
        db,
        %{
          call
          | params: %{
              harklight_session: @handle,
              message_type: "request",
              choice_groups: groups,
              sender_id: "sender",
              title: "Plan the offsite"
            }
        },
        runner: runner
      )

    assert %{outcome: "refused", reason: reason} = result
    assert reason =~ "Send each question as its own request message instead"
    assert reason =~ "grouped_choices_unsupported"
    assert_received {:groups_file, path}
    refute File.exists?(path)
  end

  test "answer UI prepared content is retained when the send commits", %{db: db, call: call} do
    document = %{"schema" => "attention-client.ui/1", "opaque" => 18_446_744_073_709_551_617}

    prepared = %{
      sender: "sender",
      session: @handle,
      message: %{title: "Choose", message_type: "request", answer_ui: document},
      files: [],
      supersedes_local: []
    }

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "send-journal"})

      ["send", "--prepare", "--op-id", op | args] ->
        assert ["--answer-ui", "/tmp/answer-ui.json"] in Enum.chunk_every(args, 2, 1, :discard)
        send_prepared_frame(op, @handle, prepared)

      ["send", "--execute", "--op-id", op] ->
        assert {:ok, [[payload]]} =
                 DB.query(db, "SELECT payload FROM harklight_send_operations WHERE opId=?1", [op])

        assert JSON.decode!(payload)["request"]["message"]["answer_ui"] == document
        send_committed_frame(op, @handle, "sender", "ui-committed", prepared)
    end

    result =
      HarklightSend.send_request(
        db,
        %{
          call
          | params: %{
              harklight_session: @handle,
              message_type: "request",
              answer_ui: "/tmp/answer-ui.json",
              sender_id: "sender",
              title: "Choose"
            }
        },
        runner: runner
      )

    assert %{outcome: "committed", state: "registered", message_id: "ui-committed"} = result
  end

  @tag satellite_origin: true
  test "uncertain result stays unregistered and same-operation retry can bind it", %{
    db: db,
    call: call
  } do
    handle = "ca16c43c-e3b5-4ae8-b9cd-6a8829749697"

    send_call = %{
      call
      | params: %{
          harklight_session: "new",
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Question"
        }
    }

    parent = self()

    prepared = %{
      sender: "sender",
      session: handle,
      message: %{title: "Question", message_type: "request"},
      files: [],
      supersedes_local: []
    }

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "send-journal"})

      ["send", "--prepare", "--op-id", op | _] ->
        send_prepared_frame(op, handle, prepared)

      ["send", "--execute", "--op-id", op] ->
        send(parent, {:attempted, op})
        {JSON.encode!(%{kind: "outcome_unknown", op_id: op, request_id: "server-request"}), 7}

      ["retry", "--op-id", op, "--journal-id", "send-journal"] ->
        send(parent, {:retried, op})
        send_committed_frame(op, handle, "sender", "new-request", prepared)
    end

    assert %{code: "harklight_outcome_unknown", op_id: op_id} =
             HarklightSend.send_request(db, send_call, runner: runner)

    assert_received {:attempted, ^op_id}

    assert {:ok, [["pending"]]} =
             DB.query(db, "SELECT state FROM harklight_send_operations WHERE opId=?1", [op_id])

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_wake_requests WHERE messageId='new-request'"
             )

    assert :ok = HarklightSend.recover_pending(db, runner: runner)
    assert_received {:retried, ^op_id}

    assert {:ok, [["bound"]]} =
             DB.query(db, "SELECT state FROM harklight_send_operations WHERE opId=?1", [op_id])

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_wake_requests WHERE messageId='new-request'"
             )

    refute_receive {:retried, _}
    assert :ok = HarklightSend.recover_pending(db, runner: runner)
    refute_receive {:retried, _}

    assert %{code: "harklight_origin_unavailable"} =
             HarklightSend.send_request(db, %{send_call | transport_session_key: nil},
               runner: fn _ -> flunk("sent") end
             )
  end

  test "send recovery keeps repairs when a later row fails and retries only the pending send", %{
    db: db,
    call: call
  } do
    watch_send_recovery()
    parent = self()
    proxy = start_supervised!({RefusingHarklightDB, {db, parent}})
    query = "AND s.attemptedAt IS NOT NULL"
    pause_query = "SELECT diagnostic FROM harklight_operation_pauses"

    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "fyi",
          title: "Update",
          sender_id: "sender"
        }
    }

    assert %{outcome: "outcome_unknown", op_id: op_id} =
             HarklightSend.send_request(db, send_call,
               runner: lifecycle_runner(db, unknown: true)
             )

    assert %{outcome: "outcome_unknown", op_id: next_op} =
             HarklightSend.send_request(db, send_call,
               runner: lifecycle_runner(db, unknown: true)
             )

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_send_operations SET attemptedAt = CASE opId WHEN ?1 THEN 1 ELSE 2 END WHERE opId IN (?1, ?2)",
               [op_id, next_op]
             )

    assert :ok = GenServer.call(proxy, {:refuse, query}, @manager_event_bound_ms)
    committed = lifecycle_runner(db)
    committed_next = lifecycle_runner(db, message_id: "next")

    runner = fn
      ["retry", "--op-id", ^op_id, "--journal-id", "lifecycle-journal"] = args ->
        send(parent, {:retried, op_id})
        :ok = GenServer.call(proxy, {:refuse, pause_query}, @manager_event_bound_ms)
        committed.(args)

      ["retry", "--op-id", ^next_op, "--journal-id", "lifecycle-journal"] = args ->
        send(parent, {:retried, next_op})
        committed_next.(args)
    end

    misses = SchedulerMisses.count()
    worker = start_supervised!({HarklightSendRecovery, db: proxy, runner: runner})

    assert_receive {:refused_sql, ^query}, @manager_event_bound_ms

    assert_receive {:send_recovery, %{retry_ms: delay}, %{trigger: :startup, outcome: :failed}},
                   @manager_event_bound_ms

    assert delay >= :timer.minutes(1)
    refute_received {:retried, _}
    assert %{state: "pending"} = HarklightLifecycle.lookup(db, op_id)

    deliver_send_recovery_timer(worker)
    assert_receive {:retried, ^op_id}, @manager_event_bound_ms
    assert_receive {:refused_sql, ^pause_query}, @manager_event_bound_ms

    assert_receive {:send_recovery, %{retry_ms: next_delay},
                    %{trigger: :retry, outcome: :failed}},
                   @manager_event_bound_ms

    assert next_delay > delay
    assert %{state: "committed"} = HarklightLifecycle.lookup(db, op_id)
    assert %{state: "pending"} = HarklightLifecycle.lookup(db, next_op)
    assert SchedulerMisses.count() == misses + 1
    assert Enum.any?(SchedulerMisses.health().recent, &(&1.record_id == op_id))

    deliver_send_recovery_timer(worker)
    assert_receive {:retried, ^next_op}, @manager_event_bound_ms

    assert_receive {:send_recovery, %{pending: 1, recovered: 1},
                    %{trigger: :retry, outcome: :scanned}},
                   @manager_event_bound_ms

    assert %{state: "committed"} = HarklightLifecycle.lookup(db, next_op)
    assert SchedulerMisses.count() == misses + 2
    refute_received {:retried, ^op_id}
    assert %{timer: nil} = :sys.get_state(worker, @manager_event_bound_ms)
  end

  defp deliver_send_recovery_timer(worker) do
    # Deliver the timer's message without waiting a production backoff interval.
    assert %{timer: timer} = :sys.get_state(worker, @manager_event_bound_ms)
    assert is_integer(:erlang.cancel_timer(timer))
    send(worker, {:timeout, timer, :retry})
  end

  test "an empty send recovery scan reports empty and leaves no retry timer", %{db: db} do
    watch_send_recovery()
    runner = fn _args -> flunk("an empty scan invoked the Harklight agent") end
    worker = start_supervised!({HarklightSendRecovery, db: db, runner: runner})

    assert_receive {:send_recovery, %{pending: 0, recovered: 0},
                    %{trigger: :startup, outcome: :empty}},
                   @manager_event_bound_ms

    assert %{timer: nil} = :sys.get_state(worker, @manager_event_bound_ms)
  end

  defp watch_send_recovery do
    id = {__MODULE__, self()}

    :ok =
      :telemetry.attach(
        id,
        [:tightbeam, :harklight, :send_recovery],
        fn _event, measurements, metadata, test ->
          send(test, {:send_recovery, measurements, metadata})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "recovery binds an operation committed before the local result was saved", %{
    db: db,
    call: call
  } do
    handle = "88d24275-358a-4c5d-b44f-a55dc8c03db9"
    request_id = "committed-request"

    send_call = %{
      call
      | params: %{
          harklight_session: "new",
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Question"
        }
    }

    parent = self()

    prepared = %{
      sender: "sender",
      session: handle,
      message: %{title: "Question", message_type: "request"},
      files: [],
      supersedes_local: []
    }

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "send-journal"})

      ["send", "--prepare", "--op-id", op | _] ->
        send_prepared_frame(op, handle, prepared)

      ["send", "--execute", "--op-id", op] ->
        send(parent, {:executed, op})

        send_committed_frame(
          op,
          handle,
          "sender",
          request_id,
          put_in(prepared, [:message, :title], "Wrong")
        )

      ["retry", "--op-id", op, "--journal-id", "send-journal"] ->
        send(parent, {:retried, op})
        send_committed_frame(op, handle, "sender", request_id, prepared)
    end

    assert %{code: "harklight_result_unconfirmed", op_id: op_id} =
             HarklightSend.send_request(db, send_call, runner: runner)

    assert_received {:executed, ^op_id}

    assert {:ok, [["pending", session]]} =
             DB.query(
               db,
               "SELECT state,sessionKey FROM harklight_send_operations WHERE opId=?1",
               [op_id]
             )

    assert session == call.session_key

    assert :ok = HarklightSend.recover_pending(db, runner: runner)
    assert_received {:retried, ^op_id}

    assert {:ok, [["bound", ^handle, "sender", ^request_id]]} =
             DB.query(
               db,
               "SELECT state,handle,senderId,messageId FROM harklight_send_operations WHERE opId=?1",
               [op_id]
             )

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_requests WHERE messageId=?1", [
               request_id
             ])

    assert :ok = HarklightSend.recover_pending(db, runner: runner)
    refute_receive {:retried, _}
  end

  @tag satellite_origin: true
  test "caller origin fields and an already registered minted handle cannot establish a send", %{
    db: db,
    call: call
  } do
    send_call = %{
      call
      | params: %{
          harklight_session: "new",
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Question"
        }
    }

    assert %{code: "harklight_origin_unavailable"} =
             HarklightSend.send_request(db, %{send_call | principal: {:session, "agent:other"}},
               runner: fn _ -> flunk("prepared for a mismatched principal") end
             )

    claimed_origin = %{
      send_call
      | params: Map.put(send_call.params, :session_key, "agent:origin:one")
    }

    assert %{code: "invalid_harklight_send"} =
             HarklightSend.send_request(db, claimed_origin, runner: fn _ -> flunk("prepared") end)

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "send-journal"})

      ["send", "--prepare", "--op-id", op | _] ->
        send_prepared_frame(op, @handle, %{
          sender: "sender",
          session: @handle,
          message: %{title: "Question", message_type: "request"},
          files: [],
          supersedes_local: []
        })
    end

    assert %{code: "harklight_origin_mismatch"} =
             HarklightSend.send_request(db, send_call, runner: runner)
  end

  test "registration stays with the exact authenticated local origin", %{db: db, call: call} do
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    assert %{state: "registered"} = HarklightWakes.register(db, call)

    assert %{code: "harklight_origin_unavailable"} =
             HarklightWakes.register(db, %{call | transport_session_key: "agent:other"})

    assert {:ok, [["agent:origin:one", host]]} =
             DB.query(db, "SELECT sessionKey,host FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])

    assert host == Placement.local_host_name()
    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_requests")
  end

  test "feed order and request identity survive replay and terminal state", %{db: db, call: call} do
    first = put_in(feed_chat(41, "request", "chat-1"), ["data", "text"], "First words")
    second = put_in(feed_chat(42, "request", "chat-2"), ["data", "text"], "Second words")

    final = %{
      "kind" => "message",
      "rev" => 43,
      "data" => %{
        "item_id" => "request",
        "session" => @handle,
        "revision" => 1,
        "sender" => "sender",
        "acknowledged" => true,
        "terminal" => %{
          "state" => "answered",
          "at_ms" => 100,
          "answer" => %{"acknowledgment" => "seen"},
          "outcome" => %{"kind" => "acknowledged"}
        }
      }
    }

    for frame <- [first, second, final, %{first | "rev" => 44}] do
      assert :ok = HarklightWakes.capture_feed(db, @handle, frame["rev"], [frame], :live)
    end

    assert {:ok, [[first_prompt], [second_prompt], [answer_prompt]]} =
             DB.query(
               db,
               """
               SELECT w.prompt FROM harklight_wake_entries e JOIN wakes w ON w.wakeId=e.wakeId
               WHERE w.sessionKey=?1 AND e.messageId='request' ORDER BY e.feedCursor
               """,
               [call.session_key]
             )

    assert first_prompt =~ "First words"

    assert first_prompt =~
             "harklight-reply --handle #{@handle} --request request --in-reply-to v2_"

    assert first_prompt =~ "file-use --item-id request --entry-id chat-1"
    assert first_prompt =~ "the operation ID returned in the response"
    assert second_prompt =~ "Second words"
    assert answer_prompt =~ "acknowledged"

    assert answer_prompt =~
             "harklight-result --handle #{@handle} --request request --in-reply-to v2_"

    assert answer_prompt =~ "--status applied|refused|received"
    assert answer_prompt =~ "the operation ID returned in the response"
  end

  test "a grouped answer reaches the sending session with one outcome per group",
       %{db: db, call: call} do
    outcome = %{
      "kind" => "groups",
      "groups" => [
        %{
          "id" => "day",
          "answer" => %{
            "kind" => "choice",
            "id" => "tue",
            "label" => "Tuesday",
            "note" => "Morning if possible"
          }
        },
        %{"id" => "place", "answer" => %{"kind" => "reply", "text" => "The library meeting room"}}
      ]
    }

    final = %{
      "kind" => "message",
      "rev" => 43,
      "data" => %{
        "item_id" => "request",
        "session" => @handle,
        "revision" => 1,
        "sender" => "sender",
        "terminal" => %{
          "state" => "answered",
          "at_ms" => 100,
          "answer" => %{"day" => "tue", "place" => "The library meeting room"},
          "outcome" => outcome
        }
      }
    }

    assert :ok = HarklightWakes.capture_feed(db, @handle, 43, [final], :live)

    assert {:ok, [[prompt]]} =
             DB.query(
               db,
               """
               SELECT w.prompt FROM harklight_wake_entries e JOIN wakes w ON w.wakeId=e.wakeId
               WHERE w.sessionKey=?1 AND e.messageId='request'
               """,
               [call.session_key]
             )

    [line | _] = String.split(prompt, "\n\n", parts: 2)
    assert JSON.decode!(line)["data"]["terminal"]["outcome"] == outcome
    assert prompt =~ "harklight-result --handle #{@handle} --request request --in-reply-to v2_"
  end

  test "other requests on the same handle reach the same origin in feed order", %{
    db: db,
    call: call
  } do
    assert %{state: "registered"} = HarklightWakes.register(db, call)

    assert {:error, "harklight_send_pending"} =
             HarklightWakes.capture_line(db, @handle, event(1, "discussion", "other", "other"))

    other_op = "212f4c59-2ad2-4786-a18c-d4be86d53eb8"
    other_payload = ~s({"type":"send","message":{"sender_id":"sender","message_id":"other"}})

    other_result =
      ~s({"kind":"sent","session":"#{@handle}","sender_id":"sender","request":"other"})

    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, other_op, other_payload)

    assert %{state: "registered"} =
             HarklightWakes.bind_send(
               db,
               call,
               other_op,
               other_payload,
               other_result,
               @handle,
               "sender",
               "other"
             )

    assert :ok =
             HarklightWakes.capture_line(db, @handle, event(1, "discussion", "other", "other"))

    assert :ok = HarklightWakes.capture_line(db, @handle, event(3, "discussion", "current"))

    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_requests")
    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")

    assert {:error, "event_order_invalid"} =
             HarklightWakes.capture_line(db, @handle, event(2, "discussion", "late"))

    changed = event(3, "discussion", "current", "wrong-request")
    assert {:error, "event_identity_mismatch"} = HarklightWakes.capture_line(db, @handle, changed)

    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
  end

  for terminal <- ~w(failed failed_unknown canceled), dispatched <- [false, true] do
    @delivery_terminal terminal
    @delivery_dispatched dispatched
    test "discussion #{@delivery_terminal} dispatched=#{@delivery_dispatched} retries unchanged to the same session",
         %{db: db, session: session} do
      line = event(1, "discussion", "keep this exact discussion")
      assert :ok = HarklightWakes.capture_line(db, @handle, line)
      assert {:ok, [[root, prompt]]} = DB.query(db, "SELECT wakeId,prompt FROM wakes")
      assert {:ok, entries} = DB.query(db, "SELECT * FROM harklight_wake_entries")
      assert {:ok, command_results} = DB.query(db, "SELECT * FROM harklight_command_results")
      turn = deliver_discussion_turn!(db, root, session.session_key)

      if @delivery_dispatched do
        {:ok, _} = DB.query(db, "UPDATE turns SET adapterGen=1 WHERE seq=?1", [turn.seq])

        assert :ok =
                 Tightbeam.TurnLifecycle.append(db, turn.seq, %{
                   event_key: "prompt:dispatched",
                   producer_event_id: "request:1",
                   kind: "prompt_dispatched",
                   stage: "prompt",
                   outcome: "dispatched",
                   cause: "acp:port-write",
                   principal: "process:tightbeam",
                   owner_lease: turn.owner_lease,
                   adapter_gen: 1,
                   acp_request_id: 1,
                   detail: %{v: 1}
                 })
      end

      assert :ok =
               Tightbeam.Ledger.finish(db, turn.seq, @delivery_terminal, nil,
                 owner_lease: turn.owner_lease
               )

      assert :already_terminal =
               Tightbeam.Ledger.finish(db, turn.seq, @delivery_terminal, nil,
                 owner_lease: turn.owner_lease
               )

      key = session.session_key

      assert {:ok, [[retry, ^key, ^prompt, "pending", due, ended]]} =
               DB.query(
                 db,
                 """
                 SELECT w.wakeId,w.sessionKey,w.prompt,w.state,w.dueAt,t.endedAt
                 FROM wake_retry_attempts r JOIN wakes w ON w.wakeId=r.retryWakeId
                 JOIN turns t ON t.seq=r.sourceTurnSeq WHERE r.wakeId=?1
                 """,
                 [root]
               )

      assert due >= ended + 30_000

      assert {:ok, source_scope} =
               DB.query(
                 db,
                 "SELECT ownerUserId,sourceVisibilityScope,sourceAddress FROM wakes WHERE wakeId=?1",
                 [root]
               )

      assert {:ok, ^source_scope} =
               DB.query(
                 db,
                 "SELECT ownerUserId,sourceVisibilityScope,sourceAddress FROM wakes WHERE wakeId=?1",
                 [retry]
               )

      refute retry == root
      assert {:ok, ^entries} = DB.query(db, "SELECT * FROM harklight_wake_entries")
      assert {:ok, ^command_results} = DB.query(db, "SELECT * FROM harklight_command_results")
      assert {:ok, [["active"]]} = DB.query(db, "SELECT state FROM harklight_wake_handles")

      recovered = deliver_discussion_turn!(db, retry, key)
      assert recovered.prompt == turn.prompt

      assert :ok =
               Tightbeam.Ledger.finish(db, recovered.seq, "delivered", nil,
                 owner_lease: recovered.owner_lease
               )

      assert {:ok, [["acted", nil]]} =
               DB.query(
                 db,
                 "SELECT outcome,retryWakeId FROM wake_retry_attempts WHERE wakeId=?1",
                 [retry]
               )

      assert {:ok, [["delivered"]]} =
               DB.query(
                 db,
                 "SELECT t.status FROM wakes w JOIN turns t ON t.seq=w.deliveredTurnSeq WHERE w.wakeId=?1",
                 [retry]
               )

      # Normal turn completion is custody receipt, not an ACK on the agent's behalf.
      assert {:ok, ^command_results} = DB.query(db, "SELECT * FROM harklight_command_results")
      assert {:ok, ^entries} = DB.query(db, "SELECT * FROM harklight_wake_entries")
    end
  end

  test "a refused discussion was received and never creates a retry",
       %{db: db, session: session} do
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "declined"))
    assert {:ok, [[root]]} = DB.query(db, "SELECT wakeId FROM wakes")
    turn = deliver_discussion_turn!(db, root, session.session_key)

    assert :ok =
             Tightbeam.Ledger.finish(db, turn.seq, "failed", "The provider refused the prompt.",
               owner_lease: turn.owner_lease,
               work_outcome: :did_not_perform
             )

    assert {:ok, [[^root]]} = DB.query(db, "SELECT wakeId FROM wakes")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wake_retry_attempts")
  end

  test "repeated discussion failure keeps backoff and never marks an active session gone", %{
    db: db,
    session: session
  } do
    assert {:ok, command_results} = DB.query(db, "SELECT * FROM harklight_command_results")
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "pending"))
    assert {:ok, [[root]]} = DB.query(db, "SELECT wakeId FROM wakes")

    Enum.reduce(1..8, root, fn attempt, wake ->
      turn = deliver_discussion_turn!(db, wake, session.session_key)

      assert :ok =
               Tightbeam.Ledger.finish(db, turn.seq, "failed_unknown", nil,
                 owner_lease: turn.owner_lease
               )

      assert {:ok, [[next, ^attempt, "pending", due, ended]]} =
               DB.query(
                 db,
                 """
                 SELECT w.wakeId,r.attempt,w.state,w.dueAt,t.endedAt
                 FROM wake_retry_attempts p JOIN wake_retry_attempts r ON r.wakeId=p.retryWakeId
                 JOIN wakes w ON w.wakeId=r.wakeId JOIN turns t ON t.seq=p.sourceTurnSeq
                 WHERE p.wakeId=?1
                 """,
                 [wake]
               )

      assert due > ended

      assert {:ok, [["active", nil]]} =
               DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")

      next
    end)

    assert {:ok, ^command_results} = DB.query(db, "SELECT * FROM harklight_command_results")
  end

  test "a failed mixed carrier retries only its discussion without losing other health custody",
       %{db: db, session: session} do
    alias Tightbeam.{Gateway, Ledger, NoticeBatcher, Wakes}
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    assert :ok =
             HarklightWakes.capture_line(
               db,
               @handle,
               event(1, "discussion", "retained discussion")
             )

    assert :ok =
             HarklightWakes.capture_line(
               db,
               @handle,
               event(2, "discussion", "second retained discussion")
             )

    assert {:ok, original_sources} =
             DB.query(db, "SELECT wakeId,prompt FROM wakes ORDER BY wakeId")

    Wakes.schedule(db, %{
      session_key: session.session_key,
      origin: "agent:peer",
      prompt: "unrelated notice",
      due_at: 1,
      class: "fyi"
    })

    assert [carrier] = NoticeBatcher.recover(db, System.system_time(:millisecond) + 1)
    assert {:ok, turn} = Ledger.claim_next(db, session.session_key, "discussion-test")
    assert turn.wake_id == carrier
    assert turn.prompt =~ "unrelated notice"
    assert :ok = Ledger.finish(db, turn.seq, "failed", nil, owner_lease: turn.owner_lease)
    expected = Enum.map(original_sources, fn [root, prompt] -> [root, prompt, "pending"] end)

    assert {:ok, ^expected} =
             DB.query(db, """
             SELECT r.rootWakeId,w.prompt,w.state FROM wake_retry_attempts r
             JOIN wakes w ON w.wakeId=r.wakeId WHERE r.attempt=1 ORDER BY r.rootWakeId
             """)

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               Wakes.record_health_redelivery_source_in_txn(txn, turn.seq, "unclassified")
             end)

    # An unrelated successful turn remains the existing health recovery signal.
    assert {:ok, {:appended, _, _, _}} =
             DB.transaction(db, fn txn ->
               Gateway.deliver_prompt_in_txn(
                 txn,
                 session.session_key,
                 "user:owner",
                 "healthy turn"
               )
             end)

    assert {:ok, healthy} = Ledger.claim_next(db, session.session_key, "discussion-test")

    assert :ok =
             Ledger.finish(db, healthy.seq, "delivered", nil, owner_lease: healthy.owner_lease)

    assert {:ok, 1} =
             DB.transaction(db, fn txn ->
               Wakes.redeliver_pending_health_intents_in_txn(txn, session, healthy)
             end)

    assert {:ok, [[prompt]]} =
             DB.query(db, "SELECT prompt FROM turns WHERE sessionKey=?1 AND status='queued'", [
               session.session_key
             ])

    assert prompt == turn.prompt
  end

  test "discussion retry shares the existing prewrite successor and retains its authority", %{
    db: db,
    session: session
  } do
    alias Tightbeam.{Ledger, NoticeAuthority, NoticeSubmission}

    assert :ok =
             HarklightWakes.capture_line(db, @handle, event(1, "discussion", "prewrite retry"))

    assert {:ok, [[root]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    turn = deliver_discussion_turn!(db, root, session.session_key)

    evidence =
      NoticeSubmission.prewrite_evidence(
        :prompt,
        {:acp_request_not_dispatched, {:transport_capacity_exceeded, 101, 100}}
      )

    assert {:ok, [retry]} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, turn.seq, "failed", nil,
                        owner_lease: turn.owner_lease,
                        prewrite_evidence: evidence
                      )

               NoticeSubmission.restore_in_txn(txn, turn, evidence)
             end)

    seq = turn.seq
    assert %{root_wake_id: ^root, root_turn_seq: ^seq} = NoticeAuthority.resolve!(db, retry)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1 AND state='pending'", [
               retry
             ])
  end

  test "retirement ends a discussion pending after turn failure through the existing gone path",
       %{db: db, session: session} do
    assert {:ok, command_results} = DB.query(db, "SELECT * FROM harklight_command_results")
    calls = fake_harklight_session_end_agent!()

    listener = fn manager, handle, _ ->
      GenServer.call(manager, {:feed_ready, handle})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})

    assert :ok =
             HarklightWakes.capture_line(
               db,
               @handle,
               event(1, "discussion", "pending retirement")
             )

    assert {:ok, [[root]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    turn = deliver_discussion_turn!(db, root, session.session_key)

    assert :ok =
             Tightbeam.Ledger.finish(db, turn.seq, "failed_unknown", nil,
               owner_lease: turn.owner_lease
             )

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        Org.personal_session_key("owner")
      ])

    assert %{state: "retired"} = Org.retire(db, session.session_key, "user:owner", 60_000)

    assert eventually(fn ->
             File.exists?(calls) and
               File.read!(calls) =~ "session end --session #{@handle}"
           end)

    assert {:ok, ^command_results} = DB.query(db, "SELECT * FROM harklight_command_results")
    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
  end

  defp deliver_discussion_turn!(db, wake_id, session_key) do
    assert {:ok, {:appended, ^session_key, _, _}} =
             DB.transaction(db, fn txn ->
               wake = Tightbeam.Wakes.get_in_txn(txn, wake_id)

               Tightbeam.Gateway.deliver_prompt_in_txn(txn, session_key, wake.origin, wake.prompt,
                 wake_id: wake_id,
                 sender: wake.origin,
                 fire_wake_in_txn: true
               )
             end)

    assert {:ok, turn} = Tightbeam.Ledger.claim_next(db, session_key, "discussion-test")
    turn
  end

  test "a completed request retry does not restart listening", %{db: db, call: call} do
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      send(test_pid, :listener_started)
      :ok = GenServer.call(manager, {:feed_ready, handle})
      :ok = GenServer.call(manager, {:finished, handle, :complete})
      send(test_pid, :listener_completed)
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive :listener_started, @manager_event_bound_ms
    assert_receive :listener_completed, @manager_event_bound_ms
    assert %{state: "complete"} = HarklightWakes.register(db, call)
    refute_receive :listener_started, 100
    :ok = stop_supervised(HarklightWakes)
    start_supervised!({HarklightWakes, db: db, listener: listener})
    refute_receive :listener_started, 100

    assert {:ok, [["complete"]]} =
             DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [@handle])
  end

  test "server expiry and supersession reach the origin once and allow idle completion", %{
    db: db,
    call: call
  } do
    opened_under_02!(db)
    assert %{state: "registered"} = HarklightWakes.register(db, call)

    second_op = "0bdb87a0-3a09-4f61-bff4-9a4a704324c9"

    second_payload =
      String.replace(@payload, ~s("message_id":"request"), ~s("message_id":"request2"))

    second_result = String.replace(@result, "request", "request2")
    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, second_op, second_payload)

    assert %{state: "registered"} =
             HarklightWakes.bind_send(
               db,
               call,
               second_op,
               second_payload,
               second_result,
               @handle,
               "sender",
               "request2"
             )

    for {id, state, request} <- [{51, "expired", "request"}, {52, "superseded", "request2"}] do
      line =
        event(id, "terminal", state, request)
        |> JSON.decode!()
        |> put_in(["entry", "author"], "server")
        |> put_in(["entry", "terminal_state"], state)
        |> JSON.encode!()

      assert :ok = HarklightWakes.capture_line(db, @handle, line)
      assert :ok = HarklightWakes.capture_line(db, @handle, line)
    end

    origin_line =
      event(53, "terminal", "not an inbound terminal")
      |> JSON.decode!()
      |> put_in(["entry", "author"], "origin")
      |> JSON.encode!()

    assert {:error, "event_identity_invalid"} =
             HarklightWakes.capture_line(db, @handle, origin_line)

    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")

    assert {:ok, [[2]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId LIKE 'w_harklight_%'")

    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      :ok = GenServer.call(manager, {:finished, handle, :complete})
      send(test_pid, :listener_completed)
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive :listener_completed, @manager_event_bound_ms
    assert %{state: "complete"} = HarklightWakes.register(db, call)

    assert {:ok, [["complete"]]} =
             DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [@handle])
  end

  # STOPGAP toward one Harklight stream per account: a per-conversation listener
  # stops once nothing more can arrive in its conversation.
  test "a conversation whose requests have all ended stops listening after the quiet delay; " <>
         "Chat before then arrives and a new request listens again from the kept position",
       %{db: db, call: call, session: session} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    answer = JSON.encode!(native_answer(9))
    chat = JSON.encode!(feed_chat(10, "request", "after-answer"))

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> "$0.calls"
    printf '%s\n' "$$" > "$0.pid"
    case "$*" in *'--after 8')
      printf '%s\n' '#{answer}' '{"kind":"caught_up","rev":9}'
      sleep 0.2
      printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":10}' ;;
    esac
    exec sleep 300
    """)

    agent = System.find_executable("harklight-agent")
    first_call = "listen --follow --session #{@handle} --after 8\n"
    start_supervised!({HarklightWakes, db: db, quiet_after_ms: 1_500})

    assert eventually(fn ->
             DB.query(db, """
             SELECT d.sessionKey FROM harklight_wake_deliveries d
             JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId
             WHERE e.entryKind='discussion'
             """) == {:ok, [[session.session_key]]}
           end)

    listener = String.trim(File.read!(agent <> ".pid"))
    handle_state = fn -> DB.query(db, "SELECT state FROM harklight_wake_handles") end

    assert eventually(fn ->
             handle_state.() == {:ok, [["complete"]]} and not os_process_alive?(listener)
           end)

    assert File.read!(agent <> ".calls") == first_call
    assert {:ok, [[10]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

    # A gateway start does not listen to it again.
    :ok = stop_supervised(HarklightWakes)
    start_supervised!({HarklightWakes, db: db, quiet_after_ms: 1_500})
    refute eventually(fn -> File.read!(agent <> ".calls") != first_call end, 20)

    assert %{state: "registered"} = bind_extra(db, call, "next-request")

    assert eventually(fn ->
             File.read!(agent <> ".calls") ==
               first_call <> "listen --follow --session #{@handle} --after 10\n"
           end)

    assert handle_state.() == {:ok, [["active"]]}

    # The new request is open, so the conversation keeps its listener.
    refute eventually(fn -> handle_state.() != {:ok, [["active"]]} end, 200)
  end

  test "a gateway start listens to a conversation inside the quiet delay; one past it is read " <>
         "to its end first, so Chat sent while the gateway was down arrives, and then finishes",
       %{db: db, session: session} do
    :ok = HarklightWakes.capture_feed(db, @handle, 9, [native_answer(9)], :live)
    chat = JSON.encode!(feed_chat(10, "request", "while-down"))

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> "$0.calls"
    printf '%s\n' "$$" > "$0.pid"
    if [ -e "$0.chat" ]; then
      printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":10}'
    else
      printf '%s\n' '{"kind":"caught_up","rev":9}'
    fi
    exec sleep 300
    """)

    agent = System.find_executable("harklight-agent")
    call = "listen --follow --session #{@handle} --after 9\n"
    handle_state = fn -> DB.query(db, "SELECT state FROM harklight_wake_handles") end

    # Just answered: Chat can still arrive.
    start_supervised!({HarklightWakes, db: db})
    assert eventually(fn -> File.read(agent <> ".calls") == {:ok, call} end)
    :ok = stop_supervised(HarklightWakes)
    assert {:ok, [["active"]]} = handle_state.()

    # Chat is sent inside the Server's window while the gateway is down, and the
    # gateway comes back an hour later.
    File.touch!(agent <> ".chat")
    later = fn -> System.system_time(:millisecond) + 3_600_000 end
    start_supervised!({HarklightWakes, db: db, wall_now: later})

    assert eventually(fn ->
             handle_state.() == {:ok, [["complete"]]} and
               not os_process_alive?(String.trim(File.read!(agent <> ".pid")))
           end)

    assert {:ok, [[session.session_key]]} ==
             DB.query(db, """
             SELECT d.sessionKey FROM harklight_wake_deliveries d
             JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId
             WHERE e.entryKind='discussion'
             """)

    assert File.read!(agent <> ".calls") == call <> call
    assert {:ok, [[10]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
  end

  test "a conversation whose listener is in an outage past the quiet delay is not finished; " <>
         "Chat sent during the outage arrives after recovery, and then it finishes",
       %{db: db, session: session} do
    :ok = HarklightWakes.capture_feed(db, @handle, 9, [native_answer(9)], :live)
    chat = JSON.encode!(feed_chat(10, "request", "during-outage"))

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> "$0.calls"
    if [ -e "$0.up" ]; then
      printf '%s\n' "$$" > "$0.pid"
      printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":10}'
      exec sleep 300
    fi
    if [ ! -e "$0.failed" ]; then
      : > "$0.failed"
      printf '%s\n' '{"kind":"caught_up","rev":9}'
      sleep 0.2
    fi
    printf '%s\n' 'server returned HTTP 503: Some("retry_later") (request ID Some("transient-feed"))' >&2
    exit 1
    """)

    agent = System.find_executable("harklight-agent")
    calls = fn -> File.read!(agent <> ".calls") |> String.split("\n", trim: true) |> length() end
    handle_state = fn -> DB.query(db, "SELECT state FROM harklight_wake_handles") end

    # The manager's clock stands still until the outage has begun, so the quiet
    # delay cannot elapse while the first listener is caught up and before its
    # failure arrives, however slowly the runner gets there.
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, System.system_time(:millisecond))

    start_supervised!(
      {HarklightWakes,
       db: db,
       quiet_after_ms: 600,
       retry_delays: [50],
       retry_jitter: false,
       feed_cooldown_base_ms: 50,
       feed_cooldown_max_ms: 100,
       feed_steady_delay_ms: 50,
       wall_now: fn -> :atomics.get(clock, 1) end}
    )

    # The listener caught up, then failed, and its retries fail too.
    assert eventually(fn -> File.exists?(agent <> ".calls") and calls.() >= 3 end)

    # Past the quiet delay, with the listener still down, the conversation is open.
    :atomics.add(clock, 1, 1_000)
    Process.sleep(1_000)
    assert {:ok, [[state]]} = handle_state.()
    assert state != "complete"
    assert {:ok, [[9]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

    File.touch!(agent <> ".up")

    assert eventually(fn ->
             DB.query(db, """
             SELECT d.sessionKey FROM harklight_wake_deliveries d
             JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId
             WHERE e.entryKind='discussion'
             """) == {:ok, [[session.session_key]]}
           end)

    assert eventually(fn ->
             handle_state.() == {:ok, [["complete"]]} and
               not os_process_alive?(String.trim(File.read!(agent <> ".pid")))
           end)

    assert {:ok, [[10]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
  end

  test "a conversation listens while its request is open and stops after the request is retracted",
       %{db: db, call: call} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    fake_harklight_agent!("""
    printf '%s\n' "$$" > "$0.pid"
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    exec sleep 300
    """)

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db, quiet_after_ms: 200})
    assert eventually(fn -> File.exists?(agent <> ".pid") end)
    handle_state = fn -> DB.query(db, "SELECT state FROM harklight_wake_handles") end
    refute eventually(fn -> handle_state.() != {:ok, [["active"]]} end, 50)

    assert %{outcome: "committed", wake_effect: "ended"} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: "request"}},
               "retract",
               runner: committed_runner(self(), "retract")
             )

    listener = String.trim(File.read!(agent <> ".pid"))

    assert eventually(fn ->
             handle_state.() == {:ok, [["complete"]]} and not os_process_alive?(listener)
           end)
  end

  # One Harklight stream per account: every conversation is followed on it.
  @second_handle "2f6d1c9a-5b7e-4d3a-9c41-8e0b6a7d5f12"

  defp second_conversation!(db, main) do
    {other, settle} = second_send!(db, main)
    settle.()
    other
  end

  # The account's stream had read to this position, declaring the sender the
  # conversations here are started under.
  defp stream_position!(db, rev) do
    :ok = Tightbeam.HarklightHub.ensure_schema(db)

    assert {:ok, _} =
             DB.query(
               db,
               ~s|INSERT INTO harklight_account_feeds(account,rev,owners) VALUES('',?1,'["sender"]')|,
               [rev]
             )
  end

  # The second conversation's first message, sent and not yet settled: the
  # Server may have it, and this gateway does not know the conversation yet.
  defp second_send!(db, main, sender \\ "sender") do
    other = follower_session(db, main, "agent:origin:two")
    op = "0bdb87a0-3a09-4f61-bff4-9a4a704324d1"

    payload =
      @payload
      |> String.replace(@handle, @second_handle)
      |> String.replace(~s("message_id":"request"), ~s("message_id":"request-two"))
      |> String.replace(~s("sender_id":"sender"), ~s("sender_id":"#{sender}"))

    result =
      @result
      |> String.replace(@handle, @second_handle)
      |> String.replace("request", "request-two")
      |> String.replace(~s("sender_id":"sender"), ~s("sender_id":"#{sender}"))

    call = %{
      session_key: other.session_key,
      principal: {:session, other.session_key},
      transport_session_key: other.session_key,
      params: %{
        harklight_handle: @second_handle,
        harklight_sender_id: sender,
        harklight_message_id: "request-two"
      }
    }

    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, op, payload)
    assert :ok = HarklightWakes.mark_send_attempt(db, call, op, payload)

    {other,
     fn ->
       assert %{state: "registered"} =
                HarklightWakes.bind_send(
                  db,
                  call,
                  op,
                  payload,
                  result,
                  @second_handle,
                  sender,
                  "request-two"
                )
     end}
  end

  defp second_answer(rev) do
    native_answer(rev)
    |> put_in(["data", "session"], @second_handle)
    |> put_in(["data", "item_id"], "request-two")
  end

  defp delivered_kinds(db, session) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT e.handle,e.entryKind FROM harklight_wake_deliveries d
        JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId
        WHERE d.sessionKey=?1 ORDER BY e.feedCursor
        """,
        [session.session_key]
      )

    rows
  end

  @tag shared_feed: true
  test "with the shared feed, conversations of different sessions are followed on one stream " <>
         "and a gateway start continues from the account's position",
       %{db: db, main: main, session: session} do
    other = second_conversation!(db, main)
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    :ok = HarklightWakes.capture_feed(db, @second_handle, 12, [], :live)

    # A conversation on this identity that this gateway did not open: a session
    # that runs the Agent itself. Its rows arrive on the stream too.
    stranger = "9a3b6c1d-2e4f-4a5b-8c7d-0e1f2a3b4c5d"

    stranger_answer =
      native_answer(14)
      |> put_in(["data", "session"], stranger)
      |> put_in(["data", "item_id"], "stranger-item")

    stranger_item =
      JSON.encode!(%{"message" => %{"item_id" => "stranger-item", "session" => stranger}})

    rows =
      Enum.map_join(
        [
          native_answer(9),
          feed_chat(10, "request", "after-answer"),
          second_answer(13),
          stranger_answer,
          feed_chat(15, "stranger-item", "stranger-chat")
        ],
        " ",
        &"'#{JSON.encode!(&1)}'"
      )

    later = JSON.encode!(feed_chat(16, "request-two", "after-start"))

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' #{rows} '{"kind":"caught_up","rev":15}' ;;
        'listen --follow --all-sessions --after 15 --on-expired exit --owner sender')
          printf '%s\n' '#{later}' '{"kind":"caught_up","rev":16}' ;;
        'message-get --item-id stranger-item')
          printf '%s\n' '#{stranger_item}'; exit 0 ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db})
    position = fn -> DB.query(db, "SELECT account,rev FROM harklight_account_feeds") end
    assert eventually(fn -> position.() == {:ok, [["", 15]]} end)

    assert delivered_kinds(db, session) == [[@handle, "terminal"], [@handle, "discussion"]]
    assert delivered_kinds(db, other) == [[@second_handle, "terminal"]]

    # The stream's positions are the account's. The position a conversation's
    # own listener would continue from is not one of them, and is not moved.
    assert {:ok, [[@second_handle, 12], [@handle, 8]]} =
             DB.query(db, "SELECT handle,rev FROM harklight_feed_checkpoints ORDER BY handle")

    # The conversation this gateway does not follow is passed over: looked up to
    # find whose it is, then not captured, not acknowledged and not taken over.
    assert {:ok, [[@second_handle], [@handle]]} =
             DB.query(db, "SELECT handle FROM harklight_wake_handles ORDER BY handle")

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_wake_entries WHERE handle NOT IN (?1,?2)",
               [@handle, @second_handle]
             )

    first_call =
      "listen --follow --all-sessions --after 8 --on-expired exit --owner sender\n" <>
        "message-get --item-id stranger-item\n"

    assert File.read!(agent <> ".calls") == first_call

    :ok = stop_supervised(HarklightWakes)
    start_supervised!({HarklightWakes, db: db})
    assert eventually(fn -> position.() == {:ok, [["", 16]]} end)

    assert delivered_kinds(db, other) == [
             [@second_handle, "terminal"],
             [@second_handle, "discussion"]
           ]

    assert File.read!(agent <> ".calls") ==
             first_call <>
               "listen --follow --all-sessions --after 15 --on-expired exit --owner sender\n"
  end

  @tag shared_feed: true
  test "with the shared feed, an expired position is recovered across all sessions", %{
    db: db,
    main: main,
    session: session
  } do
    other = second_conversation!(db, main)
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    :ok = HarklightWakes.capture_feed(db, @second_handle, 12, [], :live)

    # The recovery is served every waiting row of the identity, including one of
    # a conversation this gateway does not follow; that one is passed over.
    stranger =
      native_answer(20) |> put_in(["data", "session"], "9a3b6c1d-2e4f-4a5b-8c7d-0e1f2a3b4c5d")

    waiting =
      Enum.map_join(
        [feed_chat(21, "request", "while-expired"), stranger, second_answer(19)],
        " ",
        &"'#{JSON.encode!(&1)}'"
      )

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '{"kind":"cursor_expired","rev":8}'; exit 2 ;;
        'read --all-sessions --pending --prepare --owner sender')
          printf '%s\n' '{"kind":"baseline_prepared","session":null,"rev":30,"token":"page","answers":"all"}'
          exit 0 ;;
        'read --all-sessions --pending --resume page --owner sender')
          printf '%s\n' '{"kind":"baseline","rev":30}' #{waiting} '{"kind":"baseline_complete","rev":30}'
          exit 0 ;;
        'listen --follow --all-sessions --after 30 --on-expired exit --owner sender')
          printf '%s\n' '{"kind":"caught_up","rev":30}'
          exec sleep 300 ;;
        *) exit 2 ;;
      esac
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn ->
             DB.query(db, "SELECT rev,recoveryToken FROM harklight_account_feeds") ==
               {:ok, [[30, nil]]} and
               File.read!(agent <> ".calls") =~ "--after 30"
           end)

    assert delivered_kinds(db, session) == [[@handle, "discussion"]]
    assert delivered_kinds(db, other) == [[@second_handle, "terminal"]]

    assert {:ok, [[@second_handle], [@handle]]} =
             DB.query(db, "SELECT handle FROM harklight_wake_handles ORDER BY handle")

    assert File.read!(agent <> ".calls") == """
           listen --follow --all-sessions --after 8 --on-expired exit --owner sender
           read --all-sessions --pending --prepare --owner sender
           read --all-sessions --pending --resume page --owner sender
           listen --follow --all-sessions --after 30 --on-expired exit --owner sender
           """
  end

  @tag shared_feed: true
  test "with the shared feed, rows of a conversation whose send has not settled are kept: " <>
         "another conversation's Chat still arrives, and the kept rows are delivered when the send settles",
       %{db: db, main: main, session: session} do
    {other, settle} = second_send!(db, main)
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    # The Server accepted the second conversation's message, so the person can
    # answer it and Chat on it before this gateway knows the conversation. A
    # row of an item the Server no longer has is passed over as well, and so
    # is a row of an item another connection of the account sent.
    rows =
      Enum.map_join(
        [
          second_answer(9),
          feed_chat(10, "request-two", "early-chat"),
          feed_chat(11, "gone-item", "gone-chat"),
          feed_chat(12, "elsewhere-item", "elsewhere-chat"),
          feed_chat(13, "request", "prompt-chat")
        ],
        " ",
        &"'#{JSON.encode!(&1)}'"
      )

    second_item =
      JSON.encode!(%{"message" => %{"item_id" => "request-two", "session" => @second_handle}})

    elsewhere = ~s({"item":{"item_id":"elsewhere-item"},"view":"account"})

    not_found =
      ~s({"kind":"refused","operation":"message-get","status":404,"error":"not_found"})

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' #{rows} '{"kind":"caught_up","rev":13}' ;;
        'message-get --item-id request-two')
          printf '%s\n' '#{second_item}'; exit 0 ;;
        'message-get --item-id gone-item')
          printf '%s\n' '#{not_found}'; exit 2 ;;
        'message-get --item-id elsewhere-item')
          printf '%s\n' '#{elsewhere}'; exit 0 ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")

    kept = fn ->
      DB.query(db, "SELECT handle,rev FROM harklight_account_feed_kept ORDER BY rev")
    end

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})

        # The first conversation's Chat came after the rows that cannot be
        # applied yet, and it is delivered without waiting for them.
        assert eventually(fn ->
                 delivered_kinds(db, session) == [[@handle, "discussion"]]
               end)
      end)

    refute log =~ "Harklight shared feed stopped"
    assert DB.query(db, "SELECT rev FROM harklight_account_feeds") == {:ok, [[13]]}
    assert kept.() == {:ok, [[@second_handle, 9], [@second_handle, 10]]}
    assert delivered_kinds(db, other) == []

    settle.()

    assert eventually(fn ->
             delivered_kinds(db, other) == [
               [@second_handle, "terminal"],
               [@second_handle, "discussion"]
             ]
           end)

    assert eventually(fn -> kept.() == {:ok, []} end)
    assert delivered_kinds(db, session) == [[@handle, "discussion"]]

    # Nothing was read again for it: the rows the stream kept were applied.
    assert File.read!(agent <> ".calls") == """
           listen --follow --all-sessions --after 8 --on-expired exit --owner sender
           message-get --item-id request-two
           message-get --item-id gone-item
           message-get --item-id elsewhere-item
           """
  end

  @tag shared_feed: true
  test "with the shared feed, a conversation's own pending read left with a row whose send has " <>
         "not settled does not stop the stream: its rows are kept and applied as they can be",
       %{db: db, call: call, session: session} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    # The conversation's own listener had prepared a pending read when the
    # account moved to the stream, and a second message in the conversation
    # was sent and has not settled.
    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_pending_opens(handle,rev,token) VALUES(?1,20,'own-read')",
               [@handle]
             )

    op = "5c1e7a52-6d0b-4b7e-9d53-1f4a8c2e9b60"
    payload = String.replace(@payload, ~s("message_id":"request"), ~s("message_id":"other"))
    result = String.replace(@result, ~s("request":"request"), ~s("request":"other"))
    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, op, payload)
    assert :ok = HarklightWakes.mark_send_attempt(db, call, op, payload)

    served =
      Enum.map_join(
        [
          feed_chat(18, "request", "served-chat"),
          native_answer(19) |> put_in(["data", "item_id"], "other")
        ],
        " ",
        &"'#{JSON.encode!(&1)}'"
      )

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'read --session #{@handle} --pending --resume own-read')
          printf '%s\n' '{"kind":"baseline","rev":20}' #{served} '{"kind":"baseline_complete","rev":20}'
          exit 0 ;;
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '{"kind":"caught_up","rev":20}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    kept = fn -> DB.query(db, "SELECT handle,rev FROM harklight_account_feed_kept") end

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})

        assert eventually(fn ->
                 DB.query(db, "SELECT rev FROM harklight_account_feeds") == {:ok, [[20]]}
               end)
      end)

    refute log =~ "Harklight shared feed stopped"
    assert delivered_kinds(db, session) == [[@handle, "discussion"]]
    assert kept.() == {:ok, [[@handle, 19]]}
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_pending_opens")

    assert %{state: "registered"} =
             HarklightWakes.bind_send(db, call, op, payload, result, @handle, "sender", "other")

    assert eventually(fn ->
             delivered_kinds(db, session) == [[@handle, "discussion"], [@handle, "terminal"]]
           end)

    assert eventually(fn -> kept.() == {:ok, []} end)
  end

  @tag shared_feed: true
  test "with the shared feed, a row whose capture fails is passed over: another conversation's " <>
         "Chat still arrives, and the stream does not stop or read the row again",
       %{db: db, main: main, session: session} do
    other = second_conversation!(db, main)
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    :ok = HarklightWakes.capture_feed(db, @second_handle, 8, [], :live)

    # The second conversation's answer breaks a constraint every time it is
    # stored.
    assert :ok =
             DB.execute(db, """
             CREATE TABLE poison(x INTEGER NOT NULL);
             CREATE TRIGGER poison_row BEFORE INSERT ON harklight_wake_entries
             WHEN NEW.messageId='request-two'
             BEGIN INSERT INTO poison(x) VALUES(NULL); END;
             """)

    rows =
      Enum.map_join(
        [second_answer(9), feed_chat(10, "request", "after-poison")],
        " ",
        &"'#{JSON.encode!(&1)}'"
      )

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' #{rows} '{"kind":"caught_up","rev":10}' ;;
        'listen --follow --all-sessions --after 10 --on-expired exit --owner sender')
          printf '%s\n' '{"kind":"caught_up","rev":10}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})

        assert eventually(fn ->
                 delivered_kinds(db, session) == [[@handle, "discussion"]]
               end)

        assert eventually(fn ->
                 DB.query(db, "SELECT rev FROM harklight_account_feeds") == {:ok, [[10]]}
               end)

        # A gateway start continues past the row.
        :ok = stop_supervised(HarklightWakes)
        start_supervised!({HarklightWakes, db: db})

        assert eventually(fn ->
                 File.read!(agent <> ".calls") == """
                 listen --follow --all-sessions --after 8 --on-expired exit --owner sender
                 listen --follow --all-sessions --after 10 --on-expired exit --owner sender
                 """
               end)
      end)

    refute log =~ "Harklight shared feed stopped"

    # The row that was not delivered can be found from the log.
    assert log =~
             "Harklight shared feed row passed over (capture_failed) " <>
               "handle=#{@second_handle} rev=9 item=request-two."

    assert log =~
             ~r/Harklight shared feed capture handle=#{@second_handle} rev=9 item=request-two failed \(\S+\)/

    assert delivered_kinds(db, other) == []
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_account_feed_kept")
  end

  # The database refuses the write for a reason of its own, as a full or
  # unreadable disk does: once as a statement that fails, once as a statement
  # the database cannot prepare, which it reports as its own message.
  for {failure, statement} <- [
        {"a statement that fails", "SELECT RAISE(ABORT,'disk I/O error')"},
        {"a statement that cannot be prepared", "INSERT INTO missing_table VALUES(1)"}
      ] do
    @tag shared_feed: true
    test "with the shared feed, a database failure that is not the row's (#{failure}) stops the " <>
           "stream and the row is delivered once the database answers again",
         %{db: db, session: session} do
      database_failure_stops_the_stream(db, session, unquote(statement))
    end
  end

  defp database_failure_stops_the_stream(db, session, statement) do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER database_failure BEFORE INSERT ON harklight_wake_entries
             BEGIN #{statement}; END;
             """)

    chat = JSON.encode!(feed_chat(9, "request", "kept-for-later"))

    fake_harklight_agent!(
      """
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":9}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})
        Process.sleep(1_500)

        # Nothing was skipped: the position has not moved past the row.
        assert DB.query(db, "SELECT rev FROM harklight_account_feeds") == {:ok, [[8]]}
        assert delivered_kinds(db, session) == []

        assert :ok = DB.execute(db, "DROP TRIGGER database_failure")

        assert eventually(fn ->
                 delivered_kinds(db, session) == [[@handle, "discussion"]]
               end)
      end)

    assert log =~ "Harklight shared feed stopped (capture_unavailable)"
    refute log =~ "passed over"
  end

  @tag shared_feed: true
  test "with the shared feed, rows that arrive while a conversation's session is away are kept " <>
         "and delivered when the session comes back; another conversation's Chat is not held up",
       %{db: db, main: main, session: session} do
    other = second_conversation!(db, main)
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    :ok = HarklightWakes.capture_feed(db, @second_handle, 8, [], :live)

    assert {:ok, _} =
             DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               session.session_key
             ])

    # The answer is given now: one long past would leave nothing more to arrive.
    answer =
      put_in(native_answer(9), ["data", "terminal", "at_ms"], System.system_time(:millisecond))

    rows =
      Enum.map_join(
        [
          answer,
          feed_chat(10, "request", "while-away"),
          feed_chat(11, "request-two", "other-chat")
        ],
        " ",
        &"'#{JSON.encode!(&1)}'"
      )

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' #{rows} '{"kind":"caught_up","rev":11}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")

    kept = fn ->
      DB.query(db, "SELECT handle,rev FROM harklight_account_feed_kept ORDER BY rev")
    end

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})

        assert eventually(fn ->
                 delivered_kinds(db, other) == [[@second_handle, "discussion"]]
               end)

        assert eventually(fn -> kept.() == {:ok, [[@handle, 9], [@handle, 10]]} end)
        assert delivered_kinds(db, session) == []

        set_origin_state!(db, session.session_key, "active")

        assert eventually(fn ->
                 delivered_kinds(db, session) == [[@handle, "terminal"], [@handle, "discussion"]]
               end)

        assert eventually(fn -> kept.() == {:ok, []} end)
      end)

    refute log =~ "passed over"
    refute log =~ "Harklight shared feed stopped"

    # Nothing was read again: the kept rows were applied.
    assert File.read!(agent <> ".calls") ==
             "listen --follow --all-sessions --after 8 --on-expired exit --owner sender\n"
  end

  @tag shared_feed: true
  test "with the shared feed, a conversation is finished when the Server's Chat close time for " <>
         "its last message has passed, and Chat the Server accepted after that is still delivered",
       %{db: db, main: main, session: session} do
    other = second_conversation!(db, main)
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    :ok = HarklightWakes.capture_feed(db, @second_handle, 8, [], :live)

    closes = System.system_time(:millisecond) + 3_000

    answer =
      put_in(native_answer(9), ["data", "chat"], %{"closes_at_ms" => closes, "closed" => false})

    fake_harklight_agent!(
      """
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '#{JSON.encode!(answer)}' '{"kind":"caught_up","rev":9}'
          sleep 8
          printf '%s\n' '#{JSON.encode!(feed_chat(10, "request", "after-close"))}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    state = fn handle ->
      DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [handle])
    end

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})

        assert eventually(fn -> delivered_kinds(db, session) == [[@handle, "terminal"]] end)

        # Not before the time the Server gave.
        if System.system_time(:millisecond) < closes - 1_000,
          do: assert(state.(@handle) == {:ok, [["active"]]})

        assert eventually(fn -> state.(@handle) == {:ok, [["complete"]]} end)
        assert System.system_time(:millisecond) >= closes

        # The Server accepted this Chat, so it was inside the Server's window.
        assert eventually(fn ->
                 delivered_kinds(db, session) == [[@handle, "terminal"], [@handle, "discussion"]]
               end)

        assert eventually(fn -> state.(@handle) == {:ok, [["complete"]]} end)
      end)

    # A conversation with a request still open is not finished.
    assert state.(@second_handle) == {:ok, [["active"]]}
    assert delivered_kinds(db, other) == []
    refute log =~ "passed over"
    refute log =~ "Harklight shared feed stopped"
  end

  @tag shared_feed: true
  test "with the shared feed, Chat the Server accepted after a conversation finished reaches " <>
         "its follower and the successor of its retired session",
       %{db: db, main: main, session: session, call: call} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    follower = follower_session(db, main, "agent:late:follower")
    successor = follower_session(db, main, "agent:late:successor")

    assert %{outcome: "committed"} =
             HarklightFollows.follow(
               db,
               follow_call(call, follower, %{handle: @handle}),
               runner: lifecycle_runner(db),
               activate: false
             )

    assert %{"eventId" => _} =
             Tightbeam.Gateway.handlers(%{db: db})["session-custody-transfer"].(%{
               principal: {:user, "owner"},
               params: %{
                 from_session_key: session.session_key,
                 to_session_key: successor.session_key,
                 idempotency_key: "late-successor"
               }
             })

    Org.retire(db, session.session_key, "user:owner", 60_000)

    closes = System.system_time(:millisecond) + 3_000

    answer =
      put_in(native_answer(9), ["data", "chat"], %{"closes_at_ms" => closes, "closed" => false})

    fake_harklight_agent!(
      """
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '#{JSON.encode!(answer)}' '{"kind":"caught_up","rev":9}'
          sleep 8
          printf '%s\n' '#{JSON.encode!(feed_chat(10, "request", "after-close"))}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    state = fn ->
      DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [@handle])
    end

    both = [[@handle, "terminal"], [@handle, "discussion"]]

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})

        assert eventually(fn -> delivered_kinds(db, follower) == [[@handle, "terminal"]] end)
        assert eventually(fn -> delivered_kinds(db, successor) == [[@handle, "terminal"]] end)
        assert eventually(fn -> state.() == {:ok, [["complete"]]} end)
        assert System.system_time(:millisecond) >= closes

        # The conversation finished first; the Server accepted this Chat.
        assert eventually(fn -> delivered_kinds(db, follower) == both end)
        assert eventually(fn -> delivered_kinds(db, successor) == both end)
        assert eventually(fn -> state.() == {:ok, [["complete"]]} end)
      end)

    assert delivered_kinds(db, session) == []
    assert DB.query(db, "SELECT handle,rev FROM harklight_account_feed_kept") == {:ok, []}
    refute log =~ "passed over"
    refute log =~ "kept rows dropped"
  end

  @tag shared_feed: true
  test "with the shared feed, a conversation whose answer carries no Chat close time is " <>
         "finished the stopgap delay after the answer, and not before",
       %{db: db, session: session} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    fake_harklight_agent!(
      """
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '#{JSON.encode!(native_answer(9))}' '{"kind":"caught_up","rev":9}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    state = fn ->
      DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [@handle])
    end

    start_supervised!({HarklightWakes, db: db, quiet_after_ms: 3_000})

    assert eventually(fn -> delivered_kinds(db, session) == [[@handle, "terminal"]] end)

    {:ok, [[answered]]} =
      DB.query(db, "SELECT capturedAt FROM harklight_wake_entries WHERE handle=?1", [@handle])

    if System.system_time(:millisecond) < answered + 2_000,
      do: assert(state.() == {:ok, [["active"]]})

    assert eventually(fn -> state.() == {:ok, [["complete"]]} end)
    assert System.system_time(:millisecond) >= answered + 3_000
  end

  @tag shared_feed: true
  test "with the shared feed, rows kept for a conversation whose session is retired with no " <>
         "follower are dropped when its Chat window closes, and the conversation is finished",
       %{db: db, session: session} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    assert {:ok, _} =
             DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               session.session_key
             ])

    closes = System.system_time(:millisecond) + 3_000

    answer =
      put_in(native_answer(9), ["data", "chat"], %{"closes_at_ms" => closes, "closed" => false})

    fake_harklight_agent!(
      """
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '#{JSON.encode!(answer)}' '{"kind":"caught_up","rev":9}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    kept = fn -> DB.query(db, "SELECT handle,rev FROM harklight_account_feed_kept") end

    state = fn ->
      DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [@handle])
    end

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})

        # Until the window closes a follower could still be given the answer.
        assert eventually(fn -> kept.() == {:ok, [[@handle, 9]]} end)

        if System.system_time(:millisecond) < closes - 1_000,
          do: assert(state.() != {:ok, [["complete"]]})

        assert eventually(fn -> kept.() == {:ok, []} end)
        assert eventually(fn -> state.() == {:ok, [["complete"]]} end)
        assert System.system_time(:millisecond) >= closes
      end)

    assert delivered_kinds(db, session) == []

    assert log =~
             "Harklight shared feed kept rows dropped (conversation finished with no session " <>
               "to give them to) handle=#{@handle} rev=9."
  end

  @tag shared_feed: true
  test "with the shared feed, a first start reads what waits for the senders it declares and " <>
         "follows from there; waiting rows that share the read's position are all kept",
       %{db: db, main: main, session: session} do
    {other, settle} = second_send!(db, main)
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    # A declared read serves every waiting row at its one position. Two Chat
    # rows of the conversation whose send has not settled are among them.
    waiting =
      Enum.map_join(
        [
          feed_chat(40, "request-two", "early-one"),
          feed_chat(40, "request", "waiting-chat"),
          feed_chat(40, "request-two", "early-two")
        ],
        " ",
        &"'#{JSON.encode!(&1)}'"
      )

    second_item =
      JSON.encode!(%{"message" => %{"item_id" => "request-two", "session" => @second_handle}})

    live = JSON.encode!(feed_chat(41, "request", "new-chat"))

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'read --all-sessions --pending --prepare --owner sender')
          printf '%s\n' '{"kind":"baseline_prepared","session":null,"rev":40,"token":"page","answers":"all"}'
          exit 0 ;;
        'read --all-sessions --pending --resume page --owner sender')
          printf '%s\n' '{"kind":"baseline","rev":40}' #{waiting} '{"kind":"baseline_complete","rev":40}'
          exit 0 ;;
        'listen --follow --all-sessions --after 40 --on-expired exit --owner sender')
          printf '%s\n' '#{live}' '{"kind":"caught_up","rev":41}' ;;
        'message-get --item-id request-two')
          printf '%s\n' '#{second_item}'; exit 0 ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn ->
             DB.query(db, "SELECT rev,recoveryToken,owners FROM harklight_account_feeds") ==
               {:ok, [[41, nil, ~s(["sender"])]]}
           end)

    chats = fn handle ->
      {:ok, rows} =
        DB.query(
          db,
          """
          SELECT json_extract(rawLine,'$.data.entry_id') FROM harklight_wake_entries
          WHERE handle=?1 ORDER BY feedCursor
          """,
          [handle]
        )

      Enum.map(rows, &hd/1)
    end

    assert chats.(@handle) == ["waiting-chat", "new-chat"]
    assert length(delivered_kinds(db, session)) == 2

    assert DB.query(
             db,
             "SELECT handle,rev,id FROM harklight_account_feed_kept ORDER BY rowid"
           ) == {:ok, [[@second_handle, 40, "early-one"], [@second_handle, 40, "early-two"]]}

    # The position the first conversation's own listener would continue from is
    # the Server's for that conversation, not the account's: it stays.
    assert {:ok, [[@handle, 8]]} =
             DB.query(db, "SELECT handle,rev FROM harklight_feed_checkpoints")

    settle.()
    assert eventually(fn -> chats.(@second_handle) == ["early-one", "early-two"] end)
    assert eventually(fn -> length(delivered_kinds(db, other)) == 2 end)

    assert eventually(fn ->
             DB.query(db, "SELECT handle FROM harklight_account_feed_kept") == {:ok, []}
           end)

    assert File.read!(agent <> ".calls") == """
           read --all-sessions --pending --prepare --owner sender
           read --all-sessions --pending --resume page --owner sender
           message-get --item-id request-two
           message-get --item-id request-two
           listen --follow --all-sessions --after 40 --on-expired exit --owner sender
           """
  end

  @tag shared_feed: true
  test "with the shared feed, a conversation started under a sender not yet declared starts " <>
         "the stream again with it: what waits is read once and the position is kept",
       %{db: db, main: main, session: session} do
    {other, settle} = second_send!(db, main, "another-sender")
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    # Its answer is served to the stream before its sender is declared, and
    # again by the read that declares it.
    early = JSON.encode!(second_answer(9))
    again = JSON.encode!(second_answer(30))
    later = JSON.encode!(feed_chat(10, "request", "after-declaring"))
    both = "--owner another-sender --owner sender"

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '#{early}' '{"kind":"caught_up","rev":9}' ;;
        'read --all-sessions --pending --prepare #{both}')
          printf '%s\n' '{"kind":"baseline_prepared","session":null,"rev":30,"token":"page","answers":"all"}'
          exit 0 ;;
        'read --all-sessions --pending --resume page #{both}')
          printf '%s\n' '{"kind":"baseline","rev":30}' '#{again}' '{"kind":"baseline_complete","rev":30}'
          exit 0 ;;
        'listen --follow --all-sessions --after 9 --on-expired exit #{both}')
          printf '%s\n' '#{later}' '{"kind":"caught_up","rev":10}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")
    position = fn -> DB.query(db, "SELECT rev,owners FROM harklight_account_feeds") end

    log =
      capture_log(fn ->
        start_supervised!({HarklightWakes, db: db})
        assert eventually(fn -> position.() == {:ok, [[9, ~s(["sender"])]]} end)
        assert delivered_kinds(db, other) == []

        settle.()

        assert eventually(fn ->
                 position.() == {:ok, [[10, ~s(["another-sender","sender"])]]}
               end)
      end)

    # Starting again to declare a sender is not a stop: nobody is told.
    refute log =~ "Harklight shared feed stopped"
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_listener_outages")

    # The answer reached its session once, and nothing after the stream's
    # position was skipped.
    assert delivered_kinds(db, other) == [[@second_handle, "terminal"]]
    assert delivered_kinds(db, session) == [[@handle, "discussion"]]

    assert File.read!(agent <> ".calls") == """
           listen --follow --all-sessions --after 8 --on-expired exit --owner sender
           read --all-sessions --pending --prepare #{both}
           read --all-sessions --pending --resume page #{both}
           listen --follow --all-sessions --after 9 --on-expired exit #{both}
           """
  end

  @tag shared_feed: true
  test "with the shared feed, a conversation held at its own listener's crash limit is followed " <>
         "again, and what arrived during the hold is delivered",
       %{db: db, session: session} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    # Its own listener stopped at the crash limit before the account moved to
    # the stream. Nothing starts that listener again here.
    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='unavailable',lastError=?2 WHERE handle=?1",
               [@handle, Tightbeam.HarklightHoldReason.crash_limit_diagnostic()]
             )

    assert {:ok, _} =
             DB.query(db, "INSERT INTO harklight_feed_stops(handle) VALUES(?1)", [@handle])

    assert {:error, "listener_fenced"} =
             HarklightWakes.capture_feed(db, @handle, 9, [], :live)

    held = JSON.encode!(feed_chat(9, "request", "during-hold"))

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '#{held}' '{"kind":"caught_up","rev":9}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_account_feeds") == {:ok, [[9]]}
           end)

    assert delivered_kinds(db, session) == [[@handle, "discussion"]]
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])
  end

  @tag shared_feed: true
  test "with the shared feed, the conversations of a stream that stays stopped are told as a " <>
         "listener of their own would tell them, and told again when it is back; a stream " <>
         "that is back sooner tells nobody",
       %{db: db, main: main, session: session} do
    alias Tightbeam.HarklightListenerOutage, as: Outage

    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    fake_harklight_agent!(
      """
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          if [ -e "$0.down" ]; then exit 1; fi
          printf '%s\n' '{"kind":"caught_up","rev":8}'
          while [ ! -e "$0.down" ]; do sleep 0.02; done
          exit 1 ;;
        *) exit 2 ;;
      esac
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")

    manager =
      start_supervised!(
        {HarklightWakes, db: db, outage_notice_delay_ms: 1_000, feed_steady_delay_ms: 150}
      )

    out = fn ->
      {:ok, rows} = Outage.pending(db)
      rows |> Enum.map(&hd/1) |> Enum.sort()
    end

    states = fn ->
      {:ok, rows} =
        DB.query(db, "SELECT handle,state FROM harklight_wake_handles ORDER BY handle")

      rows
    end

    told = fn pattern ->
      {:ok, rows} =
        DB.query(
          db,
          "SELECT sessionKey,prompt FROM wakes WHERE wakeId LIKE ?1 ORDER BY sessionKey",
          [pattern]
        )

      rows
    end

    retry = fn -> Tightbeam.HarklightHub.retry(:sys.get_state(manager).hubs[""]) end

    # The stream is up and has caught up.
    assert eventually(fn ->
             hub = :sys.get_state(manager).hubs[""]
             is_pid(hub) and :sys.get_state(hub).caught_up
           end)

    # The stream stops and stays stopped. The conversation it followed is out,
    # and so is one that starts while it is stopped.
    File.touch!(agent <> ".down")
    assert eventually(fn -> out.() == [@handle] end)
    other = second_conversation!(db, main)
    assert eventually(fn -> out.() == Enum.sort([@handle, @second_handle]) end)

    assert [@handle, "unavailable"] in states.()
    assert eventually(fn -> length(told.("w_harklight_notice_recovery_%")) == 2 end)

    for {receiver, handle} <- [{session, @handle}, {other, @second_handle}] do
      assert [[told_session, prompt]] = told.("w_harklight_notice_recovery_" <> handle)
      assert told_session == receiver.session_key

      assert prompt ==
               "Harklight listening for session #{receiver.session_key} and handle #{handle} " <>
                 "stopped (listener_stopped). Replies on this thread will not reach the " <>
                 "current receiver while it is unavailable. Automatic recovery continues."
    end

    assert told.("w_harklight_listening_%") == []

    # It is back, and has stayed up: both are told, and neither is out.
    File.rm!(agent <> ".down")
    retry.()
    assert eventually(fn -> length(told.("w_harklight_listening_%")) == 2 end)

    assert Enum.sort(told.("w_harklight_listening_%")) ==
             Enum.sort(
               for {receiver, handle} <- [{session, @handle}, {other, @second_handle}] do
                 [
                   receiver.session_key,
                   "Tightbeam is receiving Harklight updates again for conversation #{handle}."
                 ]
               end
             )

    assert out.() == []
    assert states.() == Enum.sort([[@handle, "active"], [@second_handle, "active"]])

    await_manager_state(
      manager,
      &(&1.outage_arms == %{} and &1.recovery_owners == %{})
    )

    # A stream that is back before the notice is due tells nobody.
    File.touch!(agent <> ".down")
    assert eventually(fn -> out.() == Enum.sort([@handle, @second_handle]) end)
    File.rm!(agent <> ".down")
    retry.()
    assert eventually(fn -> out.() == [] end)
    assert states.() == Enum.sort([[@handle, "active"], [@second_handle, "active"]])
    assert length(told.("w_harklight_notice_recovery_%")) == 2
    assert length(told.("w_harklight_listening_%")) == 2
  end

  @tag shared_feed: true
  test "with the shared feed, a stream that keeps dying before it can say it stopped still " <>
         "tells its conversation, and the next one that stays up tells it it is back",
       %{db: db, session: session} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)

    fake_harklight_agent!(
      """
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender')
          printf '%s\n' '{"kind":"caught_up","rev":8}' ;;
        *) exit 2 ;;
      esac
      exec sleep 300
      """,
      "0.2.19"
    )

    manager =
      start_supervised!(
        {HarklightWakes, db: db, outage_notice_delay_ms: 400, feed_steady_delay_ms: 150}
      )

    stream = fn -> :sys.get_state(manager).hubs[""] end

    told = fn pattern ->
      {:ok, rows} =
        DB.query(db, "SELECT sessionKey,prompt FROM wakes WHERE wakeId LIKE ?1", [pattern])

      rows
    end

    # The stream is up and has caught up.
    assert eventually(fn -> is_pid(stream.()) and :sys.get_state(stream.()).caught_up end)

    first = stream.()
    Process.exit(first, :kill)

    assert eventually(fn ->
             match?({:ok, [[@handle | _]]}, Tightbeam.HarklightListenerOutage.pending(db))
           end)

    # The stream started in its place dies before it has stayed up.
    assert eventually(fn -> stream.() not in [nil, first] end)
    Process.exit(stream.(), :kill)

    assert eventually(fn -> told.("w_harklight_notice_recovery_%") != [] end)

    assert told.("w_harklight_notice_recovery_%") == [
             [
               session.session_key,
               "Harklight listening for session #{session.session_key} and handle #{@handle} " <>
                 "stopped (listener_failed). Replies on this thread will not reach the " <>
                 "current receiver while it is unavailable. Automatic recovery continues."
             ]
           ]

    assert eventually(fn -> told.("w_harklight_listening_%") != [] end)

    assert told.("w_harklight_listening_%") == [
             [
               session.session_key,
               "Tightbeam is receiving Harklight updates again for conversation #{@handle}."
             ]
           ]

    assert {:ok, []} = Tightbeam.HarklightListenerOutage.pending(db)

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])
  end

  @tag shared_feed: true
  test "with the shared feed, an Agent that refuses the stream's listen is reported to Main " <>
         "once for the stream, and each conversation's notice carries what the Agent said",
       %{db: db, main: main, session: session} do
    other = second_conversation!(db, main)
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    :ok = HarklightWakes.capture_feed(db, @second_handle, 8, [], :live)
    compatibility_statement!(["0.2.17"])

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      printf '%s\n' "error: unexpected argument '--all-sessions' found" >&2
      exit 2
      """,
      "0.2.17"
    )

    agent = System.find_executable("harklight-agent")
    calls = fn -> String.split(File.read!(agent <> ".calls"), "\n", trim: true) end
    main_key = main.session_key
    start_supervised!({HarklightWakes, db: db, outage_notice_delay_ms: 0})

    notices = fn ->
      {:ok, rows} =
        DB.query(
          db,
          "SELECT sessionKey,prompt FROM wakes WHERE wakeId LIKE 'w_harklight_notice_recovery_%'"
        )

      rows
    end

    assert eventually(fn -> length(notices.()) == 2 end)
    assert eventually(fn -> main_wakes(db, "w_harklight_incompatible_%") != [] end)

    # Further failed starts of the stream in the same stop add no report.
    attempts = length(calls.())
    assert eventually(fn -> length(calls.()) > attempts end)
    assert [[^main_key, "blocker", prompt]] = main_wakes(db, "w_harklight_incompatible_%")
    assert prompt =~ "Harklight incompatibility report"
    assert prompt =~ "did not recognize a command or flag"
    assert prompt =~ "Agent: harklight-agent 0.2.17 at #{agent}."
    assert prompt =~ "Failing operation: listen."
    assert prompt =~ "Tested Agent versions: 0.2.17."

    assert Enum.sort(Enum.map(notices.(), &hd/1)) ==
             Enum.sort([session.session_key, other.session_key])

    for [_, notice] <- notices.() do
      assert notice =~ "stopped (listener_stopped). LISTEN failure: reason_code=feed_refused | "
      assert notice =~ "unexpected argument '--all-sessions' found"
      assert notice =~ "Automatic recovery continues."
    end
  end

  @tag shared_feed: true
  test "with the shared feed, a refused reconnect of the stream's Agent is reported to Main " <>
         "once until the Agent is through",
       %{db: db, main: main} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    compatibility_statement!(["0.2.19"])
    line = "listen: this identity is not accepted (revoked or never enrolled); reconnecting"

    fake_harklight_agent!(
      """
      case "$*" in
        'listen --follow --all-sessions --after 8 --on-expired exit --owner sender') ;;
        *) exit 2 ;;
      esac
      printf '%s\n' '{"kind":"caught_up","rev":8}'
      for attempt in 1 2 3 4; do
        printf '%s\n' '#{line}' >&2
        sleep 0.05
      done
      touch "$0.first"
      while [ ! -e "$0.resume" ]; do sleep 0.02; done
      printf '%s\n' 'listen: live updates resumed' >&2
      printf '%s\n' '#{line}' >&2
      touch "$0.second"
      exec sleep 30
      """,
      "0.2.19"
    )

    agent = System.find_executable("harklight-agent")
    main_key = main.session_key
    reports = fn -> main_wakes(db, "w_harklight_incompatible_%") end
    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn -> File.exists?(agent <> ".first") and reports.() != [] end)
    refute eventually(fn -> length(reports.()) > 1 end, 30)
    assert [[^main_key, "blocker", prompt]] = reports.()
    assert prompt =~ "keeps failing while the Agent reconnects"
    assert prompt =~ "did not accept this Agent's identity certificate"
    assert prompt =~ @handle
    assert prompt =~ "Agent: harklight-agent 0.2.19 at #{agent}."

    # The stream was never stopped: no outage, no receiver notice.
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_listener_outages")
    assert main_wakes(db, "w_harklight_notice_%") == []

    # After the Agent got through, the same refusal is a new episode.
    File.touch!(agent <> ".resume")
    assert eventually(fn -> File.exists?(agent <> ".second") and length(reports.()) == 2 end)
  end

  @tag shared_feed: true
  test "with the shared feed, an untested Agent version wakes Main once, and the Agent is " <>
         "asked its version once",
       %{db: db, main: main} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    stream_position!(db, 8)
    compatibility_statement!(["0.2.16", "0.2.17"])

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      printf '%s\n' '{"kind":"caught_up","rev":8}'
      exec sleep 30
      """,
      "0.2.19",
      log_version: true
    )

    agent = System.find_executable("harklight-agent")
    main_key = main.session_key
    untested = fn -> main_wakes(db, "w_harklight_agent_untested_%") end

    listens = fn ->
      File.read!(agent <> ".calls") |> String.split("listen --follow") |> length()
    end

    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn -> length(untested.()) == 1 end)
    assert [[^main_key, "fyi", prompt]] = untested.()
    assert prompt =~ "harklight-agent 0.2.19 at #{agent}"
    assert prompt =~ "not yet verified"

    # The version notice can arrive before the first listener starts.
    assert eventually(fn -> listens.() == 2 end)

    :ok = stop_supervised(HarklightWakes)
    start_supervised!({HarklightWakes, db: db})
    assert eventually(fn -> listens.() == 3 end)

    assert File.read!(agent <> ".calls") ==
             "--version\n" <>
               String.duplicate(
                 "listen --follow --all-sessions --after 8 --on-expired exit --owner sender\n",
                 2
               )

    assert length(untested.()) == 1
  end

  defp os_process_alive?(os_pid) do
    {_, status} = System.cmd("/bin/kill", ["-0", os_pid], stderr_to_stdout: true)
    status == 0
  end

  test "an overloaded owner backs off listener failure writes instead of retrying every 250 ms",
       %{db: db, call: call} do
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    proxy = start_supervised!({OverloadedWritesDB, {db, self()}})
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      :ok = GenServer.call(proxy, {:refusing, true})
      :ok = GenServer.call(manager, {:finished, handle, "listener_stopped"})
      send(test_pid, :listener_failed)
    end

    # The suite gathers recoveries with no delay. Here a refused announcement
    # would then retry at once and fill the window with refusals that are not
    # listener failure writes.
    log =
      capture_log(fn ->
        start_supervised!(
          {HarklightWakes,
           db: proxy,
           listener: listener,
           retry_jitter: false,
           retry_delays: [60_000],
           overload_backoff_max_ms: 1_000,
           recovery_gather_ms: 60_000}
        )

        assert_receive :listener_failed, @manager_event_bound_ms
        Process.sleep(2_000)
        :ok = GenServer.call(proxy, {:refusing, false})

        # The pending failure is still written once the owner answers again.
        assert eventually(fn ->
                 DB.query(
                   db,
                   "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1",
                   [
                     @handle
                   ]
                 ) == {:ok, [["unavailable", "listener_stopped"]]}
               end)
      end)

    refusals = collect_write_refusals([])

    # 500 ms, then 1 s, then the 1 s ceiling: four refusals in two seconds, not
    # one every 250 ms.
    assert length(refusals) in 3..5
    gaps = refusals |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)
    assert Enum.all?(gaps, &(&1 >= 400))

    # Each backoff step is reported once; the refusals inside it are not.
    refute log =~ "listener failure projection failed"

    deferrals =
      length(Regex.scan(~r/listener failure projection deferred: database overloaded/, log))

    assert deferrals == length(refusals)
  end

  defp collect_write_refusals(acc) do
    receive do
      {:write_refused, at} -> collect_write_refusals([at | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a stopped listener leaves the handle durable and notifies its owner", %{
    db: db,
    call: call,
    session: session
  } do
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      :ok = GenServer.call(manager, {:finished, handle, "listener_stopped"})
      send(test_pid, :listener_failed)
    end

    start_supervised!({HarklightWakes, db: db, listener: listener, outage_notice_delay_ms: 0})
    assert_receive :listener_failed, @manager_event_bound_ms
    origin_key = session.session_key

    assert eventually(fn ->
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ]) == {:ok, [["unavailable", "listener_stopped"]]} and
               match?(
                 {:ok, [[@handle, _, _, id]]} when is_binary(id),
                 Tightbeam.HarklightListenerOutage.pending(db)
               )
           end)

    assert {:ok, [[^origin_key, prompt]]} =
             DB.query(
               db,
               "SELECT sessionKey,prompt FROM wakes WHERE prompt LIKE 'Harklight listening%'"
             )

    assert String.contains?(prompt, @handle)
  end

  test "Gateway listener restoration preserves the original session delivery route", %{
    db: db,
    call: call,
    session: session,
    main: main
  } do
    assert %{state: "registered"} = HarklightWakes.register(db, call)

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1",
               [@handle]
             )

    parent = self()

    listener = fn manager, handle, vendor_id ->
      send(parent, {:listener_started, handle, vendor_id})
      :ok = GenServer.call(manager, {:feed_ready, handle})

      :ok =
        GenServer.call(
          manager,
          {:feed_capture, handle, 1,
           [put_in(feed_chat(1, "request", "1"), ["data", "text"], "same-session reply")], :live}
        )

      send(parent, :reply_captured)

      receive do
        :stop -> :ok
      end
    end

    manager =
      start_supervised!(
        {HarklightWakes, db: db, listener: listener, send_runner: lifecycle_runner(db)}
      )

    await_manager_state(manager, &is_nil(&1.restore_task))
    assert :sys.get_state(manager).workers == %{}

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='unavailable',lastError='listener_stopped' WHERE handle=?1",
               [@handle]
             )

    other_call = %{
      call
      | session_key: main.session_key,
        principal: {:session, main.session_key},
        transport_session_key: main.session_key
    }

    assert %{code: "harklight_origin_mismatch", outcome: "refused"} =
             HarklightWakes.restore_listener(db, other_call, @handle)

    assert %{
             command: "listener-restore",
             outcome: "requested",
             listener_state: "restoring",
             handle: @handle,
             session_key: origin_key
           } = HarklightWakes.restore_listener(db, call, @handle)

    assert origin_key == session.session_key
    assert_receive {:listener_started, @handle, _vendor_id}, @manager_event_bound_ms
    assert_receive :reply_captured, @manager_event_bound_ms

    assert {:ok, [[^origin_key, prompt]]} =
             DB.query(
               db,
               """
               SELECT w.sessionKey,w.prompt
               FROM harklight_wake_entries e
               JOIN wakes w ON w.wakeId=e.wakeId
               WHERE e.handle=?1
               """,
               [@handle]
             )

    assert prompt =~ "same-session reply"
  end

  test "Gateway listener restoration follows the conversation's current receiver", %{
    db: db,
    call: call,
    session: session,
    main: main
  } do
    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1",
               [@handle]
             )

    parent = self()

    listener = fn manager, handle, vendor_id ->
      send(parent, {:listener_started, handle, vendor_id})
      :ok = GenServer.call(manager, {:feed_ready, handle})

      receive do
        :stop -> :ok
      end
    end

    manager =
      start_supervised!(
        {HarklightWakes, db: db, listener: listener, send_runner: lifecycle_runner(db)}
      )

    await_manager_state(manager, &is_nil(&1.restore_task))
    assert :sys.get_state(manager).workers == %{}

    # Custody moved the conversation from its origin session to Main.
    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='unavailable',lastError='listener_stopped',currentReceiverSessionKey=?2 WHERE handle=?1",
               [@handle, main.session_key]
             )

    receiver_call = %{
      call
      | session_key: main.session_key,
        principal: {:session, main.session_key},
        transport_session_key: main.session_key
    }

    assert %{code: "harklight_origin_mismatch", outcome: "refused"} =
             HarklightWakes.restore_listener(db, call, @handle)

    refute_receive {:listener_started, @handle, _vendor_id}

    # The origin session then retires; the receiver still owns the conversation.
    assert {:ok, _} =
             DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               session.session_key
             ])

    assert %{outcome: "refused"} = HarklightWakes.restore_listener(db, call, @handle)

    assert %{
             command: "listener-restore",
             outcome: "requested",
             listener_state: "restoring",
             handle: @handle,
             session_key: receiver_key
           } = HarklightWakes.restore_listener(db, receiver_call, @handle)

    assert receiver_key == main.session_key
    assert_receive {:listener_started, @handle, _vendor_id}, @manager_event_bound_ms
  end

  for saved_error <- ["listener_stopped", "attachment_refused"] do
    @saved_error saved_error
    test "restart restores an existing #{@saved_error} handle without changing captured state", %{
      db: db,
      session: session
    } do
      lines =
        for {cursor, delivered, acted} <- [{1, false, false}, {2, true, false}, {3, true, true}] do
          feed_chat(cursor, "request", Integer.to_string(cursor))
          |> put_in(["data", "delivery"], %{"delivered" => delivered, "acted" => acted})
        end

      assert :ok = HarklightWakes.capture_feed(db, @handle, 3, lines, :baseline)
      {:ok, before_entries} = DB.query(db, "SELECT * FROM harklight_wake_entries")
      {:ok, before_requests} = DB.query(db, "SELECT * FROM harklight_wake_requests")
      {:ok, before_wakes} = DB.query(db, "SELECT * FROM wakes WHERE wakeId LIKE 'w_harklight_%'")
      {:ok, before_results} = DB.query(db, "SELECT * FROM harklight_command_results")
      {:ok, before_sends} = DB.query(db, "SELECT * FROM harklight_send_operations")

      {:ok, _} =
        DB.query(db, "UPDATE harklight_wake_handles SET state='unavailable',lastError=?1", [
          @saved_error
        ])

      parent = self()

      listener = fn manager, handle, vendor ->
        :ok = GenServer.call(manager, {:feed_ready, handle})
        :ok = GenServer.call(manager, {:feed_capture, handle, 3, lines, :baseline})
        send(parent, {:restored, self(), handle, vendor})

        receive do
          :never -> :ok
        end
      end

      start_supervised!({HarklightWakes, db: db, listener: listener})
      assert_receive {:restored, worker, @handle, nil}, @manager_event_bound_ms
      ref = Process.monitor(worker)
      :ok = stop_supervised(HarklightWakes)
      assert_receive {:DOWN, ^ref, :process, ^worker, :shutdown}, @manager_event_bound_ms
      start_supervised!({HarklightWakes, db: db, listener: listener})
      assert_receive {:restored, next, @handle, nil}, @manager_event_bound_ms
      refute next == worker
      assert {:ok, ^before_entries} = DB.query(db, "SELECT * FROM harklight_wake_entries")
      assert {:ok, ^before_requests} = DB.query(db, "SELECT * FROM harklight_wake_requests")

      assert {:ok, ^before_wakes} =
               DB.query(db, "SELECT * FROM wakes WHERE wakeId LIKE 'w_harklight_%'")

      assert {:ok, ^before_results} = DB.query(db, "SELECT * FROM harklight_command_results")
      assert {:ok, ^before_sends} = DB.query(db, "SELECT * FROM harklight_send_operations")
      origin = session.session_key

      assert {:ok, [[^origin, "active", nil, 3]]} =
               DB.query(
                 db,
                 "SELECT sessionKey,state,lastError,lastCursor FROM harklight_wake_handles"
               )

      assert {:ok, [[3]]} =
               DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId LIKE 'w_harklight_%'")
    end
  end

  test "failed restoration refreshes the actual reason and notifies the origin once", %{
    db: db,
    session: session
  } do
    {:ok, _} =
      DB.query(
        db,
        "UPDATE harklight_wake_handles SET state='unavailable',lastError='listener_stopped'"
      )

    parent = self()

    listener = fn manager, handle, _ ->
      :ok =
        GenServer.call(
          manager,
          {:finished, handle,
           {:harklight_failure, {"listener_stopped", "identity_revoked"}, "listen",
            ["The filtered feed refused access."]}}
        )

      send(parent, :refused)
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive :refused, @manager_event_bound_ms
    :ok = stop_supervised(HarklightWakes)
    start_supervised!({HarklightWakes, db: db, listener: listener})
    refute_receive :refused, 100

    assert {:ok, [["unavailable", reason]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")

    assert reason =~ "identity_revoked"
    assert reason =~ "filtered feed refused access"
    origin = session.session_key

    assert {:ok, [[^origin, prompt]]} =
             DB.query(
               db,
               "SELECT sessionKey,prompt FROM wakes WHERE wakeId LIKE 'w_harklight_notice_%'"
             )

    assert prompt =~ "filtered feed refused access"
    assert prompt =~ "Replies on this thread will not reach"
  end

  test "startup restores each filtered feed with its own checkpoint", %{db: db, session: session} do
    resumed = Tightbeam.Id.uuid4()
    seed_completion_handle(db, session.session_key, resumed, "pending-sibling")

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='unavailable',lastError='listener_stopped'"
             )

    assert {:ok, _} =
             DB.query(db, "INSERT INTO harklight_feed_checkpoints(handle,rev) VALUES(?1,25)", [
               resumed
             ])

    log = Path.join(System.tmp_dir!(), "harklight-restore-#{Tightbeam.Id.uuid4()}")
    on_exit(fn -> Enum.each([log, log <> ".failed"], &File.rm/1) end)

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> '#{log}'
    case "$*" in
      'listen --follow --session #{@handle} --snapshot')
        printf '%s\n' '{"kind":"baseline","rev":8,"reason":"first_contact"}'
        printf '%s\n' '{"kind":"baseline_complete","rev":8}' '{"kind":"caught_up","rev":8}'
        ;;
      'listen --follow --session #{resumed} --after 25')
        if [ ! -e '#{log}.failed' ]; then
          touch '#{log}.failed'
          printf '%s\n' 'server request via configured address localhost failed: connection lost' >&2
          exit 1
        fi
        printf '%s\n' '{"kind":"caught_up","rev":26}'
        ;;
      *) exit 2 ;;
    esac
    exec sleep 30
    """)

    start_supervised!({HarklightWakes, db: db, retry_delays: [100]})

    assert eventually(fn ->
             DB.query(
               db,
               "SELECT count(*) FROM harklight_wake_handles WHERE state='active' AND lastError IS NULL"
             ) == {:ok, [[2]]} and
               DB.query(db, "SELECT rev FROM harklight_feed_checkpoints ORDER BY rev") ==
                 {:ok, [[8], [26]]}
           end)

    assert Enum.sort(File.read!(log) |> String.split("\n", trim: true)) ==
             Enum.sort([
               "listen --follow --session #{@handle} --snapshot",
               "listen --follow --session #{resumed} --after 25",
               "listen --follow --session #{resumed} --after 25"
             ])
  end

  test "startup records an ineligible origin without launching a listener", %{
    db: db,
    session: session
  } do
    set_origin_state!(db, session.session_key, "retired")
    parent = self()
    listener = fn _, _, _ -> send(parent, :unexpected_listener) end
    start_supervised!({HarklightWakes, db: db, listener: listener})
    :sys.get_state(HarklightWakes)

    assert eventually(fn ->
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles") ==
               {:ok, [["unavailable", "origin_unavailable"]]}
           end)

    refute_receive :unexpected_listener
  end

  test "feed manager shutdown releases its own idle subprocess before restoring", %{db: db} do
    root = Path.join(System.tmp_dir!(), "harklight-child-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    script = Path.join(root, "harklight-agent")

    File.write!(script, """
    #!/bin/sh
    if [ "$1" = --version ]; then echo 'harklight-agent 0.2.3'; exit 0; fi
    case "$*" in *--pending*) echo "error: unexpected argument '--pending' found" >&2; exit 2;; esac
    printf '%s\n' "$*" >> "$0.calls"
    printf '%s\n' "$$" > "$0.pid"
    exec sleep 300
    """)

    File.chmod!(script, 0o700)
    old_path = System.fetch_env!("PATH")
    System.put_env("PATH", root <> ":" <> old_path)

    on_exit(fn ->
      System.put_env("PATH", old_path)
      File.rm_rf!(root)
    end)

    start_supervised!({HarklightWakes, db: db})
    listen_call = "listen --follow --session #{@handle} --snapshot"

    assert eventually(fn ->
             File.exists?(script <> ".pid") and File.read!(script <> ".pid") != "" and
               File.exists?(script <> ".calls") and File.read!(script <> ".calls") =~ listen_call
           end)

    port = await_open_port()
    {:os_pid, pid} = Port.info(port, :os_pid)

    child_pid = File.read!(script <> ".pid") |> String.trim()

    calls = File.read!(script <> ".calls")
    assert calls =~ listen_call

    assert {_, 0} =
             System.cmd("/bin/kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true)

    assert {_, 0} = System.cmd("/bin/kill", ["-0", child_pid], stderr_to_stdout: true)

    :ok = stop_supervised(HarklightWakes)

    # Port.close requests cleanup; the wrapper kills and reaps its child
    # asynchronously. Observe both exits before restoring the controller.
    assert eventually(fn ->
             Enum.all?([Integer.to_string(pid), child_pid], fn os_pid ->
               {_, status} = System.cmd("/bin/kill", ["-0", os_pid], stderr_to_stdout: true)
               status != 0
             end)
           end)

    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn ->
             File.read!(script <> ".calls")
             |> String.split("\n", trim: true)
             |> Enum.count(&(&1 == listen_call)) == 2
           end)

    new_port = await_open_port()
    refute new_port == port
  end

  for {kind, exit_code, diagnostic, reason} <- [
        {:internal_error, 1,
         ~s|listen: live updates paused: internal_error (Request-Id Some("rotation-request"))|,
         "rotation-request"},
        {:refusal, 2, ~s|server returned HTTP 403: Some("forbidden") (request ID None)|,
         "feed_refused"},
        {:unfinished_baseline, 0, ~s|{"kind":"baseline","rev":9}|, "listener_terminated"}
      ] do
    @drain_exit exit_code
    @drain_diagnostic diagnostic
    @drain_reason reason

    test "listener rotation accounts for an overlapping #{kind} and resumes", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> "$0.calls"
      printf '%s\n' '{"kind":"caught_up","rev":8}'
      if [ -e "$0.resume" ]; then exec sleep 30; fi
      while [ ! -e "$0.fail" ]; do sleep 0.02; done
      printf '%s\n' '#{@drain_diagnostic}' >&2
      if [ '#{@drain_exit}' = '0' ]; then exec sleep 30; fi
      exit #{@drain_exit}
      """)

      agent = System.find_executable("harklight-agent")

      manager =
        start_supervised!({HarklightWakes, db: db, retry_delays: [400], retry_jitter: false})

      port = await_listener_port()
      assert eventually(fn -> MapSet.size(:sys.get_state(manager).starts_in_flight) == 0 end)
      worker = :sys.get_state(manager).workers[@handle]
      token = :sys.get_state(manager).launch_owners[@handle]
      send(manager, {:feed_result, worker, "stale-launch", :clean})
      :sys.get_state(manager)
      assert {:ok, [[@handle]]} = DB.query(db, "SELECT handle FROM harklight_feed_launches")
      true = :erlang.suspend_process(worker)

      try do
        HarklightWakes.activate(@handle, true)

        assert eventually(fn ->
                 {:messages, messages} = Process.info(worker, :messages)
                 Enum.any?(messages, &match?({:close_feed, ^manager, _, _}, &1))
               end)

        File.touch!(agent <> ".fail")

        assert eventually(fn ->
                 {:messages, messages} = Process.info(worker, :messages)

                 if @drain_exit == 0 do
                   Enum.any?(messages, fn
                     {^port, {:data, bytes}} -> bytes =~ ~s("kind":"baseline")
                     _ -> false
                   end)
                 else
                   Enum.any?(messages, &match?({^port, {:exit_status, @drain_exit}}, &1))
                 end
               end)
      after
        File.touch!(agent <> ".resume")
        :erlang.resume_process(worker)
      end

      assert_resumed_once(db, agent, token, @drain_reason)
    end
  end

  for {outcome, diagnostic, reason} <- [
        {:not_found,
         ~s|server returned HTTP 404: Some("not_found") (request ID Some("masked-request"))|,
         "not_found"},
        {:closed, "agent feed closed: account_paused", "account_paused"},
        {:ambiguous, "unclassified final diagnostic", "listener_terminated"}
      ] do
    @masked_diagnostic diagnostic
    @masked_reason reason

    test "rotation retains #{outcome} evidence read before the wrapper stops the child and resumes",
         %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
      {agent, token} = rotate_after_diagnostic!(db, @masked_diagnostic, [400])
      assert_resumed_once(db, agent, token, @masked_reason)
    end
  end

  test "rotation retains a revoked identity read before the wrapper stops the child", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    {agent, _} = rotate_after_diagnostic!(db, "agent feed closed: revoked", [1])

    assert eventually(fn ->
             DB.query(db, "SELECT handle FROM harklight_feed_stops") == {:ok, [[@handle]]}
           end)

    assert {:ok, []} = DB.query(db, "SELECT owner FROM harklight_feed_launches")
    assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    expected = "listen --follow --session #{@handle} --after 8"
    HarklightWakes.activate(@handle, true)

    refute eventually(
             fn ->
               String.split(File.read!(agent <> ".calls"), "\n", trim: true) != [expected]
             end,
             35
           )

    assert %{counts: %{listening: 1}} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
    assert String.split(File.read!(agent <> ".calls"), "\n", trim: true) == [expected, expected]
  end

  defp rotate_after_diagnostic!(db, diagnostic, retry_delays) do
    fake_harklight_agent!("""
    printf '%s\n' "$*" >> "$0.calls"
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    if [ -e "$0.resume" ]; then exec sleep 30; fi
    while [ ! -e "$0.fail" ]; do sleep 0.02; done
    printf '%s\n' '#{diagnostic}' >&2
    exec sleep 30
    """)

    agent = System.find_executable("harklight-agent")

    manager =
      start_supervised!({HarklightWakes, db: db, retry_delays: retry_delays, retry_jitter: false})

    port = await_listener_port()
    assert eventually(fn -> MapSet.size(:sys.get_state(manager).starts_in_flight) == 0 end)
    state = :sys.get_state(manager)
    worker = state.workers[@handle]
    token = state.launch_owners[@handle]
    1 = :erlang.trace(worker, true, [:receive])

    File.touch!(agent <> ".fail")
    assert_receive {:trace, ^worker, :receive, {^port, {:data, read}}}, @manager_event_bound_ms
    assert read =~ diagnostic
    File.touch!(agent <> ".resume")

    HarklightWakes.activate(@handle, true)

    assert_receive {:trace, ^worker, :receive, {^port, {:exit_status, 0}}},
                   @manager_event_bound_ms

    {agent, token}
  end

  # The interrupted feed's failure is recorded, then the same checkpoint is
  # followed again by exactly one new child under a new launch owner.
  defp assert_resumed_once(db, agent, token, reason) do
    expected = "listen --follow --session #{@handle} --after 8"
    calls = fn -> String.split(File.read!(agent <> ".calls"), "\n", trim: true) end

    if reason != "listener_terminated" do
      assert eventually(fn ->
               case DB.query(db, "SELECT diagnostic FROM harklight_listener_outages") do
                 {:ok, [[diagnostic]]} when is_binary(diagnostic) -> diagnostic =~ reason
                 _ -> false
               end
             end)
    end

    assert eventually(fn ->
             calls.() == [expected, expected] and
               MapSet.size(:sys.get_state(HarklightWakes).starts_in_flight) == 0
           end)

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")

    assert {:ok, [[owner]]} = DB.query(db, "SELECT owner FROM harklight_feed_launches")
    refute owner == token
    assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_pauses")
    refute eventually(fn -> length(calls.()) > 2 end, 35)
  end

  # A feed's first child may only be asked its version. The one that listens is
  # the one that has caught up.
  defp await_listener_port, do: await_port(&(not MapSet.member?(&1.starts_in_flight, @handle)))

  # For a child that never catches up.
  defp await_open_port, do: await_port(fn _ -> true end)

  defp await_port(ready?, attempts \\ 1_000)
  defp await_port(_ready?, 0), do: flunk("listener port did not start")

  defp await_port(ready?, attempts) do
    state = :sys.get_state(HarklightWakes)
    port = state.ports[@handle]

    if is_port(port) and Port.info(port) != nil and ready?.(state) do
      port
    else
      Process.sleep(10)
      await_port(ready?, attempts - 1)
    end
  end

  if System.get_env("HARKLIGHT_ACCEPTANCE_BINARY") do
    test "published Agent reports missing configuration as a feed failure", %{db: db} do
      # The isolated gate supplies the hash-verified published binary. Ordinary
      # runs use the existing source-level controller tests.
      binary = System.fetch_env!("HARKLIGHT_ACCEPTANCE_BINARY")

      root =
        Path.join(System.tmp_dir!(), "harklight-restart-#{System.unique_integer([:positive])}")

      File.mkdir_p!(root)
      script = Path.join(root, "harklight-agent")

      File.write!(
        script,
        "#!/bin/sh\nexec '" <>
          binary <>
          "' --identity-dir '" <> root <> "/missing' --state-dir '" <> root <> "/state' \"$@\"\n"
      )

      File.chmod!(script, 0o700)
      old_path = System.fetch_env!("PATH")
      System.put_env("PATH", root <> ":" <> old_path)

      on_exit(fn ->
        System.put_env("PATH", old_path)
        File.rm_rf!(root)
      end)

      start_supervised!({HarklightWakes, db: db})
      await_handle_error(db, "exit status: 1")

      assert {:ok, [["unavailable", error]]} =
               DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")

      assert error =~ "listener_stopped"
      assert error =~ "exit status: 1"
    end
  end

  # A conversation with a message from before 0.2.
  defp migrated_from_01!(db) do
    {:ok, _} =
      DB.query(
        db,
        "UPDATE harklight_send_operations SET payload=json_remove(payload,'$.request.protocol')"
      )
  end

  # Its feed has been opened and has a checkpoint.
  defp opened_under_02!(db) do
    :ok =
      DB.execute(
        db,
        "INSERT INTO harklight_feed_checkpoints(handle,rev) SELECT handle,0 FROM harklight_wake_handles"
      )
  end

  defp await_notice!(db) do
    assert eventually(fn ->
             match?(
               {:ok, [_]},
               DB.query(db, "SELECT wakeId FROM wakes WHERE wakeId=?1", [
                 "w_harklight_notice_recovery_" <> @handle
               ])
             )
           end)
  end

  # Makes the fixture conversation one that was created wholly under 0.2.
  defp created_under_02!(db) do
    {:ok, _} =
      DB.query(
        db,
        "UPDATE harklight_send_operations SET payload=json_set(payload,'$.request',json_object('protocol',2))"
      )
  end

  # Every outcome the Agent can end a feed with, and every stored status, other
  # than a revoked identity. Text is what Agent 0.2.2 prints for it.
  for {name, status, output} <-
        [
          invalid_field:
            {2, ~s|server returned HTTP 400: Some("invalid_field") (request ID None)|},
          unsupported: {5, ~s|server returned HTTP 400: Some("unsupported") (request ID None)|},
          unauthorized: {2, ~s|server returned HTTP 401: Some("unauthorized") (request ID None)|},
          forbidden: {2, ~s|server returned HTTP 403: Some("forbidden") (request ID None)|},
          account_paused:
            {2, ~s|server returned HTTP 403: Some("account_paused") (request ID None)|},
          not_found: {2, ~s|server returned HTTP 404: Some("not_found") (request ID None)|},
          bad_gateway: {1, ~s|server returned HTTP 502: None (request ID None)|},
          wrong_port:
            {1,
             "HTTP 400 response was outside the Harklight API. Check the configured address or device port."},
          closed_account_paused: {2, "agent feed closed: account_paused"},
          closed_unknown: {2, "agent feed closed: future_reason"},
          internal_error:
            {1,
             ~s|listen: live updates paused: server returned HTTP 500: Some("internal_error") (request ID None)|},
          internal_closing: {1, "listen: live updates paused: internal_error (Request-Id None)"},
          invalid_change: {1, "invalid agent change or cursor"},
          invalid_snapshot: {1, "invalid agent snapshot"},
          unexpected_response: {1, "server sent an unexpected response (request ID None)"},
          transport:
            {1, "server request via configured address localhost failed: connection lost"},
          missing_identity: {1, "could not read enrolled identity: No such file or directory"},
          ca_mismatch: {1, "server configuration does not match the enrolled CA"},
          older_command_line: {2, "error: unexpected argument '--snapshot' found"},
          signal: {137, "killed"},
          clean_exit: {0, "ended"},
          unexpected_record: {0, ~s|{"kind":"mystery"}|},
          invalid_line: {0, ~s|{"kind":|}
        ]
        |> Enum.map(fn {name, {status, output}} -> {name, status, output} end) do
    @class_status status
    @class_output output

    test "listener class #{name} recovers by itself from the checkpoint", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
      chat = JSON.encode!(feed_chat(9, "request", "after-recovery"))

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> "$0.calls"
      if [ ! -e "$0.resume" ]; then
        printf '%s\n' '#{@class_output}'
        exit #{@class_status}
      fi
      printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":9}'
      exec sleep 30
      """)

      agent = System.find_executable("harklight-agent")
      calls = fn -> String.split(File.read!(agent <> ".calls"), "\n", trim: true) end
      opts = [db: db, retry_delays: [20], feed_start_spacing_ms: 1]
      start_supervised!({HarklightWakes, opts})
      assert eventually(fn -> File.exists?(agent <> ".calls") and length(calls.()) > 1 end)
      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_pauses")
      assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

      # A gateway restart in the middle of the outage changes nothing.
      :ok = stop_supervised(HarklightWakes)
      File.touch!(agent <> ".resume")
      start_supervised!({HarklightWakes, opts})

      assert eventually(fn ->
               DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[9]]}
             end)

      assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
      assert Enum.uniq(calls.()) == ["listen --follow --session #{@handle} --after 8"]
    end
  end

  for status <- [
        "cli_missing",
        "event_identity_invalid",
        "event_identity_mismatch",
        "event_order_invalid",
        "capture_unavailable",
        "harklight_send_pending",
        "harklight_message_lookup_failed",
        {:harklight_failure, {"listener_stopped", "feed_gap"}, "listen", ["gap"]},
        {:harklight_failure, {"listener_stopped", "feed_conflict"}, "listen", ["conflict"]},
        {:harklight_failure, {"listener_stopped", "invalid_notice"}, "listen", ["notice"]},
        {:harklight_failure, {"listener_stopped", "operation_conflict"}, "listen", ["conflict"]},
        {:harklight_failure, {"listener_stopped", "missing_journal"}, "listen", ["journal"]},
        {:harklight_failure, {"listener_stopped", "configuration_error"}, "listen", ["setup"]},
        {:harklight_failure, {"live_updates_paused", "feed_custody_uncertain"}, "listen", "held"}
      ] do
    @stored_status status

    test "stored listener status #{inspect(status)} is retried", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
      parent = self()

      listener = fn manager, handle, _ ->
        GenServer.call(manager, {:finished, handle, @stored_status})
        send(parent, :tried)
      end

      start_supervised!(
        {HarklightWakes, db: db, listener: listener, retry_delays: [5], feed_start_spacing_ms: 1}
      )

      assert_receive :tried, @manager_event_bound_ms
      assert_receive :tried, @manager_event_bound_ms
      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
    end
  end

  test "a missing Agent CLI recovers once it is installed", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    old_path = System.fetch_env!("PATH")
    on_exit(fn -> System.put_env("PATH", old_path) end)
    empty = Path.join(System.tmp_dir!(), "no-agent-#{System.unique_integer([:positive])}")
    File.mkdir_p!(empty)
    on_exit(fn -> File.rm_rf(empty) end)
    System.put_env("PATH", empty)

    start_supervised!({HarklightWakes, db: db, retry_delays: [10], feed_start_spacing_ms: 1})

    assert eventually(fn -> handle_failed_with?(db, "cli_missing") end)
    System.put_env("PATH", old_path)

    fake_harklight_agent!("""
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    exec sleep 30
    """)

    assert eventually(fn ->
             DB.query(db, "SELECT state FROM harklight_wake_handles") == {:ok, [["active"]]}
           end)
  end

  for {name, table, last_error} <-
        [
          feed_refused:
            {"harklight_feed_stops",
             ~s|listener_stopped: reason_code=feed_refused \| LISTEN attempt; exit status: 2; sanitized output: server returned HTTP 400: None (request ID None)|},
          unsupported:
            {"harklight_feed_stops", "listener_stopped: reason_code=unsupported_version"},
          invalid_response:
            {"harklight_feed_stops", "listener_stopped: reason_code=invalid_response"},
          cli_missing: {"harklight_feed_stops", "cli_missing"},
          invalid_listener_line: {"harklight_feed_stops", "invalid_listener_line"},
          no_reason: {"harklight_feed_stops", nil},
          internal_error:
            {"harklight_feed_pauses", "Live updates paused: Harklight internal_error."},
          custody:
            {"harklight_feed_pauses", "Live updates paused: reason_code=feed_custody_uncertain"}
        ]
        |> Enum.map(fn {name, {table, error}} -> {name, table, error} end) do
    @recorded_table table
    @recorded_error last_error

    test "a recorded #{name} recovers at start without a manual retry", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
      record_stop!(db, @recorded_table, @recorded_error)

      # A custody pause leaves its launch row behind.
      if @recorded_table == "harklight_feed_pauses" do
        {:ok, _} =
          DB.query(
            db,
            "INSERT INTO harklight_feed_launches(handle,owner) VALUES(?1,'previous gateway')",
            [@handle]
          )
      end

      chat = JSON.encode!(feed_chat(9, "request", "while-stopped"))

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> "$0.calls"
      printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":9}'
      exec sleep 30
      """)

      agent = System.find_executable("harklight-agent")
      start_supervised!({HarklightWakes, db: db})

      assert eventually(fn ->
               DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[9]]}
             end)

      assert eventually(fn ->
               DB.query(db, "SELECT state,lastError FROM harklight_wake_handles") ==
                 {:ok, [["active", nil]]}
             end)

      assert {:ok, []} = DB.query(db, "SELECT handle FROM #{@recorded_table}")
      assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")

      assert File.read!(agent <> ".calls") ==
               "listen --follow --session #{@handle} --after 8\n"
    end
  end

  test "a recorded stop in a conversation created wholly under 0.2 recovers before its first open",
       %{db: db} do
    created_under_02!(db)
    record_stop!(db, "harklight_feed_stops", "listener_stopped: reason_code=feed_refused")

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> "$0.calls"
    printf '%s\n' '{"kind":"baseline","rev":3}' '{"kind":"baseline_complete","rev":3}'
    printf '%s\n' '{"kind":"caught_up","rev":3}'
    exec sleep 30
    """)

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[3]]}
           end)

    assert File.read!(agent <> ".calls") == "listen --follow --session #{@handle} --snapshot\n"
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
  end

  for {name, table, mixed} <- [
        {:unrecorded, nil, false},
        {:stop, "harklight_feed_stops", false},
        {:pause, "harklight_feed_pauses", false},
        {:mixed_history_stop, "harklight_feed_stops", true}
      ] do
    @held_table table
    @mixed mixed

    test "a never-opened conversation with earlier messages stays held at start: #{name}", %{
      db: db,
      call: call
    } do
      unless @mixed, do: migrated_from_01!(db)

      if @held_table,
        do: record_stop!(db, @held_table, "listener_stopped: reason_code=feed_refused")

      if @mixed do
        created_under_02!(db)

        {:ok, _} =
          DB.query(
            db,
            "INSERT INTO harklight_wake_requests(senderId,messageId,handle) VALUES('sender','older',?1)",
            [@handle]
          )
      end

      fake_harklight_agent!(
        """
        printf '%s\n' "$*" >> "$0.calls"
        case "$*" in
          *--prepare)
            printf '%s\n' '{"answers":"all","kind":"baseline_prepared","rev":3,"session":"#{@handle}","token":"T"}'
            exit 0 ;;
          *--resume*)
            printf '%s\n' '{"kind":"baseline","rev":3}' '{"kind":"baseline_complete","rev":3}'
            exit 0 ;;
          *--snapshot)
            printf '%s\n' '{"kind":"baseline","rev":3}' '{"kind":"baseline_complete","rev":3}' ;;
        esac
        printf '%s\n' '{"kind":"caught_up","rev":3}'
        exec sleep 30
        """,
        "0.2.5"
      )

      agent = System.find_executable("harklight-agent")
      manager = start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})
      HarklightWakes.origin_ready(call.session_key)
      HarklightWakes.activate(@handle, true)
      :sys.get_state(manager)
      refute eventually(fn -> File.exists?(agent <> ".calls") end, 35)

      assert %{code: "harklight_first_open_pending", reason: reason} =
               HarklightWakes.restore_listener(db, call, @handle)

      {:ok, operations} = DB.query(db, "SELECT opId FROM harklight_send_operations ORDER BY opId")

      # A new send is refused before the Agent or Tightbeam saves anything.
      params = %{
        harklight_session: @handle,
        message_type: "request",
        reply: true,
        sender_id: "sender",
        title: "Into a held conversation"
      }

      assert %{code: "harklight_first_open_pending", outcome: "refused", reason: ^reason} =
               HarklightSend.send_request(db, %{call | params: params},
                 runner: fn args -> flunk("Agent called: #{inspect(args)}") end
               )

      assert {:ok, ^operations} =
               DB.query(db, "SELECT opId FROM harklight_send_operations ORDER BY opId")

      if @held_table,
        do: assert({:ok, [[@handle]]} = DB.query(db, "SELECT handle FROM #{@held_table}"))

      assert {:ok, []} = Tightbeam.HarklightListenerOutage.pending(db)
      assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM wakes")

      # A finished one refuses the send too, without offering a retry.
      assert reason =~ "harklight-retry"
      :ok = DB.execute(db, "UPDATE harklight_wake_handles SET state='complete'")

      assert %{code: "harklight_first_open_pending", reason: finished} =
               HarklightSend.send_request(db, %{call | params: params},
                 runner: fn args -> flunk("Agent called: #{inspect(args)}") end
               )

      refute finished =~ "harklight-retry"
      assert finished =~ "start a new conversation"
      :ok = DB.execute(db, "UPDATE harklight_wake_handles SET state='active'")

      # Retrying everything is not a choice to open this one.
      assert %{results: []} = HarklightWakes.retry_command(db, %{params: %{all: true}})
      refute File.exists?(agent <> ".calls")

      assert %{counts: %{listening: 1}} =
               HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

      if @held_table,
        do: assert({:ok, []} = DB.query(db, "SELECT handle FROM #{@held_table}"))

      assert :ok = HarklightWakes.first_open_pending(db, @handle)

      assert File.read!(agent <> ".calls") ==
               "read --session #{@handle} --pending --prepare\n" <>
                 "read --session #{@handle} --pending --resume T\n" <>
                 "listen --follow --session #{@handle} --after 3 --on-expired exit\n"
    end
  end

  for earlier_messages <- [true, false] do
    test "a first opening cut off by a gateway crash, earlier messages #{earlier_messages}", %{
      db: db
    } do
      held? = unquote(earlier_messages)
      if held?, do: migrated_from_01!(db)

      {:ok, _} =
        DB.query(
          db,
          "INSERT INTO harklight_feed_launches(handle,owner) VALUES(?1,'previous gateway')",
          [@handle]
        )

      fake_harklight_agent!(
        """
        printf '%s\n' "$*" >> "$0.calls"
        case "$*" in
          *--prepare)
            printf '%s\n' '{"answers":"all","kind":"baseline_prepared","rev":3,"session":"#{@handle}","token":"T"}'
            exit 0 ;;
          *--resume*)
            printf '%s\n' '{"kind":"baseline","rev":3}' '{"kind":"baseline_complete","rev":3}'
            exit 0 ;;
          *--snapshot)
            printf '%s\n' '{"kind":"baseline","rev":3}' '{"kind":"baseline_complete","rev":3}' ;;
        esac
        printf '%s\n' '{"kind":"caught_up","rev":3}'
        exec sleep 30
        """,
        "0.2.5"
      )

      agent = System.find_executable("harklight-agent")
      start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})
      opened? = eventually(fn -> File.exists?(agent <> ".calls") end, 100)
      assert opened? == not held?

      if held? do
        assert {:ok, [["previous gateway"]]} =
                 DB.query(db, "SELECT owner FROM harklight_feed_launches")

        assert %{counts: %{listening: 1}} =
                 HarklightWakes.retry_command(db, %{params: %{handle: @handle}})
      end

      assert eventually(fn ->
               DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[3]]}
             end)
    end
  end

  test "a held conversation's old outage is not announced as recovering", %{db: db} do
    for held? <- [false, true] do
      if held?, do: migrated_from_01!(db)

      {:ok, _} =
        DB.transaction(
          db,
          &Tightbeam.HarklightListenerOutage.start_in_txn(
            &1,
            @handle,
            {"listener_stopped", nil, nil},
            1
          )
        )

      listener = fn _, _, _ -> receive(do: (:hold -> :ok)) end
      opts = [db: db, listener: listener, outage_notice_delay_ms: 0, feed_start_spacing_ms: 1]
      start_supervised!({HarklightWakes, opts})

      if held? do
        refute eventually(
                 fn -> DB.query(db, "SELECT count(*) FROM wakes") != {:ok, [[0]]} end,
                 35
               )
      else
        await_notice!(db)
        :ok = stop_supervised(HarklightWakes)
        :ok = DB.execute(db, "DELETE FROM harklight_listener_outages")
        :ok = DB.execute(db, "DELETE FROM wakes")
      end
    end
  end

  test "a closed conversation stays closed whatever was recorded on it", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    record_stop!(db, "harklight_feed_stops", "listener_stopped: reason_code=feed_refused")
    :ok = DB.execute(db, "UPDATE harklight_wake_handles SET state='complete'")
    fake_harklight_agent!(~s(printf '%s\n' "$*" >> "$0.calls"\nexit 1))
    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})
    HarklightWakes.activate(@handle)
    refute eventually(fn -> File.exists?(agent <> ".calls") end, 35)
  end

  for source <- [:live, :recorded] do
    test "a revoked identity stays stopped through restart (#{source})", %{
      db: db,
      session: session,
      call: call
    } do
      second = "7d737f62-bbd7-4c51-978d-f6ff5b4d8147"
      seed_completion_handle(db, session.session_key, second, "other")

      for handle <- [@handle, second],
          do: :ok = HarklightWakes.capture_feed(db, handle, 8, [], :live)

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> "$0.calls"
      printf '%s\n' 'agent feed closed: revoked' >&2
      exit 2
      """)

      agent = System.find_executable("harklight-agent")
      opts = [db: db, retry_delays: [5], feed_start_spacing_ms: 1]

      if unquote(source) == :live do
        start_supervised!({HarklightWakes, opts})

        assert eventually(fn ->
                 DB.query(db, "SELECT count(*) FROM harklight_feed_stops") == {:ok, [[2]]}
               end)

        assert {:ok, [[2]]} =
                 DB.query(
                   db,
                   "SELECT count(*) FROM wakes WHERE wakeId LIKE 'w_harklight_notice_recovery_%'"
                 )

        :ok = stop_supervised(HarklightWakes)
      else
        File.write!(agent <> ".calls", "seeded\nseeded\n")

        record_stop!(
          db,
          "harklight_feed_stops",
          "listener_stopped: reason_code=feed_refused | LISTEN attempt; exit status: 2; sanitized output: agent feed closed: revoked"
        )
      end

      calls = fn -> String.split(File.read!(agent <> ".calls"), "\n", trim: true) end
      assert length(calls.()) == 2
      restarted = start_supervised!({HarklightWakes, opts})
      HarklightWakes.origin_ready(session.session_key)
      :sys.get_state(restarted)
      refute eventually(fn -> length(calls.()) > 2 end, 35)
      assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_feed_stops")

      assert %{outcome: "refused", code: "harklight_feed_stopped"} =
               HarklightWakes.restore_listener(db, call, @handle)
    end
  end

  for {name, text} <- [
        unauthorized: ~s|server returned HTTP 401: Some("unauthorized") (request ID None)|,
        forbidden: ~s|server returned HTTP 403: Some("forbidden") (request ID None)|
      ] do
    @refused_text text
    test "a refused identity (#{name}) is asked again only at the slowest pace", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> "$0.calls"
      printf '%s\n' '#{@refused_text}' >&2
      exit 2
      """)

      agent = System.find_executable("harklight-agent")
      calls = fn -> String.split(File.read!(agent <> ".calls"), "\n", trim: true) end

      manager =
        start_supervised!(
          {HarklightWakes,
           db: db, retry_delays: [1, 5_000], retry_jitter: false, feed_start_spacing_ms: 1}
        )

      assert eventually(fn -> Map.has_key?(:sys.get_state(manager).retry_timers, @handle) end)
      refute eventually(fn -> length(calls.()) > 1 end, 30)
      assert eventually(fn -> length(calls.()) > 1 end)
      assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
    end
  end

  # Agent 0.2.3 keeps running while it is cut off, and prints these.
  @agent_023_lines [
    "listen: feed connection ended; reconnecting",
    "listen: server request via configured address localhost failed: error sending request: connection refused; reconnecting",
    ~s|listen: server returned HTTP 500: Some("internal_error") (request ID Some("r1")); reconnecting|,
    ~s|listen: internal_error (Request-Id Some("r2")); reconnecting|,
    "listen: HTTP 400 response was outside the Harklight API. Check the configured address or device port.; reconnecting",
    "listen: server sent an unexpected response (request ID None); reconnecting",
    "listen: invalid agent change or cursor; reconnecting",
    "listen: invalid agent snapshot; reconnecting",
    "listen: agent feed closed: future_reason; reconnecting",
    "listen: live updates resumed"
  ]

  test "Agent 0.2.3 reconnect lines leave a running feed and its later exit alone", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    lines = Enum.map_join(@agent_023_lines, " ", &"'#{&1}'")
    chat = JSON.encode!(feed_chat(9, "request", "after-reconnect"))

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> "$0.calls"
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    printf '%s\n' #{lines} >&2
    sleep 0.1
    printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":9}'
    while [ ! -e "$0.exit" ]; do sleep 0.02; done
    exit 1
    """)

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db, retry_delays: [5_000], retry_jitter: false})

    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[9]]}
           end)

    assert File.read!(agent <> ".calls") == "listen --follow --session #{@handle} --after 8\n"
    assert {:ok, []} = Tightbeam.HarklightListenerOutage.pending(db)
    File.touch!(agent <> ".exit")

    # The later exit is classified by itself, not by the earlier lines.
    assert eventually(fn -> handle_failed_with?(db, "listener_stopped") end)
    assert {:ok, [[error]]} = DB.query(db, "SELECT lastError FROM harklight_wake_handles")
    assert error =~ "no safe output captured"
    refute error =~ "reason_code"
  end

  test "Agent 0.2.3 reconnect lines do not make an orderly stop uncertain", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    lines = Enum.map_join(@agent_023_lines, " ", &"'#{&1}'")

    fake_harklight_agent!("""
    printf '%s\n' #{lines} >&2
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    exec sleep 30
    """)

    manager = start_supervised!({HarklightWakes, db: db})
    await_listener_port()
    assert eventually(fn -> MapSet.size(:sys.get_state(manager).starts_in_flight) == 0 end)
    :ok = stop_supervised(HarklightWakes)
    assert {:ok, []} = DB.query(db, "SELECT owner FROM harklight_feed_launches")
  end

  test "a quiet feed's outages are each reported once and each end without a focus record", %{
    db: db
  } do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    fake_harklight_agent!("""
    if [ -e "$0.down" ]; then exit 1; fi
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    while [ ! -e "$0.down" ]; do sleep 0.02; done
    exit 1
    """)

    agent = System.find_executable("harklight-agent")

    manager =
      start_supervised!(
        {HarklightWakes,
         db: db,
         retry_delays: [40],
         feed_start_spacing_ms: 1,
         outage_notice_delay_ms: 400,
         feed_steady_delay_ms: 150}
      )

    count = fn pattern ->
      {:ok, [[count]]} =
        DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId LIKE ?1", [pattern])

      count
    end

    for round <- 1..2 do
      assert eventually(fn -> :sys.get_state(manager).starts_in_flight == MapSet.new() end)
      File.touch!(agent <> ".down")
      assert eventually(fn -> count.("w_harklight_notice_recovery_%") == round end)
      assert {:ok, [_]} = Tightbeam.HarklightListenerOutage.pending(db)
      File.rm!(agent <> ".down")

      assert eventually(fn -> count.("w_harklight_listening_%") == round end)
      assert {:ok, []} = Tightbeam.HarklightListenerOutage.pending(db)
      await_manager_state(manager, &(not Map.has_key?(&1.recovery_owners, @handle)))
    end

    # A short outage that ends by itself is not reported.
    File.touch!(agent <> ".down")
    assert eventually(fn -> match?({:ok, [_]}, Tightbeam.HarklightListenerOutage.pending(db)) end)
    File.rm!(agent <> ".down")
    assert eventually(fn -> Tightbeam.HarklightListenerOutage.pending(db) == {:ok, []} end)
    assert count.("w_harklight_notice_recovery_%") == 2
  end

  test "outages that fall due together are told together, and later ones on their own", %{
    db: db,
    session: session
  } do
    alias Tightbeam.HarklightListenerOutage, as: Outage

    start =
      &({:ok, _} =
          DB.transaction(db, fn txn -> Outage.start_in_txn(txn, &1, {"down", nil, nil}, &2) end))

    extra = for n <- 1..12, do: "00000000-0000-4000-8000-0000000000#{10 + n}"

    for {handle, n} <- Enum.with_index(extra),
        do: seed_completion_handle(db, session.session_key, handle, "m#{n}")

    [late, separate | together] = extra

    wakes = fn pattern ->
      {:ok, rows} =
        DB.query(db, "SELECT prompt FROM wakes WHERE wakeId LIKE ?1 ORDER BY rowid", [pattern])

      List.flatten(rows)
    end

    {:ok, [_, episode, _, _]} = start.(@handle, 1_000)
    for handle <- together, do: start.(handle, 1_050)
    {:ok, [_, late_episode, _, _]} = start.(late, 1_101)

    assert {:ok, :notified} = Outage.notify(db, @handle, episode, 2_000, 1_000)
    assert [prompt] = wakes.("w_harklight_notice_recovery_%")
    assert prompt =~ "stopped for 11 of your conversations"
    assert prompt =~ @handle
    assert prompt =~ "and 1 more"
    refute prompt =~ late

    # Not yet due within the gathering window, so it has its own.
    assert {:ok, :notified} = Outage.notify(db, late, late_episode, 2_101, 1_000)
    assert length(wakes.("w_harklight_notice_recovery_%")) == 2

    # One that stays out hides neither the others' recovery nor a new outage.
    [stuck | recovered] = together
    for handle <- [@handle | recovered], do: {:ok, :ok} = Outage.finish(db, handle, true, 3_000)
    assert [] = wakes.("w_harklight_listening_%")
    assert {:ok, _} = Outage.announce_recoveries(db, 3_000)
    assert [back] = wakes.("w_harklight_listening_%")
    assert back =~ "again for 10 of your conversations"
    refute back =~ stuck
    assert {:ok, _} = Outage.announce_recoveries(db, 3_001)
    assert [_] = wakes.("w_harklight_listening_%")

    {:ok, [_, separate_episode, _, _]} = start.(separate, 5_000)
    assert {:ok, :notified} = Outage.notify(db, separate, separate_episode, 6_000, 1_000)
    assert List.last(wakes.("w_harklight_notice_recovery_%")) =~ "handle #{separate} stopped"

    # Back and out again before it is told: nothing is announced yet.
    {:ok, :ok} = Outage.finish(db, separate, true, 7_000)
    start.(separate, 7_001)
    assert {:ok, _} = Outage.announce_recoveries(db, 7_002)
    assert [_] = wakes.("w_harklight_listening_%")

    # That second outage ends before it is due to be told. The first one's
    # all-clear is still owed, and is sent once.
    {:ok, :ok} = Outage.finish(db, separate, true, 8_000)
    assert {:ok, _} = Outage.announce_recoveries(db, 8_001)
    assert [_, back_again] = wakes.("w_harklight_listening_%")
    assert back_again =~ "conversation #{separate}"
    assert {:ok, _} = Outage.announce_recoveries(db, 8_002)
    assert length(wakes.("w_harklight_listening_%")) == 2
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_outage_recoveries")
  end

  test "a gathered recovery is told after a restart", %{db: db} do
    :ok =
      DB.execute(
        db,
        "INSERT INTO harklight_outage_recoveries(handle,episode) VALUES('#{@handle}','e1')"
      )

    listener = fn _, _, _ -> receive(do: (:hold -> :ok)) end
    start_supervised!({HarklightWakes, db: db, listener: listener})

    assert eventually(fn ->
             match?(
               {:ok, [[_]]},
               DB.query(db, "SELECT prompt FROM wakes WHERE wakeId='w_harklight_listening_e1'")
             )
           end)

    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_outage_recoveries")
  end

  test "grouped outage and recovery notices are enabled by default end to end", %{
    db: db,
    session: session
  } do
    parent = self()
    other = "00000000-0000-4000-8000-000000000002"
    seed_completion_handle(db, session.session_key, other, "other-e2e")
    failure = {:harklight_failure, {"listener_stopped", "transport_error"}, "listen", nil}

    item = %{@handle => "request", other => "other-e2e"}

    for handle <- [@handle, other] do
      :ok =
        HarklightWakes.capture_feed(db, handle, 8, [feed_chat(8, item[handle], "seed")], :live)
    end

    listener = fn manager, handle, _vendor ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(parent, {:grouped_worker, handle, self()})

      receive do
        :fail ->
          :ok = GenServer.call(manager, {:finished, handle, failure})

        :recover ->
          fresh = feed_chat(9, item[handle], "fresh-" <> handle)
          :ok = GenServer.call(manager, {:feed_capture, handle, 9, [fresh], :live})
          send(parent, {:grouped_recovered, handle})
          receive do: (:hold -> :ok)
      end
    end

    # Outages that start within a tenth of the notice delay of each other are
    # told together. The manager's clock stands still until both have started,
    # so a slow runner cannot spread the two failures apart.
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, System.system_time(:millisecond))

    # Recoveries are gathered until the gather timer fires; the test fires it
    # once both have been recorded.
    manager =
      start_supervised!(
        {HarklightWakes,
         db: db,
         listener: listener,
         retry_delays: [1],
         feed_start_spacing_ms: 1,
         outage_notice_delay_ms: 500,
         recovery_gather_ms: @manager_event_bound_ms,
         wall_now: fn -> :atomics.get(clock, 1) end}
      )

    assert_receive {:grouped_worker, @handle, w1}, @manager_event_bound_ms
    assert_receive {:grouped_worker, ^other, w2}, @manager_event_bound_ms

    send(w1, :fail)
    send(w2, :fail)

    assert_receive {:grouped_worker, @handle, r1}, @manager_event_bound_ms
    assert_receive {:grouped_worker, ^other, r2}, @manager_event_bound_ms

    assert eventually(fn ->
             DB.query(db, "SELECT count(*) FROM harklight_listener_outages") == {:ok, [[2]]}
           end)

    :atomics.add(clock, 1, 500)

    assert eventually(fn ->
             match?(
               {:ok, [[_]]},
               DB.query(
                 db,
                 "SELECT prompt FROM wakes WHERE wakeId LIKE 'w_harklight_notice_recovery_%'"
               )
             ) and
               match?(
                 {:ok, [[2]]},
                 DB.query(
                   db,
                   "SELECT count(*) FROM harklight_listener_outages WHERE noticeWakeId IS NOT NULL"
                 )
               )
           end)

    assert {:ok, [[outage_prompt]]} =
             DB.query(
               db,
               "SELECT prompt FROM wakes WHERE wakeId LIKE 'w_harklight_notice_recovery_%'"
             )

    assert outage_prompt =~ "stopped for 2 of your conversations"
    assert outage_prompt =~ @handle
    assert outage_prompt =~ other

    send(r1, :recover)
    send(r2, :recover)
    assert_receive {:grouped_recovered, @handle}, @manager_event_bound_ms
    assert_receive {:grouped_recovered, ^other}, @manager_event_bound_ms

    assert eventually(fn ->
             DB.query(db, "SELECT count(*) FROM harklight_outage_recoveries") == {:ok, [[2]]}
           end)

    assert is_reference(:sys.get_state(manager).recovery_timer)
    send(manager, :announce_recoveries)

    assert eventually(fn ->
             match?(
               {:ok, [[_]]},
               DB.query(
                 db,
                 "SELECT prompt FROM wakes WHERE wakeId LIKE 'w_harklight_listening_%'"
               )
             )
           end)

    assert {:ok, [[recovery_prompt]]} =
             DB.query(
               db,
               "SELECT prompt FROM wakes WHERE wakeId LIKE 'w_harklight_listening_%'"
             )

    assert recovery_prompt =~ "again for 2 of your conversations"
    assert recovery_prompt =~ @handle
    assert recovery_prompt =~ other
    assert {:ok, []} = Tightbeam.HarklightListenerOutage.pending(db)
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_outage_recoveries")
  end

  test "a receiver that is eligible again before its worker ends is listened to", %{
    db: db,
    session: session
  } do
    fake_harklight_session_end_agent!()
    parent = self()

    listener = fn manager, handle, _ ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(parent, {:listening, self()})
      Process.flag(:trap_exit, true)
      receive do: (:close -> :ok)
    end

    manager = start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listening, worker}, @manager_event_bound_ms
    set_origin_state!(db, session.session_key, "retired")
    GenServer.cast(manager, {:origin_changed, session.session_key})
    assert MapSet.member?(:sys.get_state(manager).stopping, @handle)

    # A pending gone request would start it again by itself.
    assert eventually(fn -> :sys.get_state(manager).gone_tasks == %{} end)
    assert Process.alive?(worker)
    set_origin_state!(db, session.session_key, "active")
    GenServer.cast(manager, {:origin_changed, session.session_key})
    :sys.get_state(manager)
    send(worker, :close)
    assert_receive {:listening, replacement}, @manager_event_bound_ms
    refute replacement == worker

    assert eventually(fn ->
             DB.query(db, "SELECT state FROM harklight_wake_handles") == {:ok, [["active"]]}
           end)
  end

  test "a child that outlived its wrapper does not block or pile up new wrappers" do
    opts = Application.get_env(:tightbeam, :harklight_child_opts, [])
    key = {:lock_test, System.unique_integer([:positive])}
    sleep = System.find_executable("sleep")
    # Names this test's own process and no other.
    seconds = "600.#{System.unique_integer([:positive])}#{System.os_time(:microsecond)}"
    {:ok, holder, _} = Tightbeam.HarklightChild.open(key, sleep, [seconds], opts)
    true = Port.command(holder, "continue\n")
    {:os_pid, wrapper} = Port.info(holder, :os_pid)
    {_, 0} = System.cmd("kill", ["-KILL", to_string(wrapper)])
    started = System.monotonic_time(:millisecond)

    assert {:error, {:child_start_failed, 75}} =
             Tightbeam.HarklightChild.open(key, sleep, [seconds], opts)

    assert System.monotonic_time(:millisecond) - started < 15_000

    # No wrapper is left waiting.
    {left, _} = System.cmd("pgrep", ["-f", "harklight-child.* #{seconds}$"])
    assert String.split(left) == []
    System.cmd("pkill", ["-KILL", "-f", "^#{sleep} #{seconds}$"])
    assert {:ok, next, _} = Tightbeam.HarklightChild.open(key, sleep, [seconds], opts)
    Tightbeam.HarklightChild.request_stop(next)
  end

  # Publishes a release's compatibility.json on a local server standing in for
  # the release download, and makes the gateway that release. With nil
  # versions the release has no statement.
  defp compatibility_statement!(versions) do
    tag = "v0.1.99+#{System.unique_integer([:positive])}"
    body = versions && JSON.encode!(%{"harklightAgent" => %{"supportedVersions" => versions}})
    plug = {CompatibilityStatementPlug, {"/#{tag}/compatibility.json", body, self()}}

    server =
      start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    for {key, value} <- [
          harklight_release_tag: tag,
          harklight_compatibility_releases: "http://127.0.0.1:#{port}"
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

    tag
  end

  defp main_wakes(db, pattern) do
    {:ok, rows} =
      DB.query(db, "SELECT sessionKey,class,prompt FROM wakes WHERE wakeId LIKE ?1", [pattern])

    rows
  end

  test "an untested Agent version wakes Main once per version", %{db: db, main: main} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    compatibility_statement!(["0.2.16", "0.2.17"])

    fake_harklight_agent!(
      """
      printf '%s\n' '{"kind":"caught_up","rev":8}'
      exec sleep 30
      """,
      "0.2.9",
      log_version: true
    )

    agent = System.find_executable("harklight-agent")
    main_key = main.session_key
    untested = fn -> main_wakes(db, "w_harklight_agent_untested_%") end
    start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})

    assert eventually(fn -> length(untested.()) == 1 end)
    assert [[^main_key, "fyi", prompt]] = untested.()
    assert prompt =~ "harklight-agent 0.2.9 at #{agent}"
    assert prompt =~ "not yet verified"
    assert prompt =~ "Tested Agent versions: 0.2.16, 0.2.17."
    assert prompt =~ "not a known failure"

    # Listening was not held back by it.
    assert eventually(fn ->
             DB.query(db, "SELECT state FROM harklight_wake_handles") == {:ok, [["active"]]}
           end)

    # A gateway restart asks the same Agent again and tells nobody twice.
    :ok = stop_supervised(HarklightWakes)
    :persistent_term.erase({HarklightWakes, :pending_agent, agent})

    probes = fn ->
      Enum.count(String.split(File.read!(agent <> ".calls"), "\n"), &(&1 == "--version"))
    end

    asked = probes.()
    start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})
    assert eventually(fn -> probes.() > asked end)
    refute eventually(fn -> length(untested.()) != 1 end, 30)

    # The statement was fetched once and then read from the base dir.
    assert_received :statement_fetched
    refute_received :statement_fetched

    # Replacing the Agent with another untested version tells Main again.
    :ok = stop_supervised(HarklightWakes)
    replaced = String.replace(File.read!(agent), "agent 0.2.9'", "agent 0.2.10'")
    File.write!(agent, replaced)
    start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})
    assert eventually(fn -> length(untested.()) == 2 end)
    assert Enum.any?(untested.(), fn [_, _, prompt] -> prompt =~ "harklight-agent 0.2.10 at" end)
  end

  test "a tested Agent version wakes nobody", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    compatibility_statement!(["0.2.9"])

    fake_harklight_agent!(
      """
      printf '%s\n' '{"kind":"caught_up","rev":8}'
      exec sleep 30
      """,
      "0.2.9",
      log_version: true
    )

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})

    assert eventually(fn ->
             File.exists?(agent <> ".calls") and File.read!(agent <> ".calls") =~ "--version"
           end)

    refute eventually(fn -> main_wakes(db, "w_harklight_agent_untested_%") != [] end, 30)
  end

  test "without a published compatibility statement every Agent version is untested", %{
    db: db,
    main: main
  } do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    fake_harklight_agent!(
      """
      printf '%s\n' '{"kind":"caught_up","rev":8}'
      exec sleep 30
      """,
      "0.2.17"
    )

    tag = compatibility_statement!(nil)
    main_key = main.session_key
    start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})
    assert eventually(fn -> main_wakes(db, "w_harklight_agent_untested_%") != [] end)

    assert [[^main_key, "fyi", prompt]] = main_wakes(db, "w_harklight_agent_untested_%")
    assert prompt =~ "harklight-agent 0.2.17 at"
    assert prompt =~ "not yet verified"
    assert prompt =~ "(no compatibility statement found for Tightbeam #{tag})."
    assert prompt =~ "Tested Agent versions: none."
  end

  for {name, status, output, kind} <- [
        {:unsupported_version, 5,
         ~s|server returned HTTP 400: Some("unsupported") (request ID None)|,
         "unsupported_version"},
        {:invalid_request, 2,
         ~s|server returned HTTP 400: Some("invalid_request") (request ID None)|,
         "invalid_request"},
        {:unknown_flag, 2, "error: unexpected argument '--after' found",
         "did not recognize a command or flag"}
      ] do
    @incompatible_status status
    @incompatible_output output
    @incompatible_kind kind

    test "incompatibility #{name} wakes Main once per episode", %{
      db: db,
      main: main,
      session: session
    } do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
      compatibility_statement!(["0.2.17"])

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> "$0.calls"
      printf '%s\n' '#{@incompatible_output}'
      exit #{@incompatible_status}
      """)

      agent = System.find_executable("harklight-agent")
      calls = fn -> String.split(File.read!(agent <> ".calls"), "\n", trim: true) end
      main_key = main.session_key
      origin = session.session_key

      opts = [db: db, retry_delays: [20], feed_start_spacing_ms: 1, outage_notice_delay_ms: 0]
      start_supervised!({HarklightWakes, opts})

      await_notice!(db)
      assert eventually(fn -> main_wakes(db, "w_harklight_incompatible_%") != [] end)

      # Several more failed attempts in the same episode add no report.
      attempts = length(calls.())
      assert eventually(fn -> length(calls.()) >= attempts + 3 end)
      assert [[^main_key, "blocker", prompt]] = main_wakes(db, "w_harklight_incompatible_%")
      assert prompt =~ "Harklight incompatibility report"
      assert prompt =~ @handle
      assert prompt =~ @incompatible_kind
      assert prompt =~ "Agent: harklight-agent 0.2.3 at #{agent}."
      assert prompt =~ "Failing operation: listen."
      assert prompt =~ "Tested Agent versions: 0.2.17."

      # The conversation's receiver keeps its own notice, unchanged.
      assert {:ok, [[^origin, receiver_prompt]]} =
               DB.query(
                 db,
                 "SELECT sessionKey,prompt FROM wakes WHERE wakeId LIKE 'w_harklight_notice_%'"
               )

      assert receiver_prompt =~ "Automatic recovery continues."
    end
  end

  # A following Agent never exits on these: it prints what failed with
  # "; reconnecting", repeats an identity refusal on every attempt, and prints
  # "live updates resumed" once it is through. This is that output.
  for {name, line, kind} <- [
        {:identity_refusal,
         "listen: this identity is not accepted (revoked or never enrolled); reconnecting",
         "did not accept this Agent's identity certificate"},
        {:certificate_refusal,
         "listen: server request via configured address localhost failed: " <>
           "error sending request: client error (Connect): " <>
           "invalid peer certificate: UnknownIssuer; reconnecting", "TLS certificate"}
      ] do
    @reconnect_line line
    @reconnect_kind kind

    test "a reconnecting #{name} wakes Main once per episode", %{db: db, main: main} do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
      compatibility_statement!(["0.2.17"])

      fake_harklight_agent!("""
      printf '%s\n' '{"kind":"caught_up","rev":8}'
      for attempt in 1 2 3 4; do
        printf '%s\n' '#{@reconnect_line}' >&2
        sleep 0.05
      done
      touch "$0.first"
      while [ ! -e "$0.resume" ]; do sleep 0.02; done
      printf '%s\n' 'listen: live updates resumed' >&2
      printf '%s\n' '#{@reconnect_line}' >&2
      touch "$0.second"
      exec sleep 30
      """)

      agent = System.find_executable("harklight-agent")
      main_key = main.session_key
      reports = fn -> main_wakes(db, "w_harklight_incompatible_%") end
      start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})

      assert eventually(fn -> File.exists?(agent <> ".first") and reports.() != [] end)
      refute eventually(fn -> length(reports.()) > 1 end, 30)
      assert [[^main_key, "blocker", prompt]] = reports.()
      assert prompt =~ "keeps failing while the Agent reconnects"
      assert prompt =~ @reconnect_kind
      assert prompt =~ "Agent: harklight-agent 0.2.3 at #{agent}."
      assert prompt =~ "Failing operation: listen."
      assert prompt =~ "Tested Agent versions: 0.2.17."

      # The listener was never stopped: no outage, no receiver notice.
      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_listener_outages")
      assert main_wakes(db, "w_harklight_notice_%") == []

      # After the Agent got through, the same refusal is a new episode.
      File.touch!(agent <> ".resume")
      assert eventually(fn -> File.exists?(agent <> ".second") and length(reports.()) == 2 end)
    end
  end

  test "a connection that drops during TLS setup does not wake Main", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    fake_harklight_agent!("""
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    printf '%s\n' 'listen: server request via configured address localhost failed: error sending request: client error (Connect): received fatal alert: HandshakeFailure: tls handshake eof; reconnecting' >&2
    touch "$0.printed"
    exec sleep 30
    """)

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db, feed_start_spacing_ms: 1})
    assert eventually(fn -> File.exists?(agent <> ".printed") end)
    refute eventually(fn -> main_wakes(db, "w_harklight_incompatible_%") != [] end, 30)
  end

  test "an ordinary outage does not wake Main", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    fake_harklight_agent!("""
    printf '%s\n' 'server request via configured address localhost failed: connection lost'
    exit 1
    """)

    opts = [db: db, retry_delays: [20], feed_start_spacing_ms: 1, outage_notice_delay_ms: 0]
    start_supervised!({HarklightWakes, opts})

    await_notice!(db)
    refute eventually(fn -> main_wakes(db, "w_harklight_incompatible_%") != [] end, 30)
  end

  test "a feed that keeps catching up and ending is still reported", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    fake_harklight_agent!("""
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    sleep 0.05
    exit 1
    """)

    start_supervised!(
      {HarklightWakes,
       db: db,
       retry_delays: [10],
       feed_start_spacing_ms: 1,
       outage_notice_delay_ms: 400,
       feed_steady_delay_ms: 300}
    )

    await_notice!(db)
  end

  for status <- [101, 125, 126, 127, 137] do
    test "a feed that ends unverified with #{status} is an outage, logged and retried", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> "$0.calls"
      exit #{unquote(status)}
      """)

      agent = System.find_executable("harklight-agent")
      calls = fn -> String.split(File.read!(agent <> ".calls"), "\n", trim: true) end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          start_supervised!(
            {HarklightWakes,
             db: db, retry_delays: [20], feed_start_spacing_ms: 1, outage_notice_delay_ms: 0}
          )

          assert eventually(fn -> File.exists?(agent <> ".calls") and length(calls.()) > 1 end)
        end)

      assert log =~ "Harklight listener failure handle=#{@handle}"
      assert log =~ "exit status: #{unquote(status)}"
      assert {:ok, [[@handle, _, _, _]]} = Tightbeam.HarklightListenerOutage.pending(db)
      await_notice!(db)

      assert {:ok, [["unavailable", error]]} =
               DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")

      assert error =~ "exit status: #{unquote(status)}"
    end
  end

  test "a large forward jump, then a lower expired-cursor baseline, loses and repeats nothing", %{
    db: db
  } do
    jump = 5_000_000_000
    entry = fn rev, id -> feed_chat(rev, "request", id) end

    revised = fn rev, id ->
      put_in(entry.(rev, id), ["data", "request_revision"], 900_000)
      |> put_in(["data", "delivery"], %{"delivered" => true})
    end

    lines = fn frames -> Enum.map_join(frames, " ", &"'#{JSON.encode!(&1)}'") end

    first = [entry.(9, "e9"), entry.(jump + 1, "e#{jump}"), %{kind: "caught_up", rev: jump + 1}]

    # The Server's revisions are lower again, so the position has expired and the
    # conversation is opened again. It shows the known replies, one changed, and one new.
    second = [
      %{kind: "baseline", rev: 40, reason: "first_contact"},
      revised.(20, "e9"),
      entry.(21, "e#{jump}"),
      entry.(22, "new-in-baseline"),
      %{kind: "baseline_complete", rev: 40}
    ]

    third = [
      %{kind: "caught_up", rev: 40},
      entry.(41, "after-baseline"),
      %{kind: "caught_up", rev: 41}
    ]

    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    fake_harklight_agent!(
      """
      printf '%s\n' "$*" >> "$0.calls"
      case "$*" in
        *'--after 8 --on-expired exit') printf '%s\n' #{lines.(first)}; exit 1 ;;
        *'--after #{jump + 1} --on-expired exit') printf '%s\n' '{"kind":"cursor_expired","rev":0}'; exit 2 ;;
        *--prepare)
          printf '%s\n' '{"answers":"all","kind":"baseline_prepared","rev":40,"session":"#{@handle}","token":"T"}' ;;
        *'--resume T') printf '%s\n' #{lines.(second)} ;;
        *'--after 40 --on-expired exit') printf '%s\n' #{lines.(third)}; exit 1 ;;
        *'--after 41 --on-expired exit') printf '%s\n' '{"kind":"caught_up","rev":41}'; exec sleep 30 ;;
      esac
      """,
      "0.2.4"
    )

    agent = System.find_executable("harklight-agent")
    start_supervised!({HarklightWakes, db: db, retry_delays: [5], feed_start_spacing_ms: 1})
    follow = "listen --follow --session #{@handle} --after "

    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[41]]} and
               String.ends_with?(
                 File.read!(agent <> ".calls"),
                 follow <> "41 --on-expired exit\n"
               )
           end)

    read = "read --session #{@handle} --pending "

    assert File.read!(agent <> ".calls") ==
             follow <>
               "8 --on-expired exit\n" <>
               follow <>
               "#{jump + 1} --on-expired exit\n" <>
               read <>
               "--prepare\n" <>
               read <>
               "--resume T\n" <>
               follow <> "40 --on-expired exit\n" <> follow <> "41 --on-expired exit\n"

    {:ok, rows} = DB.query(db, "SELECT rawLine FROM harklight_wake_entries ORDER BY feedCursor")

    assert Enum.map(rows, fn [line] -> get_in(JSON.decode!(line), ["data", "entry_id"]) end) ==
             ["e9", "e#{jump}", "new-in-baseline", "after-baseline"]

    assert {:ok, [[4]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_deliveries")
  end

  describe "pending open" do
    # A stand-in for the Agent's pending read. It keeps the attempt it served
    # and lets a test stop it at a named point.
    defp pending_agent!(opts \\ []) do
      rows = Keyword.get_lazy(opts, :rows, &pending_rows/0)
      lines = Enum.map_join(rows, " ", &"'#{JSON.encode!(&1)}'")
      live = Keyword.get(opts, :live, [])
      live = Enum.map_join(live ++ [%{kind: "caught_up", rev: 40}], " ", &"'#{JSON.encode!(&1)}'")

      fake_harklight_agent!(
        """
        printf '%s\\n' "$*" >> "$0.calls"
        hold() { if [ -e "$0.hold-$1" ]; then touch "$0.at-$1"; exec sleep 60; fi; }
        case "$*" in
          'read --session #{@handle} --pending --prepare')
            hold prepare
            if [ -e "$0.usage" ]; then
              echo "error: unexpected argument '--pending' found" >&2; exit 2
            fi
            if [ -e "$0.unsupported" ]; then
              printf '%s\\n' '{"kind":"unsupported","operation":"pending_baseline"}'; exit 5
            fi
            n=$(($(cat "$0.n" 2>/dev/null || echo 0) + 1)); echo $n > "$0.n"
            mark='"answers":"all",'; if [ -e "$0.nomark" ]; then mark=; fi
            printf '{%s"kind":"baseline_prepared","rev":30,"session":"#{@handle}","token":"T%s"}\\n' "$mark" $n
            hold prepared
            ;;
          'read --session #{@handle} --pending --resume '*)
            hold resume
            if [ -e "$0.reject" ]; then
              printf '%s\\n' '{"kind":"token_invalid","reason":"invalid_field","field":"page","request_id":"r"}'
              exit 2
            fi
            if [ -e "$0.unsupported" ]; then
              printf '%s\\n' '{"kind":"unsupported","operation":"pending_baseline"}'; exit 5
            fi
            start=30; if [ -e "$0.otherstart" ]; then start=29; fi
            printf '{"kind":"baseline","rev":%s,"reason":"first_contact"}\\n' $start
            if [ -e "$0.reject-late" ]; then
              printf '%s\\n' '{"kind":"token_invalid","reason":"invalid_field","field":"page","request_id":"r"}'
              exit 2
            fi
            printf '%s\\n' #{lines}
            hold rows
            if [ -e "$0.damage" ]; then
              printf '%s\\n%s\\n' '{"kind":"entry","rev":26,"da' 'warning text ta":{"entry_id":"split"}}'
            fi
            if [ -e "$0.cut" ]; then exit 1; fi
            if [ -e "$0.noend" ]; then exit 0; fi
            if [ -e "$0.othermark" ]; then
              printf '%s\\n' '{"kind":"baseline_complete","rev":31}'; exit 0
            fi
            printf '%s\\n' '{"kind":"baseline_complete","rev":30}'
            hold complete
            ;;
          'listen --follow --session #{@handle} --snapshot')
            printf '%s\\n' '{"kind":"baseline","rev":5}' '{"kind":"baseline_complete","rev":5}'
            printf '%s\\n' '{"kind":"caught_up","rev":5}'
            exec sleep 60
            ;;
          'listen --follow --session #{@handle} --after '[0-9]*[0-9])
            printf '%s\\n' '{"kind":"baseline","rev":12,"reason":"cursor_expired"}'
            printf '%s\\n' '{"kind":"baseline_complete","rev":12}' '{"kind":"caught_up","rev":12}'
            exec sleep 60
            ;;
          'listen --follow --session #{@handle} --after '*)
            if [ -e "$0.expire" ]; then
              printf '%s\\n' '{"kind":"cursor_expired","rev":8}'; exit 2
            fi
            printf '%s\\n' #{live}
            exec sleep 60
            ;;
          *) exit 9 ;;
        esac
        """,
        "0.2.4"
      )

      System.find_executable("harklight-agent")
    end

    # Waiting chat and answer on an answered item, chat on an open item, and a
    # row whose marker says it is an update.
    defp pending_rows do
      chat = fn rev, id -> feed_chat(rev, "request", id) end

      answer = %{
        "kind" => "message",
        "rev" => 21,
        "data" => %{
          "item_id" => "request",
          "session" => @handle,
          "revision" => 1,
          "terminal" => %{"state" => "answered", "at_ms" => 77, "answer" => "yes"}
        }
      }

      # The chat was rendered later than the answer that followed it.
      [chat.(25, "before-answer"), answer, Map.put(chat.(9, "marked"), "pending", false)]
    end

    defp pending_calls(agent),
      do:
        agent
        |> Kernel.<>(".calls")
        |> File.read()
        |> then(fn
          {:ok, calls} -> String.split(calls, "\n", trim: true)
          _ -> []
        end)

    defp pending_call(:prepare), do: "read --session #{@handle} --pending --prepare"
    defp pending_call({:resume, t}), do: "read --session #{@handle} --pending --resume #{t}"

    defp pending_call({:after, rev}),
      do: "listen --follow --session #{@handle} --after #{rev} --on-expired exit"

    defp pending_opts(db), do: [db: db, retry_delays: [20], feed_start_spacing_ms: 1]

    defp choose_open(db) do
      # An explicit retry is answered as in progress while the start is checked.
      await_manager_state(HarklightWakes, &(&1.workers == %{} and &1.admission_queue == []))
      test = self()

      Task.start(fn ->
        result = HarklightWakes.retry_command(db, %{params: %{handle: @handle}})
        send(test, {:open_chosen, result})
      end)
    end

    defp captured_ids(db) do
      {:ok, rows} = DB.query(db, "SELECT rawLine FROM harklight_wake_entries ORDER BY feedCursor")

      for [line] <- rows do
        data = JSON.decode!(line)["data"]
        data["entry_id"] || "answer " <> data["item_id"]
      end
    end

    defp pending_row(db),
      do: DB.query(db, "SELECT rev,token,resumed,stopped FROM harklight_pending_opens")

    defp assert_opened(db, agent, calls) do
      assert eventually(fn ->
               List.last(pending_calls(agent)) == pending_call({:after, 30}) and
                 match?(
                   {:ok, [["active", nil]]},
                   DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")
                 )
             end)

      assert pending_calls(agent) == Enum.map(calls, &pending_call/1)
      assert captured_ids(db) == ["before-answer", "answer request", "marked"]
      assert {:ok, [[3]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_deliveries")
      assert {:ok, []} = pending_row(db)
    end

    test "an old conversation opens with everything waiting, then follows from its position", %{
      db: db
    } do
      migrated_from_01!(db)
      agent = pending_agent!()
      start_supervised!({HarklightWakes, pending_opts(db)})
      refute eventually(fn -> File.exists?(agent <> ".calls") end, 20)
      choose_open(db)

      # The retry answers once the feed has caught up, after its live position
      # is stored.
      assert_receive {:open_chosen, %{results: [%{outcome: "listening"}]}},
                     @manager_event_bound_ms

      assert_opened(db, agent, [:prepare, {:resume, "T1"}, {:after, 30}])
      assert {:ok, [[40]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

      # A later start resumes the position and opens nothing again.
      :ok = stop_supervised(HarklightWakes)
      start_supervised!({HarklightWakes, pending_opts(db)})

      assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 40}) end)
      assert length(captured_ids(db)) == 3
    end

    test "rows seen again after the open keep their identity", %{db: db} do
      migrated_from_01!(db)
      [chat, answer, _] = pending_rows()
      delivered = put_in(chat, ["data", "delivery"], %{"delivered" => true})

      agent =
        pending_agent!(
          live: [
            %{delivered | "rev" => 35},
            %{answer | "rev" => 36},
            feed_chat(37, "request", "new")
          ]
        )

      start_supervised!({HarklightWakes, pending_opts(db)})
      choose_open(db)

      assert eventually(fn ->
               captured_ids(db) == ["before-answer", "answer request", "marked", "new"]
             end)

      assert List.last(pending_calls(agent)) == pending_call({:after, 30})
    end

    for {point, calls} <- [
          prepare: [:prepare, :prepare, {:resume, "T1"}, {:after, 30}],
          prepared: [:prepare, :prepare, {:resume, "T2"}, {:after, 30}],
          resume: [:prepare, {:resume, "T1"}, {:resume, "T1"}, {:after, 30}],
          rows: [:prepare, {:resume, "T1"}, {:resume, "T1"}, {:after, 30}],
          complete: [:prepare, {:resume, "T1"}, {:resume, "T1"}, {:after, 30}]
        ],
        how <- [:manager, :child] do
      @point Atom.to_string(point)
      @expected_calls calls

      test "a #{how} killed at #{point} repeats the open without loss or repeat", %{db: db} do
        migrated_from_01!(db)
        agent = pending_agent!()
        File.touch!(agent <> ".hold-" <> @point)
        manager = start_supervised!({HarklightWakes, pending_opts(db)})
        choose_open(db)
        assert eventually(fn -> File.exists?(agent <> ".at-" <> @point) end)
        assert captured_ids(db) == []
        File.rm!(agent <> ".hold-" <> @point)

        # No second choice is made: the open continues by itself.
        if unquote(how) == :manager do
          replace_feed_manager(manager)
        else
          port = :sys.get_state(manager).ports[@handle]
          {:os_pid, pid} = Port.info(port, :os_pid)
          System.cmd("pkill", ["-KILL", "-P", to_string(pid)])
        end

        assert_opened(db, agent, @expected_calls)
      end
    end

    test "a commit that fails leaves the token and repeats it", %{db: db} do
      migrated_from_01!(db)

      :ok =
        DB.execute(db, """
        CREATE TRIGGER reject_position BEFORE INSERT ON harklight_feed_checkpoints
        BEGIN SELECT RAISE(ABORT, 'refuse position'); END;
        """)

      agent = pending_agent!()
      start_supervised!({HarklightWakes, pending_opts(db)})
      choose_open(db)
      assert eventually(fn -> length(pending_calls(agent)) > 3 end)
      assert captured_ids(db) == []
      assert {:ok, [[30, "T1", 1, 0]]} = pending_row(db)

      assert Enum.uniq(pending_calls(agent)) == [
               pending_call(:prepare),
               pending_call({:resume, "T1"})
             ]

      :ok = DB.execute(db, "DROP TRIGGER reject_position")
      assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
      assert captured_ids(db) == ["before-answer", "answer request", "marked"]
      assert {:ok, []} = pending_row(db)
    end

    test "a token that could not be stored serves nothing", %{db: db} do
      migrated_from_01!(db)

      :ok =
        DB.execute(db, """
        CREATE TRIGGER reject_token BEFORE UPDATE OF token ON harklight_pending_opens
        WHEN NEW.token IS NOT NULL BEGIN SELECT RAISE(ABORT, 'refuse token'); END;
        """)

      agent = pending_agent!()
      start_supervised!({HarklightWakes, pending_opts(db)})
      choose_open(db)
      assert eventually(fn -> length(pending_calls(agent)) > 2 end)
      assert Enum.uniq(pending_calls(agent)) == [pending_call(:prepare)]
      :ok = DB.execute(db, "DROP TRIGGER reject_token")
      assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
      assert captured_ids(db) == ["before-answer", "answer request", "marked"]
    end

    test "an incomplete or mismatched page set is never committed", %{db: db} do
      migrated_from_01!(db)
      agent = pending_agent!()
      File.touch!(agent <> ".cut")
      start_supervised!({HarklightWakes, pending_opts(db)})
      choose_open(db)
      assert eventually(fn -> length(pending_calls(agent)) > 3 end)
      assert captured_ids(db) == []
      assert {:ok, []} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
      assert {:ok, [[30, "T1", 1, 0]]} = pending_row(db)
      :ok = DB.execute(db, "UPDATE harklight_pending_opens SET rev=29")
      File.rm!(agent <> ".cut")
      before = length(pending_calls(agent))
      assert eventually(fn -> length(pending_calls(agent)) > before + 2 end)
      assert captured_ids(db) == []
      :ok = DB.execute(db, "UPDATE harklight_pending_opens SET rev=30")
      assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
      assert captured_ids(db) == ["before-answer", "answer request", "marked"]
    end

    for fault <- ["damage", "noend", "othermark", "otherstart"] do
      @fault fault
      test "output with a fault (#{fault}) is not committed and the same token is read again",
           %{db: db} do
        migrated_from_01!(db)
        agent = pending_agent!()
        File.touch!(agent <> "." <> @fault)
        start_supervised!({HarklightWakes, pending_opts(db)})
        choose_open(db)
        assert eventually(fn -> length(pending_calls(agent)) > 3 end)
        assert captured_ids(db) == []
        assert {:ok, [[30, "T1", 1, 0]]} = pending_row(db)
        File.rm!(agent <> "." <> @fault)
        assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
        assert captured_ids(db) == ["before-answer", "answer request", "marked"]
      end
    end

    test "a rejected token that served nothing is prepared again", %{db: db} do
      migrated_from_01!(db)
      agent = pending_agent!()
      File.touch!(agent <> ".reject")
      start_supervised!({HarklightWakes, pending_opts(db)})
      choose_open(db)
      assert eventually(fn -> pending_call({:resume, "T2"}) in pending_calls(agent) end)
      File.rm!(agent <> ".reject")
      assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
      refute Enum.any?(pending_calls(agent), &(&1 =~ "snapshot"))
      assert captured_ids(db) == ["before-answer", "answer request", "marked"]
    end

    for served <- [:earlier_run, :same_run] do
      test "a rejected token that may have served rows stops and tells the owner (#{served})", %{
        db: db,
        call: call
      } do
        migrated_from_01!(db)
        agent = pending_agent!()
        manager = start_supervised!({HarklightWakes, pending_opts(db)})

        if unquote(served) == :earlier_run do
          File.touch!(agent <> ".cut")
          choose_open(db)

          # Reject only after the first read has served rows and been cut: its
          # retry is armed once it has ended. Rejected while it still runs, it
          # would have served nothing and the token would be prepared again.
          await_manager_state(manager, &Map.has_key?(&1.retry_timers, @handle))
          assert pending_call({:resume, "T1"}) in pending_calls(agent)

          File.touch!(agent <> ".reject")
        else
          File.touch!(agent <> ".reject-late")
          choose_open(db)
        end

        assert eventually(fn -> match?({:ok, [[30, "T1", 1, 1]]}, pending_row(db)) end)
        await_manager_state(manager, &(&1.workers == %{}))
        count = length(pending_calls(agent))

        # Nothing starts it: not activation, a restart, or retrying everything.
        HarklightWakes.activate(@handle, true)
        :ok = stop_supervised(HarklightWakes)
        start_supervised!({HarklightWakes, pending_opts(db)})
        assert %{results: []} = HarklightWakes.retry_command(db, %{params: %{all: true}})
        refute eventually(fn -> length(pending_calls(agent)) > count end, 30)

        assert {:ok, [[prompt]]} =
                 DB.query(
                   db,
                   "SELECT prompt FROM wakes WHERE wakeId LIKE 'w_harklight_notice_pending_%'"
                 )

        assert prompt =~ "the conversation history has them"
        refute prompt =~ "Automatic recovery continues"

        params = %{
          harklight_session: @handle,
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Into a stopped open"
        }

        assert %{code: "harklight_pending_open_stopped", outcome: "refused"} =
                 HarklightSend.send_request(db, %{call | params: params},
                   runner: fn args -> flunk("Agent called: #{inspect(args)}") end
                 )

        for file <- [".cut", ".reject", ".reject-late"], do: File.rm(agent <> file)
        choose_open(db)
        assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
        assert pending_call({:resume, "T2"}) in pending_calls(agent)
      end
    end

    for missing <- [:usage, :unsupported, :nomark] do
      test "without the route (#{missing}) it stays unopened, slowly retried and told once", %{
        db: db
      } do
        migrated_from_01!(db)
        agent = pending_agent!()
        File.touch!(agent <> ".#{unquote(missing)}")

        manager =
          start_supervised!(
            {HarklightWakes,
             db: db,
             retry_delays: [1, 1, 1, 600_000],
             retry_jitter: false,
             feed_start_spacing_ms: 1,
             outage_notice_delay_ms: 50}
          )

        # The slow pace is read from the timer, so a loaded machine cannot use it up.
        # The ordinary ladder would try three more times first.
        # The timer exists only once the last attempt has ended, so changing the
        # fixture after it cannot reach an attempt still reading the fixture.
        retry_now = fn calls, before_retry ->
          state = await_manager_state(manager, &Map.has_key?(&1.retry_timers, @handle))
          {timer, token} = state.retry_timers[@handle]
          # read_timer returns false for a timer that has fired, and atoms sort
          # above numbers.
          remaining = Process.read_timer(timer)
          assert is_integer(remaining) and remaining > 300_000
          assert length(pending_calls(agent)) == calls
          before_retry.()
          send(manager, {:retry_listener, @handle, token, :existing})
        end

        choose_open(db)
        assert eventually(fn -> pending_calls(agent) == [pending_call(:prepare)] end)
        retry_now.(1, fn -> :ok end)
        assert eventually(fn -> length(pending_calls(agent)) == 2 end)
        assert Enum.uniq(pending_calls(agent)) == [pending_call(:prepare)]
        # The receiver's notice. Main also gets its own incompatibility report.
        notice = "SELECT prompt FROM wakes WHERE wakeId LIKE 'w_harklight_notice_recovery_%'"
        assert eventually(fn -> match?({:ok, [_]}, DB.query(db, notice)) end)

        assert {:ok, [[prompt]]} = DB.query(db, notice)
        assert prompt =~ "serves every answer"
        assert {:ok, [[nil, nil, 0, 0]]} = pending_row(db)
        retry_now.(2, fn -> File.rm!(agent <> ".#{unquote(missing)}") end)
        assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
        assert captured_ids(db) == ["before-answer", "answer request", "marked"]
      end
    end

    test "a route lost after the token was stored keeps the token", %{db: db} do
      migrated_from_01!(db)
      agent = pending_agent!()
      File.touch!(agent <> ".hold-prepared")
      manager = start_supervised!({HarklightWakes, pending_opts(db)})
      choose_open(db)
      assert eventually(fn -> File.exists?(agent <> ".at-prepared") end)
      File.rm!(agent <> ".hold-prepared")
      {:ok, _} = DB.query(db, "UPDATE harklight_pending_opens SET rev=30,token='T7'")
      File.touch!(agent <> ".unsupported")
      replace_feed_manager(manager)
      assert eventually(fn -> pending_call({:resume, "T7"}) in pending_calls(agent) end)
      assert {:ok, [[30, "T7", 1, 0]]} = pending_row(db)
      File.rm!(agent <> ".unsupported")
      assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
      assert captured_ids(db) == ["before-answer", "answer request", "marked"]
    end

    test "an expired position is opened again and keeps its place until then", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 50, [], :live)
      agent = pending_agent!()
      File.touch!(agent <> ".expire")
      File.touch!(agent <> ".hold-resume")
      manager = start_supervised!({HarklightWakes, pending_opts(db)})
      assert eventually(fn -> File.exists?(agent <> ".at-resume") end)
      assert {:ok, [[50]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
      File.rm!(agent <> ".expire")
      File.rm!(agent <> ".hold-resume")
      replace_feed_manager(manager)

      assert_opened(db, agent, [
        {:after, 50},
        :prepare,
        {:resume, "T1"},
        {:resume, "T1"},
        {:after, 30}
      ])
    end

    test "a feed told to exit on expiry does not apply a snapshot", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 50, [], :live)
      chat = JSON.encode!(feed_chat(20, "request", "from-snapshot"))

      fake_harklight_agent!(
        """
        printf '%s\\n' "$*" >> "$0.calls"
        case "$*" in
          listen*)
            printf '%s\\n' '{"kind":"baseline","rev":30,"reason":"cursor_expired"}' '#{chat}'
            printf '%s\\n' '{"kind":"baseline_complete","rev":30}' '{"kind":"caught_up","rev":30}'
            exec sleep 60 ;;
          *) exit 1 ;;
        esac
        """,
        "0.2.4"
      )

      agent = System.find_executable("harklight-agent")
      start_supervised!({HarklightWakes, pending_opts(db)})
      assert eventually(fn -> length(pending_calls(agent)) > 2 end)

      assert Enum.uniq(pending_calls(agent)) == [
               pending_call({:after, 50}),
               pending_call(:prepare)
             ]

      assert captured_ids(db) == []
      assert {:ok, [[50]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    end

    for wanted <- [false, true] do
      test "an older Agent recovers an expired position itself (open wanted: #{wanted})", %{
        db: db
      } do
        :ok = HarklightWakes.capture_feed(db, @handle, 50, [], :live)

        if unquote(wanted),
          do:
            {:ok, _} =
              DB.query(db, "INSERT INTO harklight_pending_opens(handle) VALUES(?1)", [@handle])

        chat = JSON.encode!(feed_chat(20, "request", "from-snapshot"))

        fake_harklight_agent!("""
        printf '%s\\n' "$*" >> "$0.calls"
        printf '%s\\n' '{"kind":"baseline","rev":30,"reason":"cursor_expired"}' '#{chat}'
        printf '%s\\n' '{"kind":"baseline_complete","rev":30}' '{"kind":"caught_up","rev":30}'
        exec sleep 60
        """)

        agent = System.find_executable("harklight-agent")
        start_supervised!({HarklightWakes, pending_opts(db)})
        assert eventually(fn -> captured_ids(db) == ["from-snapshot"] end)

        assert eventually(fn ->
                 DB.query(db, "SELECT state FROM harklight_wake_handles") == {:ok, [["active"]]}
               end)

        assert pending_calls(agent) == ["listen --follow --session #{@handle} --after 50"]
        assert {:ok, [[30]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
        assert {:ok, []} = pending_row(db)
      end
    end

    for equal <- [true, false] do
      test "a position that is good again ends the wish to open (same revision: #{equal})", %{
        db: db
      } do
        :ok = HarklightWakes.capture_feed(db, @handle, 50, [], :live)
        rev = if unquote(equal), do: 50, else: 60

        {:ok, _} =
          DB.query(db, "INSERT INTO harklight_pending_opens(handle,expired) VALUES(?1,50)", [
            @handle
          ])

        fake_harklight_agent!("""
        printf '%s\\n' "$*" >> "$0.calls"
        printf '%s\\n' '{"kind":"caught_up","rev":#{rev}}'
        exec sleep 60
        """)

        start_supervised!({HarklightWakes, pending_opts(db)})
        assert eventually(fn -> pending_row(db) == {:ok, []} end)
        :ok = stop_supervised(HarklightWakes)

        # A newer Agent then follows the position.
        agent = pending_agent!()
        start_supervised!({HarklightWakes, pending_opts(db)})
        assert eventually(fn -> pending_calls(agent) == [pending_call({:after, rev})] end)
      end
    end

    test "a position moved by another version is followed, not opened", %{db: db} do
      :ok = HarklightWakes.capture_feed(db, @handle, 50, [], :live)

      {:ok, _} =
        DB.query(db, "INSERT INTO harklight_pending_opens(handle,expired) VALUES(?1,90)", [
          @handle
        ])

      agent = pending_agent!()
      start_supervised!({HarklightWakes, pending_opts(db)})
      assert eventually(fn -> pending_calls(agent) == [pending_call({:after, 50})] end)
      assert {:ok, []} = pending_row(db)
    end

    for missing <- [:unsupported, :nomark] do
      test "an expired position on a Server without the route (#{missing}) is recovered by the Agent",
           %{db: db} do
        :ok = HarklightWakes.capture_feed(db, @handle, 50, [], :live)
        agent = pending_agent!()
        File.touch!(agent <> ".expire")
        File.touch!(agent <> ".#{unquote(missing)}")
        start_supervised!({HarklightWakes, pending_opts(db)})

        assert eventually(fn ->
                 DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[12]]}
               end)

        assert pending_calls(agent) == [
                 pending_call({:after, 50}),
                 pending_call(:prepare),
                 "listen --follow --session #{@handle} --after 50"
               ]

        assert {:ok, []} = pending_row(db)
      end
    end

    for point <- [nil, "prepared", "resume", "rows", "complete"] do
      @point point
      test "a new conversation opens the same way, killed at #{inspect(point)}", %{db: db} do
        agent = pending_agent!()
        if @point, do: File.touch!(agent <> ".hold-" <> @point)
        manager = start_supervised!({HarklightWakes, pending_opts(db)})

        if @point do
          assert eventually(fn -> File.exists?(agent <> ".at-" <> @point) end)
          File.rm!(agent <> ".hold-" <> @point)
          replace_feed_manager(manager)
        end

        calls =
          case @point do
            nil -> [:prepare, {:resume, "T1"}]
            "prepared" -> [:prepare, :prepare, {:resume, "T2"}]
            _ -> [:prepare, {:resume, "T1"}, {:resume, "T1"}]
          end

        assert_opened(db, agent, calls ++ [{:after, 30}])
      end
    end

    for missing <- [:unsupported, :nomark] do
      test "a new conversation on an older Server (#{missing}) starts with a snapshot", %{db: db} do
        agent = pending_agent!()
        File.touch!(agent <> ".#{unquote(missing)}")
        start_supervised!({HarklightWakes, pending_opts(db)})

        assert eventually(fn ->
                 DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[5]]}
               end)

        assert pending_calls(agent) == [
                 pending_call(:prepare),
                 "listen --follow --session #{@handle} --snapshot"
               ]

        assert {:ok, []} = pending_row(db)
      end
    end

    test "a new conversation whose token is stored never falls back to a snapshot", %{db: db} do
      agent = pending_agent!()
      File.touch!(agent <> ".hold-resume")
      manager = start_supervised!({HarklightWakes, pending_opts(db)})
      assert eventually(fn -> File.exists?(agent <> ".at-resume") end)
      File.rm!(agent <> ".hold-resume")
      File.touch!(agent <> ".unsupported")
      replace_feed_manager(manager)
      assert eventually(fn -> length(pending_calls(agent)) > 3 end)
      File.rm!(agent <> ".unsupported")
      assert eventually(fn -> List.last(pending_calls(agent)) == pending_call({:after, 30}) end)
      refute Enum.any?(pending_calls(agent), &(&1 =~ "snapshot"))
      assert captured_ids(db) == ["before-answer", "answer request", "marked"]
    end

    test "a failed prepare of a new conversation is retried, not replaced by a snapshot", %{
      db: db
    } do
      fake_harklight_agent!(
        """
        printf '%s\\n' "$*" >> "$0.calls"
        echo 'server returned HTTP 500: Some("internal_error") (request ID None)' >&2
        exit 1
        """,
        "0.2.4"
      )

      agent = System.find_executable("harklight-agent")
      start_supervised!({HarklightWakes, pending_opts(db)})
      assert eventually(fn -> length(pending_calls(agent)) > 2 end)
      assert Enum.uniq(pending_calls(agent)) == [pending_call(:prepare)]
    end

    test "an Agent that does not say its version holds back nothing and is asked again", %{
      db: db,
      session: session
    } do
      second = "7d737f62-bbd7-4c51-978d-f6ff5b4d8147"
      seed_completion_handle(db, session.session_key, second, "other")
      for h <- [@handle, second], do: :ok = HarklightWakes.capture_feed(db, h, 8, [], :live)

      fake_harklight_agent!("exit 9")
      agent = System.find_executable("harklight-agent")

      File.write!(agent, """
      #!/bin/sh
      printf '%s\\n' "$*" >> "$0.calls"
      if mkdir "$0.hung" 2>/dev/null; then exec sleep 60; fi
      if [ "$1" = --version ]; then
        if [ -e "$0.fail" ]; then exit 1; fi
        echo 'harklight-agent 0.2.4'; exit 0
      fi
      printf '%s\\n' '{"kind":"caught_up","rev":8}'
      exec sleep 60
      """)

      File.touch!(agent <> ".fail")
      start_supervised!({HarklightWakes, pending_opts(db)})

      assert eventually(
               fn -> Enum.count(pending_calls(agent), &(&1 == "--version")) > 3 end,
               2_000
             )

      assert Enum.uniq(pending_calls(agent)) == ["--version"]
      File.rm!(agent <> ".fail")

      # Either conversation may be the one whose question hangs.
      assert eventually(
               fn -> Enum.any?(pending_calls(agent), &(&1 =~ "--after 8 --on-expired exit")) end,
               2_000
             )
    end

    test "an older Agent starts a new conversation with a snapshot", %{db: db} do
      fake_harklight_agent!("""
      printf '%s\\n' "$*" >> "$0.calls"
      printf '%s\\n' '{"kind":"baseline","rev":5}' '{"kind":"baseline_complete","rev":5}'
      printf '%s\\n' '{"kind":"caught_up","rev":5}'
      exec sleep 60
      """)

      agent = System.find_executable("harklight-agent")
      start_supervised!({HarklightWakes, pending_opts(db)})

      assert eventually(fn ->
               DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[5]]}
             end)

      # The refused prepare is not logged by the stand-in, as a real one prints usage only.
      assert pending_calls(agent) == ["listen --follow --session #{@handle} --snapshot"]
      assert {:ok, []} = pending_row(db)
    end

    test "an unmapped item leaves a stopped pending read and checkpoint intact", %{db: db} do
      migrated_from_01!(db)
      enable_item_id_matching!(db)
      opened_under_02!(db)

      assert {:ok, _} =
               DB.query(
                 db,
                 "INSERT INTO harklight_pending_opens(handle,rev,token,stopped) VALUES(?1,30,'T1',1)",
                 [@handle]
               )

      agent = pending_agent!()
      start_supervised!({HarklightWakes, pending_opts(db)})
      choose_open(db)

      assert eventually(fn ->
               case DB.query(db, "SELECT lastError FROM harklight_wake_handles") do
                 {:ok, [[reason]]} when is_binary(reason) ->
                   reason =~ "harklight_item_id_unmapped"

                 _ ->
                   false
               end
             end)

      assert {:ok, [[30, "T1", 0, 1]]} = pending_row(db)
      assert {:ok, [[0]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
      assert {:ok, []} = DB.query(db, "SELECT eventId FROM harklight_wake_entries")
      assert pending_calls(agent) == []
    end

    test "a finished conversation is not opened", %{db: db} do
      migrated_from_01!(db)

      :ok =
        DB.execute(
          db,
          "INSERT INTO harklight_pending_opens(handle,rev,token) VALUES('#{@handle}',30,'T1')"
        )

      :ok = DB.execute(db, "UPDATE harklight_wake_handles SET state='complete'")
      agent = pending_agent!()
      start_supervised!({HarklightWakes, pending_opts(db)})
      HarklightWakes.activate(@handle)
      HarklightWakes.retry_command(db, %{params: %{handle: @handle}})
      refute eventually(fn -> File.exists?(agent <> ".calls") end, 30)
    end
  end

  defp record_stop!(db, table, last_error) do
    {:ok, _} =
      DB.query(db, "UPDATE harklight_wake_handles SET state='unavailable',lastError=?1", [
        last_error
      ])

    columns = if table == "harklight_feed_pauses", do: "handle,diagnostic", else: "handle"
    values = if table == "harklight_feed_pauses", do: "handle,'recorded'", else: "handle"

    :ok =
      DB.execute(
        db,
        "INSERT INTO #{table}(#{columns}) SELECT #{values} FROM harklight_wake_handles"
      )
  end

  defp handle_failed_with?(db, label) do
    case DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
           @handle
         ]) do
      {:ok, [["unavailable", error]]} when is_binary(error) ->
        error == label or String.starts_with?(error, label <> ": ")

      _ ->
        false
    end
  end

  defp await_handle_error(db, text, attempts \\ 100)
  defp await_handle_error(_db, _text, 0), do: flunk("controller did not record the failure")

  defp await_handle_error(db, text, attempts) do
    case DB.query(db, "SELECT lastError FROM harklight_wake_handles") do
      {:ok, [[error]]} when is_binary(error) ->
        if String.contains?(error, text),
          do: :ok,
          else: await_handle_error(db, text, attempts - 1)

      _ ->
        Process.sleep(10)
        await_handle_error(db, text, attempts - 1)
    end
  end

  test "a refused feed startup retains the CLI reason without its secret", %{db: db, call: call} do
    fake_harklight_agent!("""
    if [ "$1" = "listen" ]; then
      printf '%s\n' 'feed refused: token=feed-secret-canary' >&2
      exit 2
    fi
    exit 1
    """)

    assert %{state: "registered"} = HarklightWakes.register(db, call)
    start_supervised!({HarklightWakes, db: db, outage_notice_delay_ms: 0})

    assert eventually(fn -> handle_failed_with?(db, "listener_stopped") end)
    await_notice!(db)

    assert {:ok, [[prompt]]} =
             DB.query(db, "SELECT prompt FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ])

    assert prompt =~ "LISTEN failure:"
    assert prompt =~ "feed refused"
    assert prompt =~ "[REDACTED:secret_field]"
    refute prompt =~ "feed-secret-canary"
  end

  test "structured refusal output keeps only its safe reason field" do
    refusal =
      JSON.encode!(%{
        kind: "unsupported",
        reason: "route unavailable token=structured-secret-canary",
        payload: "structured-payload-canary"
      })

    assert "route unavailable token=[REDACTED:secret_field]" ==
             HarklightWakes.sanitize_refusal_output(refusal)

    assert is_nil(
             HarklightWakes.sanitize_refusal_output(
               JSON.encode!(%{kind: "event", entry: %{content: "event-payload-canary"}})
             )
           )
  end

  test "invalid bytes in refusal output do not change its failure classification", %{
    db: db,
    call: call
  } do
    fake_harklight_agent!("""
    if [ "$1" = "listen" ]; then
      printf 'origin refused \\377 token=invalid-byte-secret-canary\\n' >&2
      exit 17
    fi
    exit 0
    """)

    assert %{state: "registered"} = HarklightWakes.register(db, call)
    start_supervised!({HarklightWakes, db: db, outage_notice_delay_ms: 0})

    assert eventually(fn ->
             handle_failed_with?(db, "listener_stopped")
           end)

    assert eventually(fn ->
             match?(
               {:ok, [[@handle, _, _, id]]} when is_binary(id),
               Tightbeam.HarklightListenerOutage.pending(db)
             )
           end)

    assert {:ok, [[prompt]]} =
             DB.query(
               db,
               "SELECT prompt FROM wakes WHERE wakeId=?1",
               ["w_harklight_notice_recovery_" <> @handle]
             )

    assert String.valid?(prompt)
    assert prompt =~ "LISTEN attempt; exit status: 17"
    assert prompt =~ "origin refused"
    assert prompt =~ "[REDACTED:secret_field]"
    refute prompt =~ "invalid-byte-secret-canary"
  end

  test "listen stderr is reported without exposing captured event payloads", %{db: db, call: call} do
    event_line = v2_chat_line(1, "listen-payload-canary")

    fake_harklight_agent!("""
    if [ "$1" = "listen" ]; then
      printf '%s\\n' 'origin stream refused: token=listen-secret-canary' >&2
      printf '%s\\n' '#{event_line}'
      exit 9
    fi
    exit 0
    """)

    assert %{state: "registered"} = HarklightWakes.register(db, call)
    start_supervised!({HarklightWakes, db: db, outage_notice_delay_ms: 0})

    assert eventually(fn ->
             handle_failed_with?(db, "listener_stopped")
           end)

    assert eventually(fn ->
             match?(
               {:ok, [[@handle, _, _, id]]} when is_binary(id),
               Tightbeam.HarklightListenerOutage.pending(db)
             )
           end)

    assert {:ok, [[prompt]]} =
             DB.query(
               db,
               "SELECT prompt FROM wakes WHERE wakeId=?1",
               ["w_harklight_notice_recovery_" <> @handle]
             )

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_entries WHERE handle=?1", [
               @handle
             ])

    assert prompt =~ "failure:"
    assert prompt =~ "LISTEN failure:"
    assert prompt =~ "LISTEN attempt; exit status: 9"
    assert prompt =~ "origin stream refused"
    assert prompt =~ "[REDACTED:secret_field]"
    refute prompt =~ "listen-secret-canary"
    refute prompt =~ "listen-payload-canary"
  end

  test "a follow listener remains active through reconnect diagnostics and captures the resumed reply",
       %{db: db, call: call} do
    nonce = Tightbeam.Id.uuid4()
    started = Path.join(System.tmp_dir!(), "harklight-reconnect-#{nonce}.started")
    resume = Path.join(System.tmp_dir!(), "harklight-reconnect-#{nonce}.resume")
    event_line = v2_chat_line(1, "reply after server restart")

    on_exit(fn ->
      File.rm(started)
      File.rm(resume)
    end)

    fake_harklight_agent!("""
    if [ "$1" = "listen" ]; then
      printf '%s\\n' 'Harklight origin stream unavailable; retrying after disconnect' >&2
      printf '%s\n' '{"kind":"caught_up","rev":0}'
      touch '#{started}'
      while [ ! -e '#{resume}' ]; do sleep 0.01; done
      printf '%s\\n' '#{event_line}'
      exec sleep 600
    fi
    exit 0
    """)

    assert %{state: "registered"} = HarklightWakes.register(db, call)
    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn -> File.exists?(started) end)

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ])

    File.write!(resume, "server returned")

    assert eventually(fn ->
             DB.query(db, "SELECT count(*) FROM harklight_wake_entries WHERE handle=?1", [
               @handle
             ]) == {:ok, [[1]]}
           end)

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])

    assert {:ok, [[prompt]]} =
             DB.query(
               db,
               "SELECT w.prompt FROM harklight_wake_entries e JOIN wakes w ON w.wakeId=e.wakeId WHERE e.handle=?1 LIMIT 1",
               [@handle]
             )

    assert prompt =~ "reply after server restart"
  end

  test "a final unterminated listen refusal remains in the failure details", %{
    db: db,
    call: call
  } do
    fake_harklight_agent!("""
    if [ "$1" = "listen" ]; then
      printf '%s\\n' 'https://diagnostic.example/path Harklight origin stream unavailable; retrying after disconnect: prior cursor was accepted but no next event followed because the origin stream remained closed' >&2
      printf '%s\\n' 'Harklight origin stream unavailable; retrying after disconnect: message=the original event remains unavailable while the source continues trying to reconnect' >&2
      printf '%s' 'final refusal token=unterminated-secret-canary' >&2
      exit 19
    fi
    exit 0
    """)

    assert %{state: "registered"} = HarklightWakes.register(db, call)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        manager = start_supervised!({HarklightWakes, db: db, outage_notice_delay_ms: 0})

        assert eventually(fn ->
                 handle_failed_with?(db, "listener_stopped")
               end)

        # The worker persists the failure before sending it to the manager.
        # Keep capture open until the manager has logged and applied that result.
        assert eventually(fn ->
                 Map.has_key?(:sys.get_state(manager).failures, @handle)
               end)
      end)

    assert eventually(fn ->
             match?(
               {:ok, [[@handle, _, _, id]]} when is_binary(id),
               Tightbeam.HarklightListenerOutage.pending(db)
             )
           end)

    assert {:ok, [[prompt]]} =
             DB.query(
               db,
               "SELECT prompt FROM wakes WHERE wakeId=?1",
               ["w_harklight_notice_recovery_" <> @handle]
             )

    assert prompt =~ "LISTEN attempt; exit status: 19"
    assert prompt =~ "Harklight origin stream unavailable; retrying after disconnect"
    assert prompt =~ "[REDACTED:url]"
    assert prompt =~ "message=[REDACTED:content]"
    assert prompt =~ "final refusal"
    assert prompt =~ "[REDACTED:secret_field]"
    refute prompt =~ "unterminated-secret-canary"
    assert log =~ "final refusal"
    assert log =~ "[REDACTED:url]"
    assert log =~ "message=[REDACTED:content]"
    refute log =~ "unterminated-secret-canary"
  end

  test "invalid bytes in a structured event preserve the listener parse failure", %{
    db: db,
    call: call
  } do
    event_line = event(1, "discussion", "invalid-byte-event-canary")

    event_line =
      :binary.replace(
        event_line,
        "invalid-byte-event-canary",
        "bad" <> <<255>> <> "event-payload"
      )

    printf_format =
      event_line
      |> :binary.bin_to_list()
      |> Enum.map_join(fn byte -> "\\" <> Integer.to_string(byte, 8) end)

    fake_harklight_agent!("""
    if [ "$1" = "listen" ]; then
      printf '#{printf_format}\\n'
      exit 0
    fi
    exit 0
    """)

    assert %{state: "registered"} = HarklightWakes.register(db, call)
    start_supervised!({HarklightWakes, db: db, outage_notice_delay_ms: 0})

    assert eventually(fn ->
             handle_failed_with?(db, "invalid_listener_line")
           end)

    await_notice!(db)

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_entries WHERE handle=?1", [
               @handle
             ])

    assert {:ok, [[prompt]]} =
             DB.query(db, "SELECT prompt FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ])

    refute prompt =~ "invalid-byte-event-canary"
    refute prompt =~ "event-payload"
  end

  test "a failed attempt on an unavailable handle is logged without another owner wake", %{
    db: db,
    call: call
  } do
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    test_pid = self()

    initial_listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      :ok = GenServer.call(manager, {:finished, handle, "listener_stopped"})
      send(test_pid, :initial_failure_recorded)
    end

    start_supervised!(
      {HarklightWakes, db: db, listener: initial_listener, outage_notice_delay_ms: 0}
    )

    assert_receive :initial_failure_recorded, @manager_event_bound_ms

    assert eventually(fn ->
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ]) == {:ok, [[1]]}
           end)

    stop_supervised!(HarklightWakes)

    retry_listener = fn manager, handle, _vendor_id ->
      :ok =
        GenServer.call(
          manager,
          {
            :finished,
            handle,
            {:harklight_failure, "listener_stopped", "listen",
             "LISTEN restore attempt; exit status: 23; sanitized output: retry refused token=repeat-secret-canary"}
          },
          :infinity
        )

      send(test_pid, :restored_failure_recorded)
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        start_supervised!({HarklightWakes, db: db, listener: retry_listener})
        assert_receive :restored_failure_recorded, @manager_event_bound_ms
        Process.sleep(20)
      end)

    assert log =~ "Harklight listener failure"
    assert log =~ "LISTEN restore attempt; exit status: 23"
    assert log =~ "retry refused"
    assert log =~ "[REDACTED:secret_field]"
    refute log =~ "repeat-secret-canary"

    assert {:ok, [["unavailable", error]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])

    assert error =~ "listener_stopped: LISTEN restore attempt; exit status: 23"
    assert error =~ "retry refused"
    refute error =~ "repeat-secret-canary"

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM wakes WHERE wakeId=?1",
               ["w_harklight_notice_recovery_" <> @handle]
             )
  end

  test "an unavailable listen Port records a redacted launch failure", %{db: db, call: call} do
    fake_harklight_agent!("exit 2")

    assert %{state: "registered"} = HarklightWakes.register(db, call)
    missing = Path.join(System.tmp_dir!(), Tightbeam.Id.uuid4())

    start_supervised!(
      {HarklightWakes, db: db, child_opts: [cli_path: missing], outage_notice_delay_ms: 0}
    )

    assert eventually(fn ->
             handle_failed_with?(db, "listener_failed") and
               match?(
                 {:ok, [[@handle, _, _, id]]} when is_binary(id),
                 Tightbeam.HarklightListenerOutage.pending(db)
               )
           end)

    assert {:ok, [[prompt]]} =
             DB.query(db, "SELECT prompt FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ])

    assert prompt =~ "LISTEN failure:"
    assert prompt =~ "[REDACTED:structured output]"
  end

  for kind <- [:exec_refused, :agent_exit] do
    @child_start_outcome kind

    test "listener distinguishes #{kind} after port registration", %{db: db} do
      fake_harklight_agent!("exit 1")

      if @child_start_outcome == :exec_refused do
        agent = System.find_executable("harklight-agent")
        File.write!(agent, "#!#{agent}.missing\n")
      end

      manager = start_supervised!({HarklightWakes, db: db, sustain_retries: false})

      expected =
        if @child_start_outcome == :exec_refused, do: "listener_failed", else: "listener_stopped"

      await_manager_state(manager, fn state ->
        match?({:harklight_failure, ^expected, "listen", _}, state.failures[@handle]) or
          match?({:harklight_failure, {^expected, _}, "listen", _}, state.failures[@handle])
      end)

      assert {:ok, [[error]]} = DB.query(db, "SELECT lastError FROM harklight_wake_handles")
      assert String.starts_with?(error, expected <> ":")
    end

    test "managed command distinguishes #{kind} after port registration", %{db: db} do
      fake_harklight_agent!("exit 1")
      agent = System.find_executable("harklight-agent")

      if @child_start_outcome == :exec_refused do
        File.write!(agent, "#!#{agent}.missing\n")
      end

      parent = self()

      listener = fn manager, handle, _ ->
        result =
          try do
            {:exited, Tightbeam.HarklightChild.command({manager, handle, agent}, [])}
          rescue
            error in RuntimeError -> {:refused, Exception.message(error)}
          end

        send(parent, result)
        receive do: (:hold -> :ok)
      end

      start_supervised!({HarklightWakes, db: db, listener: listener})

      case @child_start_outcome do
        :exec_refused ->
          assert_receive {:refused, "Harklight child launch refused: " <> _},
                         @manager_event_bound_ms

        :agent_exit ->
          assert_receive {:exited, {"", 1}}, @manager_event_bound_ms
      end
    end
  end

  test "direct child open and collect preserve output and status and release the lock" do
    opts = Application.get_env(:tightbeam, :harklight_child_opts, [])
    shell = System.find_executable("sh")

    child =
      Task.async(fn ->
        {:ok, port, initial} =
          Tightbeam.HarklightAgent.open_feed(
            @handle,
            shell,
            ["-c", "printf 'child output'; exit 23"],
            opts
          )

        assert {"child output", 23} = Tightbeam.HarklightAgent.collect_feed(port, initial)
        Tightbeam.HarklightChild.await_stopped({:handle, @handle}, opts)
      end)

    assert :ok = Task.await(child, @manager_event_bound_ms)
  end

  @tag :tmp_dir
  test "a quiet listener consumes catch-up delivered with the startup acknowledgement", %{
    db: db,
    tmp_dir: tmp
  } do
    assert :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    fake_harklight_agent!("exit 2")
    helper = Path.join(tmp, "child")

    File.write!(helper, """
    #!/bin/sh
    printf '%s\n' 'TIGHTBEAM_CHILD_LOCKED'
    IFS= read -r control
    [ "$control" = continue ] || exit 0
    case "$*" in
      *--version*) printf '%s\n' 'TIGHTBEAM_CHILD_READY' 'harklight-agent 0.2.3'; exit 0 ;;
    esac
    printf '%s\n' 'TIGHTBEAM_CHILD_READY
    {"kind":"caught_up","rev":9}'
    IFS= read -r control
    """)

    File.chmod!(helper, 0o700)
    manager = start_supervised!({HarklightWakes, db: db, child_opts: [cli_path: helper]})

    await_manager_state(manager, fn state ->
      Map.has_key?(state.workers, @handle) and not MapSet.member?(state.starts_in_flight, @handle)
    end)

    assert {:ok, [[9]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
  end

  test "host movement keeps routing and retirement fences new captures without losing old wakes",
       %{
         db: db,
         call: call,
         session: session
       } do
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "first"))

    Org.set_host(db, session.session_key, "another-host")

    assert :ok = HarklightWakes.capture_line(db, @handle, event(2, "discussion", "later"))

    Org.set_host(db, session.session_key, Placement.local_host_name())

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        Org.personal_session_key("owner")
      ])

    Org.retire(db, session.session_key, "user:owner", 60_000)
    session_key = session.session_key

    assert {:error, "harklight_origin_unavailable"} =
             HarklightWakes.capture_line(db, @handle, event(3, "discussion", "after retirement"))

    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")

    assert {:ok, [[^session_key, "pending"], [^session_key, "pending"]]} =
             DB.query(db, "SELECT sessionKey,state FROM wakes WHERE wakeId LIKE ?1", [
               "w_harklight_" <> @handle <> "_%"
             ])
  end

  test "deliberate retirement marks a handle gone when no receiver remains", %{
    db: db,
    session: session
  } do
    calls = fake_harklight_session_end_agent!()
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_running, self()})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_running, worker}, @manager_event_bound_ms

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        Org.personal_session_key("owner")
      ])

    retired = Org.retire(db, session.session_key, "user:owner", 60_000)
    assert retired.state == "retired"
    :sys.get_state(HarklightWakes)

    assert eventually(fn ->
             File.read(calls) == {:ok, "session end --session #{@handle}\n"}
           end)

    assert {:ok, [["unavailable", "origin_unavailable"]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])

    refute Process.alive?(worker)
  end

  test "an ephemeral last actual follow receiver retires after the origin", %{
    db: db,
    call: call,
    main: main,
    session: session
  } do
    calls = fake_harklight_session_end_agent!()
    follower = follower_session(db, main, "agent:follower:retirement")

    assert {:ok, _} =
             DB.transaction(
               db,
               &Ephemeral.stamp_in_txn(&1, follower.session_key, main.session_key)
             )

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, follower, %{message_id: "request"}),
               runner: lifecycle_runner(db)
             )

    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_running, self()})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_running, worker}, @manager_event_bound_ms

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        Org.personal_session_key("owner")
      ])

    retired = Org.retire(db, session.session_key, "user:owner", 60_000)
    assert retired.state == "retired"
    :sys.get_state(HarklightWakes)

    assert Process.alive?(worker)

    assert :ok =
             HarklightWakes.capture_line(db, @handle, event(1, "discussion", "After retirement"))

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [follower.session_key])

    refute File.exists?(calls)

    assert {:ok, :ok} =
             DB.transaction(db, &Ephemeral.retire_in_txn(&1, follower.session_key))

    assert Org.get(db, follower.session_key).state == "retired"

    assert {:ok, [["retired", "open"]]} =
             DB.query(
               db,
               """
               SELECT s.state,f.state
               FROM sessions s JOIN harklight_wake_follows f ON f.sessionKey=s.sessionKey
               WHERE f.handle=?1 AND f.sessionKey=?2
               """,
               [@handle, follower.session_key]
             )

    :sys.get_state(HarklightWakes)

    assert eventually(fn ->
             File.read(calls) == {:ok, "session end --session #{@handle}\n"}
           end)

    assert {:ok, [["unavailable", "origin_unavailable"]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])

    assert eventually(fn -> not Process.alive?(worker) end)
  end

  test "queued retirement handoffs mark gone once for the last actual receiver", %{
    db: db,
    call: call,
    main: main,
    session: session
  } do
    calls = fake_harklight_session_end_agent!()
    follower = follower_session(db, main, "agent:follower:queued-retirement")

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, follower, %{message_id: "request"}),
               runner: lifecycle_runner(db)
             )

    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_running, self()})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_running, worker}, @manager_event_bound_ms

    :sys.suspend(HarklightWakes)

    try do
      {:ok, _} =
        DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
          Org.personal_session_key("owner")
        ])

      assert %{state: "retired"} = Org.retire(db, session.session_key, "user:owner", 60_000)
      assert %{state: "retired"} = Org.retire(db, follower.session_key, "user:owner", 60_000)
    after
      :sys.resume(HarklightWakes)
    end

    :sys.get_state(HarklightWakes)

    assert {:ok, [["retired", "open"]]} =
             DB.query(
               db,
               """
               SELECT s.state,f.state
               FROM sessions s JOIN harklight_wake_follows f ON f.sessionKey=s.sessionKey
               WHERE f.handle=?1 AND f.sessionKey=?2
               """,
               [@handle, follower.session_key]
             )

    assert eventually(fn ->
             File.read(calls) == {:ok, "session end --session #{@handle}\n"}
           end)

    Process.sleep(50)
    assert File.read(calls) == {:ok, "session end --session #{@handle}\n"}
    assert eventually(fn -> not Process.alive?(worker) end)
  end

  test "a live origin remains eligible after its follower retires", %{
    db: db,
    call: call,
    main: main,
    session: session
  } do
    calls = fake_harklight_session_end_agent!()
    follower = follower_session(db, main, "agent:follower:origin-live")

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, follower, %{message_id: "request"}),
               runner: lifecycle_runner(db)
             )

    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_running, self()})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_running, worker}, @manager_event_bound_ms

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        Org.personal_session_key("owner")
      ])

    retired_follower = Org.retire(db, follower.session_key, "user:owner", 60_000)
    assert retired_follower.state == "retired"
    :sys.get_state(HarklightWakes)

    assert Process.alive?(worker)

    assert {:ok, [["active", "retired", "open"]]} =
             DB.query(
               db,
               """
               SELECT h.state,s.state,f.state
               FROM harklight_wake_handles h
               JOIN harklight_wake_follows f ON f.handle=h.handle
               JOIN sessions s ON s.sessionKey=f.sessionKey
               WHERE h.handle=?1 AND f.sessionKey=?2
               """,
               [@handle, follower.session_key]
             )

    refute File.exists?(calls)

    retired_origin = Org.retire(db, session.session_key, "user:owner", 60_000)
    assert retired_origin.state == "retired"
    :sys.get_state(HarklightWakes)

    assert eventually(fn ->
             File.read(calls) == {:ok, "session end --session #{@handle}\n"}
           end)

    assert eventually(fn -> not Process.alive?(worker) end)
  end

  # Listener start first reads Harklight status through the Agent CLI, which
  # HarklightLifecycle bounds with a 5s read deadline, and starts the listener
  # on whatever that read yields. The start can therefore legitimately take as
  # long as that deadline plus the read task's shutdown grace; ExUnit's default
  # 1s assert_receive window is below the product's own bound. Wait for the, @manager_event_bound_ms
  # event itself and bound only a hang, using twice the product deadline.
  @listener_start_bound_ms 10_000

  test "another active follow receiver keeps a retired origin not-gone", %{
    db: db,
    call: call,
    main: main,
    session: session
  } do
    calls = fake_harklight_session_end_agent!()
    first_follower = follower_session(db, main, "agent:follower:first")
    last_follower = follower_session(db, main, "agent:follower:last")

    for follower <- [first_follower, last_follower] do
      assert %{outcome: "committed"} =
               follow_for_test(
                 db,
                 follow_call(call, follower, %{message_id: "request"}),
                 runner: lifecycle_runner(db)
               )
    end

    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_running, self()})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_running, worker}, @listener_start_bound_ms
    worker_down = Process.monitor(worker)

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        Org.personal_session_key("owner")
      ])

    retired_origin = Org.retire(db, session.session_key, "user:owner", 60_000)
    assert retired_origin.state == "retired"
    :sys.get_state(HarklightWakes)
    assert Process.alive?(worker)
    refute File.exists?(calls)

    retired_first = Org.retire(db, first_follower.session_key, "user:owner", 60_000)
    assert retired_first.state == "retired"
    :sys.get_state(HarklightWakes)
    assert Process.alive?(worker)

    assert {:ok, [["retired", "open"], ["active", "open"]]} =
             DB.query(
               db,
               """
               SELECT s.state,f.state
               FROM sessions s JOIN harklight_wake_follows f ON f.sessionKey=s.sessionKey
               WHERE f.handle=?1 ORDER BY f.sessionKey
               """,
               [@handle]
             )

    refute File.exists?(calls)

    retired_last = Org.retire(db, last_follower.session_key, "user:owner", 60_000)
    assert retired_last.state == "retired"
    :sys.get_state(HarklightWakes)

    # The gone call is a subprocess started outside the manager, so its output
    # file is the only observation of it; poll that against the same bound.
    assert eventually(
             fn -> File.read(calls) == {:ok, "session end --session #{@handle}\n"} end,
             div(@listener_start_bound_ms, 10)
           )

    assert_receive {:DOWN, ^worker_down, :process, ^worker, _reason}, @listener_start_bound_ms
  end

  test "a first failed snapshot does not end the remote session", %{db: db} do
    calls = fake_harklight_session_end_agent!()
    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn ->
             match?(
               {:ok, [["unavailable", _]]},
               DB.query(
                 db,
                 "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1",
                 [
                   @handle
                 ]
               )
             )
           end)

    output = File.read!(calls)
    assert output =~ "listen --follow --session #{@handle} --snapshot"
    refute output =~ "session end"
  end

  test "an interrupted filtered feed resumes within its budget without duplicate wakes", %{
    db: db,
    session: session
  } do
    calls = Path.join(System.tmp_dir!(), "running-outage-#{System.unique_integer([:positive])}")
    listen_count = calls <> ".listen"
    release = calls <> ".release"
    File.write!(calls, "")

    on_exit(fn ->
      Enum.each([calls, listen_count, release], &File.rm/1)
    end)

    handled = v2_chat_line(1, "captured before the outage")
    in_gap = v2_chat_line(2, "received during the outage")

    fake_harklight_agent!("""
    printf '%s\\n' "$*" >> '#{calls}'
    if [ "$1" = listen ]; then
      if [ -f '#{listen_count}' ]; then listen_attempt=$(cat '#{listen_count}'); else listen_attempt=0; fi
      listen_attempt=$((listen_attempt + 1))
      printf '%s\\n' "$listen_attempt" > '#{listen_count}'
      if [ "$listen_attempt" = 1 ]; then
        printf '%s\\n' '#{handled}'
        printf '%s\\n' 'server request via configured address localhost failed: connection lost' >&2
        exit 1
      fi
      printf '%s\\n' '#{handled}'
      printf '%s\\n' '#{in_gap}'
      printf '%s\\n' '#{in_gap}'
      printf '%s\\n' '{"kind":"caught_up","rev":2}'
      while [ ! -e '#{release}' ]; do sleep 0.01; done
      exit 0
    fi
    exit 2
    """)

    start_supervised!({HarklightWakes, db: db, retry_delays: [10, 20]})

    assert eventually(fn ->
             match?(
               {:ok, [[_wake_id]]},
               DB.query(
                 db,
                 "SELECT wakeId FROM harklight_wake_entries WHERE json_extract(rawLine, '$.data.entry_id')='entry-1'"
               )
             )
           end)

    assert {:ok, [[handled_wake]]} =
             DB.query(
               db,
               "SELECT wakeId FROM harklight_wake_entries WHERE json_extract(rawLine, '$.data.entry_id')='entry-1'"
             )

    turn = deliver_discussion_turn!(db, handled_wake, session.session_key)
    assert turn.prompt =~ "captured before the outage"

    assert eventually(fn ->
             match?(
               {:ok, [[_wake_id]]},
               DB.query(
                 db,
                 "SELECT wakeId FROM harklight_wake_entries WHERE json_extract(rawLine, '$.data.entry_id')='entry-2'"
               )
             ) and
               match?(
                 {:ok, [["active", nil]]},
                 DB.query(
                   db,
                   "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1",
                   [@handle]
                 )
               )
           end)

    assert {:ok, [["entry-1", 1], ["entry-2", 1]]} =
             DB.query(
               db,
               "SELECT json_extract(rawLine, '$.data.entry_id'),count(*) FROM harklight_wake_entries GROUP BY 1 ORDER BY 1"
             )

    assert {:ok, [[2]]} =
             DB.query(
               db,
               "SELECT count(*) FROM wakes WHERE wakeId LIKE ?1",
               ["w_harklight_" <> @handle <> "_%"]
             )

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ])

    commands = File.read!(calls) |> String.split("\n", trim: true)

    assert commands == [
             "listen --follow --session #{@handle} --snapshot",
             "listen --follow --session #{@handle} --after 1"
           ]
  end

  test "a retryable running-gateway failure notifies only after bounded recovery is exhausted",
       %{db: db} do
    gone_calls = fake_harklight_session_end_agent!()
    File.write!(gone_calls, "")
    parent = self()
    failures = :atomics.new(1, [])

    failure =
      {:harklight_failure, {"listener_stopped", "transport_error"}, "listen",
       ["origin request failed: simulated outage"]}

    listener = fn manager, handle, _vendor_id ->
      attempt = :atomics.add_get(failures, 1, 1)
      :ok = GenServer.call(manager, {:finished, handle, failure})
      send(parent, {:retryable_failure, attempt, self()})
      receive do: (:exit_worker -> :ok)
    end

    start_supervised!(
      {HarklightWakes, db: db, listener: listener, retry_delays: [20], sustain_retries: false}
    )

    assert_receive {:retryable_failure, 1, first_worker}, @manager_event_bound_ms

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ])

    send(first_worker, :exit_worker)
    assert_receive {:retryable_failure, 2, final_worker}, @manager_event_bound_ms

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ])

    send(final_worker, :exit_worker)

    assert eventually(fn ->
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ]) == {:ok, [[1]]}
           end)

    refute String.contains?(File.read(gone_calls) |> elem(1), "session end")

    assert {:ok, [["unavailable", error]]} =
             DB.query(
               db,
               "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1",
               [@handle]
             )

    assert error =~ "listener_stopped"
    refute_receive {:retryable_failure, 3, _worker}, 50
  end

  test "quiet restarts, baseline and duplicate frames keep a notified outage open", %{db: db} do
    parent = self()
    failure = {:harklight_failure, {"listener_stopped", "transport_error"}, "listen", nil}
    first = feed_chat(10, "request", "existing")
    :ok = HarklightWakes.capture_feed(db, @handle, 10, [first], :live)

    listener = fn manager, handle, _vendor ->
      send(parent, {:outage_worker, self()})

      receive do
        :fail ->
          :ok = GenServer.call(manager, {:finished, handle, failure})

        :catch_up ->
          :ok = GenServer.call(manager, {:feed_capture, handle, 10, [], :live})
          :ok = GenServer.call(manager, {:feed_ready, handle})
          send(parent, :caught_up)

          receive do
            :sse_failed ->
              :ok = GenServer.call(manager, {:finished, handle, failure})

            :fresh ->
              :ok = GenServer.call(manager, {:feed_capture, handle, 9, [first], :live})
              provisional = feed_chat(11, "request", "in-baseline")
              :ok = GenServer.call(manager, {:feed_capture, handle, 11, [provisional], :baseline})
              duplicate = %{first | "rev" => 12}
              :ok = GenServer.call(manager, {:feed_capture, handle, 12, [duplicate], :live})
              send(parent, :replayed)
              receive do: (:new_change -> :ok)
              fresh = feed_chat(13, "request", "fresh")
              :ok = GenServer.call(manager, {:feed_capture, handle, 13, [fresh], :live})
              send(parent, :captured)
              receive do: (:hold -> :ok)
          end
      end
    end

    opts = [db: db, listener: listener, retry_delays: [1], outage_notice_delay_ms: 0]
    start_supervised!({HarklightWakes, opts})
    assert_receive {:outage_worker, original}, @manager_event_bound_ms
    send(original, :fail)
    assert_receive {:outage_worker, second}, @manager_event_bound_ms
    send(second, :catch_up)
    assert_receive :caught_up, @manager_event_bound_ms

    assert eventually(fn ->
             match?(
               {:ok, [[@handle, _, _, notice]]} when is_binary(notice),
               Tightbeam.HarklightListenerOutage.pending(db)
             )
           end)

    assert {:ok, [[@handle, episode, started, notice]]} =
             Tightbeam.HarklightListenerOutage.pending(db)

    send(second, :sse_failed)
    assert_receive {:outage_worker, _}, @manager_event_bound_ms
    assert :ok = stop_supervised(HarklightWakes)
    start_supervised!({HarklightWakes, opts})
    assert_receive {:outage_worker, resumed}, @manager_event_bound_ms

    send(resumed, :catch_up)
    assert_receive :caught_up, @manager_event_bound_ms
    send(resumed, :fresh)
    assert_receive :replayed, @manager_event_bound_ms

    assert {:ok, [[@handle, ^episode, ^started, ^notice]]} =
             Tightbeam.HarklightListenerOutage.pending(db)

    assert {:ok, [[10]]} = DB.query(db, "SELECT checkpoint FROM harklight_listener_outages")

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM wakes WHERE wakeId LIKE 'w_harklight_notice_recovery_%'"
             )

    assert {:ok, []} =
             DB.query(db, "SELECT wakeId FROM wakes WHERE wakeId=?1", [
               "w_harklight_listening_" <> episode
             ])

    send(resumed, :new_change)
    assert_receive :captured, @manager_event_bound_ms
    assert {:ok, []} = Tightbeam.HarklightListenerOutage.pending(db)

    assert eventually(fn ->
             match?(
               {:ok, [_]},
               DB.query(db, "SELECT 1 FROM wakes WHERE wakeId=?1", [
                 "w_harklight_listening_" <> episode
               ])
             )
           end)

    assert {:ok, [[prompt]]} =
             DB.query(db, "SELECT prompt FROM wakes WHERE wakeId=?1", [
               "w_harklight_listening_" <> episode
             ])

    assert prompt =~ "Tightbeam is receiving Harklight updates again"
  end

  test "refused outage persistence keeps the original cause, time and checkpoint", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    :ok =
      DB.execute(db, """
      CREATE TRIGGER reject_outage BEFORE INSERT ON harklight_listener_outages
      BEGIN SELECT RAISE(ABORT, 'refuse outage intent'); END;
      """)

    parent = self()
    clock = :atomics.new(1, [])
    issued = System.system_time(:millisecond)
    :atomics.put(clock, 1, issued)

    listener = fn manager, handle, _vendor ->
      send(parent, {:feed, self()})

      receive do
        :drop -> :ok
        :fail -> :ok = GenServer.call(manager, {:finished, handle, "listener_stopped"})
      end
    end

    opts = [
      db: db,
      listener: listener,
      retry_delays: [1],
      outage_notice_delay_ms: 600_000,
      wall_now: fn -> :atomics.get(clock, 1) end
    ]

    manager = start_supervised!({HarklightWakes, opts})
    assert_receive {:feed, original}, @manager_event_bound_ms
    send(original, :drop)

    assert eventually(fn ->
             :sys.get_state(manager).pending_failures[@handle] ==
               {"listener_terminated", issued, true}
           end)

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")

    assert {:ok, []} = Tightbeam.HarklightListenerOutage.pending(db)

    assert {:ok, {"listener_terminated", ^issued, true}} =
             Tightbeam.HarklightFeedCustody.pending(:sys.get_state(manager).custody_dir, @handle)

    replacing = replace_feed_manager(manager)

    assert eventually(fn ->
             :sys.get_state(replacing).pending_failures[@handle] ==
               {"listener_terminated", issued, true}
           end)

    HarklightWakes.activate(@handle, true)
    refute_receive {:feed, _}, 350
    assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

    :atomics.put(clock, 1, issued + 600_000)
    :ok = DB.execute(db, "DROP TRIGGER reject_outage")
    assert_receive {:feed, retry}, @manager_event_bound_ms
    send(retry, :fail)

    assert eventually(fn ->
             match?(
               {:ok, [[@handle, _, ^issued, id]]} when is_binary(id),
               Tightbeam.HarklightListenerOutage.pending(db)
             )
           end)

    assert {:ok, [["listener_terminated", 8]]} =
             DB.query(db, "SELECT error,checkpoint FROM harklight_listener_outages")

    assert {:ok, [[@handle, episode, ^issued, notice]]} =
             Tightbeam.HarklightListenerOutage.pending(db)

    :ok = stop_supervised(HarklightWakes)
    start_supervised!({HarklightWakes, opts})
    assert_receive {:feed, replacement}, @manager_event_bound_ms
    send(replacement, :fail)
    assert_receive {:feed, _}, @manager_event_bound_ms

    assert {:ok, [[@handle, ^episode, ^issued, ^notice]]} =
             Tightbeam.HarklightListenerOutage.pending(db)

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM wakes WHERE wakeId LIKE 'w_harklight_notice_recovery_%'"
             )
  end

  for {name, table, exit_code, diagnostic, reason} <- [
        {"internal_error", "harklight_listener_outages", 1,
         ~s|listen: live updates paused: internal_error (Request-Id Some("original-request"))|,
         "original-request"},
        {"refusal", "harklight_listener_outages", 2,
         ~s|server returned HTTP 403: Some("forbidden") (request ID None)|, "feed_refused"},
        {"revocation", "harklight_feed_stops", 2, "agent feed closed: revoked",
         "identity_revoked"}
      ],
      local_store <- [:available, :refused] do
    @failure_table table
    @failure_exit exit_code
    @failure_diagnostic diagnostic
    @failure_reason reason
    @local_store local_store

    test "refused feed #{name} survives manager replacement with local store #{local_store}", %{
      db: db
    } do
      :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

      :ok =
        DB.execute(db, """
        CREATE TRIGGER reject_feed_failure BEFORE INSERT ON #{@failure_table}
        BEGIN SELECT RAISE(ABORT, 'refuse feed failure projection'); END;
        """)

      clock = :atomics.new(1, [])
      issued = System.system_time(:millisecond)
      :atomics.put(clock, 1, issued)
      custody = Path.join(System.tmp_dir!(), "#{db}-recovery-intent")
      on_exit(fn -> File.rm_rf(custody) end)

      if @local_store == :refused do
        # Let the first child start, then make the journal directory refuse
        # both writing and reading before the failure is observed.
        File.mkdir_p!(custody)
      end

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> "$0.calls"
      if [ ! -e "$0.resume" ]; then
        while [ ! -e "$0.fail" ]; do sleep 0.05; done
        printf '%s\n' '#{@failure_diagnostic}' >&2
        exit #{@failure_exit}
      fi
      [ "$*" = 'listen --follow --session #{@handle} --after 8' ] || exit 2
      printf '%s\n' '{"kind":"caught_up","rev":8}'
      exec sleep 30
      """)

      agent_path = System.find_executable("harklight-agent")
      calls = fn -> File.read!(agent_path <> ".calls") |> String.split("\n", trim: true) end

      opts = [
        db: db,
        feed_custody_dir: custody,
        retry_delays: [1],
        wall_now: fn -> :atomics.get(clock, 1) end
      ]

      manager = start_supervised!({HarklightWakes, opts})
      assert eventually(fn -> File.exists?(agent_path <> ".calls") end)

      if @local_store == :refused do
        File.rmdir!(custody)
        File.write!(custody, "fixture refusing custody directory")
      end

      File.touch!(agent_path <> ".fail")

      assert eventually(fn ->
               match?({_status, ^issued, true}, :sys.get_state(manager).pending_failures[@handle])
             end)

      expected = "listen --follow --session #{@handle} --after 8"
      assert calls.() == [expected]
      assert {:ok, []} = DB.query(db, "SELECT handle FROM #{@failure_table}")

      :atomics.put(clock, 1, issued + 600_000)

      refute eventually(
               fn ->
                 match?(
                   {_status, time, true} when time != issued,
                   :sys.get_state(manager).pending_failures[@handle]
                 )
               end,
               35
             )

      replacement = replace_feed_manager(manager)

      assert eventually(fn ->
               match?(
                 {_status, ^issued, true},
                 :sys.get_state(replacement).pending_failures[@handle]
               )
             end)

      HarklightWakes.activate(@handle, true)
      assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
      refute eventually(fn -> length(calls.()) > 1 end, 35)
      assert {:ok, []} = DB.query(db, "SELECT handle FROM #{@failure_table}")

      if @local_store == :refused, do: File.rm!(custody)
      :ok = DB.execute(db, "DROP TRIGGER reject_feed_failure")

      assert eventually(fn ->
               match?({:ok, [[@handle]]}, DB.query(db, "SELECT handle FROM #{@failure_table}"))
             end)

      if @failure_table == "harklight_feed_stops" do
        assert {:ok, [["unavailable", error, ^issued]]} =
                 DB.query(db, "SELECT state,lastError,updatedAt FROM harklight_wake_handles")

        assert error =~ @failure_reason
        assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

        HarklightWakes.activate(@handle, true)
        refute eventually(fn -> length(calls.()) > 1 end, 35)

        File.touch!(agent_path <> ".resume")

        assert %{counts: %{listening: 1}} =
                 HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

        assert calls.() == [expected, expected]
        assert {:ok, []} = DB.query(db, "SELECT handle FROM #{@failure_table}")
      else
        assert {:ok, [[^issued, outage]]} =
                 DB.query(db, "SELECT startedAt,diagnostic FROM harklight_listener_outages")

        assert outage =~ @failure_reason
        File.touch!(agent_path <> ".resume")

        assert eventually(fn ->
                 DB.query(db, "SELECT state,lastError FROM harklight_wake_handles") ==
                   {:ok, [["active", nil]]}
               end)

        assert Enum.uniq(calls.()) == [expected]
        assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
      end
    end
  end

  for {code, status, diagnostic, attempts} <- [
        {"feed_refused", 2, ~s|server returned HTTP 403: Some("forbidden") (request ID None)|, 2},
        {"unsupported_version", 5,
         ~s|server returned HTTP 404: Some("unsupported") (request ID None)|, 2},
        {"invalid_response", 1, "invalid agent snapshot", 2},
        {"transport_error", 1,
         "server request via configured address localhost failed: connection lost", 2}
      ] do
    @feed_code code
    @feed_status status
    @feed_diagnostic diagnostic
    @feed_attempts attempts
    test "first opening refusal #{@feed_code} uses #{@feed_attempts} bounded attempts", %{db: db} do
      path = Path.join(System.tmp_dir!(), "feed-calls-#{System.unique_integer([:positive])}")
      File.write!(path, "")
      on_exit(fn -> File.rm(path) end)

      fake_harklight_agent!("""
      printf '%s\n' "$*" >> '#{path}'
      printf '%s\n' '#{@feed_diagnostic}' >&2
      exit #{@feed_status}
      """)

      manager =
        start_supervised!({HarklightWakes, db: db, retry_delays: [1], sustain_retries: false})

      assert eventually(fn ->
               state = :sys.get_state(manager)
               calls = File.read!(path) |> String.split("\n", trim: true)

               state.workers == %{} and state.retry_timers == %{} and
                 length(calls) == @feed_attempts
             end)

      expected = "listen --follow --session #{@handle} --snapshot"

      assert File.read!(path) |> String.split("\n", trim: true) ==
               List.duplicate(expected, @feed_attempts)

      assert {:ok, [[error]]} = DB.query(db, "SELECT lastError FROM harklight_wake_handles")
      assert error =~ "reason_code=#{@feed_code}"

      :ok = stop_supervised(HarklightWakes)
      start_supervised!({HarklightWakes, db: db, retry_delays: [1]})

      assert eventually(fn ->
               File.read!(path) |> String.split("\n", trim: true) |> length() > @feed_attempts
             end)

      assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
    end
  end

  test "refused capture leaves the checkpoint and replays through the next real child", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 10, [], :live)

    :ok =
      DB.execute(db, """
      CREATE TRIGGER reject_feed_advance BEFORE UPDATE ON harklight_feed_checkpoints
      BEGIN SELECT RAISE(ABORT, 'refuse feed capture'); END;
      """)

    calls =
      Path.join(System.tmp_dir!(), "refused-feed-capture-#{System.unique_integer([:positive])}")

    File.write!(calls, "")
    on_exit(fn -> File.rm(calls) end)
    chat = JSON.encode!(feed_chat(11, "request", "replayed-after-refusal"))

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> '#{calls}'
    printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":11}'
    exec sleep 30
    """)

    start_supervised!({HarklightWakes, db: db, retry_delays: [750], retry_jitter: false})

    assert eventually(fn ->
             DB.query(db, "SELECT error,checkpoint FROM harklight_listener_outages") ==
               {:ok, [["capture_unavailable", 10]]}
           end)

    assert {:ok, [[10]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
    :ok = DB.execute(db, "DROP TRIGGER reject_feed_advance")

    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[11]]}
           end)

    assert {:ok, []} = Tightbeam.HarklightListenerOutage.pending(db)
    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")

    assert File.read!(calls) |> String.split("\n", trim: true) ==
             List.duplicate("listen --follow --session #{@handle} --after 10", 2)
  end

  test "a refused capture with an independently partial tail resumes once under a new launch", %{
    db: db
  } do
    :ok = HarklightWakes.capture_feed(db, @handle, 10, [], :live)

    :ok =
      DB.execute(db, """
      CREATE TRIGGER reject_feed_advance BEFORE UPDATE ON harklight_feed_checkpoints
      BEGIN SELECT RAISE(ABORT, 'refuse feed capture'); END;
      """)

    chat = JSON.encode!(feed_chat(11, "request", "refused-before-tail"))

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> "$0.calls"
    if [ -e "$0.resume" ]; then
      printf '%s\n' '#{chat}' '{"kind":"caught_up","rev":11}'
    else
      printf '%s\n' '{"kind":"caught_up","rev":10}'
      while [ ! -e "$0.fail" ]; do sleep 0.02; done
      printf '%s\n%s' '#{chat}' '{"kind":"message","data":'
    fi
    exec sleep 30
    """)

    # The initial caught-up marker writes no checkpoint because the rev is equal.
    agent = System.find_executable("harklight-agent")
    manager = start_supervised!({HarklightWakes, db: db, retry_delays: [20]})

    assert eventually(fn ->
             state = :sys.get_state(manager)
             Map.has_key?(state.ports, @handle) and MapSet.size(state.starts_in_flight) == 0
           end)

    token = :sys.get_state(manager).launch_owners[@handle]
    File.touch!(agent <> ".fail")

    assert eventually(fn ->
             match?(
               {:ok, [[@handle]]},
               DB.query(db, "SELECT handle FROM harklight_listener_outages")
             )
           end)

    assert {:ok, [[10]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
    File.touch!(agent <> ".resume")
    assert :ok = DB.execute(db, "DROP TRIGGER reject_feed_advance")

    assert eventually(fn ->
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") == {:ok, [[11]]}
           end)

    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
    assert {:ok, [[owner]]} = DB.query(db, "SELECT owner FROM harklight_feed_launches")
    refute owner == token
    expected = "listen --follow --session #{@handle} --after 10"

    assert agent
           |> Kernel.<>(".calls")
           |> File.read!()
           |> String.split("\n", trim: true)
           |> Enum.uniq() == [expected]
  end

  test "shared cooldown paces real filtered children and prioritizes an explicit retry", %{
    db: db,
    session: session
  } do
    second = "7d737f62-bbd7-4c51-978d-f6ff5b4d8147"
    third = "7d737f62-bbd7-4c51-978d-f6ff5b4d8148"
    seed_completion_handle(db, session.session_key, second, "other")
    seed_completion_handle(db, session.session_key, third, "third")

    calls = Path.join(System.tmp_dir!(), "paced-children-#{System.unique_integer([:positive])}")
    File.write!(calls, "")
    on_exit(fn -> File.rm(calls) end)

    fake_harklight_agent!("""
    handle="$4"
    printf '%s\n' "$handle" >> '#{calls}'
    count=$(grep -c "$handle" '#{calls}')
    if [ "$handle" != '#{third}' ] && [ "$count" -eq 1 ]; then
      printf '%s\n' 'server request via configured address localhost failed: connection lost' >&2
      exit 1
    fi
    printf '%s\n' '{"kind":"caught_up","rev":0}'
    while :; do sleep 1; done
    """)

    opts = [
      db: db,
      retry_delays: [5_000],
      retry_jitter: false,
      feed_start_spacing_ms: 250,
      feed_cooldown_threshold: 2,
      feed_cooldown_base_ms: 1_200
    ]

    manager = start_supervised!({HarklightWakes, opts})

    assert eventually(fn -> File.read!(calls) == @handle <> "\n" end)
    assert eventually(fn -> :sys.get_state(manager).cooldown_level == 1 end)
    assert File.read!(calls) |> String.split("\n", trim: true) == [@handle, second]

    retry = Task.async(fn -> GenServer.call(manager, {:retry_handle, @handle}, :infinity) end)

    assert eventually(fn ->
             match?([{@handle, :retry}, {^third, _}], :sys.get_state(manager).admission_queue)
           end)

    assert :in_progress = GenServer.call(manager, {:retry_handle, @handle})
    assert File.read!(calls) |> String.split("\n", trim: true) == [@handle, second]

    assert {:listening, %{}} = Task.await(retry, @manager_event_bound_ms)

    assert eventually(fn ->
             File.read!(calls) |> String.split("\n", trim: true) == [
               @handle,
               second,
               @handle,
               third
             ]
           end)

    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_listener_outages")

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM wakes WHERE wakeId LIKE 'w_harklight_notice_recovery_%'"
             )
  end

  test "explicit retry keeps its waiter while a preparation read is deferred", %{db: db} do
    :ok =
      DB.execute(
        db,
        "UPDATE harklight_wake_handles SET state='unavailable',lastError='listener_stopped: reason_code=identity_revoked'"
      )

    :ok =
      DB.execute(
        db,
        "INSERT INTO harklight_feed_stops(handle) SELECT handle FROM harklight_wake_handles"
      )

    proxy = start_supervised!({RefusingHarklightDB, {db, self()}})
    parent = self()

    listener = fn manager, handle, _vendor ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(parent, :ready_after_deferral)
      receive do: (:hold -> :ok)
    end

    manager = start_supervised!({HarklightWakes, db: proxy, listener: listener})
    prepare = "SELECT sessionKey,host,vendorSessionId,state"
    assert :ok = GenServer.call(proxy, {:refuse, prepare})
    first = Task.async(fn -> GenServer.call(manager, {:retry_handle, @handle}, :infinity) end)
    assert_receive {:refused_sql, ^prepare}, @manager_event_bound_ms

    assert eventually(fn ->
             state = :sys.get_state(manager)

             Map.has_key?(state.retry_waiters, @handle) and
               Map.has_key?(state.retry_timers, @handle)
           end)

    assert :in_progress = GenServer.call(manager, {:retry_handle, @handle})
    assert {:listening, %{}} = Task.await(first, @manager_event_bound_ms)
    assert_receive :ready_after_deferral, @manager_event_bound_ms
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
  end

  for disposition <- [:paused, :stopped] do
    @disposition disposition
    test "canceling a queued explicit retry revokes authorization for a #{@disposition} feed", %{
      db: db,
      session: session
    } do
      migrated_from_01!(db)
      :ok = DB.execute(db, "UPDATE harklight_wake_handles SET state='unavailable'")

      table =
        if @disposition == :paused do
          :ok =
            DB.execute(db, """
            INSERT INTO harklight_feed_pauses(handle,diagnostic)
            SELECT handle,'original pause' FROM harklight_wake_handles
            """)

          "harklight_feed_pauses"
        else
          :ok =
            DB.execute(db, """
            INSERT INTO harklight_feed_stops(handle) SELECT handle FROM harklight_wake_handles
            """)

          "harklight_feed_stops"
        end

      fake_harklight_session_end_agent!()
      parent = self()

      listener = fn manager, handle, _ ->
        :ok = GenServer.call(manager, {:feed_ready, handle})
        send(parent, :feed_open)
        receive do: (:hold -> :ok)
      end

      manager = start_supervised!({HarklightWakes, db: db, listener: listener})

      :sys.replace_state(
        manager,
        &%{&1 | cooldown_until: System.monotonic_time(:millisecond) + 60_000}
      )

      retry = Task.async(fn -> GenServer.call(manager, {:retry_handle, @handle}, :infinity) end)

      assert eventually(fn ->
               state = :sys.get_state(manager)
               state.admission_queue == [{@handle, :retry}] and state.workers == %{}
             end)

      set_origin_state!(db, session.session_key, "retired")

      assert {:failed, "listener receiver is no longer eligible", _} =
               Task.await(retry, @manager_event_bound_ms)

      state = :sys.get_state(manager)
      assert state.admission_queue == []
      refute Map.has_key?(state.retry_waiters, @handle)
      refute MapSet.member?(state.manual_starts, @handle)

      :sys.replace_state(manager, fn state ->
        {timer, _token} = state.admission_timer
        Process.cancel_timer(timer)
        %{state | cooldown_until: nil, admission_timer: nil}
      end)

      set_origin_state!(db, session.session_key, "active")
      HarklightWakes.activate(@handle, true)

      # Activation's own start attempt is checked asynchronously, and a retry is
      # answered as in progress until it ends. Wait for it to end, then show it
      # did not open the feed.
      await_manager_state(
        manager,
        &(&1.workers == %{} and &1.admission_queue == [] and is_nil(&1.admission_timer) and
            &1.gone_tasks == %{} and MapSet.size(&1.starts_in_flight) == 0 and
            not MapSet.member?(&1.deferred, @handle))
      )

      refute_received :feed_open
      assert {:ok, [[@handle]]} = DB.query(db, "SELECT handle FROM #{table}")

      assert {:listening, %{}} = GenServer.call(manager, {:retry_handle, @handle}, :infinity)
      assert_receive :feed_open, @manager_event_bound_ms
      assert {:ok, []} = DB.query(db, "SELECT handle FROM #{table}")
    end
  end

  defp replace_feed_manager(manager) do
    monitor = Process.monitor(manager)
    Process.exit(manager, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^manager, :killed}, @manager_event_bound_ms

    assert eventually(fn ->
             current = Process.whereis(HarklightWakes)
             is_pid(current) and current != manager
           end)

    Process.whereis(HarklightWakes)
  end

  test "with opt-in focus a live focus frame is ignored without a database write", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 5, [], :live)
    now = System.system_time(:millisecond)

    assert {:ok, [@handle, episode, ^now, nil]} =
             DB.transaction(db, fn txn ->
               Tightbeam.HarklightListenerOutage.start_in_txn(
                 txn,
                 @handle,
                 {"listener_terminated", nil, nil},
                 now
               )
             end)

    assert {:ok, :notified} =
             Tightbeam.HarklightListenerOutage.notify(db, @handle, episode, now, 0)

    gate = Path.join(System.tmp_dir!(), "ignored-focus-#{System.unique_integer([:positive])}")
    sent = gate <> ".sent"
    on_exit(fn -> File.rm(gate) && File.rm(sent) end)

    fake_harklight_agent!("""
    printf '%s\n' '{"kind":"caught_up","rev":5}'
    while [ ! -f '#{gate}' ]; do sleep 0.05; done
    printf '%s\n' '{"kind":"focus","data":{"focus":{}}}' '{"kind":"focus","data":{"focus":{}}}'
    : > '#{sent}'
    while :; do sleep 1; done
    """)

    proxy = start_supervised!({WatchedTransactionsDB, {db, self()}})
    manager = start_supervised!({HarklightWakes, db: proxy})

    assert eventually(fn ->
             state = :sys.get_state(manager)
             map_size(state.workers) == 1 and MapSet.size(state.starts_in_flight) == 0
           end)

    # The worker's last write after catching up records the feed active.
    assert eventually(fn ->
             DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [@handle]) ==
               {:ok, [["active"]]}
           end)

    [worker] = Map.values(:sys.get_state(manager).workers)
    :ok = GenServer.call(proxy, {:watch, worker})
    File.write!(gate, "")
    assert eventually(fn -> File.exists?(sent) end)

    # A focus frame on the old path finishes the outage within its spread
    # window; here it neither writes nor finishes it.
    refute_receive {:watched_transaction, ^worker}, 3_000
    assert Process.alive?(worker)
    assert :sys.get_state(manager).workers |> Map.values() == [worker]
    assert {:ok, [[@handle, ^episode, ^now, _]]} = Tightbeam.HarklightListenerOutage.pending(db)

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1", [
               "w_harklight_listening_" <> episode
             ])
  end

  test "with opt-in focus the steady timer still finishes a recovered outage", %{db: db} do
    :ok = HarklightWakes.capture_feed(db, @handle, 5, [], :live)
    now = System.system_time(:millisecond)

    assert {:ok, [@handle, episode, ^now, nil]} =
             DB.transaction(db, fn txn ->
               Tightbeam.HarklightListenerOutage.start_in_txn(
                 txn,
                 @handle,
                 {"listener_terminated", nil, nil},
                 now
               )
             end)

    assert {:ok, :notified} =
             Tightbeam.HarklightListenerOutage.notify(db, @handle, episode, now, 0)

    fake_harklight_agent!("""
    printf '%s\n' '{"kind":"caught_up","rev":5}' '{"kind":"focus","data":{"focus":{}}}'
    while :; do sleep 1; done
    """)

    start_supervised!({HarklightWakes, db: db, feed_steady_delay_ms: 200})

    assert eventually(fn -> Tightbeam.HarklightListenerOutage.pending(db) == {:ok, []} end)

    assert eventually(fn ->
             DB.query(db, "SELECT count(*) FROM wakes WHERE wakeId=?1", [
               "w_harklight_listening_" <> episode
             ]) == {:ok, [[1]]}
           end)
  end

  test "empty catch-up keeps counting consecutive failures", %{db: db} do
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_started, self()})
      receive do: (:drop -> :ok)
    end

    manager =
      start_supervised!(
        {HarklightWakes, db: db, listener: listener, retry_delays: [1, 1], sustain_retries: false}
      )

    for _ <- 1..3 do
      assert_receive {:listener_started, worker}, @manager_event_bound_ms
      send(worker, :drop)
    end

    assert eventually(fn ->
             state = :sys.get_state(manager)
             state.workers == %{} and state.retry_timers == %{}
           end)

    refute_receive {:listener_started, _}, 50
  end

  test "an ineligible local origin is gone and later eligibility can attach again", %{
    db: db,
    session: session
  } do
    calls = fake_harklight_session_end_agent!()
    set_origin_state!(db, session.session_key, "retired")
    parent = self()

    listener = fn manager, handle, _ ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(parent, :reattached)

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})

    assert eventually(fn ->
             File.exists?(calls) and
               File.read!(calls) =~ "session end --session #{@handle}"
           end)

    refute_receive :reattached, 30
    set_origin_state!(db, session.session_key, "active")
    assert_receive :reattached, @manager_event_bound_ms

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles")
  end

  test "manual retry resolves an answered message to its mixed unanswered handle", %{db: db} do
    parent = self()

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_wake_requests(senderId,messageId,handle) VALUES('sender','sibling',?1)",
               [@handle]
             )

    answer = completion_event(@handle, 1, "request", "terminal", "person")
    assert :ok = HarklightWakes.capture_line(db, @handle, JSON.encode!(answer))

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1",
               [@handle]
             )

    listener = fn manager, handle, _vendor ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(parent, {:retry_listener_started, self()})

      receive do
        :hold -> :ok
      end
    end

    manager =
      start_supervised!({HarklightWakes, db: db, listener: listener, retry_delays: [1]})

    await_manager_state(manager, &is_nil(&1.restore_task))

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='unavailable',lastError='previous failure' WHERE handle=?1",
               [@handle]
             )

    result = HarklightWakes.retry_command(db, %{params: %{message_id: "request"}})
    assert_receive {:retry_listener_started, listener_pid}, @manager_event_bound_ms

    assert %{selector: "message", counts: %{listening: 1}, results: [handle_result]} = result
    assert handle_result.outcome == "listening"
    assert handle_result.selected_message == %{message_id: "request", state: "answered"}
    assert Enum.find(handle_result.messages, &(&1.message_id == "request")).state == "answered"
    assert Enum.find(handle_result.messages, &(&1.message_id == "sibling")).state == "waiting"
    assert handle_result.started_for.waiting_messages == ["sibling"]

    repeated = HarklightWakes.retry_command(db, %{params: %{message_id: "request"}})

    assert %{
             counts: %{not_failed: 1},
             results: [
               %{
                 outcome: "not_failed",
                 state: "active",
                 selected_message: %{message_id: "request", state: "answered"}
               }
             ]
           } = repeated

    assert Process.alive?(listener_pid)
  end

  test "manual retry reads saved sends after a listener restart with a pending change", %{
    db: db,
    call: call,
    session: session
  } do
    parent = self()
    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    # A saved change operation from an earlier release has a list-shaped request.
    # Main no longer creates one, but retry must still read its persisted state.
    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_send_operations(opId,sessionKey,host,payload,state,createdAt,updatedAt) VALUES(?1,?2,?3,?4,?5,1,1)",
               [
                 Tightbeam.Id.uuid4(),
                 call.session_key,
                 Placement.local_host_name(),
                 JSON.encode!(%{
                   "operation_kind" => "change",
                   "request" => ["--message", "request"]
                 }),
                 "pending"
               ]
             )

    listener = fn manager, handle, _vendor ->
      attempt = Agent.get_and_update(attempts, fn count -> {count + 1, count + 1} end)

      case attempt do
        2 ->
          :ok = GenServer.call(manager, {:finished, handle, "scripted_feed_failure"})
          send(parent, :restart_feed_failed)

        _ ->
          :ok = GenServer.call(manager, {:feed_ready, handle})
          send(parent, {:listener_started, attempt, self()})
          receive do: (:hold -> :ok)
      end
    end

    opts = [
      db: db,
      listener: listener,
      retry_delays: []
    ]

    start_supervised!({HarklightWakes, opts})
    assert_receive {:listener_started, 1, first_listener}, @manager_event_bound_ms
    first_ref = Process.monitor(first_listener)
    :ok = stop_supervised(HarklightWakes)

    assert_receive {:DOWN, ^first_ref, :process, ^first_listener, :shutdown},
                   @manager_event_bound_ms

    start_supervised!({HarklightWakes, opts})
    assert_receive :restart_feed_failed, @manager_event_bound_ms

    assert {:ok, [["unavailable"]]} =
             DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [@handle])

    assert %{counts: %{listening: 1}, results: [%{outcome: "listening"}]} =
             HarklightWakes.retry_command(db, %{params: %{message_id: "request"}})

    assert_receive {:listener_started, 3, _retry_listener}, @manager_event_bound_ms
    reply = event(1, "discussion", "same-origin reply after retry")
    assert :ok = HarklightWakes.capture_line(db, @handle, reply)
    assert :ok = HarklightWakes.capture_line(db, @handle, reply)
    origin = session.session_key

    assert {:ok, [[^origin, prompt]]} =
             DB.query(
               db,
               "SELECT d.sessionKey,w.prompt FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId WHERE d.handle=?1 AND d.eventId='1'",
               [@handle]
             )

    assert prompt =~ "same-origin reply after retry"
  end

  test "retry state-read failure names the handle, read, and database reason", %{
    db: db,
    session: session
  } do
    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_send_operations(opId,sessionKey,host,payload,state,createdAt,updatedAt) VALUES(?1,?2,?3,'not-json','pending',1,1)",
               [Tightbeam.Id.uuid4(), session.session_key, Placement.local_host_name()]
             )

    assert %{code: "harklight_retry_state_unavailable", message: message} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    assert message =~ @handle
    assert message =~ "pending sends"
    assert message =~ "malformed JSON"
  end

  test "manual retry advances a scheduled automatic recovery", %{db: db} do
    parent = self()
    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    listener = fn manager, handle, _vendor ->
      attempt = Agent.get_and_update(attempts, fn current -> {current, current + 1} end)
      send(parent, {:recovery_listener_started, attempt})

      if attempt == 0 do
        :ok = GenServer.call(manager, {:finished, handle, "listener_stopped"})
      else
        :ok = GenServer.call(manager, {:feed_ready, handle})
        send(parent, :recovery_feed_ready)
        receive do: (:hold -> :ok)
      end
    end

    manager =
      start_supervised!({HarklightWakes, db: db, listener: listener, retry_delays: [5_000]})

    assert_receive {:recovery_listener_started, 0}, @manager_event_bound_ms
    assert eventually(fn -> Map.has_key?(:sys.get_state(manager).retry_timers, @handle) end)

    assert %{counts: %{listening: 1}, results: [%{outcome: "listening"}]} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    assert :sys.get_state(manager).retry_timers == %{}
    assert_receive {:recovery_listener_started, 1}, @manager_event_bound_ms
    assert_receive :recovery_feed_ready, @manager_event_bound_ms

    assert %{counts: %{not_failed: 1}, results: [%{outcome: "not_failed", state: "active"}]} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})
  end

  test "retry rejects invalid targets without reading Harklight", %{db: db} do
    parent = self()

    runner = fn _args ->
      send(parent, :unexpected_harklight_contact)
      {"{}", 0}
    end

    assert %{code: "invalid_harklight_retry_selector"} =
             HarklightWakes.retry_command(db, %{params: %{}})

    assert %{code: "invalid_harklight_retry_selector"} =
             HarklightWakes.retry_command(db, %{params: %{all: true, handle: @handle}})

    assert %{code: "harklight_message_unknown"} =
             HarklightWakes.retry_command(db, %{params: %{message_id: "unknown-message"}})

    assert %{code: "harklight_handle_unknown"} =
             HarklightWakes.retry_command(db, %{params: %{handle: "unknown-handle"}})

    assert {:ok, _} =
             DB.query(db, "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1", [
               @handle
             ])

    start_supervised!({HarklightWakes, db: db, send_runner: runner})

    await_manager_state(HarklightWakes, &is_nil(&1.restore_task))

    assert %{
             results: [],
             counts: %{failed: 0, in_progress: 0, listening: 0, not_failed: 0, skipped_closed: 0}
           } =
             HarklightWakes.retry_command(db, %{params: %{all: true}})

    refute_receive :unexpected_harklight_contact, 0
  end

  test "retry reports a listening or complete handle as not failed without another start", %{
    db: db
  } do
    parent = self()

    listener = fn manager, handle, _vendor ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(parent, {:listening, self()})
      receive do: (:hold -> :ok)
    end

    manager = start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listening, listener_pid}, @manager_event_bound_ms

    await_manager_state(manager, &is_nil(&1.restore_task))

    assert %{counts: %{not_failed: 1}, results: [%{outcome: "not_failed", state: "active"}]} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    assert %{selector: "all", results: []} =
             HarklightWakes.retry_command(db, %{params: %{all: true}})

    assert {:ok, _} =
             DB.query(db, "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1", [
               @handle
             ])

    assert %{counts: %{not_failed: 1}, results: [%{outcome: "not_failed", state: "complete"}]} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    refute_receive {:listening, _}, 0
    assert :sys.get_state(manager).workers == %{@handle => listener_pid}
  end

  test "retry restarts an active handle that has no listener", %{db: db} do
    parent = self()

    listener = fn manager, handle, _vendor ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(parent, {:listening, self()})
      receive do: (:hold -> :ok)
    end

    assert {:ok, _} =
             DB.query(db, "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1", [
               @handle
             ])

    manager =
      start_supervised!({HarklightWakes, db: db, listener: listener, retry_delays: []})

    await_manager_state(manager, &is_nil(&1.restore_task))

    # The row looks healthy, but its listener ended before recording a failure.
    assert {:ok, _} =
             DB.query(db, "UPDATE harklight_wake_handles SET state='active' WHERE handle=?1", [
               @handle
             ])

    assert :sys.get_state(manager).workers == %{}

    assert %{selector: "all", counts: %{listening: 1}, results: [%{outcome: "listening"}]} =
             HarklightWakes.retry_command(db, %{params: %{all: true}})

    assert_receive {:listening, listener_pid}, @manager_event_bound_ms
    assert :sys.get_state(manager).workers == %{@handle => listener_pid}

    assert %{counts: %{not_failed: 1}, results: [%{outcome: "not_failed", state: "active"}]} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    refute_receive {:listening, _}, 50
  end

  test "a bulk retry reports the listener that starts after target selection", %{db: db} do
    parent = self()

    listener = fn manager, handle, _vendor ->
      send(parent, {:starting, self()})

      receive do
        :catch_up -> :ok = GenServer.call(manager, {:feed_ready, handle}, @manager_event_bound_ms)
      end

      receive do: (:hold -> :ok)
    end

    assert {:ok, _} =
             DB.query(db, "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1", [
               @handle
             ])

    manager = start_supervised!({HarklightWakes, db: db, listener: listener})
    await_manager_state(manager, &is_nil(&1.restore_task))

    assert {:ok, _} =
             DB.query(db, "UPDATE harklight_wake_handles SET state='active' WHERE handle=?1", [
               @handle
             ])

    proxy = start_supervised!({BlockedRetryMessagesDB, {db, self()}})
    retry = Task.async(fn -> HarklightWakes.retry_command(proxy, %{params: %{all: true}}) end)
    assert_receive :retry_messages_blocked, @manager_event_bound_ms

    HarklightWakes.activate(@handle, false)
    assert_receive {:starting, listener_pid}, @manager_event_bound_ms
    :ok = GenServer.call(proxy, :release, @manager_event_bound_ms)

    await_manager_state(manager, &Map.has_key?(&1.retry_waiters, @handle))
    send(listener_pid, :catch_up)

    assert %{counts: %{listening: 1}, results: [%{outcome: "listening"}]} =
             Task.await(retry, @manager_event_bound_ms)

    assert :sys.get_state(manager, @manager_event_bound_ms).workers == %{@handle => listener_pid}
    refute_received {:starting, _}
  end

  for {obstruction, description} <- [
        terminal_intent: "finds a saved terminal intent",
        preparation_refused: "cannot read listener preparation"
      ] do
    @bulk_obstruction obstruction

    test "a bulk retry settles when startup #{description}", %{db: db} do
      parent = self()

      listener = fn _, _, _ ->
        send(parent, :listener_launched)
        receive do: (:hold -> :ok)
      end

      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1",
                 [
                   @handle
                 ]
               )

      proxy = start_supervised!({BlockedRetryMessagesDB, {db, self()}})
      manager = start_supervised!({HarklightWakes, db: proxy, listener: listener})
      state = await_manager_state(manager, &is_nil(&1.restore_task))

      assert {:ok, _} =
               DB.query(db, "UPDATE harklight_wake_handles SET state='active' WHERE handle=?1", [
                 @handle
               ])

      retry = Task.async(fn -> HarklightWakes.retry_command(proxy, %{params: %{all: true}}) end)
      assert_receive :retry_messages_blocked, @manager_event_bound_ms

      case @bulk_obstruction do
        :terminal_intent ->
          terminal =
            {:harklight_failure, {"listener_stopped", "identity_revoked"}, "listen", "revoked"}

          HarklightFeedCustody.remember(state.custody_dir, @handle, {terminal, 123, true})
          :ok = HarklightFeedCustody.retry_write(state.custody_dir, @handle)

        :preparation_refused ->
          :ok = GenServer.call(proxy, {:refuse_preparation, true}, @manager_event_bound_ms)
      end

      # Queue admission and the bulk retry ahead of the worker's preparation reply.
      retry_pid = retry.pid
      1 = :erlang.trace(retry_pid, true, [:send])
      :ok = :sys.suspend(manager, @manager_event_bound_ms)

      try do
        HarklightWakes.activate(@handle, false)
        :ok = GenServer.call(proxy, :release, @manager_event_bound_ms)

        assert_receive {:trace, ^retry_pid, :send,
                        {:"$gen_call", _, {:retry_unlistened, @handle}}, _},
                       @manager_event_bound_ms
      after
        :ok = :sys.resume(manager, @manager_event_bound_ms)
      end

      assert %{counts: %{failed: 1}, results: [%{reason: reason}]} =
               Task.await(retry, @manager_event_bound_ms)

      refute Map.has_key?(:sys.get_state(manager, @manager_event_bound_ms).retry_waiters, @handle)
      refute_received :listener_launched

      case @bulk_obstruction do
        :terminal_intent ->
          assert reason =~ "identity_revoked"
          assert {:ok, [[@handle]]} = DB.query(db, "SELECT handle FROM harklight_feed_stops")

        :preparation_refused ->
          assert reason == "listener start failed without a recorded reason"
          :ok = GenServer.call(proxy, {:refuse_preparation, false}, @manager_event_bound_ms)
          assert_receive :listener_launched, @manager_event_bound_ms
      end
    end
  end

  test "repeated same-ID loads and lane starts keep one filtered feed", %{
    db: db,
    session: session
  } do
    path = Path.join(System.tmp_dir!(), "same-pointer-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(path) end)

    fake_harklight_agent!("""
    printf '%s\\n' "$*" >> '#{path}'
    if [ "$1" = listen ]; then
      printf '%s\\n' '{"kind":"caught_up","rev":9}'
      exec sleep 300
    fi
    """)

    calls = fn -> File.read!(path) |> String.split("\n", trim: true) end
    listen_count = fn -> Enum.count(calls.(), &String.starts_with?(&1, "listen ")) end

    Org.append_pointer(db, session.session_key, "vendor-original", "created")
    manager = start_supervised!({HarklightWakes, db: db})

    assert eventually(fn -> File.exists?(path) and listen_count.() == 1 end)
    assert is_port(:sys.get_state(manager).ports[@handle])
    worker = :sys.get_state(manager).workers[@handle]

    for _ <- 1..5 do
      Org.append_pointer(db, session.session_key, "vendor-original", "loaded")
      GenServer.cast(manager, {:origin_ready, session.session_key})
      # The synchronous round trip drains the preceding pointer handoff and
      # origin_ready cast before checking that neither replaced the worker.
      assert :sys.get_state(manager).workers[@handle] == worker
    end

    assert listen_count.() == 1
    assert length(Org.pointer_chain(db, session.session_key)) == 6

    Org.append_pointer(db, session.session_key, "vendor-replacement", "fallback")

    assert eventually(fn ->
             state = :sys.get_state(manager)
             is_port(state.ports[@handle]) and state.workers[@handle] != worker
           end)

    assert eventually(fn -> listen_count.() == 2 end)

    assert calls.() == [
             "listen --follow --session #{@handle} --snapshot",
             "listen --follow --session #{@handle} --after 9"
           ]
  end

  test "an overloaded listener-state write keeps the feed and delivers the waiting entry once",
       %{db: db, session: session} do
    path = Path.join(System.tmp_dir!(), "state-write-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(path) end)
    waiting = JSON.encode!(feed_chat(1, "request", "entry-1"))

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> '#{path}'
    if [ "$1" = listen ]; then
      printf '%s\n' '#{waiting}' '{"kind":"caught_up","rev":1}'
      exec sleep 300
    fi
    exit 2
    """)

    proxy = start_supervised!({FeedStateOverloadDB, {db, self(), 3}})

    manager =
      start_supervised!({HarklightWakes, db: proxy, feed_state_retry_delays: [10, 20]})

    for _ <- 1..3, do: assert_receive(:feed_state_refused, @manager_event_bound_ms)

    assert eventually(fn ->
             DB.query(db, "SELECT COUNT(*) FROM harklight_wake_deliveries") == {:ok, [[1]]}
           end)

    assert {:ok, [[@handle, event_id, session_key]]} =
             DB.query(db, "SELECT handle,eventId,sessionKey FROM harklight_wake_deliveries")

    assert String.starts_with?(event_id, "v2_")
    assert session_key == session.session_key

    # The untested-Agent notice to Main is a separate wake, sent on its own.
    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE wakeId NOT LIKE 'w_harklight_agent_untested_%'"
             )

    assert eventually(fn ->
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ]) == {:ok, [["active", nil]]}
           end)

    assert {:ok, []} =
             DB.query(db, "SELECT wakeId FROM wakes WHERE wakeId=?1", [
               "w_harklight_notice_recovery_" <> @handle
             ])

    calls = File.read!(path) |> String.split("\n", trim: true)
    assert calls == ["listen --follow --session #{@handle} --snapshot"]

    state = :sys.get_state(manager)
    assert Map.has_key?(state.workers, @handle)
    refute Map.has_key?(state.failures, @handle)
    assert is_port(state.ports[@handle])
  end

  test "manual retry reports an in-flight startup without starting a second listener", %{db: db} do
    parent = self()

    listener = fn _manager, _handle, _vendor ->
      send(parent, {:startup_listener_started, self()})
      receive do: (:hold -> :ok)
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:startup_listener_started, listener_pid}, @manager_event_bound_ms

    assert %{counts: %{in_progress: 1}, results: [%{outcome: "in_progress"}]} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    refute_receive {:startup_listener_started, _}, 0
    assert Process.alive?(listener_pid)
  end

  test "manual retry resumes a failed filtered feed from its saved checkpoint", %{db: db} do
    path = Path.join(System.tmp_dir!(), "retry-feed-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(path) end)

    fake_harklight_agent!("""
    printf '%s\n' "$*" >> '#{path}'
    if [ "$*" = "listen --follow --session #{@handle} --after 7" ]; then
      printf '%s\n' '{"kind":"caught_up","rev":9}'
      exec sleep 300
    fi
    exit 2
    """)

    assert :ok = HarklightWakes.capture_feed(db, @handle, 7, [], :live)

    assert {:ok, _} =
             DB.query(db, "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1", [
               @handle
             ])

    manager = start_supervised!({HarklightWakes, db: db, retry_delays: []})
    await_manager_state(manager, &is_nil(&1.restore_task))
    assert :sys.get_state(manager).workers == %{}

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='unavailable' WHERE handle=?1",
               [@handle]
             )

    assert %{counts: %{listening: 1}, results: [%{outcome: "listening"}]} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    assert {:ok, [[9]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")
    assert File.read!(path) == "listen --follow --session #{@handle} --after 7\n"
  end

  test "manual retry reports its recorded failure without scheduling another start", %{db: db} do
    parent = self()

    assert {:ok, _} =
             DB.query(db, "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1", [
               @handle
             ])

    listener = fn manager, handle, _vendor ->
      :ok = GenServer.call(manager, {:finished, handle, "scripted_feed_failure"})
      send(parent, :retry_listener_failed)
    end

    manager =
      start_supervised!({HarklightWakes, db: db, listener: listener, retry_delays: []})

    # An empty mailbox does not mean the asynchronous restore read has finished.
    # Keep the row complete until restore settles, so only manual retry starts it.
    await_manager_state(manager, &is_nil(&1.restore_task))

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET state='unavailable',lastError='previous failure' WHERE handle=?1",
               [@handle]
             )

    result = HarklightWakes.retry_command(db, %{params: %{handle: @handle}})
    assert_receive :retry_listener_failed, @manager_event_bound_ms
    assert %{selector: "session", counts: %{failed: 1}, results: [handle_result]} = result
    assert handle_result.outcome == "failed"
    assert handle_result.reason == "scripted_feed_failure"

    await_manager_state(manager, fn state ->
      state.workers == %{} and state.retry_timers == %{} and state.gone_tasks == %{}
    end)

    assert :sys.get_state(manager).manual_starts == MapSet.new()
    refute_received :retry_listener_failed

    assert {:ok, [["unavailable", "scripted_feed_failure"]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])
  end

  test "ordinary worker death restores the same handle after DOWN", %{db: db} do
    test_pid = self()

    listener = fn manager, handle, vendor ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:started, self(), handle, vendor})

      receive do
        :fail -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener, retry_delays: [1]})
    assert_receive {:started, old, @handle, vendor}, @manager_event_bound_ms
    ref = Process.monitor(old)
    send(old, :fail)
    assert_receive {:DOWN, ^ref, :process, ^old, :normal}, @manager_event_bound_ms
    assert_receive {:started, new, @handle, ^vendor}, @manager_event_bound_ms
    refute new == old

    assert {:ok, [["active", nil]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])
  end

  test "retry exhaustion leaves availability to the feed and allows later activation", %{db: db} do
    calls = fake_harklight_session_end_agent!()
    parent = self()

    listener = fn manager, handle, _vendor ->
      send(parent, :attempt)
      GenServer.call(manager, {:finished, handle, "listener_stopped"})
    end

    start_supervised!(
      {HarklightWakes, db: db, listener: listener, retry_delays: [1], sustain_retries: false}
    )

    assert_receive :attempt, @manager_event_bound_ms
    assert_receive :attempt, @manager_event_bound_ms
    refute_receive :attempt, 30
    refute File.exists?(calls)

    # An activation while the last worker is winding down is not a later one.
    assert eventually(fn -> :sys.get_state(HarklightWakes).workers == %{} end)
    HarklightWakes.activate(@handle)
    assert_receive :attempt, @manager_event_bound_ms
  end

  test "an irrecoverable feed refusal is recorded without ending the session", %{db: db} do
    calls = fake_harklight_session_end_agent!()
    parent = self()

    listener = fn manager, handle, _vendor ->
      send(parent, :attempt)

      GenServer.call(
        manager,
        {:finished, handle,
         {:harklight_failure, {"listener_stopped", "forbidden"}, "listen", nil}}
      )
    end

    start_supervised!({HarklightWakes, db: db, listener: listener, retry_delays: [1]})
    assert_receive :attempt, @manager_event_bound_ms

    assert eventually(fn ->
             case DB.query(db, "SELECT lastError FROM harklight_wake_handles WHERE handle=?1", [
                    @handle
                  ]) do
               {:ok, [[error]]} when is_binary(error) -> error =~ "reason_code=forbidden"
               _ -> false
             end
           end)

    refute_receive :attempt, 30
    refute File.exists?(calls)
  end

  test "a failed gone command leaves retirement nonblocking", %{db: db, session: session} do
    calls = fake_harklight_session_end_agent!(17, wait_for_session_end: true)
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_running, self()})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_running, _worker}, @manager_event_bound_ms

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        Org.personal_session_key("owner")
      ])

    retired = Org.retire(db, session.session_key, "user:owner", 60_000)
    assert retired.state == "retired"
    :sys.get_state(HarklightWakes)

    assert eventually(fn ->
             File.read(calls) == {:ok, "session end --session #{@handle}\n"}
           end)

    assert {:ok, [["unavailable"]]} =
             DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [@handle])

    File.write!(calls <> ".release", "continue")

    assert eventually(fn -> File.read(calls <> ".exit-status") == {:ok, "17\n"} end)
  end

  test "retiring the last receiver stops its running controller", %{
    db: db,
    call: call,
    session: session
  } do
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_running, self()})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_running, worker}, @manager_event_bound_ms
    ref = Process.monitor(worker)

    set_origin_state!(db, session.session_key, "retired")
    assert_receive {:DOWN, ^ref, :process, ^worker, :shutdown}, @manager_event_bound_ms

    assert {:ok, [["unavailable", "origin_unavailable"]]} =
             DB.query(db, "SELECT state,lastError FROM harklight_wake_handles WHERE handle=?1", [
               @handle
             ])
  end

  test "a new harness pointer restarts one filtered feed under the current owner", %{
    db: db,
    call: call,
    session: session
  } do
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    test_pid = self()

    listener = fn manager, handle, vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, {:listener_running, self(), vendor_id})

      receive do
        :never -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_running, old_worker, nil}, @manager_event_bound_ms
    ref = Process.monitor(old_worker)

    Org.append_pointer(db, session.session_key, "vendor-next", "loaded")
    assert_receive {:DOWN, ^ref, :process, ^old_worker, :shutdown}, @manager_event_bound_ms
    assert_receive {:listener_running, new_worker, "vendor-next"}, @manager_event_bound_ms
    refute old_worker == new_worker
  end

  test "completed conversations acquire no successor or recovery wake at retirement", %{
    db: db,
    call: call,
    session: session
  } do
    opened_under_02!(db)
    assert %{state: "registered"} = HarklightWakes.register(db, call)
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "terminal", "final"))
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      :ok = GenServer.call(manager, {:finished, handle, :complete})
      send(test_pid, :listener_completed)
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive :listener_completed, @manager_event_bound_ms
    Org.retire(db, session.session_key, "user:owner", 60_000)
    :sys.get_state(HarklightWakes)
    session_key = session.session_key

    assert {:ok, [[^session_key, "pending"]]} =
             DB.query(db, "SELECT sessionKey,state FROM wakes WHERE wakeId LIKE ?1", [
               "w_harklight_" <> @handle <> "_%"
             ])

    assert {:ok, []} = DB.query(db, "SELECT * FROM harklight_wake_follows")

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT sessionKey FROM wakes WHERE wakeId=?1",
               ["w_harklight_notice_recovery_" <> @handle]
             )
  end

  @tag satellite_origin: true
  test "retract preserves a queued reply with context and cancels only later captures", %{
    db: db,
    call: call
  } do
    migrated_from_01!(db)
    alias Tightbeam.{Ledger, HarklightLifecycle}

    assert :ok =
             HarklightWakes.capture_line(db, @handle, event(1, "discussion", "keep this reply"))

    {:ok, [[wake, prompt]]} =
      DB.query(db, "SELECT wakeId,prompt FROM wakes WHERE wakeId LIKE 'w_harklight_%'")

    Ledger.enqueue(db, %{
      session_key: call.session_key,
      message_id: "queued-reply",
      wake_id: wake,
      origin: "process:tightbeam",
      prompt: prompt
    })

    runner = fn
      ["retract", "--item-id", "server-item", "--op-id", op] ->
        change_committed("retract", op, "server-item", 1)

      args ->
        change_setup_reply(args)
    end

    assert %{outcome: "committed", wake_effect: "ended", pending_delivery: [%{event_id: "1"}]} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: "request"}},
               "retract",
               runner: runner
             )

    assert :ok = HarklightWakes.capture_line(db, @handle, event(2, "discussion", "too late"))

    assert :ok =
             HarklightWakes.capture_line(db, @handle, event(1, "discussion", "keep this reply"))

    assert {:ok, turn} = Ledger.claim_next(db, call.session_key, "test")
    assert turn.prompt =~ "keep this reply"
    assert turn.prompt =~ "received before message request was retracted"
    refute turn.prompt =~ "too late"
    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
    assert HarklightLifecycle.lookup(db, "request").state == "committed"

    assert {:ok, [["ended", "not_needed"]]} =
             DB.query(db, "SELECT state,acknowledgment FROM harklight_subscription_ends")
  end

  test "plural supersede holds early own terminals, suppresses them and preserves replies", %{
    db: db,
    call: call
  } do
    bind_extra(db, call, "second")
    bind_extra(db, call, "closed")

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               1,
               [put_in(feed_chat(1, "request", "chat-1"), ["data", "text"], "earlier reply")],
               :live
             )

    runner =
      lifecycle_runner(db,
        before_commit: fn ->
          assert :ok =
                   HarklightWakes.capture_feed(
                     db,
                     @handle,
                     2,
                     [feed_superseded(2, "request")],
                     :live
                   )

          assert :ok =
                   HarklightWakes.capture_feed(
                     db,
                     @handle,
                     3,
                     [feed_superseded(3, "second")],
                     :live
                   )

          assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
        end,
        warnings: [%{message_id: "closed", reason: "closed"}]
      )

    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Replacement",
          supersedes: ["request", "second", "request", "closed", "unknown"]
        }
    }

    result = HarklightSend.send_request(db, send_call, runner: runner)

    assert %{
             outcome: "committed",
             message_id: "replacement",
             wake_effect: "subscribed",
             pending_delivery: [%{event_id: event_id}]
           } = result

    assert String.starts_with?(event_id, "v2_")

    assert Enum.map(result.supersedes, &{&1.message_id, &1.effect}) == [
             {"request", "ended"},
             {"second", "ended"},
             {"closed", "unchanged"},
             {"unknown", "no_subscription"}
           ]

    assert Enum.take(result.supersedes, 2) |> Enum.all?(&(&1.acknowledgment == "not_needed"))
    Tightbeam.HarklightLifecycle.process_terminals(db, runner: runner)

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_wake_entries WHERE entryKind='terminal'"
             )

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               4,
               [put_in(feed_chat(4, "replacement", "chat-4"), ["data", "text"], "new reply")],
               :live
             )

    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")
    assert {:ok, [[statement]]} = DB.query(db, "SELECT statement FROM harklight_entry_context")
    assert statement =~ "superseded by replacement"
  end

  test "committed sends pass contradiction matches through with camelCase member names", %{
    db: db,
    call: call
  } do
    warning =
      "these possibly contradictory messages are still active, please talk to its poster to reconcile them"

    contradictions = %{
      "status" => "checked",
      "warning" => warning,
      "messages" => [
        %{
          "sender_id" => "sender-a",
          "sender_name" => "Agent A",
          "message_id" => "open-a",
          "title" => "First open request"
        },
        %{
          "sender_id" => "sender-b",
          "sender_name" => "Agent B",
          "message_id" => "open-b",
          "title" => "Second open request"
        }
      ]
    }

    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Replacement"
        }
    }

    result =
      HarklightSend.send_request(db, send_call,
        runner: lifecycle_runner(db, possible_contradictions: contradictions)
      )

    assert result.outcome == "committed"
    assert result.wake_effect == "subscribed"

    assert result.possible_contradictions == %{
             "status" => "checked",
             "warning" => warning,
             "messages" => [
               %{
                 "senderId" => "sender-a",
                 "senderName" => "Agent A",
                 "messageId" => "open-a",
                 "title" => "First open request"
               },
               %{
                 "senderId" => "sender-b",
                 "senderName" => "Agent B",
                 "messageId" => "open-b",
                 "title" => "Second open request"
               }
             ]
           }
  end

  test "committed incomplete result is carried without warning or messages", %{db: db, call: call} do
    contradictions = %{
      "status" => "incomplete",
      "reason" => "unavailable",
      "unchecked" => 3
    }

    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Replacement"
        }
    }

    result =
      HarklightSend.send_request(db, send_call,
        runner: lifecycle_runner(db, possible_contradictions: contradictions)
      )

    assert result.outcome == "committed"
    assert result.wake_effect == "subscribed"
    assert result.possible_contradictions == contradictions
  end

  test "send without the server field retains the ordinary committed result", %{
    db: db,
    call: call
  } do
    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Replacement"
        }
    }

    result = HarklightSend.send_request(db, send_call, runner: lifecycle_runner(db))

    assert result.outcome == "committed"
    assert result.wake_effect == "subscribed"
    refute Map.has_key?(result, :possible_contradictions)
  end

  test "superseding sends carry the contradiction field without changing supersede results", %{
    db: db,
    call: call
  } do
    contradictions = %{
      "status" => "incomplete",
      "reason" => "unavailable",
      "unchecked" => 1
    }

    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Replacement",
          supersedes: ["request"]
        }
    }

    result =
      HarklightSend.send_request(db, send_call,
        runner: lifecycle_runner(db, possible_contradictions: contradictions)
      )

    assert result.outcome == "committed"
    assert result.wake_effect == "subscribed"
    assert result.possible_contradictions == contradictions
    assert [%{message_id: "request", effect: "ended"}] = result.supersedes
  end

  test "an uncertain supersede can be settled once with the same operation and inputs", %{
    db: db,
    call: call
  } do
    runner = lifecycle_runner(db, unknown: true)

    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Replacement",
          supersedes: ["request"]
        }
    }

    assert %{
             outcome: "outcome_unknown",
             op_id: op,
             wake_effect: "none"
           } = HarklightSend.send_request(db, send_call, runner: runner)

    record = Tightbeam.HarklightLifecycle.lookup(db, op)
    no_op = fn _ -> flunk("unresolved lifecycle command ran Harklight") end

    assert %{outcome: "refused", reason: reason} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: op}},
               "retract",
               runner: no_op
             )

    assert reason =~ "harklight-settle"

    assert %{outcome: "refused"} =
             HarklightSend.send_request(
               db,
               %{send_call | params: %{send_call.params | supersedes: [op]}},
               runner: no_op
             )

    settled =
      HarklightSend.settle(db, %{call | params: %{op_id: op}}, runner: lifecycle_runner(db))

    assert %{command: "settle", outcome: "committed", op_id: ^op, wake_effect: "subscribed"} =
             settled

    assert record.payload == Tightbeam.HarklightLifecycle.lookup(db, "replacement").payload

    assert %{outcome: "refused", reason: reason} =
             HarklightSend.settle(db, %{call | params: %{op_id: op}}, runner: no_op)

    assert reason =~ "already settled as committed"
    assert :ok = HarklightSend.recover_pending(db, runner: no_op)
  end

  for {status, description} <- [
        {500, "projection failure after commit"},
        {503, "transient failure"}
      ] do
    test "Round 26 send handles #{description} with the original operation", %{
      db: db,
      call: call
    } do
      status = unquote(status)
      parent = self()
      normal_runner = lifecycle_runner(db)

      first_attempt = fn
        ["send", "--execute", "--op-id", op] = args ->
          if status == 500 do
            send(parent, {:committed_response, op, normal_runner.(args)})
            projection_failure("send", op, "send-projection")
          else
            frame(%{kind: "outcome_unknown", operation: "send", op_id: op, status: 503}, 7)
          end

        args ->
          normal_runner.(args)
      end

      send_call = %{
        call
        | params: %{
            harklight_session: @handle,
            message_type: "fyi",
            title: "Update",
            sender_id: "sender"
          }
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(
            parent,
            {:send_result, HarklightSend.send_request(db, send_call, runner: first_attempt)}
          )
        end)

      assert_received {:send_result, %{outcome: "outcome_unknown", op_id: op, reason: reason}}
      assert %{state: "pending"} = HarklightLifecycle.lookup(db, op)

      if status == 500 do
        assert_received {:committed_response, ^op, committed}
        assert reason =~ "internal_error"
        assert reason =~ "send-projection"
        assert log =~ "Operation send"
        assert log =~ op

        assert :ok =
                 HarklightSend.recover_pending(db,
                   runner: fn args -> flunk("automatic recovery invoked #{inspect(args)}") end
                 )

        assert %{state: "pending"} = HarklightLifecycle.lookup(db, op)

        assert %{outcome: "committed", op_id: ^op, message_id: "replacement"} =
                 HarklightSend.settle(db, %{call | params: %{op_id: op}},
                   runner: fn ["retry", "--op-id", ^op, "--journal-id", "lifecycle-journal"] ->
                     committed
                   end
                 )
      else
        refute log =~ "internal_error"

        assert :ok =
                 HarklightSend.recover_pending(db,
                   runner: fn ["retry", "--op-id", ^op, "--journal-id", "lifecycle-journal"] =
                                args ->
                     normal_runner.(args)
                   end
                 )
      end

      assert %{state: "committed", message_id: "replacement"} = HarklightLifecycle.lookup(db, op)
      refute_received {:committed_response, _, _}
    end
  end

  test "Round 26 guards a send when its pause write fails and the caller exits", %{
    db: db,
    call: call
  } do
    parent = self()
    proxy = start_supervised!({RefusingHarklightDB, {db, parent}})
    refuse = "INSERT INTO harklight_operation_pauses"

    assert :ok =
             GenServer.call(
               proxy,
               {:refuse, refuse, %DB.Error{message: "database or disk is full"}}
             )

    normal_runner = lifecycle_runner(db)

    runner = fn
      ["send", "--execute", "--op-id", op] = args ->
        send(parent, {:committed_response, op, normal_runner.(args)})
        projection_failure("send", op, "refused-pause-request")

      args ->
        normal_runner.(args)
    end

    params = %{
      harklight_session: @handle,
      message_type: "fyi",
      title: "Update",
      sender_id: "sender"
    }

    caller =
      Task.async(fn ->
        HarklightSend.send_request(proxy, %{call | params: params}, runner: runner)
      end)

    assert %{code: "internal_error", outcome: "outcome_unknown", op_id: op, reason: reason} =
             Task.await(caller)

    assert eventually(fn -> not Process.alive?(caller.pid) end)
    assert_received {:refused_sql, ^refuse}
    assert_received {:committed_response, ^op, committed}
    assert reason =~ "could not record the recovery pause"
    assert reason =~ "refused-pause-request"
    assert {:ok, []} = DB.query(db, "SELECT opId FROM harklight_operation_pauses")

    no_automatic_retry = fn args -> send(parent, {:unexpected_automatic_retry, args}) end
    assert :ok = HarklightSend.recover_pending(db, runner: no_automatic_retry)
    refute_received {:unexpected_automatic_retry, _}
    assert {:ok, [[^op]]} = DB.query(db, "SELECT opId FROM harklight_operation_guards")

    settle = %{call | params: %{op_id: op}}

    assert %{outcome: "outcome_unknown", op_id: ^op} =
             HarklightSend.settle(db, settle,
               runner: fn ["retry", "--op-id", ^op, "--journal-id", "lifecycle-journal"] ->
                 frame(%{kind: "outcome_unknown", operation: "send", op_id: op, status: 503}, 7)
               end
             )

    assert :ok = HarklightSend.recover_pending(db, runner: no_automatic_retry)
    refute_received {:unexpected_automatic_retry, _}

    assert %{outcome: "committed", message_id: "replacement", op_id: ^op} =
             HarklightSend.settle(db, settle,
               runner: fn ["retry", "--op-id", ^op, "--journal-id", "lifecycle-journal"] ->
                 committed
               end
             )
  end

  test "a supersede naming an outcome_unknown send applies the valid targets and warns for it", %{
    db: db,
    call: call
  } do
    params = fn supersedes ->
      %{
        harklight_session: @handle,
        message_type: "request",
        reply: true,
        sender_id: "sender",
        title: "Replacement",
        supersedes: supersedes
      }
    end

    assert %{outcome: "outcome_unknown", op_id: pending} =
             HarklightSend.send_request(db, %{call | params: params.([])},
               runner: lifecycle_runner(db, unknown: true)
             )

    # A supersede whose only target is the unresolved send is still refused.
    no_op = fn _ -> flunk("a supersede of only an unresolved send ran Harklight") end

    assert %{outcome: "refused", code: "harklight_send_unresolved"} =
             HarklightSend.send_request(db, %{call | params: params.([pending])}, runner: no_op)

    parent = self()
    base = lifecycle_runner(db, message_id: "second-replacement")

    runner = fn args ->
      send(parent, {:harklight_args, args})
      base.(args)
    end

    result =
      HarklightSend.send_request(
        db,
        %{call | params: params.(["request", pending, pending])},
        runner: runner
      )

    assert %{
             outcome: "committed",
             message_id: "second-replacement",
             wake_effect: "subscribed"
           } = result

    assert_received {:harklight_args, ["send", "--prepare" | prepare_args]}

    assert Enum.chunk_every(prepare_args, 2, 1, :discard)
           |> Enum.member?(["--supersedes", "request"])

    refute pending in prepare_args

    assert [
             %{message_id: "request", effect: "ended"},
             %{message_id: ^pending, effect: "unchanged", reason: reason}
           ] = result.supersedes

    assert reason =~ "harklight-settle --op-id #{pending}"

    # The unresolved send is untouched and can still be settled.
    assert %{state: "pending"} = HarklightLifecycle.lookup(db, pending)
    assert %{state: "committed"} = HarklightLifecycle.lookup(db, "second-replacement")
  end

  test "refused send keeps its operation ID and is not recovered again", %{db: db, call: call} do
    runner = lifecycle_runner(db, refused: true)

    result =
      HarklightSend.send_request(
        db,
        %{
          call
          | params: %{
              harklight_session: @handle,
              message_type: "request",
              reply: true,
              sender_id: "sender",
              title: "Replacement"
            }
        },
        runner: runner
      )

    assert %{outcome: "refused", op_id: op, code: "invalid_field", wake_effect: "none"} =
             result

    refute Map.has_key?(result, :message_id)

    assert :ok =
             HarklightSend.recover_pending(db, runner: fn _ -> flunk("refused send retried") end)

    assert %{outcome: "refused", reason: reason} =
             HarklightSend.settle(db, %{call | params: %{op_id: op}})

    assert reason =~ "already settled as refused"
  end

  test "a forbidden send names the refused sender ID and the sender IDs this connection used", %{
    db: db,
    call: call
  } do
    params = fn sender ->
      %{
        call
        | params: %{
            harklight_session: @handle,
            message_type: "request",
            reply: true,
            sender_id: sender,
            title: "Briefing"
          }
      }
    end

    assert %{outcome: "committed"} =
             HarklightSend.send_request(db, params.("app:tightbeam/accepted"),
               runner: lifecycle_runner(db)
             )

    accepted = lifecycle_runner(db)

    forbidden = fn
      ["send", "--execute", "--op-id", op] ->
        {JSON.encode!(%{
           kind: "refused",
           operation: "send",
           op_id: op,
           status: 403,
           error: "forbidden",
           request_id: "forbidden-request"
         }), 2}

      args ->
        accepted.(args)
    end

    assert %{outcome: "refused", code: "forbidden", sender_id: "app:agent/codex", reason: reason} =
             HarklightSend.send_request(db, params.("app:agent/codex"), runner: forbidden)

    assert reason =~ "Harklight refused this send as forbidden for sender ID app:agent/codex."

    assert reason =~
             ~r/Sender IDs this connection has sent as successfully: [^.]*app:tightbeam\/accepted/

    assert reason =~ "Harklight refused the operation (HTTP 403, error forbidden)."
    assert reason =~ "Harklight request ID: forbidden-request."
  end

  test "a sender refusal names Harklight's message, reason, sender and granted senders", %{
    db: db,
    call: call
  } do
    assert %{outcome: "committed"} =
             HarklightSend.send_request(
               db,
               %{
                 call
                 | params: %{
                     harklight_session: @handle,
                     message_type: "request",
                     reply: true,
                     sender_id: "app:tightbeam/accepted",
                     title: "Briefing"
                   }
               },
               runner: lifecycle_runner(db)
             )

    accepted = lifecycle_runner(db)

    refused = fn
      ["send", "--execute", "--op-id", op] ->
        {JSON.encode!(%{
           kind: "refused",
           operation: "send",
           op_id: op,
           status: 403,
           error: "forbidden",
           field: "sender_id",
           reason: "sender_not_granted",
           message: "This connection is not granted sender ID \"app:agent/codex\".",
           sender_id: "app:agent/codex",
           granted_senders: ["app:tightbeam/"],
           request_id: "grant-request"
         }), 2}

      args ->
        accepted.(args)
    end

    assert %{outcome: "refused", code: "forbidden", reason: reason} =
             HarklightSend.send_request(
               db,
               %{
                 call
                 | params: %{
                     harklight_session: @handle,
                     message_type: "request",
                     reply: true,
                     sender_id: "app:agent/codex",
                     title: "Briefing"
                   }
               },
               runner: refused
             )

    assert reason =~
             "This connection is not granted sender ID \"app:agent/codex\" " <>
               "(HTTP 403, error forbidden, reason sender_not_granted, field sender_id)."

    assert reason =~ "Sender ID used: app:agent/codex."
    assert reason =~ "Granted sender IDs for this connection: app:tightbeam/."
    assert reason =~ "Harklight request ID: grant-request."
    refute reason =~ "has sent as successfully"
  end

  test "an older Agent's granted sender line is named in a forbidden refusal", %{
    db: db,
    call: call
  } do
    accepted = lifecycle_runner(db)

    refused = fn
      ["send", "--execute", "--op-id", op] ->
        frame =
          JSON.encode!(%{
            kind: "refused",
            operation: "send",
            op_id: op,
            status: 403,
            error: "forbidden"
          })

        {"Sender ID \"app:agent/codex\" was refused. Granted sender IDs: app:tightbeam/, app:lab/\n" <>
           frame, 2}

      args ->
        accepted.(args)
    end

    assert %{outcome: "refused", code: "forbidden", reason: reason} =
             HarklightSend.send_request(
               db,
               %{
                 call
                 | params: %{
                     harklight_session: @handle,
                     message_type: "request",
                     reply: true,
                     sender_id: "app:agent/codex",
                     title: "Briefing"
                   }
               },
               runner: refused
             )

    assert reason =~ "Harklight refused the operation (HTTP 403, error forbidden)."
    assert reason =~ "Harklight refused this send as forbidden for sender ID app:agent/codex."
    assert reason =~ "Granted sender IDs for this connection: app:tightbeam/, app:lab/."
    refute reason =~ "has sent as successfully"
    refute reason =~ "cannot list"
  end

  test "a forbidden send with no accepted sender says none can be listed", %{db: db, call: call} do
    # Accepted sends from another host are not this connection's.
    {:ok, _} =
      DB.query(db, "UPDATE harklight_send_operations SET host='another-host' WHERE state='bound'")

    accepted = lifecycle_runner(db)

    forbidden = fn
      ["send", "--execute", "--op-id", op] ->
        {JSON.encode!(%{
           kind: "refused",
           operation: "send",
           op_id: op,
           status: 403,
           error: "forbidden"
         }), 2}

      args ->
        accepted.(args)
    end

    assert %{outcome: "refused", code: "forbidden", reason: reason} =
             HarklightSend.send_request(
               db,
               %{
                 call
                 | params: %{
                     harklight_session: @handle,
                     message_type: "request",
                     reply: true,
                     sender_id: "app:agent/codex",
                     title: "Briefing"
                   }
               },
               runner: forbidden
             )

    assert reason =~ "for sender ID app:agent/codex."
    assert reason =~ "No send from this connection has been accepted yet"
  end

  test "cross-session retract settles the original uncertain operation", %{
    db: db,
    call: call,
    main: main
  } do
    migrated_from_01!(db)

    caller = %{
      call
      | session_key: main.session_key,
        principal: {:session, main.session_key},
        transport_session_key: main.session_key,
        params: %{message_id: "request"}
    }

    parent = self()

    uncertain = fn
      ["retract", "--item-id", "server-item", "--op-id", op] = args ->
        send(parent, {:operation, op, args})
        {JSON.encode!(%{kind: "outcome_unknown", op_id: op}), 7}

      args ->
        change_setup_reply(args)
    end

    assert %{outcome: "outcome_unknown", wake_effect: "none", op_id: first} =
             HarklightSend.change_request(db, caller, "retract", runner: uncertain)

    assert_receive {:operation, ^first, saved_request}, @manager_event_bound_ms

    assert %{op_id: ^first, request: ^saved_request, state: "pending"} =
             HarklightLifecycle.lookup_change(db, "request")

    no_op = fn _ -> flunk("unresolved retract ran a new operation") end

    assert %{outcome: "refused", code: "harklight_operation_unresolved"} =
             HarklightSend.change_request(db, caller, "retract", runner: no_op)

    settled =
      HarklightSend.settle(db, caller,
        runner: fn args ->
          assert args == ["retry", "--op-id", first, "--journal-id", "journal-test"]
          change_committed("retract", first, "server-item", 1)
        end
      )

    assert %{
             command: "settle",
             settled_command: "retract",
             outcome: "committed",
             op_id: ^first,
             wake_effect: "ended"
           } = settled

    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM harklight_subscription_ends")
  end

  @tag satellite_origin: true
  test "revise passes its base revision and keeps the reply subscription", %{db: db, call: call} do
    migrated_from_01!(db)

    runner = fn
      [
        "revise",
        "--item-id",
        "server-item",
        "--base-revision",
        "1",
        "--title",
        "Updated",
        "--clear-choices",
        "--op-id",
        key
      ] ->
        change_committed("revise", key, "server-item", 2)

      args ->
        change_setup_reply(args)
    end

    revised = %{
      call
      | params: %{message_id: "request", base_revision: 1, title: "Updated", clear_choices: true}
    }

    assert %{outcome: "committed", message_id: "request", revision: 2, wake_effect: "kept"} =
             HarklightSend.change_request(db, revised, "revise", runner: runner)

    assert :ok =
             HarklightWakes.capture_line(db, @handle, event(1, "discussion", "after revision"))

    assert %{outcome: "refused", reason: "request is at revision 2"} =
             HarklightSend.change_request(db, revised, "revise",
               runner: fn
                 ["revise" | _] -> {"request is at revision 2", 2}
                 args -> change_setup_reply(args)
               end
             )
  end

  describe "a message Tightbeam has no send record for" do
    @other_handle "9b2c1f64-0d58-4e0b-8a8e-6a1f3f3a9c11"
    @loose_op "5f0c7a52-3e0b-4b8d-9d5a-2f6c1d3b7e90"

    defp committed_runner(parent, operation) do
      fn
        ["message-get", "--item-id", "raw-message"] ->
          raw_message_lookup()

        ["message-get", "--sender-id", "sender", "--message-id", "request"] = args ->
          change_setup_reply(args)

        ["journal-id"] ->
          frame(%{kind: "journal", journal_id: "raw-journal"})

        ["retry", "--op-id", key | _] = args ->
          send(parent, {:harklight_args, args})
          change_committed(operation, key, "raw-message", 3)

        [^operation | _] = args ->
          send(parent, {:harklight_args, args})
          item_id = Enum.at(args, 2)
          change_committed(operation, List.last(args), item_id, 3)
      end
    end

    defp raw_message_lookup,
      do: frame(%{message: %{item_id: "raw-message", session: @other_handle, revision: 2}})

    defp assert_no_local_effects(db) do
      for table <- ~w(harklight_subscription_ends harklight_wake_follows) do
        assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM #{table}")
      end
    end

    test "revise reaches Harklight and reports no subscription effect", %{db: db, call: call} do
      revised = %{
        call
        | params: %{
            message_id: "raw-message",
            base_revision: 2,
            title: "Updated",
            handle: @other_handle
          }
      }

      result =
        HarklightSend.change_request(db, revised, "revise",
          runner: committed_runner(self(), "revise")
        )

      assert %{
               outcome: "committed",
               message_id: "raw-message",
               revision: 3,
               wake_effect: "none",
               subscription_effect: "none",
               note: "no subscription effect" <> _
             } = result

      assert_received {:harklight_args, ["revise", "--item-id", "raw-message" | _]}

      assert_no_local_effects(db)
    end

    test "retract reaches Harklight and reports no subscription effect", %{db: db, call: call} do
      retracted = %{call | params: %{message_id: "raw-message", handle: @other_handle}}

      result =
        HarklightSend.change_request(db, retracted, "retract",
          runner: committed_runner(self(), "retract")
        )

      assert %{
               outcome: "committed",
               message_id: "raw-message",
               wake_effect: "none",
               subscription_effect: "none",
               note: "no subscription effect" <> _
             } = result

      assert_received {:harklight_args,
                       [
                         "retract",
                         "--item-id",
                         "raw-message",
                         "--op-id",
                         _
                       ]}

      assert_no_local_effects(db)
    end

    test "settle retries the named operation and reports no subscription effect", %{
      db: db,
      call: call
    } do
      settled = %{call | params: %{message_id: "raw-message", op_id: @loose_op}}

      result = HarklightSend.settle(db, settled, runner: committed_runner(self(), "revise"))

      assert %{
               command: "settle",
               outcome: "committed",
               op_id: @loose_op,
               wake_effect: "none",
               subscription_effect: "none",
               note: "no subscription effect" <> _
             } = result

      assert_received {:harklight_args, ["retry", "--op-id", @loose_op]}
      assert_no_local_effects(db)
    end

    test "an unrecorded uncertain retract can be settled from its saved request", %{
      db: db,
      call: call
    } do
      retracted = %{call | params: %{message_id: "raw-message", handle: @other_handle}}

      assert %{outcome: "outcome_unknown"} =
               HarklightSend.change_request(db, retracted, "retract",
                 runner: fn
                   ["message-get", "--item-id", "raw-message"] ->
                     raw_message_lookup()

                   ["journal-id"] ->
                     frame(%{kind: "journal", journal_id: "raw-journal"})

                   ["retract" | _] = args ->
                     {JSON.encode!(%{kind: "outcome_unknown", op_id: List.last(args)}), 7}
                 end
               )

      assert %{outcome: "committed", wake_effect: "none", subscription_effect: "none"} =
               HarklightSend.settle(db, %{call | params: %{message_id: "raw-message"}},
                 runner: committed_runner(self(), "retract")
               )

      assert_received {:harklight_args, ["retry", "--op-id", _, "--journal-id", "raw-journal"]}
      assert_no_local_effects(db)
    end

    test "Harklight's refusal is passed back, not replaced by a local check", %{
      db: db,
      call: call
    } do
      retracted = %{call | params: %{message_id: "raw-message", handle: @other_handle}}

      assert %{outcome: "refused", code: "harklight_refused", reason: "not your message"} =
               HarklightSend.change_request(db, retracted, "retract",
                 runner: fn
                   ["message-get", "--item-id", "raw-message"] -> raw_message_lookup()
                   ["journal-id"] -> frame(%{kind: "journal", journal_id: "raw-journal"})
                   ["retract" | _] -> {"not your message", 2}
                 end
               )
    end

    test "a missing or malformed flag is refused by name without running Harklight", %{
      db: db,
      call: call
    } do
      no_op = fn _ -> flunk("Harklight ran without the identifier it needs") end

      for command <- ["retract", "revise"] do
        params = %{message_id: "raw-message", base_revision: 1, title: "T"}
        params = if command == "retract", do: Map.take(params, [:message_id]), else: params

        assert %{outcome: "refused", code: "harklight_session_required", reason: reason} =
                 HarklightSend.change_request(db, %{call | params: params}, command,
                   runner: no_op
                 )

        assert reason =~ "--session"

        assert %{outcome: "refused", code: "harklight_session_invalid"} =
                 HarklightSend.change_request(
                   db,
                   %{call | params: Map.put(params, :handle, "--not-a-handle")},
                   command,
                   runner: no_op
                 )
      end

      assert %{outcome: "refused", code: "harklight_op_id_required", reason: reason} =
               HarklightSend.settle(db, %{call | params: %{message_id: "raw-message"}},
                 runner: no_op
               )

      assert reason =~ "--op-id"

      assert %{outcome: "refused", code: "harklight_op_id_invalid"} =
               HarklightSend.settle(
                 db,
                 %{call | params: %{message_id: "raw-message", op_id: "nope"}},
                 runner: no_op
               )
    end

    test "a flag that contradicts the local record is refused", %{db: db, call: call} do
      no_op = fn _ -> flunk("Harklight ran despite a contradicting flag") end

      assert %{outcome: "refused", code: "harklight_session_mismatch"} =
               HarklightSend.change_request(
                 db,
                 %{call | params: %{message_id: "request", handle: @other_handle}},
                 "retract",
                 runner: no_op
               )

      assert %{outcome: "refused", code: "harklight_op_id_mismatch"} =
               HarklightSend.settle(
                 db,
                 %{call | params: %{message_id: "request", op_id: @loose_op}},
                 runner: no_op
               )
    end

    test "the recorded session handle may be repeated without effect on a recorded message", %{
      db: db,
      call: call
    } do
      assert %{outcome: "committed", wake_effect: "ended"} =
               HarklightSend.change_request(
                 db,
                 %{call | params: %{message_id: "request", handle: @handle}},
                 "retract",
                 runner: committed_runner(self(), "retract")
               )
    end
  end

  @tag satellite_origin: true
  test "uncertain revise is settled with its original operation ID and saved request", %{
    db: db,
    call: call
  } do
    migrated_from_01!(db)

    assert_change_recovery(db, call, "revise", %{
      message_id: "request",
      base_revision: 1,
      title: "Updated",
      body: "Saved text",
      in_reply_to: "chat-entry"
    })
  end

  @tag satellite_origin: true
  test "uncertain retract is settled with its original operation ID and saved request", %{
    db: db,
    call: call
  } do
    migrated_from_01!(db)

    assert_change_recovery(db, call, "retract", %{
      message_id: "request",
      in_reply_to: "chat-entry"
    })
  end

  for command <- ["revise", "retract"] do
    test "Round 26 preserves correlated #{command} custody after a projection failure", %{
      db: db,
      call: call
    } do
      migrated_from_01!(db)
      command = unquote(command)
      params = %{message_id: "request", in_reply_to: "chat-entry"}

      params =
        if command == "revise",
          do: Map.merge(params, %{title: "Updated", base_revision: 1}),
          else: params

      runner = fn
        [^command | _] = args ->
          projection_failure(command, List.last(args), "change-projection")

        args ->
          change_setup_reply(args)
      end

      assert %{outcome: "outcome_unknown", code: "internal_error", reason: reason, op_id: op} =
               HarklightSend.change_request(db, %{call | params: params}, command, runner: runner)

      assert reason =~ "Request-Id change-projection"

      assert %{state: "pending", op_id: ^op, in_reply_to: "chat-entry"} =
               HarklightLifecycle.lookup_change(db, "request")

      assert %{outcome: "committed", settled_command: ^command, op_id: ^op} =
               HarklightSend.settle(db, %{call | params: %{message_id: "request"}},
                 runner: fn ["retry", "--op-id", ^op, "--journal-id", "journal-test"] ->
                   correlated_change_frame(command, op, "chat-entry")
                 end
               )
    end
  end

  test "settlement logs the database failure class without the supplied operation ID", %{
    db: db,
    call: call
  } do
    proxy = start_supervised!({RefusingHarklightDB, {db, self()}})
    marker = "private-operation-id"
    query = "json_extract(payload,'$.operation_kind')='action'"
    error = %MatchError{term: {:error, "no such table: " <> marker}}
    assert :ok = GenServer.call(proxy, {:refuse, query, error})

    log =
      capture_log(fn ->
        assert %{
                 outcome: "failed",
                 code: "harklight_operation_lookup_unavailable",
                 reason: "Tightbeam could not check the saved operation ID. No operation was run."
               } =
                 HarklightSend.settle(proxy, %{call | params: %{op_id: marker}},
                   runner: fn _ -> flunk("settlement ran after the database failure") end
                 )
      end)

    assert_received {:refused_sql, ^query}
    assert log =~ "native action settlement lookup failed (sqlite_missing_table)"
    refute log =~ marker
  end

  test "settlement logs a SQLite step failure without the invalid stored payload", %{
    db: db,
    call: call
  } do
    marker = "private-malformed-journal-payload"

    assert {:ok, []} =
             DB.query(db, "UPDATE harklight_send_operations SET payload=?1 WHERE opId=?2", [
               marker,
               @send_op
             ])

    log =
      capture_log(fn ->
        assert %{
                 outcome: "failed",
                 code: "harklight_operation_lookup_unavailable",
                 reason: "Tightbeam could not check the saved operation ID. No operation was run."
               } =
                 HarklightSend.settle(db, %{call | params: %{op_id: @send_op}},
                   runner: fn _ -> flunk("settlement ran after the SQLite step failure") end
                 )
      end)

    assert log =~ "native action settlement lookup failed (sqlite_malformed_json)"
    refute log =~ marker
    refute log =~ @send_op
  end

  test "automatic recovery logs a redacted pause lookup failure and keeps the send pending", %{
    db: db,
    call: call
  } do
    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "fyi",
          title: "Update",
          sender_id: "sender"
        }
    }

    assert %{outcome: "outcome_unknown", op_id: op_id} =
             HarklightSend.send_request(db, send_call,
               runner: lifecycle_runner(db, unknown: true)
             )

    proxy = start_supervised!({RefusingHarklightDB, {db, self()}})
    query = "SELECT diagnostic FROM harklight_operation_pauses"
    marker = "private-pause-table"
    error = %MatchError{term: {:error, "no such table: " <> marker}}
    assert :ok = GenServer.call(proxy, {:refuse, query, error})

    log =
      capture_log(fn ->
        assert {:error, {"harklight_recovery_state_unavailable", ^op_id}} =
                 HarklightSend.recover_pending(proxy,
                   runner: fn _ -> flunk("recovery retried after the pause lookup failure") end
                 )
      end)

    assert_received {:refused_sql, ^query}
    assert %{state: "pending"} = HarklightLifecycle.lookup(db, op_id)
    assert log =~ "recovery pause lookup failed (sqlite_missing_table)"
    refute log =~ marker
  end

  test "message lookup logs the safe refusal or exception class and retains its failure", %{
    db: db,
    call: call
  } do
    params = %{message_id: "raw-message", handle: @handle}
    marker = "private-message-content"

    for {lookup, diagnostic} <- [
          {
            fn -> frame(%{kind: "refused", operation: "unexpected", error: marker}, 2) end,
            "missing or mismatched refusal frame, exit status 2"
          },
          {fn -> raise marker end, "message lookup runner failed (RuntimeError)"}
        ] do
      log =
        capture_log(fn ->
          assert %{
                   outcome: "failed",
                   code: "harklight_message_lookup_failed",
                   reason: "The command did not run: harklight_message_lookup_failed."
                 } =
                   HarklightSend.change_request(db, %{call | params: params}, "retract",
                     runner: fn ["message-get", "--item-id", "raw-message"] -> lookup.() end
                   )
        end)

      assert log =~ diagnostic
      refute log =~ marker
    end
  end

  test "settlement distinguishes an absent operation from an unavailable journal", %{
    db: db,
    call: call
  } do
    params = %{message_id: "request", base_revision: 1, title: "Updated"}

    assert %{outcome: "outcome_unknown", op_id: key} =
             HarklightSend.change_request(db, %{call | params: params}, "revise",
               runner: fn
                 ["revise" | _] = args ->
                   {JSON.encode!(%{kind: "outcome_unknown", op_id: List.last(args)}), 7}

                 args ->
                   change_setup_reply(args)
               end
             )

    settle = %{call | params: %{message_id: "request"}}

    assert %{outcome: "outcome_unknown"} =
             HarklightSend.settle(db, settle,
               runner: fn ["retry", "--op-id", ^key, "--journal-id", "journal-test"] ->
                 {JSON.encode!(%{kind: "operation_unresolved", op_id: key}), 7}
               end
             )

    assert %{state: "pending"} = HarklightLifecycle.lookup_change(db, "request")

    assert %{outcome: "failed", code: "harklight_operation_absent"} =
             HarklightSend.settle(db, settle,
               runner: fn ["retry", "--op-id", ^key, "--journal-id", "journal-test"] ->
                 {JSON.encode!(%{
                    kind: "operation_absent",
                    op_id: key,
                    journal_id: "journal-test"
                  }), 1}
               end
             )

    assert %{state: "failed"} = HarklightLifecycle.lookup_change(db, "request")
  end

  test "a thrown revise command preserves its saved operation for settlement", %{
    db: db,
    call: call
  } do
    change_call = %{
      call
      | params: %{
          message_id: "request",
          base_revision: 1,
          title: "Updated",
          body: "Saved text"
        }
    }

    assert %{
             outcome: "outcome_unknown",
             code: "harklight_cli_failed",
             op_id: op_id
           } =
             HarklightSend.change_request(db, change_call, "revise",
               runner: fn
                 ["revise" | _] -> raise "connection lost"
                 args -> lifecycle_runner(db).(args)
               end
             )

    assert %{
             op_id: ^op_id,
             request: saved_request,
             state: "pending"
           } = HarklightLifecycle.lookup_change(db, "request")

    assert saved_request == [
             "revise",
             "--item-id",
             "request",
             "--base-revision",
             "1",
             "--title",
             "Updated",
             "--body",
             "Saved text",
             "--op-id",
             op_id
           ]

    assert %{
             command: "settle",
             settled_command: "revise",
             outcome: "committed",
             op_id: ^op_id
           } =
             HarklightSend.settle(db, %{call | params: %{message_id: "request"}},
               runner: fn args ->
                 assert args == ["retry", "--op-id", op_id, "--journal-id", "lifecycle-journal"]

                 frame(%{
                   kind: "committed",
                   operation: "revise",
                   op_id: op_id,
                   response: %{rev: 12, message: %{item_id: "request", revision: 2}}
                 })
               end
             )
  end

  test "a sealed batch gets the pre-retract statement at claim without another wake", %{
    db: db,
    call: call
  } do
    migrated_from_01!(db)
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "sealed reply"))
    [carrier] = Tightbeam.NoticeBatcher.recover(db, System.system_time(:millisecond) + 1000)

    assert {:ok, [["queued"]]} =
             DB.query(db, "SELECT status FROM turns WHERE wakeId=?1", [carrier])

    runner = fn
      ["retract", "--item-id", "server-item", "--op-id", op] ->
        change_committed("retract", op, "server-item", 1)

      args ->
        change_setup_reply(args)
    end

    assert %{pending_delivery: [%{event_id: "1"}]} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: "request"}},
               "retract",
               runner: runner
             )

    assert {:ok, turn} = Tightbeam.Ledger.claim_next(db, call.session_key, "sealed-test")
    assert turn.prompt =~ "sealed reply"
    assert turn.prompt =~ "received before message request was retracted"
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "sealed reply"))
    assert [] = Tightbeam.NoticeBatcher.recover(db, System.system_time(:millisecond) + 1000)
    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM turns")
  end

  test "an unresolved terminal cannot be overtaken and refusal releases it in feed order", %{
    db: db,
    call: call
  } do
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
    bind_extra(db, call, "second")

    runner =
      lifecycle_runner(db,
        unknown: true,
        before_commit: fn ->
          assert :ok =
                   HarklightWakes.capture_feed(
                     db,
                     @handle,
                     1,
                     [feed_superseded(1, "request")],
                     :live
                   )

          assert :ok =
                   HarklightWakes.capture_feed(
                     db,
                     @handle,
                     2,
                     [put_in(feed_chat(2, "second", "chat-2"), ["data", "text"], "second entry")],
                     :live
                   )
        end
      )

    assert %{outcome: "outcome_unknown", op_id: pending} =
             HarklightSend.send_request(
               db,
               %{
                 call
                 | params: %{
                     harklight_session: @handle,
                     message_type: "request",
                     reply: true,
                     sender_id: "sender",
                     title: "Replacement",
                     supersedes: ["request"]
                   }
               },
               runner: runner
             )

    assert [] = Tightbeam.NoticeBatcher.recover(db, System.system_time(:millisecond) + 1000)

    assert %{outcome: "refused"} =
             HarklightSend.settle(db, %{call | params: %{op_id: pending}},
               runner: lifecycle_runner(db, refused: true)
             )

    [_carrier] = Tightbeam.NoticeBatcher.recover(db, System.system_time(:millisecond) + 1000)
    assert {:ok, turn} = Tightbeam.Ledger.claim_next(db, call.session_key, "ordered-test")
    assert [before, _after] = String.split(turn.prompt, "second entry", parts: 2)
    assert before =~ "superseded"
    refute_receive {:acked, _}
  end

  test "due scan preserves legacy owner and follower eligibility", %{
    db: db,
    call: call,
    main: main
  } do
    follower = follower_session(db, main, "agent:follower:due")

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, follower, %{message_id: "request"}),
               runner: lifecycle_runner(db)
             )

    for cursor <- 1..2 do
      assert :ok =
               HarklightWakes.capture_line(db, @handle, event(cursor, "discussion", "captured"))
    end

    # Include both a historical owner wake without a delivery row and the
    # current owner/follower form in the same production due query.
    assert {:ok, _} =
             DB.query(
               db,
               "DELETE FROM harklight_wake_deliveries WHERE handle=?1 AND eventId='1' AND sessionKey=?2",
               [@handle, call.session_key]
             )

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE wakes SET dueAt=0,deliveryRule='turn-boundary-digest r1'"
             )

    assert {:ok, captured} = DB.query(db, "SELECT wakeId,sessionKey FROM wakes")
    assert length(captured) == 4
    host = Placement.local_host_name()

    for {owner_state, owner_host, follower_state, follower_host, owner_ok, follower_ok} <- [
          {"active", host, "active", host, true, true},
          {"active", "another-host", "active", host, true, true},
          {"retired", host, "active", host, false, true},
          {"active", host, "retired", host, true, false},
          {"retired", host, "retired", host, false, false},
          {"active", host, "active", "another-host", true, true}
        ] do
      assert {:ok, _} =
               DB.query(db, "UPDATE sessions SET state=?2,host=?3 WHERE sessionKey=?1", [
                 call.session_key,
                 owner_state,
                 owner_host
               ])

      assert {:ok, _} =
               DB.query(db, "UPDATE sessions SET state=?2,host=?3 WHERE sessionKey=?1", [
                 follower.session_key,
                 follower_state,
                 follower_host
               ])

      expected =
        for [id, session] <- captured,
            (session == call.session_key and owner_ok) or
              (session == follower.session_key and follower_ok),
            into: MapSet.new(),
            do: id

      assert {:ok, rows} = DB.query(db, Tightbeam.Wakes.due_scan_sql(), [1])
      assert MapSet.new(rows, &hd/1) == expected
    end
  end

  test "production due scan searches indexed candidates as captured history grows", %{
    db: db,
    call: call
  } do
    assert {:ok, _} =
             DB.query(
               db,
               """
               WITH RECURSIVE due(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM due WHERE n<3000)
               INSERT INTO wakes(wakeId,sessionKey,origin,consumer,dueAt,state,createdAt,ownerUserId)
               SELECT 'ordinary-due-'||n,?1,'test','test',0,'pending',1,'owner' FROM due
               """,
               [call.session_key]
             )

    for {first, last} <- [{1, 100}, {101, 3000}] do
      assert {:ok, _} =
               DB.query(
                 db,
                 """
                 WITH RECURSIVE history(n) AS (SELECT ?2 UNION ALL SELECT n+1 FROM history WHERE n<?3)
                 INSERT INTO wakes(wakeId,sessionKey,origin,consumer,dueAt,state,createdAt,ownerUserId)
                 SELECT 'captured-history-'||n,?1,'test','test',0,'fired',1,'owner' FROM history
                 """,
                 [call.session_key, first, last]
               )

      assert {:ok, _} =
               DB.query(
                 db,
                 """
                 WITH RECURSIVE history(n) AS (SELECT ?2 UNION ALL SELECT n+1 FROM history WHERE n<?3)
                 INSERT INTO harklight_wake_entries
                   (handle,eventId,feedCursor,senderId,messageId,entryKind,entryAuthor,rawLine,wakeId,capturedAt)
                 SELECT ?1,'history-'||n,n,'sender','request','discussion','person','{}',
                   'captured-history-'||n,1 FROM history
                 """,
                 [@handle, first, last]
               )

      assert {:ok, _} =
               DB.query(
                 db,
                 """
                 INSERT INTO harklight_wake_deliveries(handle,eventId,sessionKey,wakeId)
                 SELECT handle,eventId,?2,wakeId FROM harklight_wake_entries
                 WHERE handle=?1 AND feedCursor BETWEEN ?3 AND ?4
                 """,
                 [@handle, call.session_key, first, last]
               )

      assert {:ok, [[^last]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")

      for analyzed <- [false, true] do
        if analyzed, do: assert({:ok, _} = DB.query(db, "ANALYZE"))
        sql = Tightbeam.Wakes.due_scan_sql()
        assert {:ok, [[3000]]} = DB.query(db, "SELECT count(*) FROM (" <> sql <> ")", [1])
        assert {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, [1])
        details = Enum.map(plan, &List.last/1)
        refute Enum.any?(details, &Regex.match?(~r/SCAN (e|d)\b/, &1)), inspect(details)

        for table <- ["e", "d"] do
          assert Enum.any?(
                   details,
                   &(String.contains?(&1, "SEARCH " <> table <> " USING") and
                       String.contains?(&1, "wakeId=?"))
                 ),
                 inspect(details)
        end
      end
    end
  end

  test "superseded-terminal lookup uses the sender and target index", %{db: db} do
    assert {:ok, rows} =
             DB.query(
               db,
               "EXPLAIN QUERY PLAN SELECT 1 FROM harklight_pending_supersedes WHERE senderId=?1 AND messageId=?2 LIMIT 1",
               ["sender", "request"]
             )

    assert Enum.any?(rows, fn row ->
             List.last(row) =~
               "SEARCH harklight_pending_supersedes USING COVERING INDEX harklight_pending_supersedes_target"
           end)
  end

  test "schema backfills preexisting pending supersede targets and deduplicates them", %{
    db: db,
    call: call
  } do
    op = Tightbeam.Id.uuid4()

    payload =
      JSON.encode!(%{
        request: %{
          message: %{
            sender_id: "sender",
            message_id: "replacement",
            supersedes: ["request", "request"]
          }
        }
      })

    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, op, payload)

    assert :ok = DB.execute(db, "DROP INDEX harklight_pending_supersedes_target")

    assert :ok = DB.execute(db, "DROP TABLE harklight_pending_supersedes")
    assert :ok = DB.execute(db, "DROP TABLE harklight_pending_supersedes_migration")
    assert :ok = HarklightWakes.ensure_schema(db)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_pending_supersedes WHERE opId=?1", [op])

    assert {:ok, _} = DB.query(db, "DELETE FROM harklight_pending_supersedes WHERE opId=?1", [op])

    assert {:ok, _} = DB.query(db, "DELETE FROM harklight_pending_supersedes_migration")

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER fail_harklight_pending_supersedes_marker
             BEFORE INSERT ON harklight_pending_supersedes_migration
             BEGIN
               SELECT RAISE(ABORT, 'simulated interrupted migration');
             END;
             """)

    assert {:error, _} = HarklightWakes.ensure_schema(db)

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM harklight_pending_supersedes WHERE opId=?1", [op])

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM harklight_pending_supersedes_migration")

    assert :ok = DB.execute(db, "DROP TRIGGER fail_harklight_pending_supersedes_marker")

    assert :ok = HarklightWakes.ensure_schema(db)
    assert :ok = HarklightWakes.ensure_schema(db)

    assert {:ok, [[^op, "sender", "request"]]} =
             DB.query(
               db,
               "SELECT opId,senderId,messageId FROM harklight_pending_supersedes WHERE opId=?1",
               [op]
             )

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_pending_supersedes WHERE opId=?1", [op])

    assert :ok = HarklightWakes.capture_line(db, @handle, terminal(1, "request"))

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_held_terminals WHERE eventId='1'")
  end

  test "preparing a settled pending send does not restore supersede targets", %{
    db: db,
    call: call
  } do
    op = Tightbeam.Id.uuid4()

    payload =
      JSON.encode!(%{
        request: %{
          message: %{sender_id: "sender", message_id: "replacement", supersedes: ["request"]}
        }
      })

    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, op, payload)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM harklight_pending_supersedes WHERE opId=?1", [op])

    assert {:ok, %{wake_effect: "none"}} = HarklightLifecycle.record_refused(db, op)
    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, op, payload)

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM harklight_pending_supersedes WHERE opId=?1", [op])
  end

  test "superseding another session leaves its terminal wake and never acknowledges it", %{
    db: db,
    call: call,
    main: main
  } do
    other_handle = "e0205d95-f840-460f-951e-2a0f995be13d"

    other_call = %{
      call
      | session_key: main.session_key,
        principal: {:session, main.session_key},
        transport_session_key: main.session_key
    }

    op = Tightbeam.Id.uuid4()

    payload =
      JSON.encode!(%{
        request: %{
          session_handle: other_handle,
          message: %{sender_id: "sender", message_id: "foreign"}
        }
      })

    HarklightWakes.prepare_send(db, other_call, op, payload)

    assert %{state: "registered"} =
             HarklightWakes.bind_send(
               db,
               other_call,
               op,
               payload,
               "{}",
               other_handle,
               "sender",
               "foreign"
             )

    terminal =
      terminal(1, "foreign")
      |> JSON.decode!()
      |> Map.put("session_handle", other_handle)
      |> JSON.encode!()

    send_fixture =
      lifecycle_runner(db,
        before_commit: fn ->
          assert :ok = HarklightWakes.capture_line(db, other_handle, terminal)
        end
      )

    runner = fn
      ["message-get", "--sender-id", "sender", "--message-id", "foreign"] ->
        frame(%{
          message: %{item_id: "foreign", sender: "sender", session: other_handle, revision: 1}
        })

      args ->
        send_fixture.(args)
    end

    assert %{supersedes: [%{effect: "other_session"}]} =
             HarklightSend.send_request(
               db,
               %{
                 call
                 | params: %{
                     harklight_session: @handle,
                     message_type: "request",
                     reply: true,
                     sender_id: "sender",
                     title: "Replacement",
                     supersedes: ["foreign"]
                   }
               },
               runner: runner
             )

    refute_receive {:acked, _}

    assert {:ok, [[recipient, prompt]]} =
             DB.query(db, "SELECT sessionKey,prompt FROM wakes WHERE wakeId LIKE 'w_harklight_%'")

    assert recipient == main.session_key
    assert prompt =~ "superseded"
  end

  test "a missing migrated supersede target warns while the remaining targets proceed", %{
    db: db,
    call: call
  } do
    assert %{state: "registered"} = bind_extra(db, call, "missing")
    migrated_from_01!(db)
    opened_under_02!(db)
    send_fixture = lifecycle_runner(db, warnings: [%{message_id: "external", reason: "closed"}])

    runner = fn
      ["message-get", "--sender-id", "sender", "--message-id", "missing"] ->
        missing_legacy_item()

      ["send", "--prepare" | fields] = args ->
        assert Enum.take(fields, -4) == [
                 "--supersedes",
                 "server-item",
                 "--supersedes",
                 "external"
               ]

        send_fixture.(args)

      ["message-get" | _] = args ->
        change_setup_reply(args)

      args ->
        send_fixture.(args)
    end

    call = %{
      call
      | params: %{
          harklight_session: @handle,
          sender_id: "sender",
          title: "Replacement",
          message_type: "fyi",
          supersedes: ["missing", "request", "external", "missing"]
        }
    }

    assert %{
             outcome: "committed",
             supersedes: [
               %{message_id: "missing", effect: "unchanged", reason: "unknown"},
               %{message_id: "request", effect: "ended"},
               %{message_id: "external", effect: "unchanged", reason: "closed"}
             ]
           } = HarklightSend.send_request(db, call, runner: runner)
  end

  test "a prepare failure has no invented message ID and shows unchanged supersede effects", %{
    db: db,
    call: call
  } do
    result =
      HarklightSend.send_request(
        db,
        %{
          call
          | params: %{
              harklight_session: @handle,
              message_type: "request",
              reply: true,
              sender_id: "sender",
              title: "Replacement",
              supersedes: ["request", "request"]
            }
        },
        runner: fn
          ["send", "--prepare" | _] -> raise "executable unavailable"
          args -> lifecycle_runner(db).(args)
        end
      )

    assert %{
             outcome: "failed",
             wake_effect: "none",
             supersedes: [%{message_id: "request", effect: "unchanged"}],
             reason: reason
           } = result

    refute Map.has_key?(result, :message_id)
    assert reason =~ "could not complete"
    assert reason =~ "not sent"
    assert result.sender_id == "sender"
  end

  test "message and conversation follows overlap once per session and entry", %{
    db: db,
    call: call,
    main: main
  } do
    follower = follower_session(db, main, "agent:follower:one")
    second_follower = follower_session(db, main, "agent:follower:two")
    message_call = follow_call(call, follower, %{message_id: "request"})
    conversation_call = follow_call(call, follower, %{handle: @handle})
    runner = lifecycle_runner(db)

    assert %{
             command: "follow",
             following: "message",
             outcome: "committed",
             wake_effect: "subscribed",
             message_id: "request",
             handle: @handle,
             sender_id: "sender"
           } = follow_for_test(db, message_call, runner: runner)

    assert %{outcome: "committed", following: "conversation", wake_effect: "subscribed"} =
             follow_for_test(db, conversation_call, runner: runner)

    assert %{outcome: "committed", wake_effect: "kept"} =
             follow_for_test(db, message_call, runner: runner)

    assert %{outcome: "committed", wake_effect: "subscribed"} =
             follow_for_test(
               db,
               follow_call(call, second_follower, %{message_id: "request"}),
               runner: runner
             )

    assert %{outcome: "committed", wake_effect: "kept"} =
             follow_for_test(db, follow_call(call, call, %{message_id: "request"}),
               runner: runner
             )

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_wake_follows WHERE sessionKey=?1 AND kind='message'",
               [call.session_key]
             )

    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "Reply"))

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_wake_deliveries WHERE handle=?1 AND eventId='1' AND sessionKey=?2",
               [@handle, follower.session_key]
             )

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_wake_deliveries WHERE handle=?1 AND eventId='1' AND sessionKey=?2",
               [@handle, second_follower.session_key]
             )

    assert {:ok, [[owner_prompt]]} =
             DB.query(db, "SELECT prompt FROM wakes WHERE sessionKey=?1", [call.session_key])

    assert {:ok, [[follower_prompt]]} =
             DB.query(db, "SELECT prompt FROM wakes WHERE sessionKey=?1", [follower.session_key])

    assert follower_prompt == owner_prompt

    assert Enum.count(
             follow_for_test(db, conversation_call, runner: runner).subscriptions,
             &(&1.follower == follower.session_key and &1.kind == "conversation" and
                 &1.state == "open")
           ) == 1
  end

  test "a follow starts at its transaction and does not gain earlier captured entries", %{
    db: db,
    call: call,
    main: main
  } do
    follower = follower_session(db, main, "agent:follower:coverage")
    runner = lifecycle_runner(db)
    entry = event(1, "discussion", "Already captured")

    assert :ok = HarklightWakes.capture_line(db, @handle, entry)

    assert %{outcome: "committed"} =
             follow_for_test(db, follow_call(call, follower, %{message_id: "request"}),
               runner: runner
             )

    assert :ok = HarklightWakes.capture_line(db, @handle, entry)

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [follower.session_key])

    assert :ok = HarklightWakes.capture_line(db, @handle, event(2, "discussion", "New reply"))

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [follower.session_key])
  end

  test "unknown and unresolved messages refuse without recording a follow", %{
    db: db,
    call: call,
    main: main
  } do
    follower = follower_session(db, main, "agent:follower:unknown")
    runner = lifecycle_runner(db)

    assert %{outcome: "refused", wake_effect: "none", reason: message_reason} =
             follow_for_test(db, follow_call(call, follower, %{message_id: "raw-message"}),
               runner: runner
             )

    assert message_reason =~
             "only messages and conversations sent through tightbeam harklight-send"

    assert %{outcome: "refused", wake_effect: "none", reason: handle_reason} =
             follow_for_test(db, follow_call(call, follower, %{handle: "raw-handle"}),
               runner: runner
             )

    assert handle_reason =~
             "only messages and conversations sent through tightbeam harklight-send"

    pending_op = Tightbeam.Id.uuid4()

    pending_payload =
      JSON.encode!(%{
        request: %{
          session_handle: @handle,
          message: %{sender_id: "sender", message_id: "pending-message"}
        }
      })

    assert %{state: "pending"} =
             HarklightWakes.prepare_send(db, call, pending_op, pending_payload)

    assert %{
             outcome: "refused",
             wake_effect: "none",
             message_id: "pending-message",
             reason: unresolved_reason
           } =
             follow_for_test(
               db,
               follow_call(call, follower, %{message_id: "pending-message"}),
               runner: runner
             )

    assert unresolved_reason =~ "is unresolved"
    assert unresolved_reason =~ "tightbeam harklight-settle --message pending-message"

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_follows WHERE sessionKey=?1", [
               follower.session_key
             ])
  end

  test "an answered item remains followable and accepts a later chat", %{
    db: db,
    call: call,
    main: main,
    session: session
  } do
    follower = follower_session(db, main, "agent:follower:answered")

    answer = %{
      "kind" => "message",
      "rev" => 12,
      "data" => %{
        "item_id" => "request",
        "session" => @handle,
        "revision" => 1,
        "sender" => "sender",
        "terminal" => %{"state" => "answered", "at_ms" => 172, "answer" => nil}
      }
    }

    assert :ok = HarklightWakes.capture_feed(db, @handle, 12, [answer], :live)
    follow_call = follow_call(call, follower, %{handle: @handle})

    assert %{outcome: "committed", wake_effect: "subscribed"} =
             follow_for_test(db, follow_call,
               runner: fn argv -> flunk("unexpected read: #{inspect(argv)}") end
             )

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               15,
               [feed_chat(15, "request", "chat")],
               :live
             )

    assert {:ok, [["active"]]} = DB.query(db, "SELECT state FROM harklight_wake_handles")

    assert {:ok, receivers} =
             DB.query(db, """
             SELECT d.sessionKey FROM harklight_wake_deliveries d
             JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId
             WHERE e.entryKind='discussion' ORDER BY d.sessionKey
             """)

    assert Enum.sort(receivers) == Enum.sort([[follower.session_key], [session.session_key]])
  end

  test "following requires the existing conversation origin host rule", %{
    db: db,
    call: call,
    main: main
  } do
    follower = follower_session(db, main, "agent:follower:remote-origin")

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET host='other-host' WHERE handle=?1",
               [@handle]
             )

    result =
      follow_for_test(
        db,
        follow_call(call, follower, %{message_id: "request"}),
        runner: fn _ -> flunk("status must not run outside the conversation origin host") end
      )

    assert %{
             command: "follow",
             following: "message",
             outcome: "failed",
             wake_effect: "none",
             message_id: "request",
             handle: @handle,
             sender_id: "sender",
             code: "harklight_origin_unavailable"
           } = result

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_follows WHERE sessionKey=?1", [
               follower.session_key
             ])
  end

  test "self supersede delivers follower terminals and keeps conversation follows open",
       %{db: db, call: call, main: main} do
    message_follower = follower_session(db, main, "agent:follower:message")
    conversation_follower = follower_session(db, main, "agent:follower:conversation")
    runner = lifecycle_runner(db)

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, message_follower, %{message_id: "request"}),
               runner: runner
             )

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, conversation_follower, %{handle: @handle}),
               runner: runner
             )

    supersede_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "request",
          reply: true,
          sender_id: "sender",
          title: "Replacement",
          supersedes: ["request"]
        }
    }

    assert %{outcome: "committed", supersedes: [%{effect: "ended"}]} =
             HarklightSend.send_request(db, supersede_call, runner: runner)

    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_superseded(1, "request")], :live)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [
               message_follower.session_key
             ])

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [
               conversation_follower.session_key
             ])

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [call.session_key])

    assert {:ok, [["ended"]]} =
             DB.query(
               db,
               "SELECT state FROM harklight_wake_follows WHERE sessionKey=?1 AND kind='message'",
               [message_follower.session_key]
             )

    assert {:ok, [["open"]]} =
             DB.query(
               db,
               "SELECT state FROM harklight_wake_follows WHERE sessionKey=?1 AND kind='conversation'",
               [conversation_follower.session_key]
             )

    HarklightLifecycle.process_terminals(db, runner: runner)
    refute_receive {:acked, _}

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               2,
               [
                 put_in(
                   feed_chat(2, "request", "chat-2"),
                   ["data", "text"],
                   "Old conversation entry"
                 )
               ],
               :live
             )

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [call.session_key])

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [
               message_follower.session_key
             ])

    assert {:ok, [[2]]} =
             DB.query(
               db,
               "SELECT count(*) FROM wakes WHERE sessionKey=?1",
               [conversation_follower.session_key]
             )

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               3,
               [
                 put_in(
                   feed_chat(3, "replacement", "chat-3"),
                   ["data", "text"],
                   "Replacement reply"
                 )
               ],
               :live
             )

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [
               message_follower.session_key
             ])

    assert {:ok, [[3]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [
               conversation_follower.session_key
             ])
  end

  test "another-session supersede wakes the sender and message followers but excludes the caller",
       %{db: db, call: call, main: main} do
    message_follower = follower_session(db, main, "agent:follower:other-message")
    caller = follower_session(db, main, "agent:follower:other-caller")
    runner = lifecycle_runner(db)

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, message_follower, %{message_id: "request"}),
               runner: runner
             )

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, caller, %{handle: @handle}),
               runner: runner
             )

    payload =
      JSON.encode!(%{
        request: %{
          message: %{
            sender_id: "sender",
            message_id: "replacement-other",
            supersedes: ["request"]
          }
        }
      })

    assert {:ok, effects} =
             DB.transaction(db, fn txn ->
               HarklightLifecycle.send_committed_in_txn(
                 txn,
                 caller.session_key,
                 "cross-session-operation",
                 payload,
                 JSON.encode!(%{supersedes_warnings: []})
               )
             end)

    assert [%{effect: "other_session"}] = effects.supersedes
    assert :ok = HarklightWakes.capture_line(db, @handle, terminal(1, "request"))

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [call.session_key])

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [
               message_follower.session_key
             ])

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [caller.session_key])

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_subscription_ends WHERE senderId='sender' AND messageId='request'"
             )

    assert :ok =
             HarklightWakes.capture_line(
               db,
               @handle,
               event(2, "discussion", "Still open to sender")
             )

    assert {:ok, [[2]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [call.session_key])

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [
               message_follower.session_key
             ])

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [caller.session_key])
  end

  test "retract ends message follows and preserves pending deliveries for each recipient", %{
    db: db,
    call: call,
    main: main
  } do
    follower = follower_session(db, main, "agent:follower:retract")
    conversation_follower = follower_session(db, main, "agent:follower:retract-conversation")

    assert %{outcome: "committed"} =
             follow_for_test(db, follow_call(call, follower, %{message_id: "request"}),
               runner: lifecycle_runner(db)
             )

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, conversation_follower, %{handle: @handle}),
               runner: lifecycle_runner(db)
             )

    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "Pending reply"))
    record = HarklightLifecycle.lookup(db, "request")
    effects = HarklightLifecycle.retract_committed(db, record, "retract-operation")

    assert effects.wake_effect == "ended"

    assert Enum.map(effects.pending_delivery, & &1.session_key) |> Enum.sort() ==
             Enum.sort([
               call.session_key,
               follower.session_key,
               conversation_follower.session_key
             ])

    assert {:ok, [["ended"]]} =
             DB.query(
               db,
               "SELECT state FROM harklight_wake_follows WHERE sessionKey=?1 AND kind='message'",
               [follower.session_key]
             )

    assert {:ok, [["open"]]} =
             DB.query(
               db,
               "SELECT state FROM harklight_wake_follows WHERE sessionKey=?1 AND kind='conversation'",
               [conversation_follower.session_key]
             )

    assert %{state: "registered"} = bind_extra(db, call, "next-request")

    assert :ok =
             HarklightWakes.capture_line(
               db,
               @handle,
               event(2, "discussion", "After retract", "next-request")
             )

    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM harklight_wake_entries")

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [follower.session_key])

    assert {:ok, [[2]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [
               conversation_follower.session_key
             ])
  end

  test "an open follow restores listening after restart when its sender session is retired", %{
    db: db,
    call: call,
    main: main
  } do
    follower = follower_session(db, main, "agent:follower:restart")

    assert %{outcome: "committed"} =
             follow_for_test(
               db,
               follow_call(call, follower, %{message_id: "request"}),
               runner: lifecycle_runner(db)
             )

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_wake_handles SET vendorSessionId='saved-vendor' WHERE handle=?1",
               [@handle]
             )

    assert {:ok, _} =
             DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               call.session_key
             ])

    test_pid = self()

    listener = fn manager, handle, vendor_id ->
      send(test_pid, {:listener_started, handle, vendor_id})
      :ok = GenServer.call(manager, {:feed_ready, handle})

      receive do
        :stop -> :ok
      end
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})

    assert_receive {:listener_started, @handle, "saved-vendor"}, @manager_event_bound_ms
    assert :ok = HarklightWakes.capture_line(db, @handle, event(1, "discussion", "After restart"))

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE sessionKey=?1", [follower.session_key])
  end

  test "Handoff receipt follows prompt dispatch for each person entry on the delivered turn", %{
    db: db,
    main: main,
    session: session
  } do
    follower = follower_session(db, main, "agent:follower:receipt")
    owner_turn = running_receipt_turn!(db, session.session_key)
    follower_turn = running_receipt_turn!(db, follower.session_key)

    receipt_fixture_entry!(
      db,
      @handle,
      "101",
      session.session_key,
      owner_turn.seq,
      "discussion",
      "person"
    )

    receipt_fixture_entry!(
      db,
      @handle,
      "102",
      session.session_key,
      owner_turn.seq,
      "terminal",
      "person"
    )

    receipt_fixture_entry!(
      db,
      @handle,
      "103",
      session.session_key,
      owner_turn.seq,
      "terminal",
      "server"
    )

    receipt_fixture_entry!(db, @handle, "104", session.session_key, nil, "discussion", "person")

    receipt_fixture_entry!(
      db,
      @handle,
      "105",
      follower.session_key,
      follower_turn.seq,
      "discussion",
      "person"
    )

    receipt_fixture_entry!(
      db,
      @handle,
      "106",
      session.session_key,
      owner_turn.seq,
      "discussion",
      "agent"
    )

    test_pid = self()

    runner = fn args ->
      send(test_pid, {:receipt, args})
      receipt_success()
    end

    assert :ok =
             receipt_for_test(
               db,
               owner_turn.seq,
               session.session_key,
               session.display_name,
               runner: runner
             )

    refute_receive {:receipt, _args}

    record_prompt_dispatched!(db, owner_turn)

    assert :ok =
             receipt_for_test(
               db,
               owner_turn.seq,
               session.session_key,
               session.display_name,
               runner: runner
             )

    assert_receive {:receipt,
                    ["receipt", "--item-id", "request", "--entry-id", "101", "--agent", "Origin"]},
                   @manager_event_bound_ms

    assert_receive {:receipt, ["receipt", "--item-id", "request", "--agent", "Origin"]},
                   @manager_event_bound_ms

    refute_receive {:receipt, _args}

    record_prompt_dispatched!(db, follower_turn)

    assert :ok =
             receipt_for_test(
               db,
               follower_turn.seq,
               follower.session_key,
               follower.display_name,
               runner: runner
             )

    assert_receive {:receipt,
                    [
                      "receipt",
                      "--item-id",
                      "request",
                      "--entry-id",
                      "105",
                      "--agent",
                      agent_name,
                      "--rerouted"
                    ]},
                   @manager_event_bound_ms

    assert agent_name == follower.display_name

    refute_receive {:receipt, _args}
  end

  test "Handoff receipt follows discussion retry lineage without treating dispatch as custody receipt",
       %{
         db: db,
         session: session
       } do
    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "1")], :live)

    assert {:ok, [[root]]} = DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries")
    first = deliver_discussion_turn!(db, root, session.session_key)
    assert :ok = Ledger.finish(db, first.seq, "failed", nil, owner_lease: first.owner_lease)
    test_pid = self()

    runner = fn args ->
      send(test_pid, {:retry_receipt, args})
      receipt_success()
    end

    Enum.reduce(1..2, root, fn attempt, source ->
      assert {:ok, [[retry]]} =
               DB.query(db, "SELECT retryWakeId FROM wake_retry_attempts WHERE wakeId=?1", [
                 source
               ])

      turn = deliver_discussion_turn!(db, retry, session.session_key)
      assert :ok = Ledger.stamp_adapter(db, turn.seq, 1)

      assert :ok =
               receipt_for_test(
                 db,
                 turn.seq,
                 session.session_key,
                 session.display_name,
                 runner: runner
               )

      refute_receive {:retry_receipt, _}
      record_prompt_dispatched!(db, turn)

      assert :ok =
               receipt_for_test(
                 db,
                 turn.seq,
                 "agent:unrelated",
                 "Other",
                 runner: runner
               )

      refute_receive {:retry_receipt, _}

      assert :ok =
               receipt_for_test(
                 db,
                 turn.seq,
                 session.session_key,
                 session.display_name,
                 runner: runner
               )

      if attempt == 1 do
        assert_receive {:retry_receipt,
                        [
                          "receipt",
                          "--item-id",
                          "request",
                          "--entry-id",
                          "1",
                          "--agent",
                          "Origin"
                        ]},
                       @manager_event_bound_ms
      end

      refute_receive {:retry_receipt, _}

      terminal = if attempt == 1, do: "failed_unknown", else: "delivered"
      assert :ok = Ledger.finish(db, turn.seq, terminal, nil, owner_lease: turn.owner_lease)

      if attempt == 1 do
        assert {:ok, [[next]]} =
                 DB.query(db, "SELECT retryWakeId FROM wake_retry_attempts WHERE wakeId=?1", [
                   retry
                 ])

        assert is_binary(next)
      else
        assert {:ok, [["acted", nil]]} =
                 DB.query(
                   db,
                   "SELECT outcome,retryWakeId FROM wake_retry_attempts WHERE wakeId=?1",
                   [retry]
                 )
      end

      retry
    end)
  end

  test "Harklight wake instructions leave Handoff receipt to the receiving system", %{db: db} do
    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "1")], :live)

    assert {:ok, [[prompt]]} = DB.query(db, "SELECT prompt FROM wakes")

    assert prompt =~
             "tightbeam harklight-reply --handle #{@handle} --request request --in-reply-to v2_"

    assert prompt =~ "tightbeam harklight-ack --handle #{@handle} --event v2_"
    refute prompt =~ "harklight-agent receipt"
  end

  defp follow_for_test(db, call, opts),
    do: HarklightFollows.follow(db, call, Keyword.put(opts, :activate, false))

  defp running_receipt_turn!(db, session_key) do
    message_id = "receipt-test-#{System.unique_integer([:positive])}"

    assert {:ok, seq} =
             Ledger.enqueue(db, %{
               session_key: session_key,
               message_id: message_id,
               origin: "process:tightbeam",
               prompt: "Handoff receipt fixture turn"
             })

    assert {:ok, %{seq: ^seq, owner_lease: _lease} = turn} =
             Ledger.claim_next(db, session_key, "receipt-test")

    assert :ok = Ledger.stamp_adapter(db, seq, 1)
    turn
  end

  defp health_receipt_redelivery!(db, receiver, lineage, original_dispatched \\ false) do
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @handle,
               1,
               [feed_chat(1, "request", "health-chat")],
               :live
             )

    assert {:ok, [[wake]]} =
             DB.query(db, "SELECT wakeId FROM harklight_wake_deliveries WHERE sessionKey=?1", [
               receiver.session_key
             ])

    Wakes.schedule(db, %{
      session_key: receiver.session_key,
      origin: "agent:peer",
      prompt: "Mixed carrier fixture",
      due_at: 1,
      class: "fyi"
    })

    Tightbeam.NoticeBatcher.recover(db, System.system_time(:millisecond) + 1_000)
    assert {:ok, original} = Ledger.claim_next(db, receiver.session_key, "original-receipt")
    assert original.wake_id != wake
    assert original.prompt =~ "Mixed carrier fixture"

    if original_dispatched do
      assert :ok = Ledger.stamp_adapter(db, original.seq, 1)
      record_prompt_dispatched!(db, original, "Original display")
    end

    assert :ok = Ledger.finish(db, original.seq, "failed", nil, owner_lease: original.owner_lease)

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               Wakes.record_health_redelivery_source_in_txn(txn, original.seq, "unclassified")
             end)

    if lineage == :cycle_release, do: mark_receipt_cycle_release!(db, receiver, original.seq)

    assert {:ok, healthy} =
             Ledger.enqueue(db, %{
               session_key: receiver.session_key,
               message_id: "normal-restoration-turn",
               origin: "agent:peer",
               prompt: "Normal restoration"
             })

    assert {:ok, %{seq: ^healthy} = restoration} =
             Ledger.claim_next(db, receiver.session_key, "restoration-test")

    assert :ok =
             Ledger.finish(db, healthy, "delivered", nil, owner_lease: restoration.owner_lease)

    assert {:ok, 1} =
             DB.transaction(db, fn txn ->
               Wakes.redeliver_pending_health_intents_in_txn(txn, receiver, restoration)
             end)

    assert {:ok, [[normal, cycle]]} =
             DB.query(
               db,
               "SELECT redeliveryTurnSeq,cycleReleaseTurnSeq FROM health_redelivery_attempts WHERE sourceTurnSeq=?1",
               [original.seq]
             )

    replacement =
      case {lineage, normal, cycle} do
        {:restoration, seq, nil} when is_integer(seq) -> seq
        {:cycle_release, nil, seq} when is_integer(seq) -> seq
      end

    assert {:ok, [["queued", nil]]} =
             DB.query(db, "SELECT status,wakeId FROM turns WHERE seq=?1", [replacement])

    {wake, original, replacement}
  end

  defp mark_receipt_cycle_release!(db, receiver, original) do
    observation = %{
      correlation_id: "fixture-health-open",
      harness: to_string(receiver.harness),
      host: receiver.host,
      failure_class: "auth-dead",
      evidence_kind: "authoritative-provider",
      session_key: receiver.session_key,
      observed_at: System.system_time(:millisecond),
      cause: "Test provider refusal",
      principal: "process:tightbeam"
    }

    assert {:opened, _} = Tightbeam.HarnessHealth.observe(db, observation)
    correlation = "fixture-health-resolution"

    assert {:resolved, _} =
             Tightbeam.HarnessHealth.resolve(db, %{
               observation
               | correlation_id: correlation,
                 cause: "Test provider recovery"
             })

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE health_redelivery_attempts SET cycleReleaseCorrelation=?2 WHERE sourceTurnSeq=?1",
               [original, correlation]
             )
  end

  defp record_prompt_dispatched!(db, turn, name \\ nil) do
    detail = if name, do: %{v: 1, harklight_receipt_agent: name}, else: %{v: 1}

    assert :ok =
             TurnLifecycle.append(db, turn.seq, %{
               event_key: "prompt:dispatched",
               producer_event_id: "fixture:receipt:#{turn.seq}",
               kind: "prompt_dispatched",
               stage: "prompt",
               outcome: "dispatched",
               cause: "acp:port-write",
               principal: "process:tightbeam",
               owner_lease: turn.owner_lease,
               adapter_gen: 1,
               acp_request_id: turn.seq,
               detail: detail
             })
  end

  defp receipt_fixture_entry!(db, handle, event_id, session_key, turn_seq, kind, author) do
    wake_id = "receipt_fixture_#{event_id}_#{System.unique_integer([:positive])}"

    assert %{wake_id: ^wake_id} =
             Wakes.schedule(db, %{
               wake_id: wake_id,
               session_key: session_key,
               origin: "process:tightbeam",
               prompt: "Handoff receipt fixture entry",
               due_at: System.system_time(:millisecond)
             })

    if is_integer(turn_seq) do
      assert {:ok, _} =
               DB.query(db, "UPDATE wakes SET deliveredTurnSeq=?2 WHERE wakeId=?1", [
                 wake_id,
                 turn_seq
               ])
    end

    cursor = String.to_integer(event_id)

    raw_line =
      if kind == "terminal" do
        JSON.encode!(%{
          "kind" => "message",
          "item_id" => "request",
          "data" => %{"terminal" => %{"state" => "answered"}}
        })
      else
        JSON.encode!(%{
          "kind" => "entry",
          "item_id" => "request",
          "data" => %{"entry_id" => event_id}
        })
      end

    assert {:ok, _} =
             DB.query(
               db,
               """
               INSERT INTO harklight_wake_entries
                 (handle,eventId,feedCursor,senderId,messageId,requestRevision,entryKind,entryAuthor,rawLine,wakeId,capturedAt)
               VALUES(?1,?2,?3,'sender','request',1,?4,?5,?6,?7,?8)
               """,
               [
                 handle,
                 event_id,
                 cursor,
                 kind,
                 author,
                 raw_line,
                 wake_id,
                 System.system_time(:millisecond)
               ]
             )

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_wake_deliveries(handle,eventId,sessionKey,wakeId) VALUES(?1,?2,?3,?4)",
               [handle, event_id, session_key, wake_id]
             )

    :ok
  end

  defp receipt_for_test(db, seq, session_key, _name, opts) do
    case DB.query(db, "SELECT 1 FROM turns WHERE seq=?1 AND sessionKey=?2", [seq, session_key]) do
      {:ok, [[1]]} ->
        runner = opts |> Keyword.fetch!(:runner) |> receipt_fixture_runner()
        assert {:ok, false} = HarklightReceipts.drain(db, MapSet.new([seq]), runner: runner)

      {:ok, []} ->
        :ok
    end

    :ok
  end

  defp receipt_fixture_runner(caller_runner) do
    fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "fixture-journal"})

      ["retry", "--op-id", op, "--journal-id", journal] ->
        {JSON.encode!(%{kind: "operation_absent", op_id: op, journal_id: journal}), 1}

      ["receipt" | _] = args ->
        {argv, ["--op-id", op]} = Enum.split(args, -2)
        {reply, 0} = caller_runner.(argv)
        frame(Map.put(JSON.decode!(reply), "op_id", op))
    end
  end

  defp receipt_result(op) do
    frame(%{kind: "committed", operation: "receipt", op_id: op, response: %{status: "recorded"}})
  end

  defp receipt_success do
    {JSON.encode!(%{
       "kind" => "committed",
       "operation" => "receipt",
       "response" => %{"status" => "recorded"}
     }), 0}
  end

  defp assert_change_recovery(db, call, command, params) do
    request_call = %{call | params: params}
    settle_call = %{call | params: %{message_id: "request"}}
    parent = self()

    uncertain_runner = fn
      [^command | _] = args ->
        op_id = List.last(args)

        assert {:ok, [[payload, nil, "pending"]]} =
                 DB.query(
                   db,
                   "SELECT payload,result,state FROM harklight_send_operations WHERE opId=?1",
                   [op_id]
                 )

        decoded = JSON.decode!(payload)
        assert decoded["operation_kind"] == "change"
        assert decoded["command"] == command
        assert decoded["message_id"] == "request"
        assert decoded["request"] == args

        if entry = params[:in_reply_to] do
          assert ["--in-reply-to", entry] in Enum.chunk_every(args, 2, 1, :discard)
          assert decoded["in_reply_to"] == entry
        end

        send(parent, {:external_change_request, command, args})

        if params[:in_reply_to] do
          change_committed(command, op_id, "server-item", 2)
        else
          {JSON.encode!(%{kind: "outcome_unknown", op_id: op_id}), 7}
        end

      args ->
        change_setup_reply(args)
    end

    assert %{
             command: ^command,
             outcome: "outcome_unknown",
             op_id: op_id,
             reason: reason
           } = HarklightSend.change_request(db, request_call, command, runner: uncertain_runner)

    assert reason =~ "harklight-settle"
    assert_receive {:external_change_request, ^command, saved_request}, @manager_event_bound_ms

    assert %{op_id: ^op_id, request: ^saved_request, state: "pending"} =
             HarklightLifecycle.lookup_change(db, "request")

    no_op = fn _ -> flunk("unresolved change operation ran a new request") end

    assert %{outcome: "refused", code: "harklight_operation_unresolved"} =
             HarklightSend.change_request(db, request_call, command, runner: no_op)

    if params[:in_reply_to] do
      assert %{outcome: "outcome_unknown", code: "harklight_result_mismatch", op_id: ^op_id} =
               HarklightSend.settle(db, settle_call,
                 runner: fn ["retry", "--op-id", ^op_id, "--journal-id", "journal-test"] ->
                   correlated_change_frame(command, op_id, "different-entry")
                 end
               )

      assert %{op_id: ^op_id, state: "pending"} = HarklightLifecycle.lookup_change(db, "request")

      assert {:ok, []} =
               DB.query(
                 db,
                 "SELECT state FROM harklight_subscription_ends WHERE messageId='request'"
               )
    end

    settled =
      HarklightSend.settle(db, settle_call,
        runner: fn args ->
          assert args == ["retry", "--op-id", op_id, "--journal-id", "journal-test"]

          assert %{op_id: ^op_id, request: ^saved_request, state: "pending"} =
                   HarklightLifecycle.lookup_change(db, "request")

          case params[:in_reply_to] do
            nil -> change_committed(command, op_id, "server-item", 2)
            entry -> correlated_change_frame(command, op_id, entry)
          end
        end
      )

    assert %{
             command: "settle",
             settled_command: ^command,
             outcome: "committed",
             op_id: ^op_id
           } = settled

    assert %{op_id: ^op_id, request: ^saved_request, state: "committed"} =
             HarklightLifecycle.lookup_change(db, "request")

    assert :ok = HarklightSend.recover_pending(db, runner: no_op)

    assert %{outcome: "refused", reason: reason} =
             HarklightSend.settle(db, settle_call, runner: no_op)

    assert reason =~ "already settled as committed"

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM harklight_send_operations WHERE json_extract(payload,'$.operation_kind')='change' AND json_extract(payload,'$.message_id')=?1",
               ["request"]
             )
  end

  defp correlated_change_frame(command, op, entry) do
    frame(%{
      kind: "committed",
      operation: command,
      op_id: op,
      response: %{
        rev: 12,
        message: %{item_id: "server-item", revision: 2},
        entry: %{
          item_id: "server-item",
          entry_id: entry,
          author: "person",
          kind: "reply",
          delivery: %{acted: true}
        }
      }
    })
  end

  defp change_committed(operation, key, item, revision) do
    frame(%{
      kind: "committed",
      operation: operation,
      op_id: key,
      response: %{rev: 12, message: %{item_id: item, revision: revision}}
    })
  end

  defp change_setup_reply(["journal-id"]),
    do: frame(%{kind: "journal", journal_id: "journal-test"})

  defp change_setup_reply(["message-get", "--sender-id", "sender", "--message-id", "request"]),
    do: frame(%{message: %{item_id: "server-item", sender: "sender", session: @handle}})

  defp send_prepared_frame(op, handle, prepared) do
    frame(%{
      kind: "prepared",
      operation: "send",
      op_id: op,
      request_id: op,
      session_handle: handle,
      prepared: prepared
    })
  end

  defp send_committed_frame(op, handle, sender, item, prepared) do
    frame(%{
      kind: "committed",
      operation: "send",
      op_id: op,
      request_id: op,
      item_id: item,
      prepared: prepared,
      response: %{rev: 1, message: %{item_id: item, sender: sender, session: handle, revision: 1}}
    })
  end

  defp frame(value, status \\ 0), do: {JSON.encode!(value) <> "\n", status}

  defp projection_failure(operation, op_id, request_id) do
    frame(
      %{
        kind: "outcome_unknown",
        operation: operation,
        op_id: op_id,
        status: 500,
        error: "internal_error",
        retryable: false,
        request_id: request_id
      },
      7
    )
  end

  defp missing_legacy_item do
    {reply, 0} =
      frame(%{kind: "refused", operation: "message-get", status: 404, error: "not_found"})

    {reply <> ~s|server returned HTTP 404: Some("not_found") (request ID None)\n|, 2}
  end

  @tag satellite_origin: true
  test "native read, ack, reply and result use only prompts dispatched to the owner or follower",
       %{db: db, call: owner, main: main} do
    follower = follower_session(db, main, "agent:native-follower")
    Org.set_host(db, follower.session_key, "satellite")
    foreign = follower_session(db, main, "agent:native-unrelated")
    follower_call = follow_call(owner, follower, %{message_id: "request"})

    assert %{outcome: "committed", wake_effect: "subscribed"} =
             follow_for_test(db, follower_call, [])

    bind_extra(db, owner, "other")
    bind_extra(db, owner, "closed")

    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "chat")], :live)

    assert {:ok, [[chat]]} = DB.query(db, "SELECT eventId FROM harklight_wake_entries")

    assert {:ok, [[prompt], [prompt]]} =
             DB.query(
               db,
               """
               SELECT w.prompt FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId
               WHERE d.eventId=?1
               """,
               [chat]
             )

    deny_runner = fn args -> flunk("unexpected Agent command: #{inspect(args)}") end
    ack = %{handle: @handle, event_id: chat}
    reply = native_write_params(chat, %{body: "Details"})

    assert %{outcome: "refused", code: "harklight_event_unknown"} =
             HarklightAgentActions.acknowledge(db, %{owner | params: ack}, runner: deny_runner)

    native_dispatch(db, owner.session_key, chat, false)
    assert %{output: ""} = HarklightAgentActions.read(db, %{owner | params: %{handle: @handle}})

    native_dispatch(db, follower.session_key, chat)

    [private, answer, closed] =
      for frame <- [
            feed_chat(2, "other", "private"),
            native_answer(3),
            feed_superseded(4, "closed")
          ] do
        assert :ok = HarklightWakes.capture_feed(db, @handle, frame["rev"], [frame], :live)

        assert {:ok, [[event]]} =
                 DB.query(
                   db,
                   "SELECT eventId FROM harklight_wake_entries ORDER BY feedCursor DESC LIMIT 1"
                 )

        native_dispatch(db, owner.session_key, event)
        if frame["rev"] == 3, do: native_dispatch(db, follower.session_key, event)
        event
      end

    result = native_write_params(answer, %{status: "received"})

    for {action, params} <- [
          {:read, %{handle: @handle}},
          {:acknowledge, ack},
          {:reply, reply},
          {:result, result}
        ] do
      args = [db, follow_call(owner, foreign, params)]
      args = if action == :read, do: args, else: args ++ [[runner: deny_runner]]
      assert %{code: "harklight_origin_mismatch"} = apply(HarklightAgentActions, action, args)
    end

    assert %{code: "harklight_event_unknown"} =
             HarklightAgentActions.acknowledge(
               db,
               %{follower_call | params: %{ack | event_id: private}},
               runner: deny_runner
             )

    assert %{code: "harklight_action_unsupported"} =
             HarklightAgentActions.acknowledge(
               db,
               %{owner | params: %{ack | event_id: closed}},
               runner: deny_runner
             )

    for {session_call, expected} <- [
          {owner, [private, answer, closed]},
          {follower_call, [chat, answer]}
        ] do
      assert %{outcome: "received", output: output} =
               HarklightAgentActions.read(db, %{session_call | params: %{handle: @handle}})

      assert Enum.map(String.split(output, "\n"), &JSON.decode!(&1)["event_id"]) == expected

      caller_chat = if session_call == owner, do: private, else: chat
      item = if session_call == owner, do: "other", else: "request"
      entry = if session_call == owner, do: "private", else: "chat"
      params = %{reply | request_id: item, in_reply_to: caller_chat}
      status = if session_call == owner, do: "received", else: "applied"
      result = %{result | status: status}

      assert %{code: "harklight_event_mismatch"} =
               HarklightAgentActions.reply(
                 db,
                 %{session_call | params: %{params | request_id: "wrong"}},
                 runner: deny_runner
               )

      assert %{code: "harklight_event_mismatch"} =
               HarklightAgentActions.result(
                 db,
                 %{session_call | params: %{result | request_id: "wrong"}},
                 runner: deny_runner
               )

      for event <- [caller_chat, answer] do
        assert %{outcome: "acknowledged", event_id: ^event} =
                 HarklightAgentActions.acknowledge(
                   db,
                   %{session_call | params: %{ack | event_id: event}},
                   runner: deny_runner
                 )
      end

      assert %{outcome: "committed"} =
               HarklightAgentActions.reply(db, %{session_call | params: params},
                 runner:
                   native_runner(fn
                     [
                       "reply",
                       "--item-id",
                       ^item,
                       "--in-reply-to",
                       ^entry,
                       "--body",
                       "Details",
                       "--op-id",
                       op
                     ] ->
                       native_commit("reply", op, item, entry, "Details")
                   end)
               )

      assert %{outcome: "committed"} =
               HarklightAgentActions.result(db, %{session_call | params: result},
                 runner:
                   native_runner(fn
                     ["result", "--item-id", "request", "--status", ^status, "--op-id", op] ->
                       native_commit("result", op, "request", 100, status)
                   end)
               )
    end
  end

  test "native ack settles the saved dispatch receipt with the original attribution", %{
    db: db,
    call: call
  } do
    assert :ok =
             HarklightWakes.capture_feed(db, @handle, 1, [feed_chat(1, "request", "chat")], :live)

    assert {:ok, [[event]]} = DB.query(db, "SELECT eventId FROM harklight_wake_entries")
    native_dispatch(db, call.session_key, event, true, false)
    caller = self()

    runner =
      native_runner(fn
        [
          "receipt",
          "--item-id",
          "request",
          "--entry-id",
          "chat",
          "--agent",
          "Origin",
          "--op-id",
          op
        ] ->
          send(caller, {:write_receipt, op})
          frame(%{kind: "outcome_unknown", operation: "receipt", op_id: op}, 7)
      end)

    assert %{outcome: "outcome_unknown"} =
             HarklightAgentActions.acknowledge(
               db,
               %{call | params: %{handle: @handle, event_id: event}},
               runner: runner
             )

    assert_receive {:write_receipt, op}, @manager_event_bound_ms

    assert %{outcome: "acknowledged"} =
             HarklightAgentActions.acknowledge(
               db,
               %{call | params: %{handle: @handle, event_id: event}},
               runner: fn ["retry", "--op-id", ^op, "--journal-id", "native-journal"] ->
                 receipt_result(op)
               end
             )

    assert {:ok, [[^op, completed]]} =
             DB.query(db, "SELECT opId,completedAt FROM harklight_handoff_receipts")

    assert is_integer(completed)
  end

  for {action, command, argument, changed} <-
        [
          {:reply, "reply", %{body: "Details"}, %{body: "Other details"}},
          {:result, "result", %{status: "received"}, %{status: "applied"}}
        ] do
    test "native #{command} recovers an acted write only through its saved Agent journal",
         %{db: db, call: call} do
      action = unquote(action)
      command = unquote(command)
      input = if action == :reply, do: feed_chat(1, "request", "chat"), else: native_answer(1)
      assert :ok = HarklightWakes.capture_feed(db, @handle, 1, [input], :live)
      assert {:ok, [[event]]} = DB.query(db, "SELECT eventId FROM harklight_wake_entries")
      native_dispatch(db, call.session_key, event)
      params = native_write_params(event, unquote(Macro.escape(argument)))
      test_pid = self()
      committed = start_supervised!({Agent, fn -> nil end})

      runner =
        native_runner(fn args ->
          assert hd(args) == command
          op = List.last(args)
          send(test_pid, {:native_write, op})
          Agent.update(committed, fn _ -> op end)
          raise "response lost after Agent committed"
        end)

      assert %{outcome: "outcome_unknown", op_id: op} =
               apply(HarklightAgentActions, action, [
                 db,
                 %{call | params: params},
                 [runner: runner]
               ])

      assert_receive {:native_write, ^op}, @manager_event_bound_ms

      for settlement <- [
            %{op_id: op},
            %{message_id: "unrecorded-item", op_id: op},
            %{message_id: "unrecorded-item", op_id: String.upcase(op)}
          ] do
        assert %{outcome: "refused", code: "harklight_native_action"} =
                 HarklightSend.settle(db, %{call | params: settlement},
                   runner: fn args -> send(test_pid, {:generic_agent_call, args}) end
                 )

        refute_received {:generic_agent_call, _}
      end

      retry = %{call | params: Map.put(params, :op_id, op)}
      changed = %{call | params: Map.merge(retry.params, unquote(Macro.escape(changed)))}

      deny_runner = fn args ->
        flunk("changed or cached action reached Agent: #{inspect(args)}")
      end

      assert %{outcome: "refused", code: "harklight_send_mismatch"} =
               apply(HarklightAgentActions, action, [db, changed, [runner: deny_runner]])

      assert {:ok, []} = HarklightWakes.pending_send_attempts(db)

      wrong_journal = fn ["retry", "--op-id", ^op, "--journal-id", "native-journal"] ->
        frame(%{kind: "operation_unresolved", op_id: op, journal_id: "different-journal"}, 7)
      end

      assert %{outcome: "outcome_unknown", op_id: ^op} =
               apply(HarklightAgentActions, action, [db, retry, [runner: wrong_journal]])

      wrong_absence = fn ["retry", "--op-id", ^op, "--journal-id", "native-journal"] ->
        frame(%{kind: "operation_absent", op_id: op, journal_id: "different-journal"}, 1)
      end

      assert %{outcome: "outcome_unknown", op_id: ^op} =
               apply(HarklightAgentActions, action, [db, retry, [runner: wrong_absence]])

      mismatched = fn ["retry", "--op-id", ^op, "--journal-id", "native-journal"] ->
        {data, 0} =
          if action == :reply,
            do: native_commit(command, op, "request", "wrong-entry", "Details"),
            else: native_commit(command, op, "request", 101, "received")

        {data, 0}
      end

      assert %{outcome: "outcome_unknown", code: "harklight_result_mismatch", op_id: ^op} =
               apply(HarklightAgentActions, action, [db, retry, [runner: mismatched]])

      recover = fn ["retry", "--op-id", ^op, "--journal-id", "native-journal"] ->
        assert Agent.get(committed, & &1) == op

        if action == :reply,
          do: native_commit(command, op, "request", "chat", "Details"),
          else: native_commit(command, op, "request", 100, "received")
      end

      assert %{outcome: "committed", op_id: ^op} =
               saved =
               apply(HarklightAgentActions, action, [db, retry, [runner: recover]])

      assert ^saved = apply(HarklightAgentActions, action, [db, retry, [runner: deny_runner]])

      refused =
        native_runner(fn [^command | _] = args ->
          frame(
            %{
              kind: "refused",
              operation: command,
              op_id: List.last(args),
              error: "already_closed"
            },
            2
          )
        end)

      assert %{outcome: "refused", code: "already_closed", op_id: new_op} =
               apply(HarklightAgentActions, action, [
                 db,
                 %{call | params: params},
                 [runner: refused]
               ])

      refute new_op == op
    end
  end

  defp native_answer(rev) do
    feed_superseded(rev, "request")
    |> put_in(["data", "terminal"], %{"state" => "answered", "at_ms" => 100, "answer" => "Yes"})
  end

  @hosted_handle "5b0f3c3e-8a62-4d2b-9f0e-2a7c1d9e4b11"
  @default_handle "c3d5e7f9-1a2b-4c3d-8e4f-5a6b7c8d9e0f"

  test "a named account carries its send, settlement, change and later send; the default stays unnamed",
       %{db: db, call: call} do
    with_hosted_account!()
    runner = account_runner(self())

    params = %{
      harklight_session: "new",
      sender_id: "sender",
      title: "Update",
      message_type: "fyi"
    }

    assert %{outcome: "failed", code: "harklight_account_unknown"} =
             HarklightSend.send_request(
               db,
               %{call | params: Map.put(params, :account, "missing")},
               runner: runner
             )

    assert agent_accounts() == []

    # A named connection uses its qualified original operation selector.
    hosted_op = send_on_account!(db, call, runner, Map.put(params, :account, "hosted"))

    assert %{outcome: "committed", wake_effect: "kept"} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: hosted_op, base_revision: 1, title: "Revised"}},
               "revise",
               runner: runner
             )

    # A send into the hosted conversation stays on its account without naming it.
    assert %{outcome: "outcome_unknown"} =
             HarklightSend.send_request(
               db,
               %{call | params: %{params | harklight_session: @hosted_handle}},
               runner: runner
             )

    # A change to a message with no send record, in the hosted conversation.
    assert %{outcome: "committed"} =
             HarklightSend.change_request(
               db,
               %{
                 call
                 | params: %{
                     message_id: "unrecorded-item",
                     handle: @hosted_handle,
                     base_revision: 1,
                     title: "Revised"
                   }
               },
               "revise",
               runner: runner
             )

    hosted_calls = agent_accounts()

    assert Enum.map(hosted_calls, &elem(&1, 0)) |> Enum.uniq() |> Enum.sort() ==
             ~w(journal-id message-get retry revise send)

    assert Enum.all?(hosted_calls, &(elem(&1, 1) == "hosted"))

    default_op = send_on_account!(db, call, runner, params)
    assert [_ | _] = default_calls = agent_accounts()
    assert Enum.all?(default_calls, &(elem(&1, 1) == nil))

    assert {:ok, [[hosted_payload]]} =
             DB.query(db, "SELECT payload FROM harklight_send_operations WHERE opId=?1", [
               hosted_op
             ])

    assert %{"account" => "hosted"} = JSON.decode!(hosted_payload)

    assert {:ok, [[default_payload]]} =
             DB.query(db, "SELECT payload FROM harklight_send_operations WHERE opId=?1", [
               default_op
             ])

    refute Map.has_key?(JSON.decode!(default_payload), "account")

    assert %{account: "hosted", command: "revise"} =
             HarklightLifecycle.lookup_change(
               db,
               hosted_op,
               HarklightLifecycle.lookup(db, hosted_op)
             )

    assert {:ok, "hosted"} = Tightbeam.HarklightAccounts.for_handle(db, @hosted_handle)
    assert {:ok, nil} = Tightbeam.HarklightAccounts.for_handle(db, @default_handle)
    assert {:ok, nil} = Tightbeam.HarklightAccounts.for_handle(db, @handle)
  end

  test "handoff receipts and native replies run on the conversation's account", %{
    db: db,
    call: call
  } do
    with_hosted_account!()
    test = self()

    send_on_account!(db, call, account_runner(test), %{
      harklight_session: "new",
      sender_id: "sender",
      title: "Update",
      message_type: "fyi",
      account: "hosted"
    })

    agent_accounts()

    assert :ok =
             HarklightWakes.capture_feed(
               db,
               @hosted_handle,
               1,
               [feed_chat(1, "hosted-item", "chat")],
               :live
             )

    assert {:ok, [[event]]} =
             DB.query(db, "SELECT eventId FROM harklight_wake_entries WHERE handle=?1", [
               @hosted_handle
             ])

    # The attachment instruction the agent runs itself carries the account.
    assert {:ok, [[prompt]]} =
             DB.query(
               db,
               "SELECT w.prompt FROM wakes w JOIN harklight_wake_deliveries d ON d.wakeId=w.wakeId WHERE d.eventId=?1",
               [event]
             )

    assert prompt =~
             "with env HARKLIGHT_IDENTITY_DIR='/hosted-identity' tightbeam harklight-agent file-use --item-id hosted-item"

    turn = native_dispatch(db, call.session_key, event, true, false)

    recording = fn write ->
      fn args, account ->
        send(test, {:agent_account, hd(args), account})
        native_runner(write).(args)
      end
    end

    assert {:ok, false} =
             HarklightReceipts.drain(db, MapSet.new([turn.seq]),
               runner:
                 recording.(fn ["receipt" | _] = args -> receipt_result(List.last(args)) end)
             )

    params = %{
      handle: @hosted_handle,
      request_id: "hosted-item",
      in_reply_to: event,
      body: "Details"
    }

    assert %{outcome: "committed"} =
             HarklightAgentActions.reply(db, %{call | params: params},
               runner:
                 recording.(fn
                   [
                     "reply",
                     "--item-id",
                     "hosted-item",
                     "--in-reply-to",
                     "chat",
                     "--body",
                     "Details",
                     "--op-id",
                     op
                   ] ->
                     native_commit("reply", op, "hosted-item", "chat", "Details")
                 end)
             )

    calls = agent_accounts()
    assert "receipt" in Enum.map(calls, &elem(&1, 0))
    assert "reply" in Enum.map(calls, &elem(&1, 0))
    assert Enum.all?(calls, &(elem(&1, 1) == "hosted"))
  end

  test "each conversation's listener runs the Agent with its own account's settings", %{
    db: db,
    call: call
  } do
    with_hosted_account!()

    send_on_account!(db, call, account_runner(self()), %{
      harklight_session: "new",
      sender_id: "sender",
      title: "Update",
      message_type: "fyi",
      account: "hosted"
    })

    previous = System.get_env("HARKLIGHT_IDENTITY_DIR")
    System.put_env("HARKLIGHT_IDENTITY_DIR", "/default-identity")

    on_exit(fn ->
      if previous,
        do: System.put_env("HARKLIGHT_IDENTITY_DIR", previous),
        else: System.delete_env("HARKLIGHT_IDENTITY_DIR")
    end)

    fake_harklight_agent!("""
    printf '%s %s\\n' "$HARKLIGHT_IDENTITY_DIR" "$*" >> "$0.calls"
    exec sleep 30
    """)

    calls = System.find_executable("harklight-agent") <> ".calls"
    start_supervised!({HarklightWakes, db: db})

    assert eventually(fn ->
             lines = if File.exists?(calls), do: File.read!(calls), else: ""

             lines =~ "/hosted-identity listen --follow --session #{@hosted_handle}" and
               lines =~ "/default-identity listen --follow --session #{@handle}"
           end)

    refute File.read!(calls) =~ "/default-identity listen --follow --session #{@hosted_handle}"
  end

  test "a hosted conversation is marked gone on its own account", %{
    db: db,
    session: session
  } do
    with_hosted_account!()

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE harklight_send_operations SET payload=json_set(payload,'$.account','hosted') WHERE opId=?1",
               [@send_op]
             )

    fake_harklight_agent!("""
    printf '%s %s\n' "$HARKLIGHT_IDENTITY_DIR" "$*" >> "$0.calls"
    """)

    calls = System.find_executable("harklight-agent") <> ".calls"
    test_pid = self()

    listener = fn manager, handle, _vendor_id ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(test_pid, :listener_running)
      receive do: (:never -> :ok)
    end

    start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive :listener_running, @manager_event_bound_ms

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        Org.personal_session_key("owner")
      ])

    assert %{state: "retired"} = Org.retire(db, session.session_key, "user:owner", 60_000)
    :sys.get_state(HarklightWakes)

    assert eventually(fn ->
             File.read(calls) == {:ok, "/hosted-identity session end --session #{@handle}\n"}
           end)
  end

  defp with_hosted_account! do
    previous = Application.fetch_env(:tightbeam, :harklight_accounts)

    Application.put_env(:tightbeam, :harklight_accounts, %{
      "hosted" => %{"HARKLIGHT_IDENTITY_DIR" => "/hosted-identity"}
    })

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_accounts, value)
        :error -> Application.delete_env(:tightbeam, :harklight_accounts)
      end
    end)
  end

  # Sends with an uncertain outcome, then settles the same operation.
  defp send_on_account!(db, call, runner, params) do
    assert %{outcome: "outcome_unknown", op_id: op} =
             HarklightSend.send_request(db, %{call | params: params}, runner: runner)

    item = if params[:account] == "hosted", do: "hosted-item", else: "default-item"

    assert %{outcome: "committed", message_id: ^item} =
             HarklightSend.settle(db, %{call | params: %{op_id: op}}, runner: runner)

    op
  end

  defp agent_accounts(acc \\ []) do
    receive do
      {:agent_account, command, account} -> agent_accounts([{command, account} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Answers as the Server of the account the call was made on, and reports it.
  defp account_runner(test) do
    fn args, account ->
      send(test, {:agent_account, hd(args), account})

      {handle, item} =
        if account == "hosted",
          do: {@hosted_handle, "hosted-item"},
          else: {@default_handle, "default-item"}

      metadata = %{
        "sender" => "sender",
        "session" => handle,
        "message" => %{"message_type" => "fyi", "title" => "Update"},
        "files" => []
      }

      case args do
        ["journal-id"] ->
          frame(%{kind: "journal", journal_id: "journal-1"})

        ["send", "--prepare", "--op-id", key | _] ->
          frame(%{
            kind: "prepared",
            operation: "send",
            op_id: key,
            request_id: key,
            session_handle: handle,
            prepared: metadata
          })

        ["send", "--execute", "--op-id", key] ->
          frame(%{kind: "outcome_unknown", op_id: key}, 7)

        ["retry", "--op-id", key, "--journal-id", "journal-1"] ->
          frame(%{
            kind: "committed",
            operation: "send",
            op_id: key,
            request_id: key,
            item_id: item,
            prepared: metadata,
            response: %{
              rev: 2,
              message: %{item_id: item, revision: 1, session: handle, sender: "sender"}
            }
          })

        ["message-get", "--item-id", lookup] ->
          frame(%{message: %{item_id: lookup, session: handle, sender: "sender"}})

        ["revise", "--item-id", revised | rest] ->
          frame(%{
            kind: "committed",
            operation: "revise",
            op_id: List.last(rest),
            response: %{message: %{item_id: revised, revision: 2}}
          })
      end
    end
  end

  defp native_write_params(event, fields),
    do: Map.merge(%{handle: @handle, request_id: "request", in_reply_to: event}, fields)

  defp native_dispatch(db, session, event, dispatched \\ true, complete_receipt \\ true) do
    assert {:ok, [[wake]]} =
             DB.query(
               db,
               "SELECT wakeId FROM harklight_wake_deliveries WHERE eventId=?1 AND sessionKey=?2",
               [event, session]
             )

    turn = deliver_discussion_turn!(db, wake, session)
    assert :ok = Ledger.stamp_adapter(db, turn.seq, 1)
    if dispatched, do: record_prompt_dispatched!(db, turn)

    if dispatched and complete_receipt do
      assert {:ok, false} =
               HarklightReceipts.drain(db, MapSet.new([turn.seq]),
                 runner:
                   native_runner(fn ["receipt" | _] = args -> receipt_result(List.last(args)) end)
               )
    end

    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    turn
  end

  defp native_runner(write) do
    fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "native-journal"})

      ["retry", "--op-id", op, "--journal-id", "native-journal"] ->
        frame(%{kind: "operation_absent", op_id: op, journal_id: "native-journal"}, 1)

      args ->
        write.(args)
    end
  end

  defp native_commit("reply", op, item, entry, body) do
    frame(%{
      kind: "committed",
      operation: "reply",
      op_id: op,
      response: %{
        entry: %{kind: "reply", author: "origin", item_id: item, in_reply_to: entry, text: body}
      }
    })
  end

  defp native_commit("result", op, item, at, status) do
    frame(%{
      kind: "committed",
      operation: "result",
      op_id: op,
      response: %{
        message: %{item_id: item, terminal: %{state: "answered", at_ms: at}},
        entry: %{
          kind: "result",
          author: "origin",
          item_id: item,
          result: %{status: status, result_ref: op}
        }
      }
    })
  end

  defp bind_extra(db, call, message) do
    op = Tightbeam.Id.uuid4()

    payload =
      JSON.encode!(%{
        request: %{
          protocol: 2,
          session_handle: @handle,
          message: %{sender_id: "sender", message_id: message}
        }
      })

    HarklightWakes.prepare_send(db, call, op, payload)
    HarklightWakes.bind_send(db, call, op, payload, "{}", @handle, "sender", message)
  end

  defp terminal(cursor, message) do
    event(cursor, "terminal", "", message)
    |> JSON.decode!()
    |> Map.put("entry", %{
      "kind" => "terminal",
      "author" => "server",
      "terminal_state" => "superseded"
    })
    |> JSON.encode!()
  end

  # These frames exercise local custody and operation handling, not claims
  # about a deployed Harklight service. Their shape follows the CLI interface.
  defp lifecycle_runner(db, opts \\ []) do
    fn args ->
      case args do
        ["journal-id"] ->
          frame(%{kind: "journal", journal_id: "lifecycle-journal"})

        ["message-get", "--sender-id", sender, "--message-id", id] ->
          frame(%{message: %{item_id: id, sender: sender, session: @handle, revision: 1}})

        ["send", "--prepare" | fields] ->
          {op, metadata} = lifecycle_prepared(fields)

          frame(%{
            kind: "prepared",
            operation: "send",
            op_id: op,
            request_id: op,
            session_handle: @handle,
            prepared: metadata
          })

        ["send", "--execute", "--op-id", op] ->
          lifecycle_execution(db, op, opts)

        ["retry", "--op-id", op, "--journal-id", "lifecycle-journal"] ->
          lifecycle_execution(db, op, opts)

        _ ->
          flunk("unexpected Agent 0.2 fixture command: #{inspect(args)}")
      end
    end
  end

  defp lifecycle_prepared(fields) do
    value = fn flag ->
      fields |> Enum.drop_while(&(&1 != flag)) |> Enum.at(1)
    end

    supersedes =
      Enum.chunk_every(fields, 2, 1, :discard)
      |> Enum.flat_map(fn
        ["--supersedes", id] -> [id]
        _ -> []
      end)

    message = %{title: value.("--title"), message_type: value.("--type"), body: value.("--body")}

    {value.("--op-id"),
     %{
       sender: value.("--sender-id"),
       session: @handle,
       message: message,
       files: [],
       supersedes: supersedes,
       supersedes_local: []
     }}
  end

  defp lifecycle_execution(db, op, opts) do
    assert {:ok, [[payload]]} =
             DB.query(db, "SELECT payload FROM harklight_send_operations WHERE opId=?1", [op])

    if callback = opts[:before_commit], do: callback.()

    cond do
      opts[:unknown] ->
        {JSON.encode!(%{kind: "outcome_unknown", op_id: op}), 7}

      opts[:refused] ->
        {JSON.encode!(%{kind: "refused", operation: "send", op_id: op, error: "invalid_field"}),
         2}

      true ->
        prepared = JSON.decode!(payload)["request"]["prepared"]
        item = opts[:message_id] || "replacement"

        advisories =
          if contradictions = opts[:possible_contradictions],
            do: [Map.put(contradictions, :advisory_type, "possible_contradictions")],
            else: []

        warnings =
          Enum.map(opts[:warnings] || [], fn warning ->
            %{
              item_id: warning[:message_id] || warning["message_id"],
              reason: warning[:reason] || warning["reason"]
            }
          end)

        frame(%{
          kind: "committed",
          operation: "send",
          op_id: op,
          request_id: op,
          item_id: item,
          prepared: prepared,
          response: %{
            rev: 12,
            message: %{
              item_id: item,
              sender: prepared["sender"],
              session: @handle,
              revision: 1,
              advisories: advisories
            },
            supersedes_warnings: warnings
          }
        })
    end
  end

  defp event(id, kind, content, message_id \\ "request") do
    JSON.encode!(%{
      "kind" => "event",
      "session_handle" => @handle,
      "event_id" => Integer.to_string(id),
      "feed_cursor" => id,
      "request" => %{"sender_id" => "sender", "message_id" => message_id},
      "request_revision" => 1,
      "delivered" => false,
      "acted" => false,
      "entry" => %{"kind" => kind, "author" => "person", "content" => content}
    })
  end

  defp follower_session(db, main, key) do
    Org.create(db, %{
      session_key: key,
      display_name: "Follower #{key}",
      owner_user_id: "owner",
      origin: "user:owner",
      spawned_by: main.session_key,
      archetype: "default",
      host: Placement.local_host_name(),
      harness: "codex",
      provider: "openai",
      model: Model.new("fable")
    })
  end

  defp follow_call(call, session, params) do
    %{
      call
      | session_key: session.session_key,
        principal: {:session, session.session_key},
        transport_session_key: session.session_key,
        params: params
    }
  end

  defp fake_harklight_agent!(body, version \\ "0.2.3", opts \\ []) do
    directory =
      Path.join(System.tmp_dir!(), "harklight-agent-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    executable = Path.join(directory, "harklight-agent")

    version_log = if opts[:log_version], do: ~S(printf '%s\n' "$*" >> "$0.calls"; ), else: ""

    File.write!(
      executable,
      "#!/bin/sh\nif [ \"$1\" = --version ]; then #{version_log}echo 'harklight-agent #{version}'; exit 0; fi\n" <>
        older_agent_refusals(version) <> body
    )

    File.chmod!(executable, 0o755)

    previous_path = System.get_env("PATH")
    System.put_env("PATH", Enum.join([directory, previous_path] |> Enum.reject(&is_nil/1), ":"))

    on_exit(fn ->
      if is_nil(previous_path),
        do: System.delete_env("PATH"),
        else: System.put_env("PATH", previous_path)

      File.rm_rf!(directory)
    end)
  end

  # What Agent 0.2.3 and older print for flags they do not know.
  defp older_agent_refusals(version) do
    if Version.compare(version, "0.2.4") == :lt do
      """
      for a in "$@"; do case "$a" in --pending|--on-expired)
        echo "error: unexpected argument '$a' found" >&2; exit 2;;
      esac; done
      """
    else
      ""
    end
  end

  defp fake_harklight_session_end_agent!(exit_status \\ 0, opts \\ []) do
    directory =
      Path.join(
        System.tmp_dir!(),
        "harklight-session-end-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(directory)
    executable = Path.join(directory, "harklight-agent")
    calls = Path.join(directory, "calls.log")

    wait_for_session_end =
      if Keyword.get(opts, :wait_for_session_end, false) do
        "if [ \"$1\" = \"session\" ]; then\n" <>
          "  while [ ! -e \"#{calls}.release\" ]; do sleep 0.01; done\n" <>
          "fi\n"
      else
        ""
      end

    File.write!(
      executable,
      "#!/bin/sh\n" <>
        older_agent_refusals("0.2.3") <>
        "printf '%s\\n' \"$*\" >> \"#{calls}\"\n" <>
        wait_for_session_end <>
        "if [ \"$1\" = \"session\" ]; then printf '%s\\n' '#{exit_status}' > \"#{calls}.exit-status\"; fi\n" <>
        "exit #{exit_status}\n"
    )

    File.chmod!(executable, 0o755)

    previous_path = System.get_env("PATH")
    System.put_env("PATH", Enum.join([directory, previous_path] |> Enum.reject(&is_nil/1), ":"))

    on_exit(fn ->
      File.write!(calls <> ".release", "continue")

      if is_nil(previous_path),
        do: System.delete_env("PATH"),
        else: System.put_env("PATH", previous_path)

      File.rm_rf!(directory)
    end)

    calls
  end

  defp completion_event(handle, cursor, message_id, kind, author, channel \\ nil) do
    entry = %{"kind" => kind, "author" => author}

    entry =
      if kind == "terminal",
        do: Map.merge(entry, %{"terminal_state" => "answered", "terminal_kind" => "answer"}),
        else: Map.put(entry, "content", "message")

    event = %{
      "kind" => "event",
      "session_handle" => handle,
      "event_id" => Integer.to_string(cursor),
      "feed_cursor" => cursor,
      "request" => %{"sender_id" => "sender", "message_id" => message_id},
      "request_revision" => 1,
      "delivered" => false,
      "acted" => false,
      "entry" => entry
    }

    if channel, do: Map.put(event, "channel", channel), else: event
  end

  defp seed_completion_handle(db, session_key, handle, message_id) do
    now = System.system_time(:millisecond)

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_wake_handles(handle,sessionKey,host,state,createdAt,updatedAt) VALUES(?1,?2,?3,'active',?4,?4)",
               [handle, session_key, Placement.local_host_name(), now]
             )

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO harklight_wake_requests(senderId,messageId,handle) VALUES('sender',?1,?2)",
               [message_id, handle]
             )

    assert {:ok, _} =
             DB.query(
               db,
               """
               INSERT INTO harklight_send_operations(opId,sessionKey,host,payload,result,handle,senderId,messageId,state,createdAt,updatedAt)
               VALUES(?1,?2,?3,'{"request":{"protocol":2}}','{}',?4,'sender',?5,'bound',?6,?6)
               """,
               [
                 Tightbeam.Id.uuid4(),
                 session_key,
                 Placement.local_host_name(),
                 handle,
                 message_id,
                 now
               ]
             )
  end

  defp mark_completion_wakes_delivered(db, handle, excluded_sessions \\ []) do
    assert {:ok, rows} =
             DB.query(
               db,
               "SELECT wakeId,sessionKey FROM harklight_wake_deliveries WHERE handle=?1 ORDER BY eventId,sessionKey",
               [handle]
             )

    for [wake_id, session_key] <- Enum.uniq_by(rows, &hd/1),
        session_key not in excluded_sessions do
      assert {:ok, _} =
               DB.query(
                 db,
                 "INSERT INTO turns(sessionKey,messageId,wakeId,origin,prompt,status,createdAt) VALUES(?1,?2,?3,'process:test','delivered source wake','delivered',?4) ON CONFLICT(wakeId) DO UPDATE SET status='delivered'",
                 [session_key, Tightbeam.Id.uuid4(), wake_id, System.system_time(:millisecond)]
               )

      assert {:ok, [[turn_seq]]} =
               DB.query(db, "SELECT seq FROM turns WHERE wakeId=?1", [wake_id])

      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE wakes SET state='fired',firedAt=?3,deliveredTurnSeq=?2 WHERE wakeId=?1",
                 [wake_id, turn_seq, System.system_time(:millisecond)]
               )
    end
  end

  # Returns the listener manager's state once `ready?` holds for it: now, or
  # after a later callback of the manager. A sys debug hook reports each state
  # the manager produces, so no polling window decides the outcome; a loaded
  # runner only makes the wait longer. `ready?` runs in the manager and must not
  # raise.
  defp await_manager_state(manager, ready?) do
    pid = GenServer.whereis(manager)
    test = self()
    id = make_ref()

    debug = fn
      :reported, _event, _name ->
        :reported

      nil, event, _name ->
        state =
          case event do
            {:noreply, state} -> state
            {:out, _reply, _to, state} -> state
            _ -> nil
          end

        if is_map(state) and ready?.(state) do
          send(test, {id, state})
          :reported
        end
    end

    :ok = :sys.install(pid, {id, debug, nil}, @manager_event_bound_ms)
    current = :sys.get_state(pid, @manager_event_bound_ms)

    state =
      if ready?.(current) do
        current
      else
        assert_receive {^id, state}, @manager_event_bound_ms
        state
      end

    :ok = :sys.remove(pid, id, @manager_event_bound_ms)
    state
  end

  # A positive wait polls until a deadline only a stuck run reaches, so a loaded
  # runner only makes it slower. Polling is for what sends no event, such as an
  # Agent subprocess's output or a row written by a timer; manager state is
  # awaited with await_manager_state/2.
  defp eventually(fun),
    do: eventually_until(fun, System.monotonic_time(:millisecond) + @manager_event_bound_ms)

  # An explicit attempt count polls for a fixed attempts x 10 ms. Checks that
  # something does not happen use it for their short window.
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end

  defp eventually_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        fun.()

      true ->
        Process.sleep(10)
        eventually_until(fun, deadline)
    end
  end

  @tag :tmp_dir
  test "a child waiting for readiness leaves another conversation free to capture", %{
    db: db,
    session: session,
    tmp_dir: tmp
  } do
    second = "7d737f62-bbd7-4c51-978d-f6ff5b4d8147"
    seed_completion_handle(db, session.session_key, second, "other")
    assert :ok = HarklightWakes.capture_feed(db, second, 0, [], :live)
    helper = Path.join(tmp, "child")
    parent = self()

    File.write!(helper, """
    #!/bin/sh
    case "$*" in
      *#{@handle}*) ;;
      *) printf '%s\n' 'TIGHTBEAM_CHILD_READY' ;;
    esac
    IFS= read -r control
    """)

    File.chmod!(helper, 0o700)

    listener = fn manager, handle, _vendor ->
      args = Tightbeam.HarklightAgent.listen_args(handle, :snapshot, false)

      {:ok, _port, _initial, _token} =
        Tightbeam.HarklightAgent.launch_feed(manager, handle, helper, args)

      :ok =
        GenServer.call(
          manager,
          {:feed_capture, handle, 1, [feed_chat(1, "other", "other-chat")], :baseline},
          @manager_event_bound_ms
        )

      send(parent, {:captured_while_waiting, handle})
      receive do: (:hold -> :ok)
    end

    manager =
      start_supervised!(
        {HarklightWakes,
         db: db, listener: listener, child_opts: [cli_path: helper, base_dir: tmp]}
      )

    assert_receive {:captured_while_waiting, ^second}, @manager_event_bound_ms

    assert %{launch_owners: owners, ports: ports} =
             :sys.get_state(manager, @manager_event_bound_ms)

    assert Map.has_key?(owners, @handle)
    refute Map.has_key?(ports, @handle)

    assert {:ok, [[^second, 1]]} =
             DB.query(db, "SELECT handle,rev FROM harklight_feed_checkpoints")
  end

  test "repeated owner crashes hold only that conversation until manual retry", %{
    db: db,
    call: call,
    session: session
  } do
    second = "7d737f62-bbd7-4c51-978d-f6ff5b4d8147"
    seed_completion_handle(db, session.session_key, second, "other")
    assert :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)
    assert :ok = HarklightWakes.capture_feed(db, second, 0, [], :live)
    parent = self()
    manual = :atomics.new(1, [])
    timeout = @manager_event_bound_ms

    listener = fn
      manager, @handle, _vendor ->
        if :atomics.get(manual, 1) == 0 do
          send(parent, {:owner_crashed, self()})
          exit(:fixture_owner_failure)
        end

        {:ok, ^db, start} = GenServer.call(manager, {:feed_start, @handle}, timeout)
        send(parent, {:manual_resume, self(), start})
        :ok = GenServer.call(manager, {:feed_ready, @handle}, timeout)
        receive do: (:hold -> :ok)

      manager, ^second, _vendor ->
        :ok = GenServer.call(manager, {:feed_ready, second}, timeout)
        send(parent, {:second_ready, self()})
        receive do: (:hold -> :ok)
    end

    opts = [
      db: db,
      listener: listener,
      retry_delays: [1],
      retry_jitter: false,
      feed_start_spacing_ms: 1
    ]

    manager = start_supervised!({HarklightWakes, opts})

    for _ <- 1..4 do
      assert_receive {:owner_crashed, _}, timeout
    end

    assert_receive {:second_ready, second_pid}, timeout

    assert eventually(fn ->
             DB.query(db, "SELECT handle FROM harklight_feed_stops") == {:ok, [[@handle]]}
           end)

    assert %{outcome: "refused", code: "listener_owner_crash_limit"} =
             HarklightWakes.restore_listener(db, call, @handle)

    assert Process.alive?(manager)
    assert Process.alive?(second_pid)

    assert {:ok, [[8]]} =
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints WHERE handle=?1", [@handle])

    refute_received {:owner_crashed, _}

    :ok = stop_supervised(HarklightWakes)
    :atomics.put(manual, 1, 1)
    start_supervised!({HarklightWakes, opts})

    assert %{outcome: "refused", code: "listener_owner_crash_limit"} =
             HarklightWakes.restore_listener(db, call, @handle)

    assert %{counts: %{listening: 1}} =
             HarklightWakes.retry_command(db, %{params: %{handle: @handle}})

    assert_received {:manual_resume, _pid, {:after, 8}}
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
    refute_received {:manual_resume, _, _}
  end

  test "a killed listener resumes its committed feed without retrying or duplicating sends", %{
    db: db,
    call: call
  } do
    assert :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    send_call = %{
      call
      | params: %{
          harklight_session: @handle,
          message_type: "fyi",
          title: "Update",
          sender_id: "sender"
        }
    }

    assert %{outcome: "outcome_unknown", op_id: pending_op} =
             HarklightSend.send_request(db, send_call,
               runner: lifecycle_runner(db, unknown: true)
             )

    first = JSON.encode!(feed_chat(9, "request", "first"))
    second = JSON.encode!(feed_chat(10, "request", "second"))

    fake_harklight_agent!("""
    case "$*" in
      'listen --follow --session #{@handle} --after 8')
        printf '%s\n' '#{first}'
        exec sleep 300
        ;;
      'listen --follow --session #{@handle} --after 9')
        printf '%s\n' '#{first}' '#{second}' '{"kind":"caught_up","rev":10}'
        exec sleep 300
        ;;
      *) exit 2 ;;
    esac
    """)

    manager = start_supervised!({HarklightWakes, db: db, retry_delays: [1], retry_jitter: false})
    checkpoint = fn -> DB.query(db, "SELECT rev FROM harklight_feed_checkpoints") end
    assert eventually(fn -> checkpoint.() == {:ok, [[9]]} end)

    worker = :sys.get_state(manager, @manager_event_bound_ms).workers[@handle]
    monitor = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, @manager_event_bound_ms
    assert eventually(fn -> checkpoint.() == {:ok, [[10]]} end)

    assert {:ok, [[2]]} =
             DB.query(db, "SELECT count(*) FROM harklight_wake_entries WHERE handle=?1", [@handle])

    read_sends = fn ->
      DB.query(
        db,
        "SELECT opId,state FROM harklight_send_operations WHERE opId IN (?1,?2) ORDER BY state,opId",
        [@send_op, pending_op]
      )
    end

    assert read_sends.() == {:ok, [[@send_op, "bound"], [pending_op, "pending"]]}

    parent = self()
    committed = lifecycle_runner(db, message_id: "second-request")

    runner = fn ["retry", "--op-id", ^pending_op, "--journal-id", "lifecycle-journal"] = args ->
      send(parent, {:retried, pending_op})
      committed.(args)
    end

    assert :ok = HarklightSend.recover_pending(db, runner: runner)
    assert_received {:retried, ^pending_op}
    assert {:ok, [[_, "bound"], [_, "bound"]]} = read_sends.()
    assert :ok = HarklightSend.recover_pending(db, runner: runner)
    refute_received {:retried, _}
  end

  test "a blocked recovery read leaves another listener free and repeated recovery crashes hold only its conversation",
       %{db: db, call: call, session: session} do
    parent = self()
    timeout = @manager_event_bound_ms
    second = Tightbeam.Id.uuid4()
    proxy = start_supervised!({BlockedRecoveryDB, {db, parent, @handle}})
    assert :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    listener = fn
      manager, @handle, _ ->
        send(parent, {:first_listener, self()})

        receive do
          :fail ->
            :ok

          :recover ->
            :ok = GenServer.call(manager, {:feed_ready, @handle}, timeout)
            receive do: (:finish -> :ok)
        end

      manager, ^second, _ ->
        :ok =
          GenServer.call(
            manager,
            {:feed_capture, second, 1, [feed_chat(1, "other", "entry")], :baseline},
            timeout
          )

        send(parent, {:independent_capture, self()})
        receive do: (:finish -> :ok)
    end

    manager =
      start_supervised!({HarklightWakes, db: proxy, listener: listener, feed_start_spacing_ms: 1})

    assert_receive {:first_listener, original}, timeout
    send(original, :fail)
    assert_receive {:recovery_read_blocked, blocked}, timeout

    seed_completion_handle(db, session.session_key, second, "other")
    HarklightWakes.activate(second)
    assert_receive {:independent_capture, other}, timeout
    assert Process.alive?(blocked)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT rev FROM harklight_feed_checkpoints WHERE handle=?1", [second])

    Process.exit(blocked, :kill)

    for _ <- 1..3 do
      assert_receive {:recovery_read_blocked, replacement}, timeout
      Process.exit(replacement, :kill)
    end

    await_manager_state(manager, fn state ->
      state.failures[@handle] == "listener_owner_crash_limit" and
        not Map.has_key?(state.recovery_owners, @handle)
    end)

    assert %{outcome: "refused", code: "listener_owner_crash_limit"} =
             HarklightWakes.restore_listener(db, call, @handle)

    assert Process.alive?(other)
    refute_received {:first_listener, _}
    refute_received {:recovery_read_blocked, _}

    :ok = GenServer.call(proxy, :release, timeout)
    retry = Task.async(fn -> HarklightWakes.retry_command(db, %{params: %{handle: @handle}}) end)
    assert_receive {:first_listener, resumed}, timeout
    send(resumed, :recover)
    assert %{counts: %{listening: 1}} = Task.await(retry, timeout)
    assert {:ok, []} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
  end

  test "a refused exit custody read preserves a terminal intent and retires its recovery worker",
       %{db: db, call: call} do
    parent = self()

    listener = fn _manager, _handle, _vendor ->
      send(parent, {:listener_started, self()})
      receive do: (:finish -> :ok)
    end

    manager = start_supervised!({HarklightWakes, db: db, listener: listener})
    assert_receive {:listener_started, worker}, @manager_event_bound_ms

    dir = :sys.get_state(manager, @manager_event_bound_ms).custody_dir
    key = :crypto.hash(:sha256, @handle) |> Base.encode16(case: :lower)
    intent = Path.join(dir, key <> ".intent")
    retained = intent <> ".retained"
    terminal = {:harklight_failure, {"listener_stopped", "identity_revoked"}, "listen", "revoked"}

    HarklightFeedCustody.remember(
      dir,
      @handle,
      {terminal, System.system_time(:millisecond), true}
    )

    :ok = HarklightFeedCustody.retry_write(dir, @handle)
    File.rename!(intent, retained)
    File.mkdir!(intent)

    send(worker, :finish)

    await_manager_state(manager, fn state ->
      match?({:read_exit, _, _}, state.retry_actions[@handle])
    end)

    assert {:error, :eisdir} = HarklightFeedCustody.pending(dir, @handle)
    assert File.dir?(intent)
    refute_received {:listener_started, _}

    File.rmdir!(intent)
    File.rename!(retained, intent)

    await_manager_state(manager, fn state ->
      state.failures[@handle] == terminal and not Map.has_key?(state.recovery_owners, @handle)
    end)

    assert %{outcome: "refused", code: "harklight_feed_stopped"} =
             HarklightWakes.restore_listener(db, call, @handle)

    assert {:ok, [[@handle]]} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
    refute File.exists?(intent)
    refute_received {:listener_started, _}
  end

  test "listener replacement settles a revoked drain after a refused custody read", %{
    db: db,
    call: call
  } do
    assert :ok = HarklightWakes.capture_feed(db, @handle, 8, [], :live)

    fake_harklight_agent!("""
    if [ "$1 $2" = "session end" ]; then exit 0; fi
    printf '%s\n' "$*" >> "$0.calls"
    printf '%s\n' '{"kind":"caught_up","rev":8}'
    while [ ! -e "$0.revoke" ]; do sleep 0.02; done
    printf '%s\n' 'agent feed closed: revoked' >&2
    exec sleep 300
    """)

    manager =
      start_supervised!({HarklightWakes, db: db, retry_delays: [1], retry_jitter: false})

    port = await_listener_port()
    state = :sys.get_state(manager, @manager_event_bound_ms)
    worker = state.workers[@handle]
    agent = System.find_executable("harklight-agent")
    key = :crypto.hash(:sha256, @handle) |> Base.encode16(case: :lower)
    intent = Path.join(state.custody_dir, key <> ".intent")
    File.mkdir_p!(intent)
    assert {:error, :eisdir} = HarklightFeedCustody.pending(state.custody_dir, @handle)

    1 = :erlang.trace(worker, true, [:receive])
    File.touch!(agent <> ".revoke")

    assert_receive {:trace, ^worker, :receive, {^port, {:data, bytes}}}, @manager_event_bound_ms
    assert bytes =~ "agent feed closed: revoked"

    HarklightWakes.activate(@handle, true)

    await_manager_state(manager, fn state ->
      match?({:read_exit, _, {:replace, :new_request}}, state.retry_actions[@handle])
    end)

    set_origin_state!(db, call.session_key, "retired")

    await_manager_state(manager, fn state ->
      match?({:read_exit, _, :recover}, state.retry_actions[@handle])
    end)

    expected = "listen --follow --session #{@handle} --after 8\n"
    assert File.read!(agent <> ".calls") == expected
    File.rmdir!(intent)

    await_manager_state(manager, fn state ->
      match?(
        {:harklight_failure, {_, "identity_revoked"}, _, _},
        state.failures[@handle]
      ) and not Map.has_key?(state.recovery_owners, @handle)
    end)

    assert {:ok, [[@handle]]} = DB.query(db, "SELECT handle FROM harklight_feed_stops")
    assert {:ok, [[8]]} = DB.query(db, "SELECT rev FROM harklight_feed_checkpoints")

    set_origin_state!(db, call.session_key, "active")
    HarklightWakes.origin_ready(call.session_key)

    assert %{outcome: "refused", code: "harklight_feed_stopped"} =
             HarklightWakes.restore_listener(db, call, @handle)

    await_manager_state(manager, fn state ->
      not Map.has_key?(state.workers, @handle) and
        not List.keymember?(state.admission_queue, @handle, 0)
    end)

    assert File.read!(agent <> ".calls") == expected
  end
end
