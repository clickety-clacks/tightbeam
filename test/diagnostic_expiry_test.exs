defmodule Tightbeam.DiagnosticExpiryTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, DiagnosticExpiry, EventLog}
  alias Tightbeam.Productions.BubbleSweeper

  @kinds ~w(rule_effect_failed rule_notice_failed rail_episode_writer_unavailable)

  setup do
    db = :"diagnostic_expiry_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db}, id: :db)
    :ok = schema(db)
    warm(db)
    %{db: db}
  end

  test "expires only the three diagnostic kinds before the cutoff", %{db: db} do
    for kind <- @kinds, ts <- [90, 95], do: insert(db, kind, ts)

    for kind <- ~w(wake_undeliverable decision_request_ruled queued_message_suppressed rail_sweep) do
      insert(db, kind, 90)
    end

    for kind <- @kinds, do: insert(db, kind, 110)

    assert {:ok, {:done, 6}} = DiagnosticExpiry.expire_batch(db, 100)
    assert {:ok, {:done, 0}} = DiagnosticExpiry.expire_batch(db, 100)

    assert {:ok,
            [
              ["wake_undeliverable"],
              ["decision_request_ruled"],
              ["queued_message_suppressed"],
              ["rail_sweep"]
            ]} = DB.query(db, "SELECT kind FROM lifecycle_events WHERE ts<100 ORDER BY id")

    assert {:ok, [[3]]} = DB.query(db, "SELECT COUNT(*) FROM lifecycle_events WHERE ts>=100")
  end

  test "walks oldest first in bounded batches and stops at the first row inside the window",
       %{db: db} do
    for _ <- 1..71, do: insert(db, "rule_notice_failed", 90)
    insert(db, "rule_notice_failed", 110)
    # Older than the cutoff but past the first newer row: left for a later walk.
    insert(db, "rule_effect_failed", 90)

    assert {:ok, {:more, 50}} = DiagnosticExpiry.expire_batch(db, 100)
    assert cursor(db) == 50
    assert {:ok, {:done, 21}} = DiagnosticExpiry.expire_batch(db, 100)
    assert cursor(db) == 71
    assert {:ok, {:done, 0}} = DiagnosticExpiry.expire_batch(db, 100)
    assert cursor(db) == 71
    assert {:ok, [[72], [73]]} = DB.query(db, "SELECT id FROM lifecycle_events ORDER BY id")

    # Once the newer row ages past the cutoff, the walk continues from 71.
    assert {:ok, {:done, 2}} = DiagnosticExpiry.expire_batch(db, 200)
    assert cursor(db) == 73
  end

  test "failed deletion rolls back the batch and its position", %{db: db} do
    for _ <- 1..3, do: insert(db, "rule_notice_failed", 90)

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER fixture_fail BEFORE DELETE ON lifecycle_events
             WHEN OLD.id = 2 BEGIN SELECT RAISE(FAIL, 'fixture interruption'); END
             """)

    assert {:error, error} = DiagnosticExpiry.expire_batch(db, 100)
    assert Exception.message(error) =~ "fixture interruption"
    assert {:ok, [[1], [2], [3]]} = DB.query(db, "SELECT id FROM lifecycle_events ORDER BY id")
    assert cursor(db) == 0
    assert :ok = DB.execute(db, "DROP TRIGGER fixture_fail")
    assert {:ok, {:done, 3}} = DiagnosticExpiry.expire_batch(db, 100)
    assert {:ok, {:done, 0}} = DiagnosticExpiry.expire_batch(db, 100)
  end

  @tag :tmp_dir
  test "a restarted gateway resumes the walk from its saved position", %{tmp_dir: tmp} do
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "schema_shape_runtime.exs")
    path = Path.join(prepared.base, "state.db")
    db = :"diagnostic_expiry_file_db_#{System.unique_integer([:positive])}"
    db_spec = {DB, path: path, name: db, guard_inputs: [], payload_root: prepared.payload}

    now = System.system_time(:millisecond)
    old = now - 31 * 86_400_000

    start_supervised!(db_spec, id: :file_db)
    :ok = ensure_all_schemas(db)
    warm(db)
    for i <- 1..120, do: insert(db, Enum.at(@kinds, rem(i, 3)), old)
    insert(db, "rule_notice_failed", now)

    # The first gateway expires one batch, then stops.
    assert {:ok, {:more, 50}} = DiagnosticExpiry.expire_batch(db, now - 30 * 86_400_000)
    assert :ok = stop_supervised(:file_db)

    start_supervised!(db_spec, id: :file_db)
    warm(db)
    assert cursor(db) == 50

    # An eligible row behind the saved position is not walked again.
    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO lifecycle_events(id, ts, kind, subject) VALUES (10, ?1, 'rule_notice_failed', 'behind')",
               [old]
             )

    pid = start_supervised!({DiagnosticExpiry, db: db})
    send(pid, :expire)

    assert wait_until(fn -> count(db, "subject = 'fixture'") == 1 end)

    assert {:ok, [[10, "behind"], [121, "fixture"]]} =
             DB.query(db, "SELECT id, subject FROM lifecycle_events ORDER BY id")

    assert cursor(db) == 120
  end

  defp schema(db) do
    :ok = EventLog.ensure_schema(db)
    BubbleSweeper.ensure_schema(db)
  end

  # A batch has a 50 ms deadline; the first transaction in a fresh VM can
  # spend that loading code, so run one before the batches under test.
  defp warm(db) do
    {:ok, :ok} =
      DB.transaction_until(db, fn _ -> :ok end, System.monotonic_time(:millisecond) + 5_000)
  end

  defp cursor(db) do
    case DB.query(db, "SELECT seq FROM production_cursors WHERE name = 'diagnostic_expiry'") do
      {:ok, [[seq]]} -> seq
      {:ok, []} -> 0
    end
  end

  defp count(db, where) do
    {:ok, [[n]]} = DB.query(db, "SELECT COUNT(*) FROM lifecycle_events WHERE #{where}")
    n
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        wait_until(fun, tries - 1)
    end
  end

  defp insert(db, kind, ts) do
    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO lifecycle_events(ts, kind, subject) VALUES (?1, ?2, 'fixture')",
               [ts, kind]
             )
  end
end
