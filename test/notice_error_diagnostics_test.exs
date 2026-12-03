defmodule Tightbeam.NoticeErrorDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, Model, NoticeAuthority, NoticeBatcher, Org, Projection, Schema, Wakes}
  alias Tightbeam.DB.Txn

  @private_input "synthetic-secret-should-never-be-logged"

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    %{db: db}
  end

  test "delivered-source lookup retains an operational error" do
    db =
      start_supervised!(%{
        id: :incomplete_db,
        start: {DB, :start_link, [[path: ":memory:", name: nil]]}
      })

    {result, log} = with_log(fn -> Wakes.reconcile_turn_delivered_sources(db, 17) end)

    assert {:error, _original} = result
    assert log =~ "delivered source turn lookup failed"
    assert log =~ "no such table"
  end

  test "malformed attachment JSON logs its decoder kind and omits input", %{db: db} do
    wake = source(db, "attachments")
    bad_json = ~s(["#{@private_input}",?)

    {{:ok, []}, log} =
      with_log(fn ->
        DB.transaction(db, fn txn ->
          :ok = Txn.exec(txn, "PRAGMA ignore_check_constraints=ON")

          Txn.q(txn, "UPDATE wakes SET sourceAttachments=?2 WHERE wakeId=?1", [
            wake.wake_id,
            bad_json
          ])

          :ok = Txn.exec(txn, "PRAGMA ignore_check_constraints=OFF")
          NoticeBatcher.delivery_attachments_in_txn(txn, wake.wake_id)
        end)
      end)

    assert log =~ "notice attachments decode failed: invalid_byte at byte"
    refute log =~ @private_input
  end

  test "malformed persisted notice proof still refuses delegation", %{db: db} do
    root = source(db, "proof-source")

    successor_id =
      "wr_" <> Base.encode16(:crypto.hash(:sha256, root.wake_id <> ":1"), case: :lower)

    successor = source(db, successor_id)

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               Txn.q(
                 txn,
                 """
                 INSERT INTO turns(seq,sessionKey,messageId,wakeId,origin,prompt,status,createdAt)
                 VALUES (1,'recipient','message',?1,'process:test','notice','failed',1)
                 """,
                 [root.wake_id]
               )

               Txn.q(txn, "UPDATE wakes SET deliveredTurnSeq=1 WHERE wakeId=?1", [root.wake_id])

               Txn.q(
                 txn,
                 """
                 INSERT INTO wake_retry_attempts
                   (wakeId,rootWakeId,predecessorWakeId,attempt,sourceTurnSeq,retryWakeId,outcome,observedAt)
                 VALUES (?1,?1,NULL,0,1,?2,'failed',1), (?2,?1,?1,1,NULL,NULL,'pending',1)
                 """,
                 [root.wake_id, successor.wake_id]
               )

               Txn.q(
                 txn,
                 """
                 INSERT INTO turn_lifecycle_events
                   (turnSeq,ordinal,at,eventKey,kind,outcome,cause,principal,ownerLease,producerEventId,detail)
                 VALUES (1,1,1,'claimed','claimed',NULL,'test','process:test','lease','claim','{}'),
                        (1,2,2,'terminal','terminal_committed','failed','test','process:test','lease','finish',?1)
                 """,
                 [~s({"secret":"#{@private_input}",?)]
               )

               :ok
             end)

    log =
      capture_log(fn ->
        assert_raise DB.Error, ~r/unproven_prewrite_delegation/, fn ->
          NoticeAuthority.resolve!(db, successor.wake_id)
        end
      end)

    assert log =~ "persisted notice proof decode failed: invalid byte"
    refute log =~ @private_input
  end

  test "undeliverable marker push logs the failure class without rendering the marker" do
    marker = %{seq: 1, content: @private_input}

    {:ok, log} =
      with_log(fn ->
        Wakes.publish_undeliverable_notice({"wake", "recipient", "owner", marker})
      end)

    assert log =~ "undeliverable marker push failed: KeyError: key not found"
    refute log =~ @private_input
  end

  test "a raised internal consumer error stays on the retry path", %{db: db} do
    wake =
      Wakes.schedule(db, %{
        wake_id: "internal-retry",
        session_key: "recipient",
        origin: "process:test",
        consumer: "failing",
        due_at: 0
      })

    log =
      capture_log(fn ->
        start_supervised!(
          {Wakes,
           db: db,
           name: __MODULE__.Scheduler,
           deliver: fn _ -> :ok end,
           internal_consumers: %{"failing" => fn _ -> raise MatchError, term: @private_input end}}
        )

        assert :ok = Wakes.fire_due(__MODULE__.Scheduler, 30_000)
      end)

    assert log =~ "MatchError: no match of right hand side value"
    refute log =~ @private_input
    assert %{state: "pending"} = Wakes.get(db, wake.wake_id)
  end

  test "sender notice conflict leaves the original marker and cancellation intact", %{db: db} do
    :ok =
      DB.execute(db, "INSERT OR IGNORE INTO users(userId,isAdmin,createdAt) VALUES ('owner',0,1)")

    Org.create(db, %{
      session_key: "sender",
      display_name: "Sender",
      owner_user_id: "owner",
      origin: "user:owner",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    wake =
      Wakes.schedule(db, %{
        wake_id: "projection-conflict",
        session_key: "missing-recipient",
        creator_session_key: "sender",
        origin: "session:sender",
        consumer: "unknown",
        due_at: 0
      })

    assert {:ok, {:appended, _}} =
             DB.transaction(db, fn txn ->
               Projection.append_in_txn(txn, %{
                 session_key: "sender",
                 role: "assistant",
                 content: @private_input,
                 sender: "process:tightbeam",
                 message_type: "substrate",
                 device_id: "process:tightbeam",
                 client_message_id: "wake-undeliverable:" <> wake.wake_id
               })
             end)

    {{:ok, {:canceled, {id, nil}}}, log} =
      with_log(fn ->
        DB.transaction(db, fn txn ->
          Wakes.undeliverable_delivery_in_txn(
            txn,
            wake.wake_id,
            "unknown consumer",
            20,
            "consumer_unavailable"
          )
        end)
      end)

    assert id == wake.wake_id
    assert log =~ "undeliverable sender notice projection failed: conflict"
    refute log =~ @private_input
    assert %{state: "canceled"} = Wakes.get(db, id)

    assert {:ok, [[@private_input]]} =
             DB.query(db, "SELECT content FROM messages WHERE sessionKey='sender'")
  end

  defp source(db, wake_id) do
    Wakes.schedule(db, %{
      wake_id: wake_id,
      session_key: "recipient",
      origin: "process:test",
      prompt: "Notice",
      due_at: 0
    })
  end
end
