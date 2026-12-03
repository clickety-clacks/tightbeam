defmodule Tightbeam.DBErrorDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Dispatch, DispatchAudit, Ledger, Model, Org}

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
