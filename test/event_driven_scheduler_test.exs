defmodule Tightbeam.EventDrivenSchedulerTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureLog
  alias Tightbeam.{DB, Ledger, NoticeBatcher, Wakes}

  defmodule OverloadedDeliveryDB do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, opts}

    def handle_call({:transaction_then, _prepare, _commit}, _from, {_db, parent} = state) do
      send(parent, :delivery_overloaded)
      {:reply, {:error, %DB.Overloaded{}}, state}
    end

    def handle_call(request, _from, {db, _parent} = state) do
      {:reply, GenServer.call(db, request), state}
    end
  end

  defmodule MissRaceDB do
    use GenServer
    def start_link(args), do: GenServer.start_link(__MODULE__, args)
    def init(args), do: {:ok, args}

    def handle_call(request, _from, {db, opts} = state) do
      result = GenServer.call(db, request)

      case result do
        {:ok, [{%{wake_id: _}, recipient, _} | _]} ->
          NoticeBatcher.recover(db, System.system_time(:millisecond), opts, recipient)

        _ ->
          :ok
      end

      {:reply, result, state}
    end
  end

  # Forwards every request to the real owner and counts the write
  # transactions a pass sends it.
  defmodule CountingDB do
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, {db, 0}}

    def handle_call(:reset, _from, {db, _count}), do: {:reply, :ok, {db, 0}}
    def handle_call(:writes, _from, {_db, count} = state), do: {:reply, count, state}

    def handle_call(request, _from, {db, count}) do
      count =
        if is_tuple(request) and
             elem(request, 0) in [:transaction, :transaction_then, :transaction_until],
           do: count + 1,
           else: count

      {:reply, GenServer.call(db, request, :infinity), {db, count}}
    end
  end

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)
    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})
    lane_name = :"event_lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane_name})

    :ok =
      DB.execute(db, """
      INSERT INTO users(userId,isAdmin,createdAt) VALUES ('owner',1,1);
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES ('recipient','recipient','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1);
      """)

    %{
      misses_before: Tightbeam.SchedulerMisses.count(),
      db: db,
      delivery_opts: [conn_registry: registry, lane_manager: lane_name]
    }
  end

  defp scheduler(ctx, extra \\ []) do
    parent = self()

    start_supervised!(
      {Wakes,
       Keyword.merge(
         [
           db: ctx.db,
           name: Tightbeam.WakeScheduler,
           deliver: fn wake ->
             send(parent, {:delivered, wake.wake_id, System.system_time(:millisecond)})
           end,
           internal_consumers: %{
             "test" => fn wake ->
               send(parent, {:delivered, wake.wake_id, System.system_time(:millisecond)})
             end
           },
           delivery_opts: ctx.delivery_opts
         ],
         extra
       )}
    )
  end

  defp trace_due_timer(pid) do
    parent = self()

    debug = fn
      previous, {:noreply, %{timer: timer, deadline: due}}, _name when is_reference(timer) ->
        if timer != previous, do: send(parent, {:timer_armed, pid, due, timer})
        timer

      previous, {:in, {:timeout, timer, :due}}, _name ->
        send(parent, {:due_timer_received, pid, timer})
        previous

      previous, _event, _name ->
        previous
    end

    :ok = :sys.install(pid, {:deadline_test, debug, nil}, 30_000)

    on_exit(fn ->
      if Process.alive?(pid), do: :sys.remove(pid, :deadline_test, 30_000)
    end)
  end

  defp await_due_timer(pid, due) do
    # Capture arming in the scheduler, so an observer that resumes after expiry
    # can use buffered evidence even though the live timer has already changed.
    assert_receive {:timer_armed, ^pid, ^due, timer}, 30_000
    assert is_reference(timer)
    assert_receive {:due_timer_received, ^pid, ^timer}, 30_000
    # Order state inspection behind the timeout handler. The observation bounds
    # do not relax either test's real delivery-lateness assertions.
    :sys.get_state(pid, 30_000)
    :sys.remove(pid, :deadline_test, 30_000)
  end

  defp wake(db, due_at, extra \\ %{}) do
    Wakes.schedule(
      db,
      Map.merge(
        %{
          session_key: "recipient",
          origin: "system",
          prompt: "scheduled notice",
          due_at: due_at,
          sender_scheduled: true
        },
        extra
      )
    )
  end

  defp eventually(fun, attempts \\ 250) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end

  defp delivered_turn(db, wake_id) do
    {:ok, [[seq]]} = DB.query(db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [wake_id])
    seq
  end

  defp turns_for(db, session_key) do
    {:ok, rows} =
      DB.query(db, "SELECT seq FROM turns WHERE sessionKey=?1 ORDER BY seq", [session_key])

    Enum.map(rows, &hd/1)
  end

  # The batch carrier's delivered turn, when the notice was batched.
  defp source_turns(db, wake_id) do
    for %{delivery_wake_id: carrier} <- NoticeBatcher.source_refs(db, wake_id),
        is_binary(carrier),
        seq = delivered_turn(db, carrier),
        do: seq
  end

  defp busy(db) do
    {:ok, _} =
      Ledger.enqueue(db, %{
        session_key: "recipient",
        message_id: "busy",
        origin: "user:owner",
        prompt: "working"
      })

    {:ok, turn} = Ledger.claim_next(db, "recipient", "testhost")
    turn
  end

  for follow_up_rows <- [false, true] do
    describe "a committed condition fact, follow-up data rows #{follow_up_rows}" do
      setup do
        previous = Application.fetch_env(:tightbeam, :follow_up_data_rows)
        Application.put_env(:tightbeam, :follow_up_data_rows, unquote(follow_up_rows))

        on_exit(fn ->
          case previous do
            {:ok, value} -> Application.put_env(:tightbeam, :follow_up_data_rows, value)
            :error -> Application.delete_env(:tightbeam, :follow_up_data_rows)
          end
        end)
      end

      test "is evaluated from its commit when its filer dies before the nudge", ctx do
        scheduler(ctx, fact_hold_ms: 200)
        # Only the fact can fire this wake: its fallback deadline is far away.
        pending =
          wake(ctx.db, 4_102_444_800_000, %{condition_kind: "ready", condition_after_id: 0})

        _ = :sys.get_state(Tightbeam.WakeScheduler)

        # The production filing path, whose nudge is lost: it is addressed to a
        # scheduler that is not running, and the filer then exits.
        {filer, ref} =
          spawn_monitor(fn ->
            %{fact_id: fact_id} =
              Tightbeam.ConditionFacts.file(ctx.db, :no_running_scheduler, %{
                kind: "ready",
                origin: "user:owner"
              })

            exit({:filer_gone, fact_id})
          end)

        assert_receive {:DOWN, ^ref, :process, ^filer, {:filer_gone, fact_id}}
        assert eventually(fn -> delivered_turn(ctx.db, pending.wake_id) != nil end)
        seq = delivered_turn(ctx.db, pending.wake_id)
        assert turns_for(ctx.db, "recipient") == [seq]
        assert source_turns(ctx.db, pending.wake_id) in [[], [seq]]

        # Evaluating it again, by a nudge and by a repeated handoff, delivers
        # nothing more.
        :ok = Wakes.fire_matching(Tightbeam.WakeScheduler, fact_id)
        GenServer.cast(Tightbeam.WakeScheduler, {:fact_committed, fact_id})
        Process.sleep(400)
        _ = :sys.get_state(Tightbeam.WakeScheduler)
        assert delivered_turn(ctx.db, pending.wake_id) == seq
        assert turns_for(ctx.db, "recipient") == [seq]
      end

      test "waits for a live filer's nudge, which cancels the hold", ctx do
        scheduler(ctx, fact_hold_ms: 200)

        pending =
          wake(ctx.db, 4_102_444_800_000, %{condition_kind: "ready", condition_after_id: 0})

        _ = :sys.get_state(Tightbeam.WakeScheduler)

        %{fact_id: _fact_id} =
          Tightbeam.ConditionFacts.file(ctx.db, Tightbeam.WakeScheduler, %{
            kind: "ready",
            origin: "user:owner"
          })

        # The filer's own nudge came first and released the commit's hold.
        assert :sys.get_state(Tightbeam.WakeScheduler).committed_facts == %{}
        assert eventually(fn -> delivered_turn(ctx.db, pending.wake_id) != nil end)
        seq = delivered_turn(ctx.db, pending.wake_id)

        Process.sleep(400)
        _ = :sys.get_state(Tightbeam.WakeScheduler)
        assert turns_for(ctx.db, "recipient") == [seq]
      end
    end
  end

  test "condition delivery overload defers the pass without advancing either cursor", ctx do
    pending = wake(ctx.db, 1, %{condition_kind: "ready", condition_after_id: 0})

    assert {:ok, [[fact_id]]} =
             DB.query(
               ctx.db,
               "INSERT INTO condition_facts(ts,kind,origin) VALUES (1,'ready','system') RETURNING id"
             )

    assert {:ok, [[before_fact]]} = DB.query(ctx.db, "SELECT afterFact FROM scheduler_state")
    assert fact_id > before_fact
    proxy = start_supervised!({OverloadedDeliveryDB, {ctx.db, self()}})
    timer = make_ref()

    state = %{
      db: proxy,
      timer: timer,
      deadline: nil,
      retries: %{},
      retry_attempts: %{},
      scanned_through: -1,
      internal_consumers: %{},
      deliver: fn _ -> flunk("delivery must not run") end,
      delivery_opts: ctx.delivery_opts,
      batch: 100
    }

    assert {:noreply, next} = Wakes.handle_info({:timeout, timer, :due}, state)
    assert_received :delivery_overloaded
    assert next.scanned_through == state.scanned_through
    assert next.retries[:pass] > System.system_time(:millisecond)
    assert :erlang.read_timer(next.timer) >= 900
    :erlang.cancel_timer(next.timer)
    assert {:ok, [[^before_fact]]} = DB.query(ctx.db, "SELECT afterFact FROM scheduler_state")
    assert Wakes.get(ctx.db, pending.wake_id).state == "pending"
    assert Wakes.get(ctx.db, pending.wake_id).fired_at == nil
  end

  for column <- ~w(predicate recognitionEvidence recognitionTransition) do
    test "malformed #{column} defers one internal wake while other wakes deliver", ctx do
      bad = wake(ctx.db, 1, %{consumer: "test"})
      good = wake(ctx.db, 2, %{consumer: "test"})
      column = unquote(column)

      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE wakes SET #{column}='{' WHERE wakeId=?1", [bad.wake_id])

      pid = scheduler(ctx)

      for _attempt <- 1..2 do
        log = capture_log(fn -> assert :ok = Wakes.fire_due(pid, 30_000) end)
        assert log =~ "wake due delivery deferred for #{bad.wake_id}: JSON.DecodeError"
      end

      good_id = good.wake_id
      assert_received {:delivered, ^good_id, _}
      assert Process.alive?(pid)

      assert {:ok, [["pending", "{"]]} =
               DB.query(ctx.db, "SELECT state,#{column} FROM wakes WHERE wakeId=?1", [bad.wake_id])
    end
  end

  for {column, value} <- [
        {"conditionKind", ""},
        {"conditionAfterId", nil},
        {"recognitionEvidence", "{"}
      ] do
    test "bad condition #{column} does not stop fallback candidates or ordinary delivery", ctx do
      bad = wake(ctx.db, 1, %{condition_kind: "ready", condition_after_id: 0})
      sibling = wake(ctx.db, 2, %{condition_kind: "other-ready", condition_after_id: 0})
      good = wake(ctx.db, 3, %{consumer: "test"})

      assert {:ok, [[fact_id]]} =
               DB.query(
                 ctx.db,
                 "INSERT INTO condition_facts(ts,kind,origin) VALUES (1,'unrelated','system') RETURNING id"
               )

      column = unquote(column)

      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE wakes SET #{column}=?2 WHERE wakeId=?1", [
                 bad.wake_id,
                 unquote(value)
               ])

      log =
        capture_log(fn ->
          pid = scheduler(ctx)
          assert :ok = Wakes.fire_due(pid)
          assert_receive {:delivered, id, _}, 1_000
          assert id == good.wake_id
          assert Process.alive?(pid)
        end)

      assert log =~ bad.wake_id

      assert {:ok, [["pending", nil]]} =
               DB.query(ctx.db, "SELECT state,firedAt FROM wakes WHERE wakeId=?1", [bad.wake_id])

      assert {:ok, [[after_fact]]} = DB.query(ctx.db, "SELECT afterFact FROM scheduler_state")
      assert after_fact == fact_id
      assert Wakes.get(ctx.db, sibling.wake_id).fired_at != nil
    end
  end

  test "malformed source metadata does not stop unrelated wake delivery", ctx do
    bad = wake(ctx.db, 1, %{origin: "remedy:broken"})
    good = wake(ctx.db, 2, %{consumer: "test"})

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE wakes SET recognitionTransition='{' WHERE wakeId=?1", [
               bad.wake_id
             ])

    log =
      capture_log(fn ->
        pid = scheduler(ctx)
        assert :ok = Wakes.fire_due(pid)
        assert_receive {:delivered, id, _}, 1_000
        assert id == good.wake_id
        assert Process.alive?(pid)
      end)

    assert log =~ bad.wake_id
  end

  test "an empty scheduler sleeps without database calls between events", ctx do
    pid = scheduler(ctx)
    # The one-time delivery backfill completes before measuring idle work.
    Process.sleep(300)
    :sys.get_state(pid)
    1 = :erlang.trace(pid, true, [:send, {:tracer, self()}])

    try do
      refute_receive {:trace, ^pid, :send, {:"$gen_call", _, _}, _}, 1_200
    after
      :erlang.trace(pid, false, [:send])
    end

    assert :sys.get_state(pid).timer == nil
  end

  @tag timeout: 60_000
  test "a wake inserted after boot fires at its ten second deadline without a tick", ctx do
    pid = scheduler(ctx)
    trace_due_timer(pid)
    later = wake(ctx.db, System.system_time(:millisecond) + 60_000, %{consumer: "test"})
    due = System.system_time(:millisecond) + 10_000
    scheduled = wake(ctx.db, due, %{consumer: "test"})
    await_due_timer(pid, due)
    assert_received {:delivered, id, fired_at}
    assert id == scheduled.wake_id
    assert fired_at >= due
    assert fired_at - due < 1_000
    assert Wakes.get(ctx.db, later.wake_id).state == "pending"
    assert Process.alive?(pid)
  end

  test "a committed deadline change moves the timer earlier", ctx do
    pid = scheduler(ctx)
    scheduled = wake(ctx.db, System.system_time(:millisecond) + 60_000, %{consumer: "test"})
    due = System.system_time(:millisecond) + 250

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               DB.Txn.q(txn, "UPDATE wakes SET dueAt=?2 WHERE wakeId=?1", [scheduled.wake_id, due])

               Wakes.schedule_changed_in_txn(txn, {:schedule_changed, due})
             end)

    assert_receive {:delivered, id, fired_at}, 1_250
    assert id == scheduled.wake_id
    assert fired_at >= due and fired_at - due < 1_000
    assert Process.alive?(pid)
  end

  test "a restored prewrite successor fires on time without the miss detector", ctx do
    source = wake(ctx.db, System.system_time(:millisecond) - 100)

    [_carrier] =
      NoticeBatcher.recover(ctx.db, System.system_time(:millisecond), ctx.delivery_opts)

    assert {:ok, turn} = Ledger.claim_next(ctx.db, "recipient", "testhost")
    pid = scheduler(ctx)
    # Run the backfill explicitly, then cross a scheduler mailbox barrier. Startup
    # recovery was already queued by init; no elapsed-time guess is needed.
    send(pid, :backfill_wake_delivery)
    assert :sys.get_state(pid, 30_000).timer == nil
    trace_due_timer(pid)

    evidence =
      Tightbeam.NoticeSubmission.prewrite_evidence(
        :prompt,
        {:acp_request_not_dispatched, {:transport_capacity_exceeded, 201, 200}}
      )

    assert {:ok, [successor]} =
             DB.transaction(ctx.db, fn txn ->
               assert Ledger.finish_in_txn(txn, turn.seq, "failed", "prewrite refusal",
                        owner_lease: turn.owner_lease,
                        prewrite_evidence: evidence
                      )

               Tightbeam.NoticeSubmission.restore_in_txn(txn, turn, evidence)
             end)

    due = Wakes.get(ctx.db, successor).due_at
    await_due_timer(pid, due)
    # Prompt recognition can queue another pass to form and deliver the carrier.
    # Observe that committed state, rather than guessing how long both passes take.
    assert await_state(ctx.db, successor, "fired", System.monotonic_time(:millisecond) + 30_000)

    assert [%{delivery_wake_id: carrier, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, successor)

    assert {:ok, [[delivered_at]]} =
             DB.query(ctx.db, "SELECT createdAt FROM turns WHERE wakeId=?1", [
               carrier
             ])

    assert delivered_at >= due and delivered_at - due < 1_000
    assert Wakes.get(ctx.db, successor).state == "fired"
    assert Wakes.get(ctx.db, source.wake_id).state == "fired"
    assert Tightbeam.SchedulerMisses.count() == ctx.misses_before
  end

  test "distant deadlines keep one timer without overflowing a relative timeout", ctx do
    pid = scheduler(ctx)

    scheduled =
      wake(ctx.db, System.system_time(:millisecond) + 60 * 86_400_000, %{consumer: "test"})

    assert is_reference(:sys.get_state(pid).timer)
    assert Wakes.get(ctx.db, scheduled.wake_id).state == "pending"
    refute_receive {:delivered, _, _}, 100
  end

  test "boot reconstructs the earliest timer from pending wakes", ctx do
    scheduled = wake(ctx.db, System.system_time(:millisecond) + 300, %{consumer: "test"})
    scheduler(ctx)
    assert_receive {:delivered, id, _}, 1_300
    assert id == scheduled.wake_id
  end

  test "a rolled back schedule never arms the timer", ctx do
    pid = scheduler(ctx)

    assert {:error, _} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.schedule_in_txn(txn, %{
                 session_key: "recipient",
                 origin: "system",
                 consumer: "test",
                 due_at: System.system_time(:millisecond)
               })

               raise "rollback"
             end)

    assert :sys.get_state(pid).timer == nil
    refute_receive {:delivered, _, _}, 100
  end

  # wi_0b608f33: every turn end ran a readiness pass that resolved each prompt
  # and recognized wait due anywhere in the org in its own write transaction,
  # so a burst of a few hundred due prompts stalled the scheduler. A turn end
  # must cost the same whether 2 or 40 prompts are due for other sessions.
  test "a recipient's readiness pass does not grow with prompts due for other sessions", ctx do
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    counter = start_supervised!({CountingDB, ctx.db})

    state = %{
      db: counter,
      delivery_opts: ctx.delivery_opts,
      timer: nil,
      deadline: nil,
      scanned_through: -1,
      retries: %{},
      retry_attempts: %{},
      internal_consumers: %{}
    }

    others = fn range ->
      for i <- range do
        key = "other-#{i}"

        :ok =
          DB.execute(ctx.db, """
          INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
            provider,model,host,state,createdAt,updatedAt)
          VALUES ('#{key}','#{key}','owner','user:owner','default','claude',
            'anthropic','fable','testhost','active',1,1);
          """)

        now = System.system_time(:millisecond)
        wake(ctx.db, now - 100, %{session_key: key, prompt: "due for #{key}"})
        waited = wake(ctx.db, now - 100, %{session_key: key, wait_mode: "after-turn"})

        {:ok, _} =
          DB.query(ctx.db, "UPDATE wakes SET recognitionAt=?2 WHERE wakeId=?1", [
            waited.wake_id,
            now - 50
          ])
      end
    end

    ready_pass_writes = fn recipient ->
      :ok =
        DB.execute(ctx.db, """
        INSERT OR IGNORE INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,
          harness,provider,model,host,state,createdAt,updatedAt)
        VALUES ('#{recipient}','#{recipient}','owner','user:owner','default','claude',
          'anthropic','fable','testhost','active',1,1);
        """)

      own = wake(ctx.db, System.system_time(:millisecond) - 100, %{session_key: recipient})
      :ok = GenServer.call(counter, :reset)
      assert {:noreply, _} = Wakes.handle_cast({:recipient_ready, recipient}, state)
      writes = GenServer.call(counter, :writes)

      assert {:ok, [[seq]]} =
               DB.query(ctx.db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [
                 own.wake_id
               ])

      assert is_integer(seq)
      writes
    end

    others.(1..2)
    few = ready_pass_writes.("recipient")
    others.(3..40)
    many = ready_pass_writes.("second-recipient")

    assert {:ok, [[80]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE sessionKey LIKE 'other-%' AND state='pending'"
             )

    assert many == few
  end

  test "the recipient readiness signal drains its waiting notices without a fallback", ctx do
    turn = busy(ctx.db)
    pid = scheduler(ctx)
    source = wake(ctx.db, System.system_time(:millisecond) - 100)
    :ok = Wakes.fire_due(pid)
    assert NoticeBatcher.source_refs(ctx.db, source.wake_id) == []
    :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    Wakes.recipient_ready(pid, "recipient")
    :sys.get_state(pid)

    assert {:ok, [[seq]]} =
             DB.query(ctx.db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [
               source.wake_id
             ])

    assert is_integer(seq)
    assert Tightbeam.SchedulerMisses.count() - ctx.misses_before == 0
  end

  test "recipient readiness cancels a deadline satisfied by an early recognized notice", ctx do
    pid = scheduler(ctx)
    source = wake(ctx.db, System.system_time(:millisecond) + 60_000)
    assert is_reference(:sys.get_state(pid).timer)

    assert {:ok, {:ok, _}} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.prepare_prompt_source_for_batch_in_txn(
                 txn,
                 source.wake_id,
                 "recipient",
                 source.prompt
               )
             end)

    Wakes.recipient_ready(pid, "recipient")
    assert :sys.get_state(pid).timer == nil

    assert {:ok, [[seq]]} =
             DB.query(ctx.db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [
               source.wake_id
             ])

    assert is_integer(seq)
  end

  test "a deleted role is reported at its deadline while the former recipient is busy", ctx do
    busy(ctx.db)
    Tightbeam.Roles.create!(ctx.db, "reviewer", "owner", "recipient")
    pid = scheduler(ctx)
    source = wake(ctx.db, System.system_time(:millisecond) + 250, %{target_role: "reviewer"})
    :ok = Tightbeam.Roles.rm(ctx.db, "reviewer")

    deadline = System.monotonic_time(:millisecond) + 5_000
    assert await_state(ctx.db, source.wake_id, "canceled", deadline)
    assert NoticeBatcher.source_refs(ctx.db, source.wake_id) == []
    assert :ok = Wakes.fire_due(pid)

    assert Enum.count(Tightbeam.EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "wake_undeliverable" and event.subject == source.wake_id and
               event.detail == "role reviewer no longer exists"
           end) == 1

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM turns WHERE sessionKey='recipient'")

    assert Wakes.get(ctx.db, source.wake_id).state == "canceled"

    assert Tightbeam.SchedulerMisses.count() == ctx.misses_before
  end

  defp await_state(db, id, expected, deadline) do
    cond do
      Wakes.get(db, id).state == expected ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        await_state(db, id, expected, deadline)
    end
  end

  test "the detector ignores busy recipients then delivers and logs a suppressed readiness signal",
       ctx do
    turn = busy(ctx.db)
    pid = scheduler(ctx)
    source = wake(ctx.db, System.system_time(:millisecond) - 600_000)
    :ok = Wakes.fire_due(pid)
    send(pid, :detect_misses)
    :sys.get_state(pid)
    assert Tightbeam.SchedulerMisses.count() - ctx.misses_before == 0
    assert NoticeBatcher.source_refs(ctx.db, source.wake_id) == []
    :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

    # A due wake that just became receivable is normal event-path work.
    send(pid, :detect_misses)
    :sys.get_state(pid)
    assert Tightbeam.SchedulerMisses.count() == ctx.misses_before
    assert NoticeBatcher.source_refs(ctx.db, source.wake_id) == []

    {:ok, _} =
      DB.query(ctx.db, "UPDATE turns SET endedAt=?1 WHERE seq=?2", [
        System.system_time(:millisecond) - 61_000,
        turn.seq
      ])

    log =
      capture_log(fn ->
        send(pid, :detect_misses)
        :sys.get_state(pid)
      end)

    assert log =~ "wake scheduler miss wake=#{source.wake_id} kind=prompt late_ms="
    assert [_, lateness] = Regex.run(~r/late_ms=(\d+)/, log)
    assert String.to_integer(lateness) in 60_000..119_999
    assert Tightbeam.SchedulerMisses.count() - ctx.misses_before == 1

    response =
      Tightbeam.Wire.Router.call(
        Plug.Test.conn(:get, "/version"),
        Tightbeam.Wire.Router.init(db: ctx.db, wake_scheduler: pid)
      )

    assert JSON.decode!(response.resp_body)["schedulerMisses"] - ctx.misses_before == 1

    assert {:ok, [[seq]]} =
             DB.query(ctx.db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [
               source.wake_id
             ])

    assert is_integer(seq)
    send(pid, :detect_misses)
    :sys.get_state(pid)
    assert Tightbeam.SchedulerMisses.count() - ctx.misses_before == 1
    assert :sys.get_state(pid).detected_misses == MapSet.new()
  end

  test "the detector rechecks a candidate delivered by the event path before repair", ctx do
    pid = scheduler(ctx)
    Process.sleep(150)
    state = :sys.get_state(pid)
    stop_supervised!(Wakes)
    source = wake(ctx.db, System.system_time(:millisecond) + 60_000)

    DB.query(ctx.db, "UPDATE wakes SET dueAt=?1 WHERE wakeId=?2", [
      System.system_time(:millisecond) - 61_000,
      source.wake_id
    ])

    proxy = start_supervised!({MissRaceDB, {ctx.db, ctx.delivery_opts}})
    assert {:noreply, _} = Wakes.handle_info(:detect_misses, %{state | db: proxy})

    assert {:ok, [[seq]]} =
             DB.query(ctx.db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [
               source.wake_id
             ])

    assert is_integer(seq)
    assert Tightbeam.SchedulerMisses.count() == ctx.misses_before
  end

  test "failed internal deliveries back off and succeed without another write", ctx do
    parent = self()
    attempts = :ets.new(:retry_attempts, [:public])
    :ets.insert(attempts, {:count, 0})

    consumer = fn wake ->
      n = :ets.update_counter(attempts, :count, 1)
      send(parent, {:attempt, n, System.system_time(:millisecond)})
      if n < 3, do: raise("transient failure")
      {:ok, _} = DB.transaction(ctx.db, &Wakes.consume_internal_in_txn(&1, wake.wake_id))
    end

    pid = scheduler(ctx, internal_consumers: %{"test_retry" => consumer})
    scheduled = wake(ctx.db, System.system_time(:millisecond), %{consumer: "test_retry"})
    assert_receive {:attempt, 1, first}, 5_000
    assert_receive {:attempt, 2, second}, 5_000
    assert second - first >= 1_000
    assert_receive {:attempt, 3, third}, 7_000
    assert third - second >= 2_000
    :sys.get_state(pid)
    assert Wakes.get(ctx.db, scheduled.wake_id).state == "fired"
    assert :sys.get_state(pid).retries == %{}
  end

  test "internal retries cap at five minutes and respect rescheduled deadlines", ctx do
    parent = self()

    pid =
      scheduler(ctx,
        internal_consumers: %{
          "test_retry_cap" => fn _ ->
            send(parent, :attempted)
            raise "temporary"
          end
        }
      )

    scheduled = wake(ctx.db, System.system_time(:millisecond), %{consumer: "test_retry_cap"})
    assert_receive :attempted, 1_000
    :sys.get_state(pid)

    :sys.replace_state(pid, fn state ->
      %{state | retries: %{scheduled.wake_id => 0}, retry_attempts: %{scheduled.wake_id => 20}}
    end)

    before = System.system_time(:millisecond)
    Wakes.fire_due(pid)
    assert_receive :attempted
    next = :sys.get_state(pid).retries[scheduled.wake_id]
    assert next >= before + 300_000
    assert next <= System.system_time(:millisecond) + 300_000
    refute_receive :attempted, 100

    later = System.system_time(:millisecond) + 60_000

    {:ok, :ok} =
      DB.transaction(ctx.db, fn txn ->
        DB.Txn.q(txn, "UPDATE wakes SET dueAt=?2 WHERE wakeId=?1", [scheduled.wake_id, later])
        Wakes.schedule_changed_in_txn(txn, {:schedule_changed, later})
      end)

    Wakes.fire_due(pid)
    state = :sys.get_state(pid)
    assert state.retries == %{}
    assert state.deadline == later
    refute_receive :attempted, 100
  end

  test "the detector excludes digests and waits that cannot deliver", ctx do
    pid = scheduler(ctx)
    Process.sleep(150)
    state = :sys.get_state(pid)
    stop_supervised!(Wakes)
    due = System.system_time(:millisecond) + 60_000
    digest = wake(ctx.db, due, %{digest: true})
    boundary = wake(ctx.db, due, %{delivery_rule: "turn-boundary-digest r1"})

    {:ok, _} =
      DB.query(ctx.db, "UPDATE wakes SET deliveryRule=?2 WHERE wakeId=?1", [
        boundary.wake_id,
        "turn-boundary-digest r1"
      ])

    unrecognized = wake(ctx.db, due)
    after_turn = wake(ctx.db, due)

    {:ok, _} =
      DB.query(ctx.db, """
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES ('originator','originator','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1)
      """)

    {:ok, _} =
      Ledger.enqueue(ctx.db, %{
        session_key: "originator",
        message_id: "origin-turn",
        origin: "user:owner",
        prompt: "working"
      })

    {:ok, origin} = Ledger.claim_next(ctx.db, "originator", "testhost")

    {:ok, _} =
      DB.query(ctx.db, "UPDATE wakes SET waitMode='dependency' WHERE wakeId=?1", [
        unrecognized.wake_id
      ])

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        UPDATE wakes SET waitMode='after-turn',recognitionAt=1,originatingTurnSeq=?2 WHERE wakeId=?1
        """,
        [after_turn.wake_id, origin.seq]
      )

    for wake <- [digest, boundary, unrecognized, after_turn] do
      {:ok, _} =
        DB.query(ctx.db, "UPDATE wakes SET dueAt=?2 WHERE wakeId=?1", [
          wake.wake_id,
          System.system_time(:millisecond) - 61_000
        ])
    end

    # Exercise the detector before any due pass recognizes dependency fallbacks.
    assert {:noreply, _} = Wakes.handle_info(:detect_misses, state)
    assert Tightbeam.SchedulerMisses.count() - ctx.misses_before == 0
  end

  test "later schedule storms retain the deadline and coalesce delivery passes", ctx do
    pid = scheduler(ctx)
    first = System.system_time(:millisecond) + 60_000
    wake(ctx.db, first, %{consumer: "test"})
    original = :sys.get_state(pid)
    for _ <- 1..200, do: GenServer.cast(pid, {:schedule_changed, first + 60_000})
    state = :sys.get_state(pid)
    assert state.timer == original.timer
    assert state.scanned_through == original.scanned_through

    state = %{fire_pending: false}
    {:noreply, queued} = Wakes.handle_cast(:wake_ready, state)
    for _ <- 1..200, do: assert({:noreply, queued} == Wakes.handle_cast(:wake_ready, queued))
    assert_receive :fire_due
    refute_receive :fire_due
  end
end
