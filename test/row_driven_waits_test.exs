defmodule Tightbeam.RowDrivenWaitsTest.LaneStub do
  use GenServer

  def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
  @impl true
  def init(:ok), do: {:ok, :ok}
  @impl true
  def handle_call({:ensure_lane, _session_key}, _from, state), do: {:reply, :ok, state}
end

defmodule Tightbeam.RowDrivenWaitsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    Artifacts,
    Assignments,
    ConditionFacts,
    ConnRegistry,
    DB,
    Escalation,
    Gateway,
    Ledger,
    Model,
    Org,
    Roles,
    Rules,
    Wakes,
    WorkItems
  }

  setup tags do
    db = :"row_wait_db_#{System.unique_integer([:positive])}"
    scheduler = :"row_wait_scheduler_#{System.unique_integer([:positive])}"
    registry = :"row_wait_registry_#{System.unique_integer([:positive])}"
    lane = :"row_wait_lane_#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "row-wait-rules-#{System.unique_integer([:positive])}")

    db_opts =
      if tags[:persistent] do
        prepared =
          Tightbeam.GuardRuntimeFixture.prepare!(
            Path.join(base, "database"),
            "schema_shape_runtime.exs"
          )

        [
          path: Path.join(prepared.base, "state.db"),
          name: db,
          guard_inputs: [],
          payload_root: prepared.payload
        ]
      else
        [path: ":memory:", name: db]
      end

    start_supervised!({DB, db_opts})
    :ok = ensure_all_schemas(db)
    start_supervised!({ConnRegistry, name: registry})
    start_supervised!({Tightbeam.RowDrivenWaitsTest.LaneStub, lane})

    start_supervised!(
      {Wakes,
       name: scheduler,
       db: db,
       tick_ms: 60_000,
       deliver: delivery_fun(db, registry, lane),
       delivery_opts: [conn_registry: registry, lane_manager: lane]}
    )

    :ok =
      DB.execute(
        db,
        "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('owner-a',0,1),('owner-b',0,1)"
      )

    for {key, owner} <- [
          {"holder", "owner-a"},
          {"resolver", "owner-a"},
          {"verifier", "owner-a"},
          {"intruder", "owner-b"}
        ] do
      session(db, key, owner)
    end

    work_item(db, "wi-verification")
    assignment(db, "A", "holder")
    assignment(db, "R", "resolver")
    assignment(db, "V", "verifier", "wi-verification")

    assert %{name: "holder-role"} = Roles.create!(db, "holder-role", "owner-a", "holder")

    File.mkdir_p!(Path.join(base, "identity/rules"))

    File.write!(Path.join(base, "identity/rules/verification.toml"), """
    [[policy]]
    archetypes = ["*"]
    name = "accountable-dependency-verifier"
    purpose = "wait-verification-admission"
    when = [
      { fact = "verifier.open", op = "eq", value = true },
      { fact = "verifier.holder_is_other", op = "eq", value = true },
    ]
    verification = { trigger = "registration", terminal = "bound-verdict-or-obligation-terminal", fallback = "wake-due-at" }
    """)

    Rules.load!(base, ~w(wake attest))

    on_exit(fn ->
      File.rm_rf!(base)
      Rules.load!(System.tmp_dir!() <> "/missing-row-wait-rules", [])
    end)

    %{db: db, db_opts: db_opts, scheduler: scheduler, registry: registry, lane: lane, base: base}
  end

  for terminal <- [:answer, :return] do
    @terminal terminal
    test "ordinary holder wait recognizes agent #{@terminal} at the source write", ctx do
      request =
        Escalation.ask(ctx.db, %{
          verb: "ask",
          origin: "agent:resolver",
          principal: {:session, "resolver"},
          session_key: "holder",
          params: %{question: "Proceed?"}
        })

      wait = register_wait(ctx.db, due_after(), decision_predicate(request.id, "answered"))

      call = %{
        verb: to_string(@terminal),
        principal: {:session, "holder"},
        origin: "agent:holder",
        params: %{request: request.id, answer: "Proceed", reason: "Need context"}
      }

      result =
        if @terminal == :answer,
          do: Escalation.answer(ctx.db, call),
          else: Escalation.return_request(ctx.db, call)

      assert result.status == if(@terminal == :answer, do: "answered", else: "returned")
      recognized = Wakes.get(ctx.db, wait.wake_id)

      assert recognized.recognition_path ==
               if(@terminal == :answer, do: "success", else: "reconsideration")

      assert recognized.recognition_disposition == result.status
      assert recognized.recognition_transition["domain"] == "decision_request"
      assert recognized.recognition_transition["row_id"] == request.id
    end
  end

  test "a corrupt due dependency leaves its evidence untouched while another wait delivers",
       ctx do
    bad = register_wait(ctx.db, due_after(), predicate("R"))
    good = register_wait(ctx.db, due_after(), predicate("R"))

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE wakes SET dueAt=1,predicate='{}' WHERE wakeId=?1", [
               bad.wake_id
             ])

    assert {:ok, _} = DB.query(ctx.db, "UPDATE wakes SET dueAt=2 WHERE wakeId=?1", [good.wake_id])

    for _attempt <- 1..2 do
      log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Wakes.fire_due(ctx.scheduler) end)
      assert log =~ "dependency recognition deferred for #{bad.wake_id}:"
      refute log =~ good.wake_id
    end

    assert turn_count(ctx.db, good.wake_id) == 1

    assert {:ok, [["pending", "{}", nil]]} =
             DB.query(ctx.db, "SELECT state,predicate,recognitionAt FROM wakes WHERE wakeId=?1", [
               bad.wake_id
             ])
  end

  test "a malformed recognized wait does not stop another recognized wait delivering", ctx do
    bad = register_wait(ctx.db, due_after(), predicate("R"))
    good = register_wait(ctx.db, due_after(), predicate("R"))
    assert %{outcome: "revoked"} = revoke(ctx.db, "R")

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE wakes SET recognitionEvidence='{' WHERE wakeId=?1", [
               bad.wake_id
             ])

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Wakes.fire_due(ctx.scheduler) end)
    assert log =~ bad.wake_id
    assert log =~ "wait delivery deferred"
    assert turn_count(ctx.db, good.wake_id) == 1

    assert {:ok, [["pending", "{", nil]]} =
             DB.query(
               ctx.db,
               "SELECT state,recognitionEvidence,firedAt FROM wakes WHERE wakeId=?1",
               [bad.wake_id]
             )
  end

  test "unrelated transition candidates are scoped before decoding optional evidence", ctx do
    assignment(ctx.db, "R2", "resolver")
    bad = register_wait(ctx.db, due_after(), predicate("R2"))
    good = register_wait(ctx.db, due_after(), predicate("R"))

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE wakes SET recognitionEvidence='{' WHERE wakeId=?1", [
               bad.wake_id
             ])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{outcome: "revoked"} = revoke(ctx.db, "R")
      end)

    refute log =~ bad.wake_id
    assert Wakes.get(ctx.db, good.wake_id).recognition_path == "reconsideration"
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, good.wake_id) == 1

    assert {:ok, [["pending", nil, "{"]]} =
             DB.query(
               ctx.db,
               "SELECT state,recognitionAt,recognitionEvidence FROM wakes WHERE wakeId=?1",
               [bad.wake_id]
             )
  end

  for invalid <- ["{", "{}"] do
    test "invalid dependency #{inspect(invalid)} does not roll back another wait's transition recognition",
         ctx do
      bad = register_wait(ctx.db, due_after(), predicate("R"))
      good = register_wait(ctx.db, due_after(), predicate("R"))

      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE wakes SET predicate=?2 WHERE wakeId=?1", [
                 bad.wake_id,
                 unquote(invalid)
               ])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{outcome: "revoked"} = revoke(ctx.db, "R")
        end)

      assert log =~ bad.wake_id
      assert log =~ "recognition deferred"
      assert Wakes.get(ctx.db, good.wake_id).recognition_path == "reconsideration"
      assert :ok = Wakes.fire_due(ctx.scheduler)
      assert turn_count(ctx.db, good.wake_id) == 1

      assert {:ok, [["pending", nil]]} =
               DB.query(ctx.db, "SELECT state,recognitionAt FROM wakes WHERE wakeId=?1", [
                 bad.wake_id
               ])
    end
  end

  test "dependency registration needs only a resolver and ignores legacy verifier declarations",
       ctx do
    suspend_scheduler(ctx)
    minimal = Map.drop(predicate("R"), ["necessity", "verificationRef"])
    first = register_wait(ctx.db, due_after(), minimal)
    assert first.verification_notice_wake_id == nil
    assert first.verification_assignment_id == nil
    assert first.selected_policy_name == nil
    assert first.necessity == nil
    assert %{outcome: "revoked"} = revoke(ctx.db, "V")

    legacy =
      Map.merge(minimal, %{
        "necessity" => 0,
        "verificationRef" => %{"kind" => "assignment", "id" => "V"}
      })

    second = register_wait(ctx.db, due_after(), legacy)
    assert second.verification_notice_wake_id == nil

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE sessionKey='verifier'")

    assert %{outcome: "revoked"} = revoke(ctx.db, "R")
    assert Wakes.get(ctx.db, first.wake_id).recognition_reason == "resolver-terminal"
    assert Wakes.get(ctx.db, second.wake_id).recognition_reason == "resolver-terminal"
  end

  test "Firehose internal consume commits once and rollback preserves pending", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "owner-a", is_admin: false})

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: "holder",
        origin: "process:tightbeam",
        consumer: "fixture-internal",
        due_at: System.system_time(:millisecond) + 60_000
      })

    assert {:error, %RuntimeError{}} =
             DB.transaction(ctx.db, fn txn ->
               :ok = Wakes.consume_internal_in_txn(txn, wake.wake_id)
               raise "rollback internal"
             end)

    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"
    refute_receive {:firehose_notice, _}

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn -> Wakes.consume_internal_in_txn(txn, wake.wake_id) end)

    assert_receive {:firehose_notice, %{"class" => "wake.fired", "payload" => payload}}
    assert payload["wakeId"] == wake.wake_id
    assert payload["state"] == "fired"
    Hub.delivered(hub, self())

    assert {:error, %ArgumentError{}} =
             DB.transaction(ctx.db, fn txn -> Wakes.consume_internal_in_txn(txn, wake.wake_id) end)

    refute_receive {:firehose_notice, _}
  end

  test "stored provisional wait recognizes a terminal resolver and gates one delivery",
       ctx do
    Rules.load!(ctx.base, ~w(wake attest))
    scheduler_pid = suspend_scheduler(ctx)
    turn = running_turn(ctx.db, "holder")
    wake = register_legacy_wait(ctx.db, due_after(), predicate("R"))

    assert wake.wait_mode == "dependency"
    assert wake.assignment_id == "A"
    assert wake.obligation_ref == "A"
    assert wake.owner_user_id == "owner-a"
    assert wake.originating_turn_seq == turn.seq
    assert wake.recognition_path == nil
    assert wake.selected_policy_name == "accountable-dependency-verifier"
    assert wake.verification_state == "provisional"
    assert wake.verification_assignment_id == "V"
    assert wake.verification_holder_key == "verifier"
    assert is_binary(wake.verification_notice_wake_id)

    assert {:ok, [[2]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE consumer='prompt'")

    # Registering the resolver wait does not create the removed holder timer.
    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')"
             )

    assert %{outcome: "revoked"} = revoke(ctx.db, "R")

    recognized = Wakes.get(ctx.db, wake.wake_id)
    assert recognized.recognition_path == "reconsideration"
    assert recognized.recognition_reason == "resolver-terminal"
    assert recognized.recognition_disposition == "revoked"
    assert recognized.recognition_transition["domain"] == "assignment"
    assert recognized.recognition_transition["row_id"] == "R"

    assert recognized.recognition_transition["fields"] == %{
             "outcome" => %{"new" => "revoked", "old" => nil},
             "state" => %{"new" => "closed", "old" => "open"}
           }

    challenged =
      attest(ctx.db, "V", "verifier", "verdict", "wait-challenged", wake.wake_id)

    assert challenged.attest.waitId == wake.wake_id
    assert Wakes.get(ctx.db, wake.wake_id).recognition_reason == "resolver-terminal"

    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: "owner-a",
        is_admin: false
      })

    :ok = Hub.subscribe(hub, self(), "wait-fired", %{"classes" => ["wake.fired"]})
    exact_wake_id = wake.wake_id
    :ok = :sys.resume(scheduler_pid)

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, wake.wake_id) == 0

    verifier_wake_id = wake.verification_notice_wake_id

    receive_wake_fired(hub, verifier_wake_id, "fired")

    refute_receive {:firehose_notice,
                    %{"class" => "wake.fired", "payload" => %{"wakeId" => ^exact_wake_id}}}

    assert :ok =
             Ledger.finish(ctx.db, turn.seq, "failed", "fixture failure",
               owner_lease: turn.owner_lease
             )

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, wake.wake_id) == 1

    receive_wake_fired(hub, exact_wake_id, "fired")

    refute_receive {:firehose_notice,
                    %{"class" => "wake.fired", "payload" => %{"wakeId" => ^exact_wake_id}}}

    assert [prompt] = delivery_prompts_for_source(ctx.db, wake.wake_id)

    assert prompt =~ "[woke: wait #{wake.wake_id}; assignment A; path reconsideration;"
    assert prompt =~ "assignment:R"
    assert prompt =~ "outcome"
    assert prompt =~ "revoked"
    assert prompt =~ "disposition revoked"
    assert prompt =~ "predicate {"
    assert prompt =~ "Continue from durable state without rewriting this prompt."
  end

  test "registration evaluates success and terminal resolver paths before returning", ctx do
    scheduler_pid = suspend_scheduler(ctx)
    assert %{outcome: "revoked"} = revoke(ctx.db, "R")

    terminal = register_wait(ctx.db, due_after(), predicate("R"))
    assert terminal.recognition_path == "reconsideration"
    assert terminal.recognition_reason == "resolver-terminal"
    assert terminal.recognition_transition.label == "registration-snapshot"
    assert terminal.originating_turn_seq == nil

    assignment(ctx.db, "R2", "resolver")
    assert %{assignment: %{outcome: "completed"}} = attest(ctx.db, "R2", "resolver", "completion")
    turn = running_turn(ctx.db, "holder")

    success = register_wait(ctx.db, due_after(), predicate("R2", "closed"))
    assert success.recognition_path == "success"
    assert success.recognition_disposition == "completed"
    assert success.verification_notice_wake_id == nil
    :ok = :sys.resume(scheduler_pid)

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, terminal.wake_id) == 0
    assert turn_count(ctx.db, success.wake_id) == 0

    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, terminal.wake_id) == 1
    assert turn_count(ctx.db, success.wake_id) == 1
  end

  describe "follow-ups stopped after commit and replayed by a later build" do
    import ExUnit.CaptureLog
    alias Tightbeam.FollowUpReplay

    # A withdrawal carries its transition in the commit's result. The waits on
    # each request show which row replayed and with what transition.
    test "a withdrawal recognizes its wait exactly once; the closure row is refused", ctx do
      ask = fn ->
        Escalation.ask(ctx.db, %{
          verb: "ask",
          origin: "agent:resolver",
          principal: {:session, "resolver"},
          session_key: "holder",
          params: %{question: "Proceed?"}
        })
      end

      withdraw = fn server, request ->
        Escalation.withdraw(server, %{
          origin: "agent:resolver",
          principal: {:session, "resolver"},
          params: %{request_id: request.id, reason: "no longer needed"}
        })
      end

      data_request = ask.()
      closure_request = ask.()

      data_wait =
        register_wait(ctx.db, due_after(), decision_predicate(data_request.id, "withdrawn"))

      closure_wait =
        register_wait(ctx.db, due_after(), decision_predicate(closure_request.id, "withdrawn"))

      FollowUpReplay.data_rows!(true)
      data_proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :data_withdraw)
      {%{status: "withdrawn"}, _} = with_log(fn -> withdraw.(data_proxy, data_request) end)

      FollowUpReplay.data_rows!(false)

      closure_proxy =
        start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :closure_withdraw)

      {%{status: "withdrawn"}, _} = with_log(fn -> withdraw.(closure_proxy, closure_request) end)

      # Both are owed, and neither wait has seen its withdrawal.
      assert [[2, data_payload, 0, 0], [1, closure_payload, 0, 0]] =
               owed = FollowUpReplay.pending(ctx.db)

      assert Wakes.get(ctx.db, data_wait.wake_id).recognition_path == nil
      assert Wakes.get(ctx.db, closure_wait.wake_id).recognition_path == nil

      # The data row holds the transitions the closure runs, in its order: the
      # one from the result, then the commit's own. Only the request differs.
      assert {Escalation, _md5, _callback, {_result, transition}, recorded, false} =
               :erlang.binary_to_term(closure_payload)

      closure_transitions = List.wrap(transition) ++ recorded

      data_transitions =
        Tightbeam.Recognition.TransitionCodec.decode!(
          JSON.decode!(data_payload)["facts"]["transitions"]
        )

      shape = fn transitions -> Enum.map(transitions, &{&1.verb, &1.domain}) end
      assert closure_transitions != []
      assert shape.(data_transitions) == shape.(closure_transitions)

      later_builds!(Escalation, "lib/tightbeam/escalation.ex")

      # Untouched through the rebuild: both rows still owed, both waits waiting.
      assert FollowUpReplay.pending(ctx.db) == owed
      assert Wakes.get(ctx.db, data_wait.wake_id).recognition_path == nil
      assert Wakes.get(ctx.db, closure_wait.wake_id).recognition_path == nil
      replay_passes(ctx.db)

      recognized = Wakes.get(ctx.db, data_wait.wake_id)
      assert recognized.recognition_disposition == "withdrawn"

      assert %{
               "verb" => "withdraw",
               "domain" => "decision_request",
               "row_id" => data_id,
               "principal" => "agent:resolver",
               "bindings" => %{"decision_request_id" => data_id},
               "field" => %{"name" => "status", "old" => "open", "new" => "withdrawn"}
             } = recognized.recognition_transition

      assert data_id == data_request.id
      assert_closure_refused(ctx.db, closure_payload)
      assert Wakes.get(ctx.db, closure_wait.wake_id).recognition_path == nil

      # Further passes recognize nothing twice.
      replay_passes(ctx.db)
      assert Wakes.get(ctx.db, data_wait.wake_id) == recognized
    end

    # An artifact record builds its transition after the commit as a closure,
    # inside the commit as data.
    test "an artifact record recognizes its wait exactly once; the closure row is refused",
         ctx do
      work_item(ctx.db, "wi-output")
      assignment(ctx.db, "PD", "resolver", "wi-output")
      assignment(ctx.db, "PC", "resolver", "wi-output")
      digest = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)
      {data_hash, closure_hash} = {digest.("data row content"), digest.("closure row content")}
      data_wait = register_wait(ctx.db, due_after(), artifact_predicate("PD", data_hash, false))

      closure_wait =
        register_wait(ctx.db, due_after(), artifact_predicate("PC", closure_hash, false))

      FollowUpReplay.data_rows!(true)
      data_proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :data_record)
      {data_artifact, _} = with_log(fn -> record_artifact(data_proxy, "PD", data_hash) end)

      FollowUpReplay.data_rows!(false)

      closure_proxy =
        start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :closure_record)

      {closure_artifact, _} =
        with_log(fn -> record_artifact(closure_proxy, "PC", closure_hash) end)

      # The caller got the artifact either way.
      assert %{artifact_id: data_id, content_sha256: ^data_hash} = data_artifact
      assert %{content_sha256: ^closure_hash} = closure_artifact
      assert [[2, _, 0, 0], [1, closure_payload, 0, 0]] = owed = FollowUpReplay.pending(ctx.db)
      assert Wakes.get(ctx.db, data_wait.wake_id).recognition_path == nil

      later_builds!(Artifacts, "lib/tightbeam/artifacts.ex")

      # Untouched through the rebuild: both rows still owed, both waits waiting.
      assert FollowUpReplay.pending(ctx.db) == owed
      assert Wakes.get(ctx.db, data_wait.wake_id).recognition_path == nil
      assert Wakes.get(ctx.db, closure_wait.wake_id).recognition_path == nil
      replay_passes(ctx.db)

      recognized = Wakes.get(ctx.db, data_wait.wake_id)
      assert recognized.recognition_path == "success"

      assert %{
               "verb" => "artifact-record",
               "domain" => "artifact",
               "row_id" => ^data_id,
               "principal" => "session:resolver",
               "bindings" => %{
                 "artifact" => %{"artifactId" => ^data_id, "contentSha256" => ^data_hash}
               }
             } = recognized.recognition_transition

      assert_closure_refused(ctx.db, closure_payload)
      assert Wakes.get(ctx.db, closure_wait.wake_id).recognition_path == nil

      replay_passes(ctx.db)
      assert Wakes.get(ctx.db, data_wait.wake_id) == recognized
    end
  end

  # Moving transition building into the commit must not refuse a command the
  # closure accepted, nor lose the work it owes. A verdict on an open producer
  # assignment whose holder record is missing (historical data keeps such
  # assignments) is written under either setting. Its follow-up fails with the
  # same cause until the holder is restored, then reaches the row-commit
  # reactions exactly once, with the restored holder's owner.
  test "a verdict on an assignment whose holder is missing is written and its work survives",
       ctx do
    alias Tightbeam.FollowUpReplay
    reactions = spy_row_commit_reactions()

    outcomes =
      for setting <- [false, true], into: %{} do
        id = "missing-holder-#{setting}"
        holder = "gone-holder-#{setting}"
        :ok = DB.execute(ctx.db, "PRAGMA foreign_keys=OFF")
        assignment(ctx.db, id, holder)
        :ok = DB.execute(ctx.db, "PRAGMA foreign_keys=ON")
        {:ok, _} = DB.query(ctx.db, "DELETE FROM pending_recognition")
        FollowUpReplay.data_rows!(setting)

        {verdict, _log} =
          ExUnit.CaptureLog.with_log(fn ->
            attest(ctx.db, id, "verifier", "verdict", "changes-requested")
          end)

        # The command is accepted and its attest written.
        assert %{attest: %{id: attest_id}} = verdict
        refute Map.has_key?(verdict, :code)

        assert {:ok, [[^id]]} =
                 DB.query(ctx.db, "SELECT assignmentId FROM attests WHERE id=?1", [attest_id])

        # The follow-up is owed and fails while the holder is missing, before
        # any reaction runs.
        assert [[version, _, 0, 0]] = FollowUpReplay.pending(ctx.db)
        due_now_passes(ctx.db)
        assert [[^version, _, 1, 0]] = FollowUpReplay.pending(ctx.db)
        assert reactions.(attest_id) == []

        {:ok, [cause]} =
          DB.query(ctx.db, "SELECT errorClass,errorCode FROM pending_recognition_failures")

        # The holder comes back: the work is carried out, once.
        session(ctx.db, holder, "owner-a")
        due_now_passes(ctx.db)
        assert FollowUpReplay.pending(ctx.db) == []

        assert [%{verb: "attest", owner_user_id: "owner-a", bindings: %{assignmentId: ^id}}] =
                 reactions.(attest_id)

        due_now_passes(ctx.db)
        assert reactions.(attest_id) == []

        {setting, %{version: version, cause: cause}}
      end

    # Off: today's closure row. On: a data row with the owner deferred to
    # replay. Both fail with the lookup's own error while the holder is gone.
    assert %{version: 1, cause: cause} = outcomes[false]
    assert %{version: 2, cause: ^cause} = outcomes[true]
  end

  test "artifact and exact-revision review waits preserve producer and revision identity", ctx do
    work_item(ctx.db, "wi-output")
    assignment(ctx.db, "P", "resolver", "wi-output")
    assignment(ctx.db, "Q", "resolver", "wi-output")
    assignment(ctx.db, "P-review", "verifier", "wi-output", "P")
    h1 = String.duplicate("1", 64)
    h2 = String.duplicate("2", 64)

    existing_artifact = record_artifact(ctx.db, "P", h1)

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             review_verdict(ctx.db, "P-review", existing_artifact, "reviewed-clean")

    turn = running_turn(ctx.db, "holder")

    existing =
      register_wait(ctx.db, due_after(), artifact_predicate("P", h1, true))

    assert existing.recognition_path == "success"
    assert existing.recognition_transition.label == "registration-snapshot"
    assert turn_count(ctx.db, existing.wake_id) == 0
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, existing.wake_id) == 1

    assignment(ctx.db, "P2", "resolver", "wi-output")

    producer_bound =
      register_wait(ctx.db, due_after(), artifact_predicate("P2", h2, false))

    assert producer_bound.recognition_path == nil
    _wrong_artifact = record_artifact(ctx.db, "Q", h2)
    assert Wakes.get(ctx.db, producer_bound.wake_id).recognition_path == nil

    exact_artifact = record_artifact(ctx.db, "P2", h2)
    exact = Wakes.get(ctx.db, producer_bound.wake_id)
    assert exact.recognition_path == "success"
    assert exact.recognition_transition["domain"] == "artifact"
    assert exact.recognition_transition["row_id"] == exact_artifact.artifact_id

    assignment(ctx.db, "P3", "resolver", "wi-output")
    assignment(ctx.db, "P3-review", "verifier", "wi-output", "P3")

    unknown_revision =
      register_wait(ctx.db, due_after(), artifact_predicate("P3", nil, true))

    candidate = record_artifact(ctx.db, "P3", h1)
    assert Wakes.get(ctx.db, unknown_revision.wake_id).recognition_path == nil

    assert %{attest: %{artifactId: nil, contentSha256: nil}} =
             attest(ctx.db, "P3-review", "verifier", "verdict", "reviewed-clean")

    assert Wakes.get(ctx.db, unknown_revision.wake_id).recognition_path == nil

    bound_clean = review_verdict(ctx.db, "P3-review", candidate, "reviewed-clean")
    no_hash = Wakes.get(ctx.db, unknown_revision.wake_id)
    assert no_hash.recognition_path == "success"
    assert no_hash.recognition_transition["domain"] == "attest"
    assert no_hash.recognition_transition["row_id"] == bound_clean.attest.id

    assert no_hash.recognition_evidence["artifact_revision"] == %{
             "hash" => h1,
             "id" => candidate.artifact_id,
             "producer" => "P3"
           }

    assignment(ctx.db, "P4", "resolver", "wi-output")
    assignment(ctx.db, "P4-review", "verifier", "wi-output", "P4")
    assignment(ctx.db, "R4-end", "resolver")
    stale = record_artifact(ctx.db, "P4", h1)

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             review_verdict(ctx.db, "P4-review", stale, "reviewed-clean")

    current = record_artifact(ctx.db, "P4", h2)

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             review_verdict(ctx.db, "P4-review", current, "reviewed-clean")

    assert %{attest: %{verdictKind: "changes-requested"}} =
             review_verdict(ctx.db, "P4-review", current, "changes-requested")

    blocked =
      register_wait(ctx.db, due_after(), artifact_predicate("P4", h2, true, "R4-end"))

    assert blocked.recognition_path == nil

    assert %{outcome: "revoked"} = revoke(ctx.db, "R4-end")
    reconsidered = Wakes.get(ctx.db, blocked.wake_id)
    assert reconsidered.recognition_path == "reconsideration"
    assert reconsidered.recognition_disposition == "revoked"
    assert reconsidered.recognition_transition["domain"] == "assignment"
    assert reconsidered.recognition_transition["row_id"] == "R4-end"
  end

  test "condition-fact dependency captures its cursor and stamps the exact future fact", ctx do
    historical =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "structured-ready",
        scope: "production",
        origin: "user:owner-a"
      })

    turn = running_turn(ctx.db, "holder")

    wake =
      register_wait(
        ctx.db,
        due_after(),
        condition_fact_predicate("structured-ready", "production", 0)
      )

    assert wake.recognition_path == nil

    assert Wakes.get(ctx.db, wake.wake_id).predicate["bindings"]["conditionAfterId"] ==
             historical.fact_id

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "structured-ready",
      scope: "staging",
      origin: "user:owner-a"
    })

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "structured-ready",
      scope: "production",
      origin: "user:owner-b"
    })

    assert Wakes.get(ctx.db, wake.wake_id).recognition_path == nil

    matching =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "structured-ready",
        scope: "production",
        origin: "user:owner-a"
      })

    matching_id = matching.fact_id
    recognized = Wakes.get(ctx.db, wake.wake_id)
    assert recognized.recognition_path == "success"

    assert %{
             "domain" => "condition_fact",
             "row_id" => ^matching_id,
             "field" => %{"name" => "id", "old" => nil, "new" => ^matching_id}
           } = recognized.recognition_transition

    assert recognized.recognition_evidence["label"] == "row-transition"

    assert recognized.recognition_evidence["condition_match"] == %{
             "id" => matching_id,
             "scope" => "production"
           }

    assert turn_count(ctx.db, wake.wake_id) == 0
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, wake.wake_id) == 1
    assert Wakes.get(ctx.db, wake.wake_id).prompt == wake.prompt

    assert {:ok, [[delivered_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT t.prompt FROM turns t JOIN notice_batches b ON b.deliveryWakeId=t.wakeId JOIN notice_batch_members m ON m.batchId=b.batchId WHERE m.sourceWakeId=?1",
               [wake.wake_id]
             )

    assert delivered_prompt =~ "[woke: wait #{wake.wake_id};"
    assert delivered_prompt =~ wake.prompt
  end

  test "after-turn captures the running turn and becomes eligible on every terminal outcome",
       ctx do
    before = wake_count(ctx.db)

    assert {:ok, {:error, %{code: "no_running_turn"}}} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "holder",
                 origin: "agent:holder",
                 prompt: "Act after this turn.",
                 due_at: System.system_time(:millisecond),
                 assignment_id: "A",
                 after_turn: true,
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "holder",
                 owner_user_id: "owner-a"
               })
             end)

    assert wake_count(ctx.db) == before
    turn = running_turn(ctx.db, "holder")

    assert {:ok, wake} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "holder",
                 origin: "agent:holder",
                 prompt: "Act after this turn.",
                 due_at: System.system_time(:millisecond),
                 assignment_id: "A",
                 after_turn: true,
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "holder",
                 owner_user_id: "owner-a"
               })
             end)

    assert wake.wait_mode == "after-turn"
    assert wake.recognition_path == "after-turn"
    assert wake.originating_turn_seq == turn.seq
    assert wake.recognition_transition.observed.status == "running"
    refute Map.has_key?(wake.recognition_transition, :field)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, wake.wake_id) == 0

    assert :ok = Ledger.finish(ctx.db, turn.seq, "canceled", nil, owner_lease: turn.owner_lease)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, wake.wake_id) == 1
  end

  test "cannot-proceed release settlement publishes its decision row transition", ctx do
    session(ctx.db, Org.personal_session_key("owner-a"), "owner-a")

    blocked = cannot_proceed(ctx.db, true)

    wait =
      register_wait(ctx.db, due_after(), decision_predicate(blocked.decisionRequest.id, "ruled"))

    assert %{kind: "dependency-ready"} =
             ConditionFacts.file(ctx.db, ctx.scheduler, %{
               kind: "dependency-ready",
               scope: "A",
               origin: "user:owner-a"
             })

    recognized = Wakes.get(ctx.db, wait.wake_id)
    assert recognized.recognition_path == "reconsideration"
    assert recognized.recognition_disposition == "withdrawn"
    assert recognized.recognition_transition["domain"] == "decision_request"
    assert recognized.recognition_transition["row_id"] == blocked.decisionRequest.id
  end

  test "cannot-proceed disposition publishes its decision row transition", ctx do
    session(ctx.db, Org.personal_session_key("owner-a"), "owner-a")

    blocked = cannot_proceed(ctx.db, false)

    wait =
      register_wait(ctx.db, due_after(), decision_predicate(blocked.decisionRequest.id, "ruled"))

    assert %{outcome: "revoked"} = revoke(ctx.db, "A")

    recognized = Wakes.get(ctx.db, wait.wake_id)
    assert recognized.recognition_path == "reconsideration"
    assert recognized.recognition_disposition == "withdrawn"
    assert recognized.recognition_transition["domain"] == "decision_request"
    assert recognized.recognition_transition["row_id"] == blocked.decisionRequest.id
  end

  test "terminal assignment, decision and work-item dispositions use the two firing paths", ctx do
    assignment(ctx.db, "R-revoked", "resolver")
    revoked_wait = register_wait(ctx.db, due_after(), predicate("R-revoked"))
    assert %{outcome: "revoked"} = revoke(ctx.db, "R-revoked")
    revoked = Wakes.get(ctx.db, revoked_wait.wake_id)
    assert revoked.recognition_path == "reconsideration"
    assert revoked.recognition_disposition == "revoked"

    withdrawn_request = operator_ask(ctx.db, "withdraw this request")

    withdrawn_wait =
      register_wait(
        ctx.db,
        due_after(),
        decision_predicate(withdrawn_request.id, "ruled")
      )

    assert %{status: "withdrawn"} = operator_withdraw(ctx.db, withdrawn_request.id)
    withdrawn = Wakes.get(ctx.db, withdrawn_wait.wake_id)
    assert withdrawn.recognition_path == "reconsideration"
    assert withdrawn.recognition_disposition == "withdrawn"
    assert withdrawn.recognition_transition["domain"] == "decision_request"
    assert withdrawn.recognition_transition["row_id"] == withdrawn_request.id

    default_request = operator_ask(ctx.db, "withdraw successfully")

    default_decision =
      register_wait(ctx.db, due_after(), default_decision_predicate(default_request.id))

    assert %{status: "withdrawn"} = operator_withdraw(ctx.db, default_request.id)
    decision_success = Wakes.get(ctx.db, default_decision.wake_id)
    assert decision_success.recognition_path == "success"
    assert decision_success.recognition_disposition == "withdrawn"

    superseded_request = operator_ask(ctx.db, "supersede this request")

    superseded_wait =
      register_wait(
        ctx.db,
        due_after(),
        decision_predicate(superseded_request.id, "ruled")
      )

    assert %{id: replacement_id} =
             operator_ask(ctx.db, "replacement request", superseded_request.id)

    refute replacement_id == superseded_request.id
    superseded = Wakes.get(ctx.db, superseded_wait.wake_id)
    assert superseded.recognition_path == "reconsideration"
    assert superseded.recognition_disposition == "superseded"

    assignment(ctx.db, "R-work", "resolver")

    for {work_item_id, verb, disposition} <- [
          {"wi-iceboxed", "work-item-icebox", "iceboxed"},
          {"wi-failed", "work-item-fail", "failed"}
        ] do
      work_item(ctx.db, work_item_id)

      wait =
        register_wait(ctx.db, due_after(), default_work_item_predicate(work_item_id, "R-work"))

      assert %{ok: true, workItem: %{state: ^disposition}} =
               dispose_work_item(ctx.db, verb, work_item_id)

      recognized = Wakes.get(ctx.db, wait.wake_id)
      assert recognized.recognition_path == "success"
      assert recognized.recognition_disposition == disposition
      assert recognized.recognition_transition["domain"] == "work_item"
      assert recognized.recognition_transition["row_id"] == work_item_id
    end

    work_item(ctx.db, "wi-narrow")
    assignment(ctx.db, "R-narrow", "resolver")

    narrow =
      register_wait(ctx.db, due_after(), work_item_predicate("wi-narrow", "closed", "R-narrow"))

    assert %{ok: true, workItem: %{state: "iceboxed"}} =
             dispose_work_item(ctx.db, "work-item-icebox", "wi-narrow")

    assert Wakes.get(ctx.db, narrow.wake_id).recognition_path == nil
    assert %{outcome: "revoked"} = revoke(ctx.db, "R-narrow")
    assert Wakes.get(ctx.db, narrow.wake_id).recognition_path == "reconsideration"
  end

  test "gateway registration derives ownership and cancellation wins before eligible delivery",
       ctx do
    turn = running_turn(ctx.db, "holder")
    handler = Gateway.handlers(%{db: ctx.db, wake_scheduler: ctx.scheduler})["wake"]

    call = %{
      origin: "agent:holder-role",
      principal: {:session, "holder"},
      session_key: "holder",
      params: %{
        prompt: "Continue only if still useful.",
        wait_reason: "Waiting for the resolver",
        after_ms: 60_000,
        assignment_id: "A",
        predicate: predicate("R"),
        nudge: false
      }
    }

    assert %{code: "missing_reason"} =
             handler.(update_in(call.params, &Map.delete(&1, :wait_reason)))

    response = handler.(call)
    assert response.wait_reason == "Waiting for the resolver"
    assert response.recognition_path == nil
    refute response.eligible
    assert Wakes.get(ctx.db, response.wake_id).owner_user_id == "owner-a"

    assert %{outcome: "revoked"} = revoke(ctx.db, "R")
    assert %{assignment: %{outcome: "completed"}} = attest(ctx.db, "A", "holder", "completion")

    assert {:accepted_in_txn, _event_id, %{canceled: true}} =
             handler.(%{
               call
               | params: %{cancel_wake_id: response.wake_id, reason_kind: "requester_withdrew"}
             })

    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, response.wake_id) == 0
  end

  test "latched recognition and serialized winners survive scheduler restarts without duplicates",
       ctx do
    work_item(ctx.db, "wi-latched")
    assignment(ctx.db, "R-latched", "resolver")
    turn = running_turn(ctx.db, "holder")

    latched =
      register_wait(
        ctx.db,
        due_after(),
        default_work_item_predicate("wi-latched", "R-latched")
      )

    assert %{ok: true, workItem: %{state: "iceboxed"}} =
             dispose_work_item(ctx.db, "work-item-icebox", "wi-latched")

    recognized = Wakes.get(ctx.db, latched.wake_id)
    assert recognized.recognition_path == "success"
    assert recognized.recognition_disposition == "iceboxed"
    assert turn_count(ctx.db, latched.wake_id) == 0

    assert %{ok: true, workItem: %{state: "open"}} =
             dispose_work_item(ctx.db, "work-item-reopen", "wi-latched")

    assert :ok = stop_supervised(Wakes)

    start_supervised!(
      {Wakes,
       name: ctx.scheduler,
       db: ctx.db,
       tick_ms: 60_000,
       deliver: delivery_fun(ctx.db, ctx.registry, ctx.lane),
       delivery_opts: [conn_registry: ctx.registry, lane_manager: ctx.lane]}
    )

    assert :ok = Ledger.finish(ctx.db, turn.seq, "failed", nil, owner_lease: turn.owner_lease)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, latched.wake_id) == 1

    assert [prompt] = delivery_prompts_for_source(ctx.db, latched.wake_id)

    assert prompt =~ "work_item:wi-latched"
    assert prompt =~ ~s(state "open"→"iceboxed")
    assert prompt =~ "disposition iceboxed"
    assert current_work_item_state(ctx.db, "wi-latched") == "open"

    assert :ok = stop_supervised(Wakes)

    start_supervised!(
      {Wakes,
       name: ctx.scheduler,
       db: ctx.db,
       tick_ms: 60_000,
       deliver: delivery_fun(ctx.db, ctx.registry, ctx.lane),
       delivery_opts: [conn_registry: ctx.registry, lane_manager: ctx.lane]}
    )

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, latched.wake_id) == 1

    assignment(ctx.db, "R-both", "resolver")
    both = register_wait(ctx.db, due_after(), predicate("R-both", "closed"))

    assert %{assignment: %{outcome: "completed"}} =
             attest(ctx.db, "R-both", "resolver", "completion")

    both_winner = Wakes.get(ctx.db, both.wake_id)
    assert both_winner.recognition_path == "success"
    assert both_winner.recognition_disposition == "completed"

    assignment(ctx.db, "R-before-fallback", "resolver")

    resolver_first =
      register_wait(
        ctx.db,
        System.system_time(:millisecond) - 1,
        predicate("R-before-fallback")
      )

    assert %{outcome: "revoked"} = revoke(ctx.db, "R-before-fallback")
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert Wakes.get(ctx.db, resolver_first.wake_id).recognition_path == "reconsideration"

    assert turn_count(ctx.db, resolver_first.wake_id) == 0
    assert Wakes.get(ctx.db, resolver_first.wake_id).state == "pending"
    assert Tightbeam.NoticeBatcher.source_refs(ctx.db, resolver_first.wake_id) == []
    drain_queued_turns(ctx.db, "holder")
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, resolver_first.wake_id) == 1
    drain_queued_turns(ctx.db, "holder")

    assignment(ctx.db, "R-after-fallback", "resolver")

    fallback_first =
      register_wait(
        ctx.db,
        System.system_time(:millisecond) - 1,
        predicate("R-after-fallback")
      )

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert Wakes.get(ctx.db, fallback_first.wake_id).recognition_path == "fallback"
    assert %{outcome: "revoked"} = revoke(ctx.db, "R-after-fallback")
    assert Wakes.get(ctx.db, fallback_first.wake_id).recognition_path == "fallback"
    assert :ok = Wakes.fire_due(ctx.scheduler)

    assert turn_count(ctx.db, fallback_first.wake_id) == 1
  end

  test "verification verdicts are holder-and-wait-bound and challenge recognizes once", ctx do
    wake = register_legacy_wait(ctx.db, due_after(), predicate("R"))

    wrong_holder = attest(ctx.db, "V", "intruder", "verdict", "wait-verified", wake.wake_id)
    assert wrong_holder.code == "invalid_wait_verdict"
    assert attest_count(ctx.db, "V") == 0

    unknown_wait = attest(ctx.db, "V", "verifier", "verdict", "wait-verified", "w_missing")
    assert unknown_wait.code == "invalid_wait_verdict"
    assert attest_count(ctx.db, "V") == 0

    verified = attest(ctx.db, "V", "verifier", "verdict", "wait-verified", wake.wake_id)
    assert verified.attest.waitId == wake.wake_id
    confirmed = Wakes.get(ctx.db, wake.wake_id)
    assert confirmed.verification_state == "confirmed"
    assert confirmed.verification_attest_id == verified.attest.id

    challenged =
      attest(ctx.db, "V", "verifier", "verdict", "wait-challenged", wake.wake_id)

    reconsidered = Wakes.get(ctx.db, wake.wake_id)
    assert reconsidered.verification_state == "challenged"
    assert reconsidered.verification_attest_id == challenged.attest.id
    assert reconsidered.recognition_path == "reconsideration"
    assert reconsidered.recognition_reason == "verification-challenged"
    assert reconsidered.recognition_transition["row_id"] == challenged.attest.id

    duplicate =
      attest(ctx.db, "V", "verifier", "verdict", "wait-challenged", wake.wake_id)

    assert duplicate.code == "invalid_wait_verdict"
    assert attest_count(ctx.db, "V") == 2
  end

  test "fired wait owner can record a verdict after its verifier closes", ctx do
    verified_wait =
      register_legacy_wait(
        ctx.db,
        System.system_time(:millisecond) - 1,
        predicate("R")
      )

    challenged_wait =
      register_legacy_wait(
        ctx.db,
        System.system_time(:millisecond) - 1,
        predicate("R")
      )

    assert %{outcome: "revoked"} = revoke(ctx.db, "V")
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert Wakes.get(ctx.db, verified_wait.wake_id).fired_at
    assert Wakes.get(ctx.db, challenged_wait.wake_id).fired_at

    closed_verifier =
      attest(ctx.db, "V", "verifier", "verdict", "wait-verified", verified_wait.wake_id)

    assert closed_verifier.code == "assignment_closed"
    assert attest_count(ctx.db, "V") == 0

    non_owner = attest(ctx.db, "A", "intruder", "verdict", "wait-verified", verified_wait.wake_id)
    assert non_owner.code == "invalid_wait_verdict"
    assert attest_count(ctx.db, "A") == 0

    verified = attest(ctx.db, "A", "holder", "verdict", "wait-verified", verified_wait.wake_id)
    assert verified.attest.waitId == verified_wait.wake_id
    assert Wakes.get(ctx.db, verified_wait.wake_id).verification_state == "confirmed"

    challenged =
      attest(ctx.db, "A", "holder", "verdict", "wait-challenged", challenged_wait.wake_id)

    assert challenged.attest.waitId == challenged_wait.wake_id
    assert Wakes.get(ctx.db, challenged_wait.wake_id).verification_state == "challenged"
  end

  test "terminal verifier and fallback end provisional waiting without inventing confirmation",
       ctx do
    verifier_terminal = register_legacy_wait(ctx.db, due_after(), predicate("R"))
    assert %{outcome: "revoked"} = revoke(ctx.db, "V")

    terminal = Wakes.get(ctx.db, verifier_terminal.wake_id)
    assert terminal.recognition_path == "reconsideration"
    assert terminal.recognition_reason == "verification-terminal"
    assert terminal.verification_state == "provisional"
    assert :ok = Wakes.fire_due(ctx.scheduler)
    drain_queued_turns(ctx.db, "holder")

    assignment(ctx.db, "V2", "verifier")

    fallback =
      register_legacy_wait(
        ctx.db,
        System.system_time(:millisecond) - 1,
        predicate("R", nil, "V2")
      )

    assert fallback.recognition_path == nil
    assert :ok = Wakes.fire_due(ctx.scheduler)

    fired = Wakes.get(ctx.db, fallback.wake_id)
    assert fired.recognition_path == "fallback"
    assert fired.recognition_reason == nil
    assert fired.verification_state == "provisional"
    assert fired.recognition_transition["label"] == "fallback-silence"
    assert turn_count(ctx.db, fallback.wake_id) == 1

    assert %{outcome: "revoked"} = revoke(ctx.db, "R")

    assert Wakes.get(ctx.db, fallback.wake_id).recognition_path == "fallback"
    assert turn_count(ctx.db, fallback.wake_id) == 1
  end

  test "Rules-only facts refuse dependency registration without wake or sidecar", ctx do
    conditions = [
      %{"fact" => "assignment.state", "op" => "eq", "value" => "open"},
      %{"fact" => "assignment.artifact_kinds", "op" => "in", "value" => ["report"]}
    ]

    declaration =
      predicate("R")
      |> Map.put("conditions", conditions)
      |> Map.put("bindings", %{"assignmentId" => "R"})

    assert {:ok, {:ok, _}} =
             DB.transaction(ctx.db, fn txn ->
               Rules.evaluate_predicate_in_txn(txn, %{
                 owner_user_id: "owner-a",
                 conditions: conditions,
                 bindings: declaration["bindings"]
               })
             end)

    before = wake_count(ctx.db)
    sidecars_before = DB.query(ctx.db, "SELECT COUNT(*) FROM supervision_liveness_sidecar")

    assert {:ok, {:error, %{code: "invalid_predicate", message: message}}} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "holder",
                 origin: "agent:holder",
                 prompt: "do not persist",
                 due_at: due_after(),
                 assignment_id: "A",
                 predicate: declaration,
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "holder",
                 owner_user_id: "owner-a"
               })
             end)

    assert message == ~s(unsupported ad hoc wait fact: "assignment.artifact_kinds")
    assert wake_count(ctx.db) == before

    assert DB.query(ctx.db, "SELECT COUNT(*) FROM supervision_liveness_sidecar") ==
             sidecars_before
  end

  test "wrong-target or incomplete registration refuses without any wake row", ctx do
    assignment(ctx.db, "B", "intruder")
    before = wake_count(ctx.db)

    assert {:ok, {:error, %{code: "invalid_wait"}}} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "holder",
                 origin: "agent:holder",
                 prompt: "do not persist",
                 assignment_id: "A",
                 predicate: predicate("R"),
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "holder",
                 owner_user_id: "owner-a"
               })
             end)

    assert wake_count(ctx.db) == before

    assert {:ok, {:error, %{code: "invalid_target"}}} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "holder",
                 origin: "agent:holder",
                 prompt: "do not persist",
                 due_at: due_after(),
                 assignment_id: "B",
                 predicate: predicate("R"),
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "holder",
                 owner_user_id: "owner-a"
               })
             end)

    assert wake_count(ctx.db) == before

    invalid_resolver =
      put_in(predicate("R"), ["resolverRef"], %{"kind" => "work_item", "id" => "R"})

    assert {:ok, {:error, %{code: "invalid_predicate"}}} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "holder",
                 origin: "agent:holder",
                 prompt: "do not persist",
                 due_at: due_after(),
                 assignment_id: "A",
                 predicate: invalid_resolver,
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "holder",
                 owner_user_id: "owner-a"
               })
             end)

    assert wake_count(ctx.db) == before
  end

  test "retired verification policies warn and do not affect registration", ctx do
    rules_dir = Path.join(ctx.base, "identity/rules")
    File.write!(Path.join(rules_dir, "another.toml"), policy("another-verifier"))
    log = ExUnit.CaptureLog.capture_log(fn -> Rules.load!(ctx.base, ~w(wake attest)) end)
    assert log =~ "wait-verification-admission is retired"

    wake =
      register_wait(
        ctx.db,
        due_after(),
        Map.drop(predicate("R"), ["necessity", "verificationRef"])
      )

    assert wake.selected_policy_name == nil
    assert wake.verification_notice_wake_id == nil
    File.rm!(Path.join(rules_dir, "verification.toml"))
    File.rm!(Path.join(rules_dir, "another.toml"))
    Rules.load!(ctx.base, ~w(wake attest))
    assert register_wait(ctx.db, due_after(), predicate("R")).wait_mode == "dependency"
  end

  for mode <- [:dependency, :after_turn] do
    test "gateway admits #{mode} from an unrelated same-owner session", ctx do
      assert %{name: "resolver-role"} =
               Roles.create!(ctx.db, "resolver-role", "owner-a", "resolver")

      turn = running_turn(ctx.db, "resolver")
      handler = Gateway.handlers(%{db: ctx.db, wake_scheduler: ctx.scheduler})["wake"]

      shipped =
        File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/verification.toml")
        |> Tightbeam.TestRailScopeFixtures.wildcard_substrate(["rule", "policy"])

      File.write!(Path.join(ctx.base, "identity/rules/verification.toml"), shipped)
      Rules.load!(ctx.base, ~w(wake attest))

      params = %{
        prompt: "Continue the holder's work.",
        wait_reason: "Waiting on fixture follow-through",
        after_ms: 60_000,
        assignment_id: "A",
        nudge: false
      }

      params =
        if unquote(mode) == :after_turn,
          do: params |> Map.delete(:after_ms) |> Map.put(:after_turn, true),
          else: Map.put(params, :predicate, predicate("R"))

      call = %{
        origin: "agent:resolver-role",
        principal: {:session, "resolver"},
        session_key: "holder",
        params: params
      }

      response = handler.(call)
      wake = Wakes.get(ctx.db, response.wake_id)
      assert wake.creator_session_key == "resolver"
      assert wake.owner_user_id == "owner-a"
      assert wake.session_key == "holder"
      assert wake.obligation_ref == "A"
      assert wake.originating_turn_seq == turn.seq
      refute response.eligible
      before_count = wake_count(ctx.db)

      assert %{code: "invalid_target"} = handler.(%{call | session_key: "verifier"})
      assert wake_count(ctx.db) == before_count

      assert %{assignment: _} = attest(ctx.db, "R", "resolver", "completion")

      assert :ok =
               Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

      assert :ok = Wakes.fire_due(ctx.scheduler)
      assert Wakes.get(ctx.db, wake.wake_id).state == "fired"
      assert turn_count(ctx.db, wake.wake_id) == 1
    end
  end

  test "registration preserves the true creator without requiring ancestry", ctx do
    session(ctx.db, "supervisor", "owner-a")

    shipped =
      File.read!(
        Path.expand(
          "support/fixtures/kungfu/agentic-engineering/rules/verification.toml",
          __DIR__
        )
      )
      |> Tightbeam.TestRailScopeFixtures.wildcard_substrate(["rule", "policy"])

    File.write!(Path.join(ctx.base, "identity/rules/verification.toml"), shipped)
    Rules.load!(ctx.base, ~w(wake attest))
    turn = running_turn(ctx.db, "supervisor")

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET spawnedBy='supervisor' WHERE sessionKey='holder'"
             )

    input = %{
      session_key: "holder",
      origin: "agent:supervisor",
      prompt: "Resume assigned work.",
      due_at: due_after(),
      assignment_id: "A",
      predicate: predicate("R"),
      wait_reason: "Waiting on the fixture resolver",
      registrant_session_key: "supervisor",
      owner_user_id: "owner-a"
    }

    assert {:ok, wake} = DB.transaction(ctx.db, &Wakes.register_wait_in_txn(&1, input))
    assert wake.creator_session_key == "supervisor"
    assert wake.session_key == "holder"
    assert wake.obligation_ref == "A"
    assert wake.originating_turn_seq == turn.seq
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

    # A rule installed after an earlier allowed decision must still be checked
    # inside registration. Evaluation must not execute notice/remedy effects.
    File.write!(Path.join(ctx.base, "identity/rules/pause.toml"), """
    [[rule]]
    archetypes = ["*"]
    name = "pause-ancestor-admission"
    verb = "wake"
    text = "Admission paused."
    effect = "deny"
    deny_when = [{ fact = "wake.registrant_is_ancestor", op = "eq", value = true }]
    """)

    Rules.load!(ctx.base, ~w(wake attest))
    assert {:ok, [[before_count]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    assert {:ok, {:error, %{code: "rule_denied"}}} =
             DB.transaction(ctx.db, &Wakes.register_wait_in_txn(&1, input))

    assert {:ok, [[^before_count]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE sessions SET spawnedBy=NULL WHERE sessionKey='holder'")

    assert {:ok, unrelated_wait} =
             DB.transaction(ctx.db, &Wakes.register_wait_in_txn(&1, input))

    assert unrelated_wait.creator_session_key == "supervisor"
    assert unrelated_wait.session_key == "holder"
    assert unrelated_wait.obligation_ref == "A"

    # The registrant's owner does not scope registration; the wake keeps the
    # obligation's own owner.
    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET ownerUserId='owner-b' WHERE sessionKey='supervisor'"
             )

    cross_owner = %{input | owner_user_id: "owner-b"}
    before_count = wake_count(ctx.db)

    assert {:ok, cross_wake} =
             DB.transaction(ctx.db, &Wakes.register_wait_in_txn(&1, cross_owner))

    assert cross_wake.creator_session_key == "supervisor"
    assert cross_wake.session_key == "holder"
    assert cross_wake.obligation_ref == "A"
    assert Wakes.get(ctx.db, cross_wake.wake_id).owner_user_id == "owner-a"
    assert wake_count(ctx.db) > before_count
  end

  @tag persistent: true
  test "current-stamped continuation guard admits only the exact qualified retry migration",
       ctx do
    suspend_scheduler(ctx)
    originating = running_turn(ctx.db, "holder")
    original = after_turn_wait!(ctx.db, "A")

    previous =
      File.read!(Path.join(__DIR__, "fixtures/row_wakes/prewrite-continuation-21a4cb0e.sql"))
      |> Tightbeam.SchemaShapeRuntimeFixture.continuation_retry_predecessor_guard!()

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               :ok = DB.Txn.exec(txn, "DROP TRIGGER supervision_liveness_sidecar_insert_coherent")
               DB.Txn.exec(txn, previous)
             end)

    before = restoration_snapshot(ctx.db)
    assert {:ok, stamp} = DB.query(ctx.db, "SELECT * FROM schema_stamp")
    assert :ok = stop_supervised(DB)
    start_supervised!({DB, ctx.db_opts})
    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)
    assert restoration_snapshot(ctx.db) == before
    assert {:ok, ^stamp} = DB.query(ctx.db, "SELECT * FROM schema_stamp")
    assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")

    assert {:ok, [[current]]} =
             DB.query(
               ctx.db,
               "SELECT sql FROM sqlite_master WHERE name='supervision_liveness_sidecar_insert_coherent'"
             )

    assert current =~ "terminal.ownerLease=claim.ownerLease"
    assert current =~ "t.status='running'"
    refute current =~ "WITH RECURSIVE lineage"
    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)

    assert {:ok, [[^current]]} =
             DB.query(
               ctx.db,
               "SELECT sql FROM sqlite_master WHERE name='supervision_liveness_sidecar_insert_coherent'"
             )

    assert :ok =
             Ledger.finish(ctx.db, originating.seq, "delivered", nil,
               owner_lease: originating.owner_lease
             )

    unbound = Wakes.schedule(ctx.db, Map.put(original, :wake_id, "unbound-continuation"))
    before = restoration_snapshot(ctx.db)

    assert {:error, %DB.Error{message: refusal}} =
             DB.query(
               ctx.db,
               "INSERT INTO supervision_liveness_sidecar(wakeId,assignmentId,controllerOrigin,controllerState) VALUES (?1,'A','holder_continuation','pending')",
               [unbound.wake_id]
             )

    assert refusal =~ "supervision sidecar requires coherent pending wake"
    assert restoration_snapshot(ctx.db) == before

    malformed = String.replace(previous, "t.status='running'", "t.status='delivered'")

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               :ok = DB.Txn.exec(txn, "DROP TRIGGER supervision_liveness_sidecar_insert_coherent")
               DB.Txn.exec(txn, malformed)
             end)

    before = restoration_snapshot(ctx.db)

    assert {:ok, ddl} =
             DB.query(ctx.db, "SELECT type,name,sql FROM sqlite_master ORDER BY type,name")

    assert_raise Tightbeam.Schema.ShapeError, ~r/malformed owned object/, fn ->
      Tightbeam.Schema.ensure_all(ctx.db)
    end

    assert restoration_snapshot(ctx.db) == before

    assert {:ok, ^ddl} =
             DB.query(ctx.db, "SELECT type,name,sql FROM sqlite_master ORDER BY type,name")

    assert {:ok, ^stamp} = DB.query(ctx.db, "SELECT * FROM schema_stamp")
    assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
  end

  test "retired wait relief policy does not block dependency registration", ctx do
    File.write!(Path.join(ctx.base, "identity/rules/qualification.toml"), """
    [[policy]]
    name = "fixture-relief"
    purpose = "wait-effort-relief"
    when = [{fact="resolver.owed_by_other",op="eq",value=true}]
    """)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Rules.load!(ctx.base, ~w(wake attest))
        wake = register_wait(ctx.db, due_after(), predicate("R"))
        assert %{state: "pending"} = Wakes.get(ctx.db, wake.wake_id)
      end)

    assert log =~ "policy \"fixture-relief\" skipped: purpose wait-effort-relief is retired"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM effort_checkin_generations WHERE assignmentId='A'"
             )
  end

  test "failed and unknown continuation outcomes do not answer work", ctx do
    for status <- ~w(failed failed_unknown) do
      wake = register_wait(ctx.db, due_after(), predicate("R", "open"))
      assert :ok = Wakes.fire_due(ctx.scheduler)
      assert {:ok, turn} = Ledger.claim_next(ctx.db, "holder", "fixture")

      assert [
               %{delivery_wake_id: carrier_id}
             ] = Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id)

      assert turn.wake_id == carrier_id

      assert {:ok, [["A", "holder", ^carrier_id]]} =
               DB.query(ctx.db, "SELECT assignmentId,sessionKey,wakeId FROM turns WHERE seq=?1", [
                 turn.seq
               ])

      before = {attest_count(ctx.db, "A"), supervision_counts(ctx.db, "A")}

      assert :ok =
               Ledger.finish(ctx.db, turn.seq, status, "model capacity",
                 owner_lease: turn.owner_lease
               )

      assert {attest_count(ctx.db, "A"), supervision_counts(ctx.db, "A")} == before

      assert {:ok, [["open", nil]]} =
               DB.query(ctx.db, "SELECT state,outcome FROM assignments WHERE id='A'")
    end
  end

  defp after_turn_wait!(db, assignment_id) do
    assert {:ok, wake} =
             DB.transaction(db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "holder",
                 origin: "agent:holder",
                 prompt: "Resume #{assignment_id} exactly.",
                 assignment_id: assignment_id,
                 after_turn: true,
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "holder",
                 owner_user_id: "owner-a"
               })
             end)

    wake
  end

  defp restoration_snapshot(db) do
    Map.new(
      [
        "turns",
        "turn_lifecycle_events",
        "wakes",
        "wake_retry_attempts",
        "supervision_liveness_sidecar",
        "supervision_entitlements"
      ],
      fn table ->
        {:ok, rows} = DB.query(db, "SELECT rowid,* FROM #{table} ORDER BY rowid")
        {table, rows}
      end
    )
  end

  defp suspend_scheduler(ctx) do
    pid = Process.whereis(ctx.scheduler)
    :ok = :sys.suspend(pid)
    on_exit(fn -> if Process.alive?(pid), do: :sys.resume(pid) end)
    pid
  end

  # Historical row shape: compatibility of already-admitted provisional waits.
  defp register_legacy_wait(db, due_at, predicate) do
    wake = register_wait(db, due_at, predicate)
    verifier = predicate["verificationRef"]["id"]

    {:ok, _} =
      DB.transaction(db, fn txn ->
        notice =
          Wakes.schedule_in_txn(txn, %{
            session_key: "verifier",
            origin: "process:tightbeam",
            assignment_id: verifier,
            obligation_ref: verifier,
            owner_user_id: "owner-a",
            prompt: "Historical verification request",
            due_at: System.system_time(:millisecond)
          })

        Tightbeam.DB.Txn.q(
          txn,
          "UPDATE wakes SET necessity=?2,verificationAssignmentId=?3,verificationHolderKey='verifier',selectedPolicyName='accountable-dependency-verifier',verificationState='provisional',verificationNoticeWakeId=?4 WHERE wakeId=?1",
          [wake.wake_id, predicate["necessity"], verifier, notice.wake_id]
        )
      end)

    Wakes.get(db, wake.wake_id)
  end

  defp register_wait(db, due_at, predicate) do
    assert {:ok, wake} =
             DB.transaction(db, fn txn ->
               Wakes.register_wait_in_txn(txn, %{
                 session_key: "holder",
                 origin: "agent:holder",
                 prompt: "Continue from durable state without rewriting this prompt.",
                 due_at: due_at,
                 assignment_id: "A",
                 predicate: predicate,
                 wait_reason: "Waiting on the fixture resolver",
                 registrant_session_key: "holder",
                 owner_user_id: "owner-a"
               })
             end)

    wake
  end

  defp predicate(resolver_id, expected_state \\ nil, verifier_id \\ "V") do
    condition =
      if is_binary(expected_state) do
        %{"fact" => "assignment.state", "op" => "eq", "value" => expected_state}
      else
        %{"fact" => "assignment.outcome", "op" => "eq", "value" => "completed"}
      end

    %{
      "conditions" => [condition],
      "bindings" => %{"assignmentId" => resolver_id},
      "resolverRef" => %{"kind" => "assignment", "id" => resolver_id},
      "necessity" => "The named resolver owns the prerequisite output.",
      "verificationRef" => %{"kind" => "assignment", "id" => verifier_id}
    }
  end

  defp cannot_proceed(db, release?) do
    params = %{
      assignment_id: "A",
      kind: "cannot-proceed",
      note: "fixture cannot proceed"
    }

    params =
      if release?,
        do:
          Map.merge(params, %{
            release_fact_kind: "dependency-ready",
            release_fact_scope: "A",
            release_fact_principal_ref: "user:owner-a"
          }),
        else: params

    Assignments.__handle__(db, "attest", %{
      verb: "attest",
      origin: "agent:holder",
      principal: {:session, "holder"},
      session_key: nil,
      params: params
    })
  end

  defp policy(name) do
    """
    [[policy]]
    name = "#{name}"
    purpose = "wait-verification-admission"
    when = [
      { fact = "verifier.open", op = "eq", value = true },
      { fact = "verifier.holder_is_other", op = "eq", value = true },
    ]
    verification = { trigger = "registration", terminal = "bound-verdict-or-obligation-terminal", fallback = "wake-due-at" }
    """
  end

  defp running_turn(db, session_key) do
    {:ok, _seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: "msg-#{System.unique_integer([:positive])}",
        origin: "agent:fixture",
        prompt: "originating turn"
      })

    {:ok, turn} = Ledger.claim_next(db, session_key, "fixture")
    turn
  end

  defp attest(db, assignment_id, session_key, kind, verdict_kind \\ nil, wait_id \\ nil) do
    Assignments.__handle__(db, "attest", %{
      principal: {:session, session_key},
      origin: "session:#{session_key}",
      params: %{
        assignment_id: assignment_id,
        kind: kind,
        verdict_kind: verdict_kind,
        wait_id: wait_id,
        note: "fixture evidence"
      }
    })
  end

  defp assignment(db, id, holder, work_item_id \\ nil, reviews_assignment_id \\ nil) do
    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,workItemId,reviewsAssignmentId) VALUES(?1,?2,?3,'owner-a',1,?4,?5)",
        [id, id, holder, work_item_id, reviews_assignment_id]
      )

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO assignment_effects(assignmentId,effectKind) VALUES(?1,'coordination')",
        [id]
      )
  end

  defp work_item(db, id) do
    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO work_items(id,title,ownerUserId,state,createdByUser,createdAt) VALUES(?1,?1,'owner-a','open','owner-a',1)",
        [id]
      )
  end

  defp delivery_fun(db, registry, lane) do
    fn wake ->
      Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
        db: db,
        wake_id: wake.wake_id,
        sender: wake.origin,
        target_gate: if(wake.target_gate == 0, do: nil, else: wake),
        fire_wake_in_txn: wake.origin == "process:tightbeam",
        conn_registry: registry,
        lane_manager: lane
      )
    end
  end

  defp supervision_counts(db, assignment_id) do
    {:ok, [[entitlements, sidecars]]} =
      DB.query(
        db,
        """
        SELECT
          (SELECT COUNT(*) FROM supervision_entitlements WHERE assignmentId=?1),
          (SELECT COUNT(*) FROM supervision_liveness_sidecar WHERE assignmentId=?1)
        """,
        [assignment_id]
      )

    {entitlements, sidecars}
  end

  defp session(db, key, owner) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      kind: if(key == Org.personal_session_key(owner), do: "main", else: "custom"),
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable"),
      host: "testhost"
    })
  end

  defp wake_count(db) do
    {:ok, [[count]]} = DB.query(db, "SELECT COUNT(*) FROM wakes")
    count
  end

  defp attest_count(db, assignment_id) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM attests WHERE assignmentId=?1", [assignment_id])

    count
  end

  defp turn_count(db, wake_id) do
    {:ok, [[count]]} =
      DB.query(
        db,
        """
        SELECT COUNT(DISTINCT t.seq) FROM turns t
        WHERE t.wakeId=?1 OR t.wakeId IN (
          SELECT b.deliveryWakeId
          FROM notice_batch_members m
          JOIN notice_batches b ON b.batchId=m.batchId
          WHERE m.sourceWakeId=?1 AND b.deliveryWakeId IS NOT NULL
        )
        """,
        [wake_id]
      )

    count
  end

  defp drain_queued_turns(db, session_key) do
    case Ledger.claim_next(db, session_key, "fixture") do
      {:ok, turn} ->
        assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
        drain_queued_turns(db, session_key)

      :none ->
        :ok
    end
  end

  defp receive_wake_fired(hub, wake_id, state, attempts \\ 12)

  defp receive_wake_fired(_hub, _wake_id, _state, 0) do
    flunk("did not receive the expected wake event")
  end

  defp receive_wake_fired(hub, wake_id, state, attempts) do
    assert_receive {:firehose_notice, %{"class" => "wake.fired", "payload" => payload}}
    Tightbeam.Firehose.Hub.delivered(hub, self())

    if payload["wakeId"] == wake_id and payload["state"] == state do
      payload
    else
      receive_wake_fired(hub, wake_id, state, attempts - 1)
    end
  end

  defp turn_rows_for_source(db, wake_id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT sessionKey, assignmentId, jobRef, status, prompt FROM turns WHERE wakeId=?1
        UNION ALL
        SELECT t.sessionKey, t.assignmentId, t.jobRef, t.status, t.prompt
        FROM notice_batch_members m
        JOIN notice_batches b ON b.batchId=m.batchId
        JOIN turns t ON t.wakeId=b.deliveryWakeId
        WHERE m.sourceWakeId=?1
        """,
        [wake_id]
      )

    rows
  end

  defp delivery_prompts_for_source(db, wake_id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT prompt FROM turns WHERE wakeId=?1
        UNION ALL
        SELECT t.prompt
        FROM notice_batch_members m
        JOIN notice_batches b ON b.batchId=m.batchId
        JOIN turns t ON t.wakeId=b.deliveryWakeId
        WHERE m.sourceWakeId=?1
        """,
        [wake_id]
      )

    Enum.map(rows, fn [prompt] -> prompt end)
  end

  defp artifact_predicate(producer_id, expected_hash, reviewed?, resolver_id \\ nil) do
    resolver_id = resolver_id || producer_id

    artifact_binding =
      %{"producedByAssignmentId" => producer_id}
      |> then(fn binding ->
        if is_binary(expected_hash),
          do: Map.put(binding, "contentSha256", expected_hash),
          else: binding
      end)

    conditions =
      [%{"fact" => "artifact.present", "op" => "eq", "value" => true}]
      |> then(fn conditions ->
        if is_binary(expected_hash) do
          conditions ++
            [%{"fact" => "artifact.content_sha256", "op" => "eq", "value" => expected_hash}]
        else
          conditions
        end
      end)
      |> then(fn conditions ->
        if reviewed? do
          conditions ++
            [
              %{
                "fact" => "review.qualifying_verdict_kinds",
                "op" => "in",
                "value" => ["reviewed-clean"]
              }
            ]
        else
          conditions
        end
      end)

    %{
      "conditions" => conditions,
      "bindings" => %{"artifact" => artifact_binding},
      "resolverRef" => %{"kind" => "assignment", "id" => resolver_id},
      "necessity" => "The producer and its exact reviewed revision are required.",
      "verificationRef" => %{"kind" => "assignment", "id" => "V"}
    }
  end

  defp decision_predicate(request_id, expected_status) do
    %{
      "conditions" => [
        %{"fact" => "decision_request.status", "op" => "eq", "value" => expected_status}
      ],
      "bindings" => %{"decisionRequestId" => request_id},
      "resolverRef" => %{"kind" => "decision_request", "id" => request_id},
      "necessity" => "The named decision must reach the requested disposition.",
      "verificationRef" => %{"kind" => "assignment", "id" => "V"}
    }
  end

  defp condition_fact_predicate(kind, scope, asserted_cursor) do
    %{
      "conditions" => [
        %{"fact" => "condition_fact.matches", "op" => "eq", "value" => true}
      ],
      "bindings" => %{
        "conditionKind" => kind,
        "conditionScope" => scope,
        "conditionAfterId" => asserted_cursor
      },
      "resolverRef" => %{"kind" => "assignment", "id" => "R"},
      "necessity" => "Only a new owner-scoped condition fact satisfies this dependency.",
      "verificationRef" => %{"kind" => "assignment", "id" => "V"}
    }
  end

  defp default_decision_predicate(request_id) do
    predicate = decision_predicate(request_id, "ruled")

    put_in(predicate, ["conditions"], [
      %{
        "fact" => "decision_request.status",
        "op" => "in",
        "value" => ~w(ruled consumed withdrawn superseded)
      }
    ])
  end

  defp work_item_predicate(work_item_id, expected_state, resolver_id) do
    %{
      "conditions" => [
        %{"fact" => "work_item.state", "op" => "eq", "value" => expected_state}
      ],
      "bindings" => %{"workItemId" => work_item_id},
      "resolverRef" => %{"kind" => "assignment", "id" => resolver_id},
      "necessity" => "The work item disposition decides the continuation.",
      "verificationRef" => %{"kind" => "assignment", "id" => "V"}
    }
  end

  defp default_work_item_predicate(work_item_id, resolver_id) do
    predicate = work_item_predicate(work_item_id, "closed", resolver_id)

    put_in(predicate, ["conditions"], [
      %{
        "fact" => "work_item.state",
        "op" => "in",
        "value" => ~w(closed failed iceboxed)
      }
    ])
  end

  defp record_artifact(db, producer_id, hash) do
    Artifacts.record(db, %{
      principal: {:session, "resolver"},
      session_key: "resolver",
      params: %{
        kind: "report",
        title: "candidate #{producer_id}",
        origin_path: "/tmp/#{producer_id}",
        work_item_id: "wi-output",
        produced_by_assignment_id: producer_id,
        content_sha256: hash
      }
    })
  end

  defp review_verdict(db, review_id, artifact, verdict_kind) do
    Assignments.__handle__(db, "attest", %{
      principal: {:session, "verifier"},
      origin: "session:verifier",
      params: %{
        assignment_id: review_id,
        kind: "verdict",
        verdict_kind: verdict_kind,
        artifact_id: artifact.artifact_id,
        content_sha256: artifact.content_sha256,
        note: "revision verdict"
      }
    })
  end

  defp revoke(db, assignment_id) do
    Assignments.__handle__(db, "revoke-assignment", %{
      verb: "revoke-assignment",
      principal: {:user, "owner-a"},
      origin: "user:owner-a",
      params: %{assignment_id: assignment_id, reason: "fixture resolver disposition"}
    })
  end

  defp operator_ask(db, question, supersedes \\ nil) do
    Escalation.operator_ask(db, %{
      principal: {:session, "holder"},
      session_key: "holder",
      origin: "agent:holder-role",
      params:
        Tightbeam.TestSupport.OperatorAskFixture.link(db, "holder", %{
          question: question,
          options: [%{label: "continue"}, %{label: "stop"}],
          supersedes: supersedes
        })
    })
  end

  defp operator_withdraw(db, request_id) do
    Escalation.operator_withdraw(db, %{
      principal: {:session, "holder"},
      session_key: "holder",
      origin: "agent:holder-role",
      params: %{request: request_id, reason: "fixture withdrawal"}
    })
  end

  defp dispose_work_item(db, verb, work_item_id) do
    WorkItems.__handle__(db, verb, %{
      verb: verb,
      principal: {:user, "owner-a"},
      origin: "user:owner-a",
      params: %{work_item_id: work_item_id, reason: "fixture disposition"}
    })
  end

  defp current_work_item_state(db, work_item_id) do
    {:ok, [[state]]} = DB.query(db, "SELECT state FROM work_items WHERE id=?1", [work_item_id])
    state
  end

  defp due_after, do: System.system_time(:millisecond) + 60_000

  # The defining module and the installed handler, rebuilt with new checksums.
  defp later_builds!(module, path) do
    Tightbeam.FollowUpReplay.later_build!(module, Tightbeam.FollowUpReplay.source_path(path))

    Tightbeam.FollowUpReplay.later_build!(
      Tightbeam.Recognition.RowCommitEffects,
      Tightbeam.FollowUpReplay.source_path("lib/tightbeam/recognition/row_commit_effects.ex")
    )
  end

  # Both rows due once, then one worker pass per row; a failed row keeps the
  # backoff its failure set.
  defp replay_passes(db) do
    retry = :sys.get_state(GenServer.whereis(db)).retry
    :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0 AND attempts=0")

    ExUnit.CaptureLog.capture_log(fn ->
      for _pass <- 1..2 do
        send(retry, :retry)
        :sys.get_state(retry, 30_000)
      end
    end)
  end

  defp assert_closure_refused(db, payload) do
    assert [[1, ^payload, 1, 0]] = Tightbeam.FollowUpReplay.pending(db)

    assert {:ok, [["recognition", "build-changed"]]} =
             DB.query(db, "SELECT errorClass,errorCode FROM pending_recognition_failures")
  end

  # Make every pending follow-up due, as if its backoff had passed, then give
  # the worker one pass per row.
  defp due_now_passes(db) do
    retry = :sys.get_state(GenServer.whereis(db)).retry
    :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0")

    ExUnit.CaptureLog.capture_log(fn ->
      for _pass <- 1..2 do
        send(retry, :retry)
        :sys.get_state(retry, 30_000)
      end
    end)
  end

  # Observe the row-commit reactions: each transition the installed rule
  # runtime is asked to evaluate is reported to the test before it runs.
  # Returns a function draining those reported for one attest.
  defp spy_row_commit_reactions do
    test = self()
    key = Tightbeam.RuleRuntime
    installed = :persistent_term.get(key)
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.put(key, installed) end)

    :persistent_term.put(key, %{
      installed
      | row_commit_effects: fn txn, transitions ->
          for transition <- List.wrap(transitions), do: send(test, {:row_commit, transition})
          installed.row_commit_effects.(txn, transitions)
        end
    })

    fn row_id -> drain_row_commits(row_id, []) end
  end

  defp drain_row_commits(row_id, acc) do
    receive do
      {:row_commit, %{domain: "attest", row_id: ^row_id} = transition} ->
        drain_row_commits(row_id, [transition | acc])

      {:row_commit, _other} ->
        drain_row_commits(row_id, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end
end
