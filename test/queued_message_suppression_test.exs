defmodule Tightbeam.QueuedMessageSuppressionTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    Assignments,
    ConnRegistry,
    DB,
    Ledger,
    NoticeBatcher,
    Projection,
    QueuedMessageSuppression,
    Roles,
    Wakes
  }

  setup do
    db = String.to_atom("queued_message_suppression_#{System.unique_integer([:positive])}")
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = ensure_all_schemas(db)

    register_hosts(db, %{
      Tightbeam.Placement.local_host_name() => %{
        ssh: nil,
        base_dir: Application.fetch_env!(:tightbeam, :base_dir),
        cli_bin: nil
      }
    })

    :ok =
      DB.execute(db, """
      INSERT INTO sessions
        (sessionKey, displayName, ownerUserId, origin, archetype, identityName,
         harness, provider, model, thinkingLevel, modelContext, createdAt, updatedAt)
      VALUES
        ('k1', 'K1', 'carla', 'user:carla', 'default', 'default',
         'claude', 'anthropic', 'claude-sonnet-5', 'medium', NULL, 1, 1)
      """)

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET host=?1 WHERE sessionKey='k1'", [
        Tightbeam.Placement.local_host_name()
      ])

    %{db: db}
  end

  @tag prod_id_replacement: true
  test "newest prod replaces only the same sender, recipient and id", %{db: db} do
    session!(db, "k2")
    first = prod_wake!(db, "first", "page", "bridge", "k1", 60_000)
    second = prod_wake!(db, "changed text", "page", "bridge", "k1", 120_000)
    third = prod_wake!(db, "newest", "page", "bridge", "k1", 180_000)
    other_id = prod_wake!(db, "other id", "other", "bridge", "k1", 60_000)
    other_sender = prod_wake!(db, "other sender", "page", "another", "k1", 60_000)
    other_recipient = prod_wake!(db, "other recipient", "page", "bridge", "k2", 60_000)

    ordinary =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "process:bridge",
        prompt: "ordinary",
        due_at: System.system_time(:millisecond) + 60_000,
        sender_scheduled: true
      })

    assert first.replaced_wake_ids == []
    assert second.replaced_wake_ids == [first.wake_id]
    assert third.replaced_wake_ids == [second.wake_id]

    for wake <- [other_id, other_sender, other_recipient],
        do: assert(wake.replaced_wake_ids == [])

    refute Map.has_key?(ordinary, :replaced_wake_ids)

    assert Wakes.get(db, first.wake_id).state == "canceled"
    assert Wakes.get(db, second.wake_id).state == "canceled"
    assert Wakes.get(db, third.wake_id).state == "pending"
    assert third.due_at > second.due_at

    for wake <- [other_id, other_sender, other_recipient, ordinary] do
      assert Wakes.get(db, wake.wake_id).state == "pending"
    end

    second_id = second.wake_id
    third_id = third.wake_id

    assert {:ok, [["superseded", ^second_id]]} =
             DB.query(
               db,
               "SELECT reasonKind,replacementWakeId FROM wake_cancellations WHERE wakeId=?1",
               [first.wake_id]
             )

    assert {:ok, [["superseded", ^third_id]]} =
             DB.query(
               db,
               "SELECT reasonKind,replacementWakeId FROM wake_cancellations WHERE wakeId=?1",
               [second.wake_id]
             )
  end

  @tag prod_id_replacement: true
  test "queued prod withdraws while running and delivered prods remain", %{db: db} do
    queued = prod_wake!(db, "queued", "page", "bridge", "k1", 60_000)
    queued_seq = deliver_wake!(db, queued)
    newest = prod_wake!(db, "replacement", "page", "bridge", "k1", 120_000)

    assert {:ok, [["canceled"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [queued_seq])

    assert newest.replaced_wake_ids == [queued.wake_id]
    assert Wakes.get(db, newest.wake_id).state == "pending"

    running = prod_wake!(db, "running", "running", "bridge", "k1", 60_000)
    running_seq = deliver_wake!(db, running)
    assert {:ok, %{seq: ^running_seq, owner_lease: lease}} = Ledger.claim_next(db, "k1", "lane")
    later = prod_wake!(db, "later", "running", "bridge", "k1", 120_000)

    assert later.replaced_wake_ids == []

    assert {:ok, [["running"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [running_seq])

    assert :ok = Ledger.finish(db, running_seq, "delivered", nil, owner_lease: lease)
    after_delivery = prod_wake!(db, "after delivery", "running", "bridge", "k1", 180_000)

    assert after_delivery.replaced_wake_ids == [later.wake_id]
    refute running.wake_id in after_delivery.replaced_wake_ids

    assert {:ok, [["delivered"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [running_seq])
  end

  @tag prod_id_replacement: true
  test "a queued prod canceled by its replacement is handed to terminal publication", %{db: db} do
    Process.register(self(), Tightbeam.LaneManager)
    queued = prod_wake!(db, "queued", "page", "bridge", "k1", 60_000)
    queued_seq = deliver_wake!(db, queued)
    newest = prod_wake!(db, "replacement", "page", "bridge", "k1", 120_000)

    assert newest.replaced_wake_ids == [queued.wake_id]
    assert_receive {:"$gen_cast", {:publish_terminals, [^queued_seq]}}
  end

  test "a queued turn canceled by its sender's replacement is handed to terminal publication",
       %{db: db} do
    assignment!(db, "asg_publish")
    session!(db, "sender")

    :ok =
      DB.execute(
        db,
        "UPDATE assignments SET openedByUser=NULL,openedBySession='sender' WHERE id='asg_publish'"
      )

    Process.register(self(), Tightbeam.LaneManager)

    wake = fn prompt ->
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: prompt,
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        replacement_assignment_id: "asg_publish"
      })
    end

    old_seq = deliver_wake!(db, wake.("old prompt"))
    _new_seq = deliver_wake!(db, wake.("new prompt"))

    assert {:ok, [["canceled"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [old_seq])

    assert_receive {:"$gen_cast", {:publish_terminals, [^old_seq]}}
  end

  @tag prod_id_replacement: true
  test "a delivered predecessor is not listed", %{db: db} do
    old = prod_wake!(db, "old", "page", "bridge", "k1", 60_000)
    seq = deliver_wake!(db, old)
    assert {:ok, %{seq: ^seq, owner_lease: lease}} = Ledger.claim_next(db, "k1", "lane")
    assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: lease)
    new = prod_wake!(db, "new", "page", "bridge", "k1", 120_000)
    assert new.replaced_wake_ids == []
  end

  @tag prod_id_replacement: true
  test "a sealed notice batch retains its earlier prod", %{db: db} do
    start_supervised!({ConnRegistry, name: ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
    old = prod_wake!(db, "already sealed", "page", "bridge", "k1", 0)
    [carrier] = NoticeBatcher.recover(db)

    assert [%{delivery_wake_id: ^carrier, member_state: "included"}] =
             NoticeBatcher.source_refs(db, old.wake_id)

    new = prod_wake!(db, "newer prod", "page", "bridge", "k1", 60_000)
    assert new.replaced_wake_ids == []
    assert {:ok, [[prompt]]} = DB.query(db, "SELECT prompt FROM turns WHERE wakeId=?1", [carrier])
    assert prompt =~ "already sealed"

    assert {:ok, []} =
             DB.query(db, "SELECT replacementWakeId FROM wake_cancellations WHERE wakeId=?1", [
               old.wake_id
             ])
  end

  @tag prod_id_replacement: true
  test "a prod replaces its predecessor after linked work closes", %{db: db} do
    :ok = DB.execute(db, "INSERT INTO users (userId,createdAt) VALUES ('carla',1)")
    work_item!(db, "wi_prod_closed")

    for {assignment_id, work_item_id, prod_id} <- [
          {"asg_prod_closed", nil, "closed-assignment"},
          {"asg_prod_closed_item", "wi_prod_closed", "closed-work-item"}
        ] do
      assignment!(db, assignment_id)

      if work_item_id do
        assert {:ok, _} =
                 DB.query(db, "UPDATE assignments SET workItemId=?1 WHERE id=?2", [
                   work_item_id,
                   assignment_id
                 ])
      end

      old =
        Wakes.schedule(db, %{
          session_key: "k1",
          origin: "process:bridge",
          prompt: "stale notice",
          due_at: System.system_time(:millisecond) + 60_000,
          sender_scheduled: true,
          assignment_id: assignment_id,
          prod_id: prod_id,
          prod_sender: %{kind: "process", id: "bridge"}
        })

      assert %{assignment: %{state: "closed", outcome: "completed"}} =
               Assignments.__handle__(db, "attest", %{
                 principal: {:session, "k1"},
                 origin: "session:k1",
                 params: %{
                   assignment_id: assignment_id,
                   kind: "completion",
                   note: "fixture completion"
                 }
               })

      if work_item_id do
        assert {:ok, _} =
                 DB.query(db, "UPDATE work_items SET state='closed' WHERE id=?1", [work_item_id])
      end

      assert Wakes.get(db, old.wake_id).state == "pending"
      newest = prod_wake!(db, "current notice", prod_id, "bridge", "k1", 120_000)
      assert Wakes.get(db, old.wake_id).state == "canceled"
      assert Wakes.get(db, newest.wake_id).state == "pending"
      newest_id = newest.wake_id

      assert {:ok, [["superseded", ^newest_id]]} =
               DB.query(
                 db,
                 "SELECT reasonKind,replacementWakeId FROM wake_cancellations WHERE wakeId=?1",
                 [old.wake_id]
               )
    end
  end

  test "legacy liveness evidence does not suppress a stored notice", %{db: db} do
    assignment!(db, "asg_liveness")
    wake = liveness_wake!(db, "asg_liveness", "old liveness notice")
    seq = deliver_wake!(db, wake)

    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO supervision_liveness_receipts
          (assignmentId,sourceKind,sourceId,sourceAt,acceptedAt,generation,expiresAt)
        VALUES ('asg_liveness','progress','progress-1',?1,?2,2,NULL)
        """,
        [wake.created_at, wake.created_at + 1]
      )

    assert {:ok, %{seq: ^seq, prompt: prompt}} = Ledger.claim_next(db, "k1", "lane")
    assert prompt =~ "old liveness notice"
  end

  test "sender replacement is isolated by sender, holder, assignment and protected traffic", %{
    db: db
  } do
    assignment!(db, "asg_replace")
    assignment!(db, "asg_other")
    session!(db, "k2")
    session!(db, "other")
    session!(db, "reporter")
    session!(db, "sender")

    :ok =
      DB.execute(
        db,
        "UPDATE assignments SET openedByUser=NULL,openedBySession='sender' WHERE id='asg_replace'"
      )

    {:ok, own_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "replace-own",
        origin: "session:sender",
        prompt: "own earlier assignment message",
        assignment_id: "asg_replace"
      })

    other_sender_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:other",
        prompt: "other sender message",
        due_at: System.system_time(:millisecond) + 60_000,
        creator_session_key: "other",
        assignment_id: "asg_replace"
      })

    other_sender_seq = deliver_wake!(db, other_sender_wake)

    {:ok, other_sender_direct_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "replace-other-sender-direct",
        origin: "session:other",
        prompt: "other sender direct assignment message",
        assignment_id: "asg_replace"
      })

    {:ok, other_assignment_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "replace-other-assignment",
        origin: "session:sender",
        prompt: "same sender, other assignment",
        assignment_id: "asg_other"
      })

    {:ok, human_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "replace-human",
        origin: "user:carla",
        prompt: "human request",
        assignment_id: "asg_replace"
      })

    report_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "agent:reporter",
        prompt: "reported material",
        due_at: System.system_time(:millisecond) + 60_000,
        creator_session_key: "reporter",
        assignment_id: "asg_replace",
        class: "fyi",
        sender_scheduled: true
      })

    report_seq = deliver_wake!(db, report_wake)

    {:ok, process_failure_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "replace-process-failure",
        origin: "process:tightbeam",
        prompt: "system failure notice",
        assignment_id: "asg_replace"
      })

    decision_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "decision notice",
        due_at: System.system_time(:millisecond) + 60_000,
        assignment_id: "asg_replace",
        creator_session_key: "sender",
        target_gate: 0
      })

    {:ok, decision_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "replace-decision",
        wake_id: decision_wake.wake_id,
        origin: "session:sender",
        prompt: "decision notice",
        assignment_id: "asg_replace",
        request_ref: "dr_decision"
      })

    failure_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "failure notice",
        due_at: System.system_time(:millisecond) + 60_000,
        assignment_id: "asg_replace",
        creator_session_key: "sender",
        obligation_ref: "terminal-child-owner-notification:asg_replace"
      })

    {:ok, failure_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "replace-failure",
        wake_id: failure_wake.wake_id,
        origin: "session:sender",
        prompt: "failure notice",
        assignment_id: "asg_replace"
      })

    {:ok, other_holder_seq} =
      Ledger.enqueue(db, %{
        session_key: "k2",
        message_id: "replace-other-holder",
        origin: "session:sender",
        prompt: "same sender and assignment, other holder",
        assignment_id: "asg_replace"
      })

    replacement_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "replacement prompt",
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        replacement_assignment_id: "asg_replace",
        class: "fyi"
      })

    assert replacement_wake.delivery_rule == "notice-batching-v1 r2"

    assert {:ok, [["asg_replace"]]} =
             DB.query(
               db,
               "SELECT assignmentId FROM queued_message_replacement_requests WHERE wakeId=?1",
               [replacement_wake.wake_id]
             )

    replacement_seq = deliver_wake!(db, replacement_wake)

    assert {:ok, [["canceled"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [own_seq])

    for seq <- [
          other_sender_seq,
          other_sender_direct_seq,
          other_assignment_seq,
          human_seq,
          report_seq,
          process_failure_seq,
          decision_seq,
          failure_seq,
          other_holder_seq
        ] do
      assert {:ok, [["queued"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq])
    end

    assert {:ok, [[10]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM turns WHERE seq IN (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
               [
                 own_seq,
                 other_sender_seq,
                 other_sender_direct_seq,
                 other_assignment_seq,
                 human_seq,
                 report_seq,
                 process_failure_seq,
                 decision_seq,
                 failure_seq,
                 other_holder_seq
               ]
             )

    assert {:ok, [[detail]]} =
             DB.query(
               db,
               """
               SELECT detail FROM lifecycle_events
               WHERE kind='queued_message_suppressed' AND subject=?1
               """,
               [Integer.to_string(own_seq)]
             )

    assert detail =~ "sender-replacement"
    assert detail =~ "sender_requested_replacement"
    assert detail =~ "asg_replace"
    assert detail =~ "session:sender"
    assert detail =~ "#{replacement_seq}"
  end

  test "replacement delivery claims next and keeps source durable when request time regresses", %{
    db: db
  } do
    assignment!(db, "asg_next")
    session!(db, "sender")

    :ok =
      DB.execute(
        db,
        "UPDATE assignments SET openedByUser=NULL,openedBySession='sender' WHERE id='asg_next'"
      )

    old_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "old prompt",
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        replacement_assignment_id: "asg_next"
      })

    old_seq = deliver_wake!(db, old_wake)

    # The production edge is two requests in one millisecond. Put the older
    # durable request ahead of the current wall clock to exercise that tie
    # deterministically, including a clock step backward between requests.
    old_request_at = System.system_time(:millisecond) + 60_000

    {:ok, _} =
      DB.query(
        db,
        "UPDATE queued_message_replacement_requests SET requestedAt=?1 WHERE wakeId=?2",
        [old_request_at, old_wake.wake_id]
      )

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "new prompt",
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        replacement_assignment_id: "asg_next"
      })

    new_seq = deliver_wake!(db, wake)

    assert {:ok, [[new_request_at]]} =
             DB.query(
               db,
               "SELECT requestedAt FROM queued_message_replacement_requests WHERE wakeId=?1",
               [wake.wake_id]
             )

    assert new_request_at > old_request_at

    assert {:ok, %{seq: ^new_seq, prompt: "[from session:sender]\n\nnew prompt"}} =
             Ledger.claim_next(db, "k1", "lane")

    assert {:ok, [["canceled", "queued-message-suppressed: sender_requested_replacement"]]} =
             DB.query(db, "SELECT status,error FROM turns WHERE seq=?1", [old_seq])

    assert {:ok, [[2]]} =
             DB.query(db, "SELECT COUNT(*) FROM turns WHERE seq IN (?1,?2)", [old_seq, new_seq])
  end

  test "a delayed older replacement cannot cancel a newer queued replacement", %{db: db} do
    assignment!(db, "asg_delayed_replacement")
    session!(db, "sender")

    :ok =
      DB.execute(
        db,
        """
        UPDATE assignments SET openedByUser=NULL,openedBySession='sender'
        WHERE id='asg_delayed_replacement'
        """
      )

    delayed_old_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "older delayed instruction",
        due_at: System.system_time(:millisecond) + 60_000,
        creator_session_key: "sender",
        replacement_assignment_id: "asg_delayed_replacement"
      })

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE queued_message_replacement_requests SET requestedAt=100 WHERE wakeId=?1",
               [delayed_old_wake.wake_id]
             )

    assert {:ok, [[100]]} =
             DB.query(
               db,
               "SELECT requestedAt FROM queued_message_replacement_requests WHERE wakeId=?1",
               [delayed_old_wake.wake_id]
             )

    newer_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "newer instruction",
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        replacement_assignment_id: "asg_delayed_replacement"
      })

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE queued_message_replacement_requests SET requestedAt=200 WHERE wakeId=?1",
               [newer_wake.wake_id]
             )

    assert {:ok, [[200]]} =
             DB.query(
               db,
               "SELECT requestedAt FROM queued_message_replacement_requests WHERE wakeId=?1",
               [newer_wake.wake_id]
             )

    assert delayed_old_wake.due_at > newer_wake.due_at

    newer_seq = deliver_wake!(db, newer_wake)

    delayed_retry_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "older delayed instruction",
        due_at: System.system_time(:millisecond) + 60_000,
        creator_session_key: "sender"
      })

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               QueuedMessageSuppression.copy_replacement_request_in_txn(
                 txn,
                 delayed_old_wake.wake_id,
                 delayed_retry_wake.wake_id
               )
             end)

    assert {:ok, [[100]]} =
             DB.query(
               db,
               "SELECT requestedAt FROM queued_message_replacement_requests WHERE wakeId=?1",
               [delayed_retry_wake.wake_id]
             )

    # The delayed retry carries its source timestamp even though its wake row is new.
    delayed_old_seq = deliver_wake!(db, delayed_retry_wake)

    assert {:ok, [["queued"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [newer_seq])

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT 1 FROM lifecycle_events WHERE kind='queued_message_suppressed' AND subject=?1",
               [Integer.to_string(newer_seq)]
             )

    assert {:ok, %{seq: ^newer_seq, prompt: "[from session:sender]\n\nnewer instruction"}} =
             Ledger.claim_next(db, "k1", "lane")

    assert {:ok, [["queued"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [delayed_old_seq])
  end

  test "replacement keeps a same-sender generic FYI wake in FIFO", %{db: db} do
    assignment!(db, "asg_fyi")
    session!(db, "sender")

    :ok =
      DB.execute(
        db,
        "UPDATE assignments SET openedByUser=NULL,openedBySession='sender' WHERE id='asg_fyi'"
      )

    report_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "keep this FYI",
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        assignment_id: "asg_fyi",
        class: "fyi",
        sender_scheduled: true
      })

    report_seq = deliver_wake!(db, report_wake)

    replacement_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "replacement instruction",
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        replacement_assignment_id: "asg_fyi",
        class: "fyi"
      })

    replacement_seq = deliver_wake!(db, replacement_wake)

    assert {:ok, [["queued"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [report_seq])

    assert {:ok, [["queued"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [replacement_seq])

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT 1 FROM lifecycle_events WHERE kind='queued_message_suppressed' AND subject=?1",
               [Integer.to_string(report_seq)]
             )

    # deliver_wake!/2 appends directly; the scheduler fires prompt wakes before delivery.
    assert {:ok, [[1, "pending"]]} =
             DB.query(
               db,
               "SELECT COUNT(*),MIN(state) FROM wakes WHERE wakeId=?1",
               [report_wake.wake_id]
             )

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT 1 FROM queued_message_replacement_requests WHERE wakeId=?1",
               [report_wake.wake_id]
             )

    assert {:ok, %{seq: ^report_seq, prompt: "[from session:sender]\n\nkeep this FYI"}} =
             Ledger.claim_next(db, "k1", "lane")

    assert {:ok, [["queued"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [replacement_seq])
  end

  test "later same-sender wake replaces a dispatch prompt without changing dispatch replay",
       %{db: db} do
    session!(db, "sender")
    assert %{name: "sender"} = Roles.create!(db, "sender", "carla", "sender")

    dispatch = %{
      verb: "dispatch",
      origin: "agent:sender",
      principal: {:session, "sender"},
      session_key: "k1",
      params: %{
        subject: "initial assignment prompt",
        brief: "the initial instruction",
        idempotency_key: "dispatch-initial-once",
        work_item_id: nil
      },
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000
    }

    assignment = Assignments.__handle__(db, "dispatch", dispatch)
    assignment_id = assignment.id
    assert assignment.openedBySession == "sender"
    assert assignment.holderKey == "k1"

    assert {:ok, [[source_seq, "queued", "agent:sender", source_prompt]]} =
             DB.query(
               db,
               "SELECT seq,status,origin,prompt FROM turns WHERE sessionKey=?1 AND assignmentId=?2",
               ["k1", assignment_id]
             )

    assert source_prompt =~ assignment_id
    assert source_prompt =~ "the initial instruction"

    assert %{id: replayed_id} = Assignments.__handle__(db, "dispatch", dispatch)
    assert replayed_id == assignment_id

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", ["k1"])

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM assignments WHERE subject=?1",
               ["initial assignment prompt"]
             )

    replacement_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "agent:sender",
        prompt: "the later replacement instruction",
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        replacement_assignment_id: assignment.id,
        class: "fyi"
      })

    replacement_seq = deliver_wake!(db, replacement_wake)

    assert {:ok, [["k1", "agent:sender", "sender"]]} =
             DB.query(
               db,
               "SELECT sessionKey,origin,creatorSessionKey FROM wakes WHERE wakeId=?1",
               [replacement_wake.wake_id]
             )

    assert {:ok, [[^assignment_id]]} =
             DB.query(
               db,
               "SELECT assignmentId FROM queued_message_replacement_requests WHERE wakeId=?1",
               [replacement_wake.wake_id]
             )

    assert {:ok, [["canceled", "queued-message-suppressed: sender_requested_replacement"]]} =
             DB.query(db, "SELECT status,error FROM turns WHERE seq=?1", [source_seq])

    assert {:ok, [["queued", "k1", "agent:sender"]]} =
             DB.query(
               db,
               "SELECT status,sessionKey,origin FROM turns WHERE seq=?1",
               [replacement_seq]
             )

    assert %{id: replayed_after_replacement} = Assignments.__handle__(db, "dispatch", dispatch)
    assert replayed_after_replacement == assignment_id

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM assignments WHERE subject=?1 AND state='open'",
               ["initial assignment prompt"]
             )

    assert {:ok, [[2]]} = DB.query(db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", ["k1"])
  end

  test "pending dispatch correction shares one real carrier with the other sender", %{db: db} do
    %{turn: turn, assignment: assignment, initial: initial, control: control} =
      busy_dispatch_queue!(db)

    correction = replacement_source!(db, assignment.id, "CORRECTION queue nonce")
    assert_superseded_source!(db, initial, correction)
    assert Wakes.get(db, control.wake_id).state == "pending"
    assert NoticeBatcher.recover(db) == []
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns WHERE sessionKey='k1'")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM notice_batch_members")

    assert {:ok, [["running"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [turn.seq])

    # End the owned durable turn; no sleeps or process timing establish readiness.
    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    [carrier] = NoticeBatcher.recover(db)
    assert carrier not in [initial.wake_id, control.wake_id, correction.wake_id]

    for source <- [control, correction] do
      assert [%{delivery_wake_id: ^carrier, batch_state: "delivered", member_state: "included"}] =
               NoticeBatcher.source_refs(db, source.wake_id)
    end

    assert NoticeBatcher.source_refs(db, initial.wake_id) == []

    assert {:ok, [[seq, "queued", prompt]]} =
             DB.query(db, "SELECT seq,status,prompt FROM turns WHERE wakeId=?1", [carrier])

    assert prompt =~ control.prompt
    assert prompt =~ correction.prompt
    refute prompt =~ "INITIAL queue nonce"
    assert {control_pos, _} = :binary.match(prompt, control.wake_id)
    assert {correction_pos, _} = :binary.match(prompt, correction.wake_id)
    assert control_pos < correction_pos
    assert {:ok, [[2]]} = DB.query(db, "SELECT COUNT(*) FROM notice_batch_members")

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT COUNT(*) FROM turns WHERE wakeId IN (?1,?2,?3)", [
               initial.wake_id,
               control.wake_id,
               correction.wake_id
             ])

    assert NoticeBatcher.recover(db) == []
    assert {:ok, [[2]]} = DB.query(db, "SELECT COUNT(*) FROM turns WHERE sessionKey='k1'")
    assert {:ok, %{seq: ^seq, prompt: ^prompt}} = Ledger.claim_next(db, "k1", "lane")
  end

  test "a second conversational correction supersedes the first pending correction", %{db: db} do
    %{turn: turn, assignment: assignment, initial: initial, control: control} =
      busy_dispatch_queue!(db)

    older = replacement_source!(db, assignment.id, "OLDER queue nonce")
    newest = replacement_source!(db, assignment.id, "NEWEST queue nonce")

    # CLI --replace-queued scopes suppression; it cannot forge wake/turn attribution.
    assert older.assignment_id == nil
    assert newest.assignment_id == nil
    assert_superseded_source!(db, initial, older)
    assert_superseded_source!(db, older, newest)
    assert Wakes.get(db, control.wake_id).state == "pending"
    assert Wakes.get(db, newest.wake_id).state == "pending"
    assert NoticeBatcher.source_refs(db, older.wake_id) == []
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns WHERE sessionKey='k1'")
    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    [carrier] = NoticeBatcher.recover(db)
    assert {:ok, [[prompt]]} = DB.query(db, "SELECT prompt FROM turns WHERE wakeId=?1", [carrier])
    assert prompt =~ control.prompt
    assert prompt =~ newest.prompt
    refute prompt =~ "INITIAL queue nonce"
    refute prompt =~ older.prompt

    for source <- [control, newest] do
      assert [%{delivery_wake_id: ^carrier, batch_state: "delivered", member_state: "included"}] =
               NoticeBatcher.source_refs(db, source.wake_id)
    end

    assert {:ok, [[2]]} = DB.query(db, "SELECT COUNT(*) FROM notice_batch_members")
    assert NoticeBatcher.recover(db) == []
    assert {:ok, [[2]]} = DB.query(db, "SELECT COUNT(*) FROM turns WHERE sessionKey='k1'")
  end

  defp busy_dispatch_queue!(db) do
    start_supervised!({ConnRegistry, name: ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
    session!(db, "sender")
    session!(db, "other")
    assert %{name: "sender"} = Roles.create!(db, "sender", "carla", "sender")

    {:appended, message} =
      Projection.append(db, %{
        session_key: "k1",
        role: "user",
        sender: "user:carla",
        content: "running bounded task"
      })

    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: message.id,
        origin: "user:carla",
        prompt: "running bounded task"
      })

    assert {:ok, %{seq: ^seq} = turn} = Ledger.claim_next(db, "k1", "lane")

    assignment =
      Assignments.__handle__(db, "dispatch", %{
        verb: "dispatch",
        origin: "agent:sender",
        principal: {:session, "sender"},
        session_key: "k1",
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 1_000,
        params: %{
          subject: "pending queue correction",
          brief: "INITIAL queue nonce",
          idempotency_key: "pending-dispatch-once",
          work_item_id: nil
        }
      })

    assert is_binary(assignment.id)

    assert {:ok, [[initial_id]]} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE assignmentId=?1 AND consumer='prompt' AND digest=0",
               [assignment.id]
             )

    initial = Wakes.get(db, initial_id)
    assert initial.state == "pending"
    assert initial.prompt =~ "INITIAL queue nonce"

    control =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:other",
        creator_session_key: "other",
        prompt: "CONTROL queue nonce",
        due_at: System.system_time(:millisecond),
        class: "fyi"
      })

    %{turn: turn, assignment: assignment, initial: initial, control: control}
  end

  defp replacement_source!(db, assignment_id, prompt) do
    Wakes.schedule(db, %{
      session_key: "k1",
      origin: "agent:sender",
      creator_session_key: "sender",
      prompt: prompt,
      due_at: System.system_time(:millisecond),
      class: "fyi",
      replacement_assignment_id: assignment_id
    })
  end

  defp assert_superseded_source!(db, source, replacement) do
    assert %{state: "canceled", prompt: prompt} = Wakes.get(db, source.wake_id)
    assert prompt == source.prompt

    assert {:ok, [["superseded", "wake", replacement_id, replacement_id]]} =
             DB.query(
               db,
               "SELECT reasonKind,causalSourceKind,causalSourceId,replacementWakeId FROM wake_cancellations WHERE wakeId=?1",
               [source.wake_id]
             )

    assert replacement_id == replacement.wake_id

    assert {:ok, [[event]]} =
             DB.query(
               db,
               "SELECT detail FROM lifecycle_events WHERE kind='queued_message_suppressed' AND subject=?1",
               [source.wake_id]
             )

    assert %{
             "sourceId" => source_id,
             "replacementWakeId" => ^replacement_id,
             "cause" => "sender_requested_replacement"
           } = JSON.decode!(event)

    assert source_id == source.wake_id
  end

  test "replacement leaves a turn that became running untouched", %{db: db} do
    assignment!(db, "asg_running")
    session!(db, "sender")

    :ok =
      DB.execute(
        db,
        "UPDATE assignments SET openedByUser=NULL,openedBySession='sender' WHERE id='asg_running'"
      )

    {:ok, running_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "running-source",
        origin: "session:sender",
        prompt: "already running",
        assignment_id: "asg_running"
      })

    {:ok, _} =
      DB.query(db, "UPDATE turns SET status='running',startedAt=2 WHERE seq=?1", [running_seq])

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:sender",
        prompt: "replacement while source runs",
        due_at: System.system_time(:millisecond),
        creator_session_key: "sender",
        replacement_assignment_id: "asg_running"
      })

    _replacement_seq = deliver_wake!(db, wake)

    assert {:ok, [["running"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [running_seq])

    assert {:ok, []} =
             DB.query(
               db,
               """
               SELECT 1 FROM lifecycle_events
               WHERE kind='queued_message_suppressed' AND subject=?1
               """,
               [Integer.to_string(running_seq)]
             )
  end

  test "assignment disposition does not retract a queued notice", %{db: db} do
    :ok = DB.execute(db, "INSERT INTO users (userId,createdAt) VALUES ('carla',1)")
    assignment!(db, "asg_closed")
    wake = liveness_wake!(db, "asg_closed", "old effort check")
    seq = deliver_wake!(db, wake)

    Process.sleep(2)

    assert %{assignment: %{state: "closed", outcome: "completed"}} =
             Assignments.__handle__(db, "attest", %{
               principal: {:session, "k1"},
               origin: "session:k1",
               params: %{
                 assignment_id: "asg_closed",
                 kind: "completion",
                 note: "fixture completion"
               }
             })

    assert {:ok, %{seq: ^seq, prompt: prompt}} = Ledger.claim_next(db, "k1", "lane")
    assert prompt =~ "old effort check"
  end

  test "an admitted continuation remains claimable beside ordinary notices", %{
    db: db
  } do
    assignment!(db, "asg_continuation")

    {:ok, running_turn} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "continuation-origin",
        origin: "agent:holder",
        prompt: "originating turn"
      })

    assert {:ok, %{seq: ^running_turn, owner_lease: running_turn_lease}} =
             Ledger.claim_next(db, "k1", "lane")

    assert {:ok, continuation_wake} =
             DB.transaction(db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "k1",
                 origin: "agent:holder",
                 prompt: "continue from the durable observation",
                 due_at: System.system_time(:millisecond),
                 assignment_id: "asg_continuation",
                 after_turn: true,
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "k1",
                 owner_user_id: "carla"
               })
             end)

    assert continuation_wake.wait_mode == "after-turn"

    assert :ok =
             Ledger.finish(db, running_turn, "delivered", nil, owner_lease: running_turn_lease)

    ordinary_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "user:carla",
        prompt: "an ordinary notice beside the continuation",
        due_at: System.system_time(:millisecond)
      })

    stale_seq = deliver_wake!(db, ordinary_wake)

    assert {:ok, %{seq: ^stale_seq, owner_lease: stale_lease}} =
             Ledger.claim_next(db, "k1", "lane")

    assert :ok = Ledger.finish(db, stale_seq, "delivered", nil, owner_lease: stale_lease)

    {:ok, continuation_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "admitted-continuation-turn",
        wake_id: continuation_wake.wake_id,
        origin: "agent:holder",
        prompt: "the admitted continuation itself",
        assignment_id: "asg_continuation"
      })

    assert {:ok, %{seq: ^continuation_seq}} = Ledger.claim_next(db, "k1", "lane")
  end

  test "scoped fyi unique material remains claimable after a later disposition", %{db: db} do
    work_item!(db, "wi_material")
    wake = report_wake!(db, "wi_material", "unique material result")

    {:ok, _} =
      DB.query(db, "UPDATE work_items SET state='closed' WHERE id='wi_material'", [])

    seq = deliver_wake!(db, wake)

    assert {:ok, %{seq: ^seq, prompt: prompt}} = Ledger.claim_next(db, "k1", "lane")
    assert prompt =~ "unique material result"
  end

  test "report and failure messages remain claimable", %{db: db} do
    {:ok, report_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "explicit-report",
        origin: "agent:reporter",
        prompt: "deferred report"
      })

    {:ok, failure_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "explicit-failure",
        origin: "process:tightbeam",
        prompt: "deferred failure"
      })

    assert {:ok, %{seq: ^report_seq, owner_lease: report_seq_lease}} =
             Ledger.claim_next(db, "k1", "lane")

    assert :ok = Ledger.finish(db, report_seq, "delivered", nil, owner_lease: report_seq_lease)
    assert {:ok, %{seq: ^failure_seq}} = Ledger.claim_next(db, "k1", "lane")
  end

  test "human, decision and unscoped notices remain claimable", %{db: db} do
    assignment!(db, "asg_preserve")

    human_wake = liveness_wake!(db, "asg_preserve", "human request")

    {:ok, human_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "human-request",
        wake_id: human_wake.wake_id,
        origin: "user:carla",
        prompt: "keep this request",
        assignment_id: "asg_preserve"
      })

    decision_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "process:tightbeam",
        prompt: "keep this decision notification",
        due_at: System.system_time(:millisecond) + 60_000,
        target_gate: 0,
        assignment_id: "asg_preserve",
        consumer: "effort_probe"
      })

    {:ok, decision_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "decision-notification",
        wake_id: decision_wake.wake_id,
        origin: "process:tightbeam",
        prompt: "keep this decision notification",
        assignment_id: "asg_preserve"
      })

    unscoped_wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "process:tightbeam",
        prompt: "keep this unscoped notice",
        due_at: System.system_time(:millisecond) + 60_000,
        consumer: "effort_probe"
      })

    {:ok, unscoped_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "unscoped-notice",
        wake_id: unscoped_wake.wake_id,
        origin: "process:tightbeam",
        prompt: "keep this unscoped notice"
      })

    for seq <- [human_seq, decision_seq, unscoped_seq] do
      assert {:ok, %{seq: ^seq, owner_lease: lease}} = Ledger.claim_next(db, "k1", "lane")
      assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: lease)
    end
  end

  defp work_item!(db, id) do
    :ok =
      DB.execute(db, """
      INSERT INTO work_items
        (id,title,ownerUserId,state,createdByUser,createdAt)
      VALUES ('#{id}','#{id}','carla','open','carla',1)
      """)
  end

  defp assignment!(db, id) do
    :ok =
      DB.execute(db, """
      INSERT INTO assignments
        (id,subject,holderKey,openedByUser,openedAt,state)
      VALUES ('#{id}','#{id}','k1','carla',1,'open')
      """)

    :ok =
      DB.execute(db, """
      INSERT INTO assignment_effects (assignmentId,effectKind)
      VALUES ('#{id}','coordination')
      """)
  end

  defp session!(db, id) do
    :ok =
      DB.execute(db, """
      INSERT INTO sessions
        (sessionKey,displayName,ownerUserId,origin,archetype,identityName,
         harness,provider,model,thinkingLevel,modelContext,createdAt,updatedAt)
      VALUES ('#{id}','#{id}','carla','user:carla','default','default',
              'claude','anthropic','claude-sonnet-5','medium',NULL,1,1)
      """)
  end

  defp report_wake!(db, work_item_id, prompt) do
    Wakes.schedule(db, %{
      session_key: "k1",
      origin: "agent:reporter",
      prompt: prompt,
      due_at: System.system_time(:millisecond) + 60_000,
      work_item_id: work_item_id,
      class: "fyi",
      sender_scheduled: true
    })
  end

  defp liveness_wake!(db, assignment_id, prompt) do
    Wakes.schedule(db, %{
      session_key: "k1",
      origin: "process:tightbeam",
      prompt: prompt,
      due_at: System.system_time(:millisecond) + 60_000,
      assignment_id: assignment_id,
      consumer: "effort_probe"
    })
  end

  defp deliver_wake!(db, wake) do
    # This suite isolates the pre-claim suppression rules for an already
    # materialized queue row. Seed that legacy source/turn pair below the
    # recipient batching admission path; notice-batch readiness and carrier
    # delivery have their own integration coverage.
    stamped = "[from #{wake.origin}]\n\n#{wake.prompt}"

    {:appended, message} =
      Projection.append(db, %{
        session_key: wake.session_key,
        role: "user",
        content: stamped,
        sender: wake.origin,
        device_id: "test",
        client_message_id: wake.wake_id
      })

    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: wake.session_key,
        message_id: message.id,
        wake_id: wake.wake_id,
        origin: wake.origin,
        prompt: stamped,
        assignment_id: wake.assignment_id,
        job_ref: wake.work_item_id
      })

    seq
  end

  defp prod_wake!(db, prompt, prod_id, sender, recipient, delay_ms) do
    Wakes.schedule(db, %{
      session_key: recipient,
      origin: "process:#{sender}",
      prompt: prompt,
      due_at: System.system_time(:millisecond) + delay_ms,
      sender_scheduled: true,
      prod_id: prod_id,
      prod_sender: %{kind: "process", id: sender}
    })
  end
end
