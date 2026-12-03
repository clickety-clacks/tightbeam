[payload, base, phase] = System.argv()
true = Path.expand(payload) == Path.expand(Application.app_dir(:tightbeam))
{:ok, _} = Application.ensure_all_started(:exqlite)
{:ok, _} = Application.ensure_all_started(:crypto)
Application.put_env(:tightbeam, :autostart, false)
Application.put_env(:tightbeam, :base_dir, base)

import ExUnit.Assertions
alias Tightbeam.{DB, Ledger, Model, NoticeBatcher, Org, Schema, Wakes}
alias Tightbeam.DB.Txn

{:ok, db} = DB.start_link(path: Path.join(base, "state.db"), name: nil, guard_inputs: [])
:ok = Schema.ensure_all(db)
:ok = DB.assert_base_admitted!(db, base)

source_id = "pre-batching-notice"
recipient = "agent:recipient"

case phase do
  "commit" ->
    :ok =
      DB.execute(
        db,
        "INSERT OR IGNORE INTO users (userId, isAdmin, createdAt) VALUES ('recipient-owner', 0, 1)"
      )

    Org.create(db, %{
      session_key: recipient,
      display_name: "Recipient",
      owner_user_id: "recipient-owner",
      origin: "user:recipient-owner",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    Wakes.schedule(db, %{
      wake_id: source_id,
      session_key: recipient,
      origin: "process:tightbeam",
      prompt: "A notice with committed delivery and unfinished bookkeeping",
      due_at: 0,
      class: "fyi"
    })

    assert {:ok, seq} =
             DB.transaction(db, fn txn ->
               {:ok, seq} =
                 Ledger.enqueue_in_txn(txn, %{
                   session_key: recipient,
                   message_id: "original-delivery",
                   wake_id: source_id,
                   origin: "process:tightbeam",
                   prompt: "Original notice"
                 })

               # Represent the historical partial record with a finished turn.
               Txn.q(txn, "UPDATE turns SET status='delivered',endedAt=1 WHERE seq=?1", [seq])
               seq
             end)

    assert %{state: "pending", delivered_turn_seq: ^seq} = Wakes.get(db, source_id)
    assert NoticeBatcher.source_refs(db, source_id) == []

  "recover" ->
    assert %{state: "pending", delivered_turn_seq: seq} = Wakes.get(db, source_id)
    assert is_integer(seq)

    assert [] = NoticeBatcher.recover(db, 1)

    assert %{state: "fired", fired_at: fired_at, delivered_turn_seq: ^seq} =
             Wakes.get(db, source_id)

    assert is_integer(fired_at)
    assert [] = NoticeBatcher.recover(db, 2)
    assert NoticeBatcher.source_refs(db, source_id) == []
    assert {:ok, [[^seq, ^source_id]]} = DB.query(db, "SELECT seq,wakeId FROM turns")
end

IO.puts("notice-receipt-restart: #{phase} ok")
GenServer.stop(db)
