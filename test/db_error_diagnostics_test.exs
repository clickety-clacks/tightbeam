defmodule Tightbeam.DBErrorDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  alias Exqlite.Sqlite3
  alias Tightbeam.{DB, Dispatch, DispatchAudit, ErrorDiagnostic, Ledger, Model, Org}

  @secret "tbs_synthetic_test_secret"
  @private_text "unlabelled private message"

  defmodule LogSignal do
    def log(%{msg: {:string, message}, meta: %{pid: pid}}, %{config: %{test: test}}) do
      text = IO.chardata_to_string(message)

      if String.starts_with?(text, [
           "dispatch audit could not be recorded",
           "dispatch audit callback failed:",
           "1 dispatch audits could not be recorded:",
           "post-commit handoff transport failed:",
           "database query rerouted to owner:",
           "database reader query failed before deadline reply:",
           "database owner exited (",
           "database owner close failed:",
           "database reader close failed:",
           "statement cache clear failed:",
           "statement cache eviction failed:",
           "migration PRAGMA restoration failed after transaction failure:",
           "reference fence check rollback failed:",
           "schema preparation rollback failed:",
           "transaction rollback failed",
           "turn "
         ]) do
        send(test, {:diagnostic_log, pid, text})
      end
    end

    def log(_event, _config), do: :ok
  end

  setup do
    db = start_supervised!({DB, path: ":memory:", name: :db_diagnostic_test})
    :ok = Tightbeam.Schema.ensure_all(db)
    handler = :db_error_diagnostic_test
    :ok = :logger.add_handler(handler, LogSignal, %{level: :warning, config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(handler) end)
    %{db: db}
  end

  for {label, signal, reason, summary} <- [
        {"kill", :kill, :killed, "exit killed: process killed"},
        {"tagged exit", {:timeout, @secret}, {:timeout, @secret},
         "exit timeout: operation timed out"}
      ] do
    test "a database owner #{label} is recorded once by a surviving observer" do
      owner = start_observed_owner()
      worker = :sys.get_state(owner).retry
      worker_monitor = Process.monitor(worker)
      # The monitor request goes from this test to the worker, but the exit
      # that kills the worker comes from the owner over their link. The BEAM
      # orders signals only per sender, so the worker can die before it handles
      # the monitor, which then reports :noproc. A call into the worker is
      # answered after the earlier monitor request, so on return it is in place.
      _ = :sys.get_state(worker)
      Process.exit(owner, unquote(signal))

      assert_receive {:DOWN, ^worker_monitor, :process, ^worker, unquote(reason)}, 5_000

      assert_receive {:diagnostic_log, observer, message = "database owner exited (" <> _},
                     5_000

      assert message == "database owner exited (#{unquote(summary)})"
      assert observer != owner
      assert observer != worker
      refute_receive {:diagnostic_log, _, "database owner exited (" <> _}
    end
  end

  test "an owner exit with a raised exception and stack logs only its safe cause" do
    owner = start_observed_owner()
    monitor = Process.monitor(owner)

    crash =
      try do
        raise DB.Error, message: "UNIQUE constraint failed: #{@private_text} #{@secret}"
      rescue
        error -> {error, __STACKTRACE__}
      end

    Process.exit(owner, crash)
    assert_receive {:DOWN, ^monitor, :process, ^owner, ^crash}, 5_000

    assert_receive {:diagnostic_log, observer,
                    "database owner exited (exit Tightbeam.DB.Error: UNIQUE constraint failed)"},
                   5_000

    assert observer != owner
    refute_receive {:diagnostic_log, _, "database owner exited (" <> _}
  end

  test "a signal carrying a fake exception does not expose its fields" do
    owner = start_observed_owner()
    reason = %{__exception__: true, __struct__: :private_signal_tag, message: @secret}
    Process.exit(owner, reason)

    assert_receive {:diagnostic_log, _observer,
                    "database owner exited (exit: unspecified reason)"},
                   5_000
  end

  test "stopping the database owner normally or under shutdown stays quiet" do
    for reason <- [:normal, :shutdown, {:shutdown, @secret}] do
      owner = start_observed_owner()
      monitor = Process.monitor(owner)
      :ok = GenServer.stop(owner, reason)
      assert_receive {:DOWN, ^monitor, :process, ^owner, ^reason}, 5_000
      refute_receive {:diagnostic_log, _, "database owner exited (" <> _}
    end
  end

  defp start_observed_owner do
    start_supervised!(%{
      id: make_ref(),
      start: {Tightbeam.Application, :start_database, [[path: ":memory:", name: nil]]},
      restart: :temporary
    })
  end

  test "a failed audit records its exception without the secret", %{db: db} do
    GenServer.cast(
      db,
      {:dispatch_audit, fn _txn -> raise "audit rejected #{@private_text} token=#{@secret}" end,
       nil}
    )

    assert_receive {:diagnostic_log, ^db, "dispatch audit could not be recorded: " <> summary},
                   5_000

    assert summary =~ "RuntimeError: exception raised"
    refute summary =~ @private_text
    refute summary =~ @secret
  end

  for tag <- [:timeout, :shutdown] do
    test "a failed audit preserves the #{tag} reason without its contents", %{db: db} do
      tag = unquote(tag)

      GenServer.cast(
        db,
        {:dispatch_audit, fn _txn -> exit({tag, {@private_text, @secret}}) end, nil}
      )

      assert_receive {:diagnostic_log, ^db, "dispatch audit could not be recorded: " <> summary},
                     5_000

      assert summary =~ "exit #{tag}:"
      refute summary =~ @private_text
      refute summary =~ @secret
    end
  end

  test "a failed handoff records the transport reason without its message", %{db: db} do
    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               DB.Txn.handoff(
                 txn,
                 {:invalid_destination, @secret},
                 {:private_handoff, @private_text, @secret}
               )
             end)

    assert_receive {:diagnostic_log, ^db, "post-commit handoff transport failed: " <> summary},
                   5_000

    assert summary =~ "FunctionClauseError: no matching clause"
    refute summary =~ @secret
    refute summary =~ @private_text
    refute summary =~ "private_handoff"
    refute summary =~ "invalid_destination"
  end

  test "a failed primary transaction audit keeps the write and logs a safe cause", %{db: db} do
    :ok = DB.execute(db, "CREATE TABLE audit_target (id INTEGER)")
    fail_event_writes!(db)

    dispatch!(db, "post", fn _ ->
      assert {:ok, :kept} =
               DB.transaction(db, fn txn ->
                 DB.Txn.q(txn, "INSERT INTO audit_target (id) VALUES (1)")
                 :kept
               end)

      %{kept: true}
    end)

    assert_receive {:diagnostic_log, ^db,
                    "dispatch audit could not be recorded in primary transaction: " <> summary},
                   5_000

    assert_safe_sqlite_cause(summary)
    assert {:ok, [[1]]} = DB.query(db, "SELECT id FROM audit_target")
  end

  test "a failed dispatch audit callback logs no call arguments", %{db: db} do
    fail_event_writes!(db)
    dispatch!(db, "attests", fn _ -> %{kept: true} end)

    assert_receive {:diagnostic_log, ^db, "dispatch audit callback failed: " <> summary}, 5_000
    assert_safe_sqlite_cause(summary)
  end

  test "a failed batch audit keeps the tagged reason without its contents", %{db: db} do
    audit = start_supervised!({DispatchAudit, db})
    :sys.get_state(audit)

    assert :ok =
             DispatchAudit.record(db, "attests", fn _txn ->
               exit({:shutdown, {@private_text, @secret}})
             end)

    assert_receive {:diagnostic_log, ^audit,
                    "1 dispatch audits could not be recorded: " <> summary},
                   5_000

    assert summary =~ "exit shutdown: process shut down"
    refute summary =~ @private_text
    refute summary =~ @secret
  end

  @tag :tmp_dir
  test "reader reroutes distinguish read-only failures from other errors", %{
    db: db,
    tmp_dir: tmp
  } do
    path = Path.join(tmp, "reader.db")
    ddl = "CREATE TABLE reroute_rows (id INTEGER)"
    {:ok, conn} = Sqlite3.open(path)
    :ok = Sqlite3.execute(conn, ddl)
    :ok = Sqlite3.close(conn)
    :ok = DB.execute(db, ddl)
    reader = start_supervised!({DB.Reader, path})
    caller = self()

    :persistent_term.put({DB, db}, [reader])

    try do
      assert {:ok, [[7]]} =
               DB.query(
                 db,
                 "WITH input(id) AS (VALUES (?1)) INSERT INTO reroute_rows SELECT id FROM input RETURNING id",
                 [7]
               )

      assert_receive {:diagnostic_log, ^caller,
                      "database query rerouted to owner: sqlite_readonly"}

      assert {:ok, [[7]]} = DB.transaction(db, &DB.Txn.q(&1, "SELECT id FROM reroute_rows"))

      invalid_path = "readonly #{@secret}"

      assert {:error, %DB.Error{message: message}} =
               DB.query(db, "SELECT json_extract('{}', ?1)", [invalid_path])

      assert message =~ invalid_path
      assert_receive {:diagnostic_log, ^caller, "database query rerouted to owner: sqlite_error"}
    after
      :persistent_term.put({DB, db}, [])
    end
  end

  test "a late reader error is recorded while the reply remains deadline exceeded" do
    {:ok, conn} = Sqlite3.open(":memory:")
    on_exit(fn -> Sqlite3.close(conn) end)

    envelope = %{
      deadline: System.monotonic_time(:millisecond) + 1_000,
      enqueued_monotonic: System.monotonic_time(),
      operation: "db.query"
    }

    sql = """
    WITH RECURSIVE rows(n) AS (VALUES(1) UNION ALL SELECT n + 1 FROM rows WHERE n < 100000000)
    SELECT sum(n) FROM rows
    """

    assert {:reply, {{:error, %DB.DeadlineExceeded{}}, %{result_class: "deadline_exceeded"}},
            ^conn} =
             DB.Reader.handle_call({:query, sql, [], envelope}, {self(), make_ref()}, conn)

    caller = self()

    assert_receive {:diagnostic_log, ^caller,
                    "database reader query failed before deadline reply: error Tightbeam.DB.Error: operation interrupted"}
  end

  test "wrapped extension load and disable errors retain the native reason" do
    {:ok, conn} = Sqlite3.open(":memory:")
    on_exit(fn -> Sqlite3.close(conn) end)
    :ok = Sqlite3.enable_load_extension(conn, true)

    load_error =
      assert_raise DB.Error, fn ->
        DB.run_query(conn, "SELECT load_extension(?1)", [@secret])
      end

    assert ErrorDiagnostic.log_summary(:error, load_error) ==
             "error Tightbeam.DB.Error: exception raised"

    :ok = Sqlite3.close(conn)

    closed_load_error =
      try do
        DB.run_query(conn, "SELECT load_extension(?1)", [@secret])
      catch
        :error, reason -> reason
      end

    assert %MatchError{term: {:error, :connection_closed}} = closed_load_error
    expected = "error MatchError, caused by error connection_closed: connection closed"
    assert ErrorDiagnostic.log_summary(:error, closed_load_error) == expected

    disable_error =
      try do
        :ok = Sqlite3.enable_load_extension(conn, false)
      catch
        :error, reason -> reason
      end

    assert disable_error == {:badmatch, {:error, :connection_closed}}

    assert ErrorDiagnostic.log_summary(:error, disable_error) == expected
  end

  for {operation, size} <- [{:clear, 2}, {:eviction, 64}] do
    test "statement cache #{operation} reports release failure and still releases valid statements" do
      operation = unquote(operation)
      size = unquote(size)
      {:ok, conn} = Sqlite3.open(":memory:")
      on_exit(fn -> Sqlite3.close(conn) end)
      {:ok, stmt} = Sqlite3.prepare(conn, "SELECT 1")
      key = {{DB, :statement_cache}, conn}
      cache = Map.new(1..(size - 1), &{"SELECT #{@secret} #{&1}", stmt})
      Process.put(key, Map.put(cache, @private_text, :invalid_statement_handle))

      case operation do
        :clear ->
          assert :ok = DB.clear_statement_cache(conn)
          assert DB.statement_cache_size(conn) == 0

        :eviction ->
          assert [[2]] = DB.run_query(conn, "SELECT 2", [])
          assert DB.statement_cache_size(conn) == 1
          assert :ok = DB.clear_statement_cache(conn)
      end

      assert {:error, :invalid_statement} = Sqlite3.step(conn, stmt)
      caller = self()

      expected = "statement cache #{operation} failed: error invalid_statement: invalid statement"
      assert_receive {:diagnostic_log, ^caller, ^expected}
    end
  end

  test "owner and reader close failures keep their established return values" do
    conn = {:invalid_connection, @secret}
    state = %{conn: conn, readers: [], retry: nil, audits: nil}
    caller = self()

    assert :ok = DB.terminate(:normal, state)
    assert {:error, :invalid_connection} = DB.Reader.terminate(:normal, conn)

    assert_receive {:diagnostic_log, ^caller,
                    "database owner close failed: error invalid_connection: invalid connection"}

    assert_receive {:diagnostic_log, ^caller,
                    "database reader close failed: error invalid_connection: invalid connection"}
  end

  test "a schema preparation rollback failure retains both failure classes" do
    {:ok, conn} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(conn) end)

    # The fresh-schema check sees the empty main schema. Its unqualified stamp
    # insert hits the temp trigger, which has already rolled the transaction back.
    :ok =
      Exqlite.Sqlite3.execute(conn, """
      CREATE TEMP TABLE schema_stamp (shape TEXT, stampedAt INTEGER);
      CREATE TEMP TRIGGER reject_stamp BEFORE INSERT ON schema_stamp
      BEGIN SELECT RAISE(ROLLBACK, '#{@private_text} #{@secret}'); END;
      """)

    state = %{conn: conn, admission: %{stamp: :fresh}}

    assert_raise MatchError, fn ->
      DB.handle_call({:prepare_schema, true}, {self(), make_ref()}, state)
    end

    caller = self()

    assert_receive {:diagnostic_log, ^caller,
                    "schema preparation rollback failed: primary Tightbeam.DB.Error, rollback sqlite_error"},
                   5_000
  end

  test "failed migration cleanup records the prior class and still stops the owner" do
    db = start_observed_owner()
    monitor = Process.monitor(db)

    assert {:error, %DB.Error{} = failure} =
             DB.migration_transaction(db, :restore_failure, [], ["invalid #{@secret}"], fn _ ->
               raise ArgumentError, @private_text
             end)

    assert failure.message =~ "pragma restoration failed"

    assert_receive {:diagnostic_log, ^db,
                    "migration PRAGMA restoration failed after transaction failure: ArgumentError"},
                   5_000

    assert_receive {:DOWN, ^monitor, :process, ^db, ^failure}, 5_000

    assert_receive {:diagnostic_log, observer,
                    "database owner exited (exit Tightbeam.DB.Error: migration PRAGMA restoration failed)"},
                   5_000

    assert observer != db
    refute_receive {:diagnostic_log, _, "database owner exited (" <> _}
  end

  test "a rollback on a closed connection retains the native category", %{db: db} do
    assert {:error, %RuntimeError{message: @private_text}} =
             DB.transaction(db, fn txn ->
               :ok = Exqlite.Sqlite3.close(txn.conn)
               raise @private_text
             end)

    assert_receive {:diagnostic_log, ^db, message}, 5_000
    assert message == "transaction rollback failed (error connection_closed: connection closed)"
  end

  for {name, outcome, primary_class} <- [
        {:referenced, {:error, {:referenced, [%{kind: "session", session_key: @secret}]}},
         "rejected (error referenced: references still exist)"},
        {:invalid, {:unexpected, @secret}, "invalid_reference_fence_check"},
        {:raised, :raise, "ArgumentError"}
      ] do
    test "a failed fence rollback retains the #{name} classification" do
      db = start_temporary_database!()
      monitor = Process.monitor(db)
      outcome = unquote(Macro.escape(outcome))

      catch_exit(
        DB.begin_reference_fence(db, ["fixture"], fn txn ->
          :ok = DB.Txn.exec(txn, "ROLLBACK")
          if outcome == :raise, do: raise(ArgumentError, @private_text), else: outcome
        end)
      )

      expected =
        "reference fence check rollback failed: primary #{unquote(primary_class)}, rollback sqlite_error"

      assert_receive {:diagnostic_log, ^db, ^expected}, 5_000

      if outcome != :raise do
        assert_receive {:diagnostic_log, ^db,
                        "reference fence check rollback failed: primary MatchError, rollback sqlite_error"},
                       5_000
      end

      assert_receive {:DOWN, ^monitor, :process, ^db, {%MatchError{}, _stacktrace}}, 5_000
      refute_receive {:diagnostic_log, ^db, _}, 0
    end
  end

  defp start_temporary_database! do
    start_supervised!(
      Supervisor.child_spec({DB, path: ":memory:", name: nil},
        id: :temporary_db,
        restart: :temporary
      )
    )
  end

  defp fail_event_writes!(db) do
    :ok =
      DB.execute(db, """
      CREATE TRIGGER fail_audit BEFORE INSERT ON events
      BEGIN SELECT RAISE(ABORT, 'UNIQUE constraint failed: #{@private_text} token=#{@secret}'); END
      """)
  end

  defp dispatch!(db, verb, handler) do
    assert {:ok, %{kept: true}} =
             Dispatch.dispatch(db, %{verb => handler}, %{
               verb: verb,
               origin: "process:audit-diagnostic",
               principal: {:process, "audit-diagnostic"},
               session_key: nil,
               params: %{text: @private_text, token: @secret}
             })
  end

  defp assert_safe_sqlite_cause(summary) do
    assert summary =~ "Tightbeam.DB.Error: unique constraint failed"
    refute summary =~ @private_text
    refute summary =~ @secret
  end

  test "an abandoned turn recovery records its exception without the secret", %{db: db} do
    session = "recovery-diagnostic"

    Org.create(db, %{
      session_key: session,
      display_name: "Recovery diagnostic",
      owner_user_id: "owner",
      origin: "user:owner",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    assert {:ok, seq} =
             Ledger.enqueue(db, %{
               session_key: session,
               message_id: "recovery-fixture",
               origin: "user:owner",
               prompt: "Interrupted fixture"
             })

    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(db, session, "fixture")

    :ok =
      DB.execute(db, """
      CREATE TRIGGER fail_recovery BEFORE UPDATE OF status ON turns
      WHEN NEW.status='failed_unknown'
      BEGIN SELECT RAISE(ABORT, 'UNIQUE constraint failed: #{@private_text} token=#{@secret}'); END
      """)

    assert [] = Ledger.recover_running(db)
    caller = self()
    prefix = "turn #{seq} recovery unresolved: "

    assert_receive {:diagnostic_log, ^caller, message}, 5_000
    assert String.starts_with?(message, prefix)
    assert message =~ "Tightbeam.DB.Error: unique constraint failed"
    refute message =~ @private_text
    refute message =~ @secret
  end
end
