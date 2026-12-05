defmodule Tightbeam.WakeMessageStorageTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    ConditionFacts,
    DB,
    Delivery,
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

  test "inline and compact fact or fallback sources keep filing order in one delivery",
       %{db: db} do
    seed_recipients(db)

    fact_input = %{
      kind: "fixture-ready",
      scope: "match",
      origin: "process:test",
      owner_user_id: "owner"
    }

    assert {:ok, %{fact_id: earlier_fact}} =
             DB.transaction(db, &ConditionFacts.file_in_txn(&1, fact_input))

    for {id, compact?, scope, due_at} <- [
          {"inline-match", false, "match", Wakes.no_deadline()},
          {"compact-fallback", true, "different", 1},
          {"compact-match", true, "match", Wakes.no_deadline()},
          {"inline-fallback", false, "different", 1}
        ] do
      Application.put_env(:tightbeam, :compact_wake_writes, compact?)

      assert %{wake_id: ^id, condition_after_id: ^earlier_fact} =
               Wakes.schedule(db, %{
                 wake_id: id,
                 session_key: "recipient",
                 origin: "process:test",
                 prompt: id,
                 due_at: due_at,
                 condition_kind: fact_input.kind,
                 condition_scope: scope,
                 compact_trigger: true
               })
    end

    Application.put_env(:tightbeam, :compact_wake_writes, false)

    assert {:ok, []} =
             DB.transaction(db, &Wakes.recognize_condition_fact_in_txn(&1, earlier_fact))

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT COUNT(*) FROM wakes WHERE firedAt IS NOT NULL")

    assert %{fact_id: fact_id} = ConditionFacts.file(db, :compact_writer_scheduler, fact_input)
    assert fact_id > earlier_fact

    assert {:ok,
            [
              ["inline-match", "condition"],
              ["compact-fallback", "fallback"],
              ["compact-match", "condition"],
              ["inline-fallback", "fallback"]
            ]} =
             DB.query(db, "SELECT wakeId,firedBy FROM wakes ORDER BY rowid")

    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})
    lane = __MODULE__.Lane
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})
    opts = [conn_registry: registry, lane_manager: lane]

    assert [carrier] =
             NoticeBatcher.recover(db, System.system_time(:millisecond), opts, "recipient")

    assert Enum.map(Wakes.digest_members(db, carrier), & &1.wake_id) ==
             ["inline-match", "compact-fallback", "compact-match", "inline-fallback"]

    assert {:ok, turn} = Ledger.claim_next(db, "recipient", "test")
    assert turn.wake_id == carrier
    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert [] = NoticeBatcher.recover(db, System.system_time(:millisecond), opts, "recipient")
  end

  test "a compact trigger commits atomically and delivers after reopening with the switch off",
       %{db: db, db_opts: db_opts} do
    seed_recipients(db)
    Application.put_env(:tightbeam, :compact_wake_writes, true)

    input = %{
      wake_id: "compact-timer",
      session_key: "recipient",
      origin: "process:test",
      prompt: "Scheduled notice",
      due_at: 1,
      compact_trigger: true
    }

    :ok =
      DB.execute(db, """
      CREATE TRIGGER refuse_companion BEFORE INSERT ON wake_triggers
      BEGIN SELECT RAISE(ABORT, 'companion refused'); END
      """)

    assert {:error, %DB.Error{message: message}} =
             DB.transaction(db, &Wakes.schedule_in_txn(&1, input))

    assert message =~ "companion refused"

    assert {:ok, [[0, 0]]} =
             DB.query(db, """
             SELECT (SELECT COUNT(*) FROM wakes WHERE wakeId='compact-timer'),
                    (SELECT COUNT(*) FROM wake_triggers WHERE wakeId='compact-timer')
             """)

    :ok = DB.execute(db, "DROP TRIGGER refuse_companion")
    assert %{wake_id: "compact-timer", due_at: 1} = Wakes.schedule(db, input)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT dueAt FROM wake_triggers WHERE wakeId='compact-timer'")

    Application.put_env(:tightbeam, :compact_wake_writes, false)
    stop_supervised!(DB)
    db = start_supervised!({DB, db_opts})
    :ok = Schema.ensure_all(db)

    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})
    lane = __MODULE__.Lane
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})
    opts = [conn_registry: registry, lane_manager: lane]

    assert [carrier] = NoticeBatcher.recover(db, 1, opts, "recipient")
    assert [%{wake_id: "compact-timer"}] = Wakes.digest_members(db, carrier)
    assert {:ok, turn} = Ledger.claim_next(db, "recipient", "test")
    assert turn.wake_id == carrier
    assert turn.prompt =~ "Scheduled notice"
    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert [] = NoticeBatcher.recover(db, 1, opts, "recipient")
    assert %{state: "fired", delivered_turn_seq: seq} = Wakes.get(db, "compact-timer")
    assert seq == turn.seq
  end

  test "ordinary retry commits its linked payload and lineage together, then delivers with the flag off",
       %{db: db, db_opts: db_opts} do
    seed_recipients(db)
    Application.put_env(:tightbeam, :compact_wake_writes, true)

    wake =
      Wakes.schedule(db, %{
        session_key: "recipient",
        origin: "process:test",
        class: "status-query",
        prompt: "Authored prompt",
        due_at: 1
      })

    turn = fail_prompt(db, wake, sender: wake.origin)
    assert turn.prompt == "[from process:test]\n\nAuthored prompt"

    :ok =
      DB.execute(db, """
      CREATE TRIGGER refuse_retry_link BEFORE INSERT ON wake_message_links
      BEGIN SELECT RAISE(ABORT, 'retry link refused'); END
      """)

    assert {:error, %DB.Error{}} = retry(db, turn)

    assert {:ok, [[1, 0, 0, 0]]} =
             DB.query(db, """
             SELECT (SELECT COUNT(*) FROM wakes),
                    (SELECT COUNT(*) FROM wake_messages),
                    (SELECT COUNT(*) FROM wake_message_links),
                    (SELECT COUNT(*) FROM wake_retry_attempts)
             """)

    :ok = DB.execute(db, "DROP TRIGGER refuse_retry_link")
    assert {:ok, {:retry, successor}} = retry(db, turn)
    assert {:ok, {:retry, ^successor}} = retry(db, turn)
    assert {:ok, [[inline, message_id, stored_prompt]]} = retry_payload(db, successor)
    assert is_integer(message_id)
    assert stored_prompt == turn.prompt
    assert inline == "This wake requires a Tightbeam release that reads linked wake messages."

    assert %{class: "status-query", due_at: due_at, prompt: ^stored_prompt} =
             Wakes.get(db, successor)

    assert {:ok, [[^successor, 1, "pending"]]} =
             DB.query(
               db,
               "SELECT wakeId,attempt,outcome FROM wake_retry_attempts WHERE predecessorWakeId=?1",
               [wake.wake_id]
             )

    Application.put_env(:tightbeam, :compact_wake_writes, false)
    stop_supervised!(DB)
    db = start_supervised!({DB, db_opts})
    :ok = Schema.ensure_all(db)

    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})
    lane = __MODULE__.Lane
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})
    opts = [conn_registry: registry, lane_manager: lane]

    assert [carrier] = NoticeBatcher.recover(db, due_at, opts, "recipient")
    assert [%{wake_id: ^successor, prompt: ^stored_prompt}] = Wakes.digest_members(db, carrier)
    assert {:ok, delivered} = Ledger.claim_next(db, "recipient", "test")
    assert delivered.wake_id == carrier
    assert delivered.prompt =~ stored_prompt
    refute delivered.prompt =~ inline
    delivered_seq = delivered.seq

    assert :ok =
             Ledger.finish(db, delivered_seq, "delivered", nil,
               owner_lease: delivered.owner_lease
             )

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT seq FROM turns WHERE sessionKey='recipient' AND status IN ('queued','running')"
             )

    assert {:ok, {:retry, ^successor}} = retry(db, turn)
    assert [] = NoticeBatcher.recover(db, due_at, opts, "recipient")

    assert %{state: "fired", delivered_turn_seq: ^delivered_seq} = Wakes.get(db, successor)

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE sessionKey='recipient' AND state='pending'"
             )

    root_id = wake.wake_id
    failed_seq = turn.seq

    assert {:ok, [[^root_id, nil, 0, ^successor], [^successor, ^root_id, 1, nil]]} =
             DB.query(db, """
             SELECT wakeId,predecessorWakeId,attempt,retryWakeId FROM wake_retry_attempts
             ORDER BY attempt
             """)

    assert {:ok, [[^failed_seq, ^root_id, "failed"], [^delivered_seq, ^carrier, "delivered"]]} =
             DB.query(
               db,
               "SELECT seq,wakeId,status FROM turns WHERE sessionKey='recipient' ORDER BY seq"
             )
  end

  test "a retry reuses only matching linked bytes and writes inline when disabled", %{db: db} do
    seed_recipients(db)
    prompt = "Original resolved prompt"

    for {compact?, opts, reuses?} <- [
          {true, [], true},
          {true, [sender: "process:test"], false},
          {false, [], false}
        ] do
      Application.put_env(:tightbeam, :compact_wake_writes, compact?)

      source =
        Wakes.schedule(db, %{
          session_key: "recipient",
          origin: "process:test",
          prompt: "Linked source",
          due_at: 1
        })

      link_prompt(db, source.wake_id, prompt)
      assert {:ok, [[_, source_message_id, ^prompt]]} = retry_payload(db, source.wake_id)
      turn = fail_prompt(db, Wakes.get(db, source.wake_id), opts)
      assert {:ok, {:retry, successor}} = retry(db, turn)
      assert {:ok, [[inline, message_id, linked]]} = retry_payload(db, successor)

      if compact? do
        assert linked == turn.prompt
        assert message_id == source_message_id == reuses?
      else
        assert inline == turn.prompt
        assert is_nil(message_id)
        assert is_nil(linked)
      end

      assert {:ok, [[_, ^source_message_id, ^prompt]]} = retry_payload(db, source.wake_id)
    end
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

  defp fail_prompt(db, wake, opts) do
    assert {:ok, {:appended, "recipient", _, _}} =
             DB.transaction(db, fn txn ->
               Delivery.deliver_prompt_in_txn(
                 txn,
                 "recipient",
                 wake.origin,
                 wake.prompt,
                 Keyword.merge(opts, wake_id: wake.wake_id, fire_wake_in_txn: true)
               )
             end)

    assert {:ok, turn} = Ledger.claim_next(db, "recipient", "test")

    assert :ok =
             Ledger.finish(db, turn.seq, "failed", "HTTP 429 rate limit exceeded",
               owner_lease: turn.owner_lease
             )

    turn
  end

  defp retry(db, turn) do
    DB.transaction(db, &Wakes.preserve_failed_intent_for_terminal_in_txn(&1, turn.seq))
  end

  defp retry_payload(db, wake_id) do
    DB.query(
      db,
      """
      SELECT wake.prompt, message.messageId, message.prompt FROM wakes wake
      LEFT JOIN wake_message_links link ON link.wakeId=wake.wakeId
      LEFT JOIN wake_messages message ON message.messageId=link.messageId
      WHERE wake.wakeId=?1
      """,
      [wake_id]
    )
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
