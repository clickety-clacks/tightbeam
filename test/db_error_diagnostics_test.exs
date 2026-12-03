defmodule Tightbeam.DBErrorDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Ledger, Model, Org}

  @secret "tbs_synthetic_test_secret"
  @private_text "unlabelled private message"

  defmodule LogSignal do
    def log(%{msg: {:string, message}, meta: %{pid: pid}}, %{config: %{test: test}}) do
      text = IO.chardata_to_string(message)

      if String.starts_with?(text, [
           "dispatch audit could not be recorded:",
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
