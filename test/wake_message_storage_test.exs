defmodule Tightbeam.WakeMessageStorageTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    DB,
    GuardRuntimeFixture,
    Ledger,
    NoticeBatcher,
    NoticeSubmission,
    NoticeTransition,
    Schema,
    Wakes
  }

  alias Tightbeam.DB.Txn

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp_dir} do
    prepared = GuardRuntimeFixture.prepare!(tmp_dir, "schema_shape_runtime.exs")

    db_opts = [
      name: :wake_message_storage_test_db,
      path: Path.join(prepared.base, "state.db"),
      guard_inputs: [],
      payload_root: prepared.payload
    ]

    db = start_supervised!({DB, db_opts})
    :ok = Schema.ensure_all(db)
    %{db: db, db_opts: db_opts}
  end

  test "a failed wake message install rolls back and can retry without touching inline wakes",
       %{db: db} do
    assert {:ok, [[stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    wake =
      Wakes.schedule(db, %{
        session_key: "storage-recipient",
        origin: "user:sender",
        prompt: "Inline payload",
        due_at: 0
      })

    inline = DB.query(db, "SELECT * FROM wakes WHERE wakeId=?1", [wake.wake_id])

    assert :ok =
             DB.execute(db, """
             DROP TABLE wake_message_links;
             DROP TABLE wake_messages;
             CREATE VIEW wake_message_links AS SELECT 1 AS messageId;
             """)

    failure = assert_raise MatchError, fn -> Schema.ensure_all(db) end
    assert {:error, %MatchError{term: {:error, message}}} = failure.term
    assert message =~ "views may not be indexed"
    assert {:ok, [["view", "wake_message_links"]]} = storage_objects(db)
    assert DB.query(db, "SELECT * FROM wakes WHERE wakeId=?1", [wake.wake_id]) == inline
    assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert :ok = DB.execute(db, "DROP VIEW wake_message_links")

    for _ <- 1..2 do
      assert :ok = Schema.ensure_all(db)

      assert {:ok,
              [
                ["table", "wake_message_links"],
                ["index", "wake_message_links_message"],
                ["table", "wake_messages"]
              ]} = storage_objects(db)

      assert {:ok, [[0, 0]]} =
               DB.query(db, """
               SELECT (SELECT count(*) FROM wake_messages),
                      (SELECT count(*) FROM wake_message_links)
               """)

      assert DB.query(db, "SELECT * FROM wakes WHERE wakeId=?1", [wake.wake_id]) == inline
      assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")
      assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
    end
  end

  test "an incompatible installed object refuses the domain upgrade and rolls back its work",
       %{db: db} do
    assert {:ok, [[stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert :ok =
             DB.execute(db, """
             DROP TABLE wake_message_links;
             DROP TABLE wake_messages;
             CREATE TABLE wake_messages(messageId INTEGER PRIMARY KEY);
             """)

    assert {:error, %Schema.ShapeError{message: message}} = Schema.install_wake_messages_v1(db)
    assert message == "incompatible_wake_storage: unexpected definition of wake_messages"
    assert {:ok, [["table", "wake_messages"]]} = storage_objects(db)
    assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert :ok = DB.execute(db, "DROP TABLE wake_messages")
    assert :ok = Schema.ensure_all(db)
    assert {:ok, installed} = storage_objects(db)
    assert length(installed) == 3
    assert :ok = Schema.ensure_all(db)
    assert {:ok, ^installed} = storage_objects(db)
  end

  test "a linked prompt survives reopening, delivery and inline restoration", %{
    db: db,
    db_opts: db_opts
  } do
    seed_recipients(db)

    prompt = "Linked prompt"

    wake =
      Wakes.schedule(db, %{
        session_key: "recipient",
        origin: "process:test",
        class: "input-needed",
        prompt: "This wake requires a release that reads linked messages.",
        due_at: 1
      })

    link_prompt(db, wake.wake_id, prompt)

    stop_supervised!(DB)
    db = start_supervised!({DB, db_opts})
    :ok = Schema.ensure_all(db)

    assert %{prompt: ^prompt} = Wakes.get(db, wake.wake_id)
    assert [%{prompt: ^prompt}] = Wakes.list_for_session(db, "recipient")

    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})
    lane = __MODULE__.Lane
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})
    opts = [conn_registry: registry, lane_manager: lane]

    assert [carrier] = NoticeBatcher.recover(db, 1, opts, "recipient")
    assert [%{prompt: ^prompt}] = Wakes.digest_members(db, carrier)

    assert {:ok, turn} = Ledger.claim_next(db, "recipient", "test")
    assert turn.wake_id == carrier
    assert turn.prompt =~ prompt
    refute turn.prompt =~ wake.prompt

    evidence =
      NoticeSubmission.prewrite_evidence(
        :prompt,
        {:acp_request_not_dispatched, {:transport_capacity_exceeded, 201, 200}}
      )

    assert {:ok, [successor]} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, turn.seq, "failed", "not dispatched",
                        owner_lease: turn.owner_lease,
                        prewrite_evidence: evidence
                      )

               NoticeSubmission.restore_in_txn(txn, turn, evidence)
             end)

    assert %{prompt: ^prompt, state: "pending", due_at: due_at} = Wakes.get(db, successor)

    assert {:ok, [[^prompt]]} =
             DB.query(db, "SELECT prompt FROM wakes WHERE wakeId=?1", [successor])

    assert {:ok, []} =
             DB.query(db, "SELECT 1 FROM wake_message_links WHERE wakeId=?1", [successor])

    assert [retry_carrier] = NoticeBatcher.recover(db, due_at, opts, "recipient")
    refute retry_carrier == carrier
    assert [] = NoticeBatcher.recover(db, due_at, opts, "recipient")
  end

  test "re-address reads the linked payload and withdrawal preserves its history", %{db: db} do
    seed_recipients(db)
    prompt = "Payload for a different recipient"

    source =
      Wakes.schedule(db, %{
        session_key: "recipient",
        creator_session_key: "recipient",
        origin: "recipient",
        prompt: "This wake requires a release that reads linked messages.",
        due_at: 1
      })

    link_prompt(db, source.wake_id, prompt)

    assert {:ok, %{wake_id: replacement, session_key: "alternate", prompt: ^prompt}} =
             DB.transaction(db, &Wakes.retarget_in_txn(&1, source.wake_id, "alternate"))

    assert {:ok, [[^prompt]]} =
             DB.query(db, "SELECT prompt FROM wakes WHERE wakeId=?1", [replacement])

    assert {:ok, {:accepted_in_txn, _, %{canceled: true}}} =
             DB.transaction(db, fn txn ->
               Wakes.cancel_in_txn(txn, %{
                 wake_id: source.wake_id,
                 expected_origin: source.origin,
                 requester: %{kind: "session", id: "recipient"},
                 reason_kind: "requester_withdrew",
                 causal_source: %{
                   kind: "verb_call",
                   accepted_event: %{
                     origin: source.origin,
                     session_key: "recipient",
                     principal: {:session, "recipient"}
                   }
                 },
                 outcome: %{kind: "no_replacement"}
               })
             end)

    assert %{state: "canceled", prompt: ^prompt} = Wakes.get(db, source.wake_id)
    assert %{state: "pending", prompt: ^prompt} = Wakes.get(db, replacement)
  end

  test "same-ID revision detaches a link only while the source is pending without a receipt", %{
    db: db
  } do
    seed_recipients(db)

    for receipt <- [nil, 73] do
      source =
        Wakes.schedule(db, %{
          session_key: "recipient",
          origin: "process:test",
          prompt: "This wake requires a release that reads linked messages.",
          due_at: 1
        })

      link_prompt(db, source.wake_id, "Linked revision history")

      if receipt do
        assert {:ok, []} =
                 DB.transaction(db, fn txn ->
                   NoticeTransition.apply_in_txn(txn, :record_delivery, [source.wake_id, receipt])
                 end)
      end

      before = Wakes.get(db, source.wake_id)

      assert %{state: "pending", prompt: "Linked revision history", delivered_turn_seq: ^receipt} =
               before

      assert {:ok, [[message_id]]} =
               DB.query(db, "SELECT messageId FROM wake_message_links WHERE wakeId=?1", [
                 source.wake_id
               ])

      assert {:ok, changes} =
               DB.transaction(db, fn txn ->
                 NoticeTransition.apply_in_txn(txn, :reschedule_source, [
                   source.wake_id,
                   "alternate",
                   "Revised inline prompt",
                   2
                 ])

                 Txn.changes(txn)
               end)

      if receipt do
        assert changes == 0
        assert Wakes.get(db, source.wake_id) == before

        assert {:ok, [[^message_id]]} =
                 DB.query(db, "SELECT messageId FROM wake_message_links WHERE wakeId=?1", [
                   source.wake_id
                 ])
      else
        assert changes == 1

        assert %{
                 wake_id: id,
                 session_key: "alternate",
                 prompt: "Revised inline prompt",
                 due_at: 2
               } =
                 Wakes.get(db, source.wake_id)

        assert id == source.wake_id

        assert {:ok, []} =
                 DB.query(db, "SELECT messageId FROM wake_message_links WHERE wakeId=?1", [
                   source.wake_id
                 ])
      end

      assert {:ok, [["Linked revision history"]]} =
               DB.query(db, "SELECT prompt FROM wake_messages WHERE messageId=?1", [message_id])
    end
  end

  defp seed_recipients(db) do
    :ok =
      DB.execute(db, """
      INSERT INTO users(userId,isAdmin,createdAt) VALUES ('owner',1,1);
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES ('recipient','Recipient','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1),
        ('alternate','Alternate','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1);
      """)
  end

  defp link_prompt(db, wake_id, prompt) do
    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               [[message_id]] =
                 Txn.q(txn, "INSERT INTO wake_messages(prompt) VALUES (?1) RETURNING messageId", [
                   prompt
                 ])

               Txn.q(txn, "INSERT INTO wake_message_links(wakeId,messageId) VALUES (?1,?2)", [
                 wake_id,
                 message_id
               ])

               :ok
             end)
  end

  defp storage_objects(db) do
    DB.query(db, """
    SELECT type, name FROM sqlite_schema
    WHERE name IN ('wake_messages', 'wake_message_links', 'wake_message_links_message')
    ORDER BY name
    """)
  end
end
