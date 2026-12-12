defmodule Tightbeam.Firehose.PublisherTest do
  use Tightbeam.TestCase, async: false

  setup do
    previous = Application.get_env(:tightbeam, :wait_links_enabled)
    Application.put_env(:tightbeam, :wait_links_enabled, true)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :wait_links_enabled),
        else: Application.put_env(:tightbeam, :wait_links_enabled, previous)
    end)

    :ok
  end

  alias Tightbeam.{
    ConnRegistry,
    DB,
    Dispatch,
    Escalation,
    Gateway,
    Ledger,
    Org,
    Projection,
    StateResources,
    Wakes
  }

  alias Tightbeam.NoticeBatcher
  alias Tightbeam.Firehose.{Hub, Publisher}

  # A database stand-in whose every call exits with the reason it was given.
  defmodule ExitingDB do
    use GenServer
    def start_link({name, reason}), do: GenServer.start_link(__MODULE__, reason, name: name)
    @impl true
    def init(reason), do: {:ok, reason}
    @impl true
    def handle_call(_request, _from, :raise), do: raise("callback failed secret-marker")
    def handle_call(_request, _from, reason), do: {:stop, reason, reason}
  end

  defmodule LaneStub do
    use GenServer

    def start_link(opts),
      do: GenServer.start_link(__MODULE__, :ok, name: Keyword.fetch!(opts, :name))

    def init(:ok), do: {:ok, :ok}
    def handle_call({:ensure_lane, _session_key}, _from, state), do: {:reply, :ok, state}
    def handle_call({:fire_matching, _fact_id}, _from, state), do: {:reply, :ok, state}
  end

  setup do
    start_supervised!({Hub, name: Hub})
    :ok = Hub.register(Hub, self(), %{mode: :all, user_id: "carla", is_admin: true})
    :ok
  end

  test "Gateway winning fire publishes once and rollback or caller ownership excludes it" do
    db = :firehose_gateway_winning_fire_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla',1,1)")
    register_testhost(db)
    target = Org.personal_session_key("carla")

    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({LaneStub, name: Tightbeam.LaneManager})

    assert {:ok, _} =
             Ledger.enqueue(db, %{
               session_key: target,
               message_id: "firehose-busy-boundary",
               origin: "user:carla",
               prompt: "hold recipient busy"
             })

    assert {:ok, busy_turn} = Ledger.claim_next(db, target, "lane:firehose-boundary")

    wake =
      Wakes.schedule(db, %{
        session_key: target,
        origin: "process:tightbeam",
        prompt: "synthetic winning fire",
        due_at: 1
      })

    _seed_notices = observed_classes()
    opts = [wake_id: wake.wake_id, fire_wake_in_txn: true]

    assert {:error, %RuntimeError{message: "rollback winning fire"}} =
             DB.transaction(db, fn txn ->
               assert {:staged, _source} =
                        Gateway.deliver_prompt_in_txn(txn, target, wake.origin, wake.prompt, opts)

               assert [["pending"]] =
                        DB.Txn.q(txn, "SELECT state FROM wakes WHERE wakeId=?1", [wake.wake_id])

               raise "rollback winning fire"
             end)

    assert Wakes.get(db, wake.wake_id).state == "pending"

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

    assert observed_classes() == []

    assert {:ok, {:staged, _source}} =
             DB.transaction(
               db,
               &Gateway.deliver_prompt_in_txn(&1, target, wake.origin, wake.prompt, opts)
             )

    assert NoticeBatcher.source_refs(db, wake.wake_id) == []
    assert Wakes.get(db, wake.wake_id).state == "pending"
    assert observed_classes() == []

    assert :ok =
             Ledger.finish(db, busy_turn.seq, "delivered", nil,
               owner_lease: busy_turn.owner_lease
             )

    _busy_terminal_notices = observed_classes()
    assert [carrier_id] = Wakes.materialize_digests(db)
    scheduler = start_delivery_scheduler(db)
    assert :ok = Wakes.fire_due(scheduler)

    assert [%{delivery_wake_id: ^carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, wake.wake_id)

    notices = observed_classes()
    assert "session.updated" in notices
    assert "wake.fired" in notices
    assert "message.created" in notices
    assert Wakes.get(db, wake.wake_id).state == "fired"

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

    assert {:ok, before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")

    assert {:ok, {:duplicate, _}} =
             DB.transaction(
               db,
               &Gateway.deliver_prompt_in_txn(&1, target, wake.origin, wake.prompt, opts)
             )

    assert observed_classes() == []
    assert {:ok, ^before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, ^before_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")

    assert {:ok, carrier_turn} = Ledger.claim_next(db, target, "lane:firehose-boundary")
    assert carrier_turn.wake_id == carrier_id
    _claim_notices = observed_classes()

    external =
      Wakes.schedule(db, %{
        session_key: target,
        origin: "process:tightbeam",
        prompt: "caller-owned fire",
        due_at: 2
      })

    _seed_notices = observed_classes()

    assert {:ok, {:staged, _source}} =
             DB.transaction(
               db,
               &Gateway.deliver_prompt_in_txn(&1, target, external.origin, external.prompt,
                 wake_id: external.wake_id,
                 fire_wake_in_txn: false
               )
             )

    assert Wakes.get(db, external.wake_id).state == "pending"

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM turns WHERE wakeId=?1", [external.wake_id])

    assert observed_classes() == []
  end

  test "work-item-create emits its committed routing wake once, never on keyed replay" do
    db = :firehose_work_item_create_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")
    register_testhost(db)
    assert observed_state_classes() == ["session.spawned"]

    handlers = Gateway.handlers(%{db: db})
    elect_work_item_reminders!(handlers)

    call = %{
      verb: "work-item-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{title: "Route this", idempotency_key: "firehose-create"}
    }

    assert {:ok, item} = Dispatch.dispatch(db, handlers, call)

    assert %{
             "class" => "wake.scheduled",
             "refs" => %{"wakeId" => wake_id, "workItemId" => work_item_id}
           } = receive_notice()

    assert work_item_id == item.id
    assert Wakes.get(db, wake_id).work_item_id == item.id
    assert %{"class" => "verb.accepted"} = receive_notice()
    assert %{"class" => "work_item.created"} = receive_notice()

    assert Tightbeam.WaitLinks.summaries(db, [item.id])[item.id].waiting == %{
             agent: false,
             time: false,
             event: false,
             userIds: []
           }

    principal = %{kind: "user", id: "carla", is_admin: true}

    for kind <- ["work-item", "session"], ended <- ["true", "false"] do
      id = if kind == "work-item", do: item.id, else: Wakes.get(db, wake_id).session_key
      {:ok, request} = Tightbeam.WaitLinks.request(%{"includeEnded" => ended}, kind, id)
      {:ok, page} = Tightbeam.WaitLinks.page(db, kind, id, principal, request)
      refute Enum.any?(page.items, &(&1[:id] == "wake:" <> wake_id))
    end

    assert StateResources.wake(StateResources.query_wake(db, wake_id))["waitOn"] == []

    declared = Gateway.handler_effects(%{db: db})["work-item-create"]
    observed = ["wake.scheduled", "work_item.created"]
    assert_effects_match!(declared, observed)

    assert_raise ArgumentError, ~r/missing=\["wake.scheduled"\]/, fn ->
      assert_effects_match!(List.delete(declared, "wake.scheduled"), observed)
    end

    assert {:ok, replay} = Dispatch.dispatch(db, handlers, call)
    assert replay.id == item.id
    assert %{"class" => "verb.accepted"} = receive_notice()
    refute_receive {:firehose_notice, %{"class" => "work_item.created"}}
    refute_receive {:firehose_notice, %{"class" => "wake.scheduled"}}
  end

  test "post declares the message effect its committed delivery actually emits" do
    db = :firehose_post_effect_db
    registry = :firehose_post_effect_registry
    lane = :firehose_post_effect_lane
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")
    register_testhost(db)
    assert observed_state_classes() == ["session.spawned"]
    start_supervised!({ConnRegistry, name: registry})
    start_supervised!({LaneStub, name: lane})

    Org.create(db, %{
      session_key: "post-target",
      display_name: "Post target",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Tightbeam.Model.new("fable")
    })

    assert observed_state_classes() == ["session.spawned"]

    assert :appended =
             Gateway.deliver_prompt(
               "post-target",
               "user:carla",
               "exact A1 post reproduction",
               db: db,
               conn_registry: registry,
               lane_manager: lane,
               sender: "user:carla",
               device_id: "device-1",
               client_message_id: "client-message-1",
               authenticated_device_message: true
             )

    assert %{
             "class" => "session.updated",
             "payload" => %{"mechanicalStatus" => "running", "sessionKey" => "post-target"}
           } = receive_notice()

    assert %{
             "class" => "message.created",
             "payload" => %{
               "content" => "[from user:carla]\n\nexact A1 post reproduction"
             }
           } = receive_notice()

    declared = Gateway.handler_effects(%{db: db})["post"]
    observed = ["message.created", "session.updated"]
    assert_effects_match!(declared, observed)

    assert_raise ArgumentError, ~r/missing=\["message.created", "session.updated"\]/, fn ->
      assert_effects_match!([], observed)
    end
  end

  test "per-verb effects match real wake, condition, dispatch, and attest outcomes" do
    db = :firehose_per_verb_effect_db
    scheduler = :firehose_per_verb_effect_scheduler
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")
    register_testhost(db)
    assert observed_state_classes() == ["session.spawned"]
    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({LaneStub, name: Tightbeam.LaneManager})

    Org.create(db, %{
      session_key: "effect-target",
      display_name: "Effect target",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Tightbeam.Model.new("fable")
    })

    Org.create(db, %{
      session_key: "effect-dispatcher",
      display_name: "Effect dispatcher",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Tightbeam.Model.new("fable")
    })

    assert observed_state_classes() == ["session.spawned", "session.spawned"]

    start_supervised!(
      {Wakes,
       db: db,
       name: scheduler,
       tick_ms: 60_000,
       deliver: fn wake ->
         Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
           db: db,
           wake_id: wake.wake_id,
           sender: wake.origin,
           target_gate: wake
         )
       end}
    )

    config = %{
      db: db,
      wake_scheduler: scheduler,
      wake_tick_ms: 1_000,
      base_dir: System.tmp_dir!()
    }

    handlers = Gateway.handlers(config)
    elect_work_item_reminders!(handlers)

    immediate_wake = %{
      verb: "wake",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: "effect-target",
      params: %{prompt: "immediate effect", after_ms: 0, idempotency_key: "effect-immediate"}
    }

    assert {:ok, %{wake_id: immediate_id}} = Dispatch.dispatch(db, handlers, immediate_wake)
    assert :ok = Wakes.fire_due(scheduler)
    assert %{state: "fired"} = Wakes.get(db, immediate_id)
    wake_observed = observed_state_classes()

    pending =
      Wakes.schedule(db, %{
        session_key: "effect-target",
        origin: "user:carla",
        prompt: "cancel effect",
        due_at: System.system_time(:millisecond) + 60_000
      })

    cancel_wake = %{
      verb: "wake",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{cancel_wake_id: pending.wake_id}
    }

    assert {:ok, %{canceled: true}} = Dispatch.dispatch(db, handlers, cancel_wake)

    assert_per_verb_effects!(
      config,
      "wake",
      wake_observed ++ observed_state_classes()
    )

    cancel_miss = put_in(cancel_wake, [:params, :cancel_wake_id], "w_missing_effect")
    assert {:ok, %{canceled: false}} = Dispatch.dispatch(db, handlers, cancel_miss)
    assert observed_classes() == ["verb.accepted"]

    {:ok, wake_turn} = Ledger.claim_next(db, "effect-target", "lane:effects")
    _ = observed_classes()

    :ok =
      Ledger.finish(db, wake_turn.seq, "delivered", nil, owner_lease: wake_turn.owner_lease)

    _ = observed_classes()

    _condition_wake =
      Wakes.schedule(db, %{
        session_key: "effect-target",
        origin: "user:carla",
        prompt: "condition effect",
        due_at: System.system_time(:millisecond) + 60_000,
        condition_kind: "effect-ready",
        condition_scope: "matrix"
      })

    condition = %{
      verb: "condition",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{kind: "effect-ready", scope: "matrix", idempotency_key: "effect-fact"}
    }

    assert {:ok, %{kind: "effect-ready"}} = Dispatch.dispatch(db, handlers, condition)
    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(scheduler)
    assert_per_verb_effects!(config, "condition", observed_state_classes())

    {:ok, condition_turn} = Ledger.claim_next(db, "effect-target", "lane:effects")
    _ = observed_classes()

    :ok =
      Ledger.finish(db, condition_turn.seq, "delivered", nil,
        owner_lease: condition_turn.owner_lease
      )

    _ = observed_classes()

    dispatch = %{
      verb: "dispatch",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: "effect-target",
      target_role: nil,
      role_fallback: false,
      params: %{subject: "Effect dispatch", brief: "Exercise every dispatch effect."}
    }

    assert {:ok, assignment} = Dispatch.dispatch(db, handlers, dispatch)
    dispatch_observed = observed_state_classes()

    # Keep the holder busy so the next dispatch stages its delivery as a wake.
    {:ok, running_turn} = Ledger.claim_next(db, "effect-target", "lane:effects")
    _ = observed_state_classes()

    work_item_create = %{
      verb: "work-item-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{title: "Exercise the linked dispatch effect"}
    }

    assert {:ok, work_item} = Dispatch.dispatch(db, handlers, work_item_create)
    _ = observed_classes()

    linked_dispatch = %{
      verb: "dispatch",
      origin: "agent:effect-dispatcher",
      principal: {:session, "effect-dispatcher"},
      session_key: "effect-target",
      target_role: nil,
      role_fallback: false,
      params: %{
        subject: "Effect linked dispatch",
        brief: "Exercise the committed internal wake path.",
        work_item_id: work_item.id
      }
    }

    assert {:ok, %{state: "open", workItemId: work_item_id} = linked} =
             Dispatch.dispatch(db, handlers, linked_dispatch)

    assert work_item_id == work_item.id
    refute Map.has_key?(linked, :rumination_required)
    linked_classes = observed_classes()

    assert linked_classes == [
             "wake.canceled",
             "message.created",
             "session_record_event.created",
             "session_record_event.created",
             "wake.scheduled",
             "work_item.updated",
             "verb.accepted",
             "assignment.opened"
           ]

    :ok =
      Ledger.finish(db, running_turn.seq, "delivered", nil, owner_lease: running_turn.owner_lease)

    _ = observed_state_classes()
    assert :ok = Wakes.fire_due(scheduler)
    dispatch_delivery_effects = observed_state_classes()

    dispatch_events =
      dispatch_observed ++ state_classes(linked_classes) ++ dispatch_delivery_effects

    # The staged delivery's asynchronous wake firing has its own wake.fired
    # event; the dispatch handler's declared effects describe its commit effects.
    assert "wake.fired" in dispatch_events

    assert_per_verb_effects!(
      config,
      "dispatch",
      Enum.reject(dispatch_events, &(&1 == "wake.fired"))
    )

    _staged_turn = finish_next_turn!(db, "effect-target", "lane:effects")

    tests_passed = %{
      verb: "attest",
      origin: "agent:effect-target",
      principal: {:session, "effect-target"},
      session_key: nil,
      params: %{
        assignment_id: assignment.id,
        kind: "verdict",
        verdict_kind: "tests-passed",
        note: "effect matrix tests passed"
      }
    }

    assert {:ok, %{attest: %{verdictKind: "tests-passed"}}} =
             Dispatch.dispatch(db, handlers, tests_passed)

    verdict_notices = drain_notices()
    assert Enum.count(verdict_notices, &(&1["class"] == "verb.accepted")) == 1

    published =
      verdict_notices
      |> Enum.filter(&match?({:ok, _}, Tightbeam.Firehose.Registry.fetch(&1["class"])))
      |> Enum.group_by(& &1["class"])

    assert %{"attest.filed" => [_attest_notice]} = published
    assert %{"message.created" => [opener_notice]} = published
    assert map_size(published) == 2

    assert opener_notice["payload"]["content"] ==
             "[verdict filed: tests-passed on #{assignment.id}: effect matrix tests passed]"

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND (consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb') OR (consumer='prompt' AND obligationRef LIKE 'assignment-inactivity-episode-v1:%'))",
               [assignment.id]
             )

    assert observed_state_classes() == []

    completion = %{
      verb: "attest",
      origin: "agent:effect-target",
      principal: {:session, "effect-target"},
      session_key: nil,
      params: %{assignment_id: assignment.id, kind: "completion", note: "effect matrix complete"}
    }

    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    commit = String.duplicate("a", 40)
    refs = [%{"repo" => "testhost:/synthetic/publisher-code", "commit" => commit}]
    test_pid = self()

    Application.put_env(:tightbeam, :commit_ref_command, fn executable, args, opts ->
      assert executable == "git"
      assert args == ["-C", "/synthetic/publisher-code", "cat-file", "-e", "#{commit}^{commit}"]
      assert opts == [stderr_to_stdout: true]
      send(test_pid, :synthetic_commit_ref_checked)
      {"", 0}
    end)

    review_call = %{
      dispatch
      | verb: "assign",
        session_key: "effect-dispatcher",
        params: %{
          subject: "Independent synthetic publisher review",
          reviews_assignment_id: assignment.id
        }
    }

    assert {:ok, review} = Dispatch.dispatch(db, handlers, review_call)
    assert review.holderKey != assignment.holderKey
    assert review.reviewsAssignmentId == assignment.id

    # The reviewer's opened notice is a stored message beside the transition.
    review_notices = observed_state_notices()
    assert map_size(review_notices) == 2

    assert %{"assignment.opened" => [_opened], "message.created" => [review_notice]} =
             review_notices

    assert review_notice["payload"]["sessionKey"] == review.holderKey
    assert review_notice["payload"]["content"] == "[assignment opened: #{review.id}]"

    clean = %{
      tests_passed
      | origin: "agent:effect-dispatcher",
        principal: {:session, "effect-dispatcher"},
        params: %{
          assignment_id: review.id,
          kind: "verdict",
          verdict_kind: "reviewed-clean",
          commit_refs: refs,
          note: "Synthetic review fixture"
        }
    }

    assert {:ok, %{attest: %{verdictKind: "reviewed-clean"}}} =
             Dispatch.dispatch(db, handlers, clean)

    blocked =
      tests_passed
      |> put_in([:params, :verdict_kind], "blocked")
      |> put_in([:params, :note], "effect matrix blocker")

    assert {:ok, %{attest: %{verdictKind: "blocked"}}} =
             Dispatch.dispatch(db, handlers, blocked)

    cleared =
      tests_passed
      |> put_in([:params, :verdict_kind], "cleared")
      |> put_in([:params, :note], "effect matrix blocker cleared")

    assert {:ok, %{attest: %{verdictKind: "cleared"}}} =
             Dispatch.dispatch(db, handlers, cleared)

    verified =
      tests_passed
      |> put_in([:params, :verdict_kind], "verified")
      |> put_in([:params, :commit_refs], refs)

    assert {:ok, %{attest: %{verdictKind: "verified"}}} =
             Dispatch.dispatch(db, handlers, verified)

    completion = put_in(completion, [:params, :commit_refs], refs)

    assert {:ok, %{assignment: %{state: "closed", outcome: "completed"}}} =
             Dispatch.dispatch(db, handlers, completion)

    completion_publications =
      assert_substrate_messages_created!(
        db,
        [
          {"effect-dispatcher",
           "[verdict filed: reviewed-clean on #{review.id}: Synthetic review fixture]"},
          {"effect-target",
           "[verdict filed: blocked on #{assignment.id}: effect matrix blocker]"},
          {"effect-target",
           "[verdict filed: cleared on #{assignment.id}: effect matrix blocker cleared]"},
          {"effect-target",
           "[verdict filed: verified on #{assignment.id}: effect matrix tests passed]"},
          {"effect-target", "[completion filed on #{assignment.id}: effect matrix complete]"},
          {"effect-target", "[assignment closed: #{assignment.id} — completed]"}
        ],
        [assignment.id, review.id]
      )

    completion_effects = notice_state_classes(completion_publications)
    asynchronous_delivery = ~w(session.updated wake.fired)

    # R01 keeps an unlinked verified verdict quiet, so no opener-turn delivery
    # effects accompany the durable attest and completion events.
    refute Enum.any?(asynchronous_delivery, &(&1 in completion_effects))

    completion_attest_effects =
      completion_effects
      |> Enum.reject(&(&1 in asynchronous_delivery))
      |> Enum.uniq()

    declared_attest_effects = Gateway.handler_effects(config)["attest"]

    # Without the removed inactivity deadline, this ordinary completion has
    # no pending wake to cancel. The blocked-completion case below still proves
    # that an attestation that cancels a real pending wake emits wake.canceled.
    assert "wake.canceled" in declared_attest_effects
    refute "wake.canceled" in completion_attest_effects

    assert_effects_match!(
      List.delete(declared_attest_effects, "wake.canceled"),
      completion_attest_effects
    )

    blocked_assignment_call = %{
      verb: "assign",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: "effect-target",
      target_role: nil,
      role_fallback: false,
      params: %{
        subject: "Close a blocked coordination assignment",
        effect_kind: "coordination"
      }
    }

    assert {:ok, blocked_assignment} = Dispatch.dispatch(db, handlers, blocked_assignment_call)
    assert "assignment.opened" in observed_state_classes()

    blocked_attest = %{
      verb: "attest",
      origin: "agent:effect-target",
      principal: {:session, "effect-target"},
      session_key: nil,
      params: %{
        assignment_id: blocked_assignment.id,
        kind: "cannot-proceed",
        note: "wait for the opener to decide"
      }
    }

    assert {:ok, %{cannotProceed: %{state: "standing"}}} =
             Dispatch.dispatch(db, handlers, blocked_attest)

    assert {:ok, [[blocked_wake_id]]} =
             DB.query(
               db,
               "SELECT decisionWakeId FROM assignment_cannot_proceed WHERE assignmentId=?1 AND state='standing'",
               [blocked_assignment.id]
             )

    assert %{state: "pending"} = Wakes.get(db, blocked_wake_id)

    blocked_attest_effects = observed_state_classes()
    assert "decision_request.opened" in blocked_attest_effects
    assert "message.created" in blocked_attest_effects
    assert "attest.filed" in blocked_attest_effects

    # A standing cannot-proceed blocks holder completion; the opener can still
    # revoke the assignment, which withdraws its pending decision wake.
    blocked_revoke = %{
      verb: "revoke-assignment",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{
        assignment_id: blocked_assignment.id,
        reason: "the opener ends the blocked work"
      }
    }

    assert {:ok, %{outcome: "revoked"}} = Dispatch.dispatch(db, handlers, blocked_revoke)

    blocked_notices = observed_state_notices()
    blocked_close_effects = Map.keys(blocked_notices)
    assert [closed] = blocked_notices["assignment.closed"]
    refute Map.has_key?(closed["refs"], "workItemId")

    assert Enum.sort(blocked_close_effects) ==
             Enum.sort([
               "assignment.closed",
               "decision_request.withdrawn",
               "message.created",
               "wake.canceled"
             ])

    assert_per_verb_effects!(config, "revoke-assignment", ["assignment.closed"])
    assert %{state: "canceled"} = Wakes.get(db, blocked_wake_id)

    reopen = %{
      verb: "reopen-assignment",
      origin: "agent:effect-target",
      principal: {:session, "effect-target"},
      session_key: nil,
      params: %{assignment_id: assignment.id, reason: "continue the real assignment"}
    }

    assert {:ok, %{id: reopened_id, state: "open", closedAt: nil}} =
             Dispatch.dispatch(db, handlers, reopen)

    assert reopened_id == assignment.id
    {holder_notices, reopen_effects} = Map.pop(observed_state_notices(), "message.created", [])
    assert [%{"payload" => reopen_message}] = holder_notices
    assert [reopened] = reopen_effects["assignment.reopened"]
    refute Map.has_key?(reopened["refs"], "workItemId")
    assert reopen_message["sessionKey"] == assignment.holderKey

    assert reopen_message["content"] ==
             "[assignment reopened: #{assignment.id} by session:effect-target — continue the real assignment]"

    assert_per_verb_effects!(config, "reopen-assignment", Map.keys(reopen_effects))
    history = Tightbeam.Assignments.list_reopenings(db, assignment.id)
    assert [%{priorOutcome: "completed", reason: "continue the real assignment"}] = history

    :ok = Wakes.fire_due(scheduler)

    pending_publications =
      assert_substrate_messages_created!(db, [], [assignment.id, review.id])

    assert Enum.all?(notice_state_classes(pending_publications), &(&1 in asynchronous_delivery))

    assert {:error, %{code: "assignment_open"}} = Dispatch.dispatch(db, handlers, reopen)
    assert Tightbeam.Assignments.list_reopenings(db, assignment.id) == history

    replay_publications = assert_substrate_messages_created!(db, [], [])

    assert elem(replay_publications, 1) == []
    assert notice_state_classes(replay_publications) == []
  end

  test "a raised state handler emits denied and never accepted state effects" do
    db = :firehose_raised_handler_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})

    call = %{
      verb: "work-item-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{title: "Will raise"}
    }

    assert {:error, %{code: "server_error", message: "review boom"}} =
             Dispatch.dispatch(db, %{"work-item-create" => fn _ -> raise "review boom" end}, call)

    assert %{
             "class" => "verb.denied",
             "payload" => %{"code" => "server_error", "verb" => "work-item-create"}
           } = receive_notice()

    _ = :sys.get_state(Hub)

    refute_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    refute_receive {:firehose_notice, %{"class" => "work_item.created"}}
  end

  test "an accepted state verb emits its observation and canonical state notice" do
    call = %{
      verb: "work-item-update",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{work_item_id: "wi_1"}
    }

    result = %{
      id: "wi_1",
      title: "Firehose",
      owner_user_id: "carla",
      updated_at: 123,
      cli_token: "must-not-leak"
    }

    assert :ok = Publisher.accepted(call, result)

    assert %{"class" => "verb.accepted", "op" => "observe", "refs" => refs} =
             receive_notice()

    assert refs["origin"] == "user:carla"

    assert %{
             "class" => "work_item.updated",
             "resource" => "work-items",
             "op" => "upsert",
             "refs" => %{"workItemId" => "wi_1"},
             "payload" => payload
           } = receive_notice()

    assert payload["id"] == "wi_1"
    assert payload["rowVersion"] == 123
    refute Map.has_key?(payload, "cliToken")
  end

  test "unmapped reads emit only the observational verb notice" do
    assert :ok =
             Publisher.accepted(
               %{verb: "assignments", origin: "user:carla", params: %{}},
               %{assignments: []}
             )

    assert %{"class" => "verb.accepted"} = receive_notice()
    refute_receive {:firehose_notice, _notice}
  end

  test "a committed row uses the registry serializer and primary ref" do
    assert :ok =
             Publisher.committed(
               "message.created",
               message_fixture("s_1", 9, "agent:one", "hello"),
               %{"ownerUserId" => "carla", "sessionKey" => "agent:one"}
             )

    assert %{
             "class" => "message.created",
             "refs" => %{"messageId" => "s_1"},
             "payload" => %{"id" => "s_1", "rowVersion" => 9}
           } = receive_notice()
  end

  test "a substrate append publishes one canonical message.created after commit" do
    db = :firehose_substrate_append_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    :ok =
      Hub.register(Hub, self(), %{mode: :subscribed, db: db, user_id: "carla", is_admin: false})

    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")
    register_testhost(db)

    session_key = "firehose-substrate-target"

    Org.create(db, %{
      session_key: session_key,
      display_name: "Substrate target",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Tightbeam.Model.new("fable")
    })

    :ok =
      Hub.subscribe(Hub, self(), "substrate-appends", %{
        "classes" => ["message.created"],
        "sessionKey" => session_key
      })

    assert {:ok, {:appended, message}} =
             DB.transaction(db, fn txn ->
               Projection.append_substrate_in_txn(txn, session_key, "A substrate notice")
             end)

    notice = receive_notice()
    assert notice["class"] == "message.created"
    assert notice["refs"]["messageId"] == message.id

    item =
      db
      |> StateResources.query_message(message.id)
      |> StateResources.message()

    assert notice["payload"] == item
    item_bytes = StateResources.encode_item("transcript messages", item)
    wire_notice = Publisher.encode_wire_notice(notice)
    assert String.contains?(wire_notice, "\"payload\":" <> item_bytes)

    :sys.get_state(Hub)
    refute_receive {:firehose_notice, %{"class" => "message.created"}}, 0
  end

  test "a committed session-restart marker publishes one canonical transition.recorded" do
    db = :firehose_session_restart_marker_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    :ok =
      Hub.register(Hub, self(), %{mode: :subscribed, db: db, user_id: "carla", is_admin: false})

    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")
    register_testhost(db)

    session_key = "firehose-session-restart-target"

    Org.create(db, %{
      session_key: session_key,
      display_name: "Session restart target",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Tightbeam.Model.new("fable")
    })

    :ok =
      Hub.subscribe(Hub, self(), "session-restart-markers", %{
        "classes" => ["transition.recorded", "message.created"],
        "sessionKey" => session_key
      })

    assert {:ok, {:appended, marker}} =
             DB.transaction(db, fn txn ->
               assert {:appended, marker} =
                        Projection.append_marker_in_txn(txn, session_key, %{
                          kind: "session-restart",
                          from: "old-session",
                          to: "new-session"
                        })

               refute_receive {:firehose_notice, %{"class" => "transition.recorded"}}, 0
               {:appended, marker}
             end)

    notice = receive_notice()
    assert notice["class"] == "transition.recorded"
    assert notice["refs"]["messageId"] == marker.id
    assert notice["refs"]["sessionKey"] == session_key
    assert notice["refs"]["ownerUserId"] == "carla"

    canonical =
      db
      |> StateResources.query_message(marker.id)
      |> StateResources.message()

    assert notice["payload"] == canonical

    assert notice["payload"]["marker"] == %{
             "kind" => "session-restart",
             "from" => "old-session",
             "to" => "new-session"
           }

    item_bytes = StateResources.encode_item("transcript messages", canonical)
    assert String.contains?(Publisher.encode_wire_notice(notice), "\"payload\":" <> item_bytes)

    refute_receive {:firehose_notice, %{"class" => "transition.recorded"}}, 0
    refute_receive {:firehose_notice, %{"class" => "message.created"}}, 0
  end

  @tag rest_r7_closure: true
  test "transactional message refs equal the payload and detect missing or mismatched keys" do
    db = :firehose_message_ref_equality_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})

    assert {:appended, message} =
             Tightbeam.Projection.append(db, %{
               session_key: "session-ref-proof",
               role: "user",
               content: "hello",
               timestamp: 9,
               sender: "user:carla",
               attachments: []
             })

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               Publisher.message_in_txn(
                 txn,
                 message.session_key,
                 %{message | content: "untrusted supplied content"},
                 "carla"
               )
             end)

    notice = receive_notice()
    assert notice["class"] == "message.created"
    assert notice["refs"]["ownerUserId"] == "carla"

    assert {:ok, %{primary_refs: ["messageId", "sessionKey"]}} =
             Tightbeam.Firehose.Registry.fetch("message.created")

    equality = fn candidate ->
      assert candidate["refs"]["messageId"] == candidate["payload"]["id"]
      assert candidate["refs"]["sessionKey"] == candidate["payload"]["sessionKey"]
    end

    equality.(notice)
    assert notice["payload"]["content"] == "hello"

    canonical =
      db
      |> Tightbeam.StateResources.query_message(message.id)
      |> Tightbeam.StateResources.message()

    assert notice["payload"] == canonical
    assert JSON.decode!(Publisher.encode_wire_notice(notice))["payload"] == canonical

    assert {:appended, marker} =
             Tightbeam.Projection.append_marker(db, message.session_key, %{
               kind: "harness-switch",
               from: "claude",
               to: "codex"
             })

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               Publisher.message_in_txn(txn, marker.session_key, marker, "carla")
             end)

    marker_notice = receive_notice()

    marker_canonical =
      db
      |> Tightbeam.StateResources.query_message(marker.id)
      |> Tightbeam.StateResources.message()

    assert marker_notice["class"] == "transition.recorded"
    assert marker_notice["payload"] == marker_canonical

    assert marker_notice["payload"]["marker"] == %{
             "kind" => "harness-switch",
             "from" => "claude",
             "to" => "codex"
           }

    assert JSON.decode!(Publisher.encode_wire_notice(marker_notice))["payload"] ==
             marker_canonical

    assert JSON.decode!(
             Tightbeam.StateResources.encode_item("transcript messages", marker_canonical, %{})
           ) == marker_canonical

    for key <- ["messageId", "sessionKey"] do
      assert_raise ExUnit.AssertionError, fn ->
        equality.(update_in(notice, ["refs"], &Map.delete(&1, key)))
      end

      assert_raise ExUnit.AssertionError, fn ->
        equality.(put_in(notice, ["refs", key], "mismatched"))
      end
    end

    for {user, session_filter, allowed} <- [
          {"carla", message.session_key, true},
          {"other", message.session_key, true},
          {"carla", "different-session", false}
        ] do
      :ok = Hub.register(Hub, self(), %{mode: :filtered, db: db, user_id: user, is_admin: false})

      :ok =
        Hub.subscribe(Hub, self(), "message-ref-control", %{
          "classes" => ["message.created"],
          "sessionKey" => session_filter
        })

      Hub.publish(Hub, notice)
      _barrier = Hub.sequence(Hub, self())

      if allowed do
        assert_received {:firehose_notice, frame}
        equality.(frame)
        assert frame["payload"]["id"] == message.id

        assert frame["payload"]["rowVersion"] ==
                 max(message.seq, message.timestamp) +
                   if(is_integer(frame["payload"]["turnSeq"]),
                     do: frame["payload"]["turnSeq"],
                     else: 0
                   )

        Hub.delivered(Hub, self())
      else
        refute_received {:firehose_notice, _frame}
      end

      :ok = Hub.unsubscribe(Hub, self(), "message-ref-control")
    end
  end

  test "completion and operator-request publications preserve recorded FYIs" do
    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({LaneStub, name: Tightbeam.LaneManager})
    db = :firehose_record_fyis_db
    scheduler = :firehose_record_fyis_scheduler
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!(Supervisor.child_spec({LaneStub, name: scheduler}, id: scheduler))
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla',1,1)")
    register_testhost(db)
    holder = Org.personal_session_key("carla")
    handlers = Gateway.handlers(%{db: db, wake_scheduler: scheduler})

    assert {:ok, item} =
             Dispatch.dispatch(db, handlers, %{
               verb: "work-item-create",
               origin: "user:carla",
               principal: {:user, "carla"},
               session_key: nil,
               params: %{title: "Preserve recorded FYIs"}
             })

    call = %{
      verb: "assign",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: holder,
      target_role: nil,
      role_fallback: false,
      params: %{subject: "plain evidence", effect_kind: "evidence", work_item_id: item.id}
    }

    assert {:ok, plain} = Dispatch.dispatch(db, handlers, call)

    assert {:ok, inner} =
             Dispatch.dispatch(
               db,
               handlers,
               put_in(call.params, %{
                 subject: "inner review",
                 reviews_assignment_id: plain.id,
                 work_item_id: item.id
               })
             )

    assert {:ok, outer} =
             Dispatch.dispatch(
               db,
               handlers,
               put_in(call.params, %{
                 subject: "outer review",
                 reviews_assignment_id: inner.id,
                 work_item_id: item.id
               })
             )

    line =
      "FYI: assignment #{inner.id} that this card reviews is itself a review card; " <>
        "decide for yourself whether that is acceptable"

    assert outer.fyi == [line]

    for {assignment, expected} <- [{plain, []}, {outer, [line]}] do
      _ = drain_notices()

      complete = %{
        verb: "attest",
        origin: "agent:" <> holder,
        principal: {:session, holder},
        session_key: nil,
        params: %{assignment_id: assignment.id, kind: "completion", note: "finished evidence"}
      }

      assert {:ok, %{assignment: %{state: "closed"}}} =
               Dispatch.dispatch(db, handlers, complete)

      assert %{"assignment.closed" => [notice]} = observed_state_notices()
      assert notice["payload"]["id"] == assignment.id
      assert notice["refs"]["workItemId"] == item.id
      assert notice["payload"]["fyi"] == expected
      assert JSON.decode!(Publisher.encode_wire_notice(notice))["payload"]["fyi"] == expected

      assert StateResources.query_assignment(db, assignment.id, %{principal: {:user, "carla"}}).fyi ==
               expected
    end

    reopen = %{
      verb: "reopen-assignment",
      origin: "agent:" <> holder,
      principal: {:session, holder},
      session_key: nil,
      params: %{assignment_id: plain.id, reason: "more linked work"}
    }

    assert {:ok, %{state: "open"}} = Dispatch.dispatch(db, handlers, reopen)
    assert %{"assignment.reopened" => [reopened]} = observed_state_notices()
    assert reopened["refs"]["assignmentId"] == plain.id
    assert reopened["refs"]["workItemId"] == item.id

    revoke = %{
      reopen
      | verb: "revoke-assignment",
        origin: "user:carla",
        principal: {:user, "carla"},
        params: %{assignment_id: plain.id, reason: "linked work no longer needed"}
    }

    assert {:ok, %{outcome: "revoked"}} = Dispatch.dispatch(db, handlers, revoke)
    assert %{"assignment.closed" => [revoked]} = observed_state_notices()
    assert revoked["refs"]["assignmentId"] == plain.id
    assert revoked["refs"]["workItemId"] == item.id

    _ = drain_notices()

    ask = %{
      verb: "operator-ask",
      origin: "agent:" <> holder,
      principal: {:session, holder},
      session_key: nil,
      params: %{question: "Keep this completed evidence?", assignment: outer.id}
    }

    expected = [
      "FYI: linked assignment #{outer.id} is closed; decide for yourself whether that is acceptable"
    ]

    assert {:ok, %{fyi: ^expected} = request} = Dispatch.dispatch(db, handlers, ask)
    assert %{"decision_request.opened" => [notice]} = observed_state_notices()
    assert notice["payload"]["id"] == request.id
    assert notice["payload"]["fyi"] == expected
    assert JSON.decode!(Publisher.encode_wire_notice(notice))["payload"]["fyi"] == expected

    # The nontransactional publisher uses the corresponding raw read path.
    assert :ok = Publisher.accepted(db, ask, request)
    assert %{"decision_request.opened" => [notice]} = observed_state_notices()
    assert notice["payload"]["fyi"] == expected
    assert Escalation.raw_by_id(db, request.id).fyi == expected
  end

  test "0.1.9 operator decisions emit opened, ruled, and withdrawn classes" do
    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})

    start_supervised!(
      Supervisor.child_spec({LaneStub, name: Tightbeam.LaneManager},
        id: :operator_decisions_delivery_lane
      )
    )

    db = :firehose_operator_decisions_db
    scheduler = :firehose_operator_decisions_scheduler
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({LaneStub, name: scheduler})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")
    register_testhost(db)
    assert observed_state_classes() == ["session.spawned"]

    Org.create(db, %{
      session_key: "operator-raiser",
      display_name: "Operator raiser",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Tightbeam.Model.new("fable")
    })

    assert observed_state_classes() == ["session.spawned"]

    handlers = Gateway.handlers(%{db: db, wake_scheduler: scheduler})

    delivery_scheduler = :firehose_operator_decisions_delivery_scheduler

    start_supervised!(
      {Wakes,
       db: db,
       name: delivery_scheduler,
       tick_ms: 60_000,
       deliver: fn wake ->
         {:ok, delivery} =
           DB.transaction(db, fn txn ->
             Gateway.deliver_prompt_in_txn(
               txn,
               wake.session_key,
               wake.origin,
               wake.prompt,
               wake_id: wake.wake_id,
               sender: wake.origin,
               target_gate: wake
             )
           end)

         delivery
       end}
    )

    :sys.get_state(delivery_scheduler)

    ask = %{
      verb: "operator-ask",
      origin: "agent:operator-raiser",
      principal: {:session, "operator-raiser"},
      transport_session_key: "operator-raiser",
      session_key: nil,
      params:
        Tightbeam.TestSupport.OperatorAskFixture.link(db, "operator-raiser", %{
          question: "Ship the candidate?",
          options: [%{label: "ship"}, %{label: "hold"}]
        })
    }

    assert {:ok, %{status: "open"} = request} = Dispatch.dispatch(db, handlers, ask)
    assert observed_state_classes() == ["work_item.updated", "decision_request.opened"]
    assert Gateway.handler_effects(%{db: db})["operator-ask"] == ["decision_request.opened"]

    assert {:ok, %{id: replay_id}} = Dispatch.dispatch(db, handlers, ask)
    assert replay_id == request.id
    assert observed_classes() == ["verb.accepted"]

    rule = %{
      verb: "operator-rule",
      origin: "user:carla",
      principal: {:user, "carla"},
      transport_session_key: "operator-raiser",
      session_key: nil,
      params: %{request: request.id, decision: "ship"}
    }

    assert {:ok, %{status: "ruled"}} = Dispatch.dispatch(db, handlers, rule)

    ruling_effects = observed_state_classes()
    assert "decision_request.ruled" in ruling_effects
    refute "session.updated" in ruling_effects
    refute "message.created" in ruling_effects

    assert {:ok, [[source_wake_id]]} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
               [request.id]
             )

    assert {:ok, []} = DB.query(db, "SELECT seq FROM turns WHERE wakeId=?1", [source_wake_id])

    assert :ok = Wakes.fire_due(delivery_scheduler)

    assert [%{delivery_wake_id: carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, source_wake_id)

    assert Wakes.get(db, source_wake_id).state == "fired"
    assert Wakes.get(db, carrier_id).state == "fired"

    assert {:ok, [["operator-raiser"]]} =
             DB.query(db, "SELECT sessionKey FROM turns WHERE wakeId=?1", [carrier_id])

    delivered_effects = observed_state_classes()
    assert "session.updated" in delivered_effects
    assert "message.created" in delivered_effects
    assert Enum.any?(ruling_effects ++ delivered_effects, &(&1 == "wake.fired"))

    assert {:ok, committed_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, committed_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")
    # The declared direct decision effect remains distinct from the normal
    # row-recognition callback's committed notification delivery.
    assert Gateway.handler_effects(%{db: db})["operator-rule"] == ["decision_request.ruled"]

    assert {:ok, %{status: "ruled"}} = Dispatch.dispatch(db, handlers, rule)
    assert observed_classes() == ["verb.accepted"]
    assert {:ok, ^committed_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
    assert {:ok, ^committed_wakes} = DB.query(db, "SELECT * FROM wakes ORDER BY wakeId")

    ask_withdraw = put_in(ask.params.question, "Withdraw the candidate?")

    assert {:ok, %{status: "open"} = withdraw_request} =
             Dispatch.dispatch(db, handlers, ask_withdraw)

    assert observed_state_classes() == ["work_item.updated", "decision_request.opened"]

    withdraw = %{
      verb: "operator-withdraw",
      origin: "user:carla",
      principal: {:user, "carla"},
      transport_session_key: nil,
      session_key: nil,
      params: %{request: withdraw_request.id, reason: "Candidate was superseded"}
    }

    assert {:ok, %{status: "withdrawn"}} = Dispatch.dispatch(db, handlers, withdraw)
    # The future deadline reminder is retracted with the request (0.1.16's
    # filing design sends no opening notice). Its cancellation is observable.
    assert observed_state_classes() == [
             "wake.canceled",
             "work_item.updated",
             "decision_request.withdrawn"
           ]

    assert Gateway.handler_effects(%{db: db})["operator-withdraw"] == [
             "decision_request.withdrawn"
           ]

    assert {:ok, %{status: "withdrawn"}} = Dispatch.dispatch(db, handlers, withdraw)
    assert observed_classes() == ["verb.accepted"]
  end

  @tag rest_r7_followup: true
  test "agent responses emit one state transition and accepted-only retries" do
    db = :firehose_agent_decisions_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")
    register_testhost(db)
    assert observed_state_classes() == ["session.spawned"]

    for key <- ["agent-asker", "agent-reader"] do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Tightbeam.Model.new("fable")
      })
    end

    assert observed_state_classes() == ["session.spawned", "session.spawned"]

    handlers = Gateway.handlers(%{db: db})

    ask = %{
      verb: "ask",
      origin: "agent:agent-asker",
      principal: {:session, "agent-asker"},
      transport_session_key: "agent-asker",
      session_key: "agent-reader",
      params: %{question: "What is missing?"}
    }

    for {verb, payload, status, class} <- [
          {"answer", %{answer: "Ready"}, "answered", "decision_request.answered"},
          {"return", %{reason: "Need evidence"}, "returned", "decision_request.returned"}
        ] do
      assert {:ok, request} = Dispatch.dispatch(db, handlers, ask)
      assert observed_state_classes() == ["decision_request.opened"]

      response = %{
        ask
        | verb: verb,
          session_key: nil,
          principal: {:session, "agent-reader"},
          origin: "agent:agent-reader",
          transport_session_key: "agent-reader",
          params: Map.put(payload, :request, request.id)
      }

      notice_wake = pending_decision_notice!(db, request.id)
      assert {:ok, %{status: ^status}} = Dispatch.dispatch(db, handlers, response)
      assert %{"class" => "verb.accepted"} = receive_notice()
      assert_decision_notice_cleared!(db, request.id, notice_wake)
      notice = receive_notice()
      assert notice["class"] == class
      assert notice["schemaVersion"] == 2
      assert notice["resource"] == "decision requests"
      assert notice["op"] == "upsert"
      assert notice["refs"] == %{"decisionRequestId" => request.id}

      canonical =
        db
        |> Tightbeam.StateResources.query_decision_request(request.id)
        |> Tightbeam.StateResources.decision_request()

      assert notice["payload"] == canonical
      assert JSON.decode!(Publisher.encode_wire_notice(notice))["payload"] == canonical
      assert Escalation.raw_by_id(db, request.id).row_schema_revision == 2

      if status == "returned" do
        assert canonical["returnedBy"] == "session:agent-reader"
        assert canonical["returnReason"] == "Need evidence"
        assert is_integer(canonical["returnedAt"]) and canonical["returnedAt"] > 0
      end

      assert {:ok, %{status: ^status}} = Dispatch.dispatch(db, handlers, response)

      assert db
             |> Tightbeam.StateResources.query_decision_request(request.id)
             |> Tightbeam.StateResources.decision_request() == canonical

      assert observed_classes() == ["verb.accepted"]
    end

    assert {:ok, request} = Dispatch.dispatch(db, handlers, ask)
    assert observed_state_classes() == ["decision_request.opened"]

    withdraw = %{
      ask
      | verb: "withdraw",
        session_key: nil,
        params: %{request: request.id, reason: "No longer needed"}
    }

    notice_wake = pending_decision_notice!(db, request.id)
    assert {:ok, %{status: "withdrawn"}} = Dispatch.dispatch(db, handlers, withdraw)
    assert %{"class" => "verb.accepted"} = receive_notice()
    assert_decision_notice_cleared!(db, request.id, notice_wake)
    notice = receive_notice()
    assert notice["class"] == "decision_request.withdrawn"
    assert notice["schemaVersion"] == 2
    assert notice["resource"] == "decision requests"
    assert notice["op"] == "upsert"
    assert notice["refs"] == %{"decisionRequestId" => request.id}
    assert notice["payload"]["status"] == "withdrawn"
    assert Escalation.raw_by_id(db, request.id).row_schema_revision == 2
  end

  test "ledger transitions hand off turn notices only after their commits" do
    db = :firehose_turn_transition_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")
    register_testhost(db)
    assert observed_state_classes() == ["session.spawned"]

    Org.create(db, %{
      session_key: "turn-target",
      display_name: "Turn target",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Tightbeam.Model.new("fable")
    })

    assert observed_state_classes() == ["session.spawned"]

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) " <>
                 "VALUES ('wi_dialog','Dialog','carla','carla',1)"
             )

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,workItemId) " <>
                 "VALUES ('asg_dialog','Dialog','turn-target','carla',1,'wi_dialog')"
             )

    assert {:ok, seq} =
             Ledger.enqueue(db, %{
               session_key: "turn-target",
               message_id: "turn-message",
               origin: "user:carla",
               prompt: "run",
               assignment_id: "asg_dialog"
             })

    assert %{
             "class" => "session.updated",
             "payload" => %{"mechanicalStatus" => "running", "sessionKey" => "turn-target"}
           } = receive_dialog_transition_notice()

    assert {:ok, %{seq: ^seq, owner_lease: seq_lease}} =
             Ledger.claim_next(db, "turn-target", "lane:test")

    assert %{
             "class" => "turn.started",
             "refs" => %{
               "turnSeq" => ^seq,
               "assignmentId" => "asg_dialog",
               "workItemId" => "wi_dialog"
             },
             "payload" => %{"status" => "running", "seq" => ^seq, "jobRef" => nil}
           } = receive_dialog_transition_notice()

    assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: seq_lease)

    assert %{
             "class" => "turn.ended",
             "refs" => %{
               "turnSeq" => ^seq,
               "assignmentId" => "asg_dialog",
               "workItemId" => "wi_dialog"
             },
             "payload" => %{"status" => "delivered", "seq" => ^seq, "jobRef" => nil}
           } = ended = receive_dialog_transition_notice()

    assert Hub.matches?(ended, %{"workItemId" => "wi_dialog", "sessionKey" => "turn-target"})
    refute Hub.matches?(ended, %{"workItemId" => "wi_other"})
    refute Hub.matches?(ended, %{"sessionKey" => "other-target"})

    assert Tightbeam.Breathing.query(db, "assignment", "asg_dialog").reason == "no_current_path"

    assert %{
             "class" => "session.updated",
             "payload" => %{"mechanicalStatus" => "idle", "sessionKey" => "turn-target"}
           } = receive_dialog_transition_notice()

    call = %{
      verb: "wake",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: "turn-target",
      params: %{assignment_id: "asg_dialog", prompt: "Follow the dialog", after_ms: 60_000}
    }

    assert {:ok, wake} = Dispatch.dispatch(db, Gateway.handlers(%{db: db}), call)
    assert %{"class" => "verb.accepted"} = receive_dialog_transition_notice()

    assert %{
             "class" => "wake.scheduled",
             "refs" => %{
               "wakeId" => wake_id,
               "assignmentId" => "asg_dialog",
               "workItemId" => "wi_dialog"
             },
             "payload" => %{"workItemId" => nil}
           } = receive_dialog_transition_notice()

    assert wake.wake_id == wake_id
    assert Wakes.get(db, wake_id).work_item_id == nil

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               DB.Txn.q(txn, "UPDATE wakes SET consumer='fixture' WHERE wakeId=?1", [wake_id])
               Wakes.consume_internal_in_txn(txn, wake_id)
             end)

    assert %{
             "class" => "wake.fired",
             "refs" => %{
               "wakeId" => ^wake_id,
               "assignmentId" => "asg_dialog",
               "workItemId" => "wi_dialog"
             },
             "payload" => %{"workItemId" => nil}
           } = receive_dialog_transition_notice()

    cancel_wake =
      Wakes.schedule(db, %{
        session_key: "turn-target",
        origin: "user:carla",
        prompt: "Cancel the dialog follow-up",
        due_at: System.system_time(:millisecond) + 60_000,
        assignment_id: "asg_dialog"
      })

    cancel = %{call | session_key: nil, params: %{cancel_wake_id: cancel_wake.wake_id}}
    assert {:ok, %{canceled: true}} = Dispatch.dispatch(db, Gateway.handlers(%{db: db}), cancel)
    canceled_id = cancel_wake.wake_id

    assert %{
             "class" => "wake.canceled",
             "refs" => %{
               "wakeId" => ^canceled_id,
               "assignmentId" => "asg_dialog",
               "workItemId" => "wi_dialog"
             },
             "payload" => %{"workItemId" => nil}
           } = receive_dialog_transition_notice()

    assert %{"class" => "verb.accepted"} = receive_dialog_transition_notice()
  end

  test "breathing invalidations follow committed assignment activity on scoped subscriptions" do
    db = :firehose_breathing_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla',1,1)")
    register_testhost(db)
    holder = Org.personal_session_key("carla")
    handlers = Gateway.handlers(%{db: db})

    create = %{
      verb: "work-item-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      target_role: nil,
      role_fallback: false,
      params: %{title: "Breathing dialog"}
    }

    assert {:ok, item} = Dispatch.dispatch(db, handlers, create)
    other = put_in(create.params.title, "Unrelated item")
    assert {:ok, other_item} = Dispatch.dispatch(db, handlers, other)

    :ok = Hub.register(Hub, self(), %{mode: :filtered, principal_kind: :user, user_id: "carla"})
    _ = drain_notices()

    for {id, filters} <- [
          {"dialog", %{"classes" => ["breathing."], "workItemId" => item.id}},
          {"other", %{"classes" => ["breathing."], "workItemId" => other_item.id}},
          {"different-session", %{"classes" => ["breathing."], "sessionKey" => "other-holder"}},
          {"unscoped", %{"classes" => ["breathing."]}},
          {"old-dialog", %{"workItemId" => item.id, "classes" => ["assignment."]}},
          {"other-cards", %{"workItemId" => other_item.id, "classes" => ["assignment."]}}
        ] do
      :ok = Hub.subscribe(Hub, self(), id, filters)
    end

    assert {:ok, assignment} =
             Dispatch.dispatch(db, handlers, %{
               create
               | verb: "assign",
                 session_key: holder,
                 params: %{subject: "Join dialog", effect_kind: "evidence", work_item_id: item.id}
             })

    refs = %{"assignmentId" => assignment.id, "workItemId" => item.id, "sessionKey" => holder}

    assert_receive {:firehose_notice,
                    %{"subscriptionId" => "old-dialog", "class" => "assignment.opened"}}

    assert_breathing_notice(refs)

    attrs = %{
      session_key: holder,
      message_id: "breathing-queued",
      origin: "user:carla",
      prompt: "Queue without a wake",
      assignment_id: assignment.id,
      job_ref: other_item.id
    }

    assert {:error, %RuntimeError{message: "roll back queue"}} =
             DB.transaction(db, fn txn ->
               assert {:ok, _} = Ledger.enqueue_in_txn(txn, attrs)
               raise "roll back queue"
             end)

    refute_receive {:firehose_notice, %{"class" => "breathing.changed"}}

    assert {:ok, seq} = Ledger.enqueue(db, attrs)
    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "queued_turn"

    assert {:ok, %{seq: ^seq, owner_lease: lease}} = Ledger.claim_next(db, holder, "lane:test")
    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "running_turn"

    assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: lease)
    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "no_current_path"

    wake =
      Wakes.schedule(db, %{
        session_key: holder,
        origin: "user:carla",
        prompt: "Pending linked wait",
        due_at: System.system_time(:millisecond) + 60_000,
        assignment_id: assignment.id
      })

    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "pending_wake"

    cancel = %{create | verb: "wake", params: %{cancel_wake_id: wake.wake_id}}
    assert {:ok, %{canceled: true}} = Dispatch.dispatch(db, handlers, cancel)
    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "no_current_path"

    internal_wake =
      Wakes.schedule(db, %{
        session_key: holder,
        origin: "process:tightbeam",
        prompt: "Consume a linked wait",
        consumer: "fixture",
        due_at: System.system_time(:millisecond) + 60_000,
        assignment_id: assignment.id,
        work_item_id: other_item.id
      })

    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "pending_wake"

    assert {:ok, :ok} =
             DB.transaction(db, &Wakes.consume_internal_in_txn(&1, internal_wake.wake_id))

    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "no_current_path"

    assert {:ok, {:ok, %{state: "pending"}}} =
             DB.transaction(db, fn txn ->
               DB.Txn.q(txn, "UPDATE wakes SET consumer='prompt' WHERE wakeId=?1", [
                 internal_wake.wake_id
               ])

               Wakes.prepare_prompt_source_for_batch_in_txn(
                 txn,
                 internal_wake.wake_id,
                 holder,
                 internal_wake.prompt
               )
             end)

    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "pending_wake"

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               DB.Txn.q(txn, "UPDATE wakes SET consumer='fixture' WHERE wakeId=?1", [
                 internal_wake.wake_id
               ])

               Wakes.consume_internal_in_txn(txn, internal_wake.wake_id)
             end)

    assert_breathing_notice(refs)

    interrupt = fn txn ->
      Tightbeam.Assignments.interrupt_for_retire_in_txn(txn, holder, "carla", "user:carla")
    end

    assert {:error, %RuntimeError{message: "roll back closure"}} =
             DB.transaction(db, fn txn ->
               assert [_] = interrupt.(txn)
               raise "roll back closure"
             end)

    refute_receive {:firehose_notice, %{"class" => "assignment.changed"}}

    assert {:ok, [%{assignment_id: closed_id}]} = DB.transaction(db, interrupt)
    assert closed_id == assignment.id

    assert_receive {:firehose_notice,
                    %{
                      "class" => "assignment.changed",
                      "subscriptionId" => "old-dialog",
                      "op" => "observe",
                      "refs" => ^refs,
                      "payload" => invalidation
                    } = notice}

    assert invalidation == %{}
    refute Map.has_key?(notice, "resource")
    refute_receive {:firehose_notice, %{"class" => "assignment.changed"}}
    refute_receive {:firehose_notice, %{"class" => "assignment.closed"}}
    assert_breathing_notice(refs)

    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason ==
             "assignment_closed"

    reopen = %{
      create
      | verb: "reopen-assignment",
        params: %{assignment_id: assignment.id, reason: "Resume dialog activity"}
    }

    assert {:ok, %{state: "open"}} = Dispatch.dispatch(db, handlers, reopen)
    assert_breathing_notice(refs)
    assert Tightbeam.Breathing.query(db, "assignment", assignment.id).reason == "no_current_path"
    refute_receive {:firehose_notice, %{"class" => "breathing.changed"}}
  end

  defp assert_breathing_notice(refs) do
    assert_receive {:firehose_notice,
                    %{
                      "class" => "breathing.changed",
                      "subscriptionId" => "dialog",
                      "op" => "observe",
                      "payload" => payload,
                      "refs" => ^refs
                    }}

    assert payload == %{}
  end

  test "concurrent transaction handoffs reach the firehose in database commit order" do
    db = :firehose_commit_order_db
    parent = self()
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = DB.execute(db, "CREATE TABLE committed_messages (id TEXT PRIMARY KEY, body TEXT)")

    first =
      Task.async(fn ->
        DB.transaction(db, fn txn ->
          DB.Txn.q(txn, "INSERT INTO committed_messages VALUES ('first', 'one')")

          Publisher.committed_in_txn(
            txn,
            "message.created",
            message_fixture("first", 1, "agent:first", "one"),
            %{"sessionKey" => "agent:first"}
          )

          send(parent, :first_commit_held)

          receive do
            :release_first_commit -> :ok
          end
        end)
      end)

    assert_receive :first_commit_held
    db_pid = Process.whereis(db)
    :erlang.trace(db_pid, true, [:receive])

    second =
      Task.async(fn ->
        DB.transaction(db, fn txn ->
          DB.Txn.q(txn, "INSERT INTO committed_messages VALUES ('second', 'two')")

          Publisher.committed_in_txn(
            txn,
            "message.created",
            message_fixture("second", 2, "agent:second", "two"),
            %{"sessionKey" => "agent:second"}
          )
        end)
      end)

    assert_receive {:trace, ^db_pid, :receive, {:"$gen_call", _from, {:transaction, _fun}}}
    :erlang.trace(db_pid, false, [:receive])
    send(db_pid, :release_first_commit)

    assert {:ok, :ok} = Task.await(first)
    assert {:ok, :ok} = Task.await(second)

    assert %{"class" => "message.created", "payload" => %{"id" => "first"}} =
             receive_notice()

    assert %{"class" => "message.created", "payload" => %{"id" => "second"}} =
             receive_notice()
  end

  test "a rolled-back transaction emits no firehose notice" do
    db = :firehose_rollback_db
    start_supervised!({DB, path: ":memory:", name: db})

    assert {:error, %RuntimeError{message: "forced rollback"}} =
             DB.transaction(db, fn txn ->
               Publisher.committed_in_txn(
                 txn,
                 "message.created",
                 message_fixture("rolled-back", 1, "agent:none", "none"),
                 %{"sessionKey" => "agent:none"}
               )

               raise "forced rollback"
             end)

    _ = :sys.get_state(Hub)
    refute_receive {:firehose_notice, %{"payload" => %{"id" => "rolled-back"}}}
  end

  test "a role delete carries its last visible pre-delete row" do
    db = :firehose_role_delete_db
    start_supervised!({Tightbeam.DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})

    {:ok, _} =
      Tightbeam.DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")

    %{name: "worker"} = Tightbeam.Roles.create!(db, "worker", "carla", nil)

    call = %{
      verb: "role-rm",
      origin: "user:carla",
      principal: {:user, "carla"},
      params: %{name: "worker"}
    }

    captured = Publisher.capture_before(db, call)
    expected_item = captured.firehose_before |> Tightbeam.StateResources.role()
    :ok = Tightbeam.Roles.rm(db, "worker")
    :ok = Publisher.accepted(db, captured, %{removed: "worker"})

    assert %{"class" => "verb.accepted"} = receive_notice()

    notice = receive_notice()
    assert notice["class"] == "role.removed"
    assert notice["op"] == "delete"
    assert notice["refs"]["role"] == "worker"
    assert notice["payload"] == expected_item
    assert notice["payload"]["name"] == "worker"
    assert notice["payload"]["rowVersion"] > notice["payload"]["updatedAt"]
    refute Map.has_key?(notice["payload"], "role")
  end

  test "an accepted notice's database read cannot hold up the hub" do
    db = :firehose_stalled_read_db
    start_supervised!({Tightbeam.DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    {:ok, _} =
      Tightbeam.DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla', 1, 1)")

    role = Tightbeam.Roles.create!(db, "worker", "carla", nil)
    _earlier = drain_notices()

    call = %{
      verb: "role-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      params: %{name: "worker"}
    }

    owner = GenServer.whereis(db)
    :ok = :sys.suspend(owner)
    publisher = Task.async(fn -> Publisher.accepted(db, call, role) end)

    try do
      # Wait until the canonical read is queued at the stalled database.
      assert wait_until(fn ->
               match?({:message_queue_len, n} when n > 0, Process.info(owner, :message_queue_len))
             end)

      # A socket heartbeat makes this call; it must answer while the read waits.
      assert is_integer(GenServer.call(Hub, {:sequence, self()}, 1_000))
      refute_receive {:firehose_notice, _notice}
    after
      :ok = :sys.resume(owner)
    end

    assert :ok = Task.await(publisher)
    assert %{"class" => "verb.accepted"} = receive_notice()
    assert %{"class" => "role.created", "payload" => payload} = receive_notice()

    assert payload ==
             Tightbeam.StateResources.role(Tightbeam.StateResources.query_role(db, "worker"))

    refute_receive {:firehose_notice, _notice}
  end

  test "a failed canonical read still publishes the verb observation" do
    call = %{
      verb: "role-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      params: %{name: "worker"}
    }

    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        Publisher.accepted(:firehose_absent_db, call, %{name: "worker"})
      end)

    assert result == :ok

    # The exit's OTP cause is kept; the call it interrupted, with its
    # arguments, is not.
    assert log =~ ~s(firehose state notice not built verb="role-create" failure=exit:noproc)
    refute log =~ "firehose_absent_db"

    assert %{"class" => "verb.accepted", "refs" => %{"origin" => "user:carla"}} = receive_notice()
    refute_receive {:firehose_notice, _notice}
    assert Process.alive?(GenServer.whereis(Hub))
  end

  test "a canonical read exit names only a standard OTP cause" do
    call = %{
      verb: "role-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      params: %{name: "worker"}
    }

    forged = %{__struct__: :secret_marker_module, __exception__: true, message: "forged"}

    for {reason, cause} <- [
          {:secret_marker_reason, "other"},
          {:killed, "killed"},
          {:raise, "RuntimeError"},
          {forged, "other"}
        ] do
      name = :"firehose_exiting_db_#{System.unique_integer([:positive])}"
      start_supervised!({ExitingDB, {name, reason}}, id: name, restart: :temporary)

      {result, log} =
        ExUnit.CaptureLog.with_log(fn -> Publisher.accepted(name, call, %{name: "worker"}) end)

      assert result == :ok
      # Only this module's warning is checked; OTP's own crash report for the
      # stand-in process names its stop reason.
      [warning] = Regex.run(~r/firehose state notice not built[^\n]*/, log)

      assert warning ==
               ~s(firehose state notice not built verb="role-create" failure=exit:#{cause})

      assert %{"class" => "verb.accepted"} = receive_notice()
      refute_receive {:firehose_notice, _notice}
    end
  end

  test "a rail denial emits both observational classes" do
    call = %{
      verb: "attest",
      origin: "agent:worker",
      principal: {:session, "agent:worker"},
      session_key: "agent:worker",
      params: %{}
    }

    :ok = Publisher.denied(call, %{code: "rule_denied", rule: "tests-before-success"})

    assert %{"class" => "verb.denied"} = receive_notice()

    assert %{
             "class" => "rail.denied",
             "payload" => %{"rule" => "tests-before-success", "verb" => "attest"}
           } = receive_notice()
  end

  @tag firehose_full_projection: true
  test "condition and critical projections carry stable ids and last-version-wins" do
    fact = %{id: 4, ts: 100, kind: "ready", scope: "synthetic", origin: "process:fixture"}
    older_fact = Tightbeam.StateResources.condition_fact(fact)
    newer_fact = Tightbeam.StateResources.condition_fact(%{fact | id: 5, ts: 90})

    assert Enum.sort(Map.keys(older_fact)) ==
             Enum.sort(~w(id ts kind scope origin rowVersion))

    assert older_fact["scope"] == "synthetic"
    assert older_fact["origin"] == "process:fixture"
    assert older_fact["id"] == 4
    refute Map.has_key?(older_fact, "factId")

    filed_fact =
      Tightbeam.StateResources.condition_fact(%{
        fact_id: 4,
        ts: 100,
        kind: "ready",
        scope: "synthetic",
        origin: "process:fixture"
      })

    assert filed_fact == older_fact

    assert_raise ArgumentError, ~r/extra or missing field/, fn ->
      Tightbeam.StateResources.condition_fact(Map.delete(fact, :scope))
    end

    assert_raise ArgumentError, ~r/extra or missing field/, fn ->
      Tightbeam.StateResources.condition_fact(Map.put(older_fact, "unexpected", true))
    end

    assert older_fact["id"] == older_fact["rowVersion"]
    assert newer_fact["id"] == newer_fact["rowVersion"]
    assert lww(older_fact, newer_fact) == newer_fact
    assert lww(newer_fact, older_fact) == newer_fact
    assert lww(newer_fact, newer_fact) == newer_fact

    db = :firehose_condition_fact_identity_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    assert {:ok, _rows} =
             DB.query(
               db,
               "INSERT INTO condition_facts (id, ts, kind, scope, origin) VALUES (4, 100, 'ready', 'synthetic', 'process:fixture')"
             )

    queried_fact = Tightbeam.StateResources.query_condition_fact(db, 4)
    assert queried_fact == fact

    notice =
      Tightbeam.Firehose.Publisher.committed_notice("condition_fact.filed", queried_fact, %{})

    assert notice["refs"] == %{"factId" => 4}
    assert notice["payload"] == older_fact

    encoded_notice = Tightbeam.Firehose.Publisher.encode_wire_notice(notice, %{})

    assert encoded_notice =~
             ~s("payload":{"id":4,"ts":100,"kind":"ready","scope":"synthetic","origin":"process:fixture","rowVersion":4})

    older_lease =
      Tightbeam.StateResources.critical_state(%{session_key: "agent:one", updated_at: 10})

    newer_lease =
      Tightbeam.StateResources.critical_state(%{session_key: "agent:one", updated_at: 11})

    assert lww(older_lease, newer_lease) == newer_lease
    assert lww(newer_lease, older_lease) == newer_lease
    assert lww(newer_lease, newer_lease) == newer_lease
  end

  @tag rest_r7_followup: true
  test "B2 Dispatch notices share canonical priority and suppress no-op state" do
    db = :rest_b2_dispatch_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: true})
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla',1,1)")
    register_testhost(db)
    assert observed_state_classes() == ["session.spawned"]
    handlers = Gateway.handlers(%{db: db})
    elect_work_item_reminders!(handlers)

    call = %{
      verb: "work-item-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{title: "B2 notice", priority: 2}
    }

    assert {:ok, item} = Dispatch.dispatch(db, handlers, call)
    assert %{"class" => "wake.scheduled"} = receive_notice()
    assert %{"class" => "verb.accepted"} = receive_notice()
    created = receive_notice()
    assert created["class"] == "work_item.created"

    canonical = fn ->
      db
      |> Tightbeam.StateResources.query_work_item(item.id, call)
      |> Tightbeam.StateResources.work_item()
    end

    assert created["payload"] == canonical.()
    assert created["payload"]["priority"] == 2
    update = %{call | verb: "work-item-update", params: %{work_item_id: item.id, priority: 7}}
    assert {:ok, _} = Dispatch.dispatch(db, handlers, update)
    assert %{"class" => "verb.accepted"} = receive_notice()
    updated = receive_notice()
    assert updated["class"] == "work_item.updated"
    assert updated["payload"] == canonical.()
    assert updated["payload"]["priority"] == 7
    assert updated["payload"]["rowVersion"] > created["payload"]["rowVersion"]
    assert JSON.decode!(Publisher.encode_wire_notice(updated))["payload"] == canonical.()
    before = canonical.()
    assert {:ok, _} = Dispatch.dispatch(db, handlers, update)
    assert observed_classes() == ["verb.accepted"]
    assert canonical.() == before
  end

  defp elect_work_item_reminders!(handlers) do
    law =
      Path.join(System.tmp_dir!(), "firehose-reminder-law-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(law) end)
    Tightbeam.TerminalReactionFixture.load_work_items!(law, Map.keys(handlers), false)
  end

  defp message_fixture(id, seq, session_key, content) do
    %{
      id: id,
      seq: seq,
      session_key: session_key,
      role: "user",
      message_type: nil,
      content: content,
      timestamp: seq,
      sender: "user:fixture",
      device_id: nil,
      client_message_id: nil,
      reply_to_message_id: nil,
      reply_to_client_message_id: nil,
      llm_visible_message_id: id,
      attachments: [],
      attention_tier: 1
    }
  end

  defp lww(current, candidate) do
    if candidate["rowVersion"] >= current["rowVersion"], do: candidate, else: current
  end

  defp assert_effects_match!(declared, observed) do
    extra = declared -- observed
    missing = observed -- declared

    if extra != [] or missing != [] do
      raise ArgumentError,
            "handler effect mismatch: extra=#{inspect(extra)} missing=#{inspect(missing)}"
    end

    :ok
  end

  defp assert_per_verb_effects!(config, verb, observed) do
    declared = Gateway.handler_effects(config)[verb]
    observed = observed |> Enum.uniq() |> Enum.sort()
    assert_effects_match!(declared, observed)

    for effect <- declared do
      error =
        assert_raise ArgumentError, fn ->
          assert_effects_match!(List.delete(declared, effect), observed)
        end

      assert Exception.message(error) =~ effect
    end
  end

  defp observed_classes do
    drain_notices()
    |> Enum.map(& &1["class"])
  end

  defp wait_until(check, attempts \\ 200) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(5)
        wait_until(check, attempts - 1)
    end
  end

  defp drain_notices(acc \\ []) do
    _ = :sys.get_state(Hub)

    receive do
      {:firehose_notice, notice} ->
        Hub.delivered(Hub, self())
        drain_notices([notice | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp observed_state_classes do
    observed_classes()
    |> state_classes()
  end

  defp observed_state_notices do
    drain_notices()
    |> Enum.filter(&match?({:ok, _row}, Tightbeam.Firehose.Registry.fetch(&1["class"])))
    |> Enum.group_by(& &1["class"])
  end

  defp assert_substrate_messages_created!(db, expected_messages, expected_batch_assignment_ids) do
    expected_rows =
      Enum.map(expected_messages, fn {session_key, content} ->
        rows =
          db
          |> StateResources.query_messages_for_session(session_key)
          |> Enum.filter(fn row ->
            row.role == "assistant" and row.message_type == "substrate" and
              row.sender == "process:tightbeam" and row.content == content
          end)

        assert [message] = rows
        canonical = StateResources.message(message)

        assert canonical["sessionKey"] == session_key
        assert canonical["messageType"] == "substrate"
        assert canonical["content"] == content
        refute Map.has_key?(canonical, "marker")

        {message, canonical, session_key}
      end)

    notices = drain_notices()
    message_notices = Enum.filter(notices, &(&1["class"] == "message.created"))
    expected_ids = expected_rows |> Enum.map(fn {message, _, _} -> message.id end) |> Enum.sort()
    actual_ids = Enum.map(message_notices, & &1["payload"]["id"])
    extra_ids = actual_ids -- expected_ids

    assert length(actual_ids) == length(Enum.uniq(actual_ids)),
           "duplicate message.created rows: #{inspect(actual_ids)}"

    assert Enum.all?(expected_ids, &(&1 in actual_ids))

    Enum.each(message_notices, fn notice ->
      message_id = notice["payload"]["id"]
      row = StateResources.query_message(db, message_id)
      assert row
      canonical = StateResources.message(row)

      assert notice["refs"]["messageId"] == message_id
      assert notice["refs"]["sessionKey"] == row.session_key
      assert notice["refs"]["ownerUserId"] == "carla"
      assert notice["payload"] == canonical
      assert JSON.decode!(Publisher.encode_wire_notice(notice))["payload"] == canonical

      if message_id in extra_ids do
        assert_batched_attest_message!(db, row, expected_batch_assignment_ids)
      end

      item_bytes = StateResources.encode_item("transcript messages", canonical)

      assert String.contains?(
               Publisher.encode_wire_notice(notice),
               "\"payload\":" <> item_bytes
             )
    end)

    {notices, actual_ids}
  end

  defp assert_batched_attest_message!(db, row, expected_assignment_ids) do
    assert row.session_key == Org.personal_session_key("carla")
    assert row.role == "user"
    assert row.message_type == "substrate"
    assert row.sender == "process:tightbeam"

    prefix = "[from process:tightbeam]\n\n"
    assert String.starts_with?(row.content, prefix)
    envelope = String.replace_prefix(row.content, prefix, "")

    assert [batch_id] =
             Regex.run(~r/^\[batched notices: \d+\]\nbatchId=(nb_[0-9a-f-]+) /, envelope,
               capture: :all_but_first
             )

    batch = NoticeBatcher.batch(db, batch_id)
    assert batch
    assert batch.session_key == row.session_key
    assert batch.envelope == envelope

    members = NoticeBatcher.members(db, batch_id)
    assert length(members) == batch.member_count
    assert members != []

    Enum.each(members, fn member ->
      wake = Wakes.get(db, member.source_wake_id)
      assert wake
      assert wake.session_key == row.session_key
      assert wake.origin == member.sender_principal
      assert wake.prompt == member.payload
      assert wake.assignment_id in expected_assignment_ids
      assert member.class == "fyi"
      assert member.state == "included"

      assert [attest_id, kind, assignment_id] =
               Regex.run(
                 ~r/^Attest (att_[A-Za-z0-9-]+) \(([^)]+)\) was filed on assignment (asg_[A-Za-z0-9-]+)\.$/,
                 member.payload,
                 capture: :all_but_first
               )

      assert assignment_id == wake.assignment_id

      assert Enum.any?(Tightbeam.Assignments.list_attests(db, assignment_id), fn attest ->
               attest.id == attest_id and attest.kind == kind
             end)
    end)
  end

  defp notice_state_classes({notices, message_ids}) do
    notices
    |> Enum.reject(fn notice ->
      notice["class"] == "message.created" and notice["payload"]["id"] in message_ids
    end)
    |> Enum.map(& &1["class"])
    |> state_classes()
  end

  defp state_classes(classes) do
    Enum.filter(classes, &match?({:ok, _row}, Tightbeam.Firehose.Registry.fetch(&1)))
  end

  defp finish_next_turn!(db, session_key, lane) do
    {:ok, turn} = Ledger.claim_next(db, session_key, lane)

    :ok =
      Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

    # Turn lifecycle effects belong to the test's explicit queue drain, not
    # to the handler effect set asserted by the surrounding matrix case.
    _ = observed_state_classes()

    turn
  end

  defp start_delivery_scheduler(db) do
    name = String.to_atom("firehose_batch_delivery_#{System.unique_integer([:positive])}")

    start_supervised!(
      Supervisor.child_spec(
        {Wakes,
         db: db,
         name: name,
         tick_ms: 60_000,
         deliver: fn wake ->
           {:ok, delivery} =
             DB.transaction(db, fn txn ->
               Gateway.deliver_prompt_in_txn(
                 txn,
                 wake.session_key,
                 wake.origin,
                 wake.prompt,
                 wake_id: wake.wake_id,
                 sender: wake.origin,
                 target_gate: wake,
                 fire_wake_in_txn: true
               )
             end)

           Gateway.complete_delivery(db, delivery)
         end},
        id: name
      )
    )

    name
  end

  defp register_testhost(db) do
    register_hosts(db, %{
      "testhost" => %{ssh: nil, base_dir: System.tmp_dir!(), cli_bin: nil}
    })

    Org.create(db, %{
      session_key: Org.personal_session_key("carla"),
      display_name: "Main",
      kind: "main",
      is_built_in: true,
      adopted: true,
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Tightbeam.Model.new("fable")
    })
  end

  defp pending_decision_notice!(db, request_id) do
    assert {:ok, [[wake_id]]} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE consumer='prompt' AND state='pending' AND obligationRef=?1",
               [Wakes.decision_request_notice_ref(request_id)]
             )

    wake_id
  end

  defp assert_decision_notice_cleared!(db, request_id, wake_id) do
    cancellation = receive_notice()
    assert cancellation["class"] == "wake.canceled"
    assert cancellation["refs"]["wakeId"] == wake_id
    assert cancellation["payload"]["state"] == "canceled"
    assert %{state: "canceled", fired_at: nil} = Wakes.get(db, wake_id)

    assert {:ok,
            [
              [
                "process",
                "tightbeam:escalation",
                "obligation_disposed",
                "decision_request",
                ^request_id,
                "disposition",
                "decision_request_transition",
                ^request_id
              ]
            ]} =
             DB.query(
               db,
               "SELECT requesterKind,requesterId,reasonKind,causalSourceKind,causalSourceId,outcomeKind,dispositionKind,dispositionId FROM wake_cancellations WHERE wakeId=?1",
               [wake_id]
             )
  end

  defp receive_dialog_transition_notice do
    # Main's row reactions may publish item snapshots between these transitions.
    case receive_notice() do
      %{"class" => "work_item.updated", "refs" => %{"workItemId" => "wi_dialog"}} ->
        receive_dialog_transition_notice()

      notice ->
        notice
    end
  end

  defp receive_notice do
    assert_receive {:firehose_notice, notice}
    Hub.delivered(Hub, self())
    notice
  end
end
