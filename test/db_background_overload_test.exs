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

  test "bubble boot sweep keeps its cursor and retries later under overload", %{db: db} do
    state = %{db: db, boot_attempt: 0}

    assert {:noreply, %{db: ^db, boot_attempt: 1}} =
             Tightbeam.Productions.BubbleSweeper.handle_info(:boot_sweep, state)
  end

  test "sentinel stop notification skips overload", %{db: db} do
    # An absent declaration takes the stop path during reconciliation.
    state = %{db: db, host: "test-host", children: %{}, failures: %{}}

    assert {:noreply, ^state} =
             Tightbeam.SentinelSupervisor.handle_info({:restart, "missing"}, state)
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
