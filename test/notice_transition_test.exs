defmodule Tightbeam.NoticeTransitionTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, NoticeProgress, NoticeTransition, Schema, Wakes}
  alias Tightbeam.DB.Txn

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    %{db: db}
  end

  test "wake actions compare and set the original stored states", %{db: db} do
    # Action, initial state and fired time, resulting state and fired time.
    cases = [
      {:stage_for_batch, "pending", nil, "pending", 20},
      {:stage_for_batch, "pending", 10, "pending", 10},
      {:stage_for_batch, "fired", 10, "pending", 10},
      {:stage_for_batch, "canceled", nil, "canceled", nil},
      {{:recognize_wait, :staged}, "pending", nil, "pending", 20},
      {{:recognize_wait, :fired}, "pending", nil, "fired", 20},
      {{:recognize_wait, :fired}, "pending", 10, "pending", 10},
      {{:recognize_wait, :staged}, "fired", nil, "fired", nil},
      {{:recognize_condition, :staged}, "pending", nil, "pending", 20},
      {{:recognize_condition, :fired}, "pending", nil, "fired", 20},
      {{:recognize_condition, :fired}, "canceled", nil, "canceled", nil},
      {{:recognize_condition, :staged}, "pending", 10, "pending", 10},
      {:mark_fired, "pending", 10, "fired", 20},
      {:mark_fired, "canceled", 10, "canceled", 10},
      {:finalize_source, "pending", 10, "fired", 10},
      {:finalize_source, "canceled", 10, "canceled", 10},
      {:fail_carrier, "pending", 10, "fired", 20},
      {:fail_carrier, "fired", 10, "fired", 10},
      {:cancel_source, "pending", 10, "canceled", 10},
      {:cancel_source, "fired", 10, "fired", 10},
      {:reschedule_source, "pending", 10, "pending", nil},
      {:reschedule_source, "fired", 10, "fired", 10},
      {:consume_internal, "pending", nil, "pending", nil},
      {:advance_cron, "pending", nil, "pending", 20}
    ]

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               for {{action, state, fired_at, expected_state, expected_at}, index} <-
                     Enum.with_index(cases) do
                 id = "wake-#{index}"
                 seed_wake(txn, id, state, fired_at)

                 params =
                   case action do
                     {:recognize_condition, _} -> [id, 20, "condition", "{}"]
                     :reschedule_source -> [id, "new-recipient", "updated notice", 40]
                     :advance_cron -> [id, 40, 20]
                     _ -> [id, 20]
                   end

                 if action == :cancel_source and state == "pending" do
                   assert Wakes.cancel_in_txn(
                            txn,
                            %{
                              wake_id: id,
                              requester: %{kind: "process", id: "tightbeam:wake-scheduler"},
                              reason_kind: "consumer_unavailable",
                              causal_source: %{kind: "scheduler_delivery", id: id},
                              outcome: %{kind: "no_replacement"}
                            },
                            fn -> 20 end
                          )
                 else
                   NoticeTransition.apply_in_txn(txn, action, params)
                 end

                 assert [[expected_state, expected_at]] ==
                          Txn.q(txn, "SELECT state,firedAt FROM wakes WHERE wakeId=?1", [id]),
                        inspect({action, state, fired_at})
               end

               seed_wake(txn, "internal", "pending", nil, "rate_limit_reset")
               NoticeTransition.apply_in_txn(txn, :consume_internal, ["internal", 20])

               assert [["fired", 20]] ==
                        Txn.q(txn, "SELECT state,firedAt FROM wakes WHERE wakeId='internal'")

               :ok
             end)
  end

  test "receipt repair respects the joined turn, recipient, and fill-only backfill", %{db: db} do
    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               for source <- ~w(receipted mismatch dangling backfill) do
                 seed_wake(txn, source, "pending", 10)

                 assert :no_turn =
                          NoticeTransition.apply_in_txn(txn, :acknowledge_existing_turn, [source])
               end

               Txn.q(txn, """
               INSERT INTO turns(seq,sessionKey,messageId,wakeId,origin,prompt,status,createdAt)
               VALUES (1,'recipient','message-1','backfill','process:test','notice','delivered',1),
                      (2,'other','message-2',NULL,'process:test','notice','delivered',1)
               """)

               NoticeTransition.apply_in_txn(txn, :record_delivery, ["receipted", 1])
               NoticeTransition.apply_in_txn(txn, :record_delivery, ["mismatch", 2])
               NoticeTransition.apply_in_txn(txn, :record_delivery, ["dangling", 99])

               assert :delivered = NoticeProgress.read_in_txn(txn, "receipted")

               assert {:existing_turn, true} =
                        NoticeTransition.apply_in_txn(txn, :acknowledge_existing_turn, [
                          "receipted"
                        ])

               assert {:existing_turn, false} =
                        NoticeTransition.apply_in_txn(txn, :acknowledge_existing_turn, [
                          "receipted"
                        ])

               assert {:existing_turn, false} =
                        NoticeTransition.apply_in_txn(txn, :acknowledge_existing_turn, [
                          "mismatch"
                        ])

               assert :no_turn =
                        NoticeTransition.apply_in_txn(txn, :acknowledge_existing_turn, [
                          "dangling"
                        ])

               assert [["fired", 10]] ==
                        Txn.q(txn, "SELECT state,firedAt FROM wakes WHERE wakeId='receipted'")

               assert [["pending", 10]] ==
                        Txn.q(txn, "SELECT state,firedAt FROM wakes WHERE wakeId='mismatch'")

               [[rowid]] = Txn.q(txn, "SELECT rowid FROM wakes WHERE wakeId='backfill'")
               NoticeTransition.apply_in_txn(txn, :backfill_delivery, [rowid])

               assert [[1]] =
                        Txn.q(txn, "SELECT deliveredTurnSeq FROM wakes WHERE rowid=?1", [rowid])

               NoticeTransition.apply_in_txn(txn, :record_delivery, ["backfill", 2])
               NoticeTransition.apply_in_txn(txn, :backfill_delivery, [rowid])

               assert [[2]] =
                        Txn.q(txn, "SELECT deliveredTurnSeq FROM wakes WHERE rowid=?1", [rowid])

               NoticeTransition.apply_in_txn(txn, :reschedule_source, [
                 "backfill",
                 "other",
                 "changed",
                 40
               ])

               assert [["recipient", "notice", 10]] ==
                        Txn.q(txn, "SELECT sessionKey,prompt,firedAt FROM wakes WHERE rowid=?1", [
                          rowid
                        ])

               :ok
             end)
  end

  test "batch actions seal included sources and keep committed history immutable", %{db: db} do
    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               for id <- ~w(deliver fail release) do
                 seed_wake(txn, id, "pending", nil)
                 seed_wake(txn, id <> "-carrier", "pending", nil)

                 Txn.q(
                   txn,
                   "UPDATE wakes SET digest=1,class='fyi',classElection='sender' WHERE wakeId=?1",
                   [id <> "-carrier"]
                 )

                 NoticeTransition.apply_in_txn(txn, :seal_batch, [
                   id,
                   id,
                   "recipient",
                   id,
                   "test",
                   1,
                   1,
                   2,
                   "idle",
                   id <> "-token",
                   "envelope",
                   "hash",
                   id <> "-carrier",
                   1,
                   8
                 ])

                 NoticeTransition.apply_in_txn(txn, :include_source, [
                   id <> "-member",
                   id,
                   id,
                   id,
                   id,
                   id,
                   1,
                   "test",
                   "process:test",
                   "wake",
                   "notice",
                   6,
                   2
                 ])

                 assert :sealed = NoticeProgress.read_in_txn(txn, id)
               end

               assert 1 == changes(txn, :deliver_batch, ["deliver-carrier", 20])
               assert :delivered = NoticeProgress.read_in_txn(txn, "deliver")
               assert 0 == changes(txn, :fail_batch, ["deliver-carrier", 30, "failure"])

               assert :immutable =
                        NoticeTransition.apply_in_txn(txn, :release_unclaimed_batch, [
                          "deliver",
                          "readdress",
                          30
                        ])

               assert 1 == changes(txn, :fail_batch, ["fail-carrier", 20, "failure"])
               assert 0 == changes(txn, :deliver_batch, ["fail-carrier", 30])

               assert [["delivery_failed", 20]] =
                        Txn.q(
                          txn,
                          "SELECT state,deliveredAt FROM notice_batches WHERE batchId='fail'"
                        )

               assert 0 ==
                        changes(txn, :release_readdressed_member, [
                          "deliver",
                          "deliver",
                          30,
                          "late"
                        ])

               assert [["included", nil, nil]] =
                        Txn.q(
                          txn,
                          "SELECT state,canceledAt,cancellationRef FROM notice_batch_members WHERE memberId='deliver-member'"
                        )

               assert 1 ==
                        changes(txn, :release_readdressed_member, [
                          "fail",
                          "fail",
                          30,
                          "readdress"
                        ])

               assert [["canceled", 30, "readdress"]] =
                        Txn.q(
                          txn,
                          "SELECT state,canceledAt,cancellationRef FROM notice_batch_members WHERE memberId='fail-member'"
                        )

               assert {:released, "release-carrier"} =
                        NoticeTransition.apply_in_txn(txn, :release_unclaimed_batch, [
                          "release",
                          "readdress",
                          30
                        ])

               assert :pending = NoticeProgress.read_in_txn(txn, "release")

               assert 0 ==
                        changes(txn, :release_readdressed_member, [
                          "release",
                          "release",
                          40,
                          "duplicate"
                        ])

               assert 0 == changes(txn, :cancel_active_member, ["deliver-member", 30, "late"])
               assert 0 == changes(txn, :cancel_empty_batch, ["deliver"])

               Txn.q(txn, """
               INSERT INTO notice_batches(batchId,recipientAddress,sessionKey,visibilityScope,policyRevision,state,dueAt,openedAt)
               VALUES ('open','historical','recipient','scope','test','open',1,1)
               """)

               seed_wake(txn, "active-source", "pending", nil)

               Txn.q(txn, """
               INSERT INTO notice_batch_members(memberId,batchId,sourceWakeId,policyRef,
                 recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,
                 cause,class,payload,renderedBytes,state,addedAt)
               VALUES ('active-member','open','active-source','test','historical','scope',1,
                 'test','process:test','wake','fyi','notice',6,'active',1)
               """)

               assert 0 == changes(txn, :cancel_empty_batch, ["open"])

               assert [["open", nil]] =
                        Txn.q(
                          txn,
                          "SELECT state,terminalCause FROM notice_batches WHERE batchId='open'"
                        )

               assert [["active", nil]] =
                        Txn.q(
                          txn,
                          "SELECT state,canceledAt FROM notice_batch_members WHERE memberId='active-member'"
                        )

               assert 1 ==
                        changes(txn, :cancel_active_member, ["active-member", 30, "withdrawal"])

               assert 1 == changes(txn, :cancel_empty_batch, ["open"])
               assert 0 == changes(txn, :cancel_empty_batch, ["open"])
               :ok
             end)
  end

  defp changes(txn, action, params) do
    NoticeTransition.apply_in_txn(txn, action, params)
    Txn.changes(txn)
  end

  defp seed_wake(txn, id, state, fired_at, consumer \\ "prompt") do
    Txn.q(
      txn,
      """
      INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt,state,firedAt,consumer)
      VALUES (?1,'recipient','process:test','notice',1,1,?2,?3,?4)
      """,
      [id, state, fired_at, consumer]
    )
  end
end
