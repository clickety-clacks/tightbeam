defmodule Tightbeam.EscalationTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  alias Tightbeam.{
    ConditionFacts,
    ConnRegistry,
    DB,
    Devices,
    Escalation,
    EventLog,
    Gateway,
    Ledger,
    NoticeBatcher,
    Org,
    Projection,
    Wakes
  }

  defmodule LaneDoorbell do
    use GenServer

    def start_link(parent),
      do: GenServer.start_link(__MODULE__, parent, name: Tightbeam.LaneManager)

    def init(parent), do: {:ok, parent}

    def handle_call({:ensure_lane, session_key}, _from, parent) do
      send(parent, {:lane_nudged, session_key})
      {:reply, :ok, parent}
    end
  end

  # Operator asks must name their product and the work they serve; tests that
  # are not about attribution file against this fixture work item.
  @fixture_work_item "wi-escalation-fixture"
  @fixture_project "Fixture product"

  setup do
    db = :"escalation_db_#{System.unique_integer([:positive])}"
    scheduler = :"escalation_scheduler_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = ensure_all_schemas(db)

    raiser = session(db, "raiser", "flynn")
    insert_work_item!(db, @fixture_work_item, "flynn")

    _admin_device =
      Devices.pair(db, %{
        device_id: "admin-device",
        claimed_name: "flynn",
        platform: nil,
        model: nil
      })

    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({LaneDoorbell, self()})

    start_supervised!(
      {Wakes, db: db, name: scheduler, tick_ms: 60_000, deliver: fn _wake -> :ok end}
    )

    %{db: db, scheduler: scheduler, raiser: raiser}
  end

  test "non-owner operator ruling proceeds with owner warning", ctx do
    request = Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "Choose?"}))
    call = owner_operator_rule(request.id, %{decision: "accept"})
    call = %{call | origin: "user:other", principal: {:user, "other"}}

    ruled = Escalation.operator_rule(ctx.db, call)
    assert ruled.status == "ruled"
    assert ruled.warning =~ "user:other ruled a request owned by flynn"
  end

  test "filing records one attributable fact and operator and statute openings do not relay to Main",
       ctx do
    operator_call = operator_call(ctx.raiser, %{question: "Choose the next step?"})

    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER reject_filing_fact BEFORE INSERT ON condition_facts
      WHEN NEW.kind='decision-request-filed'
      BEGIN SELECT RAISE(ABORT, 'filing fact unavailable'); END
      """)

    assert_raise MatchError, fn -> Escalation.operator_ask(ctx.db, operator_call) end
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM decision_requests")
    :ok = DB.execute(ctx.db, "DROP TRIGGER reject_filing_fact")

    operator = Escalation.operator_ask(ctx.db, operator_call)
    assert operator.id == Escalation.operator_ask(ctx.db, operator_call).id

    {:decision_pending, statute_id} =
      open(ctx, call(ctx.raiser, %{kind: "completion"}), statute())

    {:decision_pending, ^statute_id} =
      open(ctx, call(ctx.raiser, %{kind: "completion"}), statute())

    for {request_id, cause} <- [{operator.id, "operator-ask"}, {statute_id, "statute-escalation"}] do
      assert {:ok,
              [["decision-request-filed", ^request_id, "process:tightbeam", "flynn", encoded]]} =
               DB.query(
                 ctx.db,
                 "SELECT kind,scope,origin,ownerUserId,payload FROM condition_facts WHERE kind='decision-request-filed' AND scope=?1",
                 [request_id]
               )

      assert %{
               "requestId" => ^request_id,
               "cause" => ^cause,
               "addressedPrincipal" => "user:flynn",
               "creatingPrincipal" => "agent:raiser"
             } =
               JSON.decode!(encoded)
    end

    # The operator request keeps main's deadline-lapse reminder; neither opening
    # relays a notice to Main.
    assert [%{session_key: main_key, target_gate: 0} = deadline_wake] = notification_wakes(ctx)
    assert main_key == Org.personal_session_key("flynn")
    assert deadline_wake.due_at == operator.deadline_at

    asked = session(ctx.db, "asked", "flynn")

    agent =
      Escalation.ask(
        ctx.db,
        agent_call(ctx.raiser, %{question: "Can you advise?"}, %{session_key: asked.session_key})
      )

    assert {:ok, [[encoded]]} =
             DB.query(
               ctx.db,
               "SELECT payload FROM condition_facts WHERE kind='decision-request-filed' AND scope=?1",
               [agent.id]
             )

    assert %{"requestId" => request_id, "cause" => "ask", "addressedPrincipal" => addressed} =
             JSON.decode!(encoded)

    assert request_id == agent.id
    assert addressed == "session:" <> asked.session_key
    assert [_deadline_wake, %{session_key: asked_session}] = notification_wakes(ctx)
    assert asked_session == asked.session_key
  end

  test "resolve exposes all four shapes without mutating, and consume wins once", ctx do
    call = call(ctx.raiser, %{assignment_id: "a1", kind: "completion"})
    statute = statute()

    assert {:needs_request, nil} = Escalation.resolve(ctx.db, call, statute)
    {:decision_pending, id} = open(ctx, call, statute)
    assert {:needs_request, ^id} = Escalation.resolve(ctx.db, call, statute)

    assert %{status: "ruled"} =
             Escalation.rule(ctx.db, rule_call(id, "allow"),
               authorized: true,
               scheduler: ctx.scheduler
             )

    assert {:allow, ^id} = Escalation.resolve(ctx.db, call, statute)
    assert request(ctx, id).status == "ruled"
    assert Escalation.consume(ctx.db, id)
    refute Escalation.consume(ctx.db, id)
    assert {:needs_request, nil} = Escalation.resolve(ctx.db, call, statute)

    reruled =
      Escalation.rule(ctx.db, rule_call(id, "allow"),
        authorized: true,
        scheduler: ctx.scheduler
      )

    assert reruled.status == "consumed"
    assert reruled.decision == "allow"

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "decision_request_ruled" and event.subject == id
           end) == 1

    {:decision_pending, denied_id} = open(ctx, call, statute)
    Escalation.rule(ctx.db, rule_call(denied_id, "deny"), authorized: true)
    assert {:deny, %{code: "escalation_denied"}} = Escalation.resolve(ctx.db, call, statute)
  end

  test "a process-only request is owned by the organization admin", ctx do
    process_call = %{
      verb: "attest",
      origin: "process:maintenance",
      principal: {:process, "maintenance"},
      session_key: nil,
      params: %{assignment_id: "process-only", kind: "completion"}
    }

    {:decision_pending, id} = open(ctx, process_call, statute())

    assert %{owner_user_id: "flynn", raiser_id: "process:maintenance", raiser_session_key: nil} =
             request(ctx, id)

    assert notification_wakes(ctx) == []

    assert {:ok, [["decision-request-filed"]]} =
             DB.query(ctx.db, "SELECT kind FROM condition_facts WHERE scope=?1", [id])
  end

  test "a statute with an unavailable source publishes only its known refs", ctx do
    alias Tightbeam.Firehose.Hub

    previous = Application.fetch_env(:tightbeam, :wait_links_enabled)
    Application.put_env(:tightbeam, :wait_links_enabled, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :wait_links_enabled, value)
        :error -> Application.delete_env(:tightbeam, :wait_links_enabled)
      end
    end)

    assignment_id = "a-unavailable-source"
    insert_assignment!(ctx.db, assignment_id, ctx.raiser.session_key, "open")
    start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(Hub, self(), %{
        mode: :filtered,
        db: ctx.db,
        user_id: "flynn",
        principal_kind: :user,
        principal_id: "flynn"
      })

    :ok = Hub.subscribe(Hub, self(), "scoped", %{"classes" => ["decision_request.changed"]})

    call = call(ctx.raiser, %{assignment_id: assignment_id, kind: "completion"})
    opts = Map.put(escalation_ctx(), :source_unavailable, true)
    assert {:decision_pending, id} = Escalation.escalate(ctx.db, call, statute(), opts)
    assert %{context: %{"sourceUnavailable" => true}} = Escalation.raw_by_id(ctx.db, id)

    assert_receive {:firehose_notice,
                    %{
                      "class" => "decision_request.changed",
                      "subscriptionId" => "scoped",
                      "refs" => refs,
                      "payload" => %{"kind" => "statute", "status" => "open"}
                    }}

    assert refs == %{"decisionRequestId" => id, "assignmentId" => assignment_id}
    refute_receive {:firehose_notice, _}
  end

  test "statute open, ruling, and consume publish their committed decision snapshots", ctx do
    alias Tightbeam.Firehose.Hub

    start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(Hub, self(), %{
        mode: :filtered,
        db: ctx.db,
        user_id: "flynn",
        is_admin: true,
        principal_kind: :user,
        principal_id: "flynn"
      })

    :ok = Hub.subscribe(Hub, self(), "g6-decision", %{"classes" => ["decision_request."]})

    call = call(ctx.raiser, %{assignment_id: "a1", kind: "completion"})
    {:decision_pending, id} = open(ctx, call, statute())

    assert_receive {:firehose_notice, opened}
    assert opened["class"] == "decision_request.opened"
    assert opened["schemaVersion"] == 2
    assert opened["resource"] == "decision requests"
    assert opened["refs"] == %{"decisionRequestId" => id}
    assert opened["payload"]["status"] == "open"
    Hub.delivered(Hub, self())

    assert %{status: "ruled"} =
             Escalation.rule(ctx.db, rule_call(id, "allow"),
               authorized: true,
               scheduler: ctx.scheduler
             )

    assert_receive {:firehose_notice, ruled}
    assert ruled["class"] == "decision_request.ruled"
    assert ruled["schemaVersion"] == 2
    assert ruled["resource"] == "decision requests"
    assert ruled["refs"] == %{"decisionRequestId" => id}
    assert ruled["payload"]["status"] == "ruled"
    Hub.delivered(Hub, self())

    :ok = Hub.subscribe(Hub, self(), "scoped", %{"classes" => ["decision_request.changed"]})
    assert Escalation.consume(ctx.db, id)

    assert_receive {:firehose_notice,
                    %{
                      "class" => "decision_request.changed",
                      "subscriptionId" => "scoped",
                      "refs" => %{"decisionRequestId" => ^id},
                      "payload" => %{"status" => "consumed", "sourceVersion" => version}
                    }}

    assert_receive {:firehose_notice, %{"class" => "decision_request.consumed"} = consumed}
    assert consumed["class"] == "decision_request.consumed"
    assert consumed["schemaVersion"] == 2
    assert consumed["resource"] == "decision requests"
    assert consumed["refs"] == %{"decisionRequestId" => id}
    assert consumed["payload"]["status"] == "consumed"
    assert version == consumed["payload"]["rowVersion"]
    assert consumed["payload"]["rowVersion"] > ruled["payload"]["rowVersion"]
    refute Escalation.consume(ctx.db, id)
    refute_receive {:firehose_notice, _}
    assert Escalation.raw_by_id(ctx.db, id).row_schema_revision == 2
    Hub.delivered(Hub, self())
    :ok = Hub.unsubscribe(Hub, self(), "g6-decision")
  end

  test "concurrent nil-branch racers return the one partial-index winner", ctx do
    call = call(ctx.raiser, %{assignment_id: "a-race", kind: "completion"})
    parent = self()

    tasks =
      for _ <- 1..8 do
        Task.async(fn ->
          send(parent, :started)
          Escalation.escalate(ctx.db, call, statute(), escalation_ctx())
        end)
      end

    for _ <- 1..8, do: assert_receive(:started)
    ids = tasks |> Task.await_many() |> Enum.map(fn {:decision_pending, id} -> id end)
    assert [_] = Enum.uniq(ids)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_requests WHERE status = 'open'")

    assert Enum.count(EventLog.lifecycle_events(ctx.db), &(&1.kind == "decision_request_opened")) ==
             1

    id = hd(ids)

    assert {:decision_pending, ^id} =
             Escalation.escalate(ctx.db, call, statute(), Map.put(escalation_ctx(), :dr_id, id))
  end

  test "statute filing leaves no automatic owner opening notice even when Main exists", ctx do
    call = call(ctx.raiser, %{assignment_id: "a-delivery", kind: "completion"})
    owner_session = Org.personal_session_key("flynn")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM sessions WHERE sessionKey=?1", [owner_session])

    Org.create(ctx.db, %{
      session_key: owner_session,
      display_name: "Owner Main",
      kind: "main",
      owner_user_id: "flynn",
      origin: "user:flynn",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    {:decision_pending, id} = Escalation.escalate(ctx.db, call, statute(), escalation_ctx())
    assert request(ctx, id).status == "open"
    assert notification_wakes(ctx) == []

    assert {:ok, [["decision-request-filed"]]} =
             DB.query(ctx.db, "SELECT kind FROM condition_facts WHERE scope=?1", [id])

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    assert {:decision_pending, ^id} =
             Escalation.escalate(
               ctx.db,
               call,
               statute(),
               Map.put(escalation_ctx(), :dr_id, id)
             )

    assert notification_wakes(ctx) == []

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM condition_facts WHERE scope=?1", [id])

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")
  end

  test "an operator ruling condition notice stays an editable source while its recipient is busy",
       ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "route ruling?"}))

    # The request's separate owner notice is unrelated to the raiser lane.
    _owner_notice_carriers = NoticeBatcher.recover(ctx.db)

    {:appended, queued_message} =
      Projection.append(ctx.db, %{
        session_key: ctx.raiser.session_key,
        role: "user",
        content: "already queued work",
        sender: "session:raiser"
      })

    {:ok, busy_turn} =
      Ledger.enqueue(ctx.db, %{
        session_key: ctx.raiser.session_key,
        message_id: queued_message.id,
        origin: "session:raiser",
        prompt: "already queued work"
      })

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.raiser.session_key,
        origin: "agent:raiser",
        creator_session_key: ctx.raiser.session_key,
        prompt: "re-read the ruling",
        due_at: System.system_time(:millisecond) + 60_000,
        condition_kind: "escalation-ruled",
        condition_scope: request.id,
        class: "input-needed",
        target_gate: 0
      })

    ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"}),
        scheduler: ctx.scheduler
      )

    assert is_integer(ruled.ruling_fact_id)

    assert %{state: "pending", fired_by: "condition", fired_at: fired_at} =
             Wakes.get(ctx.db, wake.wake_id)

    assert is_integer(fired_at)
    assert [] == NoticeBatcher.recover(ctx.db)

    assert {:ok, [[^busy_turn]]} =
             DB.query(
               ctx.db,
               "SELECT seq FROM turns WHERE sessionKey=?1 AND status='queued'",
               [ctx.raiser.session_key]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT sourceWakeId FROM notice_batch_members WHERE sourceWakeId=?1",
               [wake.wake_id]
             )

    assert {:ok, busy} = Ledger.claim_next(ctx.db, ctx.raiser.session_key, "route-test")
    assert busy.seq == busy_turn
    assert :ok = Ledger.finish(ctx.db, busy.seq, "delivered", nil, owner_lease: busy.owner_lease)

    assert [carrier_id] = NoticeBatcher.recover(ctx.db)

    assert [
             %{class: "input-needed", wake_id: source_wake_id},
             %{class: "fyi", wake_id: ruling_notice_wake_id}
           ] = NoticeBatcher.carrier_members(ctx.db, carrier_id)

    assert source_wake_id == wake.wake_id
    refute ruling_notice_wake_id == source_wake_id
    # The source stayed editable while busy; readiness now committed its one
    # actual carrier turn, so both included sources truthfully become fired.
    for source_id <- [source_wake_id, ruling_notice_wake_id] do
      assert Wakes.get(ctx.db, source_id).state == "fired"

      assert [
               %{
                 delivery_wake_id: ^carrier_id,
                 member_state: "included",
                 batch_state: "delivered"
               }
             ] =
               NoticeBatcher.source_refs(ctx.db, source_id)
    end

    assert Wakes.get(ctx.db, wake.wake_id).prompt == "re-read the ruling"
    assert Wakes.get(ctx.db, carrier_id).state == "fired"

    assert {:ok, [[content]]} =
             DB.query(
               ctx.db,
               "SELECT m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert content =~ wake.wake_id
    assert content =~ "[woke: fact escalation-ruled/#{request.id}]"
    assert content =~ wake.prompt
    assert turn_count(ctx.db, carrier_id) == 1

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

    assert {:ok, before_turns} = DB.query(ctx.db, "SELECT * FROM turns ORDER BY seq")
    assert [] == NoticeBatcher.recover(ctx.db)
    assert {:ok, ^before_turns} = DB.query(ctx.db, "SELECT * FROM turns ORDER BY seq")
  end

  test "digest drops note and idempotency key but changes for effect-bearing params", ctx do
    base = call(ctx.raiser, %{assignment_id: "a2", kind: "completion"})

    reissue =
      call(ctx.raiser, %{
        assignment_id: "a2",
        kind: "completion",
        note: "annotation",
        idempotency_key: "wire-2"
      })

    assert Escalation.digest(base) == Escalation.digest(reissue)

    refute Escalation.digest(base) ==
             Escalation.digest(call(ctx.raiser, %{assignment_id: "a2", kind: "progress"}))
  end

  test "request deadlines use the configured escalation decision interval", ctx do
    previous = Application.get_env(:tightbeam, :escalation_decision_deadline_ms)
    Application.put_env(:tightbeam, :escalation_decision_deadline_ms, 12_345)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :escalation_decision_deadline_ms),
        else: Application.put_env(:tightbeam, :escalation_decision_deadline_ms, previous)
    end)

    before_open = System.system_time(:millisecond)
    {:decision_pending, id} = open(ctx, call(ctx.raiser, %{assignment_id: "deadline"}), statute())
    after_open = System.system_time(:millisecond)

    deadline_at = request(ctx, id).deadline_at
    assert deadline_at >= before_open + 12_345
    assert deadline_at <= after_open + 12_345
  end

  test "rule uses admin axis, closed decisions, idempotent re-rule, and wakes on its reserved fact",
       ctx do
    call = call(ctx.raiser, %{assignment_id: "a3", kind: "completion"})
    {:decision_pending, id} = open(ctx, call, statute())

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.raiser.session_key,
        origin: "agent:raiser",
        prompt: "re-adjudicate",
        due_at: System.system_time(:millisecond) + 60_000,
        condition_kind: "escalation-ruled",
        condition_scope: id,
        creator_session_key: ctx.raiser.session_key
      })

    scheduler = start_gateway_scheduler(ctx)
    handlers = Gateway.handlers(%{db: ctx.db, wake_scheduler: scheduler})

    process_rule = %{
      origin: "process:cron",
      principal: {:process, "cron"},
      params: %{request_id: id, decision: "allow"}
    }

    assert %{code: "invalid_decision"} =
             handlers["rule"].(%{
               origin: "user:flynn",
               principal: {:user, "flynn"},
               params: %{request_id: id, decision: "later"}
             })

    ruled = handlers["rule"].(process_rule)
    assert ruled.ruled_by == "process:cron"
    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(scheduler)
    assert ruled.status == "ruled"
    assert Wakes.get(ctx.db, wake.wake_id).state == "fired"

    assert [%{delivery_wake_id: _carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, wake.wake_id)

    assert_receive {:lane_nudged, _}

    assert handlers["rule"].(process_rule).ruling_fact_id == ruled.ruling_fact_id

    assert %{code: "not_open"} =
             handlers["rule"].(put_in(process_rule, [:params, :decision], "deny"))

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM condition_facts WHERE kind = 'escalation-ruled' AND scope = ?1 AND origin = 'process:tightbeam'",
               [id]
             )

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "decision_request_ruled" and event.subject == id
           end) == 1
  end

  test "request waiver resolves all opens, live waiver allows, and revoke is prospective", ctx do
    statute = statute()
    first_call = call(ctx.raiser, %{assignment_id: "a4", kind: "completion"})
    second_call = call(ctx.raiser, %{assignment_id: "a4", kind: "progress"})
    {:decision_pending, first} = open(ctx, first_call, statute)
    {:decision_pending, second} = open(ctx, second_call, statute)

    first_wake = ruling_wake(ctx, first)
    second_wake = ruling_wake(ctx, second)

    waiver =
      Escalation.waive(
        ctx.db,
        %{origin: "user:flynn", principal: {:user, "flynn"}, params: %{request_id: first}},
        authorized: true,
        scheduler: ctx.scheduler
      )

    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(ctx.scheduler)

    assert request(ctx, first).decision == "waived"
    assert request(ctx, second).decision == "waived"
    # The eager path fires per filed fact (wake-on-fact-v1 §candidate query:
    # `f.id = :factId`), and waive nudges once per ruling fact — so BOTH
    # ruling wakes fire eagerly. (The old latest-fact-only pending state was
    # an artifact of the broadcast MAX(id) approximation.)
    assert Wakes.get(ctx.db, second_wake.wake_id).state == "fired"
    assert Wakes.get(ctx.db, first_wake.wake_id).state == "fired"

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert Wakes.get(ctx.db, first_wake.wake_id).state == "fired"
    assert :allow = Escalation.resolve(ctx.db, first_call, statute)

    assert %{revoked_at: revoked_at} =
             Escalation.revoke_waiver(
               ctx.db,
               %{
                 origin: "user:flynn",
                 principal: {:user, "flynn"},
                 params: %{waiver_id: waiver.id}
               },
               authorized: true
             )

    assert is_integer(revoked_at)
    assert {:needs_request, nil} = Escalation.resolve(ctx.db, first_call, statute)
    assert request(ctx, first).decision == "waived"

    {:decision_pending, fresh} = open(ctx, first_call, statute)
    refute fresh in [first, second]
  end

  test "a retired session raiser's unswept waiver is not consulted", ctx do
    call = call(ctx.raiser, %{assignment_id: "a-retired-waiver", kind: "completion"})
    {:decision_pending, id} = open(ctx, call, statute())

    Escalation.waive(
      ctx.db,
      %{origin: "user:flynn", principal: {:user, "flynn"}, params: %{request_id: id}},
      authorized: true
    )

    assert :allow = Escalation.resolve(ctx.db, call, statute())

    Org.retire(ctx.db, ctx.raiser.session_key, "user:flynn", 1_000)

    assert {:needs_request, nil} = Escalation.resolve(ctx.db, call, statute())

    assert {:ok, [[nil]]} =
             DB.query(
               ctx.db,
               "SELECT revokedAt FROM escalation_waivers WHERE raiserId = ?1",
               ["session:" <> ctx.raiser.session_key]
             )
  end

  # A withdrawal's closure takes its transition from the commit's result.
  # Stored as data, the same transitions are recorded in the commit and replay
  # under a later build; the closure row from the same site does not.
  test "a withdrawal stopped after commit replays its transitions under a later build", ctx do
    import ExUnit.CaptureLog
    alias Tightbeam.FollowUpReplay
    alias Tightbeam.Recognition.{RowCommitEffects, TransitionCodec}

    withdraw = fn server, id ->
      Escalation.withdraw(server, %{
        origin: "user:flynn",
        principal: {:user, "flynn"},
        params: %{request_id: id, reason: "no"}
      })
    end

    {:decision_pending, data_id} =
      open(ctx, call(ctx.raiser, %{assignment_id: "a-data", kind: "completion"}), statute())

    {:decision_pending, closure_id} =
      open(ctx, call(ctx.raiser, %{assignment_id: "a-closure", kind: "completion"}), statute())

    {:ok, _} = DB.query(ctx.db, "DELETE FROM pending_recognition")

    FollowUpReplay.data_rows!(true)
    proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :data_withdraw)

    {%{status: "withdrawn"}, _log} = with_log(fn -> withdraw.(proxy, data_id) end)

    assert [[2, payload, 0, 0]] = FollowUpReplay.pending(ctx.db)

    assert %{"kind" => "row-commit-effects", "facts" => %{"transitions" => encoded}} =
             JSON.decode!(payload)

    refute payload =~ "Elixir."

    FollowUpReplay.data_rows!(false)
    closure_proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :closure_withdraw)

    {%{status: "withdrawn"}, _log} = with_log(fn -> withdraw.(closure_proxy, closure_id) end)

    {:ok, [[closure_payload]]} =
      DB.query(ctx.db, "SELECT payload FROM pending_recognition WHERE version=1")

    md5 = Escalation.module_info(:md5)

    assert {Escalation, ^md5, callback, {%{status: "withdrawn"}, transition}, recorded, false} =
             :erlang.binary_to_term(closure_payload)

    assert :erlang.fun_info(callback, :module) == {:module, Escalation}

    # The data row holds the transitions the closure runs, in its order: the
    # one from the result, then the commit's own. Only the request differs.
    closure_transitions = List.wrap(transition) ++ recorded
    data_transitions = TransitionCodec.decode!(encoded)
    assert closure_transitions != []
    shape = fn transitions -> Enum.map(transitions, &{&1.verb, &1.domain}) end
    assert shape.(data_transitions) == shape.(closure_transitions)
    assert Enum.any?(data_transitions, &(&1.row_id == data_id))
    assert Enum.any?(closure_transitions, &(&1.row_id == closure_id))

    FollowUpReplay.later_build!(Escalation, FollowUpReplay.source_path("lib/tightbeam/escalation.ex"))

    FollowUpReplay.later_build!(
      RowCommitEffects,
      FollowUpReplay.source_path("lib/tightbeam/recognition/row_commit_effects.ex")
    )

    capture_log(fn -> FollowUpReplay.retry_now(ctx.db) end)

    # The data row settled; the closure row is refused and still owed.
    assert [[1, ^closure_payload, attempts, 0]] = FollowUpReplay.pending(ctx.db)
    assert attempts >= 1
  end

  test "any caller may withdraw a request and retirement sweeps requests and waivers", ctx do
    call = call(ctx.raiser, %{assignment_id: "a5", kind: "completion"})
    {:decision_pending, id} = open(ctx, call, statute())

    assert %{status: "withdrawn", withdrawn_reason: "no"} =
             Escalation.withdraw(ctx.db, %{
               origin: "user:flynn",
               principal: {:user, "flynn"},
               params: %{request_id: id, reason: "no"}
             })

    {:decision_pending, fresh} = open(ctx, call, statute())

    waiver =
      Escalation.waive(
        ctx.db,
        %{
          origin: "user:flynn",
          principal: {:user, "flynn"},
          params: %{session_key: ctx.raiser.session_key, statute_name: "review"}
        },
        authorized: true
      )

    :ok = Escalation.withdraw_for_retired(ctx.db, ctx.raiser.session_key)
    assert request(ctx, fresh).withdrawn_reason == "raiser-retired"

    assert {:ok, [["process:tightbeam"]]} =
             DB.query(ctx.db, "SELECT revokedBy FROM escalation_waivers WHERE id = ?1", [
               waiver.id
             ])
  end

  test "terminal requests keep event reports without recreating retired opening notices", ctx do
    owner_session = Org.personal_session_key("flynn")

    Org.create(ctx.db, %{
      session_key: owner_session,
      display_name: "Owner Main",
      kind: "main",
      owner_user_id: "flynn",
      origin: "user:flynn",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    busy_turn = start_busy_turn(ctx.db, owner_session)
    call = call(ctx.raiser, %{assignment_id: "a-notice-clear", kind: "completion"})
    {:decision_pending, withdrawn_id} = open(ctx, call, statute())
    withdrawn_ref = Wakes.decision_request_notice_ref(withdrawn_id)

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE obligationRef=?1", [withdrawn_ref])

    assert %{status: "withdrawn"} =
             Escalation.withdraw(ctx.db, %{
               origin: "agent:raiser",
               principal: {:session, ctx.raiser.session_key},
               params: %{request_id: withdrawn_id, reason: "changed course"}
             })

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE obligationRef=?1", [withdrawn_ref])

    {:decision_pending, ruled_id} = open(ctx, call, statute())
    ruled_ref = Wakes.decision_request_notice_ref(ruled_id)

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE obligationRef=?1", [ruled_ref])

    _report = ruling_wake(ctx, ruled_id)

    assert %{status: "ruled"} =
             Escalation.rule(ctx.db, rule_call(ruled_id, "allow"),
               authorized: true,
               scheduler: ctx.scheduler
             )

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE obligationRef=?1", [ruled_ref])

    assert {:ok, [[event_state, "escalation-ruled"]]} =
             DB.query(
               ctx.db,
               "SELECT state,conditionKind FROM wakes WHERE conditionScope=?1 AND conditionKind='escalation-ruled'",
               [ruled_id]
             )

    assert event_state in ["pending", "fired"]

    finish_busy_turn(ctx.db, busy_turn)
    assert :ok = Wakes.fire_due(ctx.scheduler)

    assert {:ok, [["fired"]]} =
             DB.query(
               ctx.db,
               "SELECT state FROM wakes WHERE conditionScope=?1 AND conditionKind='escalation-ruled'",
               [ruled_id]
             )

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE obligationRef=?1", [ruled_ref])
  end

  for entry <- [:direct, :ephemeral, :gateway] do
    @tag tmp_dir: true
    test "#{entry} retirement withdraws the request and publishes the startup notice", ctx do
      entry = unquote(entry)
      key = ctx.raiser.session_key
      owner = ctx.raiser.owner_user_id
      %{session_key: observer} = session(ctx.db, "retirement-observer", owner)

      rules_dir = Path.join(ctx.tmp_dir, "identity/rules")
      File.mkdir_p!(rules_dir)

      File.write!(Path.join(rules_dir, "retirement.toml"), """
      [[rule]]
      archetypes = ["*"]
      name = "retirement-withdrawal-notice"
      verb = "retire"
      edges = ["row-commit"]
      effect = "notice"
      text = "record the retired raiser's withdrawal"
      deny_when = [{ fact = "decision_request.status", op = "eq", value = "withdrawn" }]
      [rule.notice]
      target_session = "#{observer}"
      prompt = "Decision withdrawn because its raiser retired"
      """)

      Tightbeam.Rules.load!(ctx.tmp_dir, ["retire"])
      :ok = Wakes.activate_wait_recognition(ctx.db)

      {:decision_pending, id} =
        open(
          ctx,
          call(ctx.raiser, %{assignment_id: "retirement-request", kind: "completion"}),
          statute()
        )

      assert %{status: "open"} = request(ctx, id)

      case entry do
        :direct ->
          assert %{state: "retired"} = Org.retire(ctx.db, key, "user:" <> owner)

        :ephemeral ->
          assert {:ok, _} =
                   DB.transaction(ctx.db, &Tightbeam.Ephemeral.stamp_in_txn(&1, key, observer))

          turn = start_busy_turn(ctx.db, key)
          finish_busy_turn(ctx.db, turn)
          assert %{state: "retired"} = Org.get(ctx.db, key)
          assert %{session_key: ^observer} = Wakes.get(ctx.db, "ephemeral-result:" <> key)

        :gateway ->
          assert %{retired_session_keys: [^key]} =
                   Gateway.handlers(%{db: ctx.db})["retire"].(%{
                     origin: "user:" <> owner,
                     principal: {:user, owner},
                     session_key: key,
                     params: %{}
                   })
      end

      assert %{status: "withdrawn", withdrawn_reason: "raiser-retired"} = request(ctx, id)

      notices = fn ->
        Enum.filter(Wakes.list_pending(ctx.db), fn wake ->
          wake.prompt == "Decision withdrawn because its raiser retired"
        end)
      end

      assert [%{session_key: ^observer} = wake] = notices.()
      :ok = Escalation.recover_retired(ctx.db)
      assert [^wake] = notices.()
    end
  end

  test "boot recovery catches a retired session and read surfaces enforce owner or raiser", ctx do
    call = call(ctx.raiser, %{assignment_id: "a6", kind: "completion"})
    {:decision_pending, id} = open(ctx, call, statute())

    unrelated = %{origin: "user:other", principal: {:user, "other"}, params: %{}}
    assert [] = Escalation.list(ctx.db, unrelated, nil, owner_user_id: "other")
    assert nil == Escalation.get(ctx.db, unrelated, id, owner_user_id: "other")

    assert [%{id: ^id}] = Escalation.list(ctx.db, call, "open")
    assert %{id: ^id, context: %{"verb" => "attest"}} = Escalation.get(ctx.db, call, id)

    # Stage a session retired by a build that did not withdraw its requests.
    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               ctx.raiser.session_key
             ])

    assert request(ctx, id).status == "open"
    :ok = Escalation.recover_retired(ctx.db)
    assert request(ctx, id).status == "withdrawn"
  end

  test "list status filter: 'all' returns every status, each legal status filters to its own",
       ctx do
    {:decision_pending, open_id} =
      open(ctx, call(ctx.raiser, %{assignment_id: "s-open", kind: "completion"}), statute())

    {:decision_pending, ruled_id} =
      open(ctx, call(ctx.raiser, %{assignment_id: "s-ruled", kind: "completion"}), statute())

    Escalation.rule(ctx.db, rule_call(ruled_id, "allow"), authorized: true)

    {:decision_pending, consumed_id} =
      open(ctx, call(ctx.raiser, %{assignment_id: "s-consumed", kind: "completion"}), statute())

    Escalation.rule(ctx.db, rule_call(consumed_id, "allow"), authorized: true)
    assert Escalation.consume(ctx.db, consumed_id)

    all_call = call(ctx.raiser, %{})

    # "all" and nil both mean no status filter — every one of the three rows is visible.
    ids = fn status ->
      ctx.db |> Escalation.list(all_call, status) |> Enum.map(& &1.id) |> Enum.sort()
    end

    assert ids.("all") == Enum.sort([open_id, ruled_id, consumed_id])
    assert ids.(nil) == Enum.sort([open_id, ruled_id, consumed_id])

    # Each concrete status filters to exactly the rows in that status — the regression:
    # before the fix, "all" filtered on the literal 'all' and returned nothing.
    assert ids.("open") == [open_id]
    assert ids.("ruled") == [ruled_id]
    assert ids.("consumed") == [consumed_id]

    # Legal statuses with no matching rows return empty, not an error.
    assert ids.("withdrawn") == []
    assert ids.("superseded") == []
  end

  test "list_status validates the filter: defaults, passthrough, and a named refusal", _ctx do
    assert {:ok, "open"} = Escalation.list_status(nil)
    assert {:ok, "all"} = Escalation.list_status("all")

    for status <- ~w(open ruled consumed withdrawn superseded returned) do
      assert {:ok, ^status} = Escalation.list_status(status)
    end

    assert %{code: "invalid", message: message} = Escalation.list_status("bogus")
    assert message =~ "bogus"
    assert message =~ "open, ruled, consumed, withdrawn, superseded, returned, all"
  end

  test "non-session raisers use the origin domain and option labels resolve to effects", ctx do
    call = %{
      verb: "attest",
      origin: "user:flynn",
      principal: {:user, "flynn"},
      session_key: nil,
      params: %{assignment_id: "a-origin", kind: "completion"}
    }

    {:decision_pending, id} =
      Escalation.escalate(ctx.db, call, statute(), %{
        question: "Choose",
        options: [%{"label" => "ship", "effect" => "allow"}]
      })

    assert %{raiser_id: "user:flynn", raiser_session_key: nil} =
             Escalation.get(ctx.db, call, id)

    assert %{decision: "allow"} =
             Escalation.rule(
               ctx.db,
               %{
                 origin: "user:other-admin",
                 principal: {:user, "other-admin"},
                 params: %{request_id: id, decision: "ship"}
               },
               authorized: true
             )

    assert {:allow, ^id} = Escalation.resolve(ctx.db, call, statute())

    withdraw_call = put_in(call, [:params, :kind], "progress")
    {:decision_pending, withdraw_id} = open(ctx, withdraw_call, statute())

    assert %{status: "withdrawn"} =
             Escalation.withdraw(ctx.db, %{
               origin: "user:other",
               principal: {:user, "other"},
               params: %{request_id: withdraw_id, reason: "changed course"}
             })

    waiver_call = put_in(call, [:params, :kind], "verdict")
    {:decision_pending, waiver_request_id} = open(ctx, waiver_call, statute())

    waiver =
      Escalation.waive(
        ctx.db,
        %{
          origin: "user:other-admin",
          principal: {:user, "other-admin"},
          params: %{request_id: waiver_request_id}
        },
        authorized: true
      )

    :ok = Escalation.withdraw_for_retired(ctx.db, ctx.raiser.session_key)
    assert Escalation.get(ctx.db, call, id).status == "ruled"
    assert :allow = Escalation.resolve(ctx.db, waiver_call, statute())

    assert %{revoked_at: revoked_at} =
             Escalation.revoke_waiver(
               ctx.db,
               %{
                 origin: "user:other-admin",
                 principal: {:user, "other-admin"},
                 params: %{waiver_id: waiver.id}
               },
               authorized: true
             )

    assert is_integer(revoked_at)
  end

  test "decision request options require labels with allow or deny effects", ctx do
    call = call(ctx.raiser, %{assignment_id: "a-options", kind: "completion"})

    assert_raise ArgumentError, "options must contain label and allow|deny effect", fn ->
      Escalation.escalate(ctx.db, call, statute(), %{
        question: "Choose",
        options: [%{"label" => "later", "effect" => "defer"}]
      })
    end

    assert_raise ArgumentError, "options must contain label and allow|deny effect", fn ->
      Escalation.escalate(ctx.db, call, statute(), %{
        question: "Choose",
        options: [%{"effect" => "allow"}]
      })
    end

    {:decision_pending, id} =
      Escalation.escalate(ctx.db, call, statute(), %{
        question: "Choose",
        options: [%{label: "ship", effect: "allow"}, %{label: "stop", effect: "deny"}]
      })

    assert request(ctx, id).options == [
             %{"label" => "ship", "effect" => "allow"},
             %{"label" => "stop", "effect" => "deny"}
           ]
  end

  test "operator ask normalizes, owner-scopes, structurally dedupes, and files one fact",
       ctx do
    before_open = System.system_time(:millisecond)

    call =
      operator_call(ctx.raiser, %{
        question: "  ship window?  ",
        note: "  release train  ",
        options: [%{label: " accept "}, %{"label" => "wait"}],
        deadline: 12_345
      })

    request = Escalation.operator_ask(ctx.db, call)

    assert %{
             kind: "operator",
             status: "open",
             owner_user_id: "flynn",
             raiser_id: "agent:raiser",
             raiser_session_key: raiser_key,
             question: "ship window?",
             options: [%{"label" => "accept"}, %{"label" => "wait"}],
             context: %{"note" => "release train", "supersedes" => nil},
             deadline_wake_id: nil,
             ruled_via_session_key: nil
           } = request

    assert raiser_key == ctx.raiser.session_key
    assert request.deadline_at >= before_open + 12_345

    assert [%{session_key: main_key, target_gate: 0, state: "pending"} = deadline_wake] =
             notification_wakes(ctx)

    assert main_key == Org.personal_session_key("flynn")
    assert deadline_wake.due_at == request.deadline_at
    assert deadline_wake.prompt =~ "Asked by: agent:raiser"
    assert deadline_wake.prompt =~ "ship window?"

    assert {:ok, [["decision-request-filed", encoded]]} =
             DB.query(ctx.db, "SELECT kind,payload FROM condition_facts WHERE scope=?1", [
               request.id
             ])

    assert %{"requestId" => request_id, "addressedPrincipal" => "user:flynn"} =
             JSON.decode!(encoded)

    assert request_id == request.id

    replay =
      operator_call(ctx.raiser, %{
        question: "ship window?",
        note: "release train",
        options: [%{"label" => "accept"}, %{"label" => "wait"}],
        deadline: 99_999
      })

    assert %{id: id, deadline_at: deadline_at} = Escalation.operator_ask(ctx.db, replay)
    assert id == request.id
    assert deadline_at == request.deadline_at
    assert length(notification_wakes(ctx)) == 1

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM condition_facts WHERE scope=?1", [request.id])

    defaulted =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "defaults?"}))

    explicit_defaults =
      Escalation.operator_ask(
        ctx.db,
        operator_call(ctx.raiser, %{
          question: "defaults?",
          options: [%{label: "accept"}, %{label: "dismiss"}]
        })
      )

    assert explicit_defaults.id == defaulted.id

    assert %{code: "invalid"} =
             Escalation.operator_ask(ctx.db, %{
               origin: "user:flynn",
               principal: {:user, "flynn"},
               params: %{question: "not session-filed"}
             })

    assert %{code: "invalid"} =
             Escalation.operator_ask(
               ctx.db,
               operator_call(ctx.raiser, %{question: " ", options: []})
             )

    assert %{code: "invalid"} =
             Escalation.operator_ask(
               ctx.db,
               operator_call(ctx.raiser, %{
                 question: "no statute effects",
                 options: [%{label: "accept", effect: "allow"}]
               })
             )

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "decision_request_opened" and event.subject == request.id
           end) == 1
  end

  test "an unanswered operator deadline notifies Main once and leaves the request open", ctx do
    stop_supervised!(Wakes)

    Org.create(ctx.db, %{
      session_key: Org.personal_session_key("flynn"),
      display_name: "Owner Main",
      kind: "main",
      owner_user_id: "flynn",
      origin: "user:flynn",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_call(ctx.raiser, %{question: "Which release window?", deadline: 10})
      )

    # 0.1.16's filing design sends no opening wake; only the deadline reminder.
    [deadline] = notification_wakes(ctx)
    assert deadline.due_at == request.deadline_at
    assert deadline.state == "pending"
    assert deadline.prompt =~ request.id
    assert deadline.prompt =~ "Asked by: agent:raiser"
    assert deadline.prompt =~ request.question

    Process.sleep(20)
    scheduler = start_gateway_scheduler(ctx)
    assert :ok = Wakes.fire_due(scheduler)

    assert Escalation.raw_by_id(ctx.db, request.id).status == "open"
    assert Wakes.get(ctx.db, deadline.wake_id).state == "fired"

    assert [%{delivery_wake_id: carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, deadline.wake_id)

    assert turn_count(ctx.db, carrier_id) == 1

    assert {:ok, [[content]]} =
             DB.query(
               ctx.db,
               "SELECT m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert content =~ deadline.prompt
    assert :ok = Wakes.fire_due(scheduler)
    assert turn_count(ctx.db, carrier_id) == 1
    assert length(notification_wakes(ctx)) == 1
  end

  test "resolved operator requests retract their pending deadline reminder", ctx do
    stop_supervised!(Wakes)

    ruled = Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "Rule?"}))
    [ruled_deadline] = notification_wakes(ctx)

    assert %{status: "ruled"} =
             Escalation.operator_rule(
               ctx.db,
               owner_operator_rule(ruled.id, %{decision: "accept"})
             )

    assert Wakes.get(ctx.db, ruled_deadline.wake_id).state == "canceled"

    withdrawn =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "Withdraw?"}))

    withdrawn_deadline =
      Enum.find(notification_wakes(ctx), fn wake ->
        String.starts_with?(wake.prompt, "Operator decision #{withdrawn.id} passed")
      end)

    assert withdrawn_deadline

    assert %{status: "withdrawn"} =
             Escalation.operator_withdraw(ctx.db, %{
               origin: "user:flynn",
               principal: {:user, "flynn"},
               params: %{request: withdrawn.id, reason: "resolved"}
             })

    assert Wakes.get(ctx.db, withdrawn_deadline.wake_id).state == "canceled"
  end

  test "operator ask validates the linked assignment in the winning transaction", ctx do
    other = session(ctx.db, "other-holder", "other")
    insert_assignment!(ctx.db, "a-owned", ctx.raiser.session_key, "open")
    insert_assignment!(ctx.db, "a-foreign", other.session_key, "open")
    insert_assignment!(ctx.db, "a-closed", ctx.raiser.session_key, "closed")

    assert %{assignment_id: "a-owned"} =
             Escalation.operator_ask(
               ctx.db,
               operator_call(ctx.raiser, %{question: "owned?", assignment: "a-owned"})
             )

    assert %{code: "not_owner"} =
             Escalation.operator_ask(
               ctx.db,
               operator_call(ctx.raiser, %{question: "foreign?", assignment: "a-foreign"})
             )

    line =
      "FYI: linked assignment a-closed is closed; decide for yourself whether that is acceptable"

    assert %{id: closed_request_id, assignment_id: "a-closed", status: "open", fyi: [^line]} =
             Escalation.operator_ask(
               ctx.db,
               operator_call(ctx.raiser, %{question: "closed?", assignment: "a-closed"})
             )

    # Re-asking the same question returns the open request with its FYI.
    assert %{id: ^closed_request_id, fyi: [^line]} =
             Escalation.operator_ask(
               ctx.db,
               operator_call(ctx.raiser, %{question: "closed?", assignment: "a-closed"})
             )

    reader = %{origin: "user:flynn", principal: {:user, "flynn"}, params: %{}}

    assert %{id: ^closed_request_id, fyi: [^line]} =
             Escalation.get(ctx.db, reader, closed_request_id)

    listed = Escalation.list(ctx.db, reader, "open")
    assert %{fyi: [^line]} = Enum.find(listed, &(&1.id == closed_request_id))
    refute listed |> Enum.find(&(&1.assignment_id == "a-owned")) |> Map.has_key?(:fyi)

    assert %{code: "not_found"} =
             Escalation.operator_ask(
               ctx.db,
               operator_call(ctx.raiser, %{question: "missing?", assignment: "a-missing"})
             )

    assert {:ok, [[2]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_requests WHERE kind='operator'")
  end

  test "withdrawing an open agent request succeeds after its linked assignment closes", ctx do
    insert_assignment!(ctx.db, "a-withdraw-closed", ctx.raiser.session_key, "open")

    :ok =
      DB.execute(
        ctx.db,
        "INSERT INTO assignment_effects (assignmentId,effectKind) VALUES ('a-withdraw-closed','coordination')"
      )

    asked = session(ctx.db, "withdraw-target", "other")

    request =
      Escalation.ask(
        ctx.db,
        agent_call(
          ctx.raiser,
          %{question: "Withdraw after assignment closure?", assignment_id: "a-withdraw-closed"},
          %{verb: "ask", session_key: asked.session_key}
        )
      )

    assert %{assignment: %{id: "a-withdraw-closed", state: "closed", outcome: "completed"}} =
             Tightbeam.Assignments.__handle__(ctx.db, "attest", %{
               verb: "attest",
               origin: "agent:raiser",
               principal: {:session, ctx.raiser.session_key},
               params: %{assignment_id: "a-withdraw-closed", kind: "completion"}
             })

    assert Escalation.raw_by_id(ctx.db, request.id).status == "open"

    assert %{code: "invalid", message: "agent requests use withdraw"} =
             Escalation.operator_withdraw(ctx.db, %{
               origin: "agent:raiser",
               principal: {:session, ctx.raiser.session_key},
               params: %{request: request.id, reason: "no longer needed"}
             })

    assert %{id: withdrawn_id, status: "withdrawn", withdrawn_reason: "no longer needed"} =
             Escalation.withdraw(ctx.db, %{
               origin: "agent:raiser",
               principal: {:session, ctx.raiser.session_key},
               params: %{request_id: request.id, reason: "no longer needed"}
             })

    assert withdrawn_id == request.id
    assert Escalation.raw_by_id(ctx.db, request.id).status == "withdrawn"
  end

  test "ruled operator list and exact reads share the complete terminal projection", ctx do
    {:decision_pending, statute_id} =
      open(ctx, call(ctx.raiser, %{assignment_id: "operator-wrong-kind"}), statute())

    assert %{code: "invalid"} =
             Escalation.operator_rule(
               ctx.db,
               owner_operator_rule(statute_id, %{decision: "allow"})
             )

    direct =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "ship?"}))

    assert %{code: "invalid_decision"} =
             Escalation.operator_rule(
               ctx.db,
               owner_operator_rule(direct.id, %{decision: "later"})
             )

    assert %{code: "invalid"} =
             Escalation.operator_rule(
               ctx.db,
               owner_operator_rule(direct.id, %{decision: "accept", response: "yes"})
             )

    scheduler = start_gateway_scheduler(ctx)

    ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(direct.id, %{decision: "accept"}),
        scheduler: scheduler
      )

    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(scheduler)

    assert ruled.status == "ruled"
    assert ruled.decision == "accept"
    assert ruled.ruled_by == "user:flynn"
    assert ruled.ruled_via_session_key == nil
    assert ruled.rationale == nil
    assert ruled.consumed_at == nil

    assert ruled.ruling_attribution == %{
             on_behalf_of: "user:flynn",
             performer: %{
               principal: %{state: "known", value: "user:flynn"},
               session: %{state: "none"}
             }
           }

    assert is_integer(ruled.ruling_fact_id)
    refute Escalation.consume(ctx.db, direct.id)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM condition_facts WHERE id=?1 AND kind='escalation-ruled' AND scope=?2",
               [ruled.ruling_fact_id, direct.id]
             )

    expected_prompt =
      "Decision request #{direct.id} was ruled. Read it with tightbeam decision-request --request #{direct.id}."

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE sessionKey=?1 AND origin='process:tightbeam' AND prompt=?2 AND conditionKind='escalation-ruled' AND conditionScope=?3 AND conditionAfterId < ?4 AND targetGate=0",
               [ctx.raiser.session_key, expected_prompt, direct.id, ruled.ruling_fact_id]
             )

    assert {:ok, [[wake_id, "fired", "condition"]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId, state, firedBy FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [direct.id]
             )

    assert [%{delivery_wake_id: carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, wake_id)

    assert turn_count(ctx.db, carrier_id) == 1

    assert {:ok, [[content]]} =
             DB.query(
               ctx.db,
               "SELECT m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert content =~ "[woke: fact escalation-ruled/#{direct.id}]\n\n" <> expected_prompt

    [listed] = Escalation.list(ctx.db, operator_call(ctx.raiser, %{}), "ruled")
    detailed = Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), direct.id)

    parity_fields = [
      :id,
      :kind,
      :status,
      :question,
      :options,
      :raiser_id,
      :raiser_session_key,
      :owner_user_id,
      :assignment_id,
      :raised_at,
      :deadline_at,
      :decision,
      :rationale,
      :ruled_by,
      :ruled_via_session_key,
      :ruled_at,
      :ruling_fact_id,
      :consumed_at,
      :ruling_attribution
    ]

    assert Map.take(listed, parity_fields) == Map.take(detailed, parity_fields)
    assert Map.keys(Map.take(listed, parity_fields)) |> Enum.sort() == Enum.sort(parity_fields)

    assert detailed.context == %{
             "note" => nil,
             "supersedes" => nil,
             "project" => @fixture_project,
             "workItemId" => @fixture_work_item
           }

    assert is_binary(detailed.action_key)

    refiled =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "ship?"}))

    refute refiled.id == direct.id

    replay =
      Escalation.operator_rule(ctx.db, owner_operator_rule(direct.id, %{response: "accept"}))

    assert replay.id == ruled.id
    assert replay.ruling_fact_id == ruled.ruling_fact_id

    assert %{code: "not_open"} =
             Escalation.operator_rule(
               ctx.db,
               owner_operator_rule(direct.id, %{response: "different"})
             )

    assert %{code: "invalid"} =
             Escalation.rule(ctx.db, owner_operator_rule(direct.id, %{decision: "accept"}),
               authorized: true
             )

    assert %{code: "invalid"} =
             Escalation.waive(ctx.db, owner_operator_rule(direct.id, %{decision: "accept"}),
               authorized: true
             )

    owner_main =
      Org.create(ctx.db, %{
        session_key: Org.personal_session_key("flynn"),
        display_name: "Owner Main",
        kind: "main",
        owner_user_id: "flynn",
        origin: "user:flynn",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    proxied =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "proxy?"}))

    main_ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(proxied.id, %{decision: "accept"})
        |> Map.put(:transport_session_key, owner_main.session_key),
        scheduler: scheduler
      )

    assert main_ruled.status == "ruled"
    assert main_ruled.ruled_by == "user:flynn"
    assert main_ruled.ruled_via_session_key == owner_main.session_key

    assert main_ruled.ruling_attribution == %{
             on_behalf_of: "user:flynn",
             performer: %{
               principal: %{state: "known", value: "user:flynn"},
               session: %{state: "known", key: owner_main.session_key}
             }
           }
  end

  test "presenting session is preserved beside the performing principal", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "relay?"}))

    relay_call =
      owner_operator_rule(request.id, %{
        response: "  yes, after 013  ",
        rationale: "  ordered  "
      })
      |> Map.put(:transport_session_key, ctx.raiser.session_key)

    assert %{
             decision: "yes, after 013",
             rationale: "ordered",
             ruled_via_session_key: relay_key
           } = Escalation.operator_rule(ctx.db, relay_call)

    assert relay_key == ctx.raiser.session_key

    assert Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), request.id).ruling_attribution ==
             %{
               on_behalf_of: "user:flynn",
               performer: %{
                 principal: %{state: "known", value: "user:flynn"},
                 session: %{state: "known", key: ctx.raiser.session_key}
               }
             }
  end

  test "visible impossible terminal shape refuses and records privacy-safe evidence", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "integrity?"}))

    ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"}),
        scheduler: ctx.scheduler
      )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events (ts, kind, subject, detail) VALUES (?1, 'decision_request_ruled', ?2, NULL)",
               [System.system_time(:millisecond), request.id]
             )

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET options='not-json' WHERE id=?1", [
               request.id
             ])

    foreign = session(ctx.db, "integrity-foreign", "other")
    assert [] = Escalation.list(ctx.db, operator_call(foreign, %{}), "ruled")
    assert nil == Escalation.get(ctx.db, operator_call(foreign, %{}), request.id)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM decision_request_integrity_evidence WHERE requestId=?1",
               [request.id]
             )

    assert %{
             partial: true,
             decision_requests: [],
             omissions: [%{request_id: request_id, fields: _}]
           } = Escalation.list(ctx.db, operator_call(ctx.raiser, %{}), "ruled")

    assert request_id == request.id

    assert {:ok, [[1, shape_digest, fields, cause, surface, observer]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*), MIN(shapeDigest), MIN(failingFields), MIN(causeCode), MIN(firstSurface), MIN(observerPrincipal) FROM decision_request_integrity_evidence WHERE requestId=?1",
               [request.id]
             )

    assert shape_digest =~ ~r/^[0-9a-f]{64}$/
    assert {:ok, failures} = JSON.decode(fields)
    assert "rulingLifecycleEvent" in failures
    assert "options" in failures
    assert cause == "terminal-shape-invalid"
    assert surface == "list"
    assert observer == "session:#{ctx.raiser.session_key}"
    refute fields =~ "integrity?"

    assert shape_digest == "a5122ab91fc09a0122206f0efb1804d1e57d24c8622aa0b547c4c23ff2ee1afe"
    assert ruled.ruling_fact_id > 0
  end

  test "exact ruling replay validates a corrupt visible terminal row before interpreting it",
       ctx do
    request = Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "replay?"}))
    call = owner_operator_rule(request.id, %{decision: "accept"})

    assert %{status: "ruled"} = Escalation.operator_rule(ctx.db, call, scheduler: ctx.scheduler)

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET options='not-json' WHERE id=?1", [
               request.id
             ])

    assert %{code: "decision_request_integrity_invalid", request_id: request_id} =
             Escalation.operator_rule(ctx.db, call, scheduler: ctx.scheduler)

    assert request_id == request.id

    assert {:ok, [[1, fields]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*),MIN(failingFields) FROM decision_request_integrity_evidence WHERE requestId=?1",
               [request.id]
             )

    assert JSON.decode!(fields) == ["options"]
  end

  test "integrity descriptor and digest are stable across private values and surfaces", ctx do
    requests =
      for question <- ["private alpha?", "private beta?"] do
        request =
          Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: question}))

        _ruled =
          Escalation.operator_rule(
            ctx.db,
            owner_operator_rule(request.id, %{decision: "accept"})
          )

        assert {:ok, _} =
                 DB.query(
                   ctx.db,
                   "DELETE FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1",
                   [request.id]
                 )

        assert %{code: "decision_request_integrity_invalid"} =
                 Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), request.id)

        request
      end

    assert %{partial: true, decision_requests: [], omissions: [_ | _]} =
             Escalation.list(ctx.db, operator_call(ctx.raiser, %{}), "ruled")

    assert {:ok, [[shared_digest, fields], [shared_digest, fields]]} =
             DB.query(
               ctx.db,
               "SELECT shapeDigest,failingFields FROM decision_request_integrity_evidence WHERE requestId IN (?1,?2) ORDER BY requestId",
               Enum.map(requests, & &1.id)
             )

    assert JSON.decode!(fields) == ["rulingLifecycleEvent"]
    assert String.match?(shared_digest, ~r/^[0-9a-f]{64}$/)
  end

  test "integrity descriptor covers member shape equalities states and relation cardinalities",
       ctx do
    options_request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "options shape?"}))

    _ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(options_request.id, %{decision: "accept"})
      )

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET options='not-json' WHERE id=?1", [
               options_request.id
             ])

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), options_request.id)

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET options='[]' WHERE id=?1", [
               options_request.id
             ])

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), options_request.id)

    assert {:ok, [[2, 2, 1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*), COUNT(DISTINCT shapeDigest), COUNT(DISTINCT failingFields) FROM decision_request_integrity_evidence WHERE requestId=?1",
               [options_request.id]
             )

    fact_request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "fact shape?"}))

    ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(fact_request.id, %{decision: "accept"})
      )

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE condition_facts SET kind='wrong-kind' WHERE id=?1", [
               ruled.ruling_fact_id
             ])

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), fact_request.id)

    assert {:ok, _} =
             DB.query(ctx.db, "DELETE FROM condition_facts WHERE id=?1", [ruled.ruling_fact_id])

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), fact_request.id)

    assert {:ok, [[2, 2, 1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*), COUNT(DISTINCT shapeDigest), COUNT(DISTINCT failingFields) FROM decision_request_integrity_evidence WHERE requestId=?1",
               [fact_request.id]
             )
  end

  test "distinct structural terminal failures produce distinct canonical digests", ctx do
    empty_decision =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "empty decision?"}))

    blank_decision =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "blank decision?"}))

    for request <- [empty_decision, blank_decision] do
      _ruled =
        Escalation.operator_rule(
          ctx.db,
          owner_operator_rule(request.id, %{decision: "accept"})
        )
    end

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET decision='' WHERE id=?1", [
               empty_decision.id
             ])

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET decision='   ' WHERE id=?1", [
               blank_decision.id
             ])

    for request <- [empty_decision, blank_decision] do
      assert %{code: "decision_request_integrity_invalid"} =
               Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), request.id)
    end

    assert {:ok, [[first_digest, fields], [second_digest, fields]]} =
             DB.query(
               ctx.db,
               "SELECT shapeDigest,failingFields FROM decision_request_integrity_evidence WHERE requestId IN (?1,?2) ORDER BY requestId",
               [empty_decision.id, blank_decision.id]
             )

    assert JSON.decode!(fields) == ["decision"]
    refute first_digest == second_digest
  end

  test "terminal decision and rationale require normalized stored text", ctx do
    padded_decision =
      Escalation.operator_ask(
        ctx.db,
        operator_call(ctx.raiser, %{question: "padded decision?"})
      )

    padded_rationale =
      Escalation.operator_ask(
        ctx.db,
        operator_call(ctx.raiser, %{question: "padded rationale?"})
      )

    _ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(padded_decision.id, %{decision: "accept"}),
        scheduler: ctx.scheduler
      )

    _ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(padded_rationale.id, %{
          decision: "accept",
          rationale: "because"
        }),
        scheduler: ctx.scheduler
      )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET decision=' accept ' WHERE id=?1",
               [padded_decision.id]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET rationale=' because ' WHERE id=?1",
               [padded_rationale.id]
             )

    for request <- [padded_decision, padded_rationale] do
      assert %{code: "decision_request_integrity_invalid"} =
               Escalation.get(ctx.db, owner_operator_rule(request.id, %{}), request.id)
    end

    assert {:ok, evidence_rows} =
             DB.query(
               ctx.db,
               "SELECT requestId,failingFields FROM decision_request_integrity_evidence WHERE requestId IN (?1,?2) ORDER BY requestId",
               [padded_decision.id, padded_rationale.id]
             )

    assert Enum.sort(evidence_rows) ==
             Enum.sort([
               [padded_decision.id, ~s(["decision"])],
               [padded_rationale.id, ~s(["rationale"])]
             ])
  end

  test "owner attribution requires the stored raiser session", ctx do
    request =
      Escalation.operator_ask(
        ctx.db,
        operator_call(ctx.raiser, %{question: "owner attribution?"})
      )

    _ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"})
      )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET raiserSessionKey='' WHERE id=?1",
               [request.id]
             )

    owner_call = %{origin: "user:flynn", principal: {:user, "flynn"}, params: %{}}

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(ctx.db, owner_call, request.id)

    assert {:ok, [[fields]]} =
             DB.query(
               ctx.db,
               "SELECT failingFields FROM decision_request_integrity_evidence WHERE requestId=?1",
               [request.id]
             )

    assert JSON.decode!(fields) == [
             "ownerOnBehalfOf",
             "raiserNotificationWake",
             "requestIdentity"
           ]
  end

  test "sessions have their owner's operator request visibility", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "private?"}))

    sibling = session(ctx.db, "same-owner-sibling", "flynn")
    sibling_call = operator_call(sibling, %{})

    owner_call = %{
      origin: "user:flynn",
      principal: {:user, "flynn"},
      params: %{}
    }

    assert [%{id: sibling_id}] = Escalation.list(ctx.db, sibling_call, "open")
    assert sibling_id == request.id
    assert %{id: ^sibling_id} = Escalation.get(ctx.db, sibling_call, request.id)
    assert [%{id: request_id}] = Escalation.list(ctx.db, owner_call, "open")
    assert request_id == request.id
    assert %{id: ^request_id} = Escalation.get(ctx.db, owner_call, request.id)
    assert [%{id: ^request_id}] = Escalation.list(ctx.db, operator_call(ctx.raiser, %{}), "open")

    _ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"})
      )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events (ts, kind, subject, detail) VALUES (?1, 'decision_request_ruled', ?2, NULL)",
               [System.system_time(:millisecond), request.id]
             )

    assert %{partial: true, decision_requests: [], omissions: [_ | _]} =
             Escalation.list(ctx.db, sibling_call, "ruled")

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(ctx.db, sibling_call, request.id)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM decision_request_integrity_evidence WHERE requestId=?1",
               [request.id]
             )

    assert %{code: "decision_request_integrity_invalid", request_id: ^request_id} =
             Escalation.get(ctx.db, owner_call, request.id)
  end

  test "visibility precedes validation and hidden dirt writes no evidence", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "hidden dirt?"}))

    _ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"})
      )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events (ts, kind, subject, detail) VALUES (?1, 'decision_request_ruled', ?2, NULL)",
               [System.system_time(:millisecond), request.id]
             )

    foreign = session(ctx.db, "hidden-reader", "other")
    foreign_call = operator_call(foreign, %{})
    assert [] = Escalation.list(ctx.db, foreign_call, "ruled")
    assert nil == Escalation.get(ctx.db, foreign_call, request.id)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM decision_request_integrity_evidence WHERE requestId=?1",
               [request.id]
             )
  end

  test "one automatic condition wake is committed and exact replay creates nothing", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "race?"}))

    tasks =
      for _ <- 1..8 do
        Task.async(fn ->
          Escalation.operator_rule(
            ctx.db,
            owner_operator_rule(request.id, %{decision: "accept", rationale: "one"})
          )
        end)
      end

    results = Task.await_many(tasks)
    assert Enum.all?(results, &(&1.status == "ruled" and &1.decision == "accept"))
    assert results |> Enum.map(& &1.ruling_fact_id) |> Enum.uniq() |> length() == 1

    replay =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept", rationale: "one"})
      )

    assert replay.ruling_fact_id == hd(results).ruling_fact_id

    assert {:ok, [[due_at]]} =
             DB.query(
               ctx.db,
               "SELECT dueAt FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [request.id]
             )

    assert due_at == replay.ruled_at

    assert {:ok, [[1, 1, 1]]} =
             DB.query(
               ctx.db,
               """
               SELECT
                 (SELECT COUNT(*) FROM condition_facts WHERE kind='escalation-ruled' AND scope=?1),
                 (SELECT COUNT(*) FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1),
                 (SELECT COUNT(*) FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1)
               """,
               [request.id]
             )
  end

  test "ruling wake is due at settlement despite the request's stored decision duration", ctx do
    request =
      Escalation.operator_ask(
        ctx.db,
        operator_call(ctx.raiser, %{question: "custom deadline?", deadline: 12_345})
      )

    ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"})
      )

    assert {:ok, [[due_at]]} =
             DB.query(
               ctx.db,
               "SELECT dueAt FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [request.id]
             )

    assert due_at == ruled.ruled_at
  end

  test "list validates every authorized terminal row and retains readable rows", ctx do
    requests =
      for question <- ["bad one?", "bad two?"] do
        request =
          Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: question}))

        _ruled =
          Escalation.operator_rule(
            ctx.db,
            owner_operator_rule(request.id, %{decision: "accept"})
          )

        assert {:ok, _} =
                 DB.query(
                   ctx.db,
                   "INSERT INTO lifecycle_events (ts, kind, subject, detail) VALUES (?1, 'decision_request_ruled', ?2, NULL)",
                   [System.system_time(:millisecond), request.id]
                 )

        request
      end

    readable =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "Readable?"}))

    readable_id = readable.id

    assert %{
             partial: true,
             decision_requests: [%{id: ^readable_id}],
             omissions: omissions
           } = Escalation.list(ctx.db, operator_call(ctx.raiser, %{}), "all")

    assert Map.new(omissions, &{&1.request_id, &1.fields}) ==
             Map.new(requests, &{&1.id, ["rulingLifecycleEvent"]})

    assert [%{id: ^readable_id}] = Escalation.list(ctx.db, operator_call(ctx.raiser, %{}), "open")

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(DISTINCT requestId) FROM decision_request_integrity_evidence"
             )
  end

  test "evidence conflicts and write failures are typed and prohibit serialization", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "evidence rail?"}))

    _ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"})
      )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events (ts, kind, subject, detail) VALUES (?1, 'decision_request_ruled', ?2, NULL)",
               [System.system_time(:millisecond), request.id]
             )

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), request.id)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_request_integrity_evidence SET causeCode='tampered' WHERE requestId=?1",
               [request.id]
             )

    assert %{
             code: "decision_request_integrity_evidence_conflict",
             message: "decision request integrity evidence conflict"
           } = Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), request.id)

    assert :ok = DB.execute(ctx.db, "DROP TABLE decision_request_integrity_evidence")

    assert %{
             code: "decision_request_integrity_evidence_unavailable",
             message: "decision request integrity evidence unavailable"
           } = Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), request.id)
  end

  test "legacy attribution remains unknown without inferred owner provenance", ctx do
    direct =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "legacy direct?"}))

    via =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "legacy via?"}))

    direct_ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(direct.id, %{decision: "accept"})
      )

    via_call =
      owner_operator_rule(via.id, %{decision: "accept"})
      |> Map.put(:transport_session_key, ctx.raiser.session_key)

    via_ruled = Escalation.operator_rule(ctx.db, via_call)
    cutoff = max(direct_ruled.ruling_fact_id, via_ruled.ruling_fact_id)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_request_terminal_epoch SET legacyRulingFactMaxId=?1 WHERE id=0",
               [cutoff]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET ruledViaPrincipal=NULL,ruledViaSessionState=NULL WHERE id IN (?1,?2)",
               [direct.id, via.id]
             )

    assert %{
             ruling_attribution: %{
               performer: %{
                 principal: %{state: "legacy-unknown"},
                 session: %{state: "legacy-unknown"}
               }
             }
           } = Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), direct.id)

    assert %{
             ruled_via_session_key: session_key,
             ruling_attribution: %{
               performer: %{
                 principal: %{state: "legacy-unknown"},
                 session: %{state: "known", key: session_key}
               }
             }
           } = Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), via.id)

    assert session_key == ctx.raiser.session_key
  end

  test "impossible consumed operator refuses before generic consumption", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "consume?"}))

    _ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"})
      )

    assert :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=ON")

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET status='consumed',consumedAt=1 WHERE id=?1",
               [request.id]
             )

    assert :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=OFF")

    assert %{code: "decision_request_integrity_invalid", request_id: request_id} =
             Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), request.id)

    assert request_id == request.id
    refute Escalation.consume(ctx.db, request.id)

    assert {:ok, [["consumed", 1]]} =
             DB.query(ctx.db, "SELECT status,consumedAt FROM decision_requests WHERE id=?1", [
               request.id
             ])
  end

  test "a failure after fact creation rolls the full ruling back", ctx do
    stop_supervised!(Wakes)

    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "rollback?"}))

    assert [%{wake_id: deadline_wake_id, state: "pending"}] = notification_wakes(ctx)

    before_events = EventLog.lifecycle_events(ctx.db)

    assert {:ok, [[wake_count, fact_count, event_count]]} =
             DB.query(
               ctx.db,
               "SELECT (SELECT COUNT(*) FROM wakes), (SELECT COUNT(*) FROM condition_facts), (SELECT COUNT(*) FROM lifecycle_events)"
             )

    assert :ok =
             DB.execute(
               ctx.db,
               "CREATE TRIGGER refuse_operator_ruling_fixture BEFORE UPDATE OF status ON decision_requests WHEN NEW.kind='operator' AND NEW.status='ruled' BEGIN SELECT RAISE(ABORT, 'fixture rollback'); END;"
             )

    assert_raise DB.Error, ~r/fixture rollback/, fn ->
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"})
      )
    end

    assert EventLog.lifecycle_events(ctx.db) == before_events

    assert {:ok, [["open", nil, nil, nil, ^wake_count, ^fact_count, ^event_count]]} =
             DB.query(
               ctx.db,
               "SELECT status,decision,ruledAt,rulingFactId, (SELECT COUNT(*) FROM wakes), (SELECT COUNT(*) FROM condition_facts), (SELECT COUNT(*) FROM lifecycle_events) FROM decision_requests WHERE id=?1",
               [request.id]
             )

    scheduler = start_gateway_scheduler(ctx)
    assert :ok = Wakes.fire_due(scheduler)
    assert [%{wake_id: ^deadline_wake_id, state: "pending"}] = notification_wakes(ctx)
    assert EventLog.lifecycle_events(ctx.db) == before_events

    assert {:ok, [["open", nil]]} =
             DB.query(ctx.db, "SELECT status,ruledAt FROM decision_requests WHERE id=?1", [
               request.id
             ])
  end

  test "atomic ruling failures roll back every ordered step and recognition survives nudge loss",
       ctx do
    stop_supervised!(Wakes)

    for step <- [
          :after_load,
          :after_schedule,
          :after_fact,
          :after_cas,
          :after_event,
          :after_validate
        ] do
      request =
        Escalation.operator_ask(
          ctx.db,
          operator_call(ctx.raiser, %{question: "ordered failure #{step}?"})
        )

      before_events = EventLog.lifecycle_events(ctx.db)

      assert {:ok, [[wake_count, fact_count, event_count]]} =
               DB.query(
                 ctx.db,
                 "SELECT (SELECT COUNT(*) FROM wakes), (SELECT COUNT(*) FROM condition_facts), (SELECT COUNT(*) FROM lifecycle_events)"
               )

      assert_raise RuntimeError, "fixture #{step}", fn ->
        Escalation.operator_rule(
          ctx.db,
          owner_operator_rule(request.id, %{decision: "accept"}),
          transaction_step_hook: Tightbeam.TerminalStepFixture.raise_at(step, "fixture #{step}")
        )
      end

      assert EventLog.lifecycle_events(ctx.db) == before_events

      assert {:ok, [["open", nil, nil, nil, ^wake_count, ^fact_count, ^event_count]]} =
               DB.query(
                 ctx.db,
                 "SELECT status,decision,ruledAt,rulingFactId, (SELECT COUNT(*) FROM wakes), (SELECT COUNT(*) FROM condition_facts), (SELECT COUNT(*) FROM lifecycle_events) FROM decision_requests WHERE id=?1",
                 [request.id]
               )
    end

    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "nudge loss?"}))

    # The ruling has committed; a missing scheduler loses only the nudge and
    # never turns the committed ruling into an exit.
    Escalation.operator_rule(
      ctx.db,
      owner_operator_rule(request.id, %{decision: "accept"}),
      scheduler: :missing_terminal_scheduler
    )

    assert {:ok, [["ruled", fact_id, wake_id, "pending", "condition", fired_at]]} =
             DB.query(
               ctx.db,
               "SELECT d.status,d.rulingFactId,w.wakeId,w.state,w.firedBy,w.firedAt FROM decision_requests d JOIN wakes w ON w.conditionKind='escalation-ruled' AND w.conditionScope=d.id WHERE d.id=?1",
               [request.id]
             )

    assert is_integer(fired_at)

    restarted = :"terminal_nudge_restart_#{System.unique_integer([:positive])}"

    start_gateway_scheduler(ctx, restarted)

    assert :ok = Wakes.fire_matching(restarted, fact_id)
    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(restarted)
    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, wake_id)

    assert [%{delivery_wake_id: carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, wake_id)

    assert turn_count(ctx.db, carrier_id) == 1
  end

  test "future incomplete terminal transition is refused by the database trigger", ctx do
    assert {:error, insert_error} =
             DB.query(
               ctx.db,
               """
               INSERT INTO decision_requests
                 (id, kind, raiserId, raiserSessionKey, ownerUserId, raisedAt,
                  deadlineAt, actionKey, question, options, context, status,
                  decision, ruledBy, ruledAt, rulingFactId)
               VALUES
                 ('dr_bad_insert', 'operator', 'agent:raiser', ?1, 'flynn', 1,
                  2, 'bad-insert', 'bad?', '[{"label":"yes"}]', '{}', 'ruled',
                  'yes', 'user:flynn', 2, 1)
               """,
               [ctx.raiser.session_key]
             )

    assert Exception.message(insert_error) =~ "decision_request_integrity_invalid"

    for {index, attribution} <-
          [
            "",
            ", ruledViaPrincipal='user:flynn'",
            ", ruledViaPrincipal='user:flynn', ruledViaSessionState='known'",
            ", ruledViaPrincipal='user:flynn', ruledViaSessionState='none', ruledViaSessionKey='agent:presenter'",
            ", ruledViaSessionState='none'"
          ]
          |> Enum.with_index() do
      open =
        Escalation.operator_ask(
          ctx.db,
          operator_call(ctx.raiser, %{question: "guard #{index}?"})
        )

      assert {:error, update_error} =
               DB.query(
                 ctx.db,
                 "UPDATE decision_requests SET status='ruled', decision='accept', ruledBy='user:flynn', ruledAt=2, rulingFactId=1#{attribution} WHERE id=?1",
                 [open.id]
               )

      assert Exception.message(update_error) =~ "decision_request_integrity_invalid"
      assert Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), open.id).status == "open"
    end
  end

  test "operator supersede and withdraw are atomic and replay-safe", ctx do
    old = Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "old?"}))
    successor = session(ctx.db, "successor", "flynn")

    replacement_call =
      operator_call(successor, %{question: "new?", supersedes: old.id})
      |> Map.put(:origin, "agent:raiser")

    replacement = Escalation.operator_ask(ctx.db, replacement_call)
    assert replacement.context["supersedes"] == old.id
    assert operator_request(ctx, old.id).status == "superseded"
    assert Escalation.operator_ask(ctx.db, replacement_call).id == replacement.id

    other_origin =
      operator_call(successor, %{question: "steal?", supersedes: replacement.id})
      |> Map.put(:origin, "agent:other")

    successor_request = Escalation.operator_ask(ctx.db, other_origin)
    assert successor_request.context["supersedes"] == replacement.id
    assert operator_request(ctx, replacement.id).status == "superseded"

    raiser_withdraw = %{
      origin: "agent:other",
      principal: {:session, successor.session_key},
      params: %{request: successor_request.id, reason: "  replaced elsewhere  "}
    }

    withdrawn = Escalation.operator_withdraw(ctx.db, raiser_withdraw)
    assert withdrawn.status == "withdrawn"
    assert withdrawn.withdrawn_reason == "replaced elsewhere"
    assert Escalation.operator_withdraw(ctx.db, raiser_withdraw).id == successor_request.id

    owner_request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "owner withdraw?"}))

    owner_withdraw = %{
      origin: "user:flynn",
      principal: {:user, "flynn"},
      params: %{request: owner_request.id, reason: "moot"}
    }

    assert %{code: "invalid"} =
             Escalation.withdraw(ctx.db, %{
               origin: "agent:raiser",
               principal: {:session, ctx.raiser.session_key},
               params: %{request: owner_request.id, reason: "wrong verb"}
             })

    assert %{withdrawn_by: "user:flynn"} =
             Escalation.operator_withdraw(ctx.db, owner_withdraw)

    # A session of another user may withdraw an open operator request too.
    foreign = session(ctx.db, "foreign", "other")

    foreign_target =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "cross-owner?"}))

    assert %{status: "withdrawn", withdrawn_by: "agent:foreign"} =
             Escalation.operator_withdraw(ctx.db, %{
               origin: "agent:foreign",
               principal: {:session, foreign.session_key},
               params: %{request: foreign_target.id, reason: "cross-owner"}
             })
  end

  test "operator rows survive retirement, stay user-owner-visible, and enforce their CHECK arm",
       ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "survive?"}))

    foreign = session(ctx.db, "foreign-reader", "other")

    owner_call = %{
      origin: "user:flynn",
      principal: {:user, "flynn"},
      params: %{}
    }

    assert [%{id: id, context: %{"note" => nil, "supersedes" => nil}}] =
             Escalation.list(ctx.db, owner_call, "open")

    assert id == request.id

    rebound = operator_call(foreign, %{}) |> Map.put(:origin, "agent:raiser")
    assert [] = Escalation.list(ctx.db, rebound, "open")
    assert nil == Escalation.get(ctx.db, rebound, request.id)

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               ctx.raiser.session_key
             ])

    :ok = Escalation.withdraw_for_retired(ctx.db, ctx.raiser.session_key)
    :ok = Escalation.recover_retired(ctx.db)
    assert operator_request(ctx, request.id).status == "open"

    assert {:error, %DB.Error{}} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET status='consumed' WHERE id=?1",
               [request.id]
             )

    assert {:error, %DB.Error{}} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET status='ruled', decision='accept' WHERE id=?1",
               [request.id]
             )
  end

  test "operator terminal racers preserve one compare-and-set winner in every order", ctx do
    orders = [
      [:rule, :withdraw, :supersede],
      [:rule, :supersede, :withdraw],
      [:withdraw, :rule, :supersede],
      [:withdraw, :supersede, :rule],
      [:supersede, :rule, :withdraw],
      [:supersede, :withdraw, :rule]
    ]

    for {order, index} <- Enum.with_index(orders) do
      [winner | losing_order] = order

      request =
        Escalation.operator_ask(
          ctx.db,
          operator_call(ctx.raiser, %{question: "terminal race #{index}?"})
        )

      parent = self()

      winning_task =
        Task.async(fn ->
          hook =
            Tightbeam.TerminalStepFixture.block_at(
              :before_terminal_cas,
              parent,
              {:terminal_barrier, winner},
              {:release_terminal, winner}
            )

          terminal_mutation(ctx, request.id, winner, transaction_step_hook: hook)
        end)

      assert_receive {{:terminal_barrier, ^winner}, barrier_pid}

      losers =
        losing_order
        |> Enum.map(fn mutation ->
          Task.async(fn ->
            send(parent, {:terminal_loser_started, mutation})
            terminal_mutation(ctx, request.id, mutation, [])
          end)
        end)

      for mutation <- losing_order do
        assert_receive {:terminal_loser_started, ^mutation}
      end

      Enum.each(losers, &wait_until_waiting!/1)
      send(barrier_pid, {:release_terminal, winner})

      winner_result = Task.await(winning_task)
      loser_results = Task.await_many(losers)
      assert Enum.all?(loser_results, &(&1.code == "not_open"))

      expected_status = %{rule: "ruled", withdraw: "withdrawn", supersede: "superseded"}
      assert Escalation.raw_by_id(ctx.db, request.id).status == expected_status[winner]

      if winner == :supersede do
        assert winner_result.status == "open"
        refute winner_result.id == request.id
      else
        assert winner_result.status == expected_status[winner]
      end

      assert {:ok, [[fact_count, event_count, wake_count]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT
                   (SELECT COUNT(*) FROM condition_facts WHERE kind='escalation-ruled' AND scope=?1),
                   (SELECT COUNT(*) FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1),
                   (SELECT COUNT(*) FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1)
                 """,
                 [request.id]
               )

      expected_count = if winner == :rule, do: 1, else: 0

      assert {fact_count, event_count, wake_count} ==
               {expected_count, expected_count, expected_count}
    end
  end

  test "automatic raiser delivery stays at most once across evaluators restart and replay", ctx do
    scheduler = start_gateway_scheduler(ctx)

    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "deliver once?"}))

    ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"}),
        scheduler: scheduler
      )

    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(scheduler)

    assert {:ok, [[wake_id, "fired", "condition"]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId,state,firedBy FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [request.id]
             )

    assert [%{delivery_wake_id: carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, wake_id)

    assert turn_count(ctx.db, carrier_id) == 1

    tasks =
      for evaluator <- 1..8 do
        Task.async(fn ->
          if rem(evaluator, 2) == 0,
            do: Wakes.fire_matching(scheduler, ruled.ruling_fact_id),
            else: Wakes.fire_due(scheduler)
        end)
      end

    assert Enum.uniq(Task.await_many(tasks)) == [:ok]
    assert turn_count(ctx.db, carrier_id) == 1

    assert :ok = stop_supervised(scheduler)
    start_gateway_scheduler(ctx, scheduler)

    assert :ok = Wakes.fire_due(scheduler)
    assert turn_count(ctx.db, carrier_id) == 1

    assert {:ok, [["fired", "condition", prompt]]} =
             DB.query(ctx.db, "SELECT state,firedBy,prompt FROM wakes WHERE wakeId=?1", [wake_id])

    assert prompt ==
             "Decision request #{request.id} was ruled. Read it with tightbeam decision-request --request #{request.id}."

    assert {:ok, [[content]]} =
             DB.query(
               ctx.db,
               "SELECT m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert content =~ "[woke: fact escalation-ruled/#{request.id}]\n\n" <> prompt
  end

  test "only escalation-ruled matches while wrong condition names fall back", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "condition names?"}))

    wrong =
      for kind <- ["operator-decision-ruled", "decision_request_ruled"] do
        Wakes.schedule(ctx.db, %{
          session_key: ctx.raiser.session_key,
          origin: "process:tightbeam",
          prompt: "wrong #{kind}",
          due_at: System.system_time(:millisecond) + 60_000,
          target_gate: 0,
          condition_kind: kind,
          condition_scope: request.id
        })
      end

    ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(request.id, %{decision: "accept"}),
        scheduler: ctx.scheduler
      )

    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(ctx.scheduler)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [request.id]
             )

    for wake <- wrong do
      assert Wakes.get(ctx.db, wake.wake_id).state == "pending"
    end

    # The matched ruling already queued one raiser turn. Fallback sources stay
    # editable until that turn actually finishes; then they share one snapshot.
    assert {:ok, turn} = Ledger.claim_next(ctx.db, ctx.raiser.session_key, "fallback-test")
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

    for wake <- wrong do
      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [wake.wake_id])
    end

    assert :ok = Wakes.fire_due(ctx.scheduler)

    for wake <- wrong do
      assert %{state: "fired", fired_by: "fallback"} = Wakes.get(ctx.db, wake.wake_id)
      assert Wakes.get(ctx.db, wake.wake_id).prompt == wake.prompt

      assert [%{delivery_wake_id: carrier_id, member_state: "included", batch_state: "delivered"}] =
               NoticeBatcher.source_refs(ctx.db, wake.wake_id)

      assert turn_count(ctx.db, carrier_id) == 1
      assert turn_count(ctx.db, wake.wake_id) == 0
    end

    [first, second] = wrong
    assert [%{delivery_wake_id: carrier_id}] = NoticeBatcher.source_refs(ctx.db, first.wake_id)
    assert [%{delivery_wake_id: ^carrier_id}] = NoticeBatcher.source_refs(ctx.db, second.wake_id)

    assert {:ok, [["condition"]]} =
             DB.query(
               ctx.db,
               "SELECT firedBy FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [request.id]
             )

    assert is_integer(ruled.ruling_fact_id)
  end

  test "manual raiser mitigation never suppresses the automatic ruling wake", ctx do
    request =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "manual first?"}))

    manual =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.raiser.session_key,
        origin: "agent:intermediary",
        prompt: "Manual notice for #{request.id}",
        due_at: 0,
        target_gate: 0
      })

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert %{state: "fired", condition_kind: nil} = Wakes.get(ctx.db, manual.wake_id)

    assert [%{delivery_wake_id: manual_carrier, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, manual.wake_id)

    assert Wakes.get(ctx.db, manual_carrier).state == "fired"

    Escalation.operator_rule(
      ctx.db,
      owner_operator_rule(request.id, %{decision: "accept"}),
      scheduler: ctx.scheduler
    )

    assert {:ok, [[1, automatic_id]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*),MIN(wakeId) FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [request.id]
             )

    refute automatic_id == manual.wake_id
    assert Wakes.get(ctx.db, manual.wake_id).state == "fired"
  end

  test "list integrity omissions cover missing and duplicate fact event and wake relations",
       ctx do
    requests =
      for name <- ~w(valid missing_fact missing_event missing_wake duplicate_event duplicate_wake),
          into: %{} do
        request =
          Escalation.operator_ask(
            ctx.db,
            operator_call(ctx.raiser, %{question: "list relation #{name}?"})
          )

        ruled =
          Escalation.operator_rule(
            ctx.db,
            owner_operator_rule(request.id, %{decision: "accept"})
          )

        {name, {request, ruled}}
      end

    {missing_fact, _} = requests["missing_fact"]
    {missing_event, _} = requests["missing_event"]
    {missing_wake, _} = requests["missing_wake"]
    {duplicate_event, _} = requests["duplicate_event"]
    {duplicate_wake, _} = requests["duplicate_wake"]

    assert :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=ON")

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET rulingFactId=NULL WHERE id=?1", [
               missing_fact.id
             ])

    assert :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=OFF")

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "DELETE FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1",
               [missing_event.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [missing_wake.id]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "DELETE FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [missing_wake.id]
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [missing_wake.id]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events (ts,kind,subject,detail) VALUES (?1,'decision_request_ruled',?2,'duplicate')",
               [System.system_time(:millisecond), duplicate_event.id]
             )

    assert {:ok, _} = duplicate_terminal_wake(ctx.db, duplicate_wake.id)

    bad_ids =
      [missing_fact, missing_event, missing_wake, duplicate_event, duplicate_wake]
      |> Enum.map(& &1.id)

    assert %{partial: true, omissions: omissions} =
             Escalation.list(ctx.db, operator_call(ctx.raiser, %{}), "ruled")

    assert Enum.sort(Enum.map(omissions, & &1.request_id)) == Enum.sort(bad_ids)

    assert {:ok, evidence} =
             DB.query(
               ctx.db,
               "SELECT requestId,failingFields FROM decision_request_integrity_evidence ORDER BY requestId"
             )

    assert Enum.map(evidence, &hd/1) == Enum.sort(bad_ids)

    failures = Map.new(evidence, fn [id, fields] -> {id, JSON.decode!(fields)} end)
    assert failures[missing_fact.id] == ["rulingFactId"]
    assert failures[missing_event.id] == ["rulingLifecycleEvent"]
    assert failures[missing_wake.id] == ["raiserNotificationWake"]
    assert failures[duplicate_event.id] == ["rulingLifecycleEvent"]
    assert failures[duplicate_wake.id] == ["raiserNotificationWake"]
  end

  test "detail integrity refusal covers every fact event and wake relation", ctx do
    mutations = [
      {"fact wrong kind", "condition_facts", "kind='wrong-kind'", "rulingFactId"},
      {"fact wrong scope", "condition_facts", "scope='dr_wrong'", "rulingFactId"},
      {"event wrong kind", "lifecycle_events", "kind='wrong-kind'", "rulingLifecycleEvent"},
      {"event wrong subject", "lifecycle_events", "subject='dr_wrong'", "rulingLifecycleEvent"},
      {"wake target session", "wakes", "sessionKey='agent:wrong:app'", "raiserNotificationWake"},
      {"wake origin", "wakes", "origin='agent:wrong'", "raiserNotificationWake"},
      {"wake prompt", "wakes", "prompt='wrong prompt'", "raiserNotificationWake"},
      {"wake consumer", "wakes", "consumer='other'", "raiserNotificationWake"},
      {"wake condition kind", "wakes", "conditionKind='operator-decision-ruled'",
       "raiserNotificationWake"},
      {"wake condition scope", "wakes", "conditionScope='dr_wrong'", "raiserNotificationWake"},
      {"wake fact cursor", "wakes", :fact_cursor, "raiserNotificationWake"},
      {"wake creator session", "wakes", "creatorSessionKey='agent:wrong:app'",
       "raiserNotificationWake"},
      {"wake fallback deadline", "wakes", "dueAt=dueAt+1", "raiserNotificationWake"},
      {"wake target gate", "wakes", "targetGate=1", "raiserNotificationWake"},
      {"wake role resolution", "wakes", "targetRole='raiser'", "raiserNotificationWake"},
      {"wake firing state", "wakes", "state='fired',firedAt=1,firedBy='fallback'",
       "raiserNotificationWake"}
    ]

    for {name, table, mutation, expected_field} <- mutations do
      request =
        Escalation.operator_ask(
          ctx.db,
          operator_call(ctx.raiser, %{question: "detail relation #{name}?"})
        )

      ruled =
        Escalation.operator_rule(
          ctx.db,
          owner_operator_rule(request.id, %{decision: "accept"})
        )

      clause =
        if mutation == :fact_cursor,
          do: "conditionAfterId=#{ruled.ruling_fact_id}",
          else: mutation

      where =
        case table do
          "condition_facts" -> "id=#{ruled.ruling_fact_id}"
          "lifecycle_events" -> "kind='decision_request_ruled' AND subject='#{request.id}'"
          "wakes" -> "conditionKind='escalation-ruled' AND conditionScope='#{request.id}'"
        end

      assert :ok = DB.execute(ctx.db, "UPDATE #{table} SET #{clause} WHERE #{where}")

      assert %{
               code: "decision_request_integrity_invalid",
               request_id: request_id
             } = Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), request.id)

      assert request_id == request.id

      assert {:ok, [[fields]]} =
               DB.query(
                 ctx.db,
                 "SELECT failingFields FROM decision_request_integrity_evidence WHERE requestId=?1",
                 [request.id]
               )

      assert expected_field in JSON.decode!(fields)
    end
  end

  @tag :tmp_dir
  @tag :guarded_escalation
  test "row recognition cannot observe the schedule-before-fact transaction until commit", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "escalation_guard_visibility.exs",
      "guarded-escalation-visibility: ok"
    )
  end

  @tag :tmp_dir
  @tag :guarded_escalation
  test "integrity evidence remains one across list detail consume restart and replay", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "escalation_guard_integrity.exs",
      "guarded-escalation-integrity: ok"
    )
  end

  test "joined terminal traces distinguish known legacy condition and fallback paths", ctx do
    # Build the pre-delivery legacy fixture before a scheduler can create batch
    # members referencing its wake. The delivery scheduler starts below.
    assert :ok = stop_supervised(Wakes)

    legacy =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "legacy trace?"}))

    legacy_ruled =
      Escalation.operator_rule(
        ctx.db,
        owner_operator_rule(legacy.id, %{decision: "accept"})
      )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET ruledViaPrincipal=NULL,ruledViaSessionState=NULL,ruledViaSessionKey=NULL WHERE id=?1",
               [legacy.id]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_request_terminal_epoch SET legacyRulingFactMaxId=?1 WHERE id=0",
               [legacy_ruled.ruling_fact_id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [legacy.id]
             )

    assert {:ok, [[legacy_wake_id]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [legacy.id]
             )

    assert NoticeBatcher.source_refs(ctx.db, legacy_wake_id) == []

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "DELETE FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [legacy.id]
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [legacy.id]
             )

    known =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "known trace?"}))

    known_call =
      owner_operator_rule(known.id, %{decision: "accept"})
      |> Map.put(:transport_session_key, ctx.raiser.session_key)

    scheduler = start_gateway_scheduler(ctx)
    known_ruled = Escalation.operator_rule(ctx.db, known_call)
    assert :ok = Wakes.fire_matching(scheduler, known_ruled.ruling_fact_id)
    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(scheduler)

    wrong_name =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.raiser.session_key,
        origin: "process:tightbeam",
        prompt: "wrong-name fallback",
        due_at: 0,
        condition_kind: "operator-decision-ruled",
        condition_scope: known.id,
        target_gate: 0
      })

    assert :ok = Wakes.fire_due(scheduler)

    assert %{state: "pending", fired_by: "fallback"} =
             Wakes.get(ctx.db, wrong_name.wake_id)

    invalid =
      Escalation.operator_ask(ctx.db, operator_call(ctx.raiser, %{question: "trace refusal?"}))

    Escalation.operator_rule(
      ctx.db,
      owner_operator_rule(invalid.id, %{decision: "accept"})
    )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "DELETE FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1",
               [invalid.id]
             )

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), invalid.id)

    assert {:ok, [[known_fact_id, "escalation-ruled", known_id, 1, wake_id, "condition"]]} =
             DB.query(
               ctx.db,
               "SELECT d.rulingFactId,f.kind,f.scope,(SELECT COUNT(*) FROM lifecycle_events e WHERE e.kind='decision_request_ruled' AND e.subject=d.id),w.wakeId,w.firedBy FROM decision_requests d JOIN condition_facts f ON f.id=d.rulingFactId JOIN wakes w ON w.conditionKind='escalation-ruled' AND w.conditionScope=d.id WHERE d.id=?1",
               [known.id]
             )

    assert known_fact_id == known_ruled.ruling_fact_id
    assert known_id == known.id

    assert [%{delivery_wake_id: carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, wake_id)

    assert %{
             ruling_attribution: %{
               on_behalf_of: "user:flynn",
               performer: %{
                 principal: %{state: "known", value: "user:flynn"},
                 session: %{state: "known", key: presenter}
               }
             }
           } = Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), known.id)

    assert presenter == ctx.raiser.session_key

    assert %{
             ruling_attribution: %{
               performer: %{
                 principal: %{state: "legacy-unknown"},
                 session: %{state: "legacy-unknown"}
               }
             }
           } = Escalation.get(ctx.db, operator_call(ctx.raiser, %{}), legacy.id)

    assert {:ok, [[legacy_fact_id, "escalation-ruled", legacy_id, 1]]} =
             DB.query(
               ctx.db,
               "SELECT d.rulingFactId,f.kind,f.scope,(SELECT COUNT(*) FROM lifecycle_events e WHERE e.kind='decision_request_ruled' AND e.subject=d.id) FROM decision_requests d JOIN condition_facts f ON f.id=d.rulingFactId WHERE d.id=?1",
               [legacy.id]
             )

    assert legacy_fact_id == legacy_ruled.ruling_fact_id
    assert legacy_id == legacy.id

    assert {:ok, [[1, ~s(["rulingLifecycleEvent"])]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*),MIN(failingFields) FROM decision_request_integrity_evidence WHERE requestId=?1",
               [invalid.id]
             )

    assert {:ok, [["condition", "fallback"]]} =
             DB.query(
               ctx.db,
               "SELECT automatic.firedBy,wrong.firedBy FROM wakes automatic JOIN wakes wrong ON wrong.wakeId=?2 WHERE automatic.wakeId=?1",
               [wake_id, wrong_name.wake_id]
             )

    assert [%{delivery_wake_id: carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, wake_id)

    assert turn_count(ctx.db, carrier_id) == 1
  end

  test "agent ask files one non-blocking carrier and classed target wake atomically", ctx do
    asked = session(ctx.db, "asked", "other")
    other = session(ctx.db, "other", "other")
    insert_assignment!(ctx.db, "a-agent-owned", ctx.raiser.session_key, "open")
    insert_assignment!(ctx.db, "a-agent-foreign", other.session_key, "open")

    before_facts = table_count(ctx.db, "condition_facts")

    request =
      Escalation.ask(
        ctx.db,
        agent_call(
          ctx.raiser,
          %{question: "  Which rollback boundary?  ", assignment_id: "a-agent-owned"},
          %{
            verb: "ask",
            session_key: asked.session_key,
            target_role: "reviewer",
            role_fallback: false
          }
        )
      )

    assert %{
             kind: "agent",
             status: "open",
             raiser_id: "session:" <> raiser_key,
             raiser_session_key: raiser_key,
             owner_user_id: "flynn",
             assignment_id: "a-agent-owned",
             expecter_session_key: asked_key,
             expecter_user_id: "other",
             asked_of_role: "reviewer",
             question: "Which rollback boundary?",
             deadline_at: nil,
             decision: nil,
             ruling_fact_id: nil,
             park_wake_id: nil,
             answer: nil,
             return_reason: nil
           } = request

    assert raiser_key == ctx.raiser.session_key
    assert asked_key == asked.session_key
    assert Escalation.raw_by_id(ctx.db, request.id) == request
    assert table_count(ctx.db, "condition_facts") == before_facts + 1

    assert {:ok, [["decision-request-filed"]]} =
             DB.query(ctx.db, "SELECT kind FROM condition_facts WHERE scope=?1", [request.id])

    assert [wake] = notification_wakes(ctx)
    assert wake.session_key == asked.session_key
    assert wake.origin == "session:" <> ctx.raiser.session_key
    assert wake.target_gate == 0
    assert wake.class == "input-needed"
    assert wake.class_election == "sender"
    assert wake.prompt =~ request.id
    assert wake.prompt =~ request.question
    assert wake.prompt =~ request.assignment_id

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "decision_request_asked" and event.subject == request.id
           end) == 1

    assert %{code: "invalid"} =
             Escalation.ask(
               ctx.db,
               agent_call(ctx.raiser, %{question: "self"}, %{
                 verb: "ask",
                 session_key: ctx.raiser.session_key
               })
             )

    assert %{code: "not_session"} =
             Escalation.ask(ctx.db, %{
               verb: "ask",
               origin: "user:flynn",
               principal: {:user, "flynn"},
               session_key: asked.session_key,
               params: %{question: "user ask"}
             })

    assert %{code: "not_found"} =
             Escalation.ask(
               ctx.db,
               agent_call(ctx.raiser, %{question: "foreign", assignment_id: "a-agent-foreign"}, %{
                 verb: "ask",
                 session_key: asked.session_key
               })
             )
  end

  test "complete agent id grants session answer standing with private refusals and idempotency",
       ctx do
    asked = session(ctx.db, "answer-target", "other")
    stranger = session(ctx.db, "answer-stranger", "third")

    request =
      Escalation.ask(
        ctx.db,
        agent_call(ctx.raiser, %{question: "Ship behind a flag?"}, %{
          verb: "ask",
          session_key: asked.session_key
        })
      )

    {:decision_pending, statute_id} =
      open(ctx, call(ctx.raiser, %{assignment_id: "answer-wrong-kind"}), statute())

    not_found = %{code: "not_found", message: "decision request not found"}

    assert ^not_found =
             Escalation.answer(
               ctx.db,
               agent_call(stranger, %{request: "dr_missing", answer: "guess"}, %{verb: "answer"})
             )

    assert ^not_found =
             Escalation.answer(
               ctx.db,
               agent_call(stranger, %{request: statute_id, answer: "wrong kind"}, %{
                 verb: "answer"
               })
             )

    process_request =
      Escalation.ask(
        ctx.db,
        agent_call(ctx.raiser, %{question: "Process answer?"}, %{
          verb: "ask",
          session_key: asked.session_key
        })
      )

    process_call = %{
      verb: "answer",
      origin: "process:ci",
      principal: {:process, "ci"},
      params: %{request: process_request.id, answer: "process answer"}
    }

    assert %{status: "answered", answered_by: "process:ci", answer: "process answer"} =
             process_answer = Escalation.answer(ctx.db, process_call)

    assert ^process_answer = Escalation.answer(ctx.db, process_call)

    assert [process_wake] =
             Enum.filter(
               notification_wakes(ctx),
               &(&1.session_key == ctx.raiser.session_key and
                   String.contains?(&1.prompt, process_request.id))
             )

    assert process_wake.prompt =~ "answered by process:ci"

    assert ^not_found =
             Escalation.answer(ctx.db, %{
               verb: "answer",
               origin: "user:flynn",
               principal: {:user, "flynn"},
               params: %{request: request.id, answer: "asker owner is not the expecter"}
             })

    assert %{code: "not_owner", message: fake_rule} =
             Escalation.rule(
               ctx.db,
               agent_call(stranger, %{request: "dr_missing", decision: "allow"}, %{verb: "rule"})
             )

    assert %{code: "not_owner", message: agent_rule} =
             Escalation.rule(
               ctx.db,
               agent_call(stranger, %{request: request.id, decision: "allow"}, %{verb: "rule"})
             )

    assert %{code: "not_owner", message: statute_rule} =
             Escalation.rule(
               ctx.db,
               agent_call(stranger, %{request: statute_id, decision: "allow"}, %{verb: "rule"})
             )

    assert fake_rule == agent_rule
    assert agent_rule == statute_rule

    assert %{code: "invalid", message: ruled_message} =
             Escalation.rule(
               ctx.db,
               agent_call(stranger, %{request: request.id, decision: "allow"}, %{verb: "rule"}),
               authorized: true
             )

    assert ruled_message =~ "answered, not ruled"

    assert %{code: "invalid", message: waived_message} =
             Escalation.waive(
               ctx.db,
               agent_call(stranger, %{request: request.id}, %{verb: "waive"}),
               authorized: true
             )

    assert waived_message =~ "answered, not waived"

    answered =
      Escalation.answer(
        ctx.db,
        agent_call(stranger, %{request: request.id, answer: "  behind a flag  "}, %{
          verb: "answer"
        })
      )

    assert answered.status == "answered"
    assert answered.answer == "behind a flag"
    assert answered.answered_by == "session:" <> stranger.session_key
    assert is_integer(answered.answered_at)
    assert answered.decision == nil
    assert answered.ruling_fact_id == nil
    assert answered.consumed_at == nil

    assert ^answered =
             Escalation.answer(
               ctx.db,
               agent_call(stranger, %{request: request.id, answer: "behind a flag"}, %{
                 verb: "answer"
               })
             )

    assert %{code: "not_open"} =
             Escalation.answer(
               ctx.db,
               agent_call(stranger, %{request: request.id, answer: "changed"}, %{verb: "answer"})
             )

    assert %{code: "not_open"} =
             Escalation.answer(
               ctx.db,
               agent_call(asked, %{request: request.id, answer: "behind a flag"}, %{
                 verb: "answer"
               })
             )

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "decision_request_answered" and event.subject == request.id
           end) == 1

    response_wakes =
      notification_wakes(ctx)
      |> Enum.filter(
        &(&1.session_key == ctx.raiser.session_key and String.contains?(&1.prompt, request.id))
      )

    assert [wake] = response_wakes
    assert wake.target_gate == 0
    assert wake.class == "fyi"
    assert wake.class_election == "classifier"
    assert wake.delivery_rule == "notice-batching-v1 r2"
    assert wake.prompt =~ "behind a flag"

    user_request =
      Escalation.ask(
        ctx.db,
        agent_call(ctx.raiser, %{question: "Human response?"}, %{
          verb: "ask",
          session_key: asked.session_key
        })
      )

    assert %{status: "answered", answered_by: "user:other"} =
             Escalation.answer(ctx.db, %{
               verb: "answer",
               origin: "user:other",
               principal: {:user, "other"},
               params: %{request: user_request.id, answer: "human answer"}
             })
  end

  test "return preserves the immutable question and exact replay emits one terminal wake", ctx do
    asked = session(ctx.db, "return-target", "other")
    responder = session(ctx.db, "return-responder", "third")

    request =
      Escalation.ask(
        ctx.db,
        agent_call(ctx.raiser, %{question: "Which schema boundary?"}, %{
          verb: "ask",
          session_key: asked.session_key
        })
      )

    assert %{code: "invalid"} =
             Escalation.return_request(
               ctx.db,
               agent_call(responder, %{request: request.id, reason: "  "}, %{verb: "return"})
             )

    returned =
      Escalation.return_request(
        ctx.db,
        agent_call(
          responder,
          %{request: request.id, reason: "  name the predecessor and rollback boundary  "},
          %{verb: "return"}
        )
      )

    assert returned.status == "returned"
    assert returned.question == request.question
    assert returned.context == request.context
    assert returned.assignment_id == request.assignment_id
    assert returned.raiser_session_key == request.raiser_session_key
    assert returned.expecter_session_key == request.expecter_session_key
    assert returned.return_reason == "name the predecessor and rollback boundary"
    assert returned.returned_by == "session:" <> responder.session_key
    assert is_integer(returned.returned_at)
    assert returned.answer == nil

    assert ^returned =
             Escalation.return_request(
               ctx.db,
               agent_call(
                 responder,
                 %{request: request.id, reason: "name the predecessor and rollback boundary"},
                 %{verb: "return"}
               )
             )

    assert %{code: "not_open"} =
             Escalation.return_request(
               ctx.db,
               agent_call(responder, %{request: request.id, reason: "different"}, %{
                 verb: "return"
               })
             )

    assert [listed] =
             Escalation.list(
               ctx.db,
               agent_call(ctx.raiser, %{}, %{verb: "decision-requests"}),
               "returned"
             )

    assert listed.id == returned.id
    assert listed.return_reason == returned.return_reason
    assert listed.returned_by == returned.returned_by

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "decision_request_returned" and event.subject == request.id
           end) == 1

    response_wakes =
      notification_wakes(ctx)
      |> Enum.filter(&(&1.session_key == ctx.raiser.session_key))

    assert [wake] = response_wakes
    assert wake.target_gate == 0
    assert wake.class == "fyi"
    assert wake.class_election == "classifier"
    assert wake.delivery_rule == "notice-batching-v1 r2"
    assert wake.prompt =~ returned.return_reason
  end

  test "answer and return CAS admit one winner and agent fields are kind-fenced", ctx do
    asked = session(ctx.db, "race-target", "other")
    responder = session(ctx.db, "race-responder", "third")

    request =
      Escalation.ask(
        ctx.db,
        agent_call(ctx.raiser, %{question: "Race?"}, %{
          verb: "ask",
          session_key: asked.session_key
        })
      )

    answer_task =
      Task.async(fn ->
        Escalation.answer(
          ctx.db,
          agent_call(responder, %{request: request.id, answer: "yes"}, %{verb: "answer"})
        )
      end)

    return_task =
      Task.async(fn ->
        Escalation.return_request(
          ctx.db,
          agent_call(responder, %{request: request.id, reason: "unclear"}, %{verb: "return"})
        )
      end)

    outcomes = Task.await_many([answer_task, return_task])
    assert Enum.count(outcomes, &(Map.get(&1, :status) in ["answered", "returned"])) == 1
    assert Enum.count(outcomes, &(Map.get(&1, :code) == "not_open")) == 1

    terminal = Escalation.raw_by_id(ctx.db, request.id)
    assert terminal.status in ["answered", "returned"]

    assert {:ok, [["decision-request-filed"]]} =
             DB.query(ctx.db, "SELECT kind FROM condition_facts WHERE scope=?1", [request.id])

    assert Enum.count(EventLog.lifecycle_events(ctx.db), fn event ->
             event.subject == request.id and
               event.kind in ["decision_request_answered", "decision_request_returned"]
           end) == 1

    assert length(notification_wakes(ctx)) == 2

    invalid_rows = [
      """
      INSERT INTO decision_requests
        (id,kind,raiserId,raiserSessionKey,ownerUserId,expecterSessionKey,
         expecterUserId,raisedAt,deadlineAt,question,context,status)
      VALUES
        ('dr_agent_deadline','agent','session:asker','asker','owner','asked',
         'asked-owner',1,2,'q','{}','open')
      """,
      """
      INSERT INTO decision_requests
        (id,kind,raiserId,ownerUserId,raisedAt,deadlineAt,statuteName,actionKey,
         question,context,status,answer)
      VALUES
        ('dr_statute_answer','statute','session:asker','owner',1,2,'law','action',
         'q','{}','open','not allowed')
      """,
      """
      INSERT INTO decision_requests
        (id,kind,raiserId,raiserSessionKey,ownerUserId,expecterSessionKey,
         expecterUserId,raisedAt,question,context,status,answer)
      VALUES
        ('dr_agent_incomplete_answer','agent','session:asker','asker','owner','asked',
         'asked-owner',1,'q','{}','answered','yes')
      """,
      """
      INSERT INTO decision_requests
        (id,kind,raiserId,raiserSessionKey,ownerUserId,expecterSessionKey,
         expecterUserId,raisedAt,question,context,status,returnedBy,returnReason,returnedAt)
      VALUES
        ('dr_agent_blank_return','agent','session:asker','asker','owner','asked',
         'asked-owner',1,'q','{}','returned','session:asked','   ',2)
      """
    ]

    Enum.each(invalid_rows, fn sql ->
      assert {:error, %DB.Error{message: message}} = DB.query(ctx.db, sql)
      assert message =~ "CHECK constraint failed"
    end)
  end

  test "escalation-ruled remains substrate-reserved", ctx do
    assert {:error, %{code: "reserved_kind"}} =
             ConditionFacts.file(ctx.db, ctx.scheduler, %{
               kind: "escalation-ruled",
               scope: "dr_fake",
               origin: "agent:raiser"
             })
  end

  defp terminal_mutation(ctx, request_id, :rule, opts) do
    Escalation.operator_rule(
      ctx.db,
      owner_operator_rule(request_id, %{decision: "accept"}),
      opts
    )
  end

  defp terminal_mutation(ctx, request_id, :withdraw, opts) do
    Escalation.operator_withdraw(
      ctx.db,
      %{
        origin: "user:flynn",
        principal: {:user, "flynn"},
        params: %{request: request_id, reason: "race withdrawal"}
      },
      opts
    )
  end

  defp terminal_mutation(ctx, request_id, :supersede, opts) do
    Escalation.operator_ask(
      ctx.db,
      operator_call(ctx.raiser, %{
        question: "race replacement #{request_id}?",
        supersedes: request_id
      }),
      opts
    )
  end

  defp duplicate_terminal_wake(db, request_id) do
    DB.query(
      db,
      """
      INSERT INTO wakes
        (wakeId,sessionKey,targetRole,origin,prompt,consumer,dueAt,state,createdAt,
         firedAt,reresolve,reresolveSeed,reresolveRung,conditionKind,conditionScope,
         conditionAfterId,firedBy,creatorSessionKey,rumination,work_item_id,
         assignmentId,canceledAt,targetGate)
      SELECT
        ?2,sessionKey,targetRole,origin,prompt,consumer,dueAt,state,createdAt,
        firedAt,reresolve,reresolveSeed,reresolveRung,conditionKind,conditionScope,
        conditionAfterId,firedBy,creatorSessionKey,rumination,work_item_id,
        assignmentId,canceledAt,targetGate
      FROM wakes
      WHERE conditionKind='escalation-ruled' AND conditionScope=?1
      """,
      [request_id, "w_duplicate_#{Tightbeam.Id.uuid4()}"]
    )
  end

  defp wait_until_waiting!(task, attempts \\ 100)

  defp wait_until_waiting!(task, attempts) when attempts > 0 do
    case Process.info(task.pid, :status) do
      {:status, :waiting} ->
        :ok

      _ ->
        Process.sleep(1)
        wait_until_waiting!(task, attempts - 1)
    end
  end

  defp wait_until_waiting!(_task, 0), do: flunk("terminal mutation did not reach DB wait")

  defp session(db, name, owner) do
    Org.create(db, %{
      session_key: "agent:#{name}:app",
      display_name: name,
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end

  defp call(session, params) do
    %{
      verb: "attest",
      origin: "agent:raiser",
      principal: {:session, session.session_key},
      session_key: nil,
      params: params
    }
  end

  test "migration terminal census scans lifecycle once as request population grows", ctx do
    :ok =
      DB.execute(ctx.db, """
      WITH RECURSIVE history(n) AS (
        VALUES(1) UNION ALL SELECT n + 1 FROM history WHERE n < 25000
      )
      INSERT INTO lifecycle_events(ts, kind, subject, detail)
      SELECT n, 'unrelated-census-history', 'unrelated', NULL FROM history;
      """)

    for count <- [1, 16, 64] do
      seed_census_requests(ctx, count)
      reset_terminal_census(ctx.db)
      queries = run_terminal_census(ctx.db)
      assert [{sql, []}] = lifecycle_queries(queries)
      assert sql =~ "GROUP BY subject"
      assert {:ok, plan} = DB.query(ctx.db, "EXPLAIN QUERY PLAN " <> sql)
      assert Enum.count(plan, fn row -> List.last(row) =~ "SCAN lifecycle_events" end) == 1

      assert {:ok, [[0]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM decision_request_integrity_evidence")

      assert {:ok, [[25000]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM lifecycle_events WHERE kind='unrelated-census-history'"
               )

      assert [] == lifecycle_queries(run_terminal_census(ctx.db))
    end
  end

  test "migration census preserves missing duplicate malformed and consumed integrity evidence",
       ctx do
    [valid, missing, duplicate, malformed, consumed] = seed_census_requests(ctx, 5)
    reset_terminal_census(ctx.db)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "DELETE FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1",
               [missing.id]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events(ts,kind,subject) VALUES(1,'decision_request_ruled',?1)",
               [duplicate.id]
             )

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET options='not-json' WHERE id=?1", [
               malformed.id
             ])

    # Historical malformed row: seed under disabled CHECKs, then restore
    # enforcement before exercising either migration or runtime validation.
    :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=ON")

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE decision_requests SET status='consumed',consumedAt=1 WHERE id=?1",
               [consumed.id]
             )

    :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=OFF")

    # Unrelated kinds with the same subject must not contribute to cardinality.
    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events(ts,kind,subject) VALUES(1,'unrelated',?1)",
               [valid.id]
             )

    assert [_] = lifecycle_queries(run_terminal_census(ctx.db))

    assert {:ok, evidence} =
             DB.query(
               ctx.db,
               "SELECT requestId,shapeDigest,failingFields,firstSurface FROM decision_request_integrity_evidence ORDER BY requestId"
             )

    fields =
      Map.new(evidence, fn [id, _, fields, surface] ->
        assert surface == "migration-preflight"
        {id, JSON.decode!(fields)}
      end)

    assert fields == %{
             missing.id => ["rulingLifecycleEvent"],
             duplicate.id => ["rulingLifecycleEvent"],
             malformed.id => ["options"],
             consumed.id => ["lifecycleConsumption"]
           }

    # The ordinary runtime validator independently observes the same relation;
    # its evidence digest must agree with migration and create no new shape.
    for request <- [missing, duplicate, malformed, consumed] do
      assert %{code: "decision_request_integrity_invalid"} = operator_request(ctx, request.id)
    end

    assert %{id: id} = operator_request(ctx, valid.id)
    assert id == valid.id

    assert {:ok, ^evidence} =
             DB.query(
               ctx.db,
               "SELECT requestId,shapeDigest,failingFields,firstSurface FROM decision_request_integrity_evidence ORDER BY requestId"
             )

    # Runtime must still see a mutation after the migration map has gone away.
    assert {:ok, _} =
             DB.query(
               ctx.db,
               "DELETE FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1",
               [valid.id]
             )

    assert %{code: "decision_request_integrity_invalid"} = operator_request(ctx, valid.id)
  end

  test "census query failure and later failure roll back epoch and evidence before retry", ctx do
    [request] = seed_census_requests(ctx, 1)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "DELETE FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1",
               [request.id]
             )

    reset_terminal_census(ctx.db)

    assert {:error, _} =
             DB.transaction(ctx.db, fn txn ->
               :ok =
                 DB.Txn.exec(
                   txn,
                   "ALTER TABLE lifecycle_events RENAME TO hidden_lifecycle_events"
                 )

               Escalation.ensure_terminal_parity_in_txn(txn, 1234, true)
             end)

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM decision_request_terminal_epoch")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_request_integrity_evidence")

    assert {:error, _} =
             DB.transaction(ctx.db, fn txn ->
               :ok = Escalation.ensure_terminal_parity_in_txn(txn, 1234, true)
               raise DB.Error, message: "failure after terminal census"
             end)

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM decision_request_terminal_epoch")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_request_integrity_evidence")

    assert [_] = lifecycle_queries(run_terminal_census(ctx.db))

    assert {:ok, [[1234]]} =
             DB.query(ctx.db, "SELECT activatedAt FROM decision_request_terminal_epoch")

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_request_integrity_evidence")

    assert [] == lifecycle_queries(run_terminal_census(ctx.db))
  end

  defp seed_census_requests(ctx, count) do
    for n <- 1..count do
      request =
        Escalation.operator_ask(
          ctx.db,
          operator_call(ctx.raiser, %{question: "census #{count}/#{n}?"})
        )

      Escalation.operator_rule(ctx.db, owner_operator_rule(request.id, %{decision: "accept"}))
    end
  end

  defp reset_terminal_census(db) do
    :ok =
      DB.execute(db, """
      UPDATE schema_stamp SET shape='operator-decision-requests-v1';
      DELETE FROM decision_request_terminal_epoch;
      DELETE FROM decision_request_integrity_evidence;
      UPDATE decision_requests SET ruledViaPrincipal=NULL, ruledViaSessionState=NULL;
      """)
  end

  defp run_terminal_census(db) do
    observer = self()
    ref = make_ref()

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               traced =
                 DB.Txn.observe_queries(txn, fn {:sql_query, sql, params} ->
                   send(observer, {ref, sql, params})
                 end)

               Escalation.ensure_terminal_parity_in_txn(traced, 1234, true)
             end)

    drain_census_queries(ref)
  end

  defp drain_census_queries(ref) do
    receive do
      {^ref, sql, params} -> [{sql, params} | drain_census_queries(ref)]
    after
      0 -> []
    end
  end

  defp lifecycle_queries(queries) do
    Enum.filter(queries, fn {sql, _} -> String.contains?(sql, "FROM lifecycle_events") end)
  end

  defp agent_call(session, params, overrides \\ %{}) do
    Map.merge(
      %{
        verb: "ask",
        origin: "session:" <> session.session_key,
        principal: {:session, session.session_key},
        session_key: nil,
        params: params
      },
      overrides
    )
  end

  defp table_count(db, table) do
    {:ok, [[count]]} = DB.query(db, "SELECT COUNT(*) FROM #{table}")
    count
  end

  defp statute, do: %{name: "review", text: "owner denied review"}

  defp escalation_ctx, do: %{question: "Allow this action?", options: nil}

  defp open(ctx, call, statute) do
    Escalation.escalate(ctx.db, call, statute, escalation_ctx())
  end

  defp start_busy_turn(db, session_key) do
    {:appended, message} =
      Projection.append(db, %{
        session_key: session_key,
        role: "user",
        content: "[from test:escalation]\n\nHold the decision notice recipient.",
        sender: "test:escalation"
      })

    {:ok, _seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: message.id,
        origin: "test:escalation",
        prompt: "Hold the decision notice recipient."
      })

    assert {:ok, turn} = Ledger.claim_next(db, session_key, "escalation-notice-clear-test")
    turn
  end

  defp finish_busy_turn(db, turn) do
    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
  end

  defp rule_call(id, decision) do
    %{
      origin: "user:flynn",
      principal: {:user, "flynn"},
      params: %{request_id: id, decision: decision}
    }
  end

  describe "operator requests name their project" do
    test "the wire passes operator-ask links under the names rule facts read" do
      assert Tightbeam.Wire.Router.atomize_params_for_test("operator-ask", %{
               "question" => "q?",
               "project" => "Tightbeam",
               "assignment" => "asg_1",
               "work_item" => "wi_1"
             }) == %{
               question: "q?",
               project: "Tightbeam",
               assignment_id: "asg_1",
               work_item_id: "wi_1"
             }
    end

    test "an ask naming no assignment or work item is refused with no effects", ctx do
      before = operator_request_count(ctx.db)

      assert %{code: "invalid", message: message} =
               Escalation.operator_ask(
                 ctx.db,
                 bare_operator_call(ctx.raiser, %{question: "unlinked?", project: "Tightbeam"})
               )

      assert message =~ "--assignment or --work-item"

      assert operator_request_count(ctx.db) == before

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM condition_facts WHERE kind='decision-request-filed'"
               )
    end

    test "assignment alone needs an existing same-owner work item and refuses without effects",
         ctx do
      insert_assignment!(ctx.db, "a-association", ctx.raiser.session_key, "open")
      other = session(ctx.db, "foreign-association-holder", "someone-else")
      insert_assignment!(ctx.db, "a-foreign", other.session_key, "open")
      insert_work_item!(ctx.db, "wi-foreign-association", "someone-else")

      before =
        Enum.map(["decision_requests", "condition_facts", "wakes"], &table_count(ctx.db, &1))

      ask = fn id ->
        Escalation.operator_ask(
          ctx.db,
          bare_operator_call(ctx.raiser, %{question: "proceed?", assignment_id: id})
        )
      end

      assert %{code: "not_owner"} = ask.("a-foreign")

      {:ok, _} =
        DB.query(ctx.db, "UPDATE assignments SET workItemId=NULL WHERE id='a-association'")

      assert %{code: "invalid", message: message} = ask.("a-association")
      assert message =~ "--work-item"

      for {work_item, code} <- [
            {"wi-foreign-association", "not_owner"}
          ] do
        {:ok, _} =
          DB.query(ctx.db, "UPDATE assignments SET workItemId=?1 WHERE id='a-association'", [
            work_item
          ])

        assert %{code: ^code} = ask.("a-association")
      end

      assert Enum.map(["decision_requests", "condition_facts", "wakes"], &table_count(ctx.db, &1)) ==
               before

      {:ok, _} =
        DB.query(ctx.db, "UPDATE assignments SET workItemId=?1 WHERE id='a-association'", [
          @fixture_work_item
        ])

      assert %{id: id} = ask.("a-association")

      assert %{project: nil, project_attribution: "unresolved", work_item_id: @fixture_work_item} =
               operator_request(ctx, id)
    end

    test "a work-item ask records and lists its project", ctx do
      request =
        Escalation.operator_ask(
          ctx.db,
          bare_operator_call(ctx.raiser, %{
            question: "ship it?",
            project: " Tightbeam ",
            work_item_id: @fixture_work_item
          })
        )

      assert %{
               project: "Tightbeam",
               project_attribution: "known",
               project_unresolved_reason: nil,
               work_item_id: @fixture_work_item,
               association_status: "work-item",
               assignment_id: nil
             } = listed(ctx, request.id, "open")

      assert %{project: "Tightbeam", work_item_id: @fixture_work_item} =
               Escalation.get(ctx.db, bare_operator_call(ctx.raiser, %{}), request.id)
    end

    test "an assignment ask records the assignment's work item and survives its removal", ctx do
      insert_assignment!(ctx.db, "a-project", ctx.raiser.session_key, "open")

      {:ok, _} =
        DB.query(ctx.db, "UPDATE assignments SET workItemId=?1 WHERE id='a-project'", [
          @fixture_work_item
        ])

      request =
        Escalation.operator_ask(
          ctx.db,
          bare_operator_call(ctx.raiser, %{
            question: "which window?",
            project: "Tightbeam",
            assignment: "a-project"
          })
        )

      assert %{
               project: "Tightbeam",
               assignment_id: "a-project",
               work_item_id: @fixture_work_item,
               association_status: "assignment"
             } = listed(ctx, request.id, "open")

      count = length(Escalation.list(ctx.db, bare_operator_call(ctx.raiser, %{}), "all"))
      {:ok, _} = DB.query(ctx.db, "DELETE FROM assignments WHERE id='a-project'", [])

      assert %{
               status: "open",
               project: "Tightbeam",
               project_attribution: "known",
               assignment_id: "a-project",
               work_item_id: @fixture_work_item,
               association_status: "assignment-removed"
             } = listed(ctx, request.id, "open")

      assert length(Escalation.list(ctx.db, bare_operator_call(ctx.raiser, %{}), "all")) ==
               count
    end

    test "dual references must agree and every reference must resolve", ctx do
      insert_assignment!(ctx.db, "a-dual", ctx.raiser.session_key, "open")
      insert_work_item!(ctx.db, "wi-other", "flynn")
      insert_work_item!(ctx.db, "wi-foreign", "someone-else")

      {:ok, _} =
        DB.query(ctx.db, "UPDATE assignments SET workItemId=?1 WHERE id='a-dual'", [
          @fixture_work_item
        ])

      before = operator_request_count(ctx.db)

      ask = fn params ->
        Escalation.operator_ask(
          ctx.db,
          bare_operator_call(
            ctx.raiser,
            Map.merge(%{question: "refs #{inspect(params)}?", project: "Tightbeam"}, params)
          )
        )
      end

      assert %{code: "invalid"} = ask.(%{assignment: "a-dual", work_item_id: "wi-other"})
      assert %{code: "not_found"} = ask.(%{work_item_id: "wi-missing"})
      assert %{code: "not_owner"} = ask.(%{work_item_id: "wi-foreign"})
      assert %{code: "not_found"} = ask.(%{assignment_id: "a-missing"})
      assert operator_request_count(ctx.db) == before

      assert %{id: id} = ask.(%{assignment_id: "a-dual", work_item: @fixture_work_item})

      assert %{work_item_id: @fixture_work_item, association_status: "assignment"} =
               listed(ctx, id, "open")
    end

    test "legacy requests without a recorded project stay listed with a truthful reason", ctx do
      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO decision_requests
            (id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
             raisedAt, deadlineAt, actionKey, question, options, context, status, rowSchemaRevision)
          VALUES ('dr_legacy', 'operator', 'agent:raiser', ?1, 'flynn', 'a-gone',
                  1, 2, 'legacy-key', 'old question?', '[{"label":"accept"}]',
                  '{"note":null,"supersedes":null}', 'open', 2)
          """,
          [ctx.raiser.session_key]
        )

      assert %{
               id: "dr_legacy",
               status: "open",
               project: nil,
               project_attribution: "unresolved",
               project_unresolved_reason: reason,
               assignment_id: "a-gone",
               work_item_id: nil,
               association_status: "assignment-removed"
             } = listed(ctx, "dr_legacy", "open")

      assert reason =~ "no project was recorded"
      assert reason =~ "a-gone no longer exists"
    end

    test "every request kind carries project attribution", ctx do
      target = session(ctx.db, "attribution-target", "flynn")

      agent_request =
        Escalation.ask(
          ctx.db,
          agent_call(ctx.raiser, %{question: "which route?"}, %{
            verb: "ask",
            session_key: target.session_key
          })
        )

      {:decision_pending, statute_id} =
        open(ctx, call(ctx.raiser, %{kind: "completion"}), statute())

      for id <- [agent_request.id, statute_id] do
        assert %{
                 project: nil,
                 project_attribution: "unresolved",
                 project_unresolved_reason: reason,
                 association_status: _
               } =
                 ctx.db
                 |> Escalation.list(bare_operator_call(ctx.raiser, %{}), "all",
                   owner_user_id: "flynn"
                 )
                 |> Enum.find(&(&1.id == id))

        assert is_binary(reason) and reason != ""
      end
    end
  end

  defp operator_call(session, params) do
    linked? =
      Enum.any?(
        [:assignment, :assignment_id, :work_item, :work_item_id],
        &Map.has_key?(params, &1)
      )

    params =
      params
      |> Map.put_new(:project, @fixture_project)
      |> then(&if(linked?, do: &1, else: Map.put(&1, :work_item_id, @fixture_work_item)))

    bare_operator_call(session, params)
  end

  defp bare_operator_call(session, params) do
    %{
      verb: "operator-ask",
      origin: "agent:raiser",
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params: params
    }
  end

  defp insert_work_item!(db, id, owner_user_id) do
    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO work_items (id,title,ownerUserId,createdByUser,createdAt) VALUES (?1,'fixture work',?2,?2,1)",
        [id, owner_user_id]
      )
  end

  defp operator_request_count(db) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM decision_requests WHERE kind='operator'")

    count
  end

  defp listed(ctx, id, status \\ "all") do
    ctx.db
    |> Escalation.list(bare_operator_call(ctx.raiser, %{}), status)
    |> Enum.find(&(&1.id == id))
  end

  defp start_gateway_scheduler(ctx, name \\ nil) do
    name = name || :"escalation_gateway_scheduler_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Wakes,
       db: ctx.db,
       name: name,
       tick_ms: 60_000,
       deliver: fn wake ->
         Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
           db: ctx.db,
           wake_id: wake.wake_id,
           sender: wake.origin,
           target_gate: if(wake.target_gate == 0, do: nil, else: wake),
           fire_wake_in_txn: wake.origin == "process:tightbeam",
           wake_scheduler: name
         )
       end},
      id: name
    )

    name
  end

  defp turn_count(db, wake_id) do
    {:ok, [[count]]} = DB.query(db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake_id])
    count
  end

  defp owner_operator_rule(id, params) do
    %{
      verb: "operator-rule",
      origin: "user:flynn",
      principal: {:user, "flynn"},
      transport_session_key: nil,
      params: Map.put(params, :request, id)
    }
  end

  defp operator_request(ctx, id) do
    Escalation.get(ctx.db, owner_operator_rule(id, %{}), id)
  end

  defp insert_assignment!(db, id, holder_key, state) do
    :ok =
      DB.execute(
        db,
        "INSERT INTO assignments (id,subject,holderKey,holderFallback,openedBySession,openedAt,state,workItemId) VALUES ('#{id}','linked','#{holder_key}',0,'#{holder_key}',1,'open','#{@fixture_work_item}')"
      )

    if state == "closed" do
      assert %{id: ^id, state: "closed", outcome: "revoked"} =
               Tightbeam.Assignments.__handle__(db, "revoke-assignment", %{
                 verb: "revoke-assignment",
                 origin: "agent:#{holder_key}",
                 principal: {:session, holder_key},
                 params: %{
                   assignment_id: id,
                   reason: "closed assignment refusal fixture"
                 }
               })
    end
  end

  defp request(ctx, id) do
    Escalation.get(ctx.db, rule_call(id, "allow"), id, owner_user_id: "flynn")
  end

  # Read the durable notification sources, excluding their batch carriers.
  defp notification_wakes(ctx) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT wakeId FROM wakes WHERE targetGate = 0 AND digest = 0 ORDER BY rowid"
      )

    Enum.map(rows, fn [wake_id] -> Wakes.get(ctx.db, wake_id) end)
  end

  defp ruling_wake(ctx, id) do
    Wakes.schedule(ctx.db, %{
      session_key: ctx.raiser.session_key,
      origin: "agent:raiser",
      prompt: "re-adjudicate",
      due_at: System.system_time(:millisecond) + 60_000,
      condition_kind: "escalation-ruled",
      condition_scope: id,
      creator_session_key: ctx.raiser.session_key
    })
  end
end
