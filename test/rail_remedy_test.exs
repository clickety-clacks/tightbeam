defmodule Tightbeam.RailRemedyTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureLog
  alias Tightbeam.Model

  @user_id "test-user"

  alias Tightbeam.{
    Archetypes,
    Assignments,
    ConnRegistry,
    DB,
    Dispatch,
    EventLog,
    Gateway,
    Idempotency,
    ModelCatalog,
    Org,
    RailRemedy,
    Roles,
    Rules,
    Wakes,
    WorkItems
  }

  setup do
    db = :"rail_remedy_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('#{@user_id}', 0, 1)"
      )

    holder = session(db, "holder", @user_id, "claude", "agentic-engineering.coder")

    reviewer =
      session(db, "reviewer-session", @user_id, "claude", "agentic-engineering.reviewer-code")

    Roles.create!(db, "reviewer", @user_id, reviewer.session_key)

    # Canonicalize the tmp base: Darwin's System.tmp_dir!/0 sits under the /var
    # symlink (/var -> /private/var), and Containment.rail_profile/1 (the rail scratch
    # write-root) refuses uncanonical components, which fails the contained script
    # launch (error:1) instead of letting it return a clean deny.
    tmp_base = to_string(:string.trim(:os.cmd(~c(realpath #{System.tmp_dir!()}))))

    base_dir =
      Path.join(tmp_base, "tightbeam-remedy-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(base_dir, "identity/rules"))

    # Spawn readiness checks for an adapter under this base_dir. It used to resolve
    # to a sibling checkout that happened to exist on the developer's machine (#46),
    # so these spawn-remedy tests passed without ever staging one.
    for bin <- ["claude-agent-acp", "codex-acp"] do
      adapter = Path.join([base_dir, "adapters", "node_modules", ".bin", bin])
      File.mkdir_p!(Path.dirname(adapter))
      File.write!(adapter, "#!/bin/sh\nexit 0\n")
      File.chmod!(adapter, 0o755)
    end

    for module <- [Tightbeam.Harness.Claude, Tightbeam.Harness.Codex] do
      manifest =
        Path.join([base_dir, "adapters", "node_modules", module.install_package(), "package.json"])

      File.mkdir_p!(Path.dirname(manifest))
      File.write!(manifest, JSON.encode!(%{"version" => module.adapter_version()}))
    end

    handlers =
      Gateway.handlers(%{
        db: db,
        wake_tick_ms: 1_000,
        credential_status: fn _provider -> :onboarded end,
        credential_kind: fn _provider -> :subscription end,
        patch_adapter: fn _harness, _path -> :ok end
      })

    on_exit(fn ->
      File.rm_rf!(base_dir)
      :persistent_term.erase(Rules)
    end)

    registry =
      start_supervised!(Supervisor.child_spec({ConnRegistry, name: nil}, id: :scheduler_registry))

    lane = :"remedy_lane_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec({Tightbeam.NoticeBatcherFixture.LaneStub, lane}, id: :scheduler_lane)
    )

    %{
      db: db,
      base_dir: base_dir,
      handlers: handlers,
      holder: holder,
      reviewer: reviewer,
      delivery_opts: [conn_registry: registry, lane_manager: lane]
    }
  end

  test "completion review gate stores one ordinary notice for the accountable owner", ctx do
    main = session(ctx.db, Org.personal_session_key(@user_id), @user_id, "claude", "orchestrator")
    assignment = assignment(ctx, "review staffing stays outside the core", "policy")
    load_completion_gate(ctx)

    completion = completion_call(assignment.id)

    # The completion is recorded while review is pending; the card stays open.
    assert {:ok, %{assignment: %{state: "open"}, attest: %{kind: "completion"}}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion)

    assert {:ok, [[session_key, prompt, consumer, origin, creator_session_key, summon]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,prompt,consumer,origin,creatorSessionKey,summon FROM wakes WHERE assignmentId=?1 AND origin='remedy:completion-requires-review'",
               [assignment.id]
             )

    # A user-opened card without a delivery owner reaches the owner's main session.
    assert session_key == main.session_key

    assert prompt ==
             "Coordinate independent review of assignment #{assignment.id}; preserve current evidence and direct staffing through its accountable owner."

    assert consumer == "prompt"
    assert origin == "remedy:completion-requires-review"
    assert creator_session_key == nil
    assert summon == 1

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM wakes WHERE assignmentId=?1 AND origin='remedy:completion-requires-review'",
               [assignment.id]
             )

    assert RailRemedy.episode(ctx.db, "completion-requires-review", assignment.id) == nil
  end

  test "learned engineering completion gate records the report and routes its qualified notice",
       ctx do
    main =
      session(
        ctx.db,
        Org.personal_session_key(@user_id),
        @user_id,
        "claude",
        "agentic-engineering.orchestrator"
      )

    assignment = assignment(ctx, "learned completion review", "policy")
    assert :initialized = Tightbeam.Identity.init!(ctx.base_dir)
    assert {:ok, _} = Tightbeam.Identity.learn!(ctx.base_dir, "agentic-engineering", "test")
    Archetypes.load!(ctx.base_dir)
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    name = "agentic-engineering.completion-requires-review"
    snapshot = Rules.effective_snapshot()
    gate = Enum.find(snapshot.rules, &(&1.name == name))
    assert gate.owner == {:kungfu, "agentic-engineering"}

    # Exercise this consumer with the actual learned declaration, independently
    # of the other completion prerequisites in the same bundle.
    Rules.with_snapshot(%{snapshot | rules: [gate]}, fn ->
      assert {:ok, %{assignment: %{state: "open"}, attest: %{kind: "completion"}}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))
    end)

    recipient = main.session_key

    assert {:ok, [[^recipient, "prompt", 1]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,consumer,summon FROM wakes WHERE assignmentId=?1 AND origin=?2",
               [assignment.id, "remedy:" <> name]
             )

    assert RailRemedy.episode(ctx.db, name, assignment.id) == nil
  end

  test "completion review notice reaches the accountable session instead of the holder", ctx do
    main = session(ctx.db, Org.personal_session_key(@user_id), @user_id, "claude", "orchestrator")
    orchestrator = session(ctx.db, "lane-orchestrator", @user_id, "claude", "orchestrator")
    delivery_owner = session(ctx.db, "delivery-owner", @user_id, "claude", "orchestrator")
    item = work_item(ctx, "accountable review notice")

    {:ok, _} =
      DB.query(ctx.db, "UPDATE work_items SET deliveryOwnerSessionKey=?2 WHERE id=?1", [
        item.id,
        delivery_owner.session_key
      ])

    lane =
      Assignments.__handle__(ctx.db, "assign", %{
        verb: "assign",
        origin: "user:#{@user_id}",
        principal: {:user, @user_id},
        session_key: orchestrator.session_key,
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 1_000,
        params: %{
          subject: "orchestrate the lane",
          work_item_id: item.id,
          idempotency_key: nil,
          effect_kind: "coordination"
        }
      })

    # Each producer card is held by the coder and opened by the orchestrator.
    [delegated, current, opener, owner_main, unrouted] =
      for subject <- ~w(delegated current opener owner-main unrouted) do
        producer = assignment(ctx, "review notice #{subject}", item.id)

        {:ok, _} =
          DB.query(
            ctx.db,
            "UPDATE assignments SET openedByUser=NULL, openedBySession=?2 WHERE id=?1",
            [producer.id, orchestrator.session_key]
          )

        producer
      end

    load_completion_gate(ctx)

    complete = fn producer ->
      result = Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(producer.id))
      {result, review_notice_recipients(ctx, producer.id)}
    end

    retire = fn session ->
      {:ok, _} =
        DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
          session.session_key
        ])
    end

    # The opener still holds open work on the item, so it is the delegated owner.
    assert {{:ok, %{assignment: %{state: "open"}}}, [recipient]} = complete.(delegated)
    assert recipient == orchestrator.session_key

    assert %{state: "closed", outcome: "revoked"} = revoke(ctx, lane.id)
    assert {{:ok, %{assignment: %{state: "open"}}}, [recipient]} = complete.(current)
    assert recipient == delivery_owner.session_key

    retire.(delivery_owner)
    assert {{:ok, %{assignment: %{state: "open"}}}, [recipient]} = complete.(opener)
    assert recipient == orchestrator.session_key

    retire.(orchestrator)
    assert {{:ok, %{assignment: %{state: "open"}}}, [recipient]} = complete.(owner_main)
    assert recipient == main.session_key

    # With no active accountable session the completion is refused and no
    # notice falls back to the holder.
    retire.(main)

    assert {{:error, %{reason: "remedy_fired", producer: nil}}, []} = complete.(unrouted)
  end

  test "real remedy assignment preserves work-item attribution with and without reminder rails",
       ctx do
    for reminders <- [false, true] do
      if reminders,
        do:
          Tightbeam.TerminalReactionFixture.load_work_items!(
            ctx.base_dir,
            Map.keys(ctx.handlers),
            false
          )

      item = work_item(ctx, "Remedy linked item #{reminders}")
      original = assignment(ctx, "Remedy linked assignment", item.id)
      assert original.id
      put_rules(ctx, review_gate() <> "\nwork_item = \"{work_item_id}\"\n")
      Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

      assert {:error, %{reason: "remedy_fired", producer: review_id}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(original.id))

      assert assignment_row(ctx.db, review_id).workItemId == item.id

      assert {:ok, [[encoded]]} =
               DB.query(
                 ctx.db,
                 "SELECT event FROM row_reaction_events WHERE json_extract(event,'$.sourceAfter.id')=?1 AND json_extract(event,'$.principal.kind')='remedy'",
                 [review_id]
               )

      event = JSON.decode!(encoded)

      assert event["principal"] == %{
               "kind" => "remedy",
               "id" => "completion-needs-review",
               "action" => "assign",
               "ownerUserId" => @user_id
             }

      assert event["sourceAfter"]["workItemId"] == item.id
    end
  end

  test "absent fact assigns under the remedy principal and actor closes after linked review",
       ctx do
    assignment = assignment(ctx, "original", "policy")
    load_review_gate(ctx)
    completion = completion_call(assignment.id)

    assert {:error,
            %{
              reason: "remedy_fired",
              producer: review_id,
              rule: "completion-needs-review"
            }} = Dispatch.dispatch(ctx.db, ctx.handlers, completion)

    assert %{
             status: "live",
             producer_key: ^review_id,
             occurrence: 1,
             rewake_count: 0
           } = RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id)

    review = assignment_row(ctx.db, review_id)
    assert review.reviewsAssignmentId == assignment.id
    assert review.openedByUser == @user_id
    assert review.openedBySession == nil

    assert {:ok, [[principal]]} =
             DB.query(
               ctx.db,
               "SELECT principal FROM events WHERE verb = 'assign' AND kind = 'verb' ORDER BY id DESC LIMIT 1"
             )

    assert principal == "remedy:assign:completion-needs-review"

    verdict(ctx, review_id, "reviewed-clean")

    assert {:ok, %{assignment: %{state: "closed"}}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion)

    assert %{status: "closed"} =
             RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id)
  end

  test "assign remedy preserves declared file metadata", ctx do
    assignment = assignment(ctx, "declared files")

    put_rules(
      ctx,
      String.replace(
        review_gate(),
        ~s(reviews = "{assignment_id}"),
        ~s(reviews = "{assignment_id}"\nfiles = ["lib/a.ex", "{assignment_id}"])
      )
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assert {:error, %{reason: "remedy_fired", producer: review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert Enum.sort(Assignments.declared_files(ctx.db, review_id)) ==
             Enum.sort(["lib/a.ex", assignment.id])
  end

  test "declared recurrence suppression stops a repeat before another producer turn", ctx do
    assignment = assignment(ctx, "recurring")
    put_rules(ctx, review_gate() <> recurrence_declaration())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    first =
      completion_call(assignment.id)
      |> put_in([:params, :recurrence_receipt_id], "receipt-1")
      |> put_in([:params, :recurrence_sequence], 1)
      |> put_in([:params, :failure_class], "review-gate")
      |> put_in([:params, :failure_code], "missing-review")

    dispatch_key = "rail-dispatch:completion-needs-review:#{assignment.id}:1"

    # Crash specimen: persist the recurrence boundary, deliver the producer, then
    # simulate a crash before RailRemedy records the delivered target. The normal
    # retry must replay the same producer and finish the boundary without a second.
    assert :dispatch =
             Tightbeam.RecurrenceSuppression.prepare_first(
               ctx.db,
               %{
                 statute: "completion-needs-review",
                 subject: assignment.id,
                 receipt_id: "receipt-1"
               },
               dispatch_key
             )

    producer_call = %{
      verb: "assign",
      origin: "remedy:completion-needs-review",
      principal:
        {:remedy, %{statute: "completion-needs-review", action: "assign", owner: @user_id}},
      session_key: ctx.reviewer.session_key,
      target_role: "reviewer",
      role_fallback: false,
      params: %{
        subject: "review #{assignment.id}",
        reviews_assignment_id: assignment.id,
        idempotency_key: dispatch_key
      }
    }

    assert {:ok, delivered_review} = Dispatch.dispatch(ctx.db, ctx.handlers, producer_call)

    assert {:error, %{producer: review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, first)

    assert review_id == delivered_review.id

    assert {:error, %{producer: ^review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, first)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               """
               SELECT count(*) FROM wakes
               WHERE COALESCE(consumer, '') != 'effort_probe'
               """
             )

    assert %{rewake_count: 0} =
             RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id)

    second =
      first
      |> put_in([:params, :recurrence_receipt_id], "receipt-2")
      |> put_in([:params, :recurrence_sequence], 2)

    assert {:error, %{producer: ^review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, second)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignments WHERE reviewsAssignmentId=?1",
               [assignment.id]
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               """
               SELECT count(*) FROM wakes
               WHERE COALESCE(consumer, '') != 'effort_probe'
               """
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM recurrence_suppression_events WHERE outcome='recurrence_repeat_suppressed'"
             )

    assert {:ok, [[target_session, "delivered", dispatch_key]]} =
             DB.query(
               ctx.db,
               "SELECT targetSession,state,dispatchKey FROM recurrence_suppression_deliveries"
             )

    assert target_session == ctx.reviewer.session_key
    assert dispatch_key == "rail-dispatch:completion-needs-review:#{assignment.id}:1"

    assert {:ok, [[^target_session]]} =
             DB.query(
               ctx.db,
               "SELECT targetSession FROM recurrence_suppression_episodes"
             )
  end

  test "replaying a first occurrence close leaves the second occurrence live", ctx do
    assignment = assignment(ctx, "reentered", "policy")
    [rule] = load_review_gate(ctx)
    completion = completion_call(assignment.id)

    assert {:error, %{producer: review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion)

    verdict(ctx, review_id, "reviewed-clean")

    assert {:allow, [{"completion-needs-review", subject, occurrence}], []} =
             Rules.decide(ctx.db, completion)

    assert subject == assignment.id
    assert occurrence == 1
    assert RailRemedy.close(ctx.db, "completion-needs-review", subject, occurrence)

    assert %{outcome: "reopened-dispatched"} =
             RailRemedy.fire(ctx.db, ctx.handlers, rule, subject, completion)

    assert %{status: "live", occurrence: 2} =
             RailRemedy.episode(ctx.db, "completion-needs-review", subject)

    refute RailRemedy.close(ctx.db, "completion-needs-review", subject, occurrence)

    assert %{status: "live", occurrence: 2} =
             RailRemedy.episode(ctx.db, "completion-needs-review", subject)
  end

  test "remedy audit failure retains the outcome and logs a safe cause", ctx do
    assignment = assignment(ctx, "remedy audit fixture", "policy")
    load_review_gate(ctx)

    assert :ok =
             DB.execute(ctx.db, """
             CREATE TRIGGER refuse_remedy_event
             BEFORE INSERT ON lifecycle_events
             WHEN NEW.kind = 'rail_remedy'
             BEGIN SELECT RAISE(FAIL, 'private-remedy-event-reason'); END
             """)

    log =
      capture_log(fn ->
        assert {:error, %{producer: producer}} =
                 Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

        assert %{status: "live", producer_key: ^producer} =
                 RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id)
      end)

    warning =
      log
      |> String.split("\n")
      |> Enum.find(&String.contains?(&1, "Rail remedy outcome recording failed"))

    assert warning =~
             "Rail remedy outcome recording failed (error MatchError, caused by error Tightbeam.DB.Error: exception raised)"

    refute warning =~ "private-remedy-event-reason"
    refute warning =~ assignment.id
  end

  test "remedy producer assign traverses dispatch and is denied by a script statute", ctx do
    assignment = assignment(ctx, "script-gated-producer")
    install_script_assign_gate!(ctx)
    put_rules(ctx, review_gate() <> script_assign_gate())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assert {:error,
            %{
              reason: "remedy_fired",
              producer: nil,
              rule: "completion-needs-review"
            }} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id) == nil

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignments WHERE reviewsAssignmentId = ?1",
               [assignment.id]
             )

    assert %{
             rule: "script-block-remedy-assign",
             edge: "verb",
             reason: "rule_denied",
             script_exit_class: "returned",
             origin: "remedy:completion-needs-review",
             principal: "remedy:assign:completion-needs-review"
           } =
             Enum.find(
               EventLog.rail_denials(ctx.db, 0, 10),
               &(&1.rule == "script-block-remedy-assign")
             )

    assert %{
             "verb" => "assign",
             "origin" => "remedy:completion-needs-review",
             "return" => "block",
             "exit_class" => "returned"
           } =
             ctx.db
             |> EventLog.lifecycle_events()
             |> Enum.find(
               &(&1.kind == "rail_script" and &1.subject == "script-block-remedy-assign")
             )
             |> Map.fetch!(:detail)
             |> JSON.decode!()

    assert [%{"outcome" => "blocked", "producer_id" => nil}] = remedy_events(ctx.db)
  end

  test "surface policy returns a differently named nested rule denial without a producer", ctx do
    assignment = assignment(ctx, "surfaced-producer")
    put_rules(ctx, surfaced_review_gate() <> conditional_blocker())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assert {:error,
            %{
              reason: "remedy_blocked",
              producer: nil,
              rule: "conditional-remedy-blocker",
              ref: producer_id,
              message: message
            }} = Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert producer_id == assignment.id
    assert message == "conditional-remedy-blocker: runtime quota"
    assert RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id) == nil
    assert [%{"outcome" => "blocked", "producer_id" => nil}] = remedy_events(ctx.db)
  end

  test "TTL reclaim racing a live original dispatch produces exactly one external effect", ctx do
    assignment = assignment(ctx, "ttl")
    load_review_gate(ctx)
    parent = self()
    assign = ctx.handlers["assign"]

    {:ok, counter} = Agent.start_link(fn -> 0 end)

    handlers =
      Map.put(ctx.handlers, "assign", fn call ->
        first? = Agent.get_and_update(counter, &{&1 == 0, &1 + 1})

        if first? do
          send(parent, {:original_dispatch_running, self()})
          receive do: (:release_original_dispatch -> :ok)
        end

        assign.(call)
      end)

    original =
      Task.async(fn ->
        Dispatch.dispatch(ctx.db, handlers, completion_call(assignment.id))
      end)

    # The handler only reaches this send after the remedy fires and dispatch has
    # written the episode, so the wait spans real DB work. Measured over 732 runs
    # on 12 concurrent BEAMs at `+S 2:2`: p50 3ms, p99 82ms, max 191ms -- the
    # 100ms assert_receive default sits inside that spread, which is why it flaked.
    assert_receive {:original_dispatch_running, original_pid}, 5_000

    stale = System.system_time(:millisecond) - 60_001

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        UPDATE rail_remedy_episodes
        SET openedAt = ?2
        WHERE statute = 'completion-needs-review' AND subject = ?1 AND status = 'dispatched'
        """,
        [assignment.id, stale]
      )

    reclaimed =
      Task.async(fn ->
        Dispatch.dispatch(ctx.db, handlers, completion_call(assignment.id))
      end)

    assert {:error, %{producer: producer}} = Task.await(reclaimed)
    send(original_pid, :release_original_dispatch)
    assert {:error, %{producer: nil}} = Task.await(original)

    assert %{occurrence: 1, producer_key: ^producer, status: "live"} =
             RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignments WHERE reviewsAssignmentId = ?1",
               [assignment.id]
             )
  end

  test "spawn remedy TTL replay restores the original producer session", ctx do
    assignment = assignment(ctx, "spawn-replay")
    put_rules(ctx, spawn_remedy())
    handlers = spawn_handlers(ctx)
    Rules.load!(ctx.base_dir, Map.keys(handlers))

    assert {:error, %{producer: producer}} =
             Dispatch.dispatch(ctx.db, handlers, completion_call(assignment.id))

    stale = System.system_time(:millisecond) - 60_001

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        UPDATE rail_remedy_episodes
        SET status = 'dispatched', producerKey = NULL, claimToken = 'crashed', openedAt = ?2
        WHERE statute = 'spawn-remedy' AND subject = ?1
        """,
        [assignment.id, stale]
      )

    assert {:error, %{producer: ^producer}} =
             Dispatch.dispatch(ctx.db, handlers, completion_call(assignment.id))

    assert %{status: "live", producer_key: ^producer, occurrence: 1} =
             RailRemedy.episode(ctx.db, "spawn-remedy", assignment.id)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM sessions WHERE handle = 'reviewer-new'", [])

    assert %{session_key: ^producer} =
             Idempotency.get(
               ctx.db,
               @user_id,
               "spawn",
               "rail-dispatch:spawn-remedy:#{assignment.id}:1"
             )
  end

  test "spawn reserve-then-act collapses racing remedy calls without handle uniqueness", ctx do
    handlers = spawn_handlers(ctx)
    spawn = handlers["spawn"]
    key = "rail-dispatch:spawn-race:subject:1"

    calls =
      for _ <- 1..8 do
        Task.async(fn ->
          spawn.(%{
            verb: "spawn",
            origin: "remedy:spawn-race",
            principal: {:remedy, %{statute: "spawn-race", action: "spawn", owner: @user_id}},
            session_key: nil,
            params: %{
              display_name: "Unconstrained Racer",
              harness: "codex",
              model: "test",
              idempotency_key: key
            }
          })
        end)
      end

    session_keys = calls |> Enum.map(&Task.await(&1, 5_000).session_key) |> Enum.uniq()
    assert [_session_key] = session_keys

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM sessions WHERE displayName = 'Unconstrained Racer'",
               []
             )
  end

  test "wake remedy reclaims a retired target through its wake ledger row", ctx do
    assignment = assignment(ctx, "wake-reclaim")
    put_rules(ctx, wake_gate())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assert {:error, %{producer: producer}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    first_wake_id = producer
    first_key = "rail-dispatch:wake-remedy:#{assignment.id}:1"

    assert %{session_key: ^first_wake_id} =
             Idempotency.get(ctx.db, "remedy:wake-remedy", "wake", first_key)

    assert %{session_key: target_session} = Wakes.get(ctx.db, first_wake_id)
    assert target_session == ctx.reviewer.session_key

    Org.retire(ctx.db, target_session, "user:#{@user_id}", 1_000)

    assert {:error, %{producer: second_wake_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert %{status: "live", producer_key: ^second_wake_id, occurrence: 2} =
             RailRemedy.episode(ctx.db, "wake-remedy", assignment.id)

    second_key = "rail-dispatch:wake-remedy:#{assignment.id}:2"

    assert %{session_key: ^second_wake_id} =
             Idempotency.get(ctx.db, "remedy:wake-remedy", "wake", second_key)

    refute second_wake_id == first_wake_id
    assert %{session_key: second_target} = Wakes.get(ctx.db, second_wake_id)
    assert second_target == target_session
  end

  test "completed and revoked assignments refuse new remedy episodes", ctx do
    completed = assignment(ctx, "completed before rail", "policy")

    assert %{assignment: %{state: "closed", outcome: "completed"}} =
             Assignments.__handle__(ctx.db, "attest", completion_call(completed.id))

    revoked = assignment(ctx, "revoked before rail", "policy")
    assert %{state: "closed", outcome: "revoked"} = revoke(ctx, revoked.id)

    put_rules(ctx, wake_gate())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    for assignment <- [completed, revoked] do
      assert {:error, %{reason: "remedy_fired", producer: nil}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

      assert RailRemedy.episode(ctx.db, "wake-remedy", assignment.id) == nil
    end

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE origin = 'remedy:wake-remedy'")

    assert ["assignment-not-open", "assignment-not-open"] ==
             ctx.db
             |> remedy_events()
             |> Enum.map(& &1["outcome"])
  end

  test "assignment completion and revocation dispose pending remedy custody", ctx do
    put_rules(ctx, wake_gate())

    Tightbeam.TerminalReactionFixture.load_work_items!(
      ctx.base_dir,
      Map.keys(ctx.handlers),
      false
    )

    completed_work = work_item(ctx, "complete remedy custody")
    completed = assignment(ctx, "complete with pending remedy", completed_work.id)
    completed_wake = fire_wake_remedy(ctx, completed.id)
    verdict(ctx, completed.id, "reviewed-clean")

    assert {:ok, %{assignment: %{state: "closed", outcome: "completed"}}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(completed.id))

    revoked_work = work_item(ctx, "revoke remedy custody")
    revoked = assignment(ctx, "revoke with pending remedy", revoked_work.id)
    revoked_wake = fire_wake_remedy(ctx, revoked.id)
    assert %{state: "closed", outcome: "revoked"} = revoke(ctx, revoked.id)

    for {assignment, wake_id} <- [{completed, completed_wake}, {revoked, revoked_wake}] do
      assert %{state: "canceled", assignment_id: assignment_id} = Wakes.get(ctx.db, wake_id)
      assert assignment_id == assignment.id
      assert %{status: "closed"} = RailRemedy.episode(ctx.db, "wake-remedy", assignment.id)
    end

    assert {:ok,
            [
              [
                "tightbeam:assignments",
                "obligation_disposed",
                "assignment_transition",
                "linked_work_open",
                1,
                1
              ],
              [
                "tightbeam:assignments",
                "obligation_disposed",
                "assignment_transition",
                "linked_work_open",
                1,
                1
              ]
            ]} =
             DB.query(
               ctx.db,
               """
               SELECT requesterId, reasonKind, causalSourceKind, workImpactKind,
                      livenessTriggerKind IS NOT NULL, actionNeeded
               FROM wake_cancellations
               WHERE wakeId IN (?1, ?2)
               ORDER BY wakeId
               """,
               [completed_wake, revoked_wake]
             )
  end

  test "closing after remedy binding suppresses wake publication in its transaction", ctx do
    assignment = assignment(ctx, "close during wake dispatch")
    put_rules(ctx, wake_gate())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    wake_handler = ctx.handlers["wake"]

    handlers =
      Map.put(ctx.handlers, "wake", fn call ->
        assert %{state: "closed", outcome: "revoked"} = revoke(ctx, assignment.id)
        wake_handler.(call)
      end)

    assert {:error, %{reason: "remedy_fired", producer: nil}} =
             Dispatch.dispatch(ctx.db, handlers, completion_call(assignment.id))

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE origin = 'remedy:wake-remedy'")

    assert %{status: "closed", producer_key: nil} =
             RailRemedy.episode(ctx.db, "wake-remedy", assignment.id)

    assert [%{"outcome" => "blocked", "producer_id" => nil}] = remedy_events(ctx.db)
  end

  test "a stale due row cannot deliver after its assignment closes", ctx do
    assignment = assignment(ctx, "close after scheduler read")
    put_rules(ctx, wake_gate())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    wake_id = fire_wake_remedy(ctx, assignment.id)
    assignment_id = assignment.id

    assert %{state: "pending", assignment_id: ^assignment_id} = Wakes.get(ctx.db, wake_id)
    {:ok, _} = DB.query(ctx.db, "UPDATE wakes SET dueAt = 0 WHERE wakeId = ?1", [wake_id])
    assert %{state: "closed", outcome: "revoked"} = revoke(ctx, assignment.id)

    # The closing transaction retracts the remedy wake; delivery reads only its state.
    assert %{state: "canceled"} = Wakes.get(ctx.db, wake_id)

    test_pid = self()
    scheduler = :"closed_remedy_scheduler_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Wakes,
         name: scheduler,
         db: ctx.db,
         tick_ms: 60_000,
         deliver: fn wake -> send(test_pid, {:remedy_delivered, wake.wake_id}) end},
        id: scheduler
      )
    )

    assert :ok = Wakes.fire_due(scheduler)
    refute_received {:remedy_delivered, ^wake_id}

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId = ?1", [wake_id])
  end

  test "closed reopen and dead-live replacement bump occurrence and wire key", ctx do
    assignment = assignment(ctx, "terminal")
    load_review_gate(ctx)

    assert {:error, %{producer: first}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert RailRemedy.close(ctx.db, "completion-needs-review", assignment.id, 1)

    assert {:error, %{producer: second}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    refute second == first

    assert %{occurrence: 2} =
             RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id)

    revoke(ctx, second)

    assert {:error, %{producer: third}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    refute third in [first, second]

    assert %{occurrence: 3} =
             RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id)

    assert {:ok, [[3]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wire_idempotency WHERE operation = 'assign' AND idempotencyKey LIKE 'rail-dispatch:completion-needs-review:%'",
               []
             )
  end

  test "superseded claimant loses its fenced lease and does not add a producer", ctx do
    assignment = assignment(ctx, "fenced")
    load_review_gate(ctx)
    stale = System.system_time(:millisecond) - 60_001

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO rail_remedy_episodes
          (statute, subject, status, occurrence, rewakeCount, claimToken, openedAt)
        VALUES ('completion-needs-review', ?1, 'claimed', 1, 0, 'superseded', ?2)
        """,
        [assignment.id, stale]
      )

    assert {:error, %{producer: producer}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert {:ok, 0} =
             DB.transaction(ctx.db, fn txn ->
               DB.Txn.q(
                 txn,
                 """
                 UPDATE rail_remedy_episodes SET status = 'dispatched'
                 WHERE statute = 'completion-needs-review' AND subject = ?1
                   AND status = 'claimed' AND claimToken = 'superseded'
                 """,
                 [assignment.id]
               )

               DB.Txn.changes(txn)
             end)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignments WHERE reviewsAssignmentId = ?1 AND id = ?2",
               [assignment.id, producer]
             )
  end

  test "post-dispatch CAS loser returns quietly without reporting its producer", ctx do
    assignment = assignment(ctx, "post-dispatch-cas-loser")
    [rule] = load_review_gate(ctx)
    winner = "winner-producer"

    handlers =
      Map.put(ctx.handlers, "assign", fn _call ->
        assert {:ok, 1} =
                 DB.transaction(ctx.db, fn txn ->
                   DB.Txn.q(
                     txn,
                     """
                     UPDATE rail_remedy_episodes
                     SET status = 'live', producerKey = ?3
                     WHERE statute = ?1 AND subject = ?2 AND status = 'dispatched'
                     """,
                     [rule.name, assignment.id, winner]
                   )

                   DB.Txn.changes(txn)
                 end)

        %{id: "losing-producer"}
      end)

    assert %{outcome: "claimed-dispatched", producer_id: nil} =
             RailRemedy.fire(
               ctx.db,
               handlers,
               rule,
               assignment.id,
               completion_call(assignment.id)
             )

    assert %{status: "live", producer_key: ^winner, occurrence: 1} =
             RailRemedy.episode(ctx.db, rule.name, assignment.id)
  end

  test "denied producer dispatch releases the lease and the next edge retries", ctx do
    assignment = assignment(ctx, "retry")
    load_review_gate(ctx)
    parent = self()

    denied_handlers =
      Map.put(ctx.handlers, "assign", fn call ->
        send(parent, {:assign_attempt, call.params.idempotency_key})
        %{code: "runtime_blocker"}
      end)

    assert {:error, %{reason: "remedy_fired"}} =
             Dispatch.dispatch(ctx.db, denied_handlers, completion_call(assignment.id))

    assert RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id) == nil
    assert_received {:assign_attempt, _}

    assert {:error, %{reason: "remedy_fired"}} =
             Dispatch.dispatch(ctx.db, denied_handlers, completion_call(assignment.id))

    assert_received {:assign_attempt, _}

    assert Enum.count(remedy_events(ctx.db), &(&1["outcome"] == "blocked")) == 2
  end

  test "multi-statute actor closure closes only the statute that passed", ctx do
    assignment = assignment(ctx, "multi")
    put_rules(ctx, two_external_gates())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    now = System.system_time(:millisecond)

    for statute <- ["s1", "s2"] do
      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO rail_remedy_episodes
            (statute, subject, status, producerKey, occurrence, rewakeCount, claimToken, openedAt)
          VALUES (?1, ?2, 'live', 'reviewer-session', 1, 0, ?1, ?3)
          """,
          [statute, assignment.id, now]
        )
    end

    assert %{attest: %{verdictKind: "s1-clean"}} = verdict(ctx, assignment.id, "s1-clean")
    assert {"s1-clean"} = {hd(Assignments.verdict_kinds(ctx.db, assignment.id))}

    assert {:error, %{rule: "s2"}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert %{status: "closed"} = RailRemedy.episode(ctx.db, "s1", assignment.id)
    assert %{status: "live"} = RailRemedy.episode(ctx.db, "s2", assignment.id)
  end

  test "live episode re-wakes with a fresh occurrence-plus-counter key", ctx do
    assignment = assignment(ctx, "rewake")
    load_review_gate(ctx)
    reviewer_key = ctx.reviewer.session_key

    assert {:error, %{producer: producer}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert {:error, %{producer: ^producer}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert {:error, %{producer: ^producer}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert %{producer_key: ^producer, rewake_count: 2} =
             RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id)

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wire_idempotency WHERE operation = 'wake' AND idempotencyKey LIKE 'rail-rewake:completion-needs-review:%'",
               []
             )

    assert {:ok, [[^reviewer_key]]} =
             DB.query(
               ctx.db,
               """
               SELECT DISTINCT w.sessionKey
               FROM wire_idempotency i
               JOIN wakes w ON w.wakeId = i.sessionKey
               WHERE i.operation = 'wake'
                 AND i.idempotencyKey LIKE 'rail-rewake:completion-needs-review:%'
               """,
               []
             )
  end

  test "foreign linked verdict keeps the re-wake on the pending review holder", ctx do
    assignment = assignment(ctx, "foreign verdict")
    load_review_gate(ctx)

    assert {:error, %{producer: review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    verdict_from(ctx, ctx.holder.session_key, review_id, "reviewed-clean")

    assert {:error, %{producer: ^review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert latest_rewake_target(ctx, assignment.id) == ctx.reviewer.session_key
  end

  test "clean verdict on the latest linked card satisfies a stale review episode", ctx do
    assignment = assignment(ctx, "extra linked card", "policy")
    load_review_gate(ctx)

    assert {:error, %{producer: _review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    extra_review = linked_review(ctx, assignment.id, "extra review")
    verdict(ctx, extra_review.id, "reviewed-clean")

    assert {:ok, %{assignment: %{state: "closed", outcome: "completed"}}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))
  end

  test "sole linked card holder verdict redirects the re-wake to the producer holder", ctx do
    assignment = assignment(ctx, "holder verdict")
    load_review_gate(ctx)

    assert {:error, %{producer: review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    verdict(ctx, review_id, "changes-requested")

    assert {:error, %{producer: ^review_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert latest_rewake_target(ctx, assignment.id) == ctx.holder.session_key
  end

  test "unbound role and token fail closed without dispatch", ctx do
    assignment = assignment(ctx, "unbound")
    :ok = Roles.rm(ctx.db, "reviewer")
    load_review_gate(ctx)

    assert {:error, %{reason: "remedy_fired", producer: nil}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert RailRemedy.episode(ctx.db, "completion-needs-review", assignment.id) == nil
    assert List.last(remedy_events(ctx.db))["outcome"] == "unbound"

    assert %{"kind" => "term", "reason" => %{"$type" => "atom", "value" => "unbound_role"}} =
             List.last(remedy_events(ctx.db))["diagnostic"]

    put_rules(
      ctx,
      String.replace(review_gate(), "review {assignment_id}", "review {work_item_id}")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assert {:error, %{reason: "remedy_fired", producer: nil}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert List.last(remedy_events(ctx.db))["outcome"] == "unbound"
    assert List.last(remedy_events(ctx.db))["diagnostic"]["kind"] == "term"
    refute List.last(remedy_events(ctx.db))["diagnostic"]["reason"] == nil
  end

  test "assign remedy principal is rejected by every non-assign assignment verb", ctx do
    principal =
      {:remedy, %{statute: "completion-needs-review", action: "assign", owner: @user_id}}

    expected = %{
      code: "process_denied",
      message: "remedy principal cannot use this assignment verb"
    }

    calls = [
      {"attest", %{principal: principal, params: %{assignment_id: "missing"}}},
      {"revoke-assignment", %{principal: principal, params: %{assignment_id: "missing"}}},
      {"assignments", %{principal: principal, session_key: ctx.holder.session_key, params: %{}}},
      {"assignment-get", %{principal: principal, params: %{assignment_id: "missing"}}},
      {"attests", %{principal: principal, params: %{assignment_id: "missing"}}}
    ]

    Enum.each(calls, fn {verb, call} ->
      assert Assignments.__handle__(ctx.db, verb, call) == expected
    end)
  end

  test "remedy grammar and F1/F2 reject dead rail sets while conditional blockers load", ctx do
    put_rules(
      ctx,
      String.replace(review_gate(), ~s(produces = "reviewed-clean"), ~s(produces = "other"))
    )

    error =
      assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, Map.keys(ctx.handlers)) end)

    assert error.message =~ "completion-needs-review"
    assert error.message =~ "does not require"

    # D2: an artifact-gated remedy loads WITHOUT produces — the requirement is
    # statically satisfiable (artifact-record is constitutional) — and escapes
    # the F2 chain walk even where a verdict-gated shape would cycle.
    put_rules(ctx, artifact_gate())
    assert [_] = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    # produces stays verdict-only: an artifact-only gate must omit it.
    put_rules(
      ctx,
      String.replace(
        artifact_gate(),
        "action = \"wake\"",
        ~s(action = "wake"\nproduces = "verified")
      )
    )

    error =
      assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, Map.keys(ctx.handlers)) end)

    assert error.message =~ "valid only on a verdict-fact gate"

    # A verdict-gated remedy still requires produces.
    put_rules(
      ctx,
      String.replace(review_gate(), ~s(produces = "reviewed-clean"\n), "")
    )

    error =
      assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, Map.keys(ctx.handlers)) end)

    assert error.message =~ "must be a verdictKind required by the gate"

    put_rules(ctx, external_missing_gate())

    error =
      assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, Map.keys(ctx.handlers)) end)

    assert error.message =~ "F1"
    assert error.message =~ "missing-producer"

    put_rules(ctx, review_gate())
    error = assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, ["attest"]) end)
    assert error.message =~ "F2"
    assert error.message =~ "completion-needs-review"
    assert error.message =~ "assign"

    put_rules(ctx, review_gate() <> pure_blocker())

    error =
      assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, Map.keys(ctx.handlers)) end)

    assert error.message =~ "completion-needs-review"
    assert error.message =~ "block-remedy-assign"

    put_rules(ctx, cycle_rules())

    error =
      assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, Map.keys(ctx.handlers)) end)

    assert error.message =~ "F2 producer cycle"
    assert error.message =~ "cycle-assign"
    assert error.message =~ "cycle-wake"

    put_rules(ctx, review_gate() <> conditional_blocker())
    assert [_gate, _blocker] = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assignment = assignment(ctx, "conditional")

    assert {:error, %{reason: "remedy_fired"}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment.id))

    assert List.last(remedy_events(ctx.db))["outcome"] == "blocked"
  end

  test "per-action remedy schema and interpolation typing fail at load", ctx do
    cases = [
      {String.replace(review_gate(), ~s(subject = "review {assignment_id}"\n), ""),
       "params are missing subject"},
      {wake_remedy(), "exactly one of target_role or target_session"},
      {String.replace(spawn_remedy(), ~s(model = "test"\n), ""), "missing model"},
      {String.replace(
         review_gate(),
         ~s(reviews = "{assignment_id}"),
         ~s(reviews = "review-{assignment_id}")
       ), "whole token or literal"},
      {String.replace(
         review_gate(),
         ~s(subject = "review {assignment_id}"),
         ~s(subject = "review {unknown}")
       ), "unknown binding token"},
      {String.replace(
         review_gate(),
         ~s(action = "assign"),
         ~s(action = "assign"\non_rule_denied = "retry")
       ), "on_rule_denied must be block or surface"},
      {"""
       [[rule]]
       name = "bad-external"
       verb = "attest"
       text = "bad"
       external_producer = true
       deny_when = [{ fact = "attest.kind", op = "eq", value = "completion" }]
       """, "valid only on a verdict-fact gate"}
    ]

    Enum.each(cases, fn {law, message} ->
      put_rules(ctx, law)

      error =
        assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, Map.keys(ctx.handlers)) end)

      assert error.message =~ message
    end)
  end

  test "remedy rule-denial policy defaults to block and accepts explicit block", ctx do
    put_rules(ctx, review_gate())

    assert [%{remedy: %{on_rule_denied: "block"}}] =
             Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    put_rules(ctx, explicit_block_review_gate())

    assert [%{remedy: %{on_rule_denied: "block"}}] =
             Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
  end

  defp load_review_gate(ctx) do
    put_rules(ctx, review_gate())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
  end

  defp put_rules(ctx, contents) do
    # These files are placed at the substrate path and model org-wide remedies.
    contents =
      Tightbeam.TestRailScopeFixtures.wildcard_substrate(contents, ["rule", "policy"])

    File.write!(Path.join(ctx.base_dir, "identity/rules/remedy.toml"), contents)
  end

  defp review_gate do
    """
    [[rule]]
    name = "completion-needs-review"
    verb = "attest"
    text = "completion requires review"
    effect = "remedy"
    deny_when = [
      { fact = "attest.kind", op = "eq", value = "completion" },
      { fact = "assignment.effect_kind", op = "in", value = ["code", "policy", "release", "live_mutation"] },
      { fact = "assignment.qualifying_review_verdict_kinds", op = "not_in", value = ["reviewed-clean"] }
    ]
    [rule.remedy]
    action = "assign"
    produces = "reviewed-clean"
    target_role = "reviewer"
    [rule.remedy.params]
    subject = "review {assignment_id}"
    reviews = "{assignment_id}"
    """
  end

  defp recurrence_declaration do
    """

    [rule.recurrence_suppression]
    scope = "target_session_subject"
    fingerprint = ["statute", "target_session", "subject", "failure_class", "failure_code"]
    escalation_threshold = 3
    fallback = "operational_parent_then_main"

    [rule.recurrence_suppression.rearm]
    recovered_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]
    recurred_when = [{ fact = "caller.origin_class", op = "eq", value = "agent" }]
    """
  end

  defp explicit_block_review_gate do
    String.replace(
      review_gate(),
      ~s(action = "assign"),
      ~s(action = "assign"\non_rule_denied = "block")
    )
  end

  defp surfaced_review_gate do
    String.replace(
      review_gate(),
      ~s(action = "assign"),
      ~s(action = "assign"\non_rule_denied = "surface")
    )
  end

  defp script_assign_gate do
    """

    [[rule]]
    name = "script-block-remedy-assign"
    verb = "assign"
    text = "script blocks remedy assignment"
    [rule.check]
    script = "block-remedy-assign"
    returns = ["block"]
    [rule.check.effects]
    block = "deny"
    """
  end

  defp install_script_assign_gate!(ctx) do
    scripts = Path.join([ctx.base_dir, "identity", "rails", "scripts"])
    bin = Path.join(ctx.base_dir, "bin")
    File.mkdir_p!(scripts)
    File.mkdir_p!(bin)

    script = Path.join(scripts, "block-remedy-assign")

    File.write!(
      script,
      """
      #!/bin/sh
      IFS= read -r input
      case "$input" in
        *'"verb":"assign"'*) ;;
        *) exit 7 ;;
      esac
      case "$input" in
        *'"origin":"remedy:completion-needs-review"'*) ;;
        *) exit 8 ;;
      esac
      case "$input" in
        *'"principal":"remedy:assign:completion-needs-review"'*) printf block ;;
        *) exit 9 ;;
      esac
      """
    )

    File.chmod!(script, 0o755)

    wrapper = Path.join(bin, "tightbeam")
    File.cp!(Path.expand("fixtures/rail_exec/tightbeam", __DIR__), wrapper)
    File.chmod!(wrapper, 0o755)
  end

  defp artifact_gate do
    # verb "wake" with action "wake" would self-cycle in the F2 walk if the
    # artifact requirement did not make the statute escaping.
    """
    [[rule]]
    name = "artifact-gate"
    verb = "wake"
    text = "a results artifact is required"
    effect = "remedy"
    deny_when = [
      { fact = "assignment.artifact_kinds", op = "not_in", value = ["report"] }
    ]
    [rule.remedy]
    action = "wake"
    target_session = "{holder_key}"
    [rule.remedy.params]
    prompt = "record the results artifact for {assignment_id}"
    """
  end

  defp external_missing_gate do
    """
    [[rule]]
    name = "missing-producer"
    verb = "attest"
    text = "review required"
    deny_when = [
      { fact = "assignment.verdicts", op = "not_in", value = ["reviewed-clean"] }
    ]
    """
  end

  defp pure_blocker do
    """
    [[rule]]
    name = "block-remedy-assign"
    verb = "assign"
    text = "no remedies"
    deny_when = [
      { fact = "caller.origin_class", op = "eq", value = "remedy" }
    ]
    """
  end

  defp conditional_blocker do
    """
    [[rule]]
    name = "conditional-remedy-blocker"
    verb = "assign"
    text = "runtime quota"
    deny_when = [
      { fact = "caller.origin_class", op = "eq", value = "remedy" },
      { fact = "caller.verb_count_24h", op = "gte", value = 0 }
    ]
    """
  end

  defp cycle_rules do
    """
    [[rule]]
    name = "cycle-assign"
    verb = "assign"
    text = "assign gate"
    effect = "remedy"
    deny_when = [
      { fact = "assignment.verdicts", op = "not_in", value = ["reviewed-clean"] }
    ]
    [rule.remedy]
    action = "wake"
    produces = "reviewed-clean"
    target_session = "holder"
    [rule.remedy.params]
    prompt = "review"
    after = 1

    [[rule]]
    name = "cycle-wake"
    verb = "wake"
    text = "wake gate"
    effect = "remedy"
    deny_when = [
      { fact = "assignment.verdicts", op = "not_in", value = ["reviewed-clean"] }
    ]
    [rule.remedy]
    action = "assign"
    produces = "reviewed-clean"
    target_role = "reviewer"
    [rule.remedy.params]
    subject = "review"
    """
  end

  defp wake_remedy do
    """
    [[rule]]
    name = "wake-remedy"
    verb = "attest"
    text = "wake"
    effect = "remedy"
    deny_when = [
      { fact = "assignment.verdicts", op = "not_in", value = ["reviewed-clean"] }
    ]
    [rule.remedy]
    action = "wake"
    produces = "reviewed-clean"
    target_role = "reviewer"
    target_session = "holder"
    [rule.remedy.params]
    prompt = "review {assignment_id}"
    """
  end

  defp wake_gate do
    """
    [[rule]]
    name = "wake-remedy"
    verb = "attest"
    text = "wake"
    effect = "remedy"
    deny_when = [
      { fact = "assignment.verdicts", op = "not_in", value = ["reviewed-clean"] }
    ]
    [rule.remedy]
    action = "wake"
    produces = "reviewed-clean"
    target_session = "reviewer-session"
    [rule.remedy.params]
    prompt = "review {assignment_id}"
    after = 60000
    """
  end

  defp spawn_remedy do
    """
    [[rule]]
    name = "spawn-remedy"
    verb = "attest"
    text = "spawn"
    deny_when = [
      { fact = "assignment.verdicts", op = "not_in", value = ["reviewed-clean"] }
    ]
    effect = "remedy"
    [rule.remedy]
    action = "spawn"
    produces = "reviewed-clean"
    name = "reviewer-new"
    harness = "codex"
    model = "test"
    [rule.remedy.params]
    display = "Reviewer {assignment_id}"
    """
  end

  defp two_external_gates do
    """
    [[rule]]
    name = "s1"
    verb = "attest"
    text = "s1"
    effect = "remedy"
    deny_when = [
      { fact = "assignment.verdicts", op = "not_in", value = ["s1-clean"] }
    ]
    [rule.remedy]
    action = "assign"
    produces = "s1-clean"
    target_role = "reviewer"
    [rule.remedy.params]
    subject = "s1 review"

    [[rule]]
    name = "s2"
    verb = "attest"
    text = "s2"
    effect = "remedy"
    deny_when = [
      { fact = "assignment.verdicts", op = "not_in", value = ["s2-clean"] }
    ]
    [rule.remedy]
    action = "assign"
    produces = "s2-clean"
    target_role = "reviewer"
    [rule.remedy.params]
    subject = "s2 review"
    """
  end

  defp work_item(ctx, title) do
    WorkItems.__handle__(ctx.db, "work-item-create", %{
      verb: "work-item-create",
      origin: "user:#{@user_id}",
      principal: {:user, @user_id},
      params: %{title: title}
    })
  end

  defp assignment(ctx, subject, effect_kind_or_work_item_id \\ nil) do
    {effect_kind, work_item_id} =
      case effect_kind_or_work_item_id do
        nil ->
          {"code", nil}

        kind when kind in ~w(code policy release live_mutation evidence review coordination) ->
          {kind, nil}

        work_item_id ->
          {"policy", work_item_id}
      end

    Assignments.__handle__(ctx.db, "assign", %{
      verb: "assign",
      origin: "user:#{@user_id}",
      principal: {:user, @user_id},
      session_key: ctx.holder.session_key,
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000,
      params: %{
        subject: subject,
        work_item_id: work_item_id,
        idempotency_key: nil,
        effect_kind: effect_kind
      }
    })
  end

  defp linked_review(ctx, assignment_id, subject) do
    Assignments.__handle__(ctx.db, "assign", %{
      verb: "assign",
      origin: "user:#{@user_id}",
      principal: {:user, @user_id},
      session_key: ctx.reviewer.session_key,
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000,
      params: %{
        subject: subject,
        reviews_assignment_id: assignment_id,
        idempotency_key: nil
      }
    })
  end

  defp verdict(ctx, assignment_id, kind) do
    verdict_from(ctx, ctx.reviewer.session_key, assignment_id, kind)
  end

  defp verdict_from(ctx, session_key, assignment_id, kind) do
    Assignments.__handle__(ctx.db, "attest", %{
      verb: "attest",
      origin: "agent:#{session_key}",
      principal: {:session, session_key},
      session_key: nil,
      params: %{assignment_id: assignment_id, kind: "verdict", verdict_kind: kind}
    })
  end

  defp latest_rewake_target(ctx, assignment_id) do
    {:ok, [[session_key]]} =
      DB.query(
        ctx.db,
        """
        SELECT w.sessionKey
        FROM wire_idempotency i
        JOIN wakes w ON w.wakeId = i.sessionKey
        WHERE i.operation = 'wake'
          AND i.idempotencyKey LIKE ?1
        ORDER BY w.createdAt DESC, w.wakeId DESC
        LIMIT 1
        """,
        ["rail-rewake:completion-needs-review:#{assignment_id}:%"]
      )

    session_key
  end

  defp fire_wake_remedy(ctx, assignment_id) do
    assert {:error, %{producer: wake_id}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call(assignment_id))

    assert %{session_key: ^wake_id} =
             Idempotency.get(
               ctx.db,
               "remedy:wake-remedy",
               "wake",
               "rail-dispatch:wake-remedy:#{assignment_id}:1"
             )

    assert %{state: "pending", assignment_id: ^assignment_id} = Wakes.get(ctx.db, wake_id)
    wake_id
  end

  defp revoke(ctx, assignment_id) do
    Assignments.__handle__(ctx.db, "revoke-assignment", %{
      verb: "revoke-assignment",
      origin: "user:#{@user_id}",
      principal: {:user, @user_id},
      session_key: nil,
      params: %{assignment_id: assignment_id, reason: "test disposition"}
    })
  end

  defp load_completion_gate(ctx) do
    shipped =
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
      |> Tightbeam.TestRailScopeFixtures.wildcard_substrate(["rule", "policy"])

    File.write!(Path.join(ctx.base_dir, "identity/rules/completion.toml"), shipped)
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
  end

  defp review_notice_recipients(ctx, assignment_id) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT sessionKey FROM wakes WHERE assignmentId=?1 AND origin='remedy:completion-requires-review'",
        [assignment_id]
      )

    List.flatten(rows)
  end

  defp completion_call(assignment_id) do
    %{
      verb: "attest",
      origin: "agent:holder",
      principal: {:session, "holder"},
      session_key: nil,
      params: %{assignment_id: assignment_id, kind: "completion"}
    }
  end

  defp assignment_row(db, id) do
    Assignments.__handle__(db, "assignment-get", %{
      principal: {:user, @user_id},
      params: %{assignment_id: id}
    })
  end

  defp spawn_handlers(ctx) do
    auth_dir =
      Tightbeam.Homes.home_path(ctx.base_dir, Tightbeam.Placement.local_host_name(), :codex)

    File.mkdir_p!(auth_dir)
    File.write!(Path.join(auth_dir, "auth.json"), "{}")
    Archetypes.load!(ctx.base_dir)
    start_model_catalog(ctx)
    start_conn_registry()

    Gateway.handlers(%{
      base_dir: ctx.base_dir,
      cwd: "/tmp",
      port: 0,
      default_harness: :codex,
      default_model: Model.new("test"),
      max_live_sessions_per_user: 50,
      wake_tick_ms: 1_000,
      onboarding_lease_ms: 1_800_000,
      db: ctx.db,
      credential_status: fn _provider -> :onboarded end,
      credential_kind: fn _provider -> :subscription end,
      patch_adapter: fn _harness, _path -> :ok end
    })
  end

  defp start_conn_registry do
    if is_nil(Process.whereis(ConnRegistry)) do
      start_supervised!({ConnRegistry, name: ConnRegistry})
    end
  end

  defp start_model_catalog(ctx) do
    case Process.whereis(ModelCatalog) do
      nil ->
        start_supervised!(
          {ModelCatalog,
           base_dir: ctx.base_dir,
           db: ctx.db,
           credential_status: fn _provider -> :onboarded end,
           credential_kind: fn _provider -> :subscription end,
           credential_kind: fn _provider -> :subscription end,
           credential_kind: fn _provider -> :subscription end,
           claude_fetch: fn _, _ -> {:error, :unused} end,
           sh: fn _command ->
             catalog_reply(
               JSON.encode!(%{
                 models: [
                   %{
                     slug: "test",
                     display_name: "Test",
                     supported_reasoning_levels: []
                   }
                 ]
               })
             )
           end}
        )

        await_catalog()

      _pid ->
        :ok
    end
  end

  defp await_catalog(tries \\ 100)

  defp await_catalog(tries) when tries > 0 do
    case ModelCatalog.get(Tightbeam.Placement.local_host_name(), "codex", ModelCatalog) do
      {_, :fresh} -> :ok
      _ -> Process.sleep(5) && await_catalog(tries - 1)
    end
  end

  defp await_catalog(0), do: flunk("model catalog did not become fresh")

  defp remedy_events(db) do
    EventLog.lifecycle_events(db)
    |> Enum.filter(&(&1.kind == "rail_remedy"))
    |> Enum.map(&JSON.decode!(&1.detail))
  end

  defp session(db, key, owner, harness, archetype) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      kind: if(key == Org.personal_session_key(owner), do: "main", else: "custom"),
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: archetype,
      host: Tightbeam.Placement.local_host_name(),
      harness: harness,
      provider: if(harness == "codex", do: "openai", else: "anthropic"),
      model: Model.new("test")
    })
  end

  defp assert_unavailable(ctx, load) do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert is_list(load.())
      end)

    assert log =~ "unavailable"
    unavailable = :persistent_term.get({Rules, :unavailable_verbs})
    assert map_size(unavailable) > 0

    for {verb, _source} <- unavailable do
      assert {:deny, %{code: "rule_unavailable"}} =
               Rules.evaluate(ctx.db, %{verb: verb, origin: "user:#{@user_id}", params: %{}})
    end

    %{message: Enum.map_join(Rules.status().unavailable_verbs, "\n", & &1.reason)}
  end
end
