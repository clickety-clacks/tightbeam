defmodule Tightbeam.NoticeProgressTest do
  use Tightbeam.TestCase, async: true

  alias Tightbeam.{DB, NoticeProgress, Schema, Wakes}
  alias Tightbeam.DB.Txn

  test "notice progress and legacy readers keep their answers on partial records" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      INSERT INTO turns (seq,sessionKey,messageId,origin,prompt,status,createdAt)
      VALUES (1,'recipient','message','process:test','notice','delivered',1)
      """)

    cases = [
      # Wake state, fired time, receipt, batch, member, carrier receipt, progress, rumination
      {"pending", nil, nil, nil, nil, nil, :pending, :pending},
      {"pending", 2, nil, nil, nil, nil, :staged, :staged},
      {"fired", nil, nil, nil, nil, nil, :staged, :delivered},
      {"pending", nil, 1, nil, nil, nil, :delivered, :pending},
      {"pending", 2, 2, nil, nil, nil, :delivered, :staged},
      {"canceled", 2, 1, nil, nil, nil, :cancelled, :none},
      {"pending", nil, nil, "open", "active", nil, :staged, :staged},
      {"pending", nil, nil, "sealed", "included", nil, :sealed, :staged},
      {"pending", nil, nil, "sealed", "active", nil, :staged, :staged},
      {"pending", nil, nil, "delivery_pending", "included", nil, :sealed, :staged},
      {"pending", nil, nil, "delivery_pending", "canceled", nil, :pending, :pending},
      {"pending", nil, nil, "delivery_pending", "included", 1, :delivered, :staged},
      {"pending", nil, nil, "delivered", "included", nil, :delivered, :pending},
      {"pending", nil, nil, "delivered", "active", 1, :pending, :pending},
      {"pending", nil, nil, "delivery_pending", "active", 1, :staged, :staged},
      {"fired", 2, nil, "delivery_failed", "included", nil, :sealed, :delivered}
    ]

    for {{state, fired_at, receipt, batch_state, member, carrier_receipt, progress, rumination},
         index} <-
          Enum.with_index(cases, 1) do
      id = "notice-#{index}"

      assert {:ok, {^progress, ^rumination, has_receipt, recipient}} =
               DB.transaction(db, fn txn ->
                 insert_wake(txn, id, state, fired_at, receipt)

                 if batch_state do
                   carrier = insert_batch(txn, id, batch_state, member, carrier_receipt)

                   expected =
                     cond do
                       carrier_receipt || batch_state == "delivered" -> :delivered
                       batch_state == "open" -> :staged
                       true -> :sealed
                     end

                   assert NoticeProgress.read_in_txn(txn, carrier) == expected
                 end

                 [[has_receipt, recipient]] =
                   Txn.q(
                     txn,
                     """
                     SELECT #{NoticeProgress.sql("w", :has_receipt)},
                            #{NoticeProgress.sql("w", :receipt_recipient)}
                     FROM wakes w WHERE w.wakeId=?1
                     """,
                     [id]
                   )

                 {NoticeProgress.read_in_txn(txn, id),
                  Wakes.rumination_status_in_txn(txn, id, "sender"), has_receipt, recipient}
               end)

      assert has_receipt == if(receipt, do: 1, else: 0)
      assert recipient == if(receipt == 1, do: "recipient", else: nil)
      assert Wakes.rumination_exists?(db, id, "sender") == rumination in [:staged, :delivered]
    end

    assert {:ok, nil} = DB.transaction(db, &NoticeProgress.read_in_txn(&1, "absent"))
  end

  defp insert_wake(txn, id, state, fired_at, receipt) do
    Txn.q(
      txn,
      """
      INSERT INTO wakes (wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,firedAt,deliveredTurnSeq,
                         rumination,work_item_id,creatorSessionKey)
      VALUES (?1,'recipient','process:test','notice',1,?2,1,?3,?4,1,?1,'sender')
      """,
      [id, state, fired_at, receipt]
    )
  end

  defp insert_batch(txn, id, state, member, receipt) do
    carrier = "carrier-" <> id
    insert_wake(txn, carrier, "pending", nil, receipt)

    sealed_at = if state != "open", do: 2
    token = if sealed_at, do: id
    envelope = if sealed_at, do: "envelope"

    Txn.q(
      txn,
      """
      INSERT INTO notice_batches (batchId,recipientAddress,sessionKey,visibilityScope,policyRevision,
                                  state,dueAt,openedAt,sealedAt,deliveryToken,envelope,deliveryWakeId)
      VALUES (?1,?1,'recipient','scope','test',?2,1,1,?3,?4,?5,?6)
      """,
      [id, state, sealed_at, token, envelope, carrier]
    )

    {canceled_at, cancellation_ref} = if member == "canceled", do: {3, "test"}, else: {nil, nil}

    Txn.q(
      txn,
      """
      INSERT INTO notice_batch_members (memberId,batchId,sourceWakeId,policyRef,recipientAddress,
                                        visibilityScope,publicationSeq,policyRevision,senderPrincipal,
                                        cause,class,payload,renderedBytes,state,addedAt,canceledAt,
                                        cancellationRef)
      VALUES (?1,?1,?1,'policy',?1,'scope',1,'test','process:test','test','fyi','source',6,?2,1,?3,?4)
      """,
      [id, member, canceled_at, cancellation_ref]
    )

    carrier
  end
end
