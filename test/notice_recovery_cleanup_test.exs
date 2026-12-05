defmodule Tightbeam.NoticeRecoveryCleanupTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, NoticeBatcher, Schema, Wakes}

  @private_input "synthetic-private-notice-input"

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      INSERT INTO users(userId,isAdmin,createdAt) VALUES ('owner',1,1);
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES ('recipient','Recipient','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1);
      """)

    %{db: db}
  end

  test "write-path preparation preserves its cause and defers the pending wake", %{db: db} do
    wake = source(db, "missing-recipient")

    :ok =
      DB.execute(db, """
      CREATE TRIGGER refuse_source_disposal BEFORE INSERT ON wake_cancellations
      BEGIN
        SELECT RAISE(ABORT, 'no such function: #{@private_input}');
      END;
      """)

    {[], log} = with_log(fn -> NoticeBatcher.recover(db, 1) end)
    assert log =~ "notice source #{wake.wake_id} preparation deferred (persistence_refused)"
    assert log =~ "Tightbeam.DB.Error: no such function"
    refute log =~ @private_input
    assert %{state: "pending"} = Wakes.get(db, wake.wake_id)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wake_cancellations")
  end

  test "an unresolved cancellation leaves a due source pending", %{db: db} do
    wake = source(db, "missing-recipient", %{due_at: -2})

    {[], log} = with_log(fn -> NoticeBatcher.recover(db, -1) end)
    assert log =~ "notice source #{wake.wake_id} cancellation failed: unresolved"
    refute log =~ @private_input
    assert %{state: "pending"} = Wakes.get(db, wake.wake_id)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wake_cancellations")
  end

  test "source preparation reports both the failed update and failed cleanup", %{db: db} do
    wake = source(db, "recipient")

    :ok =
      DB.execute(db, """
      CREATE TRIGGER refuse_source_preparation BEFORE UPDATE OF sourceAddress ON wakes
      BEGIN
        SELECT RAISE(ROLLBACK, 'no such function: #{@private_input}');
      END;
      """)

    {[], log} = with_log(fn -> NoticeBatcher.recover(db, 1) end)

    assert log =~
             "notice source preparation cleanup failed: MatchError: no such savepoint. " <>
               "Source preparation failed: Tightbeam.DB.Error: no such function"

    assert log =~ "notice session drain refused"
    refute log =~ @private_input
    assert %{state: "pending"} = Wakes.get(db, wake.wake_id)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM notice_batches")
  end

  test "source reconciliation reports both failures and still returns the cleanup error", %{
    db: db
  } do
    :ok =
      DB.execute(db, """
      INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt)
      VALUES ('assignment','Test assignment','recipient','owner',1);
      """)

    wake =
      source(db, "recipient", %{
        assignment_id: "assignment",
        obligation_ref: "assignment",
        creator_session_key: "recipient",
        wait_mode: "after-turn"
      })

    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        DB.Txn.q(
          txn,
          """
          INSERT INTO supervision_liveness_sidecar(wakeId,assignmentId,controllerOrigin,controllerState)
          VALUES (?1,'assignment','holder_continuation','pending')
          """,
          [wake.wake_id]
        )

        DB.Txn.q(
          txn,
          "UPDATE wakes SET state='fired',firedAt=1,deliveredTurnSeq=1 WHERE wakeId=?1",
          [
            wake.wake_id
          ]
        )

        DB.Txn.exec(txn, """
        CREATE TRIGGER refuse_source_settlement BEFORE UPDATE OF controllerState ON supervision_liveness_sidecar
        BEGIN
          SELECT RAISE(ROLLBACK, 'no such function: #{@private_input}');
        END;
        """)
      end)

    {{:error, %MatchError{term: {:error, message}}}, log} =
      with_log(fn -> Wakes.reconcile_delivered_sources(db, "recipient", wake.wake_id) end)

    assert message =~ "no such savepoint"

    assert log =~
             "notice source action cleanup failed: MatchError: no such savepoint. " <>
               "Source action failed: Tightbeam.DB.Error: no such function"

    refute log =~ @private_input

    assert {:ok, [["pending"]]} =
             DB.query(db, "SELECT controllerState FROM supervision_liveness_sidecar")
  end

  for delivery <- [:direct, :carrier] do
    @tag delivery: delivery
    test "turn-end recovery settles a compact continuation delivered by #{delivery}", %{
      db: db,
      delivery: delivery
    } do
      :ok =
        DB.execute(db, """
        INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt)
        VALUES ('assignment','Test assignment','recipient','owner',1);
        """)

      wake =
        source(db, "recipient", %{
          assignment_id: "assignment",
          obligation_ref: "assignment",
          creator_session_key: "recipient",
          wait_mode: "after-turn"
        })

      delivered_wake =
        case delivery do
          :direct -> wake
          :carrier -> source(db, "recipient")
        end

      assert {:ok, []} =
               DB.query(
                 db,
                 """
                 INSERT INTO supervision_liveness_sidecar(wakeId,assignmentId,controllerOrigin,controllerState)
                 VALUES (?1,'assignment','holder_continuation','pending')
                 """,
                 [wake.wake_id]
               )

      assert {:ok, []} =
               DB.query(
                 db,
                 """
                 INSERT INTO turns(seq,sessionKey,messageId,wakeId,origin,prompt,status,createdAt)
                 VALUES (1,'recipient','message',?1,'process:test','Delivered','delivered',1)
                 """,
                 [delivered_wake.wake_id]
               )

      if delivery == :carrier do
        assert {:ok, []} =
                 DB.query(
                   db,
                   """
                   INSERT INTO notice_batches
                     (batchId,recipientAddress,sessionKey,visibilityScope,policyRevision,state,
                      dueAt,openedAt,sealedAt,deliveryToken,envelope,deliveryWakeId)
                   VALUES ('batch','session:recipient','recipient','scope','r1','delivered',
                           1,1,1,'token','envelope',?1)
                   """,
                   [delivered_wake.wake_id]
                 )

        assert {:ok, []} =
                 DB.query(
                   db,
                   """
                   INSERT INTO notice_batch_members
                     (memberId,batchId,sourceWakeId,policyRef,recipientAddress,visibilityScope,
                      publicationSeq,policyRevision,senderPrincipal,cause,class,payload,
                      renderedBytes,state,addedAt)
                   VALUES ('member','batch',?1,'policy','session:recipient','scope',
                           1,'r1','process:test','test','fyi','payload',7,'included',1)
                   """,
                   [wake.wake_id]
                 )
      end

      assert {:ok, []} =
               DB.transaction(db, fn txn ->
                 DB.Txn.q(
                   txn,
                   """
                   INSERT INTO wake_triggers(wakeId,dueAt,waitMode,recognitionPath)
                   SELECT wakeId,dueAt,waitMode,'after-turn' FROM wakes WHERE wakeId=?1
                   """,
                   [wake.wake_id]
                 )

                 DB.Txn.q(
                   txn,
                   """
                   UPDATE wakes SET state='fired',firedAt=1,deliveredTurnSeq=1,waitMode=NULL
                   WHERE wakeId=?1
                   """,
                   [wake.wake_id]
                 )
               end)

      assert {:ok, [["pending"]]} =
               DB.query(db, "SELECT controllerState FROM supervision_liveness_sidecar")

      assert :ok = Wakes.reconcile_turn_delivered_sources(db, 1)
      assert :ok = Wakes.reconcile_turn_delivered_sources(db, 1)

      assert {:ok, [["settled"]]} =
               DB.query(db, "SELECT controllerState FROM supervision_liveness_sidecar")
    end
  end

  defp source(db, recipient, overrides \\ %{}) do
    Wakes.schedule(
      db,
      Map.merge(
        %{
          session_key: recipient,
          origin: "process:test",
          prompt: @private_input,
          due_at: 0
        },
        overrides
      )
    )
  end
end
