defmodule Tightbeam.NoticeErrorDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{
    DB,
    EventLog,
    Model,
    NoticeAuthority,
    NoticeBatcher,
    Org,
    Projection,
    RuleRuntime,
    SchedulerMisses,
    Schema,
    Wakes
  }

  alias Tightbeam.DB.Txn

  @private_input "synthetic-secret-should-never-be-logged"

  defmodule RefuseMissConfirmation do
    use GenServer

    def start_link({db, detail}), do: GenServer.start_link(__MODULE__, {db, detail})
    def init(state), do: {:ok, state}

    def handle_call(
          {:db_call, _, {:query, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", _}} =
            request,
          from,
          state
        ) do
      handle_call(elem(request, 2), from, state)
    end

    def handle_call(
          {:query, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", _},
          _from,
          {_db, detail} = state
        ) do
      {:reply, {:error, %DB.Error{message: detail}}, state}
    end

    def handle_call(request, _from, {db, _detail} = state) do
      {:reply, GenServer.call(db, request, 30_000), state}
    end
  end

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

  for {kind, message} <- [
        {:returned, "ErlangError: message may contain input"},
        {:exited, "exit: message may contain input"}
      ] do
    test "an internal consumer failure (#{kind}) leaves only the safe cause in both sinks", %{
      db: db
    } do
      deliver = fn _wake ->
        case unquote(kind) do
          :returned -> {:error, {@private_input, :failed}}
          :exited -> exit({@private_input, :failed})
        end
      end

      scheduler = start_scheduler(db, internal_consumers: %{"failing" => deliver})
      wake = schedule_due(db, "internal-failure", %{consumer: "failing"})

      {:ok, log} = with_log(fn -> Wakes.fire_due(scheduler, 30_000) end)
      assert log =~ unquote(message)
      refute log =~ @private_input
      assert %{state: "pending"} = Wakes.get(db, wake.wake_id)

      assert [%{subject: "internal-failure", detail: unquote(message)}] =
               delivery_failures(db, "wake_delivery_failed")
    end
  end

  test "a failed internal delivery and failed lifecycle write retain both causes", %{db: db} do
    :ok =
      DB.execute(db, """
      CREATE TRIGGER refuse_delivery_failure BEFORE INSERT ON lifecycle_events
      WHEN NEW.kind='wake_delivery_failed'
      BEGIN
        SELECT RAISE(ABORT, 'no such function: #{@private_input}');
      END;
      """)

    scheduler =
      start_scheduler(db,
        internal_consumers: %{"failing" => fn _ -> raise MatchError, term: @private_input end}
      )

    wake = schedule_due(db, "internal-record-failure", %{consumer: "failing"})

    {:ok, log} = with_log(fn -> Wakes.fire_due(scheduler, 30_000) end)
    assert log =~ "failed for #{wake.wake_id}: MatchError: no match of right hand side value"
    assert log =~ "recording wake delivery failure failed: Tightbeam.DB.Error: no such function"
    refute log =~ @private_input
    assert %{state: "pending"} = Wakes.get(db, wake.wake_id)
    assert :sys.get_state(scheduler, 30_000).retries[wake.wake_id]
    assert delivery_failures(db, "wake_delivery_failed") == []
  end

  test "a prompt callback error retains the retry and a safe cause", %{db: db} do
    test_pid = self()

    scheduler =
      start_scheduler(db,
        deliver: fn wake ->
          send(test_pid, {:prompt_attempt, wake.wake_id})
          raise MatchError, term: @private_input
        end
      )

    wake = schedule_due(db, "prompt-failure", %{digest: true})
    {:ok, log} = with_log(fn -> Wakes.fire_due(scheduler, 30_000) end)

    assert_received {:prompt_attempt, "prompt-failure"}
    assert log =~ "wake delivery retry: MatchError: no match of right hand side value"
    refute log =~ @private_input
    assert %{state: "pending"} = Wakes.get(db, wake.wake_id)
    assert :sys.get_state(scheduler, 30_000).retries[wake.wake_id]
  end

  test "rule denial keeps a safe cause in its scheduler warning and lifecycle event", %{db: db} do
    refuse_rule_notice()
    rule = %{name: "test-rule"}

    {:ok, log} = with_log(fn -> Wakes.deliver_rule_notice(db, rule, %{}, []) end)
    assert log =~ "rule notice delivery failed: Tightbeam.DB.Error: no such column"
    refute log =~ @private_input

    assert [%{subject: "test-rule", detail: "Tightbeam.DB.Error: no such column"}] =
             delivery_failures(db, "rule_notice_failed")
  end

  test "failure recording a rule refusal retains both safe causes", %{db: db} do
    refuse_rule_notice()

    :ok =
      DB.execute(db, """
      CREATE TRIGGER reject_rule_failure BEFORE INSERT ON lifecycle_events
      WHEN NEW.kind='rule_notice_failed'
      BEGIN
        SELECT RAISE(ABORT, 'no such function: #{@private_input}');
      END;
      """)

    {:ok, log} =
      with_log(fn -> Wakes.deliver_rule_notice(db, %{name: "test-rule"}, %{}, []) end)

    assert log =~ "rule notice delivery failed: Tightbeam.DB.Error: no such column"
    assert log =~ "rule notice execution failed: Tightbeam.DB.Error: no such function"
    refute log =~ @private_input
    assert delivery_failures(db, "rule_notice_failed") == []
  end

  test "legacy digest failure keeps its original durable detail", %{db: db} do
    wake = schedule_due(db, "legacy-source", %{class: "status-query"})

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE wakes SET deliveryRule='turn-boundary-digest r1' WHERE wakeId=?1",
               [
                 wake.wake_id
               ]
             )

    :ok =
      DB.execute(db, """
      CREATE TRIGGER reject_digest BEFORE INSERT ON wakes WHEN NEW.digest=1
      BEGIN
        SELECT RAISE(ABORT, '#{@private_input}');
      END;
      """)

    {[], log} = with_log(fn -> Wakes.materialize_digests(db, 1) end)
    assert log =~ "wake digest materialization failed: Tightbeam.DB.Error:"
    refute log =~ @private_input

    assert [%{subject: "recipient/status-query", detail: detail}] =
             delivery_failures(db, "wake_digest_materialization_failed")

    assert detail =~ @private_input
    assert %{state: "pending"} = Wakes.get(db, wake.wake_id)
  end

  test "backfill reports an unavailable table and leaves its scheduler running", %{db: db} do
    scheduler = start_scheduler(db)
    :ok = DB.execute(db, "DROP TABLE wake_delivery_backfill")

    log =
      capture_log(fn ->
        send(scheduler, :backfill_wake_delivery)
        :sys.get_state(scheduler, 30_000)
      end)

    assert log =~ "wake delivery backfill retry:"
    assert log =~ "no such table"
    assert Process.alive?(scheduler)
  end

  test "a failed miss confirmation retains its cause without counting the miss", %{db: db} do
    :ok =
      DB.execute(db, """
      INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',1,1);
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES('recipient','Recipient','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1);
      """)

    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})
    lane = __MODULE__.Lane
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})
    proxy = start_supervised!({RefuseMissConfirmation, {db, "no such column: #{@private_input}"}})

    scheduler =
      start_scheduler(proxy, delivery_opts: [conn_registry: registry, lane_manager: lane])

    wake = schedule_due(db, "miss-confirmation", %{})
    before = SchedulerMisses.count()

    log =
      capture_log(fn ->
        send(scheduler, :detect_misses)
        :sys.get_state(scheduler, 30_000)
      end)

    assert log =~ "wake scheduler miss confirmation failed: Tightbeam.DB.Error: no such column"
    refute log =~ @private_input
    assert %{state: "fired", delivered_turn_seq: seq} = Wakes.get(db, wake.wake_id)
    assert is_integer(seq)
    assert SchedulerMisses.count() == before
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

  defp start_scheduler(db, options \\ []) do
    pid =
      start_supervised!(
        {Wakes,
         Keyword.merge([db: db, name: __MODULE__.Scheduler, deliver: fn _ -> :ok end], options)}
      )

    :sys.get_state(pid, 30_000)
    pid
  end

  defp schedule_due(db, wake_id, extra) do
    wake =
      Wakes.schedule(
        db,
        Map.merge(
          %{
            wake_id: wake_id,
            session_key: "recipient",
            origin: "process:test",
            prompt: "Notice",
            due_at: System.system_time(:millisecond) + 600_000
          },
          extra
        )
      )

    # Supply a due row without an event so the test can drive the scheduler.
    assert {:ok, _} = DB.query(db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [wake_id])
    wake
  end

  defp refuse_rule_notice do
    previous = :persistent_term.get(RuleRuntime, nil)

    on_exit(fn ->
      if previous,
        do: RuleRuntime.install(previous),
        else: :persistent_term.erase(RuleRuntime)
    end)

    RuleRuntime.install(%{
      row_commit_effects: fn _, _ -> [] end,
      resolve_notice: fn _, _, _ ->
        raise DB.Error, message: "no such column: #{@private_input}"
      end,
      evaluate_predicate: fn _, _ -> {:ok, %{}} end,
      select_policy: fn _, _, _ -> :none end
    })
  end

  defp delivery_failures(db, kind) do
    Enum.filter(EventLog.lifecycle_events(db), &(&1.kind == kind))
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
