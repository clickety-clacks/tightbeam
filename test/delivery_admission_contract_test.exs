defmodule Tightbeam.DeliveryAdmissionContractTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Model, Org, Schema}

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    %{db: db}
  end

  test "recipient resolution and ledger refusal record their distinct causes without an echo", %{
    db: db
  } do
    target = "missing-recipient"
    origin = "process:test"
    prompt = "a prompt for an unavailable recipient"

    assert {:ok, :skipped} =
             DB.transaction(db, fn txn ->
               Gateway.deliver_prompt_in_txn(txn, target, origin, prompt,
                 target_gate: %{target_role: "unbound-role"},
                 wake_id: "gated-attempt"
               )
             end)

    assert {:ok, :skipped} =
             DB.transaction(db, fn txn ->
               Gateway.deliver_prompt_in_txn(txn, target, origin, prompt,
                 wake_id: "direct-attempt"
               )
             end)

    assert {:ok, [[gated], [direct]]} =
             DB.query(
               db,
               """
               SELECT detail FROM lifecycle_events
               WHERE kind='turn_undeliverable' AND subject IN ('gated-attempt', 'direct-attempt')
               ORDER BY subject DESC
               """
             )

    assert gated =~ "reason=no_delivery_target target=#{target}"
    assert direct =~ "reason=no_session_row target=#{target}"

    assert {:ok, [[0, 0]]} =
             DB.query(db, "SELECT (SELECT COUNT(*) FROM messages), (SELECT COUNT(*) FROM turns)")
  end

  test "a replay without a wake row returns the original turn before resolving the target", %{
    db: db
  } do
    key = "recipient"

    Org.create(db, %{
      session_key: key,
      display_name: "Recipient",
      owner_user_id: "owner",
      origin: "user:owner",
      archetype: "default",
      host: "test-host",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5")
    })

    wake_id = "direct-delivery-token"

    assert {:ok, {:appended, ^key, message, _opts}} =
             DB.transaction(db, fn txn ->
               Gateway.deliver_prompt_in_txn(txn, key, "process:test", "first", wake_id: wake_id)
             end)

    assert {:ok, []} = DB.query(db, "SELECT wakeId FROM wakes WHERE wakeId=?1", [wake_id])

    assert {:ok, [[turn_seq, message_id]]} =
             DB.query(db, "SELECT seq,messageId FROM turns WHERE wakeId=?1", [wake_id])

    assert message_id == message.id

    assert {:ok, {:duplicate, %{wake_id: ^wake_id, turn_seq: ^turn_seq}}} =
             DB.transaction(db, fn txn ->
               Gateway.deliver_prompt_in_txn(txn, "missing", "process:test", "changed text",
                 target_gate: %{target_role: "unbound-role"},
                 wake_id: wake_id
               )
             end)

    assert {:ok, [[1, 1]]} =
             DB.query(db, "SELECT (SELECT COUNT(*) FROM messages), (SELECT COUNT(*) FROM turns)")
  end
end
