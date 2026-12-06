defmodule Tightbeam.WakesTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, EventLog, NoticeBatcher, Wakes}
  alias Tightbeam.Firehose.Hub
  alias Tightbeam.DB.Txn

  describe "terminal notification identity and payload (no admission)" do
    test "exact replay and recipient changes preserve identity and immutable payload" do
      event = terminal_notice_event()
      assert {:ok, notice} = Wakes.terminal_notification(event)
      assert notice.wake_id =~ ~r/^w_terminal_[0-9a-f]{64}$/
      assert {:ok, ^notice} = Wakes.terminal_notification(event, notice)

      assert {:ok, ^notice} =
               Wakes.terminal_notification(
                 Map.put(event, :session_key, "new-owner"),
                 Map.merge(notice, %{session_key: "old-owner", state: "fired"})
               )

      assert {:ok, ^notice} =
               Wakes.terminal_notification(event |> Enum.reverse() |> Map.new())

      for {key, value} <- event do
        assert notice.prompt =~ "#{key}=#{JSON.encode!(value)}"
      end

      refute notice.prompt =~ "new-owner"
      refute notice.prompt =~ "old-owner"
    end

    test "revocation source tokens distinguish reopened generations, not recipients" do
      event = %{
        terminal_notice_event()
        | source_kind: "assignment_revocation",
          outcome: "revoked"
      }

      first = %{event | source_token: "rev_first"}
      second = %{event | source_token: "rev_second", terminal_at: event.terminal_at + 1}
      assert {:ok, first_notice} = Wakes.terminal_notification(first)
      assert {:ok, second_notice} = Wakes.terminal_notification(second)
      refute first_notice.wake_id == second_notice.wake_id
      assert {:ok, ^first_notice} = Wakes.terminal_notification(first, first_notice)
      assert {:ok, ^second_notice} = Wakes.terminal_notification(second, second_notice)

      assert {:error, %{code: "invalid_terminal_notification"}} =
               Wakes.terminal_notification(%{event | source_token: event.assignment_id})
    end

    test "same token in different source kinds does not collide" do
      event = terminal_notice_event()
      assert {:ok, completion} = Wakes.terminal_notification(event)

      assert {:ok, revocation} =
               Wakes.terminal_notification(%{
                 event
                 | source_kind: "assignment_revocation",
                   outcome: "revoked"
               })

      refute completion.wake_id == revocation.wake_id
    end

    test "conflicting immutable event fields refuse without changing durable rows", %{db: db} do
      event = terminal_notice_event()
      assert {:ok, notice} = Wakes.terminal_notification(event)
      assert {:ok, before_rows} = DB.query(db, "SELECT * FROM wakes")

      for {key, value} <- [
            assignment_id: "asg_other",
            work_item_id: "wi_other",
            child_session_key: "other-child",
            owner_user_id: "other-user",
            opened_by_kind: "user",
            opened_by_id: "other-opener",
            outcome: "surrendered",
            terminal_at: event.terminal_at + 1
          ] do
        changed = Map.put(event, key, value)
        assert {:ok, same_identity} = Wakes.terminal_notification(changed)
        assert same_identity.wake_id == notice.wake_id

        assert {:error, %{code: "terminal_notification_conflict"}} =
                 Wakes.terminal_notification(changed, notice)
      end

      assert {:error, %{code: "terminal_notification_conflict"}} =
               Wakes.terminal_notification(event, %{notice | wake_id: "w_other"})

      assert {:ok, ^before_rows} = DB.query(db, "SELECT * FROM wakes")
    end

    test "missing or invalid terminal fields refuse; optional work item is explicit" do
      event = terminal_notice_event()

      for key <- Map.keys(event) do
        assert {:error, %{code: "invalid_terminal_notification"}} =
                 Wakes.terminal_notification(Map.delete(event, key))
      end

      for invalid <- [
            nil,
            %{},
            %{event | terminal_at: -1},
            %{event | outcome: "running"},
            %{event | source_token: " "},
            %{event | source_token: <<255>>}
          ] do
        assert {:error, %{code: "invalid_terminal_notification"}} =
                 Wakes.terminal_notification(invalid)
      end

      assert {:ok, notice} = Wakes.terminal_notification(%{event | work_item_id: nil})
      assert notice.prompt =~ "work_item_id=null"
    end
  end

  defp terminal_notice_event do
    %{
      source_kind: "attest",
      source_token: "att_closed",
      assignment_id: "asg_child",
      work_item_id: "wi_work",
      child_session_key: "child-session",
      owner_user_id: "owner",
      opened_by_kind: "session",
      opened_by_id: "parent-session",
      outcome: "completed",
      terminal_at: 1234
    }
  end

  setup do
    name = :"db_#{System.unique_integer([:positive])}"
    scheduler = :"wake_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: name})
    :ok = ensure_all_schemas(name)
    %{db: name, scheduler: scheduler}
  end

  test "schedule persists a pending wake and public cancel follows its recorded sender", %{db: db} do
    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "agent:a",
        creator_session_key: "test-session",
        prompt: "check the build",
        due_at: System.system_time(:millisecond)
      })

    assert wake.wake_id =~ ~r/^w_[0-9a-f-]{36}$/
    assert [^wake] = Wakes.list_pending(db)

    caller_supplied_event = %{
      wake_id: wake.wake_id,
      expected_origin: "agent:a",
      requester: %{kind: "session", id: "test-session"},
      reason_kind: "requester_withdrew",
      causal_source: %{
        kind: "verb_call",
        id: "1",
        accepted_event: %{
          origin: "agent:a",
          session_key: "test-session",
          principal: {:session, "test-session"},
          payload: %{cancel_wake_id: wake.wake_id, canceled: true},
          ts: 1
        }
      },
      outcome: %{kind: "no_replacement"}
    }

    assert {:ok, false} =
             DB.transaction(db, fn txn -> Wakes.cancel_in_txn(txn, caller_supplied_event) end)

    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM events")
    assert Wakes.get(db, wake.wake_id).state == "pending"

    refute public_cancel(
             db,
             wake.wake_id,
             "agent:a",
             %{kind: "session", id: "new-role-holder"}
           )

    assert cancellation_event_count(db, wake.wake_id) == 0

    :ok =
      EventLog.append_event(
        db,
        "denied",
        "wake",
        "agent:seed",
        nil,
        %{seed: true},
        {:process, "tightbeam"}
      )

    assert {:accepted_in_txn, event_id, %{canceled: true}} =
             public_cancel(db, wake.wake_id, "agent:b")

    assert {:ok, [[^event_id, causal_source_id]]} =
             DB.query(
               db,
               """
               SELECT e.id, c.causalSourceId
               FROM events e
               JOIN wake_cancellations c ON c.causalSourceId=CAST(e.id AS TEXT)
               WHERE c.wakeId=?1
               """,
               [wake.wake_id]
             )

    assert causal_source_id == Integer.to_string(event_id)

    assert {:ok, [[carrier_rowid]]} =
             DB.query(db, "SELECT rowid FROM wake_cancellations WHERE wakeId=?1", [wake.wake_id])

    refute carrier_rowid == event_id,
           "the returned identity must be the EventLog id, not the later carrier rowid"

    assert cancellation_event_count(db, wake.wake_id) == 1
    assert Wakes.get(db, wake.wake_id).state == "canceled"
    refute public_cancel(db, wake.wake_id, "agent:b")
    assert cancellation_event_count(db, wake.wake_id) == 1
  end

  test "sender can retract its linked pending notice while the assignment remains live", %{
    db: db
  } do
    parent_relation_fixture(db, false)

    wake =
      Wakes.schedule(db, %{
        session_key: "accountable-parent",
        origin: "agent:parent",
        creator_session_key: "accountable-parent",
        assignment_id: "asg_parent_relation",
        work_item_id: "wi_parent_relation",
        prompt: "retract this authored notice",
        due_at: 1
      })

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND state='pending' AND consumer LIKE 'assignment_inactivity_%'",
               ["asg_parent_relation"]
             )

    command =
      public_cancel_command(
        wake.wake_id,
        "agent:parent",
        %{kind: "session", id: "accountable-parent"}
      )

    assert {:ok, {:ok, %{kind: "no_replacement"}}} =
             DB.transaction(db, fn txn ->
               Wakes.public_cancellation_outcome_in_txn(txn, command)
             end)

    assert {:accepted_in_txn, _event_id, %{canceled: true}} =
             public_cancel(
               db,
               wake.wake_id,
               "agent:parent",
               %{kind: "session", id: "accountable-parent"}
             )

    assert %{state: "canceled"} = Wakes.get(db, wake.wake_id)

    assert {:ok, [["no_linked_work", 0]]} =
             DB.query(
               db,
               "SELECT workImpactKind,actionNeeded FROM wake_cancellations WHERE wakeId=?1",
               [wake.wake_id]
             )
  end

  test "public cancellation event, carrier, and CAS share one rollback boundary", %{db: db} do
    wake =
      Wakes.schedule(db, %{
        session_key: "rollback-session",
        origin: "agent:rollback",
        creator_session_key: "rollback-session",
        prompt: "roll every cancellation row back",
        due_at: 1
      })

    command =
      public_cancel_command(
        wake.wake_id,
        "agent:rollback",
        %{kind: "session", id: "rollback-session"}
      )

    assert {:error, %RuntimeError{message: "force public cancellation rollback"}} =
             DB.transaction(db, fn txn ->
               assert {:accepted_in_txn, event_id, %{canceled: true}} =
                        Wakes.cancel_in_txn(txn, command)

               assert event_id > 0
               assert [[1]] = Txn.q(txn, "SELECT COUNT(*) FROM events")
               assert [[1]] = Txn.q(txn, "SELECT COUNT(*) FROM wake_cancellations")

               assert [["canceled"]] =
                        Txn.q(txn, "SELECT state FROM wakes WHERE wakeId=?1", [wake.wake_id])

               raise "force public cancellation rollback"
             end)

    assert cancellation_event_count(db, wake.wake_id) == 0
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wake_cancellations")
    assert Wakes.get(db, wake.wake_id).state == "pending"
  end

  test "typed cancellation validates the closed process matrix and preserves first provenance", %{
    db: db
  } do
    wake =
      Wakes.schedule(db, %{
        session_key: "internal",
        origin: "process:tightbeam",
        consumer: "missing-consumer",
        due_at: 0
      })

    invalid = %{
      wake_id: wake.wake_id,
      requester: %{kind: "process", id: "tightbeam:supervision"},
      reason_kind: "consumer_unavailable",
      causal_source: %{kind: "scheduler_delivery", id: wake.wake_id},
      outcome: %{kind: "no_replacement"}
    }

    assert {:ok, false} =
             DB.transaction(db, fn txn -> apply(Wakes, :cancel_in_txn, [txn, invalid]) end)

    assert Wakes.get(db, wake.wake_id).state == "pending"

    valid = put_in(invalid, [:requester, :id], "tightbeam:wake-scheduler")

    assert {:ok, true} =
             DB.transaction(db, fn txn -> apply(Wakes, :cancel_in_txn, [txn, valid]) end)

    assert {:ok, [first]} =
             DB.query(
               db,
               "SELECT requesterKind, requesterId, reasonKind, causalSourceKind, causalSourceId, outcomeKind, workImpactKind, actionNeeded FROM wake_cancellations WHERE wakeId=?1",
               [wake.wake_id]
             )

    assert first == [
             "process",
             "tightbeam:wake-scheduler",
             "consumer_unavailable",
             "scheduler_delivery",
             wake.wake_id,
             "no_replacement",
             "no_linked_work",
             0
           ]

    duplicate = put_in(valid, [:reason_kind], "target_unresolvable")

    assert {:ok, false} =
             DB.transaction(db, fn txn -> apply(Wakes, :cancel_in_txn, [txn, duplicate]) end)

    assert {:ok, [^first]} =
             DB.query(
               db,
               "SELECT requesterKind, requesterId, reasonKind, causalSourceKind, causalSourceId, outcomeKind, workImpactKind, actionNeeded FROM wake_cancellations WHERE wakeId=?1",
               [wake.wake_id]
             )
  end

  test "a canceled wake and its one provenance carrier must agree at commit", %{db: db} do
    wake =
      Wakes.schedule(db, %{
        session_key: "internal",
        origin: "process:tightbeam",
        consumer: "missing-consumer",
        due_at: 0
      })

    assert {:error, _} =
             DB.transaction(db, fn txn ->
               Txn.q(
                 txn,
                 "UPDATE wakes SET state='canceled', canceledAt=10 WHERE wakeId=?1",
                 [wake.wake_id]
               )

               :ok
             end)

    assert Wakes.get(db, wake.wake_id).state == "pending"

    command = %{
      wake_id: wake.wake_id,
      requester: %{kind: "process", id: "tightbeam:wake-scheduler"},
      reason_kind: "consumer_unavailable",
      causal_source: %{kind: "scheduler_delivery", id: wake.wake_id},
      outcome: %{kind: "no_replacement"}
    }

    cancellation_clock = 12_345

    assert {:ok, true} =
             DB.transaction(db, fn txn ->
               Wakes.cancel_in_txn(txn, command, fn -> cancellation_clock end)
             end)

    assert %{state: "canceled", canceled_at: canceled_at} = Wakes.get(db, wake.wake_id)

    assert {:ok, [[wake_id, "canceled", carrier_canceled_at]]} =
             DB.query(db, "SELECT wakeId, wakeState, canceledAt FROM wake_cancellations")

    assert wake_id == wake.wake_id
    assert canceled_at == cancellation_clock
    assert carrier_canceled_at == canceled_at
  end

  test "a pending ordinary notice is readdressed in place without controller state", %{db: db} do
    :ok =
      DB.execute(
        db,
        """
        INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1);
        INSERT INTO sessions
          (sessionKey, displayName, ownerUserId, origin, archetype, harness,
           provider, model, host, state, createdAt, updatedAt)
        VALUES
          ('retiring', 'retiring', 'carla', 'user:carla', 'default', 'claude',
           'anthropic', 'fable', 'lab1', 'active', 1, 1),
          ('replacement', 'replacement', 'carla', 'user:carla', 'default',
           'claude', 'anthropic', 'fable', 'lab1', 'active', 1, 1);
        """
      )

    original =
      Wakes.schedule(db, %{
        session_key: "retiring",
        origin: "process:tightbeam",
        prompt: "continue",
        consumer: "prompt",
        due_at: 4_000,
        creator_session_key: "retiring"
      })

    {:ok, _} = DB.query(db, "UPDATE wakes SET createdAt=100 WHERE wakeId=?1", [original.wake_id])
    original = Wakes.get(db, original.wake_id)

    assert {:ok, readdressed} =
             DB.transaction(db, fn txn ->
               {:ok, readdressed} =
                 Wakes.readdress_pending_in_txn(txn, original.wake_id, "replacement")

               readdressed
             end)

    assert readdressed.wake_id == original.wake_id
    assert readdressed.created_at == original.created_at
    assert readdressed.session_key == "replacement"
    assert readdressed.prompt == original.prompt
    assert readdressed.due_at == original.due_at
    assert readdressed.target_gate == 1
    assert readdressed.state == "pending"
    assert is_nil(readdressed.delivered_turn_seq)
    assert {:ok, []} = DB.query(db, "SELECT wakeId FROM wake_cancellations")
  end

  test "O1: retarget carries the sender's class election AND the original ceiling verbatim — never restarts it",
       %{db: db} do
    active_sessions!(db, ["a", "b"])

    original =
      Wakes.schedule(db, %{
        session_key: "a",
        origin: "agent:sender",
        creator_session_key: "agent:sender",
        prompt: "fyi note",
        due_at: 0,
        class: "fyi"
      })

    assert original.class == "fyi"
    assert original.class_election == "sender"
    assert original.delivery_rule == NoticeBatcher.rule()
    refute original.digest
    refute original.summon

    # Backdate the original's filing time deep into its own ceiling window —
    # 3h59m into a 4h `fyi` ceiling — so a restarted ceiling (retarget-moment
    # + ceiling_ms) is provably DIFFERENT from the preserved one, not a
    # coincidental match (Sol xhigh review round 2, finding 1: Invariant 3 —
    # the ceiling anchors on the wake's own creation, never on when it
    # happened to get retargeted; recomputing it here would let this `fyi`
    # land at 7h59m, a straight §7 violation).
    ceiling = Wakes.delivery_policy("fyi").ceiling_ms
    original_created_at = 1000
    original_due_at = original_created_at + ceiling - 60_000

    {:ok, _} =
      DB.query(db, "UPDATE wakes SET createdAt=?2, dueAt=?3 WHERE wakeId=?1", [
        original.wake_id,
        original_created_at,
        original_due_at
      ])

    original = Wakes.get(db, original.wake_id)

    assert {:ok, replacement} =
             DB.transaction(db, fn txn ->
               Wakes.retarget_in_txn(txn, original.wake_id, "b")
             end)

    # THE SENDER'S ELECTION SURVIVES RETARGET (O1, Law 2) — never destroyed,
    # never re-elected.
    assert replacement.class == "fyi"
    assert replacement.class_election == "sender"
    refute replacement.digest
    refute replacement.summon
    assert replacement.session_key == "b"

    # THE CEILING IS PRESERVED, NOT RESTARTED: the replacement's `dueAt` is
    # the ORIGINAL's, byte-identical — never `replacement.created_at +
    # ceiling`, which would extend it. B's own turn-boundary eligibility is
    # handled dynamically, by grouping on the row's new `sessionKey` at the
    # next materialization pass — nothing here needs to move `dueAt` for
    # that to be true.
    assert replacement.delivery_rule == original.delivery_rule
    assert replacement.due_at == original_due_at
    assert replacement.due_at == original.due_at
    refute replacement.due_at == replacement.created_at + ceiling
  end

  test "O1: a retargeted summon keeps summon, and a sender-scheduled moment stays unmoved",
       %{db: db} do
    active_sessions!(db, ["a", "b"])

    original =
      Wakes.schedule(db, %{
        session_key: "a",
        origin: "agent:sender",
        creator_session_key: "agent:sender",
        prompt: "come look at this",
        due_at: System.system_time(:millisecond) + 60_000,
        class: "input-needed",
        sender_scheduled: true,
        summon: true
      })

    assert original.summon
    assert original.delivery_rule == Wakes.digest_rule()

    assert {:ok, replacement} =
             DB.transaction(db, fn txn ->
               Wakes.retarget_in_txn(txn, original.wake_id, "b")
             end)

    assert replacement.summon
    assert replacement.class == "input-needed"
    assert replacement.class_election == "sender"
    assert replacement.session_key == "b"

    # Retarget preserves the selected ordinary batch route and sender-named
    # delivery time; it does not restart the timing window.
    assert replacement.delivery_rule == Wakes.digest_rule()
    assert replacement.due_at == original.due_at
  end

  test "O1: an immediate class's own election is unmoved by retarget", %{db: db} do
    active_sessions!(db, ["a", "b"])
    at = System.system_time(:millisecond)

    original =
      Wakes.schedule(db, %{
        session_key: "a",
        origin: "agent:sender",
        creator_session_key: "agent:sender",
        prompt: "stopped",
        due_at: at,
        class: "blocker"
      })

    assert {:ok, replacement} =
             DB.transaction(db, fn txn ->
               Wakes.retarget_in_txn(txn, original.wake_id, "b")
             end)

    assert replacement.class == "blocker"
    assert replacement.class_election == "sender"
    assert replacement.due_at == at
    assert replacement.delivery_rule == original.delivery_rule
  end

  test "a delivery tick prepares each free recipient's source once and leaves a busy recipient's sources unprepared",
       %{db: db} do
    active_sessions!(db, ["free-a", "free-b", "busy-c"])
    registry = :"registry_#{System.unique_integer([:positive])}"
    lane = :"lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.ConnRegistry, name: registry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})

    {:ok, _seq} =
      Tightbeam.Ledger.enqueue(db, %{
        session_key: "busy-c",
        message_id: "msg-#{System.unique_integer([:positive])}",
        origin: "agent:fixture",
        prompt: "work in progress"
      })

    {:ok, _turn} = Tightbeam.Ledger.claim_next(db, "busy-c", "fixture")
    due_at = System.system_time(:millisecond)

    sources =
      for recipient <- ["free-a", "free-b", "busy-c"], n <- 1..3, into: %{} do
        wake =
          Wakes.schedule(db, %{
            session_key: recipient,
            origin: "system",
            prompt: "notice #{n} for #{recipient}",
            due_at: due_at,
            sender_scheduled: true
          })

        {wake.wake_id, recipient}
      end

    # Count the batcher's own preparation path. Carrier admission keeps its
    # separate, unchanged validation of each included source.
    db_pid = Process.whereis(db)
    traced = {NoticeBatcher, :prepared_source_in_txn, 3}
    1 = :erlang.trace_pattern(traced, true, [:local])
    1 = :erlang.trace(db_pid, true, [:call, {:tracer, self()}])

    carriers =
      try do
        NoticeBatcher.recover(db, due_at + 1_000, conn_registry: registry, lane_manager: lane)
      after
        :erlang.trace(db_pid, false, [:call])
        :erlang.trace_pattern(traced, false, [:local])
      end

    prepared = collect_prepared_sources(db_pid, [])
    counts = Enum.frequencies(prepared)

    assert length(carriers) == 2

    for {wake_id, recipient} <- sources do
      if recipient == "busy-c" do
        assert Map.get(counts, wake_id, 0) == 0
        assert NoticeBatcher.source_refs(db, wake_id) == []
        assert Wakes.get(db, wake_id).state == "pending"
      else
        assert Map.get(counts, wake_id) == 1

        assert [%{member_state: "included", delivery_wake_id: carrier}] =
                 NoticeBatcher.source_refs(db, wake_id)

        assert carrier in carriers
      end
    end
  end

  defp collect_prepared_sources(db_pid, acc) do
    receive do
      {:trace, ^db_pid, :call, {NoticeBatcher, :prepared_source_in_txn, [_txn, wake_id, _at]}} ->
        collect_prepared_sources(db_pid, [wake_id | acc])
    after
      200 -> acc
    end
  end

  test "a busy wake scheduler does not turn a committed wake into an error response", %{db: db} do
    active_sessions!(db, ["k1"])
    scheduler = :"busy_scheduler_#{System.unique_integer([:positive])}"
    test_pid = self()

    # The scheduler never services its mailbox during this request.
    busy =
      spawn_link(fn ->
        Process.register(self(), scheduler)
        send(test_pid, :busy_ready)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :busy_ready
    on_exit(fn -> send(busy, :stop) end)

    handler = Tightbeam.Gateway.handlers(%{db: db, wake_scheduler: scheduler})["wake"]

    task =
      Task.async(fn ->
        handler.(%{
          origin: "user:carla",
          principal: {:user, "carla"},
          session_key: "k1",
          params: %{prompt: "committed before the nudge", after_ms: 0}
        })
      end)

    response = Task.await(task, 2_000)

    assert %{wake_id: wake_id} = response
    assert %{state: "pending", prompt: "committed before the nudge"} = Wakes.get(db, wake_id)
    assert Process.alive?(busy)
  end

  defp active_sessions!(db, keys) do
    values =
      keys
      |> Enum.map(fn key ->
        "('#{key}', '#{key}', 'carla', 'user:carla', 'default', 'claude', 'anthropic', 'fable', 'lab1', 'active', 1, 1)"
      end)
      |> Enum.join(",\n")

    :ok =
      DB.execute(
        db,
        """
        INSERT OR IGNORE INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1);
        INSERT INTO sessions
          (sessionKey, displayName, ownerUserId, origin, archetype, harness,
           provider, model, host, state, createdAt, updatedAt)
        VALUES
          #{values};
        """
      )

    :ok
  end

  test "fire_due claims each due wake once across synchronous passes", %{
    db: db,
    scheduler: scheduler
  } do
    active_sessions!(db, ["k1"])
    test_pid = self()
    registry = :"registry_#{System.unique_integer([:positive])}"
    lane = :"lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.ConnRegistry, name: registry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})

    start_supervised!(
      {Wakes,
       db: db,
       name: scheduler,
       tick_ms: 60_000,
       delivery_opts: [conn_registry: registry, lane_manager: lane],
       deliver: fn wake -> send(test_pid, {:delivered, wake}) end}
    )

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "system",
        prompt: "now",
        due_at: System.system_time(:millisecond),
        sender_scheduled: true
      })

    assert Wakes.get(db, wake.wake_id).state == "pending"
    assert NoticeBatcher.source_refs(db, wake.wake_id) == []
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM turns")

    assert :ok = Wakes.fire_due(scheduler)

    assert [%{delivery_wake_id: carrier_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, wake.wake_id)

    assert {:ok, [["k1", "queued", content]]} =
             DB.query(
               db,
               "SELECT t.sessionKey,t.status,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert content =~ wake.wake_id
    assert content =~ wake.prompt
    assert %{state: "fired", fired_at: fired_at, prompt: "now"} = Wakes.get(db, wake.wake_id)
    assert is_integer(fired_at)
    assert Wakes.get(db, carrier_id).state == "fired"
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns")

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

    # Readiness committed the actual carrier; the legacy callback must not
    # append it again, and another scheduler pass must leave all rows intact.
    refute_receive {:delivered, _}
    assert {:ok, before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")

    assert :ok = Wakes.fire_due(scheduler)
    refute_receive {:delivered, _}
    assert {:ok, ^before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, ^before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")
  end

  test "failed delivery leaves the wake pending; it retries and then fires", %{
    db: db,
    scheduler: scheduler
  } do
    active_sessions!(db, ["k1"])
    test_pid = self()
    fail_first = :counters.new(1, [])
    registry = :"registry_#{System.unique_integer([:positive])}"
    lane = :"lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.ConnRegistry, name: registry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})

    deliver = fn wake ->
      if :counters.get(fail_first, 1) == 0 do
        :counters.add(fail_first, 1, 1)
        raise "delivery blew up"
      end

      send(test_pid, {:delivered, wake})
    end

    start_supervised!(
      {Wakes,
       db: db,
       name: scheduler,
       tick_ms: 60_000,
       delivery_opts: [conn_registry: registry, lane_manager: lane],
       deliver: deliver}
    )

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "system",
        prompt: "flaky",
        due_at: System.system_time(:millisecond),
        sender_scheduled: true
      })

    sibling =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "system",
        prompt: "sibling survives retry",
        due_at: wake.due_at,
        sender_scheduled: true
      })

    assert {:ok, pending_roots} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")

    # Fail at actual Gateway turn insertion, after tentative membership and
    # message creation. The entire recipient admission must roll back.
    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER refuse_retry_carrier BEFORE INSERT ON turns
             WHEN EXISTS (
               SELECT 1 FROM notice_batches b JOIN notice_batch_members m ON m.batchId=b.batchId
               WHERE b.deliveryWakeId=NEW.wakeId AND m.sourceWakeId='#{wake.wake_id}'
             )
             BEGIN SELECT RAISE(ABORT,'forced readiness admission failure'); END
             """)

    log = capture_log(fn -> assert :ok = Wakes.fire_due(scheduler) end)
    assert log =~ "notice session drain refused recipient=k1"
    assert log =~ "forced readiness admission failure"
    refute_receive {:delivered, _}
    assert Wakes.get(db, wake.wake_id).state == "pending"
    assert Wakes.get(db, sibling.wake_id).state == "pending"
    assert {:ok, ^pending_roots} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")
    assert NoticeBatcher.source_refs(db, wake.wake_id) == []
    assert NoticeBatcher.source_refs(db, sibling.wake_id) == []

    for table <- ["turns", "messages", "notice_batches", "notice_batch_members"] do
      assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM #{table}")
    end

    assert :counters.get(fail_first, 1) == 0
    assert :ok = DB.execute(db, "DROP TRIGGER refuse_retry_carrier")

    assert :ok = Wakes.fire_due(scheduler)

    assert [%{delivery_wake_id: carrier_id, batch_id: batch_id, member_state: "included"}] =
             NoticeBatcher.source_refs(db, wake.wake_id)

    assert [%{delivery_wake_id: ^carrier_id, batch_id: ^batch_id, member_state: "included"}] =
             NoticeBatcher.source_refs(db, sibling.wake_id)

    assert {:ok, [["k1", "queued", content]]} =
             DB.query(
               db,
               "SELECT t.sessionKey,t.status,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    for source <- [wake, sibling] do
      assert content =~ source.wake_id
      assert content =~ source.prompt
      assert Wakes.get(db, source.wake_id).state == "fired"
      assert Wakes.get(db, source.wake_id).prompt == source.prompt
    end

    assert %{state: "fired", fired_at: fired_at} = Wakes.get(db, wake.wake_id)
    assert is_integer(fired_at)
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns")
    assert {:ok, [[2]]} = DB.query(db, "SELECT COUNT(*) FROM notice_batch_members")
    assert {:ok, before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")
    assert :ok = Wakes.fire_due(scheduler)
    refute_receive {:delivered, _}
    assert {:ok, ^before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, ^before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")

    # Keep the original throwing callback as an exercised control on a
    # supported legacy carrier; it is not normal source admission.
    probe =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "process:tightbeam",
        prompt: "callback retry control",
        due_at: wake.due_at,
        digest: true,
        class: "fyi",
        delivery_rule: "turn-boundary-digest r1"
      })

    assert :ok = Wakes.fire_due(scheduler)
    assert Wakes.get(db, probe.wake_id).state == "pending"
    assert :counters.get(fail_first, 1) == 1
    refute_receive {:delivered, _}

    assert :ok = Wakes.fire_due(scheduler)
    assert_receive {:delivered, %{wake_id: probe_id, prompt: "callback retry control"}}, 1_600
    :sys.get_state(scheduler)
    assert probe_id == probe.wake_id
    assert Wakes.get(db, probe.wake_id).state == "fired"
    assert :ok = Wakes.fire_due(scheduler)
    refute_receive {:delivered, _}
    assert {:ok, ^before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
  end

  test "unknown internal consumer is consumed as canceled, never claimed as fired", %{
    db: db,
    scheduler: scheduler
  } do
    sender_session_key = "wake-sender"
    active_sessions!(db, [sender_session_key])

    start_supervised!(
      {Wakes,
       db: db,
       name: scheduler,
       tick_ms: 60_000,
       deliver: fn _wake -> :ok end,
       internal_consumers: %{}}
    )

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:#{sender_session_key}",
        creator_session_key: sender_session_key,
        consumer: "missing_consumer",
        due_at: System.system_time(:millisecond)
      })

    log =
      capture_log(fn ->
        assert :ok = Wakes.fire_due(scheduler)
        assert :ok = Wakes.fire_due(scheduler)
      end)

    assert log =~ "undeliverable"
    assert log =~ "missing_consumer"
    assert length(Regex.scan(~r/missing_consumer/, log)) == 1

    # CONSUMED, so the sweep does not spin on a code bug — but never claimed as
    # delivered. `fired` is this substrate's word for delivered, and a wake nobody
    # could deliver must not wear it: this path carries owner decision
    # notifications, so a consumer-name typo would otherwise eat a decision
    # request while the row said it was delivered.
    assert %{state: "canceled", canceled_at: canceled_at, fired_at: nil} =
             Wakes.get(db, wake.wake_id)

    assert is_integer(canceled_at)

    # The durable record carries WHY, since `canceled` alone cannot distinguish a
    # deliberate cancel from an undeliverable wake.
    assert [%{kind: "wake_undeliverable", subject: subject, detail: detail}] =
             Enum.filter(EventLog.lifecycle_events(db), &(&1.kind == "wake_undeliverable"))

    assert subject == wake.wake_id
    assert detail =~ "missing_consumer"

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM messages WHERE sessionKey=?1 AND clientMessageId=?2",
               [sender_session_key, "wake-undeliverable:#{wake.wake_id}"]
             )
  end

  test "undeliverable sender failure is stored before its cancellation transaction commits", %{
    db: db
  } do
    sender_session_key = "wake-sender"
    active_sessions!(db, [sender_session_key])

    hub = start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(hub, self(), %{
        mode: :subscribed,
        db: db,
        user_id: "carla",
        is_admin: false
      })

    :ok =
      Hub.subscribe(hub, self(), "undeliverable-sender", %{
        "classes" => ["message.created"],
        "sessionKey" => sender_session_key
      })

    wake =
      Wakes.schedule(db, %{
        session_key: "missing-recipient",
        origin: "session:#{sender_session_key}",
        creator_session_key: sender_session_key,
        consumer: "missing_consumer",
        due_at: 0
      })

    assert {:ok, {:canceled, {wake_id, sender_notice}}} =
             DB.transaction(db, fn txn ->
               result =
                 Wakes.undeliverable_delivery_in_txn(
                   txn,
                   wake.wake_id,
                   "unknown internal consumer",
                   System.system_time(:millisecond),
                   "consumer_unavailable"
                 )

               assert Txn.q(
                        txn,
                        "SELECT COUNT(*) FROM messages WHERE sessionKey=?1 AND clientMessageId=?2",
                        [sender_session_key, "wake-undeliverable:#{wake.wake_id}"]
                      ) == [[1]]

               result
             end)

    assert wake_id == wake.wake_id
    assert elem(sender_notice, 0) == wake.wake_id
    assert Wakes.get(db, wake.wake_id).state == "canceled"

    _barrier = Hub.sequence(hub, self())

    assert_received {:firehose_notice, notice}
    assert notice["class"] == "message.created"
    assert notice["refs"]["sessionKey"] == sender_session_key

    assert notice["payload"]["content"] ==
             "Wake #{wake.wake_id} could not be delivered and was canceled."

    assert notice["payload"]["messageType"] == "substrate"
    assert notice["refs"]["messageId"] == notice["payload"]["id"]
    assert notice["refs"]["ownerUserId"] == "carla"

    assert notice["payload"] ==
             db
             |> Tightbeam.StateResources.query_message(notice["payload"]["id"])
             |> Tightbeam.StateResources.message()

    refute_received {:firehose_notice, %{"class" => "message.created"}}
  end

  test "an existing undeliverable sender row is not republished to Firehose", %{db: db} do
    sender_session_key = "wake-sender-duplicate"
    active_sessions!(db, [sender_session_key])
    hub = start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(hub, self(), %{
        mode: :subscribed,
        db: db,
        user_id: "carla",
        is_admin: false
      })

    :ok =
      Hub.subscribe(hub, self(), "undeliverable-sender-duplicate", %{
        "classes" => ["message.created"],
        "sessionKey" => sender_session_key
      })

    wake =
      Wakes.schedule(db, %{
        session_key: "missing-recipient",
        origin: "session:#{sender_session_key}",
        creator_session_key: sender_session_key,
        consumer: "missing_consumer",
        due_at: 0
      })

    client_message_id = "wake-undeliverable:#{wake.wake_id}"

    assert {:ok, {:appended, _message}} =
             DB.transaction(db, fn txn ->
               Tightbeam.Projection.append_in_txn(txn, %{
                 session_key: sender_session_key,
                 role: "assistant",
                 content: "Wake #{wake.wake_id} could not be delivered and was canceled.",
                 sender: "process:tightbeam",
                 message_type: "substrate",
                 attention_tier: Tightbeam.Projection.attention_tier(:high),
                 device_id: "process:tightbeam",
                 client_message_id: client_message_id
               })
             end)

    assert {:ok, {:canceled, {wake_id, sender_notice}}} =
             DB.transaction(db, fn txn ->
               Wakes.undeliverable_delivery_in_txn(
                 txn,
                 wake.wake_id,
                 "unknown internal consumer",
                 System.system_time(:millisecond),
                 "consumer_unavailable"
               )
             end)

    assert wake_id == wake.wake_id
    assert elem(sender_notice, 0) == wake.wake_id

    _barrier = Hub.sequence(hub, self())
    refute_received {:firehose_notice, %{"class" => "message.created"}}
  end

  test "a rolled-back undeliverable cancellation publishes no sender message", %{db: db} do
    sender_session_key = "wake-sender-rollback"
    active_sessions!(db, [sender_session_key])
    hub = start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(hub, self(), %{
        mode: :subscribed,
        db: db,
        user_id: "carla",
        is_admin: false
      })

    :ok =
      Hub.subscribe(hub, self(), "undeliverable-sender-rollback", %{
        "classes" => ["message.created"],
        "sessionKey" => sender_session_key
      })

    wake =
      Wakes.schedule(db, %{
        session_key: "missing-recipient",
        origin: "session:#{sender_session_key}",
        creator_session_key: sender_session_key,
        consumer: "missing_consumer",
        due_at: 0
      })

    wake_id = wake.wake_id

    assert {:error, %RuntimeError{message: "forced rollback"}} =
             DB.transaction(db, fn txn ->
               assert {:canceled, {^wake_id, _sender_notice}} =
                        Wakes.undeliverable_delivery_in_txn(
                          txn,
                          wake.wake_id,
                          "unknown internal consumer",
                          System.system_time(:millisecond),
                          "consumer_unavailable"
                        )

               raise "forced rollback"
             end)

    _barrier = Hub.sequence(hub, self())
    refute_received {:firehose_notice, %{"class" => "message.created"}}
    assert Wakes.get(db, wake.wake_id).state == "pending"

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM messages WHERE sessionKey=?1 AND clientMessageId=?2",
               [sender_session_key, "wake-undeliverable:#{wake.wake_id}"]
             )
  end

  test "exiting internal consumer leaves its wake pending and does not crash the scheduler", %{
    db: db,
    scheduler: scheduler
  } do
    test_pid = self()

    scheduler_pid =
      start_supervised!(
        {Wakes,
         db: db,
         name: scheduler,
         tick_ms: 60_000,
         deliver: fn _wake -> :ok end,
         internal_consumers: %{
           "exiting" => fn wake ->
             send(test_pid, {:internal_consumer_attempt, wake.wake_id})
             exit(:timeout)
           end
         }}
      )

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "process:tightbeam",
        consumer: "exiting",
        due_at: System.system_time(:millisecond)
      })

    log = capture_log(fn -> assert :ok = Wakes.fire_due(scheduler) end)

    assert Process.alive?(scheduler_pid)
    assert Wakes.get(db, wake.wake_id).state == "pending"

    # Retrying is correct — a consumer can fail transiently and succeed later.
    # Retrying SILENTLY was not: a consumer raising every tick was
    # indistinguishable from an idle scheduler, so each attempt is now recorded.
    assert log =~ "exit: operation timed out"

    assert [%{subject: subject, detail: detail}] =
             Enum.filter(EventLog.lifecycle_events(db), &(&1.kind == "wake_delivery_failed"))

    assert subject == wake.wake_id
    assert detail =~ "exit: operation timed out"

    # The retry deadline starts the next attempt without another write. Wait
    # for that attempt, then cross a scheduler barrier so its failure is recorded.
    # Sleeping past the deadline does not order us after the timer under load.
    wake_id = wake.wake_id
    assert_received {:internal_consumer_attempt, ^wake_id}
    assert_receive {:internal_consumer_attempt, ^wake_id}, 30_000
    :sys.get_state(scheduler, 30_000)

    assert length(
             Enum.filter(EventLog.lifecycle_events(db), &(&1.kind == "wake_delivery_failed"))
           ) ==
             2
  end

  test "fire_matching replies after the eager step and runs the delivery pass afterwards", %{
    db: db,
    scheduler: scheduler
  } do
    test_pid = self()

    start_supervised!({Wakes,
     db: db,
     name: scheduler,
     tick_ms: 60_000,
     deliver: fn _wake -> :ok end,
     internal_consumers: %{
       "blocking" => fn wake ->
         # Runs in the scheduler process; block only the first pass.
         unless Process.get(:blocked_once) do
           Process.put(:blocked_once, true)
           send(test_pid, {:consuming, wake.wake_id})

           receive do
             :release -> :ok
           after
             10_000 -> :ok
           end
         end

         :ok
       end
     }})

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "process:tightbeam",
        consumer: "blocking",
        due_at: System.system_time(:millisecond)
      })

    {:ok, [[fact_id]]} =
      DB.query(
        db,
        "INSERT INTO condition_facts (ts, kind, scope, origin) VALUES (1, 'unmatched', NULL, 'process:ci') RETURNING id"
      )

    # The due wake's consumer blocks until released. A fact filer must get its
    # reply without waiting for that pass.
    assert :ok = Wakes.fire_matching(scheduler, fact_id)
    assert_receive {:consuming, consumed}, 5_000
    assert consumed == wake.wake_id

    send(Process.whereis(scheduler), :release)
    assert :ok = Wakes.fire_matching(scheduler, [fact_id, fact_id])
    assert :ok = Wakes.fire_due(scheduler)
  end

  test "fire_due called inside the scheduler queues another pass without self-calling", %{
    db: db,
    scheduler: scheduler
  } do
    active_sessions!(db, ["k1", "k2"])
    test_pid = self()
    registry = :"registry_#{System.unique_integer([:positive])}"
    lane = :"lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.ConnRegistry, name: registry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})

    start_supervised!(
      {Wakes,
       db: db,
       name: scheduler,
       tick_ms: 60_000,
       delivery_opts: [conn_registry: registry, lane_manager: lane],
       deliver: fn wake -> send(test_pid, {:nested_fired, wake.wake_id}) end,
       internal_consumers: %{
         "self_fire" => fn wake ->
           nested =
             Wakes.schedule(db, %{
               session_key: "k2",
               origin: "system",
               prompt: "nested",
               due_at: System.system_time(:millisecond),
               sender_scheduled: true
             })

           :ok = Wakes.fire_due(self())
           send(test_pid, {:self_fire_returned, wake.wake_id, nested.wake_id})

           assert {:accepted_in_txn, _event_id, %{canceled: true}} =
                    public_cancel(db, wake.wake_id, wake.origin, %{kind: "session", id: "k1"})
         end
       }}
    )

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "session:k1",
        creator_session_key: "k1",
        consumer: "self_fire",
        due_at: System.system_time(:millisecond)
      })

    assert :ok = Wakes.fire_due(scheduler)
    assert_received {:self_fire_returned, wake_id, nested_wake_id}
    assert wake_id == wake.wake_id

    # The self-cast queues a later pass, so a single mailbox barrier is not
    # its completion signal. Observe delivery without requesting another pass.
    assert [%{delivery_wake_id: carrier_id, member_state: "included", batch_state: "delivered"}] =
             await_delivered_source(db, nested_wake_id)

    assert Process.alive?(GenServer.whereis(scheduler))

    assert {:ok, [["k2", "queued", content]]} =
             DB.query(
               db,
               "SELECT t.sessionKey,t.status,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert content =~ nested_wake_id
    assert content =~ "nested"
    assert Wakes.get(db, wake.wake_id).state == "canceled"
    assert Wakes.get(db, nested_wake_id).state == "fired"
    assert Wakes.get(db, carrier_id).state == "fired"
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns")
    refute_received {:nested_fired, _}

    assert {:ok, before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")
    assert :ok = Wakes.fire_due(scheduler)
    assert {:ok, ^before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, ^before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")
    refute_received {:nested_fired, _}
  end

  test "future wakes are not claimed", %{db: db, scheduler: scheduler} do
    test_pid = self()

    start_supervised!(
      {Wakes,
       db: db,
       name: scheduler,
       tick_ms: 60_000,
       deliver: fn wake -> send(test_pid, {:delivered, wake}) end}
    )

    wake =
      Wakes.schedule(db, %{
        session_key: "k1",
        origin: "system",
        prompt: "later",
        due_at: System.system_time(:millisecond) + 60_000
      })

    assert :ok = Wakes.fire_due(scheduler)
    refute_receive {:delivered, _}
    assert Wakes.get(db, wake.wake_id).state == "pending"
  end

  test "rumination markers count staged or delivered sources by work-item and caller", %{db: db} do
    active_sessions!(db, ["k1", "caller"])
    registry = :"registry_#{System.unique_integer([:positive])}"
    lane = :"lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.ConnRegistry, name: registry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})
    delivery_opts = [conn_registry: registry, lane_manager: lane]

    wake =
      Wakes.schedule(db, %{
        session_key: "caller",
        origin: "agent:caller",
        creator_session_key: "caller",
        prompt: "digest: think first",
        due_at: System.system_time(:millisecond),
        rumination: true,
        work_item_id: "wi_one",
        sender_scheduled: true
      })

    assert wake.rumination
    assert wake.work_item_id == "wi_one"
    assert wake.delivery_rule == NoticeBatcher.rule()
    assert wake.creator_session_key == "caller"
    assert Wakes.get(db, wake.wake_id).state == "pending"
    assert NoticeBatcher.source_refs(db, wake.wake_id) == []
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM turns")
    refute Wakes.rumination_exists?(db, "wi_one", "caller")
    refute Wakes.rumination_exists?(db, "wi_other", "caller")
    refute Wakes.rumination_exists?(db, "wi_one", "other-caller")

    at = System.system_time(:millisecond) + 1_000
    [carrier_id] = NoticeBatcher.recover(db, at, delivery_opts)
    assert carrier_id != wake.wake_id

    assert [%{delivery_wake_id: ^carrier_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, wake.wake_id)

    assert {:ok, [[turn_seq, "caller", "queued", content]]} =
             DB.query(
               db,
               "SELECT t.seq,t.sessionKey,t.status,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert content =~ wake.wake_id
    assert content =~ wake.prompt
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns")

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

    assert Wakes.rumination_exists?(db, "wi_one", "caller")
    refute Wakes.rumination_exists?(db, "wi_other", "caller")
    refute Wakes.rumination_exists?(db, "wi_one", "other-caller")

    carrier = Wakes.get(db, carrier_id)
    assert carrier.state == "fired"
    assert {:ok, before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, before_messages} = DB.query(db, "SELECT * FROM messages ORDER BY id")
    assert {:ok, before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")

    assert {:ok, before_members} =
             DB.query(db, "SELECT * FROM notice_batch_members ORDER BY memberId")

    # Recovery already committed the actual carrier. Replaying that carrier
    # must identify the same turn without appending or changing its source.
    assert {:ok, {:duplicate, %{wake_id: ^carrier_id, turn_seq: ^turn_seq}}} =
             DB.transaction(db, fn txn ->
               Tightbeam.Gateway.deliver_prompt_in_txn(
                 txn,
                 carrier.session_key,
                 carrier.origin,
                 carrier.prompt,
                 wake_id: carrier.wake_id,
                 sender: carrier.origin,
                 target_gate: carrier,
                 fire_wake_in_txn: true
               )
             end)

    assert Wakes.get(db, wake.wake_id).state == "fired"
    assert Wakes.rumination_exists?(db, "wi_one", "caller")
    assert NoticeBatcher.recover(db, at, delivery_opts) == []
    assert {:ok, ^before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, ^before_messages} = DB.query(db, "SELECT * FROM messages ORDER BY id")
    assert {:ok, ^before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")

    assert {:ok, ^before_members} =
             DB.query(db, "SELECT * FROM notice_batch_members ORDER BY memberId")

    refute Wakes.rumination_exists?(db, "wi_other", "caller")
    refute Wakes.rumination_exists?(db, "wi_one", "other-caller")
  end

  defp public_cancel(
         db,
         wake_id,
         expected_origin,
         requester \\ %{kind: "session", id: "test-session"}
       ) do
    case DB.transaction(db, fn txn ->
           Wakes.cancel_in_txn(txn, public_cancel_command(wake_id, expected_origin, requester))
         end) do
      {:ok, result} -> result
      {:error, _} -> false
    end
  end

  defp public_cancel_command(wake_id, expected_origin, requester) do
    principal = requester_principal(requester)
    session_key = if requester.kind == "session", do: requester.id

    %{
      wake_id: wake_id,
      expected_origin: expected_origin,
      requester: requester,
      reason_kind: "requester_withdrew",
      causal_source: %{
        kind: "verb_call",
        accepted_event: %{
          origin: expected_origin,
          session_key: session_key,
          principal: principal
        }
      },
      outcome: %{kind: "no_replacement"}
    }
  end

  defp cancellation_event_count(db, wake_id) do
    {:ok, [[count]]} =
      DB.query(
        db,
        """
        SELECT COUNT(*)
        FROM events
        WHERE kind='verb' AND verb='wake'
          AND json_extract(payload, '$.cancel_wake_id')=?1
          AND json_extract(payload, '$.canceled')=1
        """,
        [wake_id]
      )

    count
  end

  defp requester_principal(%{kind: "user", id: id}), do: {:user, id}
  defp requester_principal(%{kind: "session", id: id}), do: {:session, id}
  defp requester_principal(%{kind: "process", id: id}), do: {:process, id}

  describe "accountable parent terminal relation" do
    setup %{db: db} do
      root =
        Path.join(System.tmp_dir!(), "terminal-relation-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(root) end)
      verbs = Tightbeam.Gateway.handlers(%{db: db}) |> Map.keys()
      Tightbeam.TerminalReactionFixture.load!(root, verbs)
      :ok
    end

    test "user opener owns notice despite a distinct child owner", %{db: db} do
      personal = parent_relation_fixture(db)

      assert {:ok, {:ok, wake}} =
               admit_parent_transition(db)

      assert wake.owner_user_id == "parent-owner"
      assert wake.session_key == personal
      assert wake.creator_session_key == "independent-child"
      assert wake.prompt =~ "owner_user_id=\"parent-owner\""
      assert wake.prompt =~ "opened_by_id=\"parent-owner\""
      assert wake.prompt =~ "source_token=\"att_parent_relation\""

      assert {:ok, [["child-owner", "parent-owner", "independent-child"]]} =
               DB.query(
                 db,
                 "SELECT h.ownerUserId,a.openedByUser,a.closedBySession FROM assignments a JOIN sessions h ON h.sessionKey=a.holderKey WHERE a.id='asg_parent_relation'"
               )

      before = parent_relation_snapshot(db)

      assert {:ok, {:ok, ^wake}} =
               DB.transaction(
                 db,
                 &Wakes.admit_terminal_notification_in_txn(&1, "asg_parent_relation")
               )

      assert parent_relation_snapshot(db) == before
    end

    test "notice address is stored at admission and retirement readdresses it without source lookup",
         %{
           db: db
         } do
      personal = parent_relation_fixture(db)

      :ok =
        DB.execute(
          db,
          "UPDATE assignments SET openedByUser=NULL,openedBySession='accountable-parent' WHERE id='asg_parent_relation'"
        )

      assert {:ok, {:ok, wake}} =
               admit_parent_transition(db)

      assert wake.session_key == "accountable-parent"
      assert wake.owner_user_id == "parent-owner"

      # Once stored, a notice keeps its source-selected address and payload.
      # Changing the assignment cannot make delivery re-resolve its owner.
      :ok =
        DB.execute(
          db,
          "UPDATE assignments SET openedByUser=NULL,openedBySession='independent-child' WHERE id='asg_parent_relation'"
        )

      assert %{session_key: "accountable-parent", prompt: prompt, state: "pending"} =
               Wakes.get(db, wake.wake_id)

      assert prompt == wake.prompt

      assert %{state: "retired"} =
               Tightbeam.Org.retire(db, "accountable-parent", "user:parent-owner", 1_000)

      assert %{wake_id: wake_id, session_key: ^personal, prompt: ^prompt, state: "pending"} =
               Wakes.get(db, wake.wake_id)

      assert wake_id == wake.wake_id

      assert {:ok, [["active"]]} =
               DB.query(db, "SELECT state FROM sessions WHERE sessionKey='independent-child'")

      assert {:ok, []} = DB.query(db, "SELECT seq FROM turns WHERE wakeId=?1", [wake.wake_id])
    end

    for {name, mutation} <- [
          {"missing user opener",
           "UPDATE assignments SET openedByUser='missing-user' WHERE id='asg_parent_relation'"},
          {"missing session opener",
           "UPDATE assignments SET openedByUser=NULL,openedBySession='missing-session' WHERE id='asg_parent_relation'"},
          {"session opener without durable owner",
           "UPDATE assignments SET openedByUser=NULL,openedBySession='accountable-parent' WHERE id='asg_parent_relation'; UPDATE sessions SET ownerUserId='missing-user' WHERE sessionKey='accountable-parent'"},
          {"work owner conflicts with parent",
           "UPDATE work_items SET ownerUserId='child-owner' WHERE id='wi_parent_relation'"},
          {"closing timestamp mismatch",
           "UPDATE attests SET ts=101 WHERE id='att_parent_relation'"},
          {"foreign closing session",
           "UPDATE attests SET bySession='accountable-parent' WHERE id='att_parent_relation'"}
        ] do
      @relation_mutation mutation
      test "#{name} refuses with no terminal or notification mutation", %{db: db} do
        parent_relation_fixture(db)
        :ok = DB.execute(db, @relation_mutation)
        before = parent_relation_snapshot(db)

        assert {:ok, {:error, %{code: "invalid_terminal_notification_relation"}}} =
                 DB.transaction(
                   db,
                   &Wakes.admit_terminal_notification_in_txn(&1, "asg_parent_relation")
                 )

        assert parent_relation_snapshot(db) == before
      end
    end

    test "admin revocation preserves independent holder and actual opener authority", %{db: db} do
      personal = parent_relation_fixture(db, false)

      assert %{state: "closed", outcome: "revoked"} =
               Tightbeam.Assignments.__handle__(db, "revoke-assignment", %{
                 principal: {:user, "admin"},
                 origin: "user:admin",
                 params: %{
                   assignment_id: "asg_parent_relation",
                   reason: "accountable parent regression"
                 }
               })

      assert {:ok, [[token, ts, "admin", nil]]} =
               DB.query(
                 db,
                 "SELECT id,revokedAt,revokedByUser,revokedBySession FROM assignment_revocations WHERE assignmentId='asg_parent_relation'"
               )

      assert {:ok, [["parent-owner", "independent-child", "admin", ^ts]]} =
               DB.query(
                 db,
                 "SELECT openedByUser,holderKey,closedByUser,closedAt FROM assignments WHERE id='asg_parent_relation'"
               )

      assert {:ok, {:ok, wake}} =
               DB.transaction(
                 db,
                 &Wakes.admit_terminal_revocation_in_txn(&1, "asg_parent_relation", token)
               )

      assert wake.owner_user_id == "parent-owner"
      assert wake.session_key == personal
      assert wake.due_at == ts
      assert wake.prompt =~ "source_token=#{JSON.encode!(token)}"
      before = parent_relation_snapshot(db)

      assert {:ok, {:ok, ^wake}} =
               DB.transaction(
                 db,
                 &Wakes.admit_terminal_revocation_in_txn(&1, "asg_parent_relation", token)
               )

      assert parent_relation_snapshot(db) == before
    end
  end

  defp await_delivered_source(db, wake_id, attempts \\ 200) do
    refs = NoticeBatcher.source_refs(db, wake_id)

    if attempts > 0 and not Enum.any?(refs, &(&1.batch_state == "delivered")) do
      Process.sleep(10)
      await_delivered_source(db, wake_id, attempts - 1)
    else
      refs
    end
  end

  defp admit_parent_transition(db) do
    DB.transaction(db, fn txn ->
      # The relation fixture supplies a closed source row. Capture its open
      # before image so this call exercises insertion, not historical replay.
      after_row = Tightbeam.RowReactions.Snapshot.assignment(txn, "asg_parent_relation")

      before =
        Map.merge(after_row, %{
          "state" => "open",
          "outcome" => nil,
          "closedAt" => nil,
          "closingAttestId" => nil,
          "closedBySession" => nil
        })

      Wakes.admit_terminal_notification_in_txn(txn, "asg_parent_relation", before)
    end)
  end

  defp parent_relation_fixture(db, close \\ true) do
    personal = Tightbeam.Org.personal_session_key("parent-owner")

    :ok =
      DB.execute(db, """
      INSERT INTO users (userId,isAdmin,createdAt) VALUES ('parent-owner',0,1),('child-owner',0,1),('admin',1,1);
      INSERT INTO sessions (sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,host,state,createdAt,updatedAt) VALUES
      ('independent-child','child','child-owner','user:child-owner','default','claude','anthropic','fable','lab1','active',1,1),
      ('accountable-parent','parent','parent-owner','user:parent-owner','default','claude','anthropic','fable','lab1','active',1,1),
      ('#{personal}','personal','parent-owner','user:parent-owner','default','claude','anthropic','fable','lab1','active',1,1);
      INSERT INTO work_items (id,title,ownerUserId,state,createdByUser,createdAt) VALUES ('wi_parent_relation','parent work','parent-owner','open','parent-owner',1);
      INSERT INTO assignments (id,subject,holderKey,openedByUser,openedAt,workItemId) VALUES ('asg_parent_relation','independent child','independent-child','parent-owner',1,'wi_parent_relation');
      """)

    if close do
      :ok =
        DB.execute(db, """
        INSERT INTO attests (id,assignmentId,kind,bySession,ts) VALUES ('att_parent_relation','asg_parent_relation','completion','independent-child',100);
        UPDATE assignments SET state='closed',outcome='completed',closedAt=100,closedBySession='independent-child',closingAttestId='att_parent_relation' WHERE id='asg_parent_relation';
        """)
    end

    personal
  end

  defp parent_relation_snapshot(db) do
    Map.new(
      ~w(users sessions assignments attests work_items wakes wake_cancellations lifecycle_events turns assignment_revocations assignment_revocation_generations wake_retry_attempts),
      fn table ->
        assert {:ok, rows} = DB.query(db, "SELECT * FROM #{table} ORDER BY rowid")
        {table, rows}
      end
    )
  end
end
