defmodule Tightbeam.DBBackgroundOverloadTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureLog
  alias Tightbeam.DB

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :sys.suspend(db)
    on_exit(fn -> if Process.alive?(db), do: :sys.resume(db) end)
    for _ <- 1..128, do: send(db, {:"$gen_call", {self(), make_ref()}, {:query, "SELECT 1", []}})
    %{db: db}
  end

  test "background passes defer overload from a result, a raise, or a match", %{db: db} do
    log =
      capture_log([level: :debug], fn ->
        assert :deferred =
                 DB.background_pass(
                   fn -> DB.transaction(db, fn _ -> flunk("ran") end) end,
                   :deferred
                 )

        assert :ok = DB.background_pass(fn -> raise DB.Overloaded end)
        assert :ok = DB.background_pass(fn -> {:ok, _} = DB.query(db, "SELECT 1") end)
      end)

    assert length(Regex.scan(~r/background pass deferred/, log)) == 3

    assert_raise RuntimeError, "unrelated", fn ->
      DB.background_pass(fn -> raise "unrelated" end)
    end
  end

  test "optional review audit does not join a saturated owner queue", %{db: db} do
    assert :ok = Tightbeam.Assignments.audit_review_item_conflicts(db)
    assert {:message_queue_len, 128} = Process.info(db, :message_queue_len)
  end

  test "notice drain skips its pass under overload", %{db: db} do
    assert Tightbeam.NoticeBatcher.recover(db) == []
  end

  test "lane reconcile keeps its state under overload", %{db: db} do
    state = %{db: db, interval: 3_600_000}
    assert {:noreply, ^state} = Tightbeam.LaneManager.handle_info(:tick, state)
  end

  test "bubble boot sweep keeps its cursor and retries later under overload", %{db: db} do
    state = %{db: db, boot_attempt: 0}

    assert {:noreply, %{db: ^db, boot_attempt: 1}} =
             Tightbeam.Productions.BubbleSweeper.handle_info(:boot_sweep, state)
  end

  test "a due event retries overload without advancing its scan point", %{db: db} do
    timer = make_ref()

    state = %{
      db: db,
      timer: timer,
      deadline: nil,
      retries: %{"failed-wake" => 0},
      retry_attempts: %{},
      scanned_through: -1,
      internal_consumers: %{},
      deliver: fn _ -> flunk("delivery must not run") end,
      delivery_opts: []
    }

    assert {:noreply, next} = Tightbeam.Wakes.handle_info({:timeout, timer, :due}, state)
    assert is_reference(next.timer)
    assert :erlang.read_timer(next.timer) >= 900
    assert next.scanned_through == -1
    assert next.retries[:pass] > System.system_time(:millisecond)
  end

  test "recipient drain skips overload without losing scheduler state", %{db: db} do
    state = %{
      db: db,
      delivery_opts: [],
      timer: nil,
      deadline: nil,
      scanned_through: -1,
      retries: %{},
      retry_attempts: %{},
      internal_consumers: %{}
    }

    assert Tightbeam.NoticeBatcher.recover(db, 1, [], "recipient") == []

    assert {:noreply, next} =
             Tightbeam.Wakes.handle_cast({:recipient_ready, "recipient"}, state)

    assert is_reference(next.timer)
    assert next.scanned_through == -1
  end

  test "the miss detector skips overload and schedules its next check", %{db: db} do
    state = %{
      db: db,
      timer: nil,
      deadline: nil,
      retries: %{},
      retry_attempts: %{},
      scanned_through: -1,
      internal_consumers: %{},
      delivery_opts: [],
      deliver: fn _ -> flunk("delivery must not run") end
    }

    assert {:noreply, next} = Tightbeam.Wakes.handle_info(:detect_misses, state)
    assert is_reference(next.timer)
    assert next.scanned_through == -1
    refute_receive :detect_misses, 100
  end

  test "backfill skips overload and retries without reporting a persistence failure", %{db: db} do
    state = %{db: db}

    log =
      capture_log([level: :debug], fn ->
        assert {:noreply, ^state} = Tightbeam.Wakes.handle_info(:backfill_wake_delivery, state)
      end)

    assert log =~ "background pass deferred"
    refute log =~ "wake delivery backfill deferred for 5 seconds"
    refute_receive :backfill_wake_delivery, 200
    assert_receive :backfill_wake_delivery, 5_500
  end

  test "sentinel stop notification skips overload", %{db: db} do
    # An absent declaration takes the stop path during reconciliation.
    state = %{db: db, host: "test-host", children: %{}, failures: %{}}

    assert {:noreply, ^state} =
             Tightbeam.SentinelSupervisor.handle_info({:restart, "missing"}, state)
  end

  test "turn cancellation skips overload without losing lane state", %{db: db} do
    state = %{
      db: db,
      task_ref: make_ref(),
      current_seq: 1,
      current_message_id: "message",
      current_owner_lease: nil,
      lane_manager: nil
    }

    assert {:reply, {:error, %DB.Overloaded{}}, ^state} =
             Tightbeam.SessionLane.handle_call(:cancel_current, {self(), make_ref()}, state)
  end

  test "retention skips overload and preserves its cursor", %{db: db} do
    state = %{
      db: db,
      cursor: 42,
      complete: false,
      batch: 200,
      pace_factor: 4,
      min_yield_ms: 100,
      last_pause_ms: nil
    }

    assert {:noreply, ^state} = Tightbeam.Retention.handle_info(:trim, state)
  end
end
