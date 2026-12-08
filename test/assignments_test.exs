defmodule Tightbeam.AssignmentsTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  @session_identity_shape "session-identity-v1-0114"
  @current_shape "holder-role-provenance-v1-0118"

  alias Tightbeam.{
    Assignments,
    ConditionFacts,
    DB,
    DeliveryResponsibilities,
    Dispatch,
    Gateway,
    Ledger,
    NoticeBatcher,
    Org,
    Projection,
    Roles,
    Rules,
    SessionPoAssociations,
    Supervision,
    Wakes,
    WorkItems,
    WorkState
  }

  setup do
    db = :"assignments_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)

    register_hosts(db, %{
      "lab1" => %{
        ssh: nil,
        base_dir: Application.fetch_env!(:tightbeam, :base_dir),
        cli_bin: nil
      }
    })

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('admin', 1, 1), ('carla', 0, 1), ('other', 0, 1)"
      )

    holder = session(db, "holder", "carla")
    other = session(db, "other-session", "other")
    gateway_config = %{db: db, wake_tick_ms: 1_000}
    handlers = Gateway.handlers(gateway_config)

    rule_root =
      Path.join(System.tmp_dir!(), "assignment-rails-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(rule_root) end)
    law = Tightbeam.TerminalReactionFixture.load!(rule_root, Map.keys(handlers))
    %{db: db, holder: holder, other: other, handlers: handlers, law: law}
  end

  test "non-owner revocation and reopening proceed with owner warning", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "warning disposition"))

    revoked = handle(ctx, "revoke-assignment", revoke_call({:user, "other"}, assignment.id))
    assert revoked.outcome == "revoked"
    assert revoked.warning =~ "user:other acted on an assignment owned by carla"

    reopened =
      handle(ctx, "reopen-assignment", reopen_call({:user, "other"}, assignment.id, "repair"))

    assert reopened.state == "open"
    assert reopened.warning =~ "user:other acted on an assignment owned by carla"
  end

  test "upgrading assignments adds no parent links to existing rows", ctx do
    existing = ctx.handlers["assign"].(assign_call({:user, "carla"}, "existing task"))

    {:ok, :ok} =
      DB.migration_transaction(ctx.db, :prior_assignment_shape, [], [], fn txn ->
        Tightbeam.DB.Txn.exec(txn, "DROP INDEX assignments_parent")
        Tightbeam.DB.Txn.exec(txn, "ALTER TABLE assignments DROP COLUMN parentAssignmentId")
      end)

    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)
    readback = ctx.handlers["assignment-get"].(assignment_get_call({:user, "carla"}, existing.id))
    assert readback.parentAssignmentId == nil
    assert readback.subject == "existing task"
    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)
  end

  test "child parent comes from the current task or explicit override, never sole ownership",
       ctx do
    parent = ctx.handlers["assign"].(assign_call({:user, "carla"}, "parent"))
    unrelated = ctx.handlers["assign"].(assign_call({:session, "holder"}, "unrelated"))
    assert unrelated.parentAssignmentId == nil
    turn = start_running_turn(ctx.db, "holder", "work on parent")

    {:ok, _} =
      DB.query(ctx.db, "UPDATE turns SET assignmentId=?2 WHERE seq=?1", [turn.seq, parent.id])

    child = ctx.handlers["assign"].(assign_call({:session, "holder"}, "linked"))
    assert child.parentAssignmentId == parent.id
    invalid = assign_call({:session, "holder"}, "explicit invalid")
    invalid = put_in(invalid.params[:parent_assignment_id], "missing")
    unlinked = ctx.handlers["assign"].(invalid)
    assert unlinked.parentAssignmentId == nil
    assert unlinked.parentExplanation =~ "no parent was linked"
    override = put_in(invalid.params[:parent_assignment_id], unrelated.id)
    linked = ctx.handlers["assign"].(override)
    assert linked.parentAssignmentId == unrelated.id
    user_opened = ctx.handlers["assign"].(assign_call({:user, "carla"}, "user task"))
    assert user_opened.parentAssignmentId == nil
    readback = ctx.handlers["assignment-get"].(assignment_get_call({:user, "carla"}, child.id))
    assert readback.parentAssignmentId == parent.id

    assert %{state: "closed"} =
             ctx.handlers["revoke-assignment"].(revoke_call({:session, "holder"}, child.id))

    assert %{state: "open", parentAssignmentId: recorded_parent} =
             ctx.handlers["reopen-assignment"].(
               reopen_call({:session, "holder"}, child.id, "continue scope")
             )

    assert recorded_parent == parent.id

    {:ok, _} =
      DB.query(ctx.db, "UPDATE assignments SET holderKey=?2 WHERE id=?1", [
        child.id,
        ctx.other.session_key
      ])

    assert ctx.handlers["assignment-get"].(assignment_get_call({:user, "carla"}, child.id)).parentAssignmentId ==
             parent.id
  end

  for count <- [1, 2] do
    test "parent inference uses unique frozen batch evidence: #{count} assignments", ctx do
      start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
      start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

      parents =
        for n <- 1..unquote(count),
            do: ctx.handlers["assign"].(assign_call({:user, "carla"}, "parent #{n}"))

      for parent <- parents do
        {:ok, _wake} =
          DB.transaction(ctx.db, fn txn ->
            Wakes.schedule_in_txn(txn, %{
              session_key: "holder",
              origin: "process:tightbeam",
              prompt: "parent work",
              assignment_id: parent.id,
              due_at: System.system_time(:millisecond)
            })
          end)
      end

      item =
        WorkItems.__handle__(
          ctx.db,
          "work-item-create",
          work_item_call("work-item-create", {:user, "carla"}, %{title: "Unrelated work"})
        )

      {:ok, _wake} =
        DB.transaction(ctx.db, fn txn ->
          Wakes.schedule_in_txn(txn, %{
            session_key: "holder",
            origin: "process:tightbeam",
            prompt: "unrelated general message",
            work_item_id: item.id,
            due_at: System.system_time(:millisecond)
          })
        end)

      assert [_ | _] = NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 60_000)
      assert {:ok, turn} = Ledger.claim_next(ctx.db, "holder", "batch-parent-test")

      assert {:ok, [[nil]]} =
               DB.query(ctx.db, "SELECT assignmentId FROM turns WHERE seq=?1", [turn.seq])

      child = ctx.handlers["assign"].(assign_call({:session, "holder"}, "child from batch"))

      if unquote(count) == 1 do
        assert child.parentAssignmentId == hd(parents).id
      else
        assert child.parentAssignmentId == nil
        chosen = List.last(parents)
        explicit = assign_call({:session, "holder"}, "explicit batch child")
        explicit = put_in(explicit.params[:parent_assignment_id], chosen.id)
        assert ctx.handlers["assign"].(explicit).parentAssignmentId == chosen.id

        assert %{state: "closed"} =
                 ctx.handlers["revoke-assignment"].(revoke_call({:session, "holder"}, chosen.id))

        closed = ctx.handlers["assign"].(explicit)
        assert closed.parentAssignmentId == nil
        assert closed.parentExplanation =~ "it is closed"
      end
    end
  end

  test "gateway assignment lifecycle works without inactivity reminders", ctx do
    handlers = Gateway.handlers(%{db: ctx.db, wake_tick_ms: 101})

    assignment = handlers["assign"].(assign_call({:session, "holder"}, "quiet assignment"))
    assert assignment.id

    item = create_work_item(ctx, "Off interval linked item")
    set_delivery_owner(ctx, item.id, "holder")

    assert {:ok, [[routing_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id=?1", [item.id])

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE wakes SET state='fired',firedAt=?2 WHERE wakeId=?1", [
               routing_id,
               System.system_time(:millisecond)
             ])

    linked =
      handlers["assign"].(
        assign_call({:session, "holder"}, "quiet linked assignment", nil, item.id)
      )

    assert linked.workItemId == item.id

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [linked.id]
             )

    assert %{state: "closed"} =
             handlers["revoke-assignment"].(revoke_call({:user, "carla"}, linked.id))

    assert {:ok, [[slate_id]]} =
             DB.query(ctx.db, "SELECT slateWakeId FROM work_items WHERE id=?1", [item.id])

    assert is_binary(slate_id)

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE wakes SET state='fired',firedAt=?2 WHERE wakeId=?1", [
               slate_id,
               System.system_time(:millisecond)
             ])

    reopened =
      handlers["reopen-assignment"].(
        reopen_call({:user, "carla"}, linked.id, "continue quiet work")
      )

    assert reopened.state == "open"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [linked.id]
             )

    retired =
      handlers["retire"].(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: "holder",
        params: %{}
      })

    assert retired.retired_session_keys == ["holder"]
    assert Org.get(ctx.db, "holder").state == "retired"

    assert {:ok, [["closed", "revoked"]]} =
             DB.query(ctx.db, "SELECT state,outcome FROM assignments WHERE id=?1", [linked.id])

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT state FROM work_items WHERE id=?1", [item.id])

    assert {:ok, [[first_notice], [retirement_notice]]} =
             DB.query(
               ctx.db,
               """
               SELECT c.wakeId FROM wake_cancellations c JOIN wakes w ON w.wakeId=c.wakeId
               WHERE w.assignmentId=?1 AND w.state='canceled'
                 AND c.requesterId='tightbeam:retirement'
                 AND c.reasonKind='obligation_disposed'
                 AND c.causalSourceKind='assignment_transition' AND c.causalSourceId=?1
                 AND c.outcomeKind='disposition'
                 AND c.dispositionKind='assignment_transition' AND c.dispositionId=?1
                 AND c.livenessTriggerKind='routing_bracket'
                 AND c.livenessTriggerId=?2 AND c.actionNeeded=1
               """,
               [linked.id, item.id]
             )

    assert first_notice != retirement_notice

    assert {:ok, [[recipient, "pending"]]} =
             DB.query(
               ctx.db,
               "SELECT w.sessionKey,w.state FROM work_items wi JOIN wakes w ON w.wakeId=wi.slateWakeId WHERE wi.id=?1",
               [item.id]
             )

    assert recipient == Org.personal_session_key("carla")
  end

  describe "attest notices to assignment openers" do
    test "an opener does not receive a separate notice for its own attest", ctx do
      assignment = handle(ctx, "assign", assign_call({:session, "holder"}, "self-opened"))

      result = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "progress"))

      assert result.attest.bySession == "holder"

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Attest %'",
                 [assignment.id]
               )
    end

    test "a user opener does not receive its own attest notice", ctx do
      assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "self-opened by user"))

      result =
        attest_call({:user, "carla"}, assignment.id, "verdict")
        |> put_in([:params, :verdict_kind], "self-reviewed")
        |> then(&handle(ctx, "attest", &1))

      assert result.attest.byUser == "carla"

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Attest %'",
                 [assignment.id]
               )
    end

    test "session-opened cards do not receive routine progress attest notices", ctx do
      session(ctx.db, "notice-parent", "carla")

      assignment =
        handle(ctx, "assign", assign_call({:session, "notice-parent"}, "attest notice"))

      assignment_id = assignment.id

      result = handle(ctx, "attest", attest_call({:session, "holder"}, assignment_id, "progress"))
      assert result.attest.assignmentId == assignment_id

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT COUNT(*) FROM wakes
                 WHERE sessionKey='notice-parent' AND assignmentId=?1 AND prompt LIKE 'Attest %'
                 """,
                 [assignment_id]
               )
    end

    test "an unlinked ordinary verdict stays quiet for a user opener", ctx do
      personal = Org.personal_session_key("carla")
      session(ctx.db, personal, "carla")
      assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "user-opened card"))

      result =
        attest_call({:session, "other-session"}, assignment.id, "verdict")
        |> put_in([:params, :verdict_kind], "reviewed")
        |> then(&handle(ctx, "attest", &1))

      assert result.attest.bySession == "other-session"

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE sessionKey=?1 AND assignmentId=?2 AND prompt LIKE 'Attest %'",
                 [personal, assignment.id]
               )
    end

    test "an unlinked blocked verdict sends one opener notice", ctx do
      session(ctx.db, "notice-parent", "carla")
      assignment = handle(ctx, "assign", assign_call({:session, "notice-parent"}, "blocked card"))

      result =
        attest_call({:session, "holder"}, assignment.id, "verdict")
        |> put_in([:params, :verdict_kind], "blocked")
        |> then(&handle(ctx, "attest", &1))

      assert result.fact.kind == "assignment-blocked"
      assert result.fact.scope == assignment.id

      assert {:ok, [[_wake_id, "notice-parent", prompt]]} =
               DB.query(
                 ctx.db,
                 "SELECT wakeId,sessionKey,prompt FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Attest %'",
                 [assignment.id]
               )

      assert prompt =~ result.attest.id
      assert prompt =~ "(verdict)"
    end

    test "a linked review verdict notifies its review opener", ctx do
      session(ctx.db, "review-opener", "carla")
      producer = handle(ctx, "assign", assign_call({:user, "carla"}, "review target"))

      review_call =
        assign_call({:session, "review-opener"}, "review result")
        |> put_in([:params, :reviews_assignment_id], producer.id)

      review = handle(ctx, "assign", review_call)

      result =
        attest_call({:session, "holder"}, review.id, "verdict")
        |> put_in([:params, :verdict_kind], "reviewed-clean")
        |> then(&handle(ctx, "attest", &1))

      assert {:ok, [[_wake_id, "review-opener", prompt]]} =
               DB.query(
                 ctx.db,
                 "SELECT wakeId,sessionKey,prompt FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Attest %'",
                 [review.id]
               )

      assert prompt =~ result.attest.id
    end

    test "attest and first-start notices follow transferred opener custody", ctx do
      session(ctx.db, "old-opener", "carla")
      session(ctx.db, "successor-opener", "carla")

      assignment =
        dispatch!(
          ctx,
          dispatch_call({:session, "old-opener"}, "transferred opener", "Start the assignment.")
        )

      assert %{"eventId" => _event_id} =
               ctx.handlers["session-custody-transfer"].(%{
                 principal: {:user, "carla"},
                 params: %{
                   from_session_key: "old-opener",
                   to_session_key: "successor-opener",
                   idempotency_key: "move-r01-opener"
                 }
               })

      assert {:ok, [["successor-opener"]]} =
               DB.query(
                 ctx.db,
                 "SELECT currentOpenerSessionKey FROM assignments WHERE id=?1",
                 [assignment.id]
               )

      assert {:ok, first_turn} = Ledger.claim_next(ctx.db, "holder", "r01-custody-start")
      finish_running_turn(ctx.db, first_turn)

      assert {:ok, [[_wake_id, "successor-opener", start_prompt]]} =
               DB.query(
                 ctx.db,
                 "SELECT wakeId,sessionKey,prompt FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'The first holder turn %'",
                 [assignment.id]
               )

      assert start_prompt =~ assignment.id

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND sessionKey='old-opener' AND prompt LIKE 'The first holder turn %'",
                 [assignment.id]
               )

      holder_verdict =
        attest_call({:session, "holder"}, assignment.id, "verdict")
        |> put_in([:params, :verdict_kind], "blocked")
        |> then(&handle(ctx, "attest", &1))

      assert holder_verdict.fact.kind == "assignment-blocked"

      assert {:ok, [[_wake_id, "successor-opener", prompt]]} =
               DB.query(
                 ctx.db,
                 "SELECT wakeId,sessionKey,prompt FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Attest %'",
                 [assignment.id]
               )

      assert prompt =~ holder_verdict.attest.id

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND sessionKey='old-opener' AND prompt LIKE 'Attest %'",
                 [assignment.id]
               )

      successor_verdict =
        attest_call({:session, "successor-opener"}, assignment.id, "verdict")
        |> put_in([:params, :verdict_kind], "blocked")
        |> then(&handle(ctx, "attest", &1))

      assert successor_verdict.fact.kind == "assignment-blocked"

      assert {:ok, [[1]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Attest %'",
                 [assignment.id]
               )
    end

    test "idle dispatch start emits once and a later wake-carried turn stays quiet", ctx do
      session(ctx.db, "notice-parent", "carla")

      assignment =
        dispatch!(
          ctx,
          dispatch_call({:session, "notice-parent"}, "started card", "Start the card.")
        )

      assert {:ok, [[first, nil]]} =
               DB.query(
                 ctx.db,
                 "SELECT seq,wakeId FROM turns WHERE assignmentId=?1",
                 [assignment.id]
               )

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'The first holder turn %'",
                 [assignment.id]
               )

      assert {:ok, first_turn} = Ledger.claim_next(ctx.db, "holder", "r01-start-test")
      assert first_turn.seq == first

      assert {:ok, [[_wake_id, "notice-parent", prompt]]} =
               DB.query(
                 ctx.db,
                 "SELECT wakeId,sessionKey,prompt FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'The first holder turn %'",
                 [assignment.id]
               )

      assert prompt =~ assignment.id
      finish_running_turn(ctx.db, first_turn)

      second = queue_assignment_turn!(ctx, assignment)
      assert {:ok, second_turn} = Ledger.claim_next(ctx.db, "holder", "r01-start-test")
      assert second_turn.seq == second
      finish_running_turn(ctx.db, second_turn)

      assert {:ok, [[1]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'The first holder turn %'",
                 [assignment.id]
               )

      unbound = start_running_turn(ctx.db, "holder", "unbound turn")
      finish_running_turn(ctx.db, unbound)

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId IS NULL AND prompt LIKE 'The first holder turn %'"
               )

      self_opened = handle(ctx, "assign", assign_call({:session, "holder"}, "self-opened"))
      _self_turn = queue_assignment_turn!(ctx, self_opened)
      assert {:ok, self_turn} = Ledger.claim_next(ctx.db, "holder", "r01-start-test")
      finish_running_turn(ctx.db, self_turn)

      never_started =
        handle(ctx, "assign", assign_call({:session, "notice-parent"}, "never started"))

      assert {:ok, [[1]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'The first holder turn %'",
                 [assignment.id]
               )

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'The first holder turn %'",
                 [self_opened.id]
               )

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'The first holder turn %'",
                 [never_started.id]
               )
    end

    test "cutover adopts only pending legacy notices without replaying delivered or canceled rows",
         ctx do
      session(ctx.db, "notice-parent", "carla")
      assignment = handle(ctx, "assign", assign_call({:session, "notice-parent"}, "legacy card"))

      ordinary = legacy_attest_notice!(ctx, assignment, "verified")
      blocked = legacy_attest_notice!(ctx, assignment, "blocked")
      accepted = legacy_attest_notice!(ctx, assignment, "verified")
      accepted_seq = enqueue_existing_wake!(ctx, assignment, accepted)
      canceled = legacy_attest_notice!(ctx, assignment, "verified")
      undelivered = legacy_attest_notice!(ctx, assignment, "verified")

      assert {:ok, {:canceled, {_wake_id, _sender_notice}}} =
               DB.transaction(ctx.db, fn txn ->
                 Wakes.undeliverable_delivery_in_txn(
                   txn,
                   undelivered.wake_id,
                   "synthetic unresolved recipient",
                   System.system_time(:millisecond)
                 )
               end)

      cancellation = %{
        wake_id: canceled.wake_id,
        expected_origin: "agent:holder",
        requester: %{kind: "session", id: "holder"},
        reason_kind: "requester_withdrew",
        causal_source: %{
          kind: "verb_call",
          accepted_event: %{
            origin: "agent:holder",
            session_key: "holder",
            principal: {:session, "holder"}
          }
        },
        outcome: %{kind: "no_replacement"}
      }

      assert {:ok, {:accepted_in_txn, _event_id, %{canceled: true}}} =
               DB.transaction(ctx.db, fn txn -> Wakes.cancel_in_txn(txn, cancellation) end)

      ambiguous =
        Wakes.schedule(ctx.db, %{
          session_key: "notice-parent",
          origin: "agent:holder",
          creator_session_key: "holder",
          prompt:
            "Attest att_missing_#{System.unique_integer([:positive])} (verdict) was filed on assignment #{assignment.id}.",
          due_at: System.system_time(:millisecond),
          assignment_id: assignment.id,
          work_item_id: assignment.workItemId
        })

      assert :ok = Tightbeam.RowReactions.recover(ctx.db)

      # Unlinked verified verdicts are quiet under R01-A2, so the old pending
      # notice is adopted under its stable identity and then withdrawn.
      assert Wakes.get(ctx.db, ordinary.wake_id).state == "canceled"

      assert {:ok, [["canceled"]]} =
               DB.query(
                 ctx.db,
                 "SELECT status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                 [ordinary.wake_id]
               )

      assert Wakes.get(ctx.db, blocked.wake_id).state == "pending"
      assert Wakes.get(ctx.db, accepted.wake_id).delivered_turn_seq == accepted_seq
      assert Wakes.get(ctx.db, canceled.wake_id).state == "canceled"
      assert Wakes.get(ctx.db, undelivered.wake_id).state == "canceled"
      assert Wakes.get(ctx.db, ambiguous.wake_id).state == "pending"

      assert {:ok, [["pending"]]} =
               DB.query(
                 ctx.db,
                 "SELECT status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                 [blocked.wake_id]
               )

      for wake <- [accepted, canceled] do
        assert {:ok, [[0]]} =
                 DB.query(
                   ctx.db,
                   "SELECT COUNT(*) FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                   [wake.wake_id]
                 )
      end

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                 [undelivered.wake_id]
               )

      assert {:ok, [["held"]]} =
               DB.query(
                 ctx.db,
                 "SELECT status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                 [ambiguous.wake_id]
               )

      assert {:ok, [[6]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Attest %'",
                 [assignment.id]
               )
    end

    test "attest cutover uses its own watermark after an earlier terminal cutover", ctx do
      session(ctx.db, "notice-parent", "carla")
      assignment = handle(ctx, "assign", assign_call({:session, "notice-parent"}, "legacy card"))

      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 "SELECT 1 FROM row_reaction_cutovers WHERE source='assignment-attest-notices/v1'"
               )

      assert {:ok, [[terminal_watermark]]} =
               DB.query(ctx.db, "SELECT COALESCE(MAX(rowid),0) FROM wakes")

      assert {:ok, _} =
               DB.query(
                 ctx.db,
                 "INSERT OR REPLACE INTO row_reaction_cutovers(source,watermark,adoptedAt,heldCount) VALUES('terminal-notices/v1',?1,?2,0)",
                 [
                   JSON.encode!(%{"wakeRowid" => terminal_watermark}),
                   System.system_time(:millisecond)
                 ]
               )

      blocked = legacy_attest_notice!(ctx, assignment, "blocked")

      assert {:ok, [[notice_rowid]]} =
               DB.query(ctx.db, "SELECT rowid FROM wakes WHERE wakeId=?1", [blocked.wake_id])

      assert notice_rowid > terminal_watermark
      assert :ok = Tightbeam.RowReactions.recover(ctx.db)

      assert Wakes.get(ctx.db, blocked.wake_id).state == "pending"

      assert {:ok, [["pending"]]} =
               DB.query(
                 ctx.db,
                 "SELECT status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                 [blocked.wake_id]
               )

      assert {:ok, [[attest_watermark]]} =
               DB.query(
                 ctx.db,
                 "SELECT CAST(json_extract(watermark,'$.wakeRowid') AS INTEGER) FROM row_reaction_cutovers WHERE source='assignment-attest-notices/v1'"
               )

      assert attest_watermark >= notice_rowid

      assert {:ok, [[^terminal_watermark]]} =
               DB.query(
                 ctx.db,
                 "SELECT CAST(json_extract(watermark,'$.wakeRowid') AS INTEGER) FROM row_reaction_cutovers WHERE source='terminal-notices/v1'"
               )
    end
  end

  describe "attest outcome condition facts" do
    setup do
      start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
      start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
      :ok
    end

    test "completion returns its card fact and wakes only a matching condition wait", ctx do
      scheduler = :assignments_fact_scheduler
      test_pid = self()

      start_supervised!(
        {Wakes,
         db: ctx.db,
         name: scheduler,
         tick_ms: 60_000,
         deliver: fn wake ->
           send(test_pid, {:fact_wait_delivered, wake.wake_id})
           true
         end}
      )

      running_turn = start_running_turn(ctx.db, "holder", "active turn")

      assignment_call =
        assign_call({:session, "holder"}, "landed card")
        |> put_in([:params, :effect_kind], "coordination")

      assignment = handle(ctx, "assign", assignment_call)
      assert ConditionFacts.latest(ctx.db, "assignment-landed", assignment.id) == nil

      wake =
        Wakes.schedule(ctx.db, %{
          session_key: "holder",
          origin: "agent:holder",
          creator_session_key: "holder",
          prompt: "re-read the landed card",
          due_at: System.system_time(:millisecond) + 60_000,
          condition_kind: "assignment-landed",
          condition_scope: assignment.id
        })

      result =
        handle(
          ctx,
          "attest",
          attest_call({:session, "holder"}, assignment.id, "completion")
          |> Map.put(:wake_scheduler, scheduler)
        )

      assert result.fact.kind == "assignment-landed"
      assert result.fact.scope == assignment.id
      assert result.fact.origin == "process:tightbeam"
      assert result.condition_wake_hint.kind == result.fact.kind
      assert result.condition_wake_hint.scope == result.fact.scope
      assert result.condition_wake_hint.fallback_after == "2h"
      assert result.condition_wake_hint.example =~ "--when-fact assignment-landed"
      assert result.condition_wake_hint.example =~ "--when-scope '#{assignment.id}'"

      assert %{
               state: "pending",
               fired_by: "condition",
               fired_at: fired_at,
               prompt: prompt
             } = Wakes.get(ctx.db, wake.wake_id)

      assert is_integer(fired_at)
      assert prompt == wake.prompt

      assert {:ok, rendered} =
               DB.transaction(ctx.db, &Wakes.delivery_prompt_in_txn(&1, wake.wake_id))

      assert rendered == "[woke: fact assignment-landed/#{assignment.id}]\n\n" <> wake.prompt

      # A matched fact stamps the individual source while the recipient is
      # busy; batching begins only after its current turn ends.
      assert [] = Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id)

      refute_received {:fact_wait_delivered, _wake_id}

      assert {:ok, [[0]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

      assert {:ok, [["carla", "process:tightbeam"]]} =
               DB.query(
                 ctx.db,
                 "SELECT ownerUserId, origin FROM condition_facts WHERE id=?1",
                 [result.fact.fact_id]
               )

      assert :ok = finish_running_turn(ctx.db, running_turn)
      assert :ok = Wakes.fire_due(scheduler)
      assert_fact_carrier!(ctx.db, wake, rendered)
      refute_received {:fact_wait_delivered, _wake_id}
    end

    test "a busy fact wait, timed notice, and human post share one carrier with source refs",
         ctx do
      running = start_running_turn(ctx.db, "holder", "active holder turn")
      scheduler = terminal_notice_scheduler(ctx.db)

      condition =
        Wakes.schedule(ctx.db, %{
          session_key: "holder",
          origin: "agent:holder",
          creator_session_key: "holder",
          prompt: "continue after the fact",
          due_at: System.system_time(:millisecond) + 60_000,
          condition_kind: "queue-ready",
          condition_scope: "holder"
        })

      timed =
        Wakes.schedule(ctx.db, %{
          session_key: "holder",
          origin: "agent:owner",
          prompt: "timed blocker",
          due_at: 0,
          class: "blocker",
          sender_scheduled: true
        })

      assert :queued =
               Gateway.deliver_prompt("holder", "user:carla", "human follow-up",
                 db: ctx.db,
                 class: "information",
                 sender: "user:carla",
                 wake_scheduler: scheduler
               )

      {:ok, [[human_id]]} =
        DB.query(
          ctx.db,
          "SELECT wakeId FROM wakes WHERE sessionKey='holder' AND prompt='human follow-up'"
        )

      fact =
        ConditionFacts.file(ctx.db, scheduler, %{
          kind: "queue-ready",
          scope: "holder",
          origin: "process:tightbeam"
        })

      assert %{state: "pending", fired_by: "condition"} = Wakes.get(ctx.db, condition.wake_id)

      assert Enum.all?([condition.wake_id, timed.wake_id, human_id], fn source_id ->
               NoticeBatcher.source_refs(ctx.db, source_id) == []
             end)

      assert :ok = finish_running_turn(ctx.db, running)
      assert :ok = Wakes.fire_due(scheduler)

      refs =
        Enum.map([condition.wake_id, timed.wake_id, human_id], fn source_id ->
          assert [ref] = NoticeBatcher.source_refs(ctx.db, source_id)
          ref
        end)

      [batch_id] = refs |> Enum.map(& &1.batch_id) |> Enum.uniq()
      [carrier_id] = refs |> Enum.map(& &1.delivery_wake_id) |> Enum.uniq()

      assert Enum.all?(refs, &(&1.member_state == "included" and &1.batch_state == "delivered"))

      assert Enum.map(NoticeBatcher.members(ctx.db, batch_id), & &1.source_wake_id) == [
               timed.wake_id,
               condition.wake_id,
               human_id
             ]

      assert Enum.map(NoticeBatcher.members(ctx.db, batch_id), & &1.class) == [
               "blocker",
               "fyi",
               "information"
             ]

      assert source_delivery_turns(ctx.db, condition.wake_id) ==
               source_delivery_turns(ctx.db, timed.wake_id)

      assert source_delivery_turns(ctx.db, condition.wake_id) ==
               source_delivery_turns(ctx.db, human_id)

      assert [[_, "holder", "queued", ^carrier_id]] =
               source_delivery_turns(ctx.db, condition.wake_id)

      carrier = Wakes.get(ctx.db, carrier_id)
      assert carrier.prompt =~ "source=#{condition.wake_id}"
      assert carrier.prompt =~ "source=#{timed.wake_id}"
      assert carrier.prompt =~ "source=#{human_id}"
      assert carrier.prompt =~ "sender=agent:holder"
      assert carrier.prompt =~ "sender=agent:owner"
      assert carrier.prompt =~ "sender=user:carla"
      assert %{kind: "queue-ready", scope: "holder"} = fact
    end

    test "only review conclusions and explicit blocked attestations file their fact", ctx do
      producer = handle(ctx, "assign", assign_call({:user, "carla"}, "review target"))

      review_call =
        assign_call({:user, "carla"}, "review card")
        |> Map.put(:session_key, "other-session")
        |> put_in([:params, :reviews_assignment_id], producer.id)

      review = handle(ctx, "assign", review_call)

      reviewed_wake =
        Wakes.schedule(ctx.db, %{
          session_key: "holder",
          origin: "agent:holder",
          creator_session_key: "holder",
          prompt: "re-read the reviewed card",
          due_at: System.system_time(:millisecond) + 60_000,
          condition_kind: "assignment-reviewed",
          condition_scope: producer.id
        })

      review_card_wake =
        Wakes.schedule(ctx.db, %{
          session_key: "other-session",
          origin: "agent:other-session",
          creator_session_key: "other-session",
          prompt: "re-read the review card",
          due_at: System.system_time(:millisecond) + 60_000,
          condition_kind: "assignment-reviewed",
          condition_scope: review.id
        })

      reviewed_call =
        attest_call({:session, "other-session"}, review.id, "verdict")
        |> put_in([:params, :verdict_kind], "reviewed-clean")

      reviewed = handle(ctx, "attest", reviewed_call)
      assert reviewed.fact.kind == "assignment-reviewed"
      assert reviewed.fact.scope == producer.id
      assert reviewed.condition_wake_hint.kind == reviewed.fact.kind
      assert reviewed.condition_wake_hint.scope == reviewed.fact.scope

      assert %{
               state: "pending",
               fired_by: "condition",
               prompt: reviewed_prompt
             } = Wakes.get(ctx.db, reviewed_wake.wake_id)

      assert reviewed_prompt == reviewed_wake.prompt

      assert {:ok, rendered} =
               DB.transaction(ctx.db, &Wakes.delivery_prompt_in_txn(&1, reviewed_wake.wake_id))

      assert rendered ==
               "[woke: fact assignment-reviewed/#{producer.id}]\n\n" <> reviewed_wake.prompt

      assert Wakes.get(ctx.db, review_card_wake.wake_id).state == "pending"

      assert {:ok, [["carla"]]} =
               DB.query(
                 ctx.db,
                 "SELECT ownerUserId FROM condition_facts WHERE id=?1",
                 [reviewed.fact.fact_id]
               )

      ordinary = handle(ctx, "assign", assign_call({:user, "carla"}, "ordinary card"))

      unrelated_call =
        attest_call({:session, "holder"}, ordinary.id, "verdict")
        |> put_in([:params, :verdict_kind], "tests-passed")

      unrelated = handle(ctx, "attest", unrelated_call)
      refute Map.has_key?(unrelated, :fact)

      blocked_call =
        attest_call({:session, "holder"}, ordinary.id, "verdict")
        |> put_in([:params, :verdict_kind], "blocked")

      blocked = handle(ctx, "attest", blocked_call)
      assert blocked.fact.kind == "assignment-blocked"
      assert blocked.fact.scope == ordinary.id
      assert blocked.condition_wake_hint.kind == blocked.fact.kind
      assert blocked.condition_wake_hint.scope == blocked.fact.scope

      cannot_proceed =
        handle(ctx, "assign", assign_call({:session, "other-session"}, "cannot proceed"))

      cannot_proceed_call =
        attest_call({:session, "holder"}, cannot_proceed.id, "cannot-proceed")
        |> put_in([:params, :note], "waiting for an external decision")

      stopped = handle(ctx, "attest", cannot_proceed_call)
      assert stopped.fact.kind == "assignment-blocked"
      assert stopped.fact.scope == cannot_proceed.id
      assert stopped.condition_wake_hint.kind == stopped.fact.kind
      assert stopped.condition_wake_hint.scope == stopped.fact.scope
      _carriers = NoticeBatcher.recover(ctx.db)
      assert_fact_carrier!(ctx.db, reviewed_wake, rendered)
      assert Wakes.get(ctx.db, review_card_wake.wake_id).state == "pending"
    end
  end

  defp assert_fact_carrier!(db, source, rendered) do
    assert [%{delivery_wake_id: carrier_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, source.wake_id)

    assert carrier_id != source.wake_id
    assert %{state: "fired", prompt: prompt} = Wakes.get(db, source.wake_id)
    assert prompt == source.prompt

    assert {:ok, [[target, "queued", content]]} =
             DB.query(
               db,
               "SELECT t.sessionKey,t.status,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert target == source.session_key
    assert content =~ source.wake_id
    assert content =~ rendered

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM turns WHERE wakeId=?1", [source.wake_id])
  end

  test "dispatch omits a child check hint while a bound plain-after recheck teaches the card fact",
       ctx do
    dispatch =
      dispatch_call({:user, "carla"}, "waitable card", "Inspect the card.", "wait-hint")

    assignment = dispatch!(ctx, dispatch)
    refute Map.has_key?(assignment, :condition_wake_hint)

    replay = dispatch!(ctx, dispatch)
    assert replay.id == assignment.id
    refute Map.has_key?(replay, :condition_wake_hint)

    hint = Assignments.condition_wait_hint(ctx.db, assignment.id)
    assert hint.kind == "assignment-landed"
    assert hint.scope == assignment.id
    assert hint.fallback_after == "2h"

    assert hint.record_dependency.conditions == [
             %{fact: "assignment.state", op: "eq", value: "closed"}
           ]

    assert hint.record_dependency.bindings == %{"assignmentId" => assignment.id}
    assert hint.record_dependency.message =~ "not a complete --predicate"
    assert hint.record_dependency.message =~ "caller-selected resolverRef"
    assert hint.record_dependency.message =~ "No necessity or verifier assignment is required"

    recheck =
      call("wake", {:user, "carla"}, "holder", %{
        prompt: "recheck this card",
        after_ms: 60_000,
        assignment_id: assignment.id
      })

    result = ctx.handlers["wake"].(recheck)
    assert is_binary(result.wake_id)
    assert result.fact_hint.advisory
    assert result.fact_hint.kind == "assignment-landed"
    assert result.fact_hint.scope == assignment.id
    assert result.fact_hint.message =~ "Advisory:"
    assert result.fact_hint.record_dependency == hint.record_dependency
    assert result.fact_hint.message =~ "assignment.state"
    assert result.fact_hint.message =~ "completion-attestation producer"

    no_hint =
      ctx.handlers["wake"].(
        call("wake", {:session, "holder"}, "holder", %{
          prompt: "ordinary timed wake",
          after_ms: 60_000
        })
      )

    refute Map.has_key?(no_hint, :fact_hint)
  end

  test "dispatch into a running holder stays in the editable source queue and opener replacement cancels it",
       ctx do
    session(ctx.db, "dispatch-opener", "carla")

    %{name: "dispatch-opener"} =
      Roles.create!(ctx.db, "dispatch-opener", "carla", "dispatch-opener")

    {:appended, busy_message} =
      Projection.append(ctx.db, %{
        session_key: "holder",
        role: "user",
        content: "already queued work",
        sender: "session:holder"
      })

    {:ok, busy_turn} =
      Ledger.enqueue(ctx.db, %{
        session_key: "holder",
        message_id: busy_message.id,
        origin: "session:holder",
        prompt: "already queued work"
      })

    assert {:ok, %{seq: ^busy_turn}} = Ledger.claim_next(ctx.db, "holder", "batching-test")

    dispatch =
      dispatch_call({:session, "dispatch-opener"}, "queued assignment", "INITIAL prompt")

    assignment = dispatch!(ctx, dispatch)

    assert {:ok, [[source_wake_id, "pending", "fyi", "notice-batching-v1 r2"]]} =
             DB.query(
               ctx.db,
               """
               SELECT w.wakeId,w.state,w.class,w.deliveryRule
               FROM wakes w WHERE w.assignmentId=?1 AND w.prompt LIKE '[assignment:%'
               """,
               [assignment.id]
             )

    assert {:ok, [["running"]]} =
             DB.query(
               ctx.db,
               "SELECT status FROM turns WHERE seq=?1",
               [busy_turn]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT seq FROM turns WHERE sessionKey='holder' AND status='queued'"
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM queued_message_replacement_requests WHERE wakeId=?1 AND assignmentId=?2",
               [source_wake_id, assignment.id]
             )

    correction =
      call("wake", {:session, "dispatch-opener"}, "holder", %{
        prompt: "CORRECTION prompt",
        after_ms: 60_000,
        replace_queued: true,
        replacement_assignment_id: assignment.id
      })

    corrected = ctx.handlers["wake"].(correction)
    assert corrected.state == "pending"
    corrected_wake_id = corrected.wake_id

    assert %{state: "canceled"} = Wakes.get(ctx.db, source_wake_id)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM queued_message_replacement_requests WHERE wakeId=?1 AND assignmentId=?2",
               [corrected.wake_id, assignment.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='queued_message_suppressed' AND subject=?1",
               [source_wake_id]
             )

    assert {:ok,
            [
              [
                "tightbeam:assignments",
                "superseded",
                ^corrected_wake_id,
                "replacement",
                ^corrected_wake_id
              ]
            ]} =
             DB.query(
               ctx.db,
               "SELECT requesterId,reasonKind,causalSourceId,outcomeKind,replacementWakeId FROM wake_cancellations WHERE wakeId=?1",
               [source_wake_id]
             )
  end

  describe "terminal notification atomic admission" do
    for {kind, outcome} <- [{"completion", "completed"}] do
      @terminal_kind kind
      @terminal_outcome outcome
      test "#{kind} admits one exact durable parent notice and replays without writes", ctx do
        session(ctx.db, "notice-parent", "carla")
        session(ctx.db, "unrelated-parent", "carla")

        {:ok, _} =
          DB.query(
            ctx.db,
            "UPDATE sessions SET spawnedBy='unrelated-parent' WHERE sessionKey='holder'"
          )

        item = create_work_item(ctx, "terminal notice")

        # Neither the holder's spawning lineage nor the subject selects the recipient.
        assignment =
          handle(
            ctx,
            "assign",
            terminal_notice_assign_call(
              {:session, "notice-parent"},
              "notify other-session instead",
              item.id
            )
          )

        closed =
          handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, @terminal_kind))

        assert closed.assignment.outcome == @terminal_outcome

        event = %{
          source_kind: "attest",
          source_token: closed.attest.id,
          assignment_id: assignment.id,
          work_item_id: item.id,
          child_session_key: "holder",
          owner_user_id: "carla",
          opened_by_kind: "session",
          opened_by_id: "notice-parent",
          outcome: @terminal_outcome,
          terminal_at: closed.assignment.closedAt
        }

        assert event.source_token == closed.assignment.closingAttestId
        assert event.terminal_at == closed.attest.ts
        assert {:ok, expected} = Wakes.terminal_notification(event)
        assert [wake] = terminal_notices(ctx.db)
        assert wake.wake_id == expected.wake_id
        assert wake.prompt == expected.prompt
        assert wake.session_key == "notice-parent"
        assert wake.owner_user_id == "carla"
        assert wake.creator_session_key == "holder"
        assert wake.assignment_id == assignment.id
        assert wake.work_item_id == item.id
        assert wake.origin == "process:tightbeam"
        assert wake.state == "pending"
        assert wake.fired_at == nil
        assert wake.due_at == closed.attest.ts

        before = terminal_notice_snapshot(ctx.db)
        assert {:ok, {:ok, ^wake}} = admit_terminal_notice(ctx.db, assignment.id)
        assert terminal_notice_snapshot(ctx.db) == before
        assert [^wake] = terminal_notices(ctx.db)

        assert {:ok, []} =
                 DB.query(ctx.db, "SELECT seq FROM turns WHERE wakeId=?1", [wake.wake_id])
      end
    end

    test "completion admits its notice after coverage and files its fact after closing effects",
         ctx do
      holder = ctx.holder.session_key
      owner = ctx.holder.owner_user_id
      opener = "completion-opener"
      session(ctx.db, opener, owner)
      item = create_work_item(ctx, "completion coverage")
      set_delivery_owner(ctx, item.id, opener)

      assignment =
        ctx.handlers["assign"].(
          terminal_notice_assign_call({:session, opener}, "complete linked work", item.id)
        )

      id = assignment.id
      {_, remedy_id} = remedy = seed_assignment_remedy(ctx.db, assignment, "completion-remedy")

      prod =
        Wakes.schedule(ctx.db, %{
          session_key: holder,
          assignment_id: id,
          origin: "process:tightbeam",
          obligation_ref: "assignment-holder-prod-v1:" <> id,
          prompt: "pending holder prod",
          due_at: System.system_time(:millisecond) + 60_000
        })

      filed_marker = "[completion filed on #{id}]"
      closed_marker = "[assignment closed: #{id} — completed]"

      :ok =
        DB.execute(ctx.db, """
        CREATE TRIGGER fixture_check_completion_notice BEFORE INSERT ON wakes
        WHEN NEW.wakeId LIKE 'w_terminal_%' AND NEW.assignmentId='#{id}'
        BEGIN
          SELECT RAISE(ABORT, 'terminal notice must see the close and slate')
          WHERE NOT EXISTS (
            SELECT 1 FROM assignments a
            JOIN work_items wi ON wi.id=a.workItemId
            JOIN wakes slate ON slate.wakeId=wi.slateWakeId
            WHERE a.id=NEW.assignmentId AND a.state='closed' AND a.outcome='completed'
              AND a.closingAttestId IS NOT NULL AND slate.state='pending'
          );
          SELECT RAISE(ABORT, 'terminal notice must precede remedy and holder-prod cancellation')
          WHERE (
            SELECT count(*) FROM wakes
            WHERE wakeId IN ('#{remedy_id}', '#{prod.wake_id}') AND state='pending'
          ) != 2;
        END;

        CREATE TRIGGER fixture_check_completion_fact BEFORE INSERT ON condition_facts
        WHEN NEW.kind='assignment-landed' AND NEW.scope='#{id}'
        BEGIN
          SELECT RAISE(ABORT, 'completion fact must see the notice, disposition and transcript')
          WHERE NOT EXISTS (
            SELECT 1 FROM wakes terminal, wakes remedy, wakes prod, messages marker
            WHERE terminal.assignmentId=NEW.scope AND terminal.wakeId LIKE 'w_terminal_%'
              AND remedy.wakeId='#{remedy_id}' AND remedy.state='canceled'
              AND prod.wakeId='#{prod.wake_id}' AND prod.state='canceled'
              AND marker.sessionKey='#{holder}' AND marker.content='#{closed_marker}'
          );
        END;
        """)

      complete = attest_call({:session, holder}, id, "completion")

      assert %{
               assignment: %{state: "closed", outcome: "completed", closingAttestId: closing_link},
               attest: %{id: token, ts: closed_at},
               fact: %{kind: "assignment-landed", scope: ^id, origin: "process:tightbeam"} = fact
             } = ctx.handlers["attest"].(complete)

      assert closing_link == token
      assert [notice] = terminal_notices(ctx.db)
      assert notice.session_key == opener
      assert notice.assignment_id == id
      assert notice.due_at == closed_at
      assert notice.prompt =~ ~s(source_kind="attest")
      assert notice.prompt =~ ~s(source_token="#{token}")

      assert_assignment_remedy_disposed(ctx.db, remedy, id, "tightbeam:assignments")
      assert %{state: "canceled"} = Wakes.get(ctx.db, prod.wake_id)

      assert {:ok, [[slate_id]]} =
               DB.query(ctx.db, "SELECT slateWakeId FROM work_items WHERE id=?1", [item.id])

      assert %{session_key: ^opener, state: "pending", prompt: slate_prompt} =
               Wakes.get(ctx.db, slate_id)

      assert slate_prompt =~ "Assignment #{id} was completed by session:#{holder}."
      fact_id = fact.fact_id

      assert {:ok, [[^fact_id, "process:tightbeam", ^owner]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT id, origin, ownerUserId FROM condition_facts
                 WHERE kind='assignment-landed' AND scope=?1
                 """,
                 [id]
               )

      assert ["[assignment opened: #{id}]", filed_marker, closed_marker] ==
               Enum.filter(marker_contents(ctx.db, holder), &String.contains?(&1, id))
    end

    test "completion retains report and file evidence without a completion policy", ctx do
      holder = ctx.holder.session_key
      principal = {:session, holder}
      item = create_work_item(ctx, "record a report")
      files = ["notes/source.txt"]

      assignment =
        assign_call(principal, "deliver evidence", nil, item.id)
        |> put_in([:params, :effect_kind], "evidence")
        |> put_in([:params, :files], files)
        |> then(&dispatch!(ctx, &1))

      record = fn kind, path, bytes ->
        ctx.handlers["artifact-record"].(
          call("artifact-record", principal, holder, %{
            kind: kind,
            title: path,
            origin_path: path,
            work_item_id: item.id,
            produced_by_assignment_id: assignment.id,
            content_base64: Base.encode64(bytes)
          })
        )
      end

      assert %{artifact_id: report_id, content_sha256: digest} =
               record.("report", "notes/result.txt", "Recorded findings")

      assert is_binary(digest)

      assert %{artifact_id: file_id, content_sha256: file_digest} =
               record.("data", "notes/source.txt", "Source evidence")

      verification =
        attest_call(principal, assignment.id, "verdict")
        |> put_in([:params, :verdict_kind], "verified")
        |> put_in([:params, :artifact_id], file_id)
        |> put_in([:params, :content_sha256], file_digest)

      assert %{attest: %{id: verification_id, artifactId: ^file_id, contentSha256: ^file_digest}} =
               dispatch!(ctx, verification)

      assert %{assignment: %{state: "closed", outcome: "completed"}, attest: %{id: attest_id}} =
               dispatch!(ctx, attest_call(principal, assignment.id, "completion"))

      assert Assignments.declared_files(ctx.db, assignment.id) == files

      assert {:ok,
              [
                [^file_id, "data", "notes/source.txt", ^file_digest],
                [^report_id, "report", "notes/result.txt", ^digest]
              ]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT artifactId, kind, originPath, contentSha256 FROM artifacts
                 WHERE producedByAssignmentId=?1 AND workItemId=?2
                 ORDER BY kind
                 """,
                 [assignment.id, item.id]
               )

      assert %{attests: attests} =
               ctx.handlers["attests"].(
                 call("attests", principal, nil, %{assignment_id: assignment.id})
               )

      assert %{verdictKind: "verified", artifactId: ^file_id, contentSha256: ^file_digest} =
               Enum.find(attests, &(&1.id == verification_id))

      assert {:ok, [[^attest_id, nil]]} =
               DB.query(
                 ctx.db,
                 "SELECT closingAttestId, commitRefs FROM assignments a JOIN attests t ON t.id=a.closingAttestId WHERE a.id=?1",
                 [assignment.id]
               )
    end

    test "terminal completion reaches its opener while sibling cannot-proceed stays open", ctx do
      {delegated, sibling, _delegation} = terminal_delegated_fixture(ctx)

      assert %{assignment: %{outcome: "completed"}} =
               handle(
                 ctx,
                 "attest",
                 attest_call({:session, "holder"}, delegated.id, "completion")
               )

      blocked =
        attest_call({:session, "holder"}, sibling.id, "cannot-proceed")
        |> put_in([:params, :note], "needs input")
        |> then(&handle(ctx, "attest", &1))

      assert blocked.assignment.state == "open"
      assert blocked.assignment.outcome == nil
      assert blocked.cannotProceed.state == "standing"

      notices = Map.new(terminal_notices(ctx.db), &{&1.assignment_id, &1})
      assert notices[delegated.id].session_key == "notice-parent"
      refute Map.has_key?(notices, sibling.id)
    end

    test "changing a work item's accountable session readdresses its pending terminal notice",
         ctx do
      old_owner = session(ctx.db, "terminal-owner-old", "carla")
      new_owner = session(ctx.db, "terminal-owner-new", "carla")
      item = create_work_item(ctx, "terminal notice follows accountability")
      set_delivery_owner(ctx, item.id, old_owner.session_key)

      assignment =
        handle(
          ctx,
          "assign",
          terminal_notice_assign_call({:user, "carla"}, "terminal notice route", item.id)
        )

      assert %{assignment: %{state: "closed", outcome: "completed"}} =
               handle(
                 ctx,
                 "attest",
                 attest_call({:session, "holder"}, assignment.id, "completion")
               )

      assert [notice] = terminal_notices(ctx.db)
      assert notice.session_key == old_owner.session_key

      assert %{deliveryOwnerSessionKey: new_owner_key} =
               set_delivery_owner(ctx, item.id, new_owner.session_key)

      assert new_owner_key == new_owner.session_key

      readdressed = Wakes.get(ctx.db, notice.wake_id)
      assert readdressed.state == "pending"
      assert readdressed.session_key == new_owner.session_key
      assert readdressed.prompt == notice.prompt
      assert readdressed.obligation_ref == notice.obligation_ref
    end

    test "assignment completion remains valid without inactivity wakes while sibling work stays live",
         ctx do
      item = create_work_item(ctx, "finish quiet assignment")

      assignment =
        handle(
          ctx,
          "assign",
          terminal_notice_assign_call(
            {:user, "carla"},
            "close without an inactivity wake",
            item.id
          )
        )

      sibling =
        handle(
          ctx,
          "assign",
          terminal_notice_assign_call(
            {:user, "carla"},
            "keep another assignment open",
            item.id
          )
        )

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb') AND state='pending'",
                 [assignment.id]
               )

      assert %{assignment: %{state: "closed", outcome: "completed"}} =
               handle(
                 ctx,
                 "attest",
                 attest_call({:session, "holder"}, assignment.id, "completion")
               )

      assert {:ok, [["open"]]} =
               DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [sibling.id])

      assert {:ok, {:ok, %{kind: "supervision_entitlement", id: sibling_id}}} =
               DB.transaction(ctx.db, fn txn ->
                 Supervision.liveness_trigger_in_txn(txn, {:work_item, item.id})
               end)

      assert sibling_id == sibling.id
    end

    test "human opener without a work item admits to its durable owner's main", ctx do
      personal = Org.personal_session_key("carla")
      session(ctx.db, personal, "carla")
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:user, "carla"}))

      closed =
        handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))

      assert closed.assignment.state == "closed"
      assert [wake] = terminal_notices(ctx.db)
      assert wake.session_key == personal
      assert wake.work_item_id == nil
      assert wake.prompt =~ "opened_by_kind=\"user\"\nopened_by_id=\"carla\""
      assert wake.prompt =~ "work_item_id=null"
    end

    test "unavailable durable parent admits to the same owner's active main", ctx do
      session(ctx.db, "notice-parent", "carla")
      personal = Org.personal_session_key("carla")
      session(ctx.db, personal, "carla")
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:session, "notice-parent"}))

      {:ok, _} =
        DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey='notice-parent'")

      closed =
        handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))

      assert closed.assignment.state == "closed"
      assert [wake] = terminal_notices(ctx.db)
      assert wake.session_key == personal
      assert wake.prompt =~ "opened_by_id=\"notice-parent\""
    end

    test "conflicting persisted payload or immutable relation refuses without mutation", ctx do
      session(ctx.db, "notice-parent", "carla")
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:session, "notice-parent"}))
      handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))
      assert [wake] = terminal_notices(ctx.db)

      for {sql, params} <- [
            {"UPDATE wakes SET prompt=?2 WHERE wakeId=?1", [wake.wake_id, "conflicting event"]},
            {"UPDATE wakes SET prompt=?2,ownerUserId='other' WHERE wakeId=?1",
             [wake.wake_id, wake.prompt]}
          ] do
        {:ok, _} = DB.query(ctx.db, sql, params)
        before = terminal_notice_snapshot(ctx.db)

        assert {:ok, {:error, %{code: "terminal_notification_conflict"}}} =
                 admit_terminal_notice(ctx.db, assignment.id)

        assert terminal_notice_snapshot(ctx.db) == before
      end
    end

    test "replay preserves an already fired wake rather than rearming it", ctx do
      session(ctx.db, "notice-parent", "carla")
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:session, "notice-parent"}))
      handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))
      assert [wake] = terminal_notices(ctx.db)

      {:ok, _} =
        DB.query(ctx.db, "UPDATE wakes SET state='fired',firedAt=123 WHERE wakeId=?1", [
          wake.wake_id
        ])

      before = terminal_notice_snapshot(ctx.db)

      assert {:ok, {:ok, %{state: "fired", fired_at: 123}}} =
               admit_terminal_notice(ctx.db, assignment.id)

      assert terminal_notice_snapshot(ctx.db) == before
    end

    test "progress and failed-turn evidence do not fabricate a terminal event", ctx do
      session(ctx.db, "notice-parent", "carla")
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:session, "notice-parent"}))

      progress =
        handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "progress"))

      assert progress.assignment.state == "open"
      assert [] = terminal_notices(ctx.db)

      # Synthetic durable failure evidence: no harness or provider is invoked.
      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO turns (sessionKey,messageId,origin,prompt,assignmentId,status,error,createdAt,endedAt)
          VALUES ('holder','failed-evidence','process:tightbeam','failed child turn',?1,'failed','fixture',1,2)
          """,
          [assignment.id]
        )

      before = terminal_notice_snapshot(ctx.db)

      assert {:ok, {:error, %{code: "invalid_terminal_notification_relation"}}} =
               admit_terminal_notice(ctx.db, assignment.id)

      assert terminal_notice_snapshot(ctx.db) == before
      assert [] = terminal_notices(ctx.db)

      assert handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id)).state ==
               "open"
    end

    test "foreign opener or work owner rolls back the close and closing attest", ctx do
      session(ctx.db, "notice-parent", "carla")
      item = create_work_item(ctx, "relation refusal")

      assignment =
        handle(
          ctx,
          "assign",
          terminal_notice_assign_call({:session, "notice-parent"}, "child", item.id)
        )

      for {opener, work_owner} <- [
            {"other-session", "carla"},
            {"missing-parent", "carla"},
            {"notice-parent", "other"}
          ] do
        {:ok, _} =
          DB.query(ctx.db, "UPDATE assignments SET openedBySession=?2 WHERE id=?1", [
            assignment.id,
            opener
          ])

        {:ok, _} =
          DB.query(ctx.db, "UPDATE work_items SET ownerUserId=?2 WHERE id=?1", [
            item.id,
            work_owner
          ])

        before = terminal_notice_snapshot(ctx.db)

        assert %{code: "invalid_terminal_notification_relation"} =
                 handle(
                   ctx,
                   "attest",
                   attest_call({:session, "holder"}, assignment.id, "completion")
                 )

        assert terminal_notice_snapshot(ctx.db) == before
        assert [] = terminal_notices(ctx.db)
      end
    end

    test "missing accountable recipient records an undelivered terminal intent", ctx do
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:user, "carla"}))

      assert %{assignment: %{state: "closed", outcome: "completed"}} =
               handle(
                 ctx,
                 "attest",
                 attest_call({:session, "holder"}, assignment.id, "completion")
               )

      assert [wake] = terminal_notices(ctx.db)
      assert_stored_terminal_notice(ctx.db, assignment.id, wake)
    end

    test "closing-attest mismatch rolls back the terminal transaction", ctx do
      session(ctx.db, "notice-parent", "carla")
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:session, "notice-parent"}))

      :ok =
        DB.execute(ctx.db, """
        CREATE TRIGGER fixture_corrupt_terminal_time AFTER UPDATE OF closingAttestId ON assignments
        WHEN NEW.closingAttestId IS NOT NULL
        BEGIN UPDATE attests SET ts=ts+1 WHERE id=NEW.closingAttestId; END
        """)

      before = terminal_notice_snapshot(ctx.db)

      assert %{code: "invalid_terminal_notification_relation"} =
               handle(
                 ctx,
                 "attest",
                 attest_call({:session, "holder"}, assignment.id, "completion")
               )

      assert terminal_notice_snapshot(ctx.db) == before
    end

    test "wake insert storage refusal rolls back completion", ctx do
      session(ctx.db, "notice-parent", "carla")
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:session, "notice-parent"}))

      :ok =
        DB.execute(ctx.db, """
        CREATE TRIGGER fixture_refuse_terminal_notice BEFORE INSERT ON wakes
        WHEN NEW.wakeId LIKE 'w_terminal_%'
        BEGIN SELECT RAISE(ABORT, 'fixture terminal notice admission refused'); END
        """)

      before = terminal_notice_snapshot(ctx.db)

      for kind <- ["completion"] do
        assert_raise DB.Error, ~r/fixture terminal notice admission refused/, fn ->
          handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, kind))
        end

        assert terminal_notice_snapshot(ctx.db) == before
      end
    end
  end

  describe "terminal notice delivery composition" do
    setup do
      start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
      start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
      :ok
    end

    for kind <- ["completion"] do
      @delivery_kind kind
      test "#{kind} waits for a busy parent and delivers as ordinary batch work", ctx do
        {assignment, wake, _personal} = terminal_delivery_fixture(ctx, @delivery_kind)
        assert wake.obligation_ref == "terminal-child-owner-notification:" <> assignment.id
        busy_turn = start_running_turn(ctx.db, "notice-parent", "hold the recipient lane")

        scheduler = terminal_notice_scheduler(ctx.db)
        assert :ok = Wakes.fire_due(scheduler)
        delivered_wake = Wakes.get(ctx.db, wake.wake_id)
        # The due notice stays pending only because its addressed recipient is busy.
        assert delivered_wake.state == "pending"
        assert delivered_wake.session_key == "notice-parent"
        assert delivered_wake.prompt == wake.prompt
        assert NoticeBatcher.source_refs(ctx.db, wake.wake_id) == []
        assert source_delivery_turns(ctx.db, wake.wake_id) == []
        assert :busy = Ledger.claim_next(ctx.db, "notice-parent", "second-claim")

        finish_running_turn(ctx.db, busy_turn)
        drain_queued_turns(ctx.db, "notice-parent", "terminal-fixture")
        assert :ok = Wakes.fire_due(scheduler)
        assert Wakes.get(ctx.db, wake.wake_id).state == "fired"

        assert [[seq, "notice-parent", "queued", carrier_id]] =
                 source_delivery_turns(ctx.db, wake.wake_id)

        refute carrier_id == wake.wake_id

        assert {:ok, %{seq: ^seq, wake_id: wake_id}} =
                 Ledger.claim_next(ctx.db, "notice-parent", "terminal-fixture")

        assert wake_id == carrier_id
        assert Wakes.get(ctx.db, wake_id).state == "fired"
      end
    end

    for effect_kind <- ["coordination", "code"] do
      @producer_effect effect_kind
      test "a clean review preserves an automatically reopened #{@producer_effect} assignment after notice delivery",
           ctx do
        session(ctx.db, "notice-parent", "carla")
        hub = Tightbeam.Firehose.Hub
        start_supervised!({hub, name: hub})
        :ok = hub.register(hub, self(), %{mode: :filtered})

        assert {:ok, _} =
                 DB.query(
                   ctx.db,
                   "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) " <>
                     "VALUES ('wi_review','Review card','carla','carla',1)"
                 )

        :ok =
          hub.subscribe(hub, self(), "review-item", %{
            "workItemId" => "wi_review",
            "classes" => ["assignment."]
          })

        :ok =
          hub.subscribe(hub, self(), "other-item", %{
            "workItemId" => "wi_other",
            "classes" => ["assignment.reopened"]
          })

        producer =
          assign_call({:session, "notice-parent"}, "reviewed producer")
          |> put_in([:params, :effect_kind], @producer_effect)
          |> put_in([:params, :work_item_id], "wi_review")
          |> then(&handle(ctx, "assign", &1))

        review =
          assign_call({:session, "notice-parent"}, "producer review")
          |> put_in([:params, :reviews_assignment_id], producer.id)
          |> Map.put(:session_key, "other-session")
          |> then(&handle(ctx, "assign", &1))

        verdict = fn principal, assignment, kind ->
          attest_call(principal, assignment.id, "verdict")
          |> put_in([:params, :verdict_kind], kind)
          |> then(&handle(ctx, "attest", &1))
        end

        complete = fn ->
          handle(ctx, "attest", attest_call({:session, "holder"}, producer.id, "completion"))
        end

        review_verdict = fn kind -> verdict.({:session, "other-session"}, review, kind) end

        if @producer_effect == "code" do
          assert %{attest: %{verdictKind: "verified"}} =
                   verdict.({:session, "holder"}, producer, "verified")

          assert %{attest: %{verdictKind: "reviewed-clean"}} = review_verdict.("reviewed-clean")
        end

        notices = fn ->
          Enum.filter(
            terminal_notices(ctx.db),
            &(&1.obligation_ref == "terminal-child-owner-notification:" <> producer.id)
          )
        end

        assert %{assignment: %{state: "closed"}, attest: %{id: first_id}} = complete.()
        assert [first_notice] = notices.()
        assert first_notice.prompt =~ ~s(source_token="#{first_id}")
        force_wake_due(ctx.db, first_notice.wake_id)
        scheduler = terminal_notice_scheduler(ctx.db)
        assert :ok = Wakes.fire_due(scheduler)
        assert %{state: "fired"} = Wakes.get(ctx.db, first_notice.wake_id)

        assert [[_seq, "notice-parent", "queued", _carrier_id]] =
                 source_delivery_turns(ctx.db, first_notice.wake_id)

        canonical = fn ->
          ctx.db
          |> Tightbeam.StateResources.query_assignment(producer.id, %{principal: {:user, "carla"}})
          |> Tightbeam.StateResources.assignment()
        end

        closed = canonical.()
        assert closed["state"] == "closed"

        assert %{attest: %{verdictKind: "changes-requested"}} =
                 review_verdict.("changes-requested")

        producer_id = producer.id

        assert_receive {:firehose_notice,
                        %{
                          "class" => "assignment.reopened",
                          "resource" => "assignments",
                          "subscriptionId" => "review-item",
                          "op" => "upsert",
                          "refs" => %{
                            "assignmentId" => ^producer_id,
                            "workItemId" => "wi_review",
                            "sessionKey" => "holder"
                          },
                          "payload" => reopened
                        }}

        assert reopened == canonical.()
        assert reopened["state"] == "open"
        assert reopened["rowVersion"] >= closed["rowVersion"]
        refute_receive {:firehose_notice, %{"class" => "assignment.reopened"}}

        readback = fn ->
          handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, producer.id))
        end

        assert %{state: "open", reopenings: [%{priorClosingAttestId: ^first_id}]} = readback.()

        assert %{attest: %{id: clean_id, verdictKind: "reviewed-clean"}} =
                 review_verdict.("reviewed-clean")

        assert %{state: "open", outcome: nil, closingAttestId: nil} = readback.()

        assert {:ok, [["reviewed-clean"]]} =
                 DB.query(ctx.db, "SELECT verdictKind FROM attests WHERE id=?1", [clean_id])

        first_wake_id = first_notice.wake_id
        assert [%{wake_id: ^first_wake_id, state: "fired"}] = notices.()

        assert %{assignment: %{state: "closed", outcome: "completed"}, attest: %{id: second_id}} =
                 complete.()

        assert second_id != first_id
        assert %{closingAttestId: ^second_id} = readback.()

        assert {[%{state: "fired"}], [second_notice]} =
                 Enum.split_with(notices.(), &(&1.wake_id == first_wake_id))

        assert second_notice.prompt =~ ~s(source_token="#{second_id}")
      end
    end

    test "retiring a notice recipient readdresses its pending terminal notice", ctx do
      {_assignment, wake, personal} = terminal_delivery_fixture(ctx, "completion")

      assert %{state: "retired"} = Org.retire(ctx.db, "notice-parent", "user:carla", 1_000)

      assert %{state: "pending", session_key: ^personal, prompt: prompt} =
               Wakes.get(ctx.db, wake.wake_id)

      assert prompt == wake.prompt

      scheduler = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      assert personal != "notice-parent"
      assert %{state: "fired", session_key: ^personal} = Wakes.get(ctx.db, wake.wake_id)

      assert [[_seq, ^personal, "queued", _carrier_id]] =
               source_delivery_turns(ctx.db, wake.wake_id)
    end

    for old_state <- [:queued, :running] do
      @old_recipient_state old_state
      test "accountability changes route a stored notice away from a #{@old_recipient_state} former recipient",
           ctx do
        {assignment, wake, personal} = terminal_delivery_fixture(ctx, "completion")

        busy_turn =
          if @old_recipient_state == :running do
            start_running_turn(ctx.db, "notice-parent", "hold the former recipient")
          else
            {:appended, message} =
              Projection.append(ctx.db, %{
                session_key: "notice-parent",
                role: "user",
                content: "hold the former recipient queue",
                sender: "test:notice-batching"
              })

            assert {:ok, _} =
                     Ledger.enqueue(ctx.db, %{
                       session_key: "notice-parent",
                       message_id: message.id,
                       origin: "test:notice-batching",
                       prompt: "hold the former recipient queue"
                     })

            assert Ledger.pending_count(ctx.db, "notice-parent") == 1
            nil
          end

        set_delivery_owner(ctx, assignment.workItemId, personal)

        assert %{state: "pending", session_key: ^personal, prompt: prompt} =
                 Wakes.get(ctx.db, wake.wake_id)

        assert prompt == wake.prompt

        scheduler = terminal_notice_scheduler(ctx.db)
        assert :ok = Wakes.fire_due(scheduler)
        assert %{state: "fired", session_key: ^personal} = Wakes.get(ctx.db, wake.wake_id)

        assert [[seq, ^personal, "queued", carrier_id]] =
                 source_delivery_turns(ctx.db, wake.wake_id)

        refute carrier_id == wake.wake_id
        assert :ok = Wakes.fire_due(scheduler)

        assert [[^seq, ^personal, "queued", ^carrier_id]] =
                 source_delivery_turns(ctx.db, wake.wake_id)

        if @old_recipient_state == :running do
          finish_running_turn(ctx.db, busy_turn)
        end

        assert Ledger.pending_count(ctx.db, "notice-decoy") == 0
      end
    end

    test "an unavailable recipient does not stop delivery to an unrelated recipient",
         ctx do
      {_assignment, notice, personal} = terminal_delivery_fixture(ctx, "completion")

      assert {:ok, _} =
               DB.query(
                 ctx.db,
                 "UPDATE sessions SET state='retired' WHERE sessionKey IN (?1,?2)",
                 ["notice-parent", personal]
               )

      unrelated =
        Wakes.schedule(ctx.db, %{
          session_key: "notice-decoy",
          origin: "process:tightbeam",
          prompt: "unrelated recipient",
          due_at: 0
        })

      scheduler = terminal_notice_scheduler(ctx.db)
      log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Wakes.fire_due(scheduler) end)
      refute log =~ "notice session drain refused recipient=" <> personal
      assert Wakes.get(ctx.db, notice.wake_id).state == "canceled"
      assert source_delivery_turns(ctx.db, notice.wake_id) == []

      assert {:ok, [["target_unresolvable", "no_replacement"]]} =
               DB.query(
                 ctx.db,
                 "SELECT reasonKind,outcomeKind FROM wake_cancellations WHERE wakeId=?1",
                 [notice.wake_id]
               )

      assert [[seq, "notice-decoy", "queued", carrier_id]] =
               source_delivery_turns(ctx.db, unrelated.wake_id)

      assert Wakes.get(ctx.db, unrelated.wake_id).state == "fired"

      assert [[^seq, "notice-decoy", "queued", ^carrier_id]] =
               source_delivery_turns(ctx.db, unrelated.wake_id)

      assert Wakes.get(ctx.db, notice.wake_id).state == "canceled"
    end

    test "a stored terminal notice still delivers after its assignment is reopened",
         ctx do
      {assignment, wake, _personal} = terminal_delivery_fixture(ctx, "completion")

      assert %{state: "open"} =
               handle(
                 ctx,
                 "reopen-assignment",
                 reopen_call(
                   {:session, "notice-parent"},
                   assignment.id,
                   "resume after completion"
                 )
               )

      scheduler = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)

      assert %{state: "fired", session_key: "notice-parent", prompt: prompt} =
               Wakes.get(ctx.db, wake.wake_id)

      assert prompt == wake.prompt

      assert [[_seq, "notice-parent", "queued", carrier_id]] =
               source_delivery_turns(ctx.db, wake.wake_id)

      assert [%{delivery_wake_id: ^carrier_id, member_state: "included"}] =
               NoticeBatcher.source_refs(ctx.db, wake.wake_id)

      assert {:ok, [["open"]]} =
               DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [assignment.id])
    end

    test "a terminal notice with no resolvable target is disposed rather than left pending",
         ctx do
      {_assignment, wake, personal} = terminal_delivery_fixture(ctx, "completion")

      {:ok, _} =
        DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [personal])

      assert %{state: "retired"} = Org.retire(ctx.db, "notice-parent", "user:carla", 1_000)

      scheduler = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      assert Wakes.get(ctx.db, wake.wake_id).state == "canceled"

      before = terminal_notice_snapshot(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      stop_supervised!(scheduler)
      restarted = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(restarted)
      assert terminal_notice_snapshot(ctx.db) == before
      assert Wakes.get(ctx.db, wake.wake_id).state == "canceled"
      assert personal != "notice-parent"
    end

    test "scheduler restart and stale delivery replay preserve one notice turn", ctx do
      {assignment, wake, _personal} = terminal_delivery_fixture(ctx, "completion")
      scheduler = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)

      assert [[seq, _session_key, _status, carrier_id]] =
               source_delivery_turns(ctx.db, wake.wake_id)

      stop_supervised!(scheduler)
      restarted = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(restarted)

      assert :duplicate = deliver_terminal_notice(ctx.db, Wakes.get(ctx.db, carrier_id))

      assert {:ok, {:ok, replay}} = admit_terminal_notice(ctx.db, assignment.id)
      assert replay.wake_id == wake.wake_id
      assert replay.state == "fired"

      assert [[^seq, _session_key, _status, ^carrier_id]] =
               source_delivery_turns(ctx.db, wake.wake_id)
    end

    test "an ordinary sender-scheduled notice follows its target retirement", ctx do
      session(ctx.db, "notice-parent", "carla")
      personal = Org.personal_session_key("carla")
      session(ctx.db, personal, "carla")

      ordinary =
        Wakes.schedule(ctx.db, %{
          session_key: "notice-parent",
          origin: "process:tightbeam",
          prompt: "ordinary",
          due_at: 0,
          sender_scheduled: true
        })

      assert %{state: "retired"} = Org.retire(ctx.db, "notice-parent", "user:carla", 1_000)

      scheduler = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      assert %{state: "fired", session_key: ^personal} = Wakes.get(ctx.db, ordinary.wake_id)

      assert [[_seq, ^personal, "queued", _carrier_id]] =
               source_delivery_turns(ctx.db, ordinary.wake_id)
    end
  end

  describe "terminal revocation notice admission" do
    setup do
      start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
      start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
      :ok
    end

    test "explicit revoke and retirement close successive generations of the same assignment",
         ctx do
      {assignment, _, _} = revocation_notice_fixture(ctx)
      %{id: id, openedBySession: opener_key} = assignment
      %{owner_user_id: owner} = ctx.holder
      opener = {:session, opener_key}
      revoke = revoke_call(opener, id)
      first_remedy = seed_assignment_remedy(ctx.db, assignment, "first-remedy")

      assert %{state: "closed", outcome: "revoked", closingAttestId: nil, closedAt: first_at} =
               ctx.handlers["revoke-assignment"].(revoke)

      assert [first_notice] = terminal_notices(ctx.db)
      first_token = assert_revocation_notice(ctx, assignment, first_notice)
      assert first_notice.session_key == opener_key
      assert first_notice.prompt =~ ~s(source_kind="assignment_revocation")
      assert first_notice.prompt =~ ~s(source_token="#{first_token}")
      assert_assignment_remedy_disposed(ctx.db, first_remedy, id, "tightbeam:assignments")

      assert %{state: "open"} =
               ctx.handlers["reopen-assignment"].(reopen_call(opener, id, "try the work again"))

      assert [%{id: reopening_id}] = Assignments.list_reopenings(ctx.db, id)

      second_remedy = seed_assignment_remedy(ctx.db, assignment, "second-remedy")

      assert %{retired_session_keys: ["holder"]} =
               ctx.handlers["retire"].(
                 call("retire", {:user, ctx.holder.owner_user_id}, "holder", %{})
               )

      assert %{state: "closed", outcome: "revoked", closingAttestId: nil, closedAt: second_at} =
               ctx.handlers["assignment-get"].(assignment_get_call(opener, id))

      assert [second_notice] = terminal_notices(ctx.db) -- [first_notice]
      second_token = assert_revocation_notice(ctx, assignment, second_notice)
      assert second_notice.session_key == opener_key
      assert second_notice.prompt =~ ~s(source_kind="assignment_revocation")
      assert second_notice.prompt =~ ~s(source_token="#{second_token}")
      assert_assignment_remedy_disposed(ctx.db, second_remedy, id, "tightbeam:retirement")

      assert {:ok,
              [
                [
                  ^first_token,
                  nil,
                  ^first_at,
                  nil,
                  ^opener_key,
                  nil,
                  "test authorized disposition"
                ],
                [
                  ^second_token,
                  ^reopening_id,
                  ^second_at,
                  ^owner,
                  nil,
                  nil,
                  "holder session retired"
                ]
              ]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT r.id, g.reopeningId, r.revokedAt, r.revokedByUser, r.revokedBySession,
                        r.revokedByProcess, r.reason
                 FROM assignment_revocations r
                 JOIN assignment_revocation_generations g
                   ON g.revocationId=r.id AND g.assignmentId=r.assignmentId
                 WHERE r.assignmentId=?1
                 ORDER BY g.reopeningId
                 """,
                 [id]
               )

      assert {:ok, [["holder", "interrupted-by-retire", ^second_at]]} =
               DB.query(
                 ctx.db,
                 "SELECT sessionKey,reason,ts FROM assignment_interruptions WHERE assignmentId=?1",
                 [id]
               )

      assert [
               "[assignment opened: #{id}]",
               "[assignment revoked: #{id}]",
               "[assignment reopened: #{id} by session:#{opener_key} — try the work again]",
               "[assignment interrupted by retire: #{id}]"
             ] ==
               Enum.filter(marker_contents(ctx.db, "holder"), &String.contains?(&1, id))
    end

    test "retiring a holder leaves its standing cannot-proceed with the opener", ctx do
      {assignment, _, _} = revocation_notice_fixture(ctx)

      assert %{cannotProceed: condition, decisionWake: decision_wake} =
               attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
               |> put_in([:params, :note], "waiting for the opener")
               |> then(&ctx.handlers["attest"].(&1))

      assert %{retired_session_keys: ["holder"]} =
               ctx.handlers["retire"].(
                 call("retire", {:user, ctx.holder.owner_user_id}, "holder", %{})
               )

      # The ordinary decision withdrawal at retirement must leave the
      # standing blocker and its disposer request open even before repair.
      assert {:ok, [["open", "standing", "open"]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT a.state, cp.state, dr.status FROM assignments a
                 JOIN assignment_cannot_proceed cp ON cp.assignmentId=a.id
                 JOIN decision_requests dr ON dr.id=cp.decisionRequestId
                 WHERE a.id=?1 AND cp.id=?2
                 """,
                 [assignment.id, condition.id]
               )

      assert :ok = Supervision.close_retired_holder_assignments(ctx.db)

      assert {:ok, [["retired", "open", nil, "standing", "session:notice-parent", "open"]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT s.state, a.state, a.outcome, cp.state, cp.disposerRef, dr.status
                 FROM assignments a
                 JOIN sessions s ON s.sessionKey=a.holderKey
                 JOIN assignment_cannot_proceed cp ON cp.assignmentId=a.id
                 JOIN decision_requests dr ON dr.id=cp.decisionRequestId
                 WHERE a.id=?1 AND a.holderKey='holder' AND cp.id=?2
                 """,
                 [assignment.id, condition.id]
               )

      assert %{state: "pending", session_key: "notice-parent"} =
               Wakes.get(ctx.db, decision_wake.wake_id)

      assert [] == terminal_notices(ctx.db)

      assert {:ok, []} =
               DB.query(ctx.db, "SELECT id FROM assignment_revocations WHERE assignmentId=?1", [
                 assignment.id
               ])
    end

    for principal <- [{:session, "notice-parent"}, {:user, "carla"}, {:user, "admin"}] do
      @notice_revoker principal
      test "ordinary revocation by #{inspect(principal)} binds exact immutable evidence", ctx do
        {assignment, _item, personal} = revocation_notice_fixture(ctx)
        principal = @notice_revoker

        # A human-opened card targets its terminal notice at the opener's
        # personal session, so give the human revoker a human opener.
        if principal == {:user, "carla"} do
          {:ok, _} =
            DB.query(
              ctx.db,
              "UPDATE assignments SET openedByUser='carla',openedBySession=NULL WHERE id=?1",
              [assignment.id]
            )
        end

        assert %{state: "closed", outcome: "revoked", closingAttestId: nil} =
                 handle(ctx, "revoke-assignment", revoke_call(principal, assignment.id))

        assert [wake] = terminal_notices(ctx.db)
        assert_revocation_notice(ctx, assignment, wake)
        expected_target = if principal == {:user, "carla"}, do: personal, else: "notice-parent"
        assert wake.session_key == expected_target
        before = revocation_notice_snapshot(ctx.db)

        assert %{outcome: "revoked"} =
                 handle(ctx, "revoke-assignment", revoke_call(principal, assignment.id))

        assert {:ok, {:ok, ^wake}} = admit_terminal_notice(ctx.db, assignment.id)
        assert revocation_notice_snapshot(ctx.db) == before
      end
    end

    test "revoke reopen revoke preserves both event identities and exact old-event replay", ctx do
      {assignment, _item, _personal} = revocation_notice_fixture(ctx)
      call = revoke_call({:session, "notice-parent"}, assignment.id)
      assert %{outcome: "revoked"} = handle(ctx, "revoke-assignment", call)
      assert [first] = terminal_notices(ctx.db)
      first_token = assert_revocation_notice(ctx, assignment, first)

      assert %{state: "open"} =
               handle(
                 ctx,
                 "reopen-assignment",
                 reopen_call(
                   {:session, "notice-parent"},
                   assignment.id,
                   "new accountable attempt"
                 )
               )

      assert %{outcome: "revoked"} = handle(ctx, "revoke-assignment", call)
      assert [second] = Enum.reject(terminal_notices(ctx.db), &(&1.wake_id == first.wake_id))
      second_token = assert_revocation_notice(ctx, assignment, second)
      refute first_token == second_token
      refute first.wake_id == second.wake_id

      before = revocation_notice_snapshot(ctx.db)

      for {wake, token} <- [{first, first_token}, {second, second_token}] do
        assert {:ok, {:ok, replay}} =
                 DB.transaction(
                   ctx.db,
                   &Wakes.admit_terminal_revocation_in_txn(&1, assignment.id, token)
                 )

        assert replay.wake_id == wake.wake_id
        assert replay.prompt == wake.prompt
      end

      assert revocation_notice_snapshot(ctx.db) == before

      # Both committed events remain unique material results; delivery does not
      # substitute the current generation's payload for the earlier event.
      scheduler = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      stop_supervised!(scheduler)
      restarted = terminal_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(restarted)

      assert [[_, _, _, carrier_id]] = source_delivery_turns(ctx.db, first.wake_id)
      assert [[_, _, _, ^carrier_id]] = source_delivery_turns(ctx.db, second.wake_id)

      member_sources =
        NoticeBatcher.carrier_members(ctx.db, carrier_id)
        |> Enum.map(& &1.wake_id)
        |> MapSet.new()

      assert MapSet.member?(member_sources, first.wake_id)
      assert MapSet.member?(member_sources, second.wake_id)
      carrier = Wakes.get(ctx.db, carrier_id)
      assert carrier.prompt =~ first.prompt
      assert carrier.prompt =~ second.prompt

      [[seq, _session_key, _status, ^carrier_id]] = source_delivery_turns(ctx.db, first.wake_id)
      assert :duplicate = deliver_terminal_notice(ctx.db, carrier)

      for wake <- [first, second] do
        assert %{state: "fired", prompt: prompt} = Wakes.get(ctx.db, wake.wake_id)
        assert prompt == wake.prompt

        assert [[^seq, _session_key, _status, ^carrier_id]] =
                 source_delivery_turns(ctx.db, wake.wake_id)
      end
    end

    for actor <- ["user:carla", "session:holder", "process:tightbeam"] do
      @notice_retirement_actor actor
      test "retirement interruption by #{actor} retains accountable disposition evidence", ctx do
        {assignment, item, personal} = revocation_notice_fixture(ctx)
        actor = @notice_retirement_actor

        assert {:ok, %{state: "retired"}} =
                 DB.transaction(ctx.db, fn txn ->
                   assert [%{assignment_id: id}] =
                            Assignments.interrupt_for_retire_in_txn(txn, "holder", "carla", actor)

                   assert id == assignment.id
                   Org.retire_in_txn(txn, "holder", actor, 1_000)
                 end)

        assert [wake] = terminal_notices(ctx.db)
        token = assert_revocation_notice(ctx, assignment, wake)

        assert {:ok, [["holder session retired", ts]]} =
                 DB.query(
                   ctx.db,
                   "SELECT reason,revokedAt FROM assignment_revocations WHERE id=?1",
                   [token]
                 )

        assert {:ok, [["holder", "interrupted-by-retire", ^ts]]} =
                 DB.query(
                   ctx.db,
                   "SELECT sessionKey,reason,ts FROM assignment_interruptions WHERE assignmentId=?1",
                   [assignment.id]
                 )

        assert {:ok, []} =
                 DB.query(ctx.db, "SELECT id FROM attests WHERE assignmentId=?1", [assignment.id])

        before = accountable_disposition_snapshot(ctx.db)
        assert :appended = deliver_terminal_notice(ctx.db, wake)

        assert {:ok, [[message_id]]} =
                 DB.query(ctx.db, "SELECT messageId FROM turns WHERE wakeId=?1", [wake.wake_id])

        message = Projection.get(ctx.db, message_id)
        assert message.content =~ token
        assert message.content =~ "outcome=\"revoked\""
        assert accountable_disposition_snapshot(ctx.db) == before

        assert {:ok, [["open"]]} =
                 DB.query(ctx.db, "SELECT state FROM work_items WHERE id=?1", [item.id])

        assert {:ok, [["active"]]} =
                 DB.query(ctx.db, "SELECT state FROM sessions WHERE sessionKey=?1", [personal])

        assert {:ok, []} =
                 DB.transaction(
                   ctx.db,
                   &Assignments.interrupt_for_retire_in_txn(&1, "holder", "carla", actor)
                 )

        assert length(terminal_notices(ctx.db)) == 1
      end
    end

    test "retirement disposes a pending notice for the assignment it revokes", ctx do
      {assignment, _item, _personal} = revocation_notice_fixture(ctx)

      wake =
        Wakes.schedule(ctx.db, %{
          session_key: "holder",
          origin: "user:carla",
          prompt: "for the revoked assignment",
          due_at: System.system_time(:millisecond) + 60_000,
          assignment_id: assignment.id
        })

      assert {:ok, %{state: "retired"}} =
               DB.transaction(ctx.db, fn txn ->
                 Assignments.interrupt_for_retire_in_txn(txn, "holder", "carla", "user:carla")
                 Org.retire_in_txn(txn, "holder", "user:carla", 1_000)
               end)

      assert %{state: "canceled", session_key: "holder"} = Wakes.get(ctx.db, wake.wake_id)

      assert {:ok,
              [
                [
                  "tightbeam:retirement",
                  "obligation_disposed",
                  "assignment_transition",
                  source_id,
                  "disposition"
                ]
              ]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT requesterId,reasonKind,causalSourceKind,causalSourceId,outcomeKind
                 FROM wake_cancellations WHERE wakeId=?1
                 """,
                 [wake.wake_id]
               )

      assert source_id == assignment.id
    end

    test "ordinary revocation records an undelivered intent when no recipient is active",
         ctx do
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:user, "carla"}))

      assert %{state: "closed", outcome: "revoked"} =
               handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, assignment.id))

      assert [wake] = terminal_notices(ctx.db)
      assert_stored_terminal_notice(ctx.db, assignment.id, wake)
      assert_revocation_notice(ctx, assignment, wake)
    end

    test "retirement records an undelivered intent when no recipient is active",
         ctx do
      assignment = handle(ctx, "assign", terminal_notice_assign_call({:user, "carla"}))

      assert {:ok, [_]} =
               DB.transaction(ctx.db, fn txn ->
                 Org.retire_in_txn(txn, "holder", "user:carla", 1_000)
                 Assignments.interrupt_for_retire_in_txn(txn, "holder", "carla", "user:carla")
               end)

      assert {:ok, [["closed"]]} =
               DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [assignment.id])

      assert {:ok, [["retired"]]} =
               DB.query(ctx.db, "SELECT state FROM sessions WHERE sessionKey='holder'")

      assert {:ok, [["interrupted-by-retire"]]} =
               DB.query(
                 ctx.db,
                 "SELECT reason FROM assignment_interruptions WHERE assignmentId=?1",
                 [assignment.id]
               )

      assert [wake] = terminal_notices(ctx.db)
      assert_stored_terminal_notice(ctx.db, assignment.id, wake)
      assert_revocation_notice(ctx, assignment, wake)
    end

    test "storage refusal rolls back ordinary and multi-child retirement admission", ctx do
      {first, _item, _personal} = revocation_notice_fixture(ctx)

      second =
        handle(
          ctx,
          "assign",
          terminal_notice_assign_call({:session, "notice-parent"}, "second child")
        )

      # Force the successfully admitted child first, so the second refusal
      # proves rollback of a notice already inserted by the same retirement.
      {:ok, _} = DB.query(ctx.db, "UPDATE assignments SET openedAt=1 WHERE id=?1", [first.id])
      {:ok, _} = DB.query(ctx.db, "UPDATE assignments SET openedAt=2 WHERE id=?1", [second.id])

      :ok =
        DB.execute(ctx.db, """
        CREATE TRIGGER fixture_refuse_revocation_notice BEFORE INSERT ON wakes
        WHEN NEW.wakeId LIKE 'w_terminal_%' AND NEW.assignmentId='#{second.id}'
        BEGIN SELECT RAISE(ABORT, 'fixture revocation admission refused'); END
        """)

      before = revocation_notice_snapshot(ctx.db)

      assert_raise DB.Error, ~r/fixture revocation admission refused/, fn ->
        handle(ctx, "revoke-assignment", revoke_call({:session, "notice-parent"}, second.id))
      end

      assert revocation_notice_snapshot(ctx.db) == before

      assert {:error, %DB.Error{}} =
               DB.transaction(ctx.db, fn txn ->
                 Assignments.interrupt_for_retire_in_txn(
                   txn,
                   "holder",
                   "carla",
                   "process:tightbeam"
                 )

                 Org.retire_in_txn(txn, "holder", "process:tightbeam", 1_000)
               end)

      assert revocation_notice_snapshot(ctx.db) == before
    end

    test "revocation replay refuses foreign source tokens and conflicting payload without writes",
         ctx do
      {assignment, _item, _personal} = revocation_notice_fixture(ctx)

      assert %{outcome: "revoked"} =
               handle(
                 ctx,
                 "revoke-assignment",
                 revoke_call({:session, "notice-parent"}, assignment.id)
               )

      assert [wake] = terminal_notices(ctx.db)
      token = assert_revocation_notice(ctx, assignment, wake)
      before = revocation_notice_snapshot(ctx.db)

      assert {:ok, {:error, %{code: "invalid_terminal_notification_relation"}}} =
               DB.transaction(
                 ctx.db,
                 &Wakes.admit_terminal_revocation_in_txn(&1, assignment.id, "rev_missing")
               )

      assert revocation_notice_snapshot(ctx.db) == before

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE wakes SET prompt='conflicting durable payload' WHERE wakeId=?1",
          [wake.wake_id]
        )

      corrupt = revocation_notice_snapshot(ctx.db)

      assert {:ok, {:error, %{code: "terminal_notification_conflict"}}} =
               DB.transaction(
                 ctx.db,
                 &Wakes.admit_terminal_revocation_in_txn(&1, assignment.id, token)
               )

      assert revocation_notice_snapshot(ctx.db) == corrupt
    end

    test "accountability changes readdress a pending revoked notice", ctx do
      {assignment, _item, personal} = revocation_notice_fixture(ctx)

      assert %{outcome: "revoked"} =
               handle(
                 ctx,
                 "revoke-assignment",
                 revoke_call({:session, "notice-parent"}, assignment.id)
               )

      assert [wake] = terminal_notices(ctx.db)
      set_delivery_owner(ctx, assignment.workItemId, personal)
      stored = Wakes.get(ctx.db, wake.wake_id)
      assert stored.session_key == personal
      assert stored.prompt == wake.prompt

      before = accountable_disposition_snapshot(ctx.db)
      assert :appended = deliver_terminal_notice(ctx.db, stored)

      assert [[_seq, ^personal, "queued", _carrier_id]] =
               source_delivery_turns(ctx.db, wake.wake_id)

      assert accountable_disposition_snapshot(ctx.db) == before
    end
  end

  defp seed_assignment_remedy(db, assignment, statute) do
    now = System.system_time(:millisecond)

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO rail_remedy_episodes
                 (statute,subject,status,occurrence,rewakeCount,claimToken,openedAt)
               VALUES (?1,?2,'live',1,0,'fixture-claim',?3)
               """,
               [statute, assignment.id, now]
             )

    wake =
      Wakes.schedule(db, %{
        session_key: assignment.holderKey,
        assignment_id: assignment.id,
        origin: "remedy:" <> statute,
        prompt: "pending remedy for this assignment",
        due_at: now + 60_000
      })

    {statute, wake.wake_id}
  end

  defp assert_assignment_remedy_disposed(db, {statute, wake_id}, assignment_id, requester) do
    assert %{state: "canceled", assignment_id: ^assignment_id} = Wakes.get(db, wake_id)
    assert %{status: "closed"} = Tightbeam.RailRemedy.episode(db, statute, assignment_id)

    assert {:ok,
            [
              [
                ^requester,
                "obligation_disposed",
                "assignment_transition",
                ^assignment_id,
                "disposition",
                "assignment_transition",
                ^assignment_id
              ]
            ]} =
             DB.query(
               db,
               """
               SELECT requesterId,reasonKind,causalSourceKind,causalSourceId,
                      outcomeKind,dispositionKind,dispositionId
               FROM wake_cancellations WHERE wakeId=?1
               """,
               [wake_id]
             )
  end

  defp revocation_notice_fixture(ctx) do
    session(ctx.db, "notice-parent", "carla")
    personal = Org.personal_session_key("carla")
    session(ctx.db, personal, "carla")
    item = create_work_item(ctx, "revocation disposition remains open")

    assignment =
      handle(
        ctx,
        "assign",
        terminal_notice_assign_call({:session, "notice-parent"}, "child", item.id)
      )

    {assignment, item, personal}
  end

  defp assert_revocation_notice(ctx, assignment, wake) do
    assert {:ok, [[opened_user, opened_session]]} =
             DB.query(
               ctx.db,
               "SELECT openedByUser,openedBySession FROM assignments WHERE id=?1",
               [assignment.id]
             )

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT id,revokedAt FROM assignment_revocations WHERE assignmentId=?1",
               [assignment.id]
             )

    assert [token] =
             (for [token, ts] <- rows,
                  {:ok, notice} =
                    Wakes.terminal_notification(%{
                      source_kind: "assignment_revocation",
                      source_token: token,
                      assignment_id: assignment.id,
                      work_item_id: assignment.workItemId,
                      child_session_key: "holder",
                      owner_user_id: "carla",
                      opened_by_kind: if(opened_session, do: "session", else: "user"),
                      opened_by_id: opened_session || opened_user,
                      outcome: "revoked",
                      terminal_at: ts
                    }),
                  notice.wake_id == wake.wake_id do
                assert wake.prompt == notice.prompt
                assert wake.due_at == ts
                refute token == assignment.id
                token
              end)

    token
  end

  defp revocation_notice_snapshot(db) do
    Map.merge(
      terminal_notice_snapshot(db),
      Map.new(
        ~w(sessions assignment_revocations assignment_revocation_generations assignment_reopenings assignment_interruptions wake_cancellations lifecycle_events),
        fn table ->
          {:ok, rows} = DB.query(db, "SELECT * FROM #{table} ORDER BY rowid")
          {table, rows}
        end
      )
    )
  end

  defp assert_stored_terminal_notice(db, assignment_id, wake) do
    assert wake.state == "canceled"
    assert wake.fired_at == nil
    assert is_integer(wake.canceled_at)
    assert wake.assignment_id == assignment_id
    assert wake.session_key == Org.personal_session_key("carla")
    assert wake.obligation_ref == "terminal-child-owner-notification:" <> assignment_id
    assert wake.delivered_turn_seq == nil

    assert {:ok, [["target_unresolvable", "scheduler_delivery", source_id]]} =
             DB.query(
               db,
               "SELECT reasonKind,causalSourceKind,causalSourceId FROM wake_cancellations WHERE wakeId=?1",
               [wake.wake_id]
             )

    assert source_id == wake.wake_id
    assert {:ok, []} = DB.query(db, "SELECT seq FROM turns WHERE wakeId=?1", [wake.wake_id])

    assert {:ok, [[_]]} =
             DB.query(
               db,
               "SELECT id FROM lifecycle_events WHERE kind='wake_undeliverable' AND subject=?1",
               [wake.wake_id]
             )

    assert {:ok, [["undelivered"]]} =
             DB.query(
               db,
               "SELECT json_extract(result,'$.delivery') FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
               [wake.wake_id]
             )
  end

  defp accountable_disposition_snapshot(db) do
    for {table, columns} <- [
          {"assignments", "id,state,outcome,holderKey,closingAttestId,closedAt"},
          {"work_items", "id,state"},
          {"sessions", "sessionKey,state"},
          {"assignment_revocations", "*"},
          {"assignment_interruptions", "*"}
        ],
        into: %{} do
      {:ok, rows} = DB.query(db, "SELECT #{columns} FROM #{table} ORDER BY rowid")
      {table, rows}
    end
  end

  defp terminal_delivery_fixture(ctx, kind) do
    session(ctx.db, "notice-parent", "carla")
    session(ctx.db, "notice-decoy", "carla")
    personal = Org.personal_session_key("carla")
    session(ctx.db, personal, "carla")

    {:ok, _} =
      DB.query(ctx.db, "UPDATE sessions SET spawnedBy='notice-decoy' WHERE sessionKey='holder'")

    item = create_work_item(ctx, "terminal delivery")
    set_delivery_owner(ctx, item.id, "notice-parent")

    assignment =
      handle(
        ctx,
        "assign",
        terminal_notice_assign_call({:session, "notice-parent"}, "notify notice-decoy", item.id)
      )

    assert %{assignment: %{state: "closed"}} =
             handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, kind))

    assert [wake] = terminal_notices(ctx.db)
    # Scheduler-focused tests should exercise admission and delivery without a
    # millisecond race between the terminal event and its immediate due time.
    force_wake_due(ctx.db, wake.wake_id)
    wake = Wakes.get(ctx.db, wake.wake_id)
    {assignment, wake, personal}
  end

  defp force_wake_due(db, wake_id) do
    {:ok, _} = DB.query(db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [wake_id])
  end

  defp terminal_delegated_fixture(ctx) do
    session(ctx.db, "notice-parent", "carla")
    session(ctx.db, "terminal-po", "carla")
    session(ctx.db, "delivery-owner", "carla")
    Roles.create!(ctx.db, "product-owner:terminal", "carla", "terminal-po")

    for session_key <- ["delivery-owner", "notice-parent"] do
      assert %{"changed" => true} =
               SessionPoAssociations.handle(ctx.db, %{
                 principal: {:user, "carla"},
                 params: %{
                   session_key: session_key,
                   po_role: "product-owner:terminal",
                   idempotency_key: "delegated-association-" <> session_key
                 }
               })
    end

    delegated_item = create_work_item(ctx, "delegated terminal")
    sibling_item = create_work_item(ctx, "sibling terminal")

    set_delivery_owner(ctx, delegated_item.id, "delivery-owner")

    delegation =
      terminal_notice_assign_call(
        {:session, "delivery-owner"},
        "delegate exact terminal item",
        delegated_item.id
      )
      |> Map.put(:session_key, "notice-parent")
      |> then(&handle(ctx, "assign", &1))

    assert DeliveryResponsibilities.responsibility(ctx.db, "notice-parent", delegated_item.id) ==
             "delegated"

    assert DeliveryResponsibilities.responsibility(ctx.db, "notice-parent", sibling_item.id) ==
             "none"

    delegated =
      handle(
        ctx,
        "assign",
        terminal_notice_assign_call(
          {:session, "notice-parent"},
          "delegated child",
          delegated_item.id
        )
      )

    sibling =
      handle(
        ctx,
        "assign",
        terminal_notice_assign_call(
          {:session, "notice-parent"},
          "legacy sibling child",
          sibling_item.id
        )
      )

    assert %{id: _} = sibling
    # This assignment predates the owner link; replacement preserves its opener.
    set_delivery_owner(ctx, sibling_item.id, "delivery-owner")

    {delegated, sibling, delegation}
  end

  defp deliver_terminal_notice(db, wake, overrides \\ []) do
    {:ok, result} =
      DB.transaction(db, fn txn ->
        Gateway.deliver_prompt_in_txn(
          txn,
          Keyword.get(overrides, :session_key, wake.session_key),
          Keyword.get(overrides, :origin, wake.origin),
          Keyword.get(overrides, :prompt, wake.prompt),
          wake_id: wake.wake_id,
          sender: wake.origin,
          target_gate: Keyword.get(overrides, :target_gate, wake),
          fire_wake_in_txn: true
        )
      end)

    case result do
      {:staged, %{wake_id: source_wake_id}} -> deliver_terminal_notice_carrier(db, source_wake_id)
      other -> Gateway.complete_delivery(db, other)
    end
  end

  defp deliver_terminal_notice_carrier(db, source_wake_id) do
    carrier_ids = NoticeBatcher.recover(db, System.system_time(:millisecond) + 60_000)

    [%{delivery_wake_id: carrier_wake_id, member_state: "included"}] =
      NoticeBatcher.source_refs(db, source_wake_id)

    assert carrier_wake_id in carrier_ids

    assert {:ok, [[target, message_id]]} =
             DB.query(
               db,
               "SELECT sessionKey,messageId FROM turns WHERE wakeId=?1 AND status='queued'",
               [carrier_wake_id]
             )

    # recover already committed and published the turn; report its disposition
    # without appending or publishing the same carrier again.
    assert %{session_key: ^target} = Projection.get(db, message_id)
    :appended
  end

  defp deliver_scheduled_wake(db, wake) do
    case wake.target_role do
      role when is_binary(role) ->
        case Roles.resolve(db, role) do
          {:ok, session_key, fallback} ->
            deliver_scheduled_prompt(db, session_key, wake,
              role_ref: role,
              role_fallback: fallback
            )

          {:error, %{code: "unknown_role"}} ->
            :skipped
        end

      nil ->
        deliver_scheduled_prompt(db, wake.session_key, wake, [])
    end
  end

  defp deliver_scheduled_prompt(db, session_key, wake, extra_opts) do
    target_gate = if wake.target_gate == 0, do: nil, else: wake

    opts =
      [
        db: db,
        wake_id: wake.wake_id,
        sender: wake.origin,
        target_gate: target_gate,
        fire_wake_in_txn: wake.origin == "process:tightbeam"
      ] ++ extra_opts

    case DB.transaction_then(
           db,
           fn txn ->
             Gateway.deliver_prompt_in_txn(txn, session_key, wake.origin, wake.prompt, opts)
           end,
           fn txn, delivery ->
             Wakes.row_commit_in_txn(txn, [])
             delivery
           end
         ) do
      {:ok, delivery} -> delivery
      {:error, error} -> raise error
    end
  end

  defp terminal_notice_scheduler(db) do
    name = :"terminal_notice_scheduler_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Wakes, db: db, name: name, tick_ms: 60_000, deliver: &deliver_scheduled_wake(db, &1)},
        id: name
      )
    )

    name
  end

  defp admit_terminal_notice(db, id),
    do: DB.transaction(db, &Wakes.admit_terminal_notification_in_txn(&1, id))

  defp terminal_notice_assign_call(
         principal,
         subject \\ "coordinate child outcome",
         work_item \\ nil
       ) do
    assign_call(principal, subject, nil, work_item)
    |> put_in([:params, :effect_kind], "coordination")
  end

  defp terminal_notices(db) do
    {:ok, rows} =
      DB.query(db, "SELECT wakeId FROM wakes WHERE wakeId LIKE 'w_terminal_%' ORDER BY wakeId")

    Enum.map(rows, fn [id] -> Wakes.get(db, id) end)
  end

  defp terminal_notice_snapshot(db) do
    for table <-
          ~w(assignments attests wakes work_items turns events messages effort_checkin_generations),
        into: %{} do
      {:ok, rows} = DB.query(db, "SELECT * FROM #{table} ORDER BY rowid")
      {table, rows}
    end
  end

  for {actor, expected} <- [
        {"user:carla", {"carla", nil, nil}},
        {"session:holder", {nil, "holder", nil}},
        {"process:tightbeam", {nil, nil, "process:tightbeam"}}
      ] do
    @retirement_actor actor
    @retirement_expected expected
    test "Firehose retirement retains exactly one actor generation for #{@retirement_actor}",
         ctx do
      assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "retirement provenance"))

      progress =
        handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "progress"))

      assert progress.attest.kind == "progress"

      {:ok, attest_before} =
        DB.query(ctx.db, "SELECT * FROM attests WHERE assignmentId=?1", [assignment.id])

      assert [_] = retirement_callback(ctx.db, @retirement_actor)
      closed = handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))
      assert closed.state == "closed"
      assert closed.outcome == "revoked"

      assert {closed.closedByUser, closed.closedBySession, closed.closedByProcess} ==
               @retirement_expected

      assert closed.revocationReason == "holder session retired"

      assert {:ok, [[closed_at, by_user, by_session, by_process, "holder session retired"]]} =
               DB.query(
                 ctx.db,
                 "SELECT revokedAt,revokedByUser,revokedBySession,revokedByProcess,reason FROM assignment_revocations WHERE assignmentId=?1",
                 [assignment.id]
               )

      assert closed_at == closed.closedAt
      assert {by_user, by_session, by_process} == @retirement_expected

      assert {:ok, [[1]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM assignment_revocation_generations WHERE assignmentId=?1 AND reopeningId IS NULL",
                 [assignment.id]
               )

      assert {:ok, [[1]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM assignment_interruptions WHERE assignmentId=?1",
                 [assignment.id]
               )

      assert {:ok, ^attest_before} =
               DB.query(ctx.db, "SELECT * FROM attests WHERE assignmentId=?1", [assignment.id])

      assert [] = retirement_callback(ctx.db, @retirement_actor)

      assert handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id)) ==
               closed

      assert {:ok, [[1]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM assignment_revocations WHERE assignmentId=?1",
                 [assignment.id]
               )

      assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
    end
  end

  test "WorkState revocation reason follows the current reopening generation", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "work-state provenance"))

    revoke =
      put_in(revoke_call({:user, "carla"}, assignment.id), [:params, :reason], "first generation")

    assert %{outcome: "revoked"} = handle(ctx, "revoke-assignment", revoke)
    first = WorkState.detail(ctx.db, assignment.id).assignment
    assert first.revocationReason == "first generation"
    assert first.closedByUser == "carla"
    assert first.closedByProcess == nil

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "carla"}, assignment.id, "new generation")
             )

    reopened = WorkState.detail(ctx.db, assignment.id).assignment
    assert reopened.revocationReason == nil
    assert reopened.closedByUser == nil
    assert reopened.closedByProcess == nil

    assert %{outcome: "revoked"} =
             handle(
               ctx,
               "revoke-assignment",
               put_in(revoke, [:params, :reason], "second generation")
             )

    second = WorkState.detail(ctx.db, assignment.id).assignment
    assert second.revocationReason == "second generation"
    assert second.closedByUser == "carla"

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_revocations WHERE assignmentId=?1",
               [assignment.id]
             )
  end

  test "Firehose revocation preserves provenance and emits its committed state only once", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "explicit revocation"))
    parent = self()

    call =
      revoke_call({:user, "carla"}, assignment.id)
      |> put_in([:params, :reason], "Owner selected a different successor — 修復")
      |> Map.merge(%{
        firehose_in_txn: true,
        firehose_hub: hub,
        on_assignment_change: fn id, from -> send(parent, {:changed, id, from}) end
      })

    revoked = handle(ctx, "revoke-assignment", call)
    assert revoked.outcome == "revoked"
    assert revoked.revocationReason == call.params.reason
    assert revoked.closedByUser == "carla"
    assert revoked.closedBySession == nil
    assert revoked.closedByProcess == nil
    assert_receive {:changed, id, _}
    assert id == assignment.id
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    assert_receive {:firehose_notice, %{"class" => "assignment.closed", "payload" => payload}}
    assert payload["id"] == assignment.id
    assert payload["revocationReason"] == call.params.reason
    Hub.delivered(hub, self())

    assert handle(ctx, "revoke-assignment", call) == revoked
    refute_receive {:changed, _, _}
    refute_receive {:firehose_notice, _}

    assert %{code: "assignment_closed"} =
             handle(
               ctx,
               "revoke-assignment",
               put_in(call, [:params, :reason], "different reason")
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_revocations WHERE assignmentId=?1",
               [assignment.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_revocation_generations WHERE assignmentId=?1",
               [assignment.id]
             )

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM attests WHERE assignmentId=?1", [
               assignment.id
             ])

    assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
  end

  test "Firehose revocation validates reason and keeps rejected rows open", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "reason boundary"))
    missing = call("revoke-assignment", {:user, "carla"}, nil, %{assignment_id: assignment.id})
    assert %{code: "missing_reason"} = handle(ctx, "revoke-assignment", missing)

    for reason <- ["", "   ", 42, String.duplicate("x", 2001)] do
      assert %{code: "invalid_reason"} =
               handle(ctx, "revoke-assignment", put_in(missing, [:params, :reason], reason))
    end

    assert handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id)).state ==
             "open"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_revocations WHERE assignmentId=?1",
               [assignment.id]
             )
  end

  test "reopen restores custody and records the close without retired effort check-ins", ctx do
    item = create_work_item(ctx, "reopen lifecycle")
    set_delivery_owner(ctx, item.id, "holder")

    assignment =
      reopen_fixture_call({:user, "carla"}, "reopen me", nil, item.id)
      |> put_in([:params, :files], ["lib/tightbeam/assignments.ex"])
      |> then(&handle(ctx, "assign", &1))

    closed = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))
    assert closed.assignment.state == "closed"

    assert {:ok, [[slate_wake_id]]} =
             DB.query(ctx.db, "SELECT slateWakeId FROM work_items WHERE id=?1", [item.id])

    assert is_binary(slate_wake_id)
    assert Wakes.get(ctx.db, slate_wake_id).state == "pending"

    reopened =
      handle(
        ctx,
        "reopen-assignment",
        reopen_call({:user, "carla"}, assignment.id, "the assignment carries work again")
      )

    assert %{
             state: "open",
             outcome: nil,
             closedAt: nil,
             closedByUser: nil,
             closedBySession: nil,
             closingAttestId: nil
           } = reopened

    assert {:ok,
            [
              [
                "completed",
                prior_closed_at,
                nil,
                "holder",
                prior_attest_id,
                "carla",
                nil,
                "the assignment carries work again"
              ]
            ]} =
             DB.query(
               ctx.db,
               """
               SELECT priorOutcome, priorClosedAt, priorClosedByUser, priorClosedBySession,
                      priorClosingAttestId, reopenedByUser, reopenedBySession, reason
               FROM assignment_reopenings WHERE assignmentId=?1
               """,
               [assignment.id]
             )

    assert prior_closed_at == closed.assignment.closedAt
    assert prior_attest_id == closed.assignment.closingAttestId

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [assignment.id]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT generation,state FROM effort_checkin_generations WHERE assignmentId=?1 ORDER BY generation",
               [assignment.id]
             )

    assert {:ok, [[nil]]} =
             DB.query(ctx.db, "SELECT slateWakeId FROM work_items WHERE id=?1", [item.id])

    assert Wakes.get(ctx.db, slate_wake_id).state == "canceled"
    assert Assignments.declared_files(ctx.db, assignment.id) == ["lib/tightbeam/assignments.ex"]

    assert marker_contents(ctx.db, "holder")
           |> Enum.member?(
             "[assignment reopened: #{assignment.id} by user:carla — the assignment carries work again]"
           )

    fetched = handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))
    assert [history] = fetched.reopenings
    assert history.assignmentId == assignment.id
    assert history.priorOutcome == "completed"
    assert history.priorClosedAt == prior_closed_at
    assert history.priorClosingAttestId == prior_attest_id
    assert history.reopenedByUser == "carla"
    assert history.reopenedBySession == nil

    assert %{assignment: %{state: "closed", outcome: "completed"}} =
             handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))
  end

  test "reopen refusals preserve every durable surface", ctx do
    assignment = handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "authorization"))

    assert_reopen_refused!(ctx, {:user, "carla"}, assignment.id, "why", "assignment_open")

    _ = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))

    assert_reopen_refused!(ctx, {:user, "carla"}, assignment.id, nil, "missing_reason")
    assert_reopen_refused!(ctx, {:user, "carla"}, assignment.id, "   ", "invalid_reason")

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:process, "cron"}, assignment.id, "why")
             )

    assert {:ok, [[nil, nil]]} =
             DB.query(
               ctx.db,
               "SELECT reopenedByUser,reopenedBySession FROM assignment_reopenings WHERE assignmentId=?1",
               [assignment.id]
             )

    _ = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:session, "holder"}, assignment.id, "holder repair")
             )

    _ = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "admin"}, assignment.id, "admin repair")
             )

    assert %{code: "unknown_assignment"} =
             handle(ctx, "reopen-assignment", reopen_call({:user, "carla"}, "asg_missing", "why"))

    retired = handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "retired holder"))
    _ = handle(ctx, "attest", attest_call({:session, "holder"}, retired.id, "completion"))
    {:ok, _} = DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey='holder'")
    assert_reopen_refused!(ctx, {:user, "carla"}, retired.id, "why", "session_retired")
    {:ok, _} = DB.query(ctx.db, "UPDATE sessions SET state='active' WHERE sessionKey='holder'")

    item = create_work_item(ctx, "terminal item")

    carded =
      handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "item card", nil, item.id))

    _ = handle(ctx, "attest", attest_call({:session, "holder"}, carded.id, "completion"))

    _ =
      handle(
        ctx,
        "work-item-close",
        work_item_call("work-item-close", {:user, "carla"}, %{work_item_id: item.id})
      )

    assert_reopen_refused!(ctx, {:user, "carla"}, carded.id, "why", "work_item_not_open")
  end

  defp reopen_fixture_call(principal, subject, key \\ nil, work_item_id \\ nil) do
    assign_call(principal, subject, key, work_item_id)
    |> put_in([:params, :effect_kind], "coordination")
  end

  test "Firehose reopening crosses real Dispatch and Gateway with committed notice and refusal",
       ctx do
    alias Tightbeam.Firehose.Hub
    assignment = handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "routed reopen"))
    closed = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))
    assert closed.assignment.state == "closed"
    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: System.tmp_dir!(),
        wake_tick_ms: 1000
      })

    assert Map.has_key?(handlers, "reopen-assignment")

    call =
      reopen_call({:user, "carla"}, assignment.id, "routed repair") |> Map.put(:firehose_hub, hub)

    assert {:ok, reopened} = Dispatch.dispatch(ctx.db, handlers, call)
    assert reopened.state == "open"
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    assert_receive {:firehose_notice, %{"class" => "assignment.reopened", "payload" => payload}}
    assert payload["id"] == assignment.id
    assert payload["state"] == "open"
    assert payload["outcome"] == nil
    Hub.delivered(hub, self())

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [assignment.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_reopenings WHERE assignmentId=?1",
               [assignment.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM events WHERE verb='reopen-assignment' AND kind='verb'"
             )

    before = reopen_mutation_snapshot(ctx.db, assignment.id)
    assert {:error, %{code: "assignment_open"}} = Dispatch.dispatch(ctx.db, handlers, call)
    assert reopen_mutation_snapshot(ctx.db, assignment.id) == before
    assert_receive {:firehose_notice, %{"class" => "verb.denied"}}
    Hub.delivered(hub, self())
    refute_receive {:firehose_notice, _}

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM events WHERE verb='reopen-assignment' AND kind='denied'"
             )
  end

  test "Firehose audit handoff rolls back with its event", ctx do
    parent = self()

    assert_raise MatchError, fn ->
      Tightbeam.EventLog.append_event_with_handoff(
        ctx.db,
        "verb",
        "synthetic-audit",
        "user:carla",
        nil,
        %{},
        {:user, "carla"},
        fn txn ->
          DB.Txn.handoff(txn, parent, :must_rollback)
          raise "synthetic rollback"
        end
      )
    end

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM events WHERE verb='synthetic-audit'")

    refute_receive {:"$gen_cast", :must_rollback}
  end

  test "Firehose reopening preserves an owned pending R1 reminder without false delivery", ctx do
    alias Tightbeam.ReminderDelivery

    assignment =
      handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "pending remains owned"))

    assert {:ok, wake} =
             DB.transaction(ctx.db, fn txn ->
               ReminderDelivery.schedule_in_txn(txn, assignment.id, "prod", "holder", fn ->
                 Wakes.schedule_in_txn(txn, %{
                   session_key: "holder",
                   origin: "process:tightbeam",
                   prompt: "Synthetic pending reminder",
                   due_at: 9_000_000_000_000,
                   assignment_id: assignment.id
                 })
               end)
             end)

    assert {:ok, [[claim]]} =
             DB.query(ctx.db, "SELECT reminderState FROM assignments WHERE id=?1", [assignment.id])

    state = JSON.decode!(claim)
    assert state["pending"]["consumer"] == %{"wake" => wake.wake_id}
    assert state["claimEpoch"] == 1

    assert %{assignment: %{state: "closed"}} =
             handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))

    assert {:ok, [[^claim]]} =
             DB.query(ctx.db, "SELECT reminderState FROM assignments WHERE id=?1", [assignment.id])

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "carla"}, assignment.id, "resume without replay")
             )

    assert {:ok, [[^claim]]} =
             DB.query(ctx.db, "SELECT reminderState FROM assignments WHERE id=?1", [assignment.id])

    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"
    assert {:ok, []} = DB.query(ctx.db, "SELECT seq FROM turns WHERE wakeId=?1", [wake.wake_id])

    assert {:ok, %{code: "reminder_pending"}} =
             DB.transaction(ctx.db, fn txn ->
               ReminderDelivery.schedule_in_txn(txn, assignment.id, "prod", "holder", fn ->
                 flunk("reopening must not create a duplicate ordinary reminder")
               end)
             end)

    assert {:ok, :no_claim} = DB.transaction(ctx.db, &ReminderDelivery.delivered_in_txn(&1, -1))

    assert {:ok, [[^claim]]} =
             DB.query(ctx.db, "SELECT reminderState FROM assignments WHERE id=?1", [assignment.id])

    refute Map.has_key?(state, "lastDeliveredAt")
    refute Map.has_key?(state, "nextEligibleAt")
  end

  test "Firehose opening publishes once and keyed Dispatch replay emits observation only", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    call =
      reopen_fixture_call({:user, "carla"}, "published assignment", "publish-key")
      |> Map.put(:firehose_hub, hub)

    assert {:ok, assignment} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    assert assignment.state == "open"
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    assert_receive {:firehose_notice, %{"class" => "assignment.opened", "payload" => payload}}
    assert payload["id"] == assignment.id
    assert payload["state"] == "open"
    Hub.delivered(hub, self())
    assert {:ok, ^assignment} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    refute_receive {:firehose_notice, _}

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE id=?1", [assignment.id])

    assert {:ok, [[2]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM events WHERE verb='assign' AND kind='verb'")

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM effort_checkin_generations WHERE assignmentId=?1",
               [assignment.id]
             )
  end

  test "Firehose cannot-proceed publishes an empty FYI array and no duplicate route",
       ctx do
    alias Tightbeam.Firehose.Hub

    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "terminal publication"))

    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    call =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "needs opener action")
      |> Map.put(:firehose_hub, hub)

    assert {:ok, result} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    assert result.assignment.state == "open"
    assert result.attest.kind == "cannot-proceed"

    for key <- [:artifactId, :contentSha256, :waitId] do
      assert Map.has_key?(result.attest, key)
      assert result.attest[key] == nil
    end

    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    assert_receive {:firehose_notice, %{"class" => "attest.filed", "payload" => attest}}
    assert attest["id"] == result.attest.id
    assert attest["fyi"] == []
    Hub.delivered(hub, self())
    refute_receive {:firehose_notice, %{"class" => "assignment.closed"}}

    assert {:ok, replay} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    assert replay.replayed
    assert replay.cannotProceed == result.cannotProceed
    assert replay.assignment == result.assignment
    assert_receive {:firehose_notice, %{"class" => "verb.accepted"}}
    Hub.delivered(hub, self())
    refute_receive {:firehose_notice, _}

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM attests WHERE assignmentId=?1", [
               assignment.id
             ])

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_requests WHERE assignmentId=?1", [
               assignment.id
             ])

    assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
  end

  test "cannot-proceed identifies closed outcomes and remains accepted while open", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    completed =
      assign_call({:user, "carla"}, "completed assignment")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    assert %{assignment: %{state: "closed", outcome: "completed"}} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "holder"}, completed.id, "completion")
             )

    assert %{code: "assignment_closed", message: completed_message} =
             attest_call({:session, "holder"}, completed.id, "cannot-proceed")
             |> put_in([:params, :note], "blocked after completion")
             |> then(&handle(ctx, "attest", &1))

    assert completed_message =~ "closed"
    assert completed_message =~ "completed"

    revoked =
      assign_call({:user, "carla"}, "revoked assignment")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    assert %{state: "closed", outcome: "revoked"} =
             handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, revoked.id))

    assert %{code: "assignment_closed", message: revoked_message} =
             attest_call({:session, "holder"}, revoked.id, "cannot-proceed")
             |> put_in([:params, :note], "blocked after revocation")
             |> then(&handle(ctx, "attest", &1))

    assert revoked_message =~ "closed"
    assert revoked_message =~ "revoked"

    open =
      assign_call({:user, "carla"}, "open assignment")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    assert %{assignment: %{state: "open"}, cannotProceed: %{state: "standing"}} =
             attest_call({:session, "holder"}, open.id, "cannot-proceed")
             |> put_in([:params, :note], "blocked while open")
             |> then(&handle(ctx, "attest", &1))
  end

  test "a standing cannot-proceed block keeps its decision wake and releases on its fact",
       ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    blocked =
      assign_call({:user, "carla"}, "long blocked card")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    filed =
      attest_call({:session, "holder"}, blocked.id, "cannot-proceed")
      |> put_in([:params, :note], "waiting on a slow dependency")
      |> put_in([:params, :release_fact_kind], "dependency-ready")
      |> put_in([:params, :release_fact_scope], blocked.id)
      |> put_in([:params, :release_fact_principal_ref], "agent:holder")
      |> then(&handle(ctx, "attest", &1))

    assert {:ok, {:ok, %{kind: "supervision_entitlement", id: blocked_id}}} =
             DB.transaction(ctx.db, fn txn ->
               Supervision.liveness_trigger_in_txn(txn, {:assignment, blocked.id})
             end)

    assert blocked_id == blocked.id

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [blocked.id]
             )

    assert Wakes.get(ctx.db, filed.decisionWake.wake_id).state == "pending"

    assert {:ok, [[turns_before]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='holder'")

    assert {:ok, fact} =
             DB.transaction(ctx.db, fn txn ->
               ConditionFacts.file_in_txn(txn, %{
                 kind: "dependency-ready",
                 scope: blocked.id,
                 origin: "agent:holder"
               })
             end)

    fact_id = fact.fact_id

    assert {:ok, [["settled", "release-fact", ^fact_id]]} =
             DB.query(
               ctx.db,
               "SELECT state,settlementKind,settlementFactId FROM assignment_cannot_proceed WHERE assignmentId=?1",
               [blocked.id]
             )

    assert Wakes.get(ctx.db, filed.decisionWake.wake_id).state == "canceled"

    # Scheduling is durable in the release transaction; delivery starts a turn later.
    assert {:ok, [[^turns_before]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='holder'")

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND sessionKey='holder' AND consumer='prompt' AND state='pending'",
               [blocked.id]
             )

    assert {:ok, [["cannot_proceed_released", 1]]} =
             DB.query(
               ctx.db,
               "SELECT reasonKind,actionNeeded FROM wake_cancellations WHERE wakeId=?1",
               [filed.decisionWake.wake_id]
             )
  end

  for scope <- [:exact, :any, :nonmatching] do
    @dependency_scope scope
    test "release deduplicates only a satisfied #{@dependency_scope} dependency wait", ctx do
      {assignment, _blocked} = release_wake_fixture(ctx)

      resolver =
        assign_call({:user, "carla"}, "dependency resolver", nil, nil)
        |> put_in([:params, :effect_kind], "coordination")
        |> then(&handle(ctx, "assign", &1))

      assert {:ok, wait} =
               DB.transaction(ctx.db, fn txn ->
                 Wakes.register_wait_in_txn(txn, %{
                   session_key: "holder",
                   origin: "agent:holder",
                   prompt: "continue after dependency",
                   due_at: System.system_time(:millisecond) + 60_000,
                   assignment_id: assignment.id,
                   registrant_session_key: "holder",
                   owner_user_id: "carla",
                   wait_reason: "Waiting for the exact release fact",
                   predicate: %{
                     "conditions" =>
                       [%{"fact" => "condition_fact.matches", "op" => "eq", "value" => true}] ++
                         if(@dependency_scope == :nonmatching,
                           do: [
                             %{"fact" => "assignment.state", "op" => "eq", "value" => "closed"}
                           ],
                           else: []
                         ),
                     "bindings" => %{
                       "conditionKind" => "dependency-ready",
                       "conditionScope" =>
                         if(@dependency_scope == :any, do: nil, else: assignment.id),
                       "assignmentId" => resolver.id
                     },
                     "resolverRef" => %{"kind" => "assignment", "id" => resolver.id},
                     "necessity" => "The release fact permits continuation."
                   }
                 })
               end)

      assert wait.wait_mode == "dependency"
      scheduler = terminal_notice_scheduler(ctx.db)
      ConditionFacts.file(ctx.db, scheduler, release_wake_fact(assignment.id))
      assert :ok = Wakes.fire_due(scheduler)

      if @dependency_scope == :nonmatching do
        assert Wakes.get(ctx.db, wait.wake_id).recognition_path == nil
      else
        assert Wakes.get(ctx.db, wait.wake_id).recognition_path == "success"
      end

      expected = if @dependency_scope == :nonmatching, do: 1, else: 0

      assert {:ok, [[^expected]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND origin='process:tightbeam' AND prompt LIKE 'Cannot-proceed released for %'",
                 [assignment.id]
               )

      assert {:ok, [[1]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='holder'")
    end
  end

  test "release delivers one continuation and replay adds none", ctx do
    {assignment, _blocked} = release_wake_fixture(ctx)
    scheduler = terminal_notice_scheduler(ctx.db)
    fact = ConditionFacts.file(ctx.db, scheduler, release_wake_fact(assignment.id))
    assert :ok = Wakes.fire_due(scheduler)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='holder'")

    assert {:ok, :ok} =
             DB.transaction(ctx.db, &Assignments.release_cannot_proceed_in_txn(&1, fact))

    assert :ok = Wakes.fire_matching(scheduler, fact.fact_id)
    assert :ok = Wakes.fire_due(scheduler)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='holder'")
  end

  for scope <- [:exact, :any] do
    @release_wait_scope scope
    test "release reuses holder's pending #{@release_wait_scope} fact wait", ctx do
      {assignment, _blocked} = release_wake_fixture(ctx)

      wait =
        Wakes.schedule(ctx.db, %{
          session_key: "holder",
          creator_session_key: "holder",
          origin: "agent:holder",
          prompt: "continue the blocked assignment",
          assignment_id: assignment.id,
          condition_kind: "dependency-ready",
          condition_scope: if(@release_wait_scope == :exact, do: assignment.id),
          due_at: System.system_time(:millisecond) + 60_000
        })

      scheduler = terminal_notice_scheduler(ctx.db)
      fact = ConditionFacts.file(ctx.db, scheduler, release_wake_fact(assignment.id))
      assert :ok = Wakes.fire_due(scheduler)
      assert Wakes.get(ctx.db, wait.wake_id).fired_by == "condition"

      assert {:ok, [[1]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='holder'")

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND sessionKey='holder' AND origin='process:tightbeam' AND prompt LIKE 'Cannot-proceed released for %'",
                 [assignment.id]
               )

      assert {:ok, :ok} =
               DB.transaction(ctx.db, &Assignments.release_cannot_proceed_in_txn(&1, fact))

      assert :ok = Wakes.fire_due(scheduler)

      assert {:ok, [[1]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='holder'")
    end
  end

  test "release of a retired holder's block tells the current accountable owner", ctx do
    owner = session(ctx.db, "delivery-owner", "carla")
    item = create_work_item(ctx, "released block with retired holder")

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE work_items SET deliveryOwnerSessionKey=?2 WHERE id=?1", [
               item.id,
               owner.session_key
             ])

    {assignment, _blocked} = release_wake_fixture(ctx, item.id)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET state='retired' WHERE sessionKey='holder'"
             )

    scheduler = terminal_notice_scheduler(ctx.db)
    ConditionFacts.file(ctx.db, scheduler, release_wake_fact(assignment.id))
    assert :ok = Wakes.fire_due(scheduler)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='holder'")

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='delivery-owner'")
  end

  test "release remains settled when no accountable recipient is active", ctx do
    {assignment, _blocked} = release_wake_fixture(ctx)
    assert {:ok, _} = DB.query(ctx.db, "UPDATE sessions SET state='retired'")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} =
                 DB.transaction(ctx.db, fn txn ->
                   ConditionFacts.file_in_txn(txn, release_wake_fact(assignment.id))
                 end)
      end)

    assert log =~ "missing_accountable_owner"

    assert {:ok, [["settled", "release-fact"]]} =
             DB.query(
               ctx.db,
               "SELECT state,settlementKind FROM assignment_cannot_proceed WHERE assignmentId=?1",
               [assignment.id]
             )
  end

  defp release_wake_fixture(ctx, work_item_id \\ nil) do
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, "blocked continuation", nil, work_item_id)
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "waiting for dependency")
      |> put_in([:params, :release_fact_kind], "dependency-ready")
      |> put_in([:params, :release_fact_scope], assignment.id)
      |> put_in([:params, :release_fact_principal_ref], "agent:holder")
      |> then(&handle(ctx, "attest", &1))

    {assignment, blocked}
  end

  defp release_wake_fact(assignment_id),
    do: %{kind: "dependency-ready", scope: assignment_id, origin: "agent:holder"}

  test "cannot-proceed is session-filed, idempotent, pauses one card, releases on its exact custom fact, and leaves a later waiting verdict as a completion FYI",
       ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    first =
      assign_call({:user, "carla"}, "first blocked card")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    second =
      assign_call({:session, "holder"}, "second runnable card")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    # The selector orders by openedAt, then UUID; consecutive admissions can
    # share a millisecond. Establish the older-card premise explicitly.
    first_opened_at = first.openedAt
    second_opened_at = first_opened_at + 1

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE assignments SET openedAt=?2 WHERE id=?1", [
               second.id,
               second_opened_at
             ])

    assert {:ok, [[^first_opened_at, ^second_opened_at]]} =
             DB.query(
               ctx.db,
               "SELECT a.openedAt,b.openedAt FROM assignments a,assignments b WHERE a.id=?1 AND b.id=?2",
               [first.id, second.id]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO turns
                 (seq,sessionKey,messageId,origin,prompt,status,createdAt,startedAt,endedAt)
               VALUES (1,'holder','m_prod_scope','user:carla','prod scope','delivered',?1,?1,?2)
               """,
               [second_opened_at, second_opened_at + 1]
             )

    assert %{code: "missing_reason"} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "holder"}, first.id, "cannot-proceed")
             )

    partial_release =
      attest_call({:session, "holder"}, first.id, "cannot-proceed")
      |> put_in([:params, :note], "partial release tuple")
      |> put_in([:params, :release_fact_kind], "decision_request_transition")

    assert %{code: "invalid_release_tuple"} = handle(ctx, "attest", partial_release)

    filing =
      attest_call({:session, "holder"}, first.id, "cannot-proceed")
      |> put_in([:params, :note], "waiting for the exact release fact")
      |> put_in([:params, :release_fact_kind], "decision_request_transition")
      |> put_in([:params, :release_fact_scope], first.id)
      |> put_in([:params, :release_fact_principal_ref], "agent:holder")

    filed = handle(ctx, "attest", filing)
    replay = handle(ctx, "attest", filing)

    assert %{code: "cannot_proceed_standing"} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "holder"}, first.id, "completion")
             )

    assert %{attest: %{verdictKind: "cleared"}} =
             attest_call({:session, "holder"}, first.id, "verdict")
             |> put_in([:params, :verdict_kind], "cleared")
             |> put_in(
               [:params, :note],
               "The verdict blocker cleared; the dependency remains unresolved"
             )
             |> then(&handle(ctx, "attest", &1))

    assert {:ok, [["standing"]]} =
             DB.query(
               ctx.db,
               "SELECT state FROM assignment_cannot_proceed WHERE assignmentId=?1",
               [first.id]
             )

    assert {:ok, _wrong_fact} =
             DB.transaction(ctx.db, fn txn ->
               ConditionFacts.file_in_txn(txn, %{
                 kind: "decision_request_transition",
                 scope: first.id,
                 origin: "agent:other-session"
               })
             end)

    assert %{code: "cannot_proceed_standing"} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "holder"}, first.id, "completion")
             )

    assert %{attest: %{verdictKind: "waiting", id: waiting_id}} =
             attest_call({:session, "holder"}, first.id, "verdict")
             |> put_in([:params, :verdict_kind], "waiting")
             |> put_in(
               [:params, :note],
               "The dependency remains blocked after the earlier clearance"
             )
             |> then(&handle(ctx, "attest", &1))

    assert filed.assignment.state == "open"
    assert replay.replayed
    assert replay.cannotProceed.id == filed.cannotProceed.id
    assert Assignments.attest_count(ctx.db, first.id) == 3
    assert filed.decisionRequest.assignment_id == first.id
    assert filed.decisionRequest.expecter_session_key == Org.personal_session_key("carla")

    assert {:ok, [[1, 1]]} =
             DB.query(
               ctx.db,
               """
               SELECT
                 (SELECT count(*) FROM decision_requests WHERE assignmentId=?1),
                 (SELECT count(*) FROM wakes WHERE wakeId=?2)
               """,
               [first.id, filed.decisionWake.wake_id]
             )

    conflicting = put_in(filing, [:params, :note], "a different reason")
    assert %{code: "cannot_proceed_conflict"} = handle(ctx, "attest", conflicting)

    assert %{code: "cannot_proceed_standing"} =
             Tightbeam.Escalation.return_request(
               ctx.db,
               call("return", {:session, "other-session"}, nil, %{
                 request: filed.decisionRequest.id,
                 reason: "more detail"
               })
             )

    assert %{code: "cannot_proceed_standing"} =
             Tightbeam.Escalation.withdraw(
               ctx.db,
               call("withdraw", {:session, "holder"}, nil, %{
                 request: filed.decisionRequest.id,
                 reason: "take it back"
               })
             )

    assert :ok = Tightbeam.Escalation.withdraw_for_retired(ctx.db, "holder")

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT status FROM decision_requests WHERE id=?1", [
               filed.decisionRequest.id
             ])

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM effort_checkin_generations WHERE assignmentId=?1",
               [first.id]
             )

    assert {:ok, fact} =
             DB.transaction(ctx.db, fn txn ->
               ConditionFacts.file_in_txn(txn, %{
                 kind: "decision_request_transition",
                 scope: first.id,
                 origin: "agent:holder"
               })
             end)

    assert is_integer(fact.fact_id)
    fact_id = fact.fact_id

    assert {:ok, [["settled", "release-fact", ^fact_id, "agent:holder"]]} =
             DB.query(
               ctx.db,
               "SELECT state,settlementKind,settlementFactId,settledBy FROM assignment_cannot_proceed WHERE assignmentId=?1",
               [first.id]
             )

    released_replay = handle(ctx, "attest", filing)
    assert released_replay.replayed
    assert released_replay.cannotProceed.id == filed.cannotProceed.id
    assert released_replay.cannotProceed.state == "settled"
    assert Assignments.attest_count(ctx.db, first.id) == 3

    assert {:ok, [["withdrawn", "canceled"]]} =
             DB.query(
               ctx.db,
               """
               SELECT dr.status,w.state
               FROM decision_requests dr
               JOIN wakes w ON w.wakeId=?2
               WHERE dr.id=?1
               """,
               [filed.decisionRequest.id, filed.decisionWake.wake_id]
             )

    # The released cannot-proceed does not clear the later waiting verdict: the
    # completion is recorded and states that verdict as an FYI.
    result =
      handle(ctx, "attest", attest_call({:session, "holder"}, first.id, "completion"))

    assert_completed_with_fyi(ctx, result, first.id, [
      fyi(
        "the latest state verdict on this assignment is waiting " <>
          "(#{waiting_id}) with no later cleared verdict"
      )
    ])

    assert {:ok, [["settled"]]} =
             DB.query(
               ctx.db,
               "SELECT state FROM assignment_cannot_proceed WHERE assignmentId=?1",
               [first.id]
             )
  end

  test "operator ruling refuses an open cannot-proceed request without side effects", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, "blocked card")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    filed =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "awaiting the opener")
      |> then(&handle(ctx, "attest", &1))

    request_id = filed.decisionRequest.id
    assert %{kind: "agent", status: "open", options: nil} = filed.decisionRequest

    snapshot = fn ->
      DB.query(
        ctx.db,
        """
        SELECT status, decision, rationale, ruledBy, ruledViaPrincipal, ruledViaSessionKey,
               ruledAt, rulingFactId, options,
               (SELECT COUNT(*) FROM condition_facts),
               (SELECT COUNT(*) FROM wakes),
               (SELECT COUNT(*) FROM lifecycle_events)
        FROM decision_requests WHERE id=?1
        """,
        [request_id]
      )
    end

    before = snapshot.()

    for params <- [%{decision: "resume"}, %{response: "resume the work"}] do
      ruling =
        call("operator-rule", {:user, "carla"}, nil, Map.put(params, :request, request_id))
        |> Map.put(:transport_session_key, "holder")

      assert %{code: "invalid", message: "agent requests use answer or return"} =
               Tightbeam.Escalation.operator_rule(ctx.db, ruling)

      assert snapshot.() == before
    end

    assert {:ok, [["standing"]]} =
             DB.query(
               ctx.db,
               "SELECT state FROM assignment_cannot_proceed WHERE assignmentId=?1",
               [
                 assignment.id
               ]
             )
  end

  test "blocked and waiting verdicts are stated as completion FYIs until explicitly cleared",
       ctx do
    for blocking_kind <- ["blocked", "waiting"] do
      open_with_verdict = fn subject ->
        assignment =
          assign_call({:user, "carla"}, subject)
          |> put_in([:params, :effect_kind], "coordination")
          |> then(&handle(ctx, "assign", &1))

        assert %{attest: %{verdictKind: ^blocking_kind, id: verdict_id}} =
                 attest_call({:session, "holder"}, assignment.id, "verdict")
                 |> put_in([:params, :verdict_kind], blocking_kind)
                 |> put_in([:params, :note], "The dependency is still unresolved")
                 |> then(&handle(ctx, "attest", &1))

        {assignment, verdict_id}
      end

      {standing, standing_verdict_id} =
        open_with_verdict.("#{blocking_kind} verdict completion")

      result =
        handle(ctx, "attest", attest_call({:session, "holder"}, standing.id, "completion"))

      assert_completed_with_fyi(ctx, result, standing.id, [
        fyi(
          "the latest state verdict on this assignment is #{blocking_kind} " <>
            "(#{standing_verdict_id}) with no later cleared verdict"
        )
      ])

      {cleared, _verdict_id} = open_with_verdict.("cleared #{blocking_kind} verdict completion")

      assert %{attest: %{verdictKind: "cleared"}} =
               attest_call({:session, "holder"}, cleared.id, "verdict")
               |> put_in([:params, :verdict_kind], "cleared")
               |> put_in([:params, :note], "The dependency actually cleared")
               |> then(&handle(ctx, "attest", &1))

      result =
        handle(ctx, "attest", attest_call({:session, "holder"}, cleared.id, "completion"))

      assert_completed_with_fyi(ctx, result, cleared.id, [])
    end
  end

  test "a later waiting verdict after clearance is the completion FYI, including timestamp ties",
       ctx do
    open_tied = fn subject ->
      assignment =
        assign_call({:user, "carla"}, subject)
        |> put_in([:params, :effect_kind], "coordination")
        |> then(&handle(ctx, "assign", &1))

      ids =
        for verdict_kind <- ["blocked", "cleared", "waiting"] do
          assert %{attest: %{verdictKind: ^verdict_kind, id: id}} =
                   attest_call({:session, "holder"}, assignment.id, "verdict")
                   |> put_in([:params, :verdict_kind], verdict_kind)
                   |> put_in([:params, :note], "Status record: #{verdict_kind}")
                   |> then(&handle(ctx, "attest", &1))

          {verdict_kind, id}
        end

      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE attests SET ts=100 WHERE assignmentId=?1", [
                 assignment.id
               ])

      {assignment, Map.new(ids)}
    end

    {reblocked, ids} = open_tied.("reblocked completion")

    result =
      handle(ctx, "attest", attest_call({:session, "holder"}, reblocked.id, "completion"))

    assert_completed_with_fyi(ctx, result, reblocked.id, [
      fyi(
        "the latest state verdict on this assignment is waiting " <>
          "(#{ids["waiting"]}) with no later cleared verdict"
      )
    ])

    {recleared, _ids} = open_tied.("recleared completion")

    attest_call({:session, "holder"}, recleared.id, "verdict")
    |> put_in([:params, :verdict_kind], "cleared")
    |> put_in([:params, :note], "The waiting dependency actually cleared")
    |> then(&handle(ctx, "attest", &1))

    result =
      handle(ctx, "attest", attest_call({:session, "holder"}, recleared.id, "completion"))

    assert_completed_with_fyi(ctx, result, recleared.id, [])
  end

  test "prose, unrelated verdict kinds, and another assignment do not clear a blocked verdict FYI",
       ctx do
    open_blocked = fn subject ->
      blocked_assignment =
        assign_call({:user, "carla"}, subject)
        |> put_in([:params, :effect_kind], "coordination")
        |> then(&handle(ctx, "assign", &1))

      other_assignment =
        assign_call({:user, "carla"}, "other assignment")
        |> put_in([:params, :effect_kind], "coordination")
        |> then(&handle(ctx, "assign", &1))

      assert %{attest: %{verdictKind: "blocked", id: blocked_id}} =
               attest_call({:session, "holder"}, blocked_assignment.id, "verdict")
               |> put_in([:params, :verdict_kind], "blocked")
               |> put_in([:params, :note], "A dependency is still blocked")
               |> then(&handle(ctx, "attest", &1))

      attest_call({:session, "holder"}, blocked_assignment.id, "progress")
      |> put_in([:params, :note], "The blocker is cleared; this is only prose")
      |> then(&handle(ctx, "attest", &1))

      attest_call({:session, "holder"}, blocked_assignment.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

      attest_call({:session, "holder"}, blocked_assignment.id, "verdict")
      |> put_in([:params, :verdict_kind], "work-blocked")
      |> then(&handle(ctx, "attest", &1))

      attest_call({:session, "holder"}, other_assignment.id, "verdict")
      |> put_in([:params, :verdict_kind], "cleared")
      |> put_in([:params, :note], "A different assignment cleared")
      |> then(&handle(ctx, "attest", &1))

      {blocked_assignment, blocked_id}
    end

    {blocked_assignment, blocked_id} = open_blocked.("blocked assignment")

    result =
      handle(
        ctx,
        "attest",
        attest_call({:session, "holder"}, blocked_assignment.id, "completion")
      )

    assert_completed_with_fyi(ctx, result, blocked_assignment.id, [
      fyi(
        "the latest state verdict on this assignment is blocked " <>
          "(#{blocked_id}) with no later cleared verdict"
      )
    ])

    {cleared_assignment, _blocked_id} = open_blocked.("cleared assignment")

    attest_call({:session, "holder"}, cleared_assignment.id, "verdict")
    |> put_in([:params, :verdict_kind], "cleared")
    |> put_in([:params, :note], "This assignment's blocker actually cleared")
    |> then(&handle(ctx, "attest", &1))

    result =
      handle(
        ctx,
        "attest",
        attest_call({:session, "holder"}, cleared_assignment.id, "completion")
      )

    assert_completed_with_fyi(ctx, result, cleared_assignment.id, [])
  end

  test "concurrent duplicate cannot-proceed reports create one route and one condition", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "concurrent report"))

    filing =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "one durable reason")

    results =
      [
        Task.async(fn -> handle(ctx, "attest", filing) end),
        Task.async(fn -> handle(ctx, "attest", filing) end)
      ]
      |> Task.await_many()

    assert Enum.count(results, &(&1[:replayed] == true)) == 1
    assert Enum.count(results, &Map.has_key?(&1, :attest)) == 1

    assert {:ok, [[1, 1, 1]]} =
             DB.query(
               ctx.db,
               """
               SELECT
                 (SELECT count(*) FROM attests WHERE assignmentId=?1 AND kind='cannot-proceed'),
                 (SELECT count(*) FROM assignment_cannot_proceed WHERE assignmentId=?1),
                 (SELECT count(*) FROM decision_requests WHERE assignmentId=?1)
               """,
               [assignment.id]
             )
  end

  test "holder retirement leaves a standing cannot-proceed assignment open", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "blocked at retirement"))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "the opener must decide")
      |> then(&handle(ctx, "attest", &1))

    assert {:ok, []} =
             DB.transaction(ctx.db, fn txn ->
               Assignments.interrupt_for_retire_in_txn(txn, "holder", "carla", "user:carla")
             end)

    assert {:ok, [["open", nil]]} =
             DB.query(ctx.db, "SELECT state,outcome FROM assignments WHERE id=?1", [assignment.id])

    assert {:ok, [["standing", "user:carla", "open", "pending"]]} =
             DB.query(
               ctx.db,
               """
               SELECT cp.state,cp.disposerRef,dr.status,w.state
               FROM assignment_cannot_proceed cp
               JOIN decision_requests dr ON dr.id=cp.decisionRequestId
               JOIN wakes w ON w.wakeId=cp.decisionWakeId
               WHERE cp.id=?1
               """,
               [blocked.cannotProceed.id]
             )
  end

  test "release fact winning an overlapping revoke leaves no revoke side effects", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "release race"))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "wait for release")
      |> put_in([:params, :release_fact_kind], "dependency-ready")
      |> put_in([:params, :release_fact_scope], assignment.id)
      |> put_in([:params, :release_fact_principal_ref], "user:carla")
      |> then(&handle(ctx, "attest", &1))

    parent = self()

    fact_task =
      Task.async(fn ->
        DB.transaction(ctx.db, fn txn ->
          fact =
            ConditionFacts.file_in_txn(txn, %{
              kind: "dependency-ready",
              scope: assignment.id,
              origin: "user:carla"
            })

          send(parent, {:fact_written_inside_transaction, self()})

          receive do
            :commit_fact -> fact
          end
        end)
      end)

    assert_receive {:fact_written_inside_transaction, transaction_pid}

    revoke_task =
      Task.async(fn ->
        send(parent, :revoke_started_during_fact_transaction)
        handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, assignment.id))
      end)

    assert_receive :revoke_started_during_fact_transaction
    send(transaction_pid, :commit_fact)

    assert {:ok, %{fact_id: fact_id}} = Task.await(fact_task)
    assert %{outcome: "revoked"} = Task.await(revoke_task)

    assert {:ok, [["settled", "release-fact", ^fact_id]]} =
             DB.query(
               ctx.db,
               "SELECT state,settlementKind,settlementFactId FROM assignment_cannot_proceed WHERE id=?1",
               [blocked.cannotProceed.id]
             )

    assert {:ok, [["closed", "revoked", 1]]} =
             DB.query(
               ctx.db,
               """
               SELECT state,outcome,
                 (SELECT count(*) FROM assignment_revocations WHERE assignmentId=assignments.id)
               FROM assignments WHERE id=?1
               """,
               [assignment.id]
             )
  end

  test "an accepted opener answer settles a standing cannot-proceed", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, "opener answer")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "opener answer resolves the block")
      |> then(&handle(ctx, "attest", &1))

    assert %{status: "answered", answer: "Resume the work"} =
             Tightbeam.Escalation.answer(
               ctx.db,
               call("answer", {:user, "carla"}, nil, %{
                 request: blocked.decisionRequest.id,
                 answer: "Resume the work"
               })
             )

    assert Wakes.get(ctx.db, blocked.decisionWake.wake_id).state == "canceled"

    assert {:ok, [["settled", "disposed", nil, "user:carla", "answered"]]} =
             DB.query(
               ctx.db,
               """
               SELECT cp.state,cp.settlementKind,cp.settlementFactId,cp.settledBy,dr.status
               FROM assignment_cannot_proceed cp
               JOIN decision_requests dr ON dr.id=cp.decisionRequestId
               WHERE cp.id=?1
               """,
               [blocked.cannotProceed.id]
             )

    assert %{assignment: %{state: "closed", outcome: "completed"}} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "holder"}, assignment.id, "completion")
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Cannot-proceed released for %'",
               [assignment.id]
             )
  end

  test "a session answers a standing cannot-proceed with its own attribution", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, "session answer")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "needs a decision")
      |> then(&handle(ctx, "attest", &1))

    assert %{status: "answered", answered_by: "session:holder"} =
             Tightbeam.Escalation.answer(
               ctx.db,
               call("answer", {:session, "holder"}, nil, %{
                 request: blocked.decisionRequest.id,
                 answer: "Resume the work"
               })
             )

    assert {:ok, [["answered", "settled"]]} =
             DB.query(
               ctx.db,
               """
               SELECT dr.status,cp.state
               FROM decision_requests dr
               JOIN assignment_cannot_proceed cp ON cp.decisionRequestId=dr.id
               WHERE dr.id=?1
               """,
               [blocked.decisionRequest.id]
             )

    assert Wakes.get(ctx.db, blocked.decisionWake.wake_id).state == "canceled"
  end

  test "later independent reviews settle the original pending completion with different or absent refs",
       ctx do
    session(ctx.db, "deferred-parent", "carla")
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    producer_refs = [
      %{"repo" => "testhost:/tmp/deferred-producer", "commit" => String.duplicate("a", 40)}
    ]

    different_refs = [
      %{"repo" => "testhost:/tmp/deferred-review", "commit" => String.duplicate("b", 40)}
    ]

    for {label, review_refs} <- [{"different", different_refs}, {"absent", nil}] do
      item = create_work_item(ctx, "deferred completion #{label}")

      producer =
        terminal_notice_assign_call({:session, "deferred-parent"}, "deferred #{label}", item.id)
        |> put_in([:params, :effect_kind], "code")
        |> then(&handle(ctx, "assign", &1))

      review =
        assign_call({:user, "carla"}, "deferred review #{label}", nil, item.id)
        |> put_in([:params, :reviews_assignment_id], producer.id)
        |> Map.put(:session_key, "other-session")
        |> then(&handle(ctx, "assign", &1))

      pending =
        attest_call({:session, "holder"}, producer.id, "completion")
        |> Map.put(:review_pending, true)
        |> then(&handle(ctx, "attest", &1))

      assert pending.assignment.state == "open"
      assert pending.fyi == [fyi("this code assignment has no verified verdict from its holder")]
      original_id = pending.attest.id

      assert %{attest: %{verdictKind: "verified"}} =
               attest_call({:session, "holder"}, producer.id, "verdict")
               |> put_in([:params, :verdict_kind], "verified")
               |> put_in([:params, :commit_refs], producer_refs)
               |> then(&handle(ctx, "attest", &1))

      assert {:ok, [["open", nil]]} =
               DB.query(ctx.db, "SELECT state,closingAttestId FROM assignments WHERE id=?1", [
                 producer.id
               ])

      assert %{attest: %{verdictKind: "reviewed-clean"}} =
               attest_call({:session, "other-session"}, review.id, "verdict")
               |> put_in([:params, :verdict_kind], "reviewed-clean")
               |> put_in([:params, :commit_refs], review_refs)
               |> then(&handle(ctx, "attest", &1))

      assert {:ok, [["closed", "completed", ^original_id, closed_at]]} =
               DB.query(
                 ctx.db,
                 "SELECT state,outcome,closingAttestId,closedAt FROM assignments WHERE id=?1",
                 [producer.id]
               )

      assert closed_at == pending.attest.ts
      assert read_back_fyi(ctx, producer.id, original_id) == pending.fyi

      assert {:ok, [[1]]} =
               DB.query(
                 ctx.db,
                 "SELECT count(*) FROM attests WHERE assignmentId=?1 AND kind='completion'",
                 [producer.id]
               )

      assert [notice] = Enum.filter(terminal_notices(ctx.db), &(&1.assignment_id == producer.id))
      assert notice.session_key == "deferred-parent"
      assert notice.creator_session_key == "holder"
      assert notice.due_at == pending.attest.ts
      assert notice.prompt =~ original_id
    end
  end

  test "deferred code completion still needs holder verification and independent clean review",
       ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    for {verification, reviewer} <- [
          {nil, "other-session"},
          {"verification-failed", "other-session"},
          {"verified", "holder"}
        ] do
      producer =
        handle(
          ctx,
          "assign",
          assign_call({:user, "carla"}, "missing prerequisite #{verification} #{reviewer}")
        )

      review =
        assign_call({:user, "carla"}, "prerequisite review")
        |> put_in([:params, :reviews_assignment_id], producer.id)
        |> Map.put(:session_key, reviewer)
        |> then(&handle(ctx, "assign", &1))

      pending =
        attest_call({:session, "holder"}, producer.id, "completion")
        |> Map.put(:review_pending, true)
        |> then(&handle(ctx, "attest", &1))

      assert pending.assignment.state == "open"

      if verification do
        assert %{attest: %{kind: "verdict"}} =
                 attest_call({:session, "holder"}, producer.id, "verdict")
                 |> put_in([:params, :verdict_kind], verification)
                 |> put_in([:params, :commit_refs], [
                   %{
                     "repo" => "testhost:/tmp/deferred-prerequisite",
                     "commit" => String.duplicate("a", 40)
                   }
                 ])
                 |> then(&handle(ctx, "attest", &1))
      end

      assert %{attest: %{verdictKind: "reviewed-clean"}} =
               attest_call({:session, reviewer}, review.id, "verdict")
               |> put_in([:params, :verdict_kind], "reviewed-clean")
               |> then(&handle(ctx, "attest", &1))

      assert {:ok, [["open", nil]]} =
               DB.query(ctx.db, "SELECT state,closingAttestId FROM assignments WHERE id=?1", [
                 producer.id
               ])

      assert Enum.filter(terminal_notices(ctx.db), &(&1.assignment_id == producer.id)) == []
    end
  end

  test "a clean review settles cannot-proceed after review-pending completion", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, "review-pending completion")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    review =
      assign_call({:user, "carla"}, "completion review")
      |> put_in([:params, :reviews_assignment_id], assignment.id)
      |> Map.put(:session_key, "other-session")
      |> then(&handle(ctx, "assign", &1))

    assert %{assignment: %{state: "open"}} =
             attest_call({:session, "holder"}, assignment.id, "completion")
             |> Map.put(:review_pending, true)
             |> then(&handle(ctx, "attest", &1))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "clean review closes this completion")
      |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> then(&handle(ctx, "attest", &1))

    assert {:ok, [["closed", "completed"]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome FROM assignments WHERE id=?1",
               [assignment.id]
             )

    assert Wakes.get(ctx.db, blocked.decisionWake.wake_id).state == "canceled"

    assert {:ok, [["settled", "disposed", nil, "session:other-session", "withdrawn"]]} =
             DB.query(
               ctx.db,
               """
               SELECT cp.state,cp.settlementKind,cp.settlementFactId,cp.settledBy,dr.status
               FROM assignment_cannot_proceed cp
               JOIN decision_requests dr ON dr.id=cp.decisionRequestId
               WHERE cp.id=?1
               """,
               [blocked.cannotProceed.id]
             )
  end

  for scenario <- [:active, :retired, :closed_work_item, :missing_recipient] do
    @late_review_scenario scenario
    test "late changes request respects reopening eligibility: #{scenario}", ctx do
      scenario = @late_review_scenario
      session(ctx.db, Org.personal_session_key("carla"), "carla")
      session(ctx.db, "current-owner", "carla")
      item = create_work_item(ctx, "late review")

      producer =
        assign_call({:user, "carla"}, "completed evidence", nil, item.id)
        |> put_in([:params, :effect_kind], "coordination")
        |> then(&handle(ctx, "assign", &1))

      review =
        assign_call({:user, "carla"}, "late review", nil, item.id)
        |> put_in([:params, :reviews_assignment_id], producer.id)
        |> Map.put(:session_key, "other-session")
        |> then(&handle(ctx, "assign", &1))

      first = handle(ctx, "attest", attest_call({:session, "holder"}, producer.id, "completion"))
      assert first.assignment.state == "closed"
      set_delivery_owner(ctx, item.id, "current-owner")

      case scenario do
        :active ->
          :ok

        :retired ->
          assert %{state: "retired"} = Org.retire(ctx.db, "holder", "user:carla")

        :missing_recipient ->
          assert %{state: "retired"} = Org.retire(ctx.db, "holder", "user:carla")
          assert %{state: "retired"} = Org.retire(ctx.db, "current-owner", "user:carla")

          assert %{state: "retired"} =
                   Org.retire(ctx.db, Org.personal_session_key("carla"), "user:carla")

        :closed_work_item ->
          assert {:ok, []} =
                   DB.query(ctx.db, "UPDATE work_items SET state='closed' WHERE id=?1", [item.id])
      end

      verdict_call =
        attest_call({:session, "other-session"}, review.id, "verdict")
        |> put_in([:params, :verdict_kind], "changes-requested")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{attest: %{verdictKind: "changes-requested"}} =
                   handle(ctx, "attest", verdict_call)
        end)

      if scenario == :missing_recipient do
        assert log =~ "undelivered"
        assert log =~ "missing_accountable_owner"
      end

      assert {:ok, [[verdict_id]]} =
               DB.query(
                 ctx.db,
                 "SELECT id FROM attests WHERE assignmentId=?1 AND verdictKind='changes-requested'",
                 [review.id]
               )

      assert {:ok, [["changes-requested"]]} =
               DB.query(ctx.db, "SELECT verdictKind FROM attests WHERE id=?1", [verdict_id])

      if scenario == :active do
        assert {:ok, [["open", nil, nil]]} =
                 DB.query(
                   ctx.db,
                   "SELECT state,outcome,closingAttestId FROM assignments WHERE id=?1",
                   [producer.id]
                 )

        assert {:ok, [[1]]} =
                 DB.query(
                   ctx.db,
                   "SELECT COUNT(*) FROM assignment_reopenings WHERE assignmentId=?1",
                   [producer.id]
                 )
      else
        assert {:ok, [["closed", "completed", closing_id]]} =
                 DB.query(
                   ctx.db,
                   "SELECT state,outcome,closingAttestId FROM assignments WHERE id=?1",
                   [producer.id]
                 )

        assert closing_id == first.attest.id

        assert {:ok, [[0]]} =
                 DB.query(
                   ctx.db,
                   "SELECT COUNT(*) FROM assignment_reopenings WHERE assignmentId=?1",
                   [producer.id]
                 )
      end

      assert {:ok, notices} =
               DB.query(
                 ctx.db,
                 "SELECT sessionKey,prompt FROM wakes WHERE assignmentId=?1 AND origin='remedy:completion-requires-review'",
                 [producer.id]
               )

      if scenario == :missing_recipient do
        assert notices == []
      else
        expected_recipient = if scenario == :active, do: "holder", else: "current-owner"
        assert [[^expected_recipient, prompt]] = notices
        assert prompt =~ verdict_id
        assert prompt =~ producer.id
        if scenario != :active, do: assert(prompt =~ "reassign")
      end
    end
  end

  test "a clean review does not reclose a reopened assignment with its earlier completion",
       ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    producer =
      assign_call({:user, "carla"}, "reopened producer")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    review =
      assign_call({:user, "carla"}, "producer review")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> Map.put(:session_key, "other-session")
      |> then(&handle(ctx, "assign", &1))

    first = handle(ctx, "attest", attest_call({:session, "holder"}, producer.id, "completion"))
    assert first.assignment.state == "closed"

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "carla"}, producer.id, "verify the recorded evidence")
             )

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> then(&handle(ctx, "attest", &1))

    readback = handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, producer.id))
    assert readback.state == "open"
    assert readback.outcome == nil
    assert readback.closedAt == nil
    assert readback.closingAttestId == nil
    assert [%{priorClosingAttestId: prior}] = readback.reopenings
    assert prior == first.attest.id

    second =
      attest_call({:session, "holder"}, producer.id, "completion")
      |> Map.put(:review_pending, true)
      |> then(&handle(ctx, "attest", &1))

    assert {:ok, [["closed", "completed", closing]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closingAttestId FROM assignments WHERE id=?1",
               [producer.id]
             )

    assert closing == second.attest.id
  end

  test "opener revocation settles a standing cannot-proceed and its decision request", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, "opener disposition")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "opener must dispose")
      |> then(&handle(ctx, "attest", &1))

    assert %{code: "cannot_proceed_standing"} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "holder"}, assignment.id, "completion")
             )

    assert %{outcome: "revoked"} =
             handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, assignment.id))

    assert Wakes.get(ctx.db, blocked.decisionWake.wake_id).state == "canceled"

    assert {:ok, [["settled", "disposed", "withdrawn"]]} =
             DB.query(
               ctx.db,
               """
               SELECT cp.state,cp.settlementKind,dr.status
               FROM assignment_cannot_proceed cp
               JOIN decision_requests dr ON dr.id=cp.decisionRequestId
               WHERE cp.id=?1
               """,
               [blocked.cannotProceed.id]
             )

    {:ok, [[revocation_id]]} =
      DB.query(
        ctx.db,
        "SELECT id FROM assignment_revocations WHERE assignmentId=?1",
        [assignment.id]
      )

    {:ok, [[withdrawn_reason]]} =
      DB.query(
        ctx.db,
        "SELECT withdrawnReason FROM decision_requests WHERE id=?1",
        [blocked.cannotProceed.decisionRequestId]
      )

    assert withdrawn_reason =~ "moot"
    assert withdrawn_reason =~ "revocation record #{revocation_id}"

    assert {:ok, cancellations} =
             DB.query(
               ctx.db,
               """
               SELECT requesterId,reasonKind,causalSourceKind,causalSourceId,
                      outcomeKind,dispositionKind,dispositionId
               FROM wake_cancellations WHERE wakeId=?1
               """,
               [blocked.decisionWake.wake_id]
             )

    assert cancellations == [
             [
               "tightbeam:escalation",
               "obligation_disposed",
               "decision_request",
               blocked.cannotProceed.decisionRequestId,
               "disposition",
               "decision_request_transition",
               blocked.cannotProceed.decisionRequestId
             ]
           ]
  end

  test "a settled cannot-proceed replays identically and permits a new lifecycle after reopen",
       ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, "reopened dependency")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    first_filing =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "wait for the opener to decide")

    first_block = handle(ctx, "attest", first_filing)

    assert %{outcome: "revoked"} =
             handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, assignment.id))

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "carla"}, assignment.id, "resume the dependency")
             )

    settled_replay = handle(ctx, "attest", first_filing)

    assert settled_replay.replayed
    assert settled_replay.cannotProceed.id == first_block.cannotProceed.id
    assert settled_replay.cannotProceed.state == "settled"
    assert Assignments.attest_count(ctx.db, assignment.id) == 1

    second_filing =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "the dependency is blocked for a new reason")

    second_block = handle(ctx, "attest", second_filing)

    assert %{assignment: %{state: "open"}, cannotProceed: %{state: "standing"}} = second_block
    assert second_block.cannotProceed.id != first_block.cannotProceed.id
    assert second_block.decisionRequest.id != first_block.decisionRequest.id

    third_filing = put_in(second_filing, [:params, :note], "a third reason")
    assert %{code: "cannot_proceed_conflict"} = handle(ctx, "attest", third_filing)

    assert Assignments.attest_count(ctx.db, assignment.id) == 2
  end

  test "install reconciliation disposes a closed completed hold by its completion attest", ctx do
    {assignment, blocked, closing_attest_id, closed_at} =
      stranded_completed_assignment(ctx, "stranded completed assignment")

    attests_before =
      reconciliation_rows(
        ctx.db,
        "SELECT id,kind,verdictKind,note,bySession,byUser,ts FROM attests WHERE assignmentId=?1 ORDER BY ts,id",
        [assignment.id]
      )

    assert :ok = force_closed_assignment_reconciliation(ctx)

    assert {:ok, [["closed", "completed", ^closed_at, ^closing_attest_id]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closedAt,closingAttestId FROM assignments WHERE id=?1",
               [assignment.id]
             )

    assert {:ok, [["settled", "disposed", ^closed_at, "session:holder"]]} =
             DB.query(
               ctx.db,
               "SELECT state,settlementKind,settledAt,settledBy FROM assignment_cannot_proceed WHERE id=?1",
               [blocked.cannotProceed.id]
             )

    assert {:ok, [["withdrawn", reason]]} =
             DB.query(
               ctx.db,
               "SELECT status,withdrawnReason FROM decision_requests WHERE id=?1",
               [blocked.cannotProceed.decisionRequestId]
             )

    assert reason =~ "moot"
    assert reason =~ "completion attest #{closing_attest_id}"
    assert Wakes.get(ctx.db, blocked.decisionWake.wake_id).state == "canceled"

    assert {:ok, cancellations} =
             DB.query(
               ctx.db,
               """
               SELECT requesterId,reasonKind,causalSourceKind,causalSourceId,
                      outcomeKind,dispositionKind,dispositionId
               FROM wake_cancellations WHERE wakeId=?1
               """,
               [blocked.decisionWake.wake_id]
             )

    assert cancellations == [
             [
               "tightbeam:escalation",
               "obligation_disposed",
               "decision_request",
               blocked.cannotProceed.decisionRequestId,
               "disposition",
               "decision_request_transition",
               blocked.cannotProceed.decisionRequestId
             ]
           ]

    assert {:ok, [[closing_attest_id, "completion", "holder", ^closed_at]]} =
             DB.query(
               ctx.db,
               "SELECT id,kind,bySession,ts FROM attests WHERE id=?1",
               [closing_attest_id]
             )

    assert reconciliation_rows(
             ctx.db,
             "SELECT id,kind,verdictKind,note,bySession,byUser,ts FROM attests WHERE assignmentId=?1 ORDER BY ts,id",
             [assignment.id]
           ) == attests_before

    assert {:ok, [[event_detail]]} =
             DB.query(
               ctx.db,
               "SELECT detail FROM lifecycle_events WHERE kind='decision_request_withdrawn' AND subject=?1",
               [blocked.cannotProceed.decisionRequestId]
             )

    assert event_detail =~ closing_attest_id

    assert {:ok, [[@current_shape]]} =
             DB.query(ctx.db, "SELECT shape FROM schema_stamp")
  end

  test "install reconciliation of a closed revoked hold names its actual revocation", ctx do
    {assignment, blocked, revocation_id, closed_at} =
      stranded_revoked_assignment(ctx, "stranded revoked assignment")

    attests_before =
      reconciliation_rows(
        ctx.db,
        "SELECT id,kind,verdictKind,note,bySession,byUser,ts FROM attests WHERE assignmentId=?1 ORDER BY ts,id",
        [assignment.id]
      )

    assert :ok = force_closed_assignment_reconciliation(ctx)

    assert {:ok, [["closed", "revoked", ^closed_at]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closedAt FROM assignments WHERE id=?1",
               [assignment.id]
             )

    assert {:ok, [["settled", "disposed"]]} =
             DB.query(
               ctx.db,
               "SELECT state,settlementKind FROM assignment_cannot_proceed WHERE id=?1",
               [blocked.cannotProceed.id]
             )

    assert {:ok, [["withdrawn", reason]]} =
             DB.query(
               ctx.db,
               "SELECT status,withdrawnReason FROM decision_requests WHERE id=?1",
               [blocked.cannotProceed.decisionRequestId]
             )

    assert reason =~ "moot"
    assert reason =~ "revocation record #{revocation_id}"
    assert Wakes.get(ctx.db, blocked.decisionWake.wake_id).state == "canceled"

    assert {:ok, cancellations} =
             DB.query(
               ctx.db,
               """
               SELECT requesterId,reasonKind,causalSourceKind,causalSourceId,
                      outcomeKind,dispositionKind,dispositionId
               FROM wake_cancellations WHERE wakeId=?1
               """,
               [blocked.decisionWake.wake_id]
             )

    assert cancellations == [
             [
               "tightbeam:escalation",
               "obligation_disposed",
               "decision_request",
               blocked.cannotProceed.decisionRequestId,
               "disposition",
               "decision_request_transition",
               blocked.cannotProceed.decisionRequestId
             ]
           ]

    assert reconciliation_rows(
             ctx.db,
             "SELECT id,kind,verdictKind,note,bySession,byUser,ts FROM attests WHERE assignmentId=?1 ORDER BY ts,id",
             [assignment.id]
           ) == attests_before
  end

  test "a rerun preserves the completed settlement and its history", ctx do
    {assignment, blocked, _closing_attest_id, _closed_at} =
      stranded_completed_assignment(ctx, "idempotent completed assignment")

    assert :ok = force_closed_assignment_reconciliation(ctx)

    before =
      closed_assignment_reconciliation_snapshot(ctx.db, assignment.id, blocked.cannotProceed.id)

    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)

    assert closed_assignment_reconciliation_snapshot(
             ctx.db,
             assignment.id,
             blocked.cannotProceed.id
           ) ==
             before
  end

  test "closed assignment without matching completion provenance stays as-is and is listed",
       ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, "missing close provenance")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    progress =
      attest_call({:session, "holder"}, assignment.id, "progress")
      |> put_in([:params, :note], "historical progress")
      |> then(&handle(ctx, "attest", &1))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "awaiting opener")
      |> then(&handle(ctx, "attest", &1))

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE assignments SET state='closed',outcome='completed',closedAt=?2,closedBySession='holder',closingAttestId=?3 WHERE id=?1",
        [assignment.id, progress.attest.ts, progress.attest.id]
      )

    before =
      closed_assignment_reconciliation_snapshot(ctx.db, assignment.id, blocked.cannotProceed.id)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = force_closed_assignment_reconciliation(ctx)
      end)

    assert log =~ assignment.id
    assert log =~ blocked.cannotProceed.id
    assert log =~ "missing_closing_completion_attest"

    assert closed_assignment_reconciliation_snapshot(
             ctx.db,
             assignment.id,
             blocked.cannotProceed.id
           ) ==
             before
  end

  test "opener revocation after reparenting does not depend on inactivity reminders", ctx do
    main = Org.personal_session_key("carla")
    session(ctx.db, main, "carla")
    session(ctx.db, "parent-a", "carla", %{spawned_by: main})
    session(ctx.db, "parent-b", "carla", %{spawned_by: main})
    session(ctx.db, "opener", "carla", %{spawned_by: "parent-a"})

    item = create_work_item(ctx, "Reparented opener disposition")
    set_delivery_owner(ctx, item.id, "opener")

    opener_work =
      assign_call({:user, "carla"}, "opener has continuing work", nil, item.id)
      |> Map.put(:session_key, "opener")
      |> then(&handle(ctx, "assign", &1))

    blocked_assignment =
      assign_call({:session, "opener"}, "blocked work", nil, item.id)
      |> then(&handle(ctx, "assign", &1))

    blocked =
      attest_call({:session, "holder"}, blocked_assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "awaiting the opener's disposition")
      |> then(&handle(ctx, "attest", &1))

    assert Supervision.ladder_target(ctx.db, "opener", 1) == "parent-a"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [opener_work.id]
             )

    assert {:ok, [["standing"]]} =
             DB.query(
               ctx.db,
               "SELECT state FROM assignment_cannot_proceed WHERE id=?1",
               [blocked.cannotProceed.id]
             )

    assert %{"session" => %{"currentParent" => "parent-b"}} =
             Tightbeam.SessionReparent.handle(ctx.db, %{
               principal: {:user, "carla"},
               params: %{
                 session_key: "opener",
                 parent_session_key: "parent-b",
                 assignment_id: opener_work.id,
                 idempotency_key: "reparent-after-escalation"
               }
             })

    assert %{outcome: "revoked"} =
             handle(
               ctx,
               "revoke-assignment",
               revoke_call({:session, "opener"}, blocked_assignment.id)
             )

    assert {:ok, [["open", "opener"]]} =
             DB.query(ctx.db, "SELECT state,holderKey FROM assignments WHERE id=?1", [
               opener_work.id
             ])

    assert {:ok, [["closed", "revoked", "opener"]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closedBySession FROM assignments WHERE id=?1",
               [blocked_assignment.id]
             )

    assert Wakes.get(ctx.db, blocked.decisionWake.wake_id).state == "canceled"

    assert {:ok, [["settled", "disposed", "withdrawn"]]} =
             DB.query(
               ctx.db,
               """
               SELECT cp.state,cp.settlementKind,dr.status
               FROM assignment_cannot_proceed cp
               JOIN decision_requests dr ON dr.id=cp.decisionRequestId
               WHERE cp.id=?1
               """,
               [blocked.cannotProceed.id]
             )
  end

  test "terminal user alert transfers a retired session disposer to its owner", ctx do
    assignment =
      handle(ctx, "assign", assign_call({:session, "other-session"}, "dead opener alert"))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "the opener is gone")
      |> then(&handle(ctx, "attest", &1))

    assert %{state: "retired"} = Org.retire(ctx.db, "other-session", "user:other", 1_000)

    assert {:ok, %{kind: "user-alerted", scope: "other"}} =
             DB.transaction(ctx.db, fn txn ->
               ConditionFacts.file_in_txn(txn, %{
                 kind: "user-alerted",
                 scope: "other",
                 origin: "process:tightbeam"
               })
             end)

    assert {:ok, [["user:other"]]} =
             DB.query(
               ctx.db,
               "SELECT disposerRef FROM assignment_cannot_proceed WHERE id=?1",
               [blocked.cannotProceed.id]
             )

    assert %{outcome: "revoked"} =
             handle(ctx, "revoke-assignment", revoke_call({:user, "other"}, assignment.id))
  end

  # Exercise the assignment callback and its real second-transaction row
  # recognition. Org.retire alone does not run Gateway's assignment cascade.
  defp retirement_callback(db, actor) do
    {:ok, retired} =
      DB.transaction_then(
        db,
        fn txn ->
          retired = Assignments.interrupt_for_retire_in_txn(txn, "holder", "carla", actor)
          {retired, DB.take_row_commits(txn)}
        end,
        fn txn, {retired, transitions} ->
          assert length(transitions) == length(retired)
          Wakes.row_commit_in_txn(txn, transitions)
          retired
        end
      )

    retired
  end

  @tag assignment_delta: true
  test "reopen accepts all lawful close outcomes and keeps file declarations advisory", ctx do
    surrendered = handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "surrender repair"))

    completed =
      handle(ctx, "attest", attest_call({:session, "holder"}, surrendered.id, "completion"))

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE attests SET kind='surrender',note='historical' WHERE id=?1",
               [completed.attest.id]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE assignments SET outcome='surrendered' WHERE id=?1",
               [surrendered.id]
             )

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:session, "holder"}, surrendered.id, "the surrender was premature")
             )

    revoked = handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "revocation repair"))
    _ = handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, revoked.id))

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "carla"}, revoked.id, "the revocation was mistaken")
             )

    assert {:ok, [["surrendered"], ["revoked"]]} =
             DB.query(
               ctx.db,
               "SELECT priorOutcome FROM assignment_reopenings WHERE assignmentId IN (?1,?2) ORDER BY id",
               [surrendered.id, revoked.id]
             )

    first =
      reopen_fixture_call({:user, "carla"}, "first file card")
      |> put_in([:params, :files], ["lib/tightbeam/assignments.ex"])
      |> then(&handle(ctx, "assign", &1))

    _ = handle(ctx, "attest", attest_call({:session, "holder"}, first.id, "completion"))

    second =
      reopen_fixture_call({:user, "carla"}, "second file card")
      |> put_in([:params, :files], ["lib/tightbeam/assignments.ex"])
      |> then(&handle(ctx, "assign", &1))

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "carla"}, first.id, "resume both lanes")
             )

    assert Assignments.open_assignments_touching(ctx.db, ["lib/tightbeam/assignments.ex"]) ==
             Enum.sort([first.id, second.id])
  end

  @tag assignment_delta: true
  test "reopen validates close shape and rolls back a later assignment update failure", ctx do
    malformed = handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "malformed close"))
    _ = handle(ctx, "attest", attest_call({:session, "holder"}, malformed.id, "completion"))

    assert :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=ON")

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE assignments SET closedAt=NULL WHERE id=?1", [malformed.id])

    assert :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints=OFF")

    assert_reopen_refused!(
      ctx,
      {:user, "carla"},
      malformed.id,
      "do not infer the close",
      "unexpected_assignment_shape"
    )

    rollback =
      handle(ctx, "assign", reopen_fixture_call({:user, "carla"}, "transaction rollback"))

    _ = handle(ctx, "attest", attest_call({:session, "holder"}, rollback.id, "completion"))

    before = reopen_mutation_snapshot(ctx.db, rollback.id)

    assert :ok =
             DB.execute(ctx.db, """
             CREATE TRIGGER force_reopen_update_rollback
             BEFORE UPDATE OF state ON assignments
             WHEN OLD.state='closed' AND NEW.state='open'
             BEGIN SELECT RAISE(ABORT, 'forced reopen event rollback'); END
             """)

    assert_raise Tightbeam.DB.Error, "forced reopen event rollback", fn ->
      handle(
        ctx,
        "reopen-assignment",
        reopen_call({:user, "carla"}, rollback.id, "force a later transactional failure")
      )
    end

    assert reopen_mutation_snapshot(ctx.db, rollback.id) == before
  end

  @tag assignment_delta: true
  test "process revocation does not invent user or session provenance", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "process revocation"))

    assert %{state: "closed", outcome: "revoked"} =
             handle(
               ctx,
               "revoke-assignment",
               revoke_call({:process, "automation"}, assignment.id)
             )

    assert {:ok, [["closed", nil, nil, nil]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedByUser,closedBySession,closedByProcess FROM assignments WHERE id=?1",
               [assignment.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignment_revocations WHERE assignmentId=?1",
               [assignment.id]
             )
  end

  @tag assignment_delta: true
  test "revocation requires one durable bounded reason and projects its provenance", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "reason required"))

    for params <- [
          %{assignment_id: assignment.id},
          %{assignment_id: assignment.id, reason: "   "},
          %{assignment_id: assignment.id, reason: "\t"},
          %{assignment_id: assignment.id, reason: "\u00A0"},
          %{assignment_id: assignment.id, reason: "\u3000"},
          %{assignment_id: assignment.id, reason: String.duplicate("x", 2001)},
          %{assignment_id: assignment.id, reason: 7}
        ] do
      assert %{code: code} =
               handle(
                 ctx,
                 "revoke-assignment",
                 call("revoke-assignment", {:user, "carla"}, nil, params)
               )

      assert code in ["missing_reason", "invalid_reason"]
    end

    assert %{state: "open", revocationReason: nil} =
             handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignment_revocations WHERE assignmentId = ?1",
               [
                 assignment.id
               ]
             )

    for {reason, suffix} <- [{"\t", "tab"}, {"\u00A0", "nbsp"}, {"\u3000", "ideographic"}] do
      assert {:error, _} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO assignment_revocations
                   (id, assignmentId, revokedAt, revokedByUser, revokedBySession, reason)
                 VALUES (?1, ?2, 1, 'carla', NULL, ?3)
                 """,
                 ["revocation-whitespace-#{suffix}", assignment.id, reason]
               )
    end

    revoked =
      handle(
        ctx,
        "revoke-assignment",
        call("revoke-assignment", {:user, "carla"}, nil, %{
          assignment_id: assignment.id,
          reason: "the work moved to its replacement"
        })
      )

    assert revoked.revocationReason == "the work moved to its replacement"
    assert revoked.closedByUser == "carla"

    assert %{revocationReason: "the work moved to its replacement"} =
             handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))

    assert %{
             "class" => "assignment.closed",
             "payload" => %{"revocationReason" => "the work moved to its replacement"}
           } =
             Tightbeam.Firehose.Publisher.state_notice(
               ctx.db,
               call("revoke-assignment", {:user, "carla"}, nil, %{assignment_id: assignment.id}),
               revoked
             )

    assert {:ok, [["carla", nil, closed_at, "the work moved to its replacement"]]} =
             DB.query(
               ctx.db,
               "SELECT revokedByUser, revokedBySession, revokedAt, reason FROM assignment_revocations WHERE assignmentId = ?1",
               [assignment.id]
             )

    assert closed_at == revoked.closedAt

    replayed =
      handle(
        ctx,
        "revoke-assignment",
        call("revoke-assignment", {:user, "carla"}, nil, %{
          assignment_id: assignment.id,
          reason: "the work moved to its replacement"
        })
      )

    assert replayed.id == assignment.id
    assert replayed.revocationReason == "the work moved to its replacement"

    admin_revoked = handle(ctx, "assign", assign_call({:user, "carla"}, "admin revocation"))

    assert %{closedByUser: "admin"} =
             handle(
               ctx,
               "revoke-assignment",
               revoke_call({:user, "admin"}, admin_revoked.id)
             )

    assert %{code: "assignment_closed"} =
             handle(
               ctx,
               "revoke-assignment",
               revoke_call({:user, "carla"}, admin_revoked.id)
             )

    assert %{code: "assignment_closed"} =
             handle(
               ctx,
               "revoke-assignment",
               call("revoke-assignment", {:user, "carla"}, nil, %{
                 assignment_id: assignment.id,
                 reason: "a conflicting reason"
               })
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignment_revocations WHERE assignmentId = ?1",
               [
                 assignment.id
               ]
             )
  end

  @tag assignment_delta: true
  test "revocation reason binds the current reopening and refuses immutable edits", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "generation reason"))

    first_call =
      put_in(revoke_call({:user, "carla"}, assignment.id), [:params, :reason], "first close")

    first = handle(ctx, "revoke-assignment", first_call)
    assert first.revocationReason == "first close"
    assert handle(ctx, "revoke-assignment", first_call) == first

    assert %{code: "assignment_closed"} =
             handle(ctx, "revoke-assignment", put_in(first_call, [:params, :reason], "conflict"))

    reopened =
      handle(
        ctx,
        "reopen-assignment",
        reopen_call({:user, "carla"}, assignment.id, "new generation")
      )

    assert reopened.revocationReason == nil

    second =
      handle(ctx, "revoke-assignment", put_in(first_call, [:params, :reason], "second close"))

    assert second.revocationReason == "second close"

    assert {:ok, [["first close", nil], ["second close", reopening_id]]} =
             DB.query(
               ctx.db,
               "SELECT r.reason, g.reopeningId FROM assignment_revocations r JOIN assignment_revocation_generations g ON g.revocationId=r.id WHERE r.assignmentId=?1 ORDER BY g.reopeningId",
               [assignment.id]
             )

    assert is_integer(reopening_id)

    assert {:error, _} =
             DB.query(
               ctx.db,
               "UPDATE assignment_revocations SET reason='changed' WHERE assignmentId=?1",
               [assignment.id]
             )

    assert {:error, _} =
             DB.query(
               ctx.db,
               "DELETE FROM assignment_revocation_generations WHERE assignmentId=?1",
               [assignment.id]
             )

    assert handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id)).revocationReason ==
             "second close"
  end

  @tag assignment_delta: true
  test "retirement records its actual actor and rolls back provenance with the close", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "retirement provenance"))

    retire = fn txn ->
      Assignments.interrupt_for_retire_in_txn(txn, "holder", "carla", "user:carla")
      Org.retire_in_txn(txn, "holder", "user:carla", 1_000)
    end

    assert {:error, %RuntimeError{message: "retirement rollback"}} =
             DB.transaction(ctx.db, fn txn ->
               retire.(txn)
               raise "retirement rollback"
             end)

    assert %{state: "open", revocationReason: nil} =
             handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM assignment_revocations")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignment_revocation_generations")

    assert {:ok, %{state: "retired"}} = DB.transaction(ctx.db, retire)
    closed = handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))
    assert closed.outcome == "revoked"
    assert closed.revocationReason == "holder session retired"
    assert closed.closedByUser == "carla"
    assert closed.closedBySession == nil
    assert {:ok, %{state: "retired"}} = DB.transaction(ctx.db, retire)

    assert handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id)) ==
             closed

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT count(*) FROM assignment_revocations")

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignment_revocation_generations")
  end

  @tag assignment_delta: true
  test "internal process close rolls back and survives reopening without actor substitution",
       ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "process generation"))

    close = fn txn ->
      Assignments.interrupt_for_retire_in_txn(txn, "holder", "carla", "process:tightbeam")
    end

    assert {:error, %RuntimeError{message: "process rollback"}} =
             DB.transaction(ctx.db, fn txn ->
               close.(txn)
               raise "process rollback"
             end)

    assert %{state: "open", closedByProcess: nil} =
             handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM assignment_revocations")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignment_revocation_generations")

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM assignment_interruptions")

    assert {:ok, [_]} = DB.transaction(ctx.db, close)
    closed = handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))
    assert closed.closedByUser == nil
    assert closed.closedBySession == nil
    assert closed.closedByProcess == "process:tightbeam"
    assert {:ok, []} = DB.transaction(ctx.db, close)

    assert %{state: "open", closedByProcess: nil, revocationReason: nil} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "carla"}, assignment.id, "resume")
             )

    reopened = handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, assignment.id))
    assert [audit] = reopened.reopenings
    assert audit.priorClosedByProcess == "process:tightbeam"
    assert audit.priorClosedByUser == nil
    assert audit.priorClosedBySession == nil
    assert audit.priorClosedAt == closed.closedAt

    # The old process receipt cannot authorize a close in the new generation.
    assert {:error, %DB.Error{}} =
             DB.query(
               ctx.db,
               "UPDATE assignments SET state='closed',outcome='revoked',closedAt=?2,closedByProcess='process:tightbeam' WHERE id=?1",
               [assignment.id, closed.closedAt]
             )

    next = handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, assignment.id))
    assert next.closedByUser == "carla"
    assert next.closedByProcess == nil

    assert {:ok, [[nil, "process:tightbeam"], ["carla", nil]]} =
             DB.query(
               ctx.db,
               "SELECT r.revokedByUser,r.revokedByProcess FROM assignment_revocations r JOIN assignment_revocation_generations g ON g.revocationId=r.id WHERE r.assignmentId=?1 ORDER BY g.reopeningId",
               [assignment.id]
             )
  end

  @tag assignment_delta: true
  test "schema pins every assignment consistency CHECK", %{db: db} do
    base =
      "INSERT INTO assignments (id, subject, holderKey, holderRole, holderFallback, openedByUser, openedBySession, openedAt, state, outcome, closedAt, closedByUser, closedBySession, closingAttestId) VALUES "

    invalid = [
      "('a1','x','holder',NULL,1,'carla',NULL,1,'open',NULL,NULL,NULL,NULL,NULL)",
      "('a4','x','holder',NULL,0,'carla',NULL,1,'open','revoked',NULL,NULL,NULL,NULL)",
      "('a5','x','holder',NULL,0,'carla',NULL,1,'closed',NULL,2,'carla',NULL,NULL)",
      "('a6','x','holder',NULL,0,'carla',NULL,1,'closed','revoked',NULL,'carla',NULL,NULL)",
      "('a9','x','holder',NULL,0,'carla',NULL,1,'closed','completed',2,'carla',NULL,NULL)"
    ]

    assert {:ok, [[assignment_ddl]]} =
             DB.query(
               db,
               "SELECT sql FROM sqlite_master WHERE type='table' AND name='assignments'"
             )

    # Exercise the installed table's CHECKs independently of BEFORE triggers.
    # The real assignments table and every production guard remain untouched.
    check_ddl =
      String.replace(
        assignment_ddl,
        "CREATE TABLE assignments",
        "CREATE TABLE assignment_check_probe",
        global: false
      )

    assert check_ddl != assignment_ddl
    assert :ok = DB.execute(db, check_ddl)

    check_base =
      String.replace(base, "INSERT INTO assignments", "INSERT INTO assignment_check_probe",
        global: false
      )

    Enum.each(invalid, fn values ->
      assert {:error, %DB.Error{message: message}} = DB.query(db, base <> values)

      if String.contains?(values, "'closed','revoked'"),
        do: assert(message == "revoked assignment requires revocation provenance"),
        else: assert(message =~ "CHECK constraint")

      assert {:error, %DB.Error{message: check_message}} = DB.query(db, check_base <> values)
      assert check_message =~ "CHECK constraint"
    end)

    assert {:ok, []} =
             DB.query(
               db,
               base <>
                 "('a_process','x','holder',NULL,0,NULL,NULL,1,'open',NULL,NULL,NULL,NULL,NULL)"
             )

    process_revoked =
      "('a_process_revoked','x','holder',NULL,0,NULL,NULL,1,'closed','revoked',2,NULL,NULL,NULL)"

    assert {:ok, []} = DB.query(db, check_base <> process_revoked)

    assert {:error, %DB.Error{message: "revoked assignment requires revocation provenance"}} =
             DB.query(db, base <> process_revoked)

    assert {:error, %DB.Error{}} =
             DB.query(
               db,
               "INSERT INTO attests (id, assignmentId, kind, note, bySession, ts) VALUES ('bad','missing','verdict',NULL,'holder',1)"
             )
  end

  test "assignment text limits are fixed by the specs, not application config", ctx do
    old_values =
      for key <- [:max_subject_len, :max_note_len, :max_verdict_kind_len, :max_idem_key_len],
          into: %{} do
        {key, Application.get_env(:tightbeam, key)}
      end

    on_exit(fn ->
      Enum.each(old_values, fn
        {key, nil} -> Application.delete_env(:tightbeam, key)
        {key, value} -> Application.put_env(:tightbeam, key, value)
      end)
    end)

    Application.put_env(:tightbeam, :max_subject_len, 3)
    Application.put_env(:tightbeam, :max_note_len, 3)
    Application.put_env(:tightbeam, :max_verdict_kind_len, 3)
    Application.put_env(:tightbeam, :max_idem_key_len, 3)

    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "four", "four"))
    assert assignment.subject == "four"

    progress =
      attest_call({:session, "holder"}, assignment.id, "progress")
      |> put_in([:params, :note], "four")
      |> then(&handle(ctx, "attest", &1))

    assert progress.attest.note == "four"

    verdict =
      attest_call({:user, "carla"}, assignment.id, "verdict")
      |> put_in([:params, :verdict_kind], "four")
      |> then(&handle(ctx, "attest", &1))

    assert verdict.attest.verdictKind == "four"

    assert %{code: "invalid_subject"} =
             handle(
               ctx,
               "assign",
               assign_call({:user, "carla"}, String.duplicate(" ", 2000) <> "x")
             )

    assert %{code: "invalid_note"} =
             attest_call({:session, "holder"}, assignment.id, "progress")
             |> put_in([:params, :note], String.duplicate("x", 2001))
             |> then(&handle(ctx, "attest", &1))

    assert %{code: "invalid_verdict_kind"} =
             attest_call({:user, "carla"}, assignment.id, "verdict")
             |> put_in([:params, :verdict_kind], String.duplicate("x", 65))
             |> then(&handle(ctx, "attest", &1))
  end

  test "assign validates principals, input, liveness, opener typing, and idempotent races", ctx do
    assert %{openedByUser: nil, openedBySession: nil} =
             handle(
               ctx,
               "assign",
               put_in(assign_call({:process, "cron"}), [:params, :owner_user_id], "carla")
             )

    assert %{code: "principal_required"} = handle(ctx, "assign", assign_call(nil))
    assert %{code: "invalid_subject"} = handle(ctx, "assign", assign_call({:user, "carla"}, " "))

    assert %{code: "invalid_subject"} =
             handle(ctx, "assign", assign_call({:user, "carla"}, String.duplicate("x", 2001)))

    assert %{code: "invalid_idempotency_key"} =
             handle(ctx, "assign", assign_call({:user, "carla"}, "x", " "))

    assert %{code: "invalid_idempotency_key"} =
             handle(
               ctx,
               "assign",
               assign_call({:user, "carla"}, "x", String.duplicate("k", 201))
             )

    user_opened = handle(ctx, "assign", assign_call({:user, "carla"}, "user work"))

    assert user_opened.openedByUser == "carla"
    assert user_opened.openedBySession == nil
    assert user_opened.workItemId == nil

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [user_opened.id]
             )

    session_opened = handle(ctx, "assign", assign_call({:session, "holder"}, "session work"))
    assert session_opened.openedBySession == "holder"
    assert session_opened.openedByUser == nil

    role_call =
      assign_call({:user, "carla"}, "role work")
      |> Map.merge(%{target_role: "builder", role_fallback: true})

    role_opened = handle(ctx, "assign", role_call)
    assert role_opened.holderRole == "builder"
    assert role_opened.holderFallback

    Org.retire(ctx.db, "other-session", "user:other", 1_000)

    assert %{code: "session_retired"} =
             handle(ctx, "assign", %{assign_call({:user, "carla"}) | session_key: "other-session"})

    call = assign_call({:user, "carla"}, "once", "same-key")
    tasks = for _ <- 1..2, do: Task.async(fn -> handle(ctx, "assign", call) end)
    [one, two] = Task.await_many(tasks)
    assert one.id == two.id

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE subject = 'once'")
  end

  test "session targets snapshot only one proven role and role queries use that history", ctx do
    Roles.create!(ctx.db, "builder", "carla", ctx.holder.session_key)

    role_stamped =
      handle(ctx, "assign", assign_call({:session, "holder"}, "one proven role"))

    assert role_stamped.holderKey == "holder"
    assert role_stamped.holderRole == "builder"

    Roles.create!(ctx.db, "deployer", "carla", ctx.holder.session_key)

    ambiguous =
      handle(ctx, "assign", assign_call({:session, "holder"}, "ambiguous roles"))

    assert ambiguous.holderKey == "holder"
    assert ambiguous.holderRole == nil

    role_query =
      query_call({:user, "carla"}, "open", "other-session")
      |> Map.put(:target_role, "builder")

    assert %{assignments: [%{id: stamped_id}]} = handle(ctx, "assignments", role_query)
    assert stamped_id == role_stamped.id

    assert %{assignments: session_history} =
             handle(ctx, "assignments", query_call({:user, "carla"}, "open", "holder"))

    assert Enum.map(session_history, & &1.id) |> Enum.sort() ==
             Enum.sort([role_stamped.id, ambiguous.id])
  end

  test "raw dispatch precheck and assignment mutation have no inactivity timer dependency", ctx do
    baseline = assignment_count(ctx.db)

    raw_call = assign_call({:user, "test-owner"}, "Gateway assignment")

    assert :proceed = Assignments.dispatch_precheck(ctx.db, raw_call)

    assert %{id: assignment_id} = Assignments.__handle__(ctx.db, "assign", raw_call)
    assert assignment_count(ctx.db) == baseline + 1

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [assignment_id]
             )
  end

  test "dispatch atomically opens an assignment and enqueues its brief with the card id", ctx do
    work_item =
      handle(
        ctx,
        "work-item-create",
        work_item_call("work-item-create", {:user, "carla"}, %{title: "Dispatch trace"})
      )

    assignment =
      handle(
        ctx,
        "dispatch",
        dispatch_call({:user, "carla"}, "ship it", "Please ship it.", nil, work_item.id)
      )

    assert assignment.subject == "ship it"
    assert assignment.holderKey == "holder"

    assert {:ok, [[prompt, assignment_id, job_ref]]} =
             DB.query(
               ctx.db,
               "SELECT prompt, assignmentId, jobRef FROM turns WHERE sessionKey = 'holder'"
             )

    assert prompt =~ assignment.id
    assert prompt =~ "Please ship it."
    assert assignment_id == assignment.id
    assert job_ref == work_item.id

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE id = ?1", [assignment.id])
  end

  test "unowned dispatch opens with advisory rumination and cancels its routing bracket",
       ctx do
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
    session(ctx.db, "dispatcher", "carla")

    {:appended, current_message} =
      Projection.append(ctx.db, %{
        session_key: "dispatcher",
        role: "user",
        content: "current dispatcher turn",
        sender: "session:dispatcher"
      })

    {:ok, current_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "dispatcher",
        message_id: current_message.id,
        origin: "session:dispatcher",
        prompt: "current dispatcher turn"
      })

    {:ok, current_turn} = Ledger.claim_next(ctx.db, "dispatcher", "dispatch-rumination-test")
    assert current_turn.seq == current_seq

    work_item =
      handle(
        ctx,
        "work-item-create",
        work_item_call("work-item-create", {:user, "carla"}, %{title: "Rumination rail"})
      )

    assert {:ok, [[routing_wake_id]]} =
             DB.query(
               ctx.db,
               "SELECT routingWakeId FROM work_items WHERE id = ?1",
               [work_item.id]
             )

    call =
      dispatch_call(
        {:session, "dispatcher"},
        "ship the rail",
        "Implement the ratified behavior",
        "ownerless-routing-bracket",
        work_item.id
      )

    baseline = assignment_count(ctx.db)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               """
               SELECT 1 FROM work_items AS wi
               JOIN wakes AS w ON w.wakeId = wi.routingWakeId
               WHERE wi.id = ?1 AND wi.state = 'open'
                 AND wi.deliveryOwnerSessionKey IS NULL
                 AND wi.routingWakeId IS NOT NULL
                 AND w.wakeId = wi.routingWakeId AND w.work_item_id = wi.id
                 AND w.origin = 'process:tightbeam' AND w.consumer = 'prompt'
                 AND w.sessionKey = ?2 AND w.state = 'pending'
               """,
               [work_item.id, Org.personal_session_key("carla")]
             )

    assert {:ok,
            %{
              rumination_required: true,
              work_item_id: work_item_id,
              message: message,
              id: assignment_id,
              workItemId: assignment_work_item_id,
              state: "open"
            }} = Dispatch.dispatch(ctx.db, ctx.handlers, call)

    assert work_item_id == work_item.id
    assert assignment_work_item_id == work_item.id

    assert message ==
             "Rumination is scheduled for #{work_item.id}; this dispatch opened the assignment anyway."

    assert {:ok, [[1, ^assignment_id]]} =
             DB.query(
               ctx.db,
               "SELECT count(*),MIN(id) FROM assignments WHERE subject = 'ship the rail'"
             )

    # Dispatch opened the assignment, so its owner-routing bracket is canceled;
    # the advisory rumination wake remains pending on the dispatcher.
    pending = Wakes.list_pending(ctx.db)
    wake = Enum.find(pending, & &1.rumination)
    assert wake

    refute Enum.any?(pending, fn w ->
             not w.rumination and w.work_item_id == work_item.id and
               w.session_key == Org.personal_session_key("carla")
           end)

    assert {:ok, [[nil]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id = ?1", [work_item.id])

    assert {:ok, [["canceled"]]} =
             DB.query(ctx.db, "SELECT state FROM wakes WHERE wakeId = ?1", [routing_wake_id])

    assert wake.session_key == "dispatcher"
    assert wake.creator_session_key == "dispatcher"
    assert wake.origin == "agent:dispatcher"
    assert wake.rumination
    assert wake.work_item_id == work_item.id

    assert wake.prompt ==
             "digest: Ruminate on work-item #{work_item.id} against the whole spec and its spirit. The assignment has already been dispatched: subject=ship the rail brief=Implement the ratified behavior. When you've thought it through, review the open assignment and adjust it if needed."

    assert wake.delivery_rule == NoticeBatcher.rule()

    # The same idempotency key replays the already-opened assignment while the
    # one rumination source remains pending.
    assert {:ok, %{id: ^assignment_id}} = Dispatch.dispatch(ctx.db, ctx.handlers, call)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE rumination=1 AND work_item_id=?1 AND creatorSessionKey='dispatcher' AND state='pending'",
               [work_item.id]
             )

    # A prompt delivery can reach Gateway while the dispatcher is still running.
    # It must retain this exact wake as an editable batch source, and a retry
    # with the same wake ID must not insert a second source.
    assert :queued =
             Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
               db: ctx.db,
               wake_id: wake.wake_id,
               sender: wake.origin,
               target_gate: wake
             )

    assert Wakes.rumination_exists?(ctx.db, work_item.id, "dispatcher")

    assert {:ok, :staged} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.rumination_status_in_txn(txn, work_item.id, "dispatcher")
             end)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE wakeId=?1 AND state='pending' AND firedAt IS NOT NULL",
               [wake.wake_id]
             )

    assert :queued =
             Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
               db: ctx.db,
               wake_id: wake.wake_id,
               sender: wake.origin,
               target_gate: wake
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE rumination=1 AND work_item_id=?1 AND creatorSessionKey='dispatcher'",
               [work_item.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE sessionKey='dispatcher' AND status IN ('queued','running')"
             )

    assert :ok =
             Ledger.finish(ctx.db, current_seq, "delivered", nil,
               owner_lease: current_turn.owner_lease
             )

    [carrier_id] = NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000)
    assert Wakes.rumination_exists?(ctx.db, work_item.id, "dispatcher")

    assert [%{delivery_wake_id: ^carrier_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, wake.wake_id)

    carrier = Wakes.get(ctx.db, carrier_id)

    # recover admits the ready snapshot atomically, after the running turn ends.
    # The explicit delivery below must replay that exact committed carrier.
    assert carrier.state == "fired"
    assert carrier.digest
    assert Wakes.get(ctx.db, wake.wake_id).state == "fired"

    assert {:ok, [[carrier_seq, "dispatcher", "queued", carrier_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT seq,sessionKey,status,prompt FROM turns WHERE wakeId=?1",
               [carrier_id]
             )

    assert carrier_prompt =~ wake.prompt
    assert carrier_prompt =~ wake.wake_id

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

    snapshot_tables = [
      {"turns", "seq"},
      {"messages", "id"},
      {"wakes", "wakeId"},
      {"notice_batches", "batchId"},
      {"notice_batch_members", "memberId"}
    ]

    committed_rows =
      for {table, key} <- snapshot_tables, into: %{} do
        assert {:ok, rows} = DB.query(ctx.db, "SELECT * FROM #{table} ORDER BY #{key}")
        {table, rows}
      end

    assert {:ok, {:duplicate, %{wake_id: ^carrier_id, turn_seq: ^carrier_seq}}} =
             DB.transaction(ctx.db, fn txn ->
               Gateway.deliver_prompt_in_txn(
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

    for {table, key} <- snapshot_tables do
      assert {:ok, rows} = DB.query(ctx.db, "SELECT * FROM #{table} ORDER BY #{key}")
      assert rows == Map.fetch!(committed_rows, table)
    end

    assert {:ok, :delivered} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.rumination_status_in_txn(txn, work_item.id, "dispatcher")
             end)

    # Rumination is advisory: the first dispatch already opened this assignment.
    assert {:ok, assignment} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    assert assignment.id == assignment_id
    assert assignment.workItemId == work_item.id
    assert assignment.openedBySession == "dispatcher"

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignments WHERE id = ?1 AND workItemId = ?2",
               [assignment.id, work_item.id]
             )

    assert {:ok, [[prompt]]} =
             DB.query(ctx.db, "SELECT prompt FROM turns WHERE sessionKey = 'holder'")

    assert prompt =~ assignment.id
    assert prompt =~ "Implement the ratified behavior"

    assert {:ok, replayed} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    assert replayed.id == assignment.id
    assert assignment_count(ctx.db) == baseline + 1

    set_delivery_owner(ctx, work_item.id, "holder")

    user_dispatch =
      handle(
        ctx,
        "dispatch",
        dispatch_call(
          {:user, "carla"},
          "user dispatch",
          "Dispatch immediately.",
          nil,
          work_item.id
        )
      )

    assert user_dispatch.workItemId == work_item.id

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignments WHERE id = ?1 AND workItemId = ?2",
               [user_dispatch.id, work_item.id]
             )

    unlinked =
      handle(
        ctx,
        "dispatch",
        dispatch_call({:session, "other-session"}, "unlinked", "Dispatch immediately.")
      )

    assert unlinked.subject == "unlinked"

    assigned =
      handle(
        ctx,
        "assign",
        assign_call({:session, "holder"}, "bookkeeping", nil, work_item.id)
      )

    assert assigned.workItemId == work_item.id

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignments WHERE id = ?1 AND workItemId = ?2",
               [assigned.id, work_item.id]
             )

    assignment_count_before_unrelated = assignment_count(ctx.db)

    assert %{openedBySession: "other-session"} =
             handle(
               ctx,
               "assign",
               assign_call({:session, "other-session"}, "unrelated owner", nil, work_item.id)
             )

    assert assignment_count(ctx.db) == assignment_count_before_unrelated + 1
  end

  test "ownerless staffing records FYIs regardless of caller rumination", ctx do
    work_item = create_work_item(ctx, "Foreign caller cannot gain authority by ruminating")
    baseline = assignment_count(ctx.db)

    for state <- ["pending", "fired"] do
      seed_rumination_wake(ctx, work_item.id, "other-session", state)

      for verb <- ["assign", "dispatch"] do
        call =
          dispatch_call(
            {:session, "other-session"},
            "foreign production",
            "Rumination is not authorization.",
            "ownerless-#{state}-#{verb}",
            work_item.id
          )
          |> Map.put(:verb, verb)
          |> put_in([:params, :effect_kind], "code")

        assert {:ok, %{fyi: [line]}} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
        assert line == ownerless_fyi(work_item.id)

        forged =
          Map.put(call, :__tb_ownerless_fired_rumination_precheck__, {
            :ownerless_fired_rumination,
            make_ref(),
            work_item.id,
            "other-session"
          })

        assert {:ok, %{fyi: [^line]}} = Dispatch.dispatch(ctx.db, ctx.handlers, forged)

        if state == "fired" do
          assert {:ok, %{fyi: [^line]}} = Dispatch.dispatch(ctx.db, ctx.handlers, forged)
        end
      end
    end

    assert assignment_count(ctx.db) == baseline + 4

    # Core-only authentic same-user controls remain admitted for both verbs.
    session(ctx.db, "dispatcher", "carla")

    for verb <- ["assign", "dispatch"] do
      call =
        dispatch_call(
          {:session, "dispatcher"},
          "authorized",
          "Same-user intake.",
          nil,
          work_item.id
        )
        |> Map.put(:verb, verb)
        |> put_in([:params, :effect_kind], "code")

      assert :proceed = Assignments.dispatch_precheck(ctx.db, call)
    end
  end

  test "a fired owner routing bracket permits only the first rumination deferral", ctx do
    Rules.load!(ctx.law, Map.keys(ctx.handlers))
    work_item = create_work_item(ctx, "Fired routing bracket")
    caller = "holder"

    assert {:ok, [[routing_wake_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id = ?1", [
               work_item.id
             ])

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE wakes SET state = 'fired', firedAt = ?2 WHERE wakeId = ?1",
               [routing_wake_id, System.system_time(:millisecond)]
             )

    baseline = assignment_count(ctx.db)

    assert {:ok, %{rumination_required: true, workItemId: work_item_id}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               dispatch_call(
                 {:session, caller},
                 "fired routing bracket",
                 "Ruminate before assigning.",
                 nil,
                 work_item.id
               )
             )

    assert work_item_id == work_item.id
    assert assignment_count(ctx.db) == baseline + 1
  end

  test "ownerless dispatch accepts a canceled bracket and preserves a mismatched wake", ctx do
    canceled_item = create_work_item(ctx, "Canceled routing bracket")
    mismatched_item = seed_unrouted_work_item(ctx, "Mismatched routing bracket")
    mismatched_source_item = create_work_item(ctx, "Mismatched routing source")

    assert {:ok, [[canceled_wake_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id = ?1", [
               canceled_item.id
             ])

    assert {:ok, [[mismatched_source_wake_id]]} =
             DB.query(ctx.db, "SELECT routingWakeId FROM work_items WHERE id = ?1", [
               mismatched_source_item.id
             ])

    assert {:ok, true} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.cancel_in_txn(txn, %{
                 wake_id: canceled_wake_id,
                 requester: %{kind: "process", id: "tightbeam:wake-scheduler"},
                 reason_kind: "target_unresolvable",
                 causal_source: %{kind: "scheduler_delivery", id: canceled_wake_id},
                 outcome: %{kind: "no_replacement"}
               })
             end)

    assert Wakes.get(ctx.db, canceled_wake_id).state == "canceled"

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE work_items SET routingWakeId = ?2 WHERE id = ?1",
               [mismatched_item.id, mismatched_source_wake_id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               """
               SELECT 1 FROM work_items wi JOIN wakes w ON w.wakeId=wi.routingWakeId
               WHERE wi.id=?1 AND wi.id<>w.work_item_id AND w.work_item_id=?2
                 AND w.origin='process:tightbeam' AND w.consumer='prompt'
                 AND w.state IN ('pending','fired')
               """,
               [mismatched_item.id, mismatched_source_item.id]
             )

    baseline = assignment_count(ctx.db)

    call_for = fn item ->
      dispatch_call(
        {:session, "holder"},
        "ownerless routing bracket",
        "Open ownerless staffing with an FYI.",
        nil,
        item.id
      )
    end

    assert {:ok, %{fyi: [line]}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, call_for.(canceled_item))

    assert line == ownerless_fyi(canceled_item.id)

    # An item pointing at another item's wake is malformed live state. The
    # existing typed cancellation must refuse rather than cancel that wake.
    assert_raise WorkItems.CancellationRefused, fn ->
      handle(ctx, "dispatch", call_for.(mismatched_item))
    end

    assert Wakes.get(ctx.db, mismatched_source_wake_id).state == "pending"
    assert assignment_count(ctx.db) == baseline + 1
  end

  test "ownerless dispatch records FYIs for rumination without a routing bracket", ctx do
    pending_item = seed_unrouted_work_item(ctx, "Pending rumination without bracket")
    wrong_item = seed_unrouted_work_item(ctx, "Wrong-item rumination target")
    wrong_item_source = seed_unrouted_work_item(ctx, "Wrong-item rumination source")
    wrong_caller_item = seed_unrouted_work_item(ctx, "Wrong-caller rumination")
    caller = "holder"

    _pending = seed_rumination_wake(ctx, pending_item.id, caller, "pending")
    _wrong_item = seed_rumination_wake(ctx, wrong_item_source.id, caller, "fired")
    _wrong_caller = seed_rumination_wake(ctx, wrong_caller_item.id, "other-session", "fired")

    exact_item = seed_unrouted_work_item(ctx, "Exact rumination without bracket")
    _exact_fired = seed_rumination_wake(ctx, exact_item.id, caller, "fired")

    baseline = assignment_count(ctx.db)

    for {item, subject} <- [
          {pending_item, "pending rumination"},
          {exact_item, "exact fired rumination"},
          {wrong_item, "wrong-item fired rumination"},
          {wrong_caller_item, "wrong-caller fired rumination"}
        ] do
      assert {:ok, %{fyi: [line]}} =
               Dispatch.dispatch(
                 ctx.db,
                 ctx.handlers,
                 dispatch_call(
                   {:session, caller},
                   subject,
                   "A rumination without the exact live bracket is insufficient.",
                   nil,
                   item.id
                 )
               )

      assert line == ownerless_fyi(item.id)
    end

    assert assignment_count(ctx.db) == baseline + 4
  end

  test "raw ownerless dispatch records the same FYI on replay with a forged receipt", ctx do
    work_item = seed_unrouted_work_item(ctx, "Raw unowned item")
    caller = "holder"

    call =
      dispatch_call(
        {:session, caller},
        "raw ownerless dispatch",
        "A raw item has no routing bracket.",
        "raw-ownerless-replay",
        work_item.id
      )

    baseline = assignment_count(ctx.db)

    assert {:ok, %{id: id, fyi: [line]}} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    assert line == ownerless_fyi(work_item.id)

    forged =
      Map.put(call, :__tb_ownerless_fired_rumination_precheck__, {
        :ownerless_fired_rumination,
        make_ref(),
        work_item.id,
        caller
      })

    assert {:ok, %{id: ^id, fyi: [^line]}} = Dispatch.dispatch(ctx.db, ctx.handlers, forged)
    assert handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, id)).fyi == [line]

    assert assignment_count(ctx.db) == baseline + 1
  end

  test "review and file declarations are assign-only inputs", ctx do
    reviewed = handle(ctx, "assign", assign_call({:user, "carla"}, "reviewed"))

    call =
      dispatch_call({:user, "carla"}, "dispatch", "Do the work.")
      |> put_in([:params, :reviews_assignment_id], reviewed.id)
      |> put_in([:params, :files], ["lib/ignored.ex"])
      |> Map.put(:on_work_item_change, fn _, _ -> send(self(), :work_item_change) end)

    dispatched = handle(ctx, "dispatch", call)
    assert dispatched.reviewsAssignmentId == nil
    assert Assignments.declared_files(ctx.db, dispatched.id) == []
    refute_received :work_item_change
  end

  test "dispatch rolls back the assignment when prompt enqueue fails", ctx do
    assert {:ok, _} = DB.query(ctx.db, "DROP TABLE turns")

    assert {:error, %{code: "server_error", message: message}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               dispatch_call({:user, "carla"}, "rollback", "Wake now.")
             )

    assert message =~ "no such table: turns"

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE subject = 'rollback'")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM messages WHERE content LIKE '%Wake now.%'")
  end

  test "dispatch and assign accept processes and retain missing-principal errors", ctx do
    assign_error = handle(ctx, "assign", assign_call(nil, "work"))
    dispatch_error = handle(ctx, "dispatch", dispatch_call(nil, "work", "Do work."))
    assert assign_error.code == "principal_required"
    assert dispatch_error == assign_error

    assigned =
      handle(
        ctx,
        "assign",
        put_in(
          assign_call({:process, "cron"}, "assigned work"),
          [:params, :owner_user_id],
          "carla"
        )
      )

    dispatched =
      handle(
        ctx,
        "dispatch",
        put_in(
          dispatch_call({:process, "cron"}, "dispatched work", "Do work."),
          [:params, :owner_user_id],
          "carla"
        )
      )

    for row <- [assigned, dispatched] do
      assert row.state == "open"
      assert row.openedByUser == nil
      assert row.openedBySession == nil
    end

    assert {:ok, [[prompt]]} =
             DB.query(ctx.db, "SELECT prompt FROM turns WHERE assignmentId=?1", [dispatched.id])

    assert prompt == "[from process:cron]\n\n[assignment: #{dispatched.id}]\n\nDo work."
  end

  @tag assignment_delta: true
  test "assignment-get returns the full assignment row plus reopening history or not_found",
       ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "fetch me"))

    result =
      handle(
        ctx,
        "assignment-get",
        assignment_get_call({:session, "other-session"}, assignment.id)
      )

    assert %{
             holderProd: %{
               holderSessionKey: "holder",
               state: "scheduled",
               quietSince: quiet_since,
               episodeId: episode,
               wakeId: nil,
               repeatNumber: nil
             }
           } = result

    assert quiet_since == assignment.openedAt
    assert is_binary(episode)

    assert Map.delete(result, :holderProd) ==
             assignment
             |> Map.put(:reopenings, [])
             |> Map.put(:commitRefCorrections, [])

    assert handle(
             ctx,
             "assignment-get",
             assignment_get_call({:session, "other-session"}, "asg_missing")
           ) == %{code: "not_found", message: "unknown assignment: asg_missing"}
  end

  test "work-item links validate on create but idempotent replay returns the original link",
       ctx do
    first =
      handle(
        ctx,
        "work-item-create",
        work_item_call("work-item-create", {:user, "carla"}, %{title: "First"})
      )

    second =
      handle(
        ctx,
        "work-item-create",
        work_item_call("work-item-create", {:user, "carla"}, %{title: "Second"})
      )

    set_delivery_owner(ctx, first.id, "holder")

    linked = handle(ctx, "assign", assign_call({:user, "carla"}, "linked", "work-key", first.id))

    assert linked.workItemId == first.id

    for work_item_id <- [second.id, nil, "wi_missing"] do
      replay =
        handle(ctx, "assign", assign_call({:user, "carla"}, "ignored", "work-key", work_item_id))

      assert replay.id == linked.id
      assert replay.workItemId == first.id
    end

    assert %{code: "unknown_work_item"} =
             handle(
               ctx,
               "assign",
               assign_call({:user, "carla"}, "not inserted", nil, "wi_missing")
             )

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE subject = 'not inserted'")
  end

  test "assign captures review links and immutable holder family stamps", ctx do
    reviewed = handle(ctx, "assign", assign_call({:user, "carla"}, "producer"))

    assert reviewed.reviewsAssignmentId == nil
    assert reviewed.effectKind == "code"
    assert reviewed.holderHarness == "claude"
    assert reviewed.holderProvider == "anthropic"

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE sessions SET harness = 'codex', provider = 'openai' WHERE sessionKey = 'holder'"
      )

    assert %{holderHarness: "claude", holderProvider: "anthropic"} =
             Assignments.list(ctx.db, %{state: "all"})
             |> Enum.find(&(&1.id == reviewed.id))

    review_call =
      assign_call({:user, "carla"}, "review")
      |> put_in([:params, :reviews_assignment_id], reviewed.id)
      |> put_in([:params, :effect_kind], "policy")
      |> Map.put(:session_key, "other-session")

    review = handle(ctx, "assign", review_call)
    assert review.reviewsAssignmentId == reviewed.id
    assert review.effectKind == "review"
    assert review.holderHarness == "claude"
    assert review.holderProvider == "anthropic"

    unknown =
      assign_call({:user, "carla"}, "unknown review")
      |> put_in([:params, :reviews_assignment_id], "asg_missing")

    assert %{code: "unknown_review_target"} = handle(ctx, "assign", unknown)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE subject = 'unknown review'")
  end

  test "assign and dispatch stamp valid effects while legacy rows resolve conservatively", ctx do
    effects =
      for kind <- ~w(code policy release live_mutation evidence review coordination), into: %{} do
        assignment =
          assign_call({:user, "carla"}, "#{kind} effect")
          |> put_in([:params, :effect_kind], kind)
          |> then(&handle(ctx, "assign", &1))

        assert assignment.effectKind == kind
        {kind, assignment}
      end

    evidence = effects["evidence"]

    release_call =
      dispatch_call({:user, "carla"}, "release", "ship it")
      |> put_in([:params, :effect_kind], "release")

    release = handle(ctx, "dispatch", release_call)
    assert release.effectKind == "release"

    before = assignment_count(ctx.db)

    invalid =
      assign_call({:user, "carla"}, "invalid")
      |> put_in([:params, :effect_kind], "source")

    assert %{code: "invalid_effect_kind"} = handle(ctx, "assign", invalid)
    assert assignment_count(ctx.db) == before

    review =
      assign_call({:user, "carla"}, "legacy review")
      |> put_in([:params, :reviews_assignment_id], evidence.id)
      |> Map.put(:session_key, "other-session")
      |> then(&handle(ctx, "assign", &1))

    {:ok, _} =
      DB.query(ctx.db, "DELETE FROM assignment_effects WHERE assignmentId IN (?1, ?2)", [
        evidence.id,
        review.id
      ])

    legacy = Assignments.list(ctx.db, %{state: "all"})
    assert Enum.find(legacy, &(&1.id == evidence.id)).effectKind == "code"
    assert Enum.find(legacy, &(&1.id == review.id)).effectKind == "review"
  end

  test "Proof 1: a review card on another work item is opened with an FYI naming both items",
       ctx do
    first_item = create_work_item(ctx, "Reviewed item")
    second_item = create_work_item(ctx, "Conflicting item")

    reviewed =
      handle(ctx, "assign", assign_call({:user, "carla"}, "reviewed", nil, first_item.id))

    conflict =
      assign_call({:user, "carla"}, "conflicting review", nil, second_item.id)
      |> put_in([:params, :reviews_assignment_id], reviewed.id)

    line =
      "FYI: this review card is on work item #{second_item.id}; assignment #{reviewed.id} " <>
        "it reviews is on work item #{first_item.id}; decide for yourself whether that is acceptable"

    assert %{id: review_id, workItemId: item_id, reviewsAssignmentId: reviews_id, fyi: [^line]} =
             handle(ctx, "assign", conflict)

    assert item_id == second_item.id
    assert reviews_id == reviewed.id

    assert %{fyi: [^line]} =
             handle(ctx, "assignment-get", assignment_get_call({:user, "carla"}, review_id))

    assert [line] ==
             Assignments.list(ctx.db, %{state: "all"})
             |> Enum.find(&(&1.id == review_id))
             |> Map.fetch!(:fyi)

    rest_row =
      Tightbeam.StateResources.query_assignment(ctx.db, review_id, %{principal: {:user, "carla"}})

    assert %{fyi: [^line]} = rest_row
    assert [^line] = Tightbeam.StateResources.assignment(rest_row)["fyi"]

    assert %{fyi: []} =
             Tightbeam.StateResources.query_assignment(ctx.db, reviewed.id, %{
               principal: {:user, "carla"}
             })

    # A review card on the reviewed card's own item carries no FYI.
    aligned =
      assign_call({:user, "carla"}, "aligned review", nil, first_item.id)
      |> put_in([:params, :reviews_assignment_id], reviewed.id)
      |> then(&handle(ctx, "assign", &1))

    refute Map.has_key?(aligned, :fyi)
  end

  test "Proof 2: a review of a review card is opened with an FYI and traced on the item",
       ctx do
    item = create_work_item(ctx, "Review boundary")
    reviewed = handle(ctx, "assign", assign_call({:user, "carla"}, "base", nil, item.id))

    first_review =
      assign_call({:user, "carla"}, "first review")
      |> put_in([:params, :reviews_assignment_id], reviewed.id)
      |> then(&handle(ctx, "assign", &1))

    nested_review =
      assign_call({:user, "carla"}, "second review")
      |> put_in([:params, :reviews_assignment_id], first_review.id)
      |> then(&handle(ctx, "assign", &1))

    assert first_review.workItemId == nil
    assert Assignments.resolved_work_item_id(ctx.db, first_review.id) == item.id
    refute Map.has_key?(first_review, :fyi)

    line =
      "FYI: assignment #{first_review.id} that this card reviews is itself a review card; " <>
        "decide for yourself whether that is acceptable"

    assert %{reviewsAssignmentId: reviews_id, workItemId: nil, fyi: [^line]} = nested_review
    assert reviews_id == first_review.id
    assert Assignments.resolved_work_item_id(ctx.db, nested_review.id) == item.id

    trace =
      Tightbeam.WorkItems.__handle__(ctx.db, "work-item-trace", %{
        verb: "work-item-trace",
        principal: {:user, "carla"},
        origin: "user:carla",
        session_key: nil,
        params: %{work_item_id: item.id}
      })

    traced_ids = Enum.map(trace.assignments, & &1.id)

    assert Enum.count(traced_ids, &(&1 == first_review.id)) == 1

    assert Enum.sort(traced_ids) ==
             Enum.sort([reviewed.id, first_review.id, nested_review.id])
  end

  test "Proof 3: an assignment with neither key resolves to NONE", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "unlinked"))

    assert assignment.workItemId == nil
    assert assignment.reviewsAssignmentId == nil
    assert Assignments.resolved_work_item_id(ctx.db, assignment.id) == nil
  end

  test "Proof 4: DIRECT consumers stay unchanged: revoke-loop membership is direct and client snapshots are byte-identical",
       ctx do
    item = create_work_item(ctx, "Direct lifecycle")
    set_delivery_owner(ctx, item.id, "holder")
    reviewed = handle(ctx, "assign", assign_call({:user, "carla"}, "owned", nil, item.id))

    before_get =
      handle(
        ctx,
        "work-item-get",
        work_item_call("work-item-get", {:user, "carla"}, %{work_item_id: item.id})
      )

    before_snapshot = ctx.db |> WorkState.item_detail(item.id) |> JSON.encode!()

    review =
      assign_call({:user, "carla"}, "story-only review")
      |> put_in([:params, :reviews_assignment_id], reviewed.id)
      |> then(&handle(ctx, "assign", &1))

    after_get =
      handle(
        ctx,
        "work-item-get",
        work_item_call("work-item-get", {:user, "carla"}, %{work_item_id: item.id})
      )

    assert Enum.map(after_get.assignments, & &1.id) == [reviewed.id]
    refute Enum.any?(after_get.assignments, &(&1.id == review.id))
    assert after_get == before_get
    assert ctx.db |> WorkState.item_detail(item.id) |> JSON.encode!() == before_snapshot
  end

  test "declared files stay visible and overlapping assignments all open", ctx do
    paths = ["lib/a.ex", "lib/b.ex", "lib/a.ex", "../kept", "/absolute/kept"]

    first =
      assign_call({:user, "carla"}, "files")
      |> put_in([:params, :files], paths)
      |> then(&handle(ctx, "assign", &1))

    assert Assignments.declared_files(ctx.db, first.id) ==
             Enum.sort(["lib/a.ex", "lib/b.ex", "../kept", "/absolute/kept"])

    assert Assignments.open_assignments_touching(ctx.db, ["lib/a.ex"]) == [first.id]
    assert Assignments.open_assignments_touching(ctx.db, ["lib/a.ex"], first.id) == []
    assert Assignments.open_assignments_touching(ctx.db, ["not-declared"]) == []
    assert Assignments.open_assignments_touching(ctx.db, []) == []

    overlapping =
      for {subject, declared} <- [
            {"overlap a", ["lib/a.ex"]},
            {"overlap b", ["lib/b.ex"]},
            {"overlap both", ["lib/a.ex", "lib/b.ex"]}
          ] do
        assign_call({:user, "carla"}, subject)
        |> put_in([:params, :files], declared)
        |> then(&handle(ctx, "assign", &1))
      end

    assert Enum.all?(overlapping, &is_binary(&1.id))

    assert Enum.map(overlapping, &Assignments.declared_files(ctx.db, &1.id)) == [
             ["lib/a.ex"],
             ["lib/b.ex"],
             ["lib/a.ex", "lib/b.ex"]
           ]

    touching_a = Assignments.open_assignments_touching(ctx.db, ["lib/a.ex"])

    assert Enum.sort([first.id, Enum.at(overlapping, 0).id, Enum.at(overlapping, 2).id]) ==
             touching_a

    malformed =
      assign_call({:user, "carla"}, "malformed")
      |> put_in([:params, :files], ["ok", " "])

    assert %{code: "invalid_files"} = handle(ctx, "assign", malformed)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE subject = 'malformed'")

    empty_files =
      assign_call({:user, "carla"}, "empty files")
      |> put_in([:params, :files], [])
      |> then(&handle(ctx, "assign", &1))

    no_files = handle(ctx, "assign", assign_call({:user, "carla"}, "no files"))
    assert Assignments.declared_files(ctx.db, empty_files.id) == []
    assert Assignments.declared_files(ctx.db, no_files.id) == []

    concurrent =
      for subject <- ["race one", "race two"] do
        Task.async(fn ->
          assign_call({:user, "carla"}, subject)
          |> put_in([:params, :files], ["same-race-path"])
          |> then(&handle(ctx, "assign", &1))
        end)
      end
      |> Task.await_many()

    assert Enum.all?(concurrent, &is_binary(&1.id))

    assert Enum.map(concurrent, &Assignments.declared_files(ctx.db, &1.id)) == [
             ["same-race-path"],
             ["same-race-path"]
           ]

    assert Enum.sort(Enum.map(concurrent, & &1.id)) ==
             Assignments.open_assignments_touching(ctx.db, ["same-race-path"])

    opened = marker_contents(ctx.db, "holder")

    for assignment <- [first | overlapping] ++ [empty_files, no_files | concurrent] do
      assert "[assignment opened: #{assignment.id}]" in opened
    end

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM events WHERE kind = 'denied'")
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM rail_remedy_episodes")

    completion_target =
      assign_call({:user, "carla"}, "outside-list completion")
      |> put_in([:params, :files], ["lib/a.ex"])
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    completion_call =
      attest_call({:session, "holder"}, completion_target.id, "completion")
      |> put_in([:params, :files], ["lib/b.ex"])

    completion = handle(ctx, "attest", completion_call)
    assert completion.assignment.state == "closed"
    assert completion.assignment.outcome == "completed"

    markers = marker_contents(ctx.db, "holder")
    assert "[completion filed on #{completion_target.id}]" in markers
    assert "[assignment closed: #{completion_target.id} — completed]" in markers
    refute Enum.any?(markers, &String.contains?(&1, "path denied"))
  end

  test "listing batches declared files without mixing assignments or changing filters", ctx do
    a =
      assign_call({:user, "carla"}, "files a")
      |> put_in([:params, :files], ["z.ex", "a.ex"])
      |> then(&handle(ctx, "assign", &1))

    b =
      assign_call({:user, "carla"}, "files b")
      |> put_in([:params, :files], ["b.ex"])
      |> then(&handle(ctx, "assign", &1))

    c = handle(ctx, "assign", assign_call({:user, "carla"}, "no files"))
    assignments = Assignments.list(ctx.db, %{state: "open", holder_key: "holder"})
    by_id = Map.new(assignments, &{&1.id, &1})
    assert map_size(by_id) == 3
    assert by_id[a.id].files == ["a.ex", "z.ex"]
    assert by_id[b.id].files == ["b.ex"]
    assert by_id[c.id].files == []
    assert Enum.all?(assignments, &(&1.commitRefCorrections == []))
    assert Assignments.list(ctx.db, %{state: "closed"}) == []
  end

  test "assignment readback and work-item trace project the same ordered declared files", ctx do
    paths = [
      "test/job_trace_test.exs",
      "lib/tightbeam/assignments.ex",
      "test/assignments_test.exs"
    ]

    expected = Enum.sort(paths)
    item = create_work_item(ctx, "Assignment file projection")

    assignment =
      assign_call({:user, "carla"}, "project files", nil, item.id)
      |> put_in([:params, :files], paths)
      |> then(&handle(ctx, "assign", &1))

    %{assignments: assignments} =
      handle(ctx, "assignments", query_call({:user, "carla"}, "open", "holder"))

    readback = Enum.find(assignments, &(&1.id == assignment.id))

    trace =
      Tightbeam.WorkItems.__handle__(ctx.db, "work-item-trace", %{
        verb: "work-item-trace",
        principal: {:user, "carla"},
        origin: "user:carla",
        session_key: nil,
        params: %{work_item_id: item.id}
      })

    traced = Enum.find(trace.assignments, &(&1.id == assignment.id))

    assert readback.files == expected
    assert Assignments.declared_files(ctx.db, assignment.id) == expected
    assert traced.files == expected
  end

  test "verdict attests freeze provenance and project inert producer history columns", ctx do
    assignment =
      assign_call({:user, "carla"}, "verdict stamps")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    ordinary =
      handle(ctx, "attest", %{
        attest_call({:session, "holder"}, assignment.id, "verdict")
        | params: %{assignment_id: assignment.id, kind: "verdict", verdict_kind: "reviewed-clean"}
      })

    assert ordinary.attest.byHarness == "claude"
    assert ordinary.attest.byProvider == "anthropic"
    # The producer columns are read-only history: nothing writes them anymore,
    # and the projection keeps carrying them as nil on every new row.
    assert ordinary.attest.producer == nil
    assert ordinary.attest.producerCommand == nil

    user_verdict =
      handle(ctx, "attest", %{
        attest_call({:user, "carla"}, assignment.id, "verdict")
        | params: %{assignment_id: assignment.id, kind: "verdict", verdict_kind: "user-ruling"}
      })

    assert user_verdict.attest.byHarness == nil
    assert user_verdict.attest.byProvider == nil

    rows = Assignments.list_attests(ctx.db, assignment.id)
    assert Enum.find(rows, &(&1.id == ordinary.attest.id)).byHarness == "claude"
    assert Enum.all?(rows, &(&1.producer == nil and &1.producerCommand == nil))

    closed = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))
    assert closed.assignment.state == "closed"
  end

  test "commissioned review authors enforce the full review-link predicate", ctx do
    third = session(ctx.db, "third-session", "other", %{harness: "codex", provider: "openai"})
    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "producer assignment"))

    valid_review =
      assign_call({:user, "carla"}, "valid review")
      |> Map.put(:session_key, third.session_key)
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    valid =
      attest_call({:session, third.session_key}, valid_review.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    wrong_producer = handle(ctx, "assign", assign_call({:user, "carla"}, "other producer"))

    wrong_review =
      assign_call({:user, "carla"}, "wrong-link review")
      |> Map.put(:session_key, third.session_key)
      |> put_in([:params, :reviews_assignment_id], wrong_producer.id)
      |> then(&handle(ctx, "assign", &1))

    _wrong_link_verdict =
      attest_call({:session, third.session_key}, wrong_review.id, "verdict")
      |> put_in([:params, :verdict_kind], "wrong-link")
      |> then(&handle(ctx, "attest", &1))

    direct =
      attest_call({:session, third.session_key}, producer.id, "verdict")
      |> put_in([:params, :verdict_kind], "direct-does-not-count")

    _ = handle(ctx, "attest", direct)

    third_party =
      attest_call({:session, "other-session"}, valid_review.id, "verdict")
      |> put_in([:params, :verdict_kind], "third-party")

    assert %{code: "not_holder"} = handle(ctx, "attest", third_party)

    user =
      attest_call({:user, "carla"}, valid_review.id, "verdict")
      |> put_in([:params, :verdict_kind], "user-verdict")

    assert %{code: "not_holder"} = handle(ctx, "attest", user)

    self_commissioned =
      assign_call({:session, "holder"}, "self commissioned")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    self_verdict =
      attest_call({:session, "other-session"}, self_commissioned.id, "verdict")
      |> put_in([:params, :verdict_kind], "self-commissioned")

    _ = handle(ctx, "attest", self_verdict)

    assert Assignments.commissioned_review_authors(ctx.db, producer.id, "holder") == [
             %{
               verdict_kind: valid.attest.verdictKind,
               by_harness: "codex",
               by_provider: "openai"
             },
             %{
               verdict_kind: "self-commissioned",
               by_harness: "claude",
               by_provider: "anthropic"
             }
           ]
  end

  test "linked review verdicts require the holder before syntax validation", ctx do
    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "guard producer"))

    review =
      assign_call({:user, "carla"}, "guard review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    for verdict_kind <- ["reviewed-clean", "changes-requested"] do
      result =
        attest_call({:session, "other-session"}, review.id, "verdict")
        |> put_in([:params, :verdict_kind], verdict_kind)
        |> then(&handle(ctx, "attest", &1))

      assert result.attest.verdictKind == verdict_kind
      assert result.attest.bySession == "other-session"
      assert result.attest.byUser == nil
    end

    for {principal, verdict_kind} <- [
          {{:session, "holder"}, "reviewed-clean"},
          {{:session, "holder"}, "changes-requested"},
          {{:user, "carla"}, "reviewed-clean"},
          {{:user, "carla"}, "Bad"}
        ] do
      denied =
        attest_call(principal, review.id, "verdict")
        |> put_in([:params, :verdict_kind], verdict_kind)

      assert %{code: "not_holder"} = handle(ctx, "attest", denied)
    end

    assert review.id
           |> then(&Assignments.list_attests(ctx.db, &1))
           |> Enum.map(& &1.verdictKind)
           |> Enum.sort() == ["changes-requested", "reviewed-clean"]

    malformed =
      attest_call({:session, "other-session"}, review.id, "verdict")
      |> put_in([:params, :verdict_kind], "Bad")

    assert %{code: "invalid_verdict_kind"} = handle(ctx, "attest", malformed)

    _ =
      attest_call({:session, "other-session"}, review.id, "completion")
      |> then(&handle(ctx, "attest", &1))

    assert %{code: "assignment_closed"} = handle(ctx, "attest", malformed)
  end

  test "qualifying review verdict follows the latest independent round across terminal state",
       ctx do
    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "qualifying producer"))

    review =
      assign_call({:user, "carla"}, "qualifying review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == []

    assert %{code: "not_holder"} =
             attest_call({:session, "holder"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "third-party")
             |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == []

    _ =
      attest_call({:session, "other-session"}, review.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == [
             "reviewed-clean"
           ]

    _ =
      attest_call({:session, "other-session"}, review.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == [
             "reviewed-clean"
           ]

    _ =
      attest_call({:session, "other-session"}, review.id, "verdict")
      |> put_in([:params, :verdict_kind], "changes-requested")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == []

    second_review =
      assign_call({:user, "carla"}, "second qualifying review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    _ =
      attest_call({:session, "other-session"}, second_review.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == [
             "reviewed-clean"
           ]

    _ =
      attest_call({:session, "other-session"}, review.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == [
             "reviewed-clean"
           ]

    _ =
      attest_call({:session, "other-session"}, second_review.id, "completion")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == [
             "reviewed-clean"
           ]

    revoked_review =
      assign_call({:user, "carla"}, "revoked qualifying review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    _ =
      attest_call({:session, "other-session"}, revoked_review.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    _ = handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, revoked_review.id))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == [
             "reviewed-clean"
           ]

    blocking_review =
      assign_call({:user, "carla"}, "blocking latest review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    _ =
      attest_call({:session, "other-session"}, blocking_review.id, "verdict")
      |> put_in([:params, :verdict_kind], "changes-requested")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == []
  end

  test "qualifying review verdict uses creation order when review rounds share a timestamp",
       ctx do
    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "tied review producer"))

    assert {:ok, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignments
                 (id, subject, holderKey, holderFallback, openedByUser, openedAt,
                  reviewsAssignmentId, holderHarness, holderProvider)
               VALUES
                 ('zzzz_older_review', 'older review', 'other-session', 0, 'carla', 42,
                  ?1, 'claude', 'anthropic'),
                 ('aaaa_newer_review', 'newer review', 'other-session', 0, 'carla', 42,
                  ?1, 'claude', 'anthropic')
               """,
               [producer.id]
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO attests
                 (id, assignmentId, kind, verdictKind, bySession, byHarness, byProvider, ts)
               VALUES
                 ('older_clean', 'zzzz_older_review', 'verdict', 'reviewed-clean',
                  'other-session', 'claude', 'anthropic', 42),
                 ('newer_changes', 'aaaa_newer_review', 'verdict', 'changes-requested',
                  'other-session', 'claude', 'anthropic', 42)
               """
             )

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == []
  end

  test "a later revoked verdictless review cannot displace holder-reviewed-clean", ctx do
    producer =
      assign_call({:user, "carla"}, "Surf Ace producer")
      |> put_in([:params, :effect_kind], "policy")
      |> then(&handle(ctx, "assign", &1))

    clean_review =
      assign_call({:user, "carla"}, "independent clean review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    _ =
      attest_call({:session, "other-session"}, clean_review.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    _ =
      handle(
        ctx,
        "attest",
        attest_call({:session, "other-session"}, clean_review.id, "completion")
      )

    verdictless_review =
      assign_call({:user, "carla"}, "later verdictless review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    _ =
      handle(
        ctx,
        "revoke-assignment",
        revoke_call({:user, "carla"}, verdictless_review.id)
      )

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == [
             "reviewed-clean"
           ]

    completed =
      handle(ctx, "attest", attest_call({:session, "holder"}, producer.id, "completion"))

    assert completed.assignment.state == "closed"
    assert completed.assignment.outcome == "completed"
  end

  test "the exact newest holder verdict row still controls review and independence", ctx do
    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "verdict ordering"))

    older =
      assign_call({:user, "carla"}, "older review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    newer =
      assign_call({:user, "carla"}, "newer self-held review")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    _ =
      attest_call({:session, "other-session"}, older.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    _ =
      attest_call({:session, "holder"}, newer.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == []

    _ =
      attest_call({:session, "other-session"}, older.id, "verdict")
      |> put_in([:params, :verdict_kind], "changes-requested")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == []

    _ =
      attest_call({:session, "other-session"}, older.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(ctx.db, producer.id, "holder") == [
             "reviewed-clean"
           ]
  end

  test "prefixed idempotency scopes disjoint equal user and session strings", ctx do
    user = handle(ctx, "assign", assign_call({:user, "holder"}, "user", "collision"))
    session = handle(ctx, "assign", assign_call({:session, "holder"}, "session", "collision"))
    refute user.id == session.id

    assert {:ok, [["session:holder"], ["user:holder"]]} =
             DB.query(
               ctx.db,
               "SELECT ownerUserId FROM wire_idempotency WHERE operation = 'assign' ORDER BY ownerUserId"
             )
  end

  test "attest lifecycle, principals other than the holder, and terminal race are atomic",
       ctx do
    assignment =
      assign_call({:session, "holder"}, "work")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    # Automation and users record progress too; the row names who filed it.
    process_progress =
      handle(ctx, "attest", attest_call({:process, "cron"}, assignment.id, "progress"))

    assert %{kind: "progress", bySession: nil, byUser: nil} = process_progress.attest
    assert process_progress.assignment.state == "open"

    assert %{code: "principal_required"} =
             handle(ctx, "attest", attest_call(nil, assignment.id, "progress"))

    user_progress =
      handle(ctx, "attest", attest_call({:user, "carla"}, assignment.id, "progress"))

    assert %{kind: "progress", bySession: nil, byUser: "carla"} = user_progress.attest

    third_party_progress =
      handle(
        ctx,
        "attest",
        attest_call({:session, "other-session"}, assignment.id, "progress")
      )

    assert third_party_progress.attest.kind == "progress"
    assert third_party_progress.attest.bySession == "other-session"
    assert third_party_progress.assignment.state == "open"

    assert %{code: "missing_verdict_kind"} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "other-session"}, assignment.id, "verdict")
             )

    assert %{code: "invalid_kind"} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "other-session"}, assignment.id, "bogus")
             )

    assert %{code: "invalid_kind"} =
             handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "bogus"))

    assert %{code: "missing_verdict_kind"} =
             handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "verdict"))

    assert %{code: "invalid_note"} =
             handle(ctx, "attest", %{
               attest_call({:session, "holder"}, assignment.id, "progress")
               | params: %{assignment_id: assignment.id, kind: "progress", note: " "}
             })

    assert %{code: "unknown_assignment"} =
             handle(ctx, "attest", attest_call({:session, "holder"}, "missing", "progress"))

    progress = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "progress"))
    assert progress.assignment.state == "open"
    assert progress.attest.kind == "progress"

    completed =
      handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "completion"))

    assert completed.assignment.state == "closed"
    assert completed.assignment.outcome == "completed"
    assert completed.assignment.closingAttestId == completed.attest.id

    race =
      assign_call({:session, "holder"}, "race")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    complete =
      Task.async(fn ->
        handle(ctx, "attest", attest_call({:session, "holder"}, race.id, "completion"))
      end)

    revoke =
      Task.async(fn ->
        handle(ctx, "revoke-assignment", revoke_call({:session, "holder"}, race.id))
      end)

    results = Task.await_many([complete, revoke])
    assert Enum.count(results, &(&1[:code] == "assignment_closed")) == 1
    winner = Enum.find(results, &(&1[:code] != "assignment_closed"))
    assert winner

    assert {:ok, [[count]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM attests WHERE assignmentId = ?1 AND kind = 'completion'",
               [race.id]
             )

    assert count in [0, 1]
    assert (winner[:attest] && count == 1) || (!winner[:attest] && count == 0)

    open = handle(ctx, "assign", assign_call({:session, "holder"}, "cannot surrender"))

    assert %{code: "invalid_kind"} =
             handle(ctx, "attest", attest_call({:session, "holder"}, open.id, "surrender"))

    assert handle(ctx, "assignment-get", assignment_get_call({:session, "holder"}, open.id)).state ==
             "open"
  end

  test "work lifecycle markers land in the actor transcript with exact event text", ctx do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    completed =
      assign_call({:user, "carla"}, "completed markers")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    progress_note = "Started the focused review.\nThe receipt stays readable."

    progress =
      attest_call({:session, "holder"}, completed.id, "progress")
      |> put_in([:params, :note], progress_note)
      |> then(&handle(ctx, "attest", &1))

    verdict_call =
      attest_call({:session, "holder"}, completed.id, "verdict")
      |> put_in([:params, :verdict_kind], "reviewed-clean")
      |> put_in([:params, :note], "The review found no blockers.")

    verdict = handle(ctx, "attest", verdict_call)

    marker_count_before_user_verdict = length(marker_contents(ctx.db, "holder"))

    user_verdict_call =
      attest_call({:user, "carla"}, completed.id, "verdict")
      |> put_in([:params, :verdict_kind], "user-ruling")

    user_verdict = handle(ctx, "attest", user_verdict_call)

    assert length(marker_contents(ctx.db, "holder")) == marker_count_before_user_verdict

    completion_note = String.duplicate("c", 130)

    completion =
      attest_call({:session, "holder"}, completed.id, "completion")
      |> put_in([:params, :note], completion_note)
      |> then(&handle(ctx, "attest", &1))

    paused = handle(ctx, "assign", assign_call({:user, "carla"}, "cannot-proceed markers"))

    cannot_proceed =
      attest_call({:session, "holder"}, paused.id, "cannot-proceed")
      |> put_in([:params, :note], "needs input")
      |> then(&handle(ctx, "attest", &1))

    revoked = handle(ctx, "assign", assign_call({:user, "carla"}, "revoke markers"))
    revocation = handle(ctx, "revoke-assignment", revoke_call({:user, "carla"}, revoked.id))

    assert marker_contents(ctx.db, "holder") == [
             "[assignment opened: #{completed.id}]",
             "[progress filed on #{completed.id}: Started the focused review. The receipt stays readable.]",
             "[verdict filed: reviewed-clean on #{completed.id}: The review found no blockers.]",
             "[completion filed on #{completed.id}: #{String.duplicate("c", 119)}…]",
             "[assignment closed: #{completed.id} — completed]",
             "[assignment opened: #{paused.id}]",
             "[cannot-proceed filed on #{paused.id}: needs input]",
             "[assignment opened: #{revoked.id}]",
             "[assignment revoked: #{revoked.id}]"
           ]

    assert progress.attest.kind == "progress"
    assert verdict.attest.verdictKind == "reviewed-clean"
    assert user_verdict.attest.byUser == "carla"
    assert completion.assignment.outcome == "completed"
    assert completion.assignment.closingAttestId == completion.attest.id
    assert cannot_proceed.assignment.state == "open"
    assert revocation.outcome == "revoked"
    assert revocation.closingAttestId == nil

    assert Enum.all?(Projection.list_after(ctx.db, "holder", nil, 100), fn marker ->
             marker.role == "assistant" and marker.sender == "process:tightbeam"
           end)
  end

  test "a marker insert failure does not fail the underlying attest", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "marker failure"))
    :ok = DB.execute(ctx.db, "DROP TABLE messages")

    result = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "progress"))

    assert result.assignment.id == assignment.id
    assert result.attest.kind == "progress"
    assert Assignments.attest_count(ctx.db, assignment.id) == 1
  end

  test "revoke permits typed principals, denies process and missing principals, and creates no attest",
       ctx do
    for {principal, opener} <- [
          {{:user, "admin"}, {:user, "carla"}},
          {{:user, "carla"}, {:user, "carla"}},
          {{:user, "other"}, {:user, "carla"}},
          {{:session, "holder"}, {:session, "holder"}}
        ] do
      assignment = handle(ctx, "assign", assign_call(opener, inspect(principal)))
      revoked = handle(ctx, "revoke-assignment", revoke_call(principal, assignment.id))
      assert revoked.outcome == "revoked"
      assert revoked.closingAttestId == nil
    end

    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "deny"))

    assert %{outcome: "revoked", closedByUser: nil, closedBySession: nil} =
             handle(ctx, "revoke-assignment", revoke_call({:process, "x"}, assignment.id))

    assert %{code: "principal_required"} =
             handle(ctx, "revoke-assignment", revoke_call(nil, assignment.id))

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM attests")
  end

  test "query filters, deterministic ordering, role-resolved holder input, and open_count", ctx do
    a =
      assign_call({:user, "carla"}, "a")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    b = handle(ctx, "assign", assign_call({:user, "carla"}, "b"))
    _ = handle(ctx, "attest", attest_call({:session, "holder"}, a.id, "completion"))
    {:ok, _} = DB.query(ctx.db, "UPDATE assignments SET openedAt = 99")

    assert Assignments.open_count(ctx.db, "holder") == 1

    assert Enum.map(Assignments.list(ctx.db, %{state: "all"}), & &1.id) ==
             Enum.sort([a.id, b.id], :desc)

    assert Enum.map(Assignments.list(ctx.db, %{state: "open", holder_key: "holder"}), & &1.id) ==
             [b.id]

    assert %{assignments: [_]} =
             handle(ctx, "assignments", query_call({:user, "carla"}, "open", "holder"))

    assert %{code: "invalid_state_filter"} =
             handle(ctx, "assignments", query_call({:user, "carla"}, "bad", nil))

    assert %{code: "invalid_state_filter"} =
             handle(ctx, "assignments", query_call({:process, "x"}, "bad", nil))

    assert %{code: "principal_required"} =
             handle(ctx, "assignments", query_call(nil, "open", nil))
  end

  test "each accepted verb emits one event and a real statute denies assign", ctx do
    assignment = dispatch!(ctx, assign_call({:session, "holder"}, "events"))
    dispatch!(ctx, attest_call({:session, "holder"}, assignment.id, "progress"))
    dispatch!(ctx, query_call({:session, "holder"}, "open", nil))
    dispatch!(ctx, revoke_call({:session, "holder"}, assignment.id))

    assert {:ok, [[4]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM events WHERE kind = 'verb' AND verb IN ('assign','attest','assignments','revoke-assignment')"
             )

    base = Path.join(System.tmp_dir!(), "assignment-rules-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "identity/rules"))

    File.write!(Path.join(base, "identity/rules/deny.toml"), """
    [[rule]]
    archetypes = ["*"]
    name = "deny-assign"
    verb = "assign"
    text = "assign denied"
    [[rule.deny_when]]
    fact = "caller.origin_class"
    op = "eq"
    value = "agent"
    """)

    on_exit(fn -> File.rm_rf!(base) end)
    Rules.load!(base, Map.keys(ctx.handlers))

    assert {:error, %{code: "rule_denied"}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, assign_call({:session, "holder"}, "denied"))
  end

  test "verdict emits one verb event", ctx do
    assert {:ok, [[before_verdict]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM events WHERE kind = 'verb' AND verb = 'attest'"
             )

    verdict_assignment = dispatch!(ctx, assign_call({:session, "holder"}, "verdict event"))

    verdict_call =
      attest_call({:user, "carla"}, verdict_assignment.id, "verdict")
      |> put_in([:params, :verdict_kind], "tests-passed")

    assert {:ok, %{attest: verdict}} = Dispatch.dispatch(ctx.db, ctx.handlers, verdict_call)

    assert verdict.verdictKind == "tests-passed"

    assert {:ok, [[after_verdict]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM events WHERE kind = 'verb' AND verb = 'attest'"
             )

    assert after_verdict == before_verdict + 1
  end

  test "code completion states missing verification or review as FYIs and allows additional reviewed refs",
       ctx do
    parent = self()
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    producer_refs = [
      %{"repo" => "testhost:/tmp/producer-checkout", "commit" => String.duplicate("a", 40)}
    ]

    completion_refs = [
      %{"repo" => "testhost:/tmp/completion-checkout", "commit" => String.duplicate("B", 40)}
    ]

    canonical_completion_refs = [
      %{"repo" => "testhost:/tmp/completion-checkout", "commit" => String.duplicate("b", 40)}
    ]

    review_refs = [
      %{"repo" => "testhost:/tmp/reviewer-checkout", "commit" => String.duplicate("A", 40)},
      %{
        "repo" => "testhost:/tmp/second-reviewer-checkout",
        "commit" => String.duplicate("c", 40)
      },
      %{"repo" => "testhost:/tmp/third-reviewer-checkout", "commit" => String.duplicate("d", 40)}
    ]

    reviewed_producer = fn subject ->
      producer = handle(ctx, "assign", assign_call({:user, "carla"}, subject))

      review =
        assign_call({:user, "carla"}, "evidence review")
        |> Map.put(:session_key, "other-session")
        |> put_in([:params, :reviews_assignment_id], producer.id)
        |> then(&handle(ctx, "assign", &1))

      assert %{attest: %{verdictKind: "reviewed-clean"}} =
               attest_call({:session, "other-session"}, review.id, "verdict")
               |> put_in([:params, :verdict_kind], "reviewed-clean")
               |> put_in([:params, :commit_refs], review_refs)
               |> then(&handle(ctx, "attest", &1))

      producer
    end

    # Without a holder verification the completion is recorded and says so.
    unverified = reviewed_producer.("unverified evidence producer")

    result =
      attest_call({:session, "holder"}, unverified.id, "completion")
      |> put_in([:params, :commit_refs], completion_refs)
      |> then(&handle(ctx, "attest", &1))

    assert_completed_with_fyi(ctx, result, unverified.id, [
      fyi("this code assignment has no verified verdict from its holder")
    ])

    producer = reviewed_producer.("evidence producer")

    completion =
      attest_call({:session, "holder"}, producer.id, "completion")
      |> put_in([:params, :commit_refs], completion_refs)

    artifact_only_verification =
      attest_call({:session, "holder"}, producer.id, "verdict")
      |> put_in([:params, :verdict_kind], "verified")
      |> put_in([:params, :artifact_id], "art_code_report")
      |> put_in([:params, :content_sha256], String.duplicate("a", 64))

    # The missing commit refs alone would be an FYI; citing an artifact that
    # was never recorded still refuses, and nothing is written.
    assert %{
             code: "invalid_revision_binding",
             message:
               "expected an artifact produced by this assignment for holder verification, " <>
                 "or by the assignment reviewed by this review card"
           } = handle(ctx, "attest", artifact_only_verification)

    assert Assignments.attest_count(ctx.db, producer.id) == 0

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_verification_commit_refs(ctx.db, producer.id, "holder") ==
             producer_refs

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      send(parent, :completion_commit_ref_lookup)
      {"", 0}
    end)

    assert ["reviewed-clean"] ==
             Assignments.qualifying_review_verdict_kinds(
               ctx.db,
               producer.id,
               "holder",
               producer_refs
             )

    assert ["reviewed-clean"] ==
             Assignments.qualifying_review_verdict_kinds(
               ctx.db,
               producer.id,
               "holder",
               canonical_completion_refs
             )

    assert {:ok,
            %{
              attest: %{kind: "completion", commitRefs: ^canonical_completion_refs},
              assignment: %{outcome: "completed"}
            } = covered} = Dispatch.dispatch(ctx.db, ctx.handlers, completion)

    refute Map.has_key?(covered, :fyi)
    refute Map.has_key?(covered.attest, :fyi)
    refute_received :completion_commit_ref_lookup

    unreviewed = handle(ctx, "assign", assign_call({:user, "carla"}, "unreviewed producer"))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, unreviewed.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    result =
      handle(ctx, "attest", attest_call({:session, "holder"}, unreviewed.id, "completion"))

    assert_completed_with_fyi(ctx, result, unreviewed.id, [
      fyi("this code assignment has no review conclusion")
    ])
  end

  test "same-item independent unlinked review can qualify code completion", ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    rules_base =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-assignment-review-#{System.unique_integer([:positive])}"
      )

    rules_dir = Path.join(rules_base, "identity/rules")
    File.mkdir_p!(rules_dir)

    completion_rules =
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
      |> String.split("\n# Posture gate", parts: 2)
      |> hd()

    File.write!(Path.join(rules_dir, "engineering.toml"), completion_rules)
    Rules.load!(rules_base, Map.keys(ctx.handlers))
    on_exit(fn -> File.rm_rf!(rules_base) end)

    qualified_coder =
      session(ctx.db, "qualified-coder", "carla", %{archetype: "agentic-engineering.coder"})

    work_item = create_work_item(ctx, "unlinked review completion")
    other_work_item = create_work_item(ctx, "unrelated review work")
    commit = String.duplicate("a", 40)
    producer_refs = [%{"repo" => "testhost:/tmp/producer", "commit" => commit}]
    review_refs = [%{"repo" => "testhost:/tmp/reviewer", "commit" => commit}]

    producer =
      assign_call({:user, "carla"}, "producer", nil, work_item.id)
      |> Map.put(:session_key, qualified_coder.session_key)
      |> put_in([:params, :effect_kind], "code")
      |> then(&handle(ctx, "assign", &1))

    unrelated_review =
      assign_call({:user, "carla"}, "unrelated review", nil, other_work_item.id)
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :effect_kind], "review")
      |> then(&handle(ctx, "assign", &1))

    assert unrelated_review.reviewsAssignmentId == nil

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, unrelated_review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], review_refs)
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, qualified_coder.session_key}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(
             ctx.db,
             producer.id,
             qualified_coder.session_key,
             producer_refs
           ) == []

    assert {:deny, %{rule: "completion-requires-review"}} =
             Rules.evaluate(
               ctx.db,
               attest_call({:session, qualified_coder.session_key}, producer.id, "completion")
             )

    review =
      assign_call({:user, "carla"}, "same-item review", nil, work_item.id)
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :effect_kind], "review")
      |> then(&handle(ctx, "assign", &1))

    assert review.reviewsAssignmentId == nil

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], review_refs)
             |> then(&handle(ctx, "attest", &1))

    assert Assignments.qualifying_review_verdict_kinds(
             ctx.db,
             producer.id,
             qualified_coder.session_key,
             producer_refs
           ) == [
             "reviewed-clean"
           ]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{assignment: %{state: "closed", outcome: "completed"}}} =
                 Dispatch.dispatch(
                   ctx.db,
                   ctx.handlers,
                   attest_call({:session, qualified_coder.session_key}, producer.id, "completion")
                 )
      end)

    assert log =~ "completion_review_missing_link accepted"
  end

  test "linked review conclusions take precedence over later unlinked same-item reviews", ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    rules_base =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-linked-review-precedence-#{System.unique_integer([:positive])}"
      )

    rules_dir = Path.join(rules_base, "identity/rules")
    File.mkdir_p!(rules_dir)

    completion_rules =
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
      |> String.split("\n# Posture gate", parts: 2)
      |> hd()

    File.write!(Path.join(rules_dir, "engineering.toml"), completion_rules)
    Rules.load!(rules_base, Map.keys(ctx.handlers))
    on_exit(fn -> File.rm_rf!(rules_base) end)

    work_item = create_work_item(ctx, "linked review remains authoritative")
    commit_a = String.duplicate("a", 40)
    commit_b = String.duplicate("b", 40)
    producer_refs = [%{"repo" => "testhost:/tmp/producer", "commit" => commit_a}]
    matching_review_refs = [%{"repo" => "testhost:/tmp/linked-review", "commit" => commit_a}]
    other_review_refs = [%{"repo" => "testhost:/tmp/unlinked-review", "commit" => commit_b}]

    producer =
      assign_call({:user, "carla"}, "linked producer", nil, work_item.id)
      |> put_in([:params, :effect_kind], "code")
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    linked_clean =
      assign_call({:user, "carla"}, "linked clean review", nil, work_item.id)
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :effect_kind], "review")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert linked_clean.reviewsAssignmentId == producer.id

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, linked_clean.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], matching_review_refs)
             |> then(&handle(ctx, "attest", &1))

    unlinked_changes =
      assign_call({:user, "carla"}, "later unlinked changes request", nil, work_item.id)
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :effect_kind], "review")
      |> then(&handle(ctx, "assign", &1))

    assert unlinked_changes.reviewsAssignmentId == nil

    assert %{attest: %{verdictKind: "changes-requested"}} =
             attest_call({:session, "other-session"}, unlinked_changes.id, "verdict")
             |> put_in([:params, :verdict_kind], "changes-requested")
             |> put_in([:params, :commit_refs], matching_review_refs)
             |> then(&handle(ctx, "attest", &1))

    assert ["reviewed-clean"] ==
             Assignments.qualifying_review_verdict_kinds(
               ctx.db,
               producer.id,
               "holder",
               producer_refs
             )

    completion_call = attest_call({:session, "holder"}, producer.id, "completion")
    assert :ok = Rules.evaluate(ctx.db, completion_call)

    unlinked_other_clean =
      assign_call({:user, "carla"}, "later unlinked clean review", nil, work_item.id)
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :effect_kind], "review")
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, unlinked_other_clean.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], other_review_refs)
             |> then(&handle(ctx, "attest", &1))

    assert ["reviewed-clean"] ==
             Assignments.qualifying_review_verdict_kinds(
               ctx.db,
               producer.id,
               "holder",
               producer_refs
             )

    assert :ok = Rules.evaluate(ctx.db, completion_call)

    completion_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{assignment: %{state: "closed", outcome: "completed"}}} =
                 Dispatch.dispatch(ctx.db, ctx.handlers, completion_call)
      end)

    refute completion_log =~ "completion_review_missing_link accepted"
  end

  test "code completion FYI names uncovered verified producer commits", ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    producer_refs = [
      %{"repo" => "testhost:/tmp/producer-checkout", "commit" => String.duplicate("a", 40)}
    ]

    review_refs = [
      %{"repo" => "testhost:/tmp/reviewer-checkout", "commit" => String.duplicate("b", 40)},
      %{"repo" => "testhost:/tmp/extra-review-checkout", "commit" => String.duplicate("c", 40)}
    ]

    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "uncovered producer"))

    review =
      assign_call({:user, "carla"}, "uncovering review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], review_refs)
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    result =
      handle(ctx, "attest", attest_call({:session, "holder"}, producer.id, "completion"))

    assert_completed_with_fyi(ctx, result, producer.id, [
      fyi(
        "the latest independent clean review does not list verified commit " <>
          String.duplicate("a", 40)
      )
    ])

    refute Enum.any?(result.fyi, &(&1 =~ String.duplicate("b", 40)))
    refute Enum.any?(result.fyi, &(&1 =~ String.duplicate("c", 40)))
  end

  test "a user records commit-ref evidence and completes reviewed code for its holder", ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    refs = [
      %{"repo" => "testhost:/tmp/user-evidence", "commit" => String.duplicate("a", 40)}
    ]

    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "user-completed producer"))

    # A user's verification is recorded under the user; it is not the holder's.
    assert %{attest: %{verdictKind: "verified", byUser: "carla", bySession: nil}} =
             attest_call({:user, "carla"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], refs)
             |> then(&handle(ctx, "attest", &1))

    review =
      assign_call({:user, "carla"}, "user-completed review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], refs)
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], refs)
             |> then(&handle(ctx, "attest", &1))

    completion =
      attest_call({:user, "carla"}, producer.id, "completion")
      |> put_in([:params, :commit_refs], refs)

    assert %{attest: %{kind: "completion", byUser: "carla", bySession: nil}, assignment: closed} =
             handle(ctx, "attest", completion)

    assert %{state: "closed", outcome: "completed", closedByUser: "carla", closedBySession: nil} =
             closed
  end

  test "automation completes an assignment and the closed row can be reopened", ctx do
    assignment =
      assign_call({:user, "carla"}, "automation-completed")
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{kind: "completion", bySession: nil, byUser: nil}, assignment: closed} =
             handle(ctx, "attest", attest_call({:process, "ci"}, assignment.id, "completion"))

    assert %{
             state: "closed",
             outcome: "completed",
             closedByUser: nil,
             closedBySession: nil,
             closedByProcess: nil
           } = closed

    assert %{state: "open"} =
             handle(
               ctx,
               "reopen-assignment",
               reopen_call({:user, "carla"}, assignment.id, "more to do")
             )
  end

  test "review attest accepts the canonical remote and ref commit shape", ctx do
    producer =
      assign_call({:user, "carla"}, "canonical commit evidence")
      |> then(&handle(ctx, "assign", &1))

    review =
      assign_call({:user, "carla"}, "canonical commit review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    refs = [
      %{
        "repo" => "testhost:/tmp/canonical-evidence",
        "remote" => "git@example.invalid:repo.git",
        "ref" => "refs/heads/main",
        "commit" => String.duplicate("A", 40)
      }
    ]

    assert %{attest: %{commitRefs: [stored]}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], refs)
             |> then(&handle(ctx, "attest", &1))

    assert stored == Map.put(hd(refs), "commit", String.duplicate("a", 40))
  end

  test "a later review retraction before code completion is stated as a completion FYI", ctx do
    producer_refs = [
      %{"repo" => "testhost:/tmp/o2-result", "commit" => String.duplicate("a", 40)}
    ]

    completion_refs = [
      %{"repo" => "testhost:/tmp/completion-result", "commit" => String.duplicate("b", 40)}
    ]

    review_refs = [
      %{"repo" => "testhost:/tmp/reviewer-result", "commit" => String.duplicate("b", 40)}
    ]

    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "retraction producer"))

    review =
      assign_call({:user, "carla"}, "retraction review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], review_refs)
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "changes-requested"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "changes-requested")
             |> put_in([:params, :commit_refs], review_refs)
             |> then(&handle(ctx, "attest", &1))

    completion =
      attest_call({:session, "holder"}, producer.id, "completion")
      |> put_in([:params, :commit_refs], completion_refs)

    result = handle(ctx, "attest", completion)

    assert_completed_with_fyi(ctx, result, producer.id, [
      fyi(
        "the latest review conclusion on this assignment is changes-requested " <>
          "from other-session, not an independent reviewed-clean"
      )
    ])

    assert %{state: "closed", closingAttestId: closing_attest_id} =
             handle(
               ctx,
               "assignment-get",
               assignment_get_call({:session, "holder"}, producer.id)
             )

    assert closing_attest_id == result.attest.id
  end

  test "code completion accepts the same commit from different checkout paths", ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    commit = String.duplicate("a", 40)
    producer_refs = [%{"repo" => "testhost:/tmp/producer-checkout", "commit" => commit}]
    review_refs = [%{"repo" => "testhost:/tmp/reviewer-checkout", "commit" => commit}]

    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "same-commit producer"))

    review =
      assign_call({:user, "carla"}, "same-commit review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], review_refs)
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    completion =
      attest_call({:session, "holder"}, producer.id, "completion")
      |> put_in([:params, :commit_refs], producer_refs)

    assert %{attest: %{kind: "completion"}, assignment: %{outcome: "completed"}} =
             handle(ctx, "attest", completion)
  end

  test "code completion states a clean review without the producer commit ref as an FYI", ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    candidate_commit = String.duplicate("a", 40)

    candidate_refs = [
      %{"repo" => "testhost:/tmp/producer-checkout", "commit" => candidate_commit}
    ]

    producer =
      handle(ctx, "assign", assign_call({:user, "other"}, "missing review refs producer"))

    review =
      assign_call({:user, "other"}, "missing review refs review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], candidate_refs)
             |> then(&handle(ctx, "attest", &1))

    completion =
      attest_call({:session, "holder"}, producer.id, "completion")
      |> put_in([:params, :commit_refs], candidate_refs)

    assert ["reviewed-clean"] ==
             Assignments.qualifying_review_verdict_kinds(
               ctx.db,
               producer.id,
               "holder",
               candidate_refs
             )

    result = handle(ctx, "attest", completion)

    assert_completed_with_fyi(ctx, result, producer.id, [
      fyi("the latest independent clean review does not list verified commit #{candidate_commit}")
    ])
  end

  test "code completion uses a verified correction on the closed clean review", ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    commit = String.duplicate("a", 40)
    producer_refs = [%{"repo" => "testhost:/tmp/producer", "commit" => commit}]

    correction_refs = [
      %{
        "repo" => "testhost:/tmp/reviewer",
        "remote" => "origin",
        "ref" => "refs/heads/main",
        "commit" => commit,
        "verifiedRefCommit" => commit
      }
    ]

    # An unverified correction does not cover the verified commit, so the
    # completion states it as an FYI; a verified one covers it and adds none.
    for verified? <- [false, true] do
      work_item = create_work_item(ctx, "verified review correction completion #{verified?}")

      producer =
        assign_call({:user, "carla"}, "producer", nil, work_item.id)
        |> put_in([:params, :effect_kind], "code")
        |> then(&handle(ctx, "assign", &1))

      review =
        assign_call({:user, "carla"}, "review", nil, work_item.id)
        |> Map.put(:session_key, "other-session")
        |> put_in([:params, :effect_kind], "review")
        |> put_in([:params, :reviews_assignment_id], producer.id)
        |> then(&handle(ctx, "assign", &1))

      assert %{attest: %{verdictKind: "reviewed-clean"}} =
               attest_call({:session, "other-session"}, review.id, "verdict")
               |> put_in([:params, :verdict_kind], "reviewed-clean")
               |> then(&handle(ctx, "attest", &1))

      assert %{attest: %{kind: "completion"}, assignment: %{state: "closed"}} =
               handle(
                 ctx,
                 "attest",
                 attest_call({:session, "other-session"}, review.id, "completion")
               )

      assert %{attest: %{verdictKind: "verified"}} =
               attest_call({:session, "holder"}, producer.id, "verdict")
               |> put_in([:params, :verdict_kind], "verified")
               |> put_in([:params, :commit_refs], producer_refs)
               |> then(&handle(ctx, "attest", &1))

      artifact_id = "art_review_correction_#{System.unique_integer([:positive])}"
      correction_id = "crc_review_correction_#{System.unique_integer([:positive])}"
      created_at = System.system_time(:millisecond)
      verified_at = if verified?, do: created_at + 1

      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO artifacts
                   (artifactId, kind, title, createdBySession, workItemId,
                    producedByAssignmentId, originPath, contentSha256, state, createdAt, updatedAt)
                 VALUES (?1, 'report', 'review evidence', 'other-session', ?2,
                         ?3, '/tmp/review-evidence.md', ?4, 'in-workspace', ?5, ?5)
                 """,
                 [artifact_id, work_item.id, review.id, String.duplicate("b", 64), created_at]
               )

      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO assignment_commit_ref_corrections
                   (id, assignmentId, commitRefs, reason, evidenceArtifactId,
                    actorKind, actorRef, cause, idempotencyKey, requestFingerprint,
                    verifiedAt, createdAt)
                 VALUES (?1, ?2, ?3, 'verified review coverage', ?4, 'session',
                         'other-session', 'historical_canonical_commitref_correction',
                         ?5, ?6, ?7, ?8)
                 """,
                 [
                   correction_id,
                   review.id,
                   JSON.encode!(correction_refs),
                   artifact_id,
                   correction_id,
                   String.duplicate("c", 64),
                   verified_at,
                   created_at
                 ]
               )

      result = handle(ctx, "attest", attest_call({:session, "holder"}, producer.id, "completion"))

      expected_fyi =
        if verified?,
          do: [],
          else: [
            fyi("the latest independent clean review does not list verified commit #{commit}")
          ]

      assert_completed_with_fyi(ctx, result, producer.id, expected_fyi)

      assert {:ok, [[nil, "reviewed-clean"]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT commitRefs,verdictKind
                 FROM attests
                 WHERE assignmentId=?1 AND kind='verdict'
                 """,
                 [review.id]
               )

      assert {:ok, [correction_row]} =
               DB.query(
                 ctx.db,
                 "SELECT id,commitRefs,verifiedAt,actorRef " <>
                   "FROM assignment_commit_ref_corrections WHERE id=?1",
                 [correction_id]
               )

      assert correction_row == [
               correction_id,
               JSON.encode!(correction_refs),
               verified_at,
               "other-session"
             ]
    end
  end

  test "code completion ignores a verified correction authored by the producer", ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    work_item = create_work_item(ctx, "producer correction cannot supply review coverage")
    commit = String.duplicate("a", 40)
    producer_refs = [%{"repo" => "testhost:/tmp/producer", "commit" => commit}]

    producer =
      assign_call({:user, "carla"}, "producer", nil, work_item.id)
      |> put_in([:params, :effect_kind], "code")
      |> then(&handle(ctx, "assign", &1))

    review =
      assign_call({:user, "carla"}, "review", nil, work_item.id)
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :effect_kind], "review")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{kind: "completion"}, assignment: %{state: "closed"}} =
             handle(
               ctx,
               "attest",
               attest_call({:session, "other-session"}, review.id, "completion")
             )

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    artifact_id = "art_producer_correction_#{System.unique_integer([:positive])}"
    correction_id = "crc_producer_correction_#{System.unique_integer([:positive])}"
    created_at = System.system_time(:millisecond)
    verified_at = created_at + 1

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO artifacts
                 (artifactId, kind, title, createdBySession, workItemId,
                  producedByAssignmentId, originPath, contentSha256, state, createdAt, updatedAt)
               VALUES (?1, 'report', 'review evidence', 'other-session', ?2,
                       ?3, '/tmp/review-evidence.md', ?4, 'in-workspace', ?5, ?5)
               """,
               [artifact_id, work_item.id, review.id, String.duplicate("b", 64), created_at]
             )

    correction_refs = [
      %{
        "repo" => "testhost:/tmp/producer",
        "remote" => "origin",
        "ref" => "refs/heads/main",
        "commit" => commit,
        "verifiedRefCommit" => commit
      }
    ]

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignment_commit_ref_corrections
                 (id, assignmentId, commitRefs, reason, evidenceArtifactId,
                  actorKind, actorRef, cause, idempotencyKey, requestFingerprint,
                  verifiedAt, createdAt)
               VALUES (?1, ?2, ?3, 'verified review coverage', ?4, 'session',
                       ?5, 'historical_canonical_commitref_correction', ?6, ?7, ?8, ?9)
               """,
               [
                 correction_id,
                 review.id,
                 JSON.encode!(correction_refs),
                 artifact_id,
                 producer.holderKey,
                 correction_id,
                 String.duplicate("c", 64),
                 verified_at,
                 created_at
               ]
             )

    completion = attest_call({:session, "holder"}, producer.id, "completion")

    result = handle(ctx, "attest", completion)

    assert_completed_with_fyi(ctx, result, producer.id, [
      fyi("the latest independent clean review does not list verified commit #{commit}")
    ])

    assert {:ok, [[nil, "reviewed-clean"]]} =
             DB.query(
               ctx.db,
               "SELECT commitRefs,verdictKind FROM attests WHERE assignmentId=?1 AND kind='verdict'",
               [review.id]
             )

    assert {:ok, [correction_row]} =
             DB.query(
               ctx.db,
               "SELECT id,commitRefs,verifiedAt,actorKind,actorRef " <>
                 "FROM assignment_commit_ref_corrections WHERE id=?1",
               [correction_id]
             )

    assert correction_row == [
             correction_id,
             JSON.encode!(correction_refs),
             verified_at,
             "session",
             producer.holderKey
           ]
  end

  test "code completion states a linked clean review recorded for a different commit as an FYI",
       ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    candidate_commit = String.duplicate("a", 40)
    review_commit = String.duplicate("b", 40)
    producer_refs = [%{"repo" => "testhost:/tmp/producer-checkout", "commit" => candidate_commit}]

    review_refs = [%{"repo" => "testhost:/tmp/reviewer-checkout", "commit" => review_commit}]

    producer = handle(ctx, "assign", assign_call({:user, "carla"}, "different-commit producer"))

    review =
      assign_call({:user, "carla"}, "different-commit review")
      |> Map.put(:session_key, "other-session")
      |> put_in([:params, :reviews_assignment_id], producer.id)
      |> then(&handle(ctx, "assign", &1))

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             attest_call({:session, "other-session"}, review.id, "verdict")
             |> put_in([:params, :verdict_kind], "reviewed-clean")
             |> put_in([:params, :commit_refs], review_refs)
             |> then(&handle(ctx, "attest", &1))

    assert %{attest: %{verdictKind: "verified"}} =
             attest_call({:session, "holder"}, producer.id, "verdict")
             |> put_in([:params, :verdict_kind], "verified")
             |> put_in([:params, :commit_refs], producer_refs)
             |> then(&handle(ctx, "attest", &1))

    completion =
      attest_call({:session, "holder"}, producer.id, "completion")
      |> put_in([:params, :commit_refs], producer_refs)

    assert ["reviewed-clean"] ==
             Assignments.qualifying_review_verdict_kinds(
               ctx.db,
               producer.id,
               "holder",
               producer_refs
             )

    result = handle(ctx, "attest", completion)

    assert_completed_with_fyi(ctx, result, producer.id, [
      fyi("the latest independent clean review does not list verified commit #{candidate_commit}")
    ])

    refute Enum.any?(result.fyi, &(&1 =~ review_commit))
  end

  test "attests returns every kind in timestamp and id order", ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "all attests"))

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO attests
          (id, assignmentId, kind, verdictKind, note, bySession, byUser, ts)
        VALUES
          ('att_progress', ?1, 'progress', NULL, NULL, 'holder', NULL, 30),
          ('att_completion', ?1, 'completion', NULL, NULL, 'holder', NULL, 20),
          ('att_surrender', ?1, 'surrender', NULL, NULL, 'holder', NULL, 20),
          ('att_verdict', ?1, 'verdict', 'reviewed-clean', NULL, NULL, 'carla', 10)
        """,
        [assignment.id]
      )

    assert %{attests: attests} =
             handle(
               ctx,
               "attests",
               call("attests", {:user, "carla"}, nil, %{assignment_id: assignment.id})
             )

    assert Enum.map(attests, &{&1.kind, &1.ts, &1.id}) == [
             {"verdict", 10, "att_verdict"},
             {"completion", 20, "att_completion"},
             {"surrender", 20, "att_surrender"},
             {"progress", 30, "att_progress"}
           ]
  end

  test "attest records without probing and check-attest checks only its files", ctx do
    item = create_work_item(ctx, "file check")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "files", nil, item.id))

    for {id, producer, origin, state, home} <- [
          {"art_attached", nil, "lab1:/files/attached", "in-workspace", nil},
          {"art_present", assignment.id, "lab1:/files/present", "in-workspace", nil},
          {"art_missing", assignment.id, "lab1:/files/missing", "in-workspace", nil},
          {"art_unreachable", assignment.id, "lab1:/files/unreachable", "in-workspace", nil},
          {"art_disappeared_host", assignment.id, "missinghost:/files/unknown", "in-workspace",
           nil},
          {"art_archived", assignment.id, "lab1:/files/old", "archived", "/files/archive"},
          {"art_unrelated", nil, "lab1:/files/unrelated", "in-workspace", nil}
        ] do
      seed_file_artifact(ctx.db, item.id, id, producer, origin, state, home)
    end

    parent = self()

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: Application.fetch_env!(:tightbeam, :base_dir),
        sh: fn _ ->
          send(parent, :attest_probe)
          {"", 0}
        end,
        file_stat: fn path ->
          send(parent, {:checked, path})

          case path do
            "/files/missing" -> {:error, :enoent}
            "/files/unreachable" -> {:error, :eacces}
            _ -> {:ok, %{}}
          end
        end
      })

    attested =
      attest_call({:session, "holder"}, assignment.id, "progress")
      |> then(&handlers["attest"].(&1))

    assert attested.attest.kind == "progress"
    refute Map.has_key?(attested, :referents)
    refute_received :attest_probe
    refute_received {:checked, _}

    # Only verdict attests can carry an attached artifact. Seed that existing
    # record shape so the check exercises both file sources.
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO attests
          (id, assignmentId, kind, verdictKind, byUser, artifactId, contentSha256, ts)
        VALUES ('att_with_artifact', ?1, 'verdict', 'user-ruling', 'carla',
                'art_attached', ?2, 2)
        """,
        [assignment.id, String.duplicate("a", 64)]
      )

    assert {:ok, result} =
             Dispatch.dispatch(
               ctx.db,
               handlers,
               call("check-attest", {:session, "holder"}, nil, %{attest_id: "att_with_artifact"})
             )

    assert Enum.map(result.files, &{&1.artifactId, &1.status, &1[:error]}) == [
             {"art_archived", "present", nil},
             {"art_attached", "present", nil},
             {"art_disappeared_host", "could_not_access", "unknown host: missinghost"},
             {"art_missing", "absent", nil},
             {"art_present", "present", nil},
             {"art_unreachable", "could_not_access", "eacces"}
           ]

    assert result.summary ==
             "absent: lab1:/files/missing; could not access: missinghost:/files/unknown, lab1:/files/unreachable"

    assert_received {:checked, "/files/archive"}
    refute_received {:checked, "/files/old"}
    refute_received {:checked, "/files/unrelated"}
    refute_received :attest_probe
  end

  test "a blocked requested file check does not block another attest", ctx do
    item = create_work_item(ctx, "blocked check")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "files", nil, item.id))
    seed_file_artifact(ctx.db, item.id, "art_blocked", assignment.id, "lab1:/files/blocked")
    first = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "progress"))
    parent = self()

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: Application.fetch_env!(:tightbeam, :base_dir),
        file_stat: fn _path ->
          send(parent, {:check_entered, self()})

          receive do
            :release_check -> {:ok, %{}}
          end
        end
      })

    check =
      Task.async(fn ->
        Dispatch.dispatch(
          ctx.db,
          handlers,
          call("check-attest", {:session, "holder"}, nil, %{attest_id: first.attest.id})
        )
      end)

    assert_receive {:check_entered, check_pid}, 5_000
    assert check_pid == check.pid

    another =
      Task.async(fn ->
        handlers["attest"].(attest_call({:session, "holder"}, assignment.id, "progress"))
      end)

    assert %{attest: %{kind: "progress"}} = Task.await(another, 10_000)
    send(check.pid, :release_check)

    assert {:ok, %{files: [%{status: "present"}], summary: "All 1 files are present on disk."}} =
             Task.await(check, 10_000)
  end

  test "check-attest reports real local file presence and disappearance", ctx do
    item = create_work_item(ctx, "local file")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "files", nil, item.id))
    path = Path.join(Application.fetch_env!(:tightbeam, :base_dir), "checked-file")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "recorded bytes")

    seed_file_artifact(
      ctx.db,
      item.id,
      "art_local",
      assignment.id,
      "#{Tightbeam.Placement.local_host_name()}:#{path}"
    )

    attested = handle(ctx, "attest", attest_call({:session, "holder"}, assignment.id, "progress"))

    check = fn ->
      Gateway.handlers(%{db: ctx.db, base_dir: Application.fetch_env!(:tightbeam, :base_dir)})[
        "check-attest"
      ].(%{params: %{attest_id: attested.attest.id}})
    end

    assert %{files: [%{status: "present"}], summary: "All 1 files are present on disk."} =
             check.()

    File.rm!(path)
    assert %{files: [%{status: "absent"}]} = check.()
  end

  test "filing an attest or artifact that cites paths never checks them", ctx do
    item = create_work_item(ctx, "paths in filing")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "files", nil, item.id))

    register_hosts(ctx.db, %{
      "lab2" => %{ssh: "unreachable.invalid", base_dir: "/b", cli_bin: nil}
    })

    parent = self()

    # Any stat would block forever here, so a filing that waited on one would
    # never return.
    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: Application.fetch_env!(:tightbeam, :base_dir),
        sh: fn command ->
          send(parent, {:probe, command})
          receive do: (:never -> {"", 0})
        end,
        file_stat: fn path ->
          send(parent, {:checked, path})
          receive do: (:never -> {:ok, %{}})
        end
      })

    attested =
      attest_call({:session, "holder"}, assignment.id, "progress")
      |> put_in([:params, :note], "log at lab2:/w/log.txt and /w/log.txt, not an artifact")
      |> then(&handlers["attest"].(&1))

    # The path is accepted as text: no artifact is needed to cite it, and the
    # result carries no path note.
    assert attested.attest.note == "log at lab2:/w/log.txt and /w/log.txt, not an artifact"
    refute inspect(attested) =~ "verified present"
    refute inspect(attested) =~ "check before relying on it"

    recorded =
      handlers["artifact-record"].(%{
        principal: {:session, "holder"},
        session_key: "holder",
        params: %{
          kind: "report",
          title: "remote log",
          origin_path: "lab2:/w/log.txt",
          work_item_id: item.id
        }
      })

    assert recorded.origin_path == "lab2:/w/log.txt"
    refute_received {:probe, _}
    refute_received {:checked, _}
  end

  test "check-attest also checks absolute paths written in the attest note", ctx do
    item = create_work_item(ctx, "note paths")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "notes", nil, item.id))
    parent = self()

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: Application.fetch_env!(:tightbeam, :base_dir),
        file_stat: fn path ->
          send(parent, {:checked, path})

          case path do
            "/w/log.txt" -> {:ok, %{}}
            _ -> {:error, :enoent}
          end
        end
      })

    attested =
      attest_call({:session, "holder"}, assignment.id, "progress")
      |> put_in(
        [:params, :note],
        ~s(log /w/log.txt, notes "/w/run notes.md"; also /w/log.txt, rel/x.md and ~/y.md)
      )
      |> then(&handlers["attest"].(&1))

    assert {:ok, result} =
             Dispatch.dispatch(
               ctx.db,
               handlers,
               call("check-attest", {:session, "holder"}, nil, %{attest_id: attested.attest.id})
             )

    # The filer's host checks plain paths; relative and home paths are not
    # checked, and a repeated path is checked once.
    assert Enum.map(result.files, &{&1.notePath, &1.checkedHost, &1.checkedPath, &1.status}) == [
             {"/w/log.txt", "lab1", "/w/log.txt", "present"},
             {"/w/run notes.md", "lab1", "/w/run notes.md", "absent"}
           ]

    assert result.summary == "absent: lab1:/w/run notes.md"
    assert_received {:checked, "/w/log.txt"}
    assert_received {:checked, "/w/run notes.md"}
    refute_received {:checked, _}
  end

  test "check-attest checks a host-qualified note path on that host", ctx do
    item = create_work_item(ctx, "host note paths")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "notes", nil, item.id))
    seed_file_artifact(ctx.db, item.id, "art_present", assignment.id, "lab1:/files/present")

    register_hosts(ctx.db, %{
      "lab2" => %{ssh: "lab2.test", base_dir: "/b", cli_bin: nil}
    })

    parent = self()

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: Application.fetch_env!(:tightbeam, :base_dir),
        sh: fn ["ssh", "-o", "BatchMode=yes", destination, command] ->
          send(parent, {:remote, destination, command})
          {"ssh: connect to host lab2.test port 22: Connection refused\r\n", 255}
        end,
        file_stat: fn _path -> {:ok, %{}} end
      })

    attested =
      attest_call({:session, "holder"}, assignment.id, "progress")
      |> put_in([:params, :note], "remote log at lab2:/w/log.txt")
      |> then(&handlers["attest"].(&1))

    result =
      handlers["check-attest"].(%{params: %{attest_id: attested.attest.id}})

    assert [
             %{artifactId: "art_present", status: "present"},
             %{
               notePath: "lab2:/w/log.txt",
               checkedHost: "lab2",
               checkedPath: "/w/log.txt",
               status: "could_not_access",
               error: "ssh: connect to host lab2.test port 22: Connection refused\r\n"
             }
           ] = result.files

    assert result.summary == "could not access: lab2:/w/log.txt"
    assert_received {:remote, "lab2.test", command}
    assert command =~ "'/w/log.txt'"
  end

  test "check-attest checks real note paths on the filer's host", ctx do
    item = create_work_item(ctx, "real note paths")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "notes", nil, item.id))
    dir = Path.join(Application.fetch_env!(:tightbeam, :base_dir), "note-paths")
    File.mkdir_p!(dir)
    present = Path.join(dir, "log.txt")
    absent = Path.join(dir, "run notes.md")
    File.write!(present, "log")
    File.rm(absent)

    attested =
      attest_call({:session, "holder"}, assignment.id, "progress")
      |> put_in([:params, :note], ~s(see #{present} and "#{absent}"))
      |> then(&handle(ctx, "attest", &1))

    check = fn ->
      Gateway.handlers(%{db: ctx.db, base_dir: Application.fetch_env!(:tightbeam, :base_dir)})[
        "check-attest"
      ].(%{params: %{attest_id: attested.attest.id}})
    end

    assert %{files: [%{status: "present"}, %{status: "absent"}], summary: summary} = check.()
    assert summary == "absent: lab1:#{absent}"
  end

  test "accepted handler rolls back when its event append fails", ctx do
    {:ok, _} = DB.query(ctx.db, "DROP TABLE events")

    assert {:error, %{code: "server_error", message: message}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               assign_call({:session, "holder"}, "committed")
             )

    assert message =~ "events"

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE subject = 'committed'")
  end

  test "assignment-get projects stored release tuple and exact fact matcher without effects",
       ctx do
    release_kind = "dependency-ready"
    release_scope = "release-scope"
    release_principal = "agent:holder"

    file_fact = fn kind, scope, origin ->
      {:ok, fact} =
        DB.transaction(ctx.db, fn txn ->
          ConditionFacts.file_in_txn(txn, %{kind: kind, scope: scope, origin: origin})
        end)

      fact
    end

    matching_before_request = file_fact.(release_kind, release_scope, release_principal)
    wrong_kind = file_fact.("different-kind", release_scope, release_principal)
    wrong_scope = file_fact.(release_kind, "different-scope", release_principal)
    wrong_origin = file_fact.(release_kind, release_scope, "agent:other-session")

    session(ctx.db, Org.personal_session_key("carla"), "carla")
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "inspect release condition"))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "waiting for the release condition")
      |> put_in([:params, :release_fact_kind], release_kind)
      |> put_in([:params, :release_fact_scope], release_scope)
      |> put_in([:params, :release_fact_principal_ref], release_principal)
      |> then(&handle(ctx, "attest", &1))

    cannot_proceed_id = blocked.cannotProceed.id
    decision_request_id = blocked.cannotProceed.decisionRequestId

    snapshot = fn ->
      {:ok, cannot_proceed} =
        DB.query(
          ctx.db,
          "SELECT * FROM assignment_cannot_proceed WHERE id=?1",
          [cannot_proceed_id]
        )

      {:ok, request} =
        DB.query(
          ctx.db,
          "SELECT * FROM decision_requests WHERE id=?1",
          [decision_request_id]
        )

      {:ok, wakes} =
        DB.query(
          ctx.db,
          "SELECT * FROM wakes WHERE assignmentId=?1 ORDER BY wakeId",
          [assignment.id]
        )

      {:ok, assignment_row} =
        DB.query(ctx.db, "SELECT * FROM assignments WHERE id=?1", [assignment.id])

      {:ok, events} = DB.query(ctx.db, "SELECT * FROM events ORDER BY id")
      {:ok, facts} = DB.query(ctx.db, "SELECT * FROM condition_facts ORDER BY id")
      {:ok, attests} = DB.query(ctx.db, "SELECT * FROM attests ORDER BY id")

      %{
        cannotProceed: cannot_proceed,
        decisionRequest: request,
        assignment: assignment_row,
        wakes: wakes,
        events: events,
        facts: facts,
        attests: attests
      }
    end

    before_reads = snapshot.()

    for principal <- [{:session, "holder"}, {:user, "carla"}] do
      read =
        assignment_get_call(principal, assignment.id)
        |> put_in([:params, :fact_id], matching_before_request.fact_id)
        |> then(&handle(ctx, "assignment-get", &1))

      assert read.cannotProceed.decisionRequestId == decision_request_id
      assert read.cannotProceed.releaseFactKind == release_kind
      assert read.cannotProceed.releaseFactScope == release_scope
      assert read.cannotProceed.releaseFactPrincipalRef == release_principal
      assert read.cannotProceed.state == "standing"
      assert read.cannotProceed.settledAt == nil

      assert read.releaseFactCheck == %{
               exists: true,
               fact: %{
                 id: matching_before_request.fact_id,
                 ts: matching_before_request.ts,
                 kind: release_kind,
                 scope: release_scope,
                 origin: release_principal
               },
               matcherPredicate: true,
               eligible: true
             }
    end

    for {fact, expected_kind, expected_scope, expected_origin} <- [
          {wrong_kind, "different-kind", release_scope, release_principal},
          {wrong_scope, release_kind, "different-scope", release_principal},
          {wrong_origin, release_kind, release_scope, "agent:other-session"}
        ] do
      read =
        assignment_get_call({:session, "holder"}, assignment.id)
        |> put_in([:params, :fact_id], fact.fact_id)
        |> then(&handle(ctx, "assignment-get", &1))

      assert read.releaseFactCheck.fact == %{
               id: fact.fact_id,
               ts: fact.ts,
               kind: expected_kind,
               scope: expected_scope,
               origin: expected_origin
             }

      assert read.releaseFactCheck.matcherPredicate == false
      assert read.releaseFactCheck.eligible == false
    end

    missing_fact =
      assignment_get_call({:session, "holder"}, assignment.id)
      |> put_in([:params, :fact_id], 9_999_999)
      |> then(&handle(ctx, "assignment-get", &1))

    assert missing_fact.releaseFactCheck == %{
             exists: false,
             fact: nil,
             matcherPredicate: nil,
             eligible: false
           }

    assert snapshot.() == before_reads

    assert %{code: "not_found"} =
             handle(
               ctx,
               "assignment-get",
               assignment_get_call({:session, "holder"}, "unknown-assignment")
             )

    assert %{cannotProceed: %{state: "standing"}} =
             handle(
               ctx,
               "assignment-get",
               assignment_get_call({:process, "worker"}, assignment.id)
               |> put_in([:params, :fact_id], matching_before_request.fact_id)
             )

    assert snapshot.() == before_reads

    settlement_fact = file_fact.(release_kind, release_scope, release_principal)
    before_settled_reads = snapshot.()

    settled =
      assignment_get_call({:user, "carla"}, assignment.id)
      |> put_in([:params, :fact_id], settlement_fact.fact_id)
      |> then(&handle(ctx, "assignment-get", &1))

    assert settled.cannotProceed.state == "settled"
    assert settled.cannotProceed.settlementKind == "release-fact"
    assert settled.cannotProceed.settlementFactId == settlement_fact.fact_id
    assert settled.cannotProceed.settledBy == release_principal
    assert settled.releaseFactCheck.matcherPredicate == true
    assert settled.releaseFactCheck.eligible == false
    assert snapshot.() == before_settled_reads
  end

  test "best-effort callbacks log stage and failure class without assignment or payload data",
       ctx do
    raise_call =
      assign_call({:user, "carla"}, "callback raise")
      |> Map.put(:on_assignment_change, fn _id, _from ->
        raise RuntimeError, "secret-assign-payload"
      end)

    raise_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assignment = handle(ctx, "assign", raise_call)
        send(self(), {:assigned, assignment.id})
      end)

    assert_receive {:assigned, raised_id}

    assert raise_log =~
             "Assignment on_assignment_change callback failed with exception (RuntimeError)"

    refute raise_log =~ "secret-assign-payload"
    refute raise_log =~ raised_id

    exit_call =
      assign_call({:user, "carla"}, "callback exit")
      |> Map.put(:on_assignment_change, fn _id, _from ->
        exit({:timeout, {GenServer, :call, [:secret_cb]}})
      end)

    exit_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assignment = handle(ctx, "assign", exit_call)
        send(self(), {:assigned_exit, assignment.id})
      end)

    assert_receive {:assigned_exit, exited_id}
    assert exit_log =~ "Assignment on_assignment_change callback failed (exit: timeout)"
    refute exit_log =~ "secret_cb"
    refute exit_log =~ exited_id

    throw_call =
      assign_call({:user, "carla"}, "callback throw")
      |> Map.put(:on_assignment_change, fn _id, _from ->
        throw({:bad_cb, "secret-throw"})
      end)

    throw_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assignment = handle(ctx, "assign", throw_call)
        send(self(), {:assigned_throw, assignment.id})
      end)

    assert_receive {:assigned_throw, thrown_id}
    assert throw_log =~ "Assignment on_assignment_change callback failed (throw: bad_cb)"
    refute throw_log =~ "secret-throw"
    refute throw_log =~ thrown_id
  end

  test "completion logs unavailable wake scheduler exit class while preserving durable settlement",
       ctx do
    assignment = handle(ctx, "assign", assign_call({:user, "carla"}, "scheduler exit"))
    missing_scheduler = :"missing_scheduler_#{System.unique_integer([:positive])}"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        result =
          handle(
            ctx,
            "attest",
            attest_call({:session, "holder"}, assignment.id, "completion")
            |> Map.put(:wake_scheduler, missing_scheduler)
          )

        assert result.fact.kind == "assignment-landed"
        assert result.fact.scope == assignment.id
      end)

    assert log =~
             "Assignment attest condition fact delivery failed to notify scheduler (noproc)"

    refute log =~ Atom.to_string(missing_scheduler)
  end

  defp seed_file_artifact(
         db,
         work_item_id,
         id,
         producer,
         origin,
         state \\ "in-workspace",
         home \\ nil
       ) do
    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO artifacts
          (artifactId, kind, title, createdBySession, workItemId,
           producedByAssignmentId, originPath, state, home, createdAt, updatedAt)
        VALUES (?1, 'report', ?1, 'holder', ?2, ?3, ?4, ?5, ?6, 1, 1)
        """,
        [id, work_item_id, producer, origin, state, home]
      )
  end

  defp handle(ctx, verb, call)
       when verb in [
              "assign",
              "dispatch",
              "assignment-get",
              "attest",
              "attests",
              "revoke-assignment",
              "reopen-assignment",
              "assignments"
            ],
       do:
         Assignments.__handle__(
           ctx.db,
           verb,
           Map.put(call, :verb, verb)
         )

  defp handle(ctx, verb, call), do: WorkItems.__handle__(ctx.db, verb, %{call | verb: verb})

  defp create_work_item(ctx, title) do
    handle(
      ctx,
      "work-item-create",
      work_item_call("work-item-create", {:user, "carla"}, %{title: title})
    )
  end

  defp seed_unrouted_work_item(ctx, title) do
    id = "wi_seeded_ownerless_#{System.unique_integer([:positive])}"

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO work_items (id, title, ownerUserId, state, createdByUser, createdAt)
               VALUES (?1, ?2, 'carla', 'open', 'carla', ?3)
               """,
               [id, title, System.system_time(:millisecond)]
             )

    %{id: id}
  end

  defp seed_rumination_wake(ctx, work_item_id, creator_session, state) do
    {:ok, wake} =
      DB.transaction(ctx.db, fn txn ->
        Wakes.schedule_in_txn(txn, %{
          session_key: creator_session,
          origin: "agent:" <> creator_session,
          creator_session_key: creator_session,
          prompt: "Ruminate on this ownerless item.",
          due_at: System.system_time(:millisecond) + 60_000,
          rumination: true,
          work_item_id: work_item_id
        })
      end)

    if state == "fired" do
      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 "UPDATE wakes SET state='fired', firedAt=?2 WHERE wakeId=?1",
                 [wake.wake_id, System.system_time(:millisecond)]
               )
    end

    wake
  end

  defp set_delivery_owner(ctx, work_item_id, session_key) do
    handle(
      ctx,
      "work-item-update",
      work_item_call("work-item-update", {:user, "carla"}, %{
        work_item_id: work_item_id,
        delivery_owner_session_key: session_key
      })
    )
  end

  defp dispatch!(ctx, call) do
    assert {:ok, result} = Dispatch.dispatch(ctx.db, ctx.handlers, call)

    result
  end

  defp marker_contents(db, session_key) do
    db
    |> Projection.list_after(session_key, nil, 100)
    |> Enum.map(& &1.content)
  end

  defp reopen_mutation_snapshot(db, assignment_id) do
    {:ok, [assignment]} =
      DB.query(
        db,
        "SELECT state,outcome,closedAt,closedByUser,closedBySession,closedByProcess,closingAttestId,reminderState " <>
          "FROM assignments WHERE id=?1",
        [assignment_id]
      )

    {:ok, [[reopening_count]]} =
      DB.query(db, "SELECT count(*) FROM assignment_reopenings WHERE assignmentId=?1", [
        assignment_id
      ])

    {:ok, assignment_wakes} =
      DB.query(
        db,
        "SELECT wakeId,state,dueAt,consumer FROM wakes " <>
          "WHERE assignmentId=?1 ORDER BY createdAt,wakeId",
        [assignment_id]
      )

    {:ok, effort} =
      DB.query(
        db,
        "SELECT generation,state,wakeId FROM effort_checkin_generations WHERE assignmentId=?1 ORDER BY generation",
        [assignment_id]
      )

    %{
      assignment: assignment,
      reopeningCount: reopening_count,
      wakes: assignment_wakes,
      effort: effort
    }
  end

  defp assert_reopen_refused!(ctx, principal, assignment_id, reason, expected_code) do
    before = reopen_mutation_snapshot(ctx.db, assignment_id)

    assert %{code: ^expected_code} =
             handle(ctx, "reopen-assignment", reopen_call(principal, assignment_id, reason))

    assert reopen_mutation_snapshot(ctx.db, assignment_id) == before
  end

  defp reopen_call(principal, id, reason),
    do: call("reopen-assignment", principal, nil, %{assignment_id: id, reason: reason})

  defp assignment_count(db) do
    {:ok, [[count]]} = DB.query(db, "SELECT count(*) FROM assignments")
    count
  end

  defp stranded_completed_assignment(ctx, subject) do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, subject)
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "historical unresolved hold")
      |> then(&handle(ctx, "attest", &1))

    closing_attest_id = "att_reconcile_#{System.unique_integer([:positive])}"
    closed_at = System.system_time(:millisecond)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO attests (id,assignmentId,kind,note,bySession,ts)
               VALUES (?1,?2,'completion','historical completion','holder',?3)
               """,
               [closing_attest_id, assignment.id, closed_at]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               UPDATE assignments
               SET state='closed',outcome='completed',closedAt=?2,closedBySession='holder',
                   closingAttestId=?3
               WHERE id=?1 AND state='open'
               """,
               [assignment.id, closed_at, closing_attest_id]
             )

    {assignment, blocked, closing_attest_id, closed_at}
  end

  defp stranded_revoked_assignment(ctx, subject) do
    session(ctx.db, Org.personal_session_key("carla"), "carla")

    assignment =
      assign_call({:user, "carla"}, subject)
      |> put_in([:params, :effect_kind], "coordination")
      |> then(&handle(ctx, "assign", &1))

    blocked =
      attest_call({:session, "holder"}, assignment.id, "cannot-proceed")
      |> put_in([:params, :note], "historical unresolved hold")
      |> then(&handle(ctx, "attest", &1))

    revocation_id = "rev_reconcile_#{System.unique_integer([:positive])}"
    closed_at = System.system_time(:millisecond)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Tightbeam.DB.Txn.q(
                 txn,
                 """
                 INSERT INTO assignment_revocations
                   (id,assignmentId,revokedAt,revokedByUser,reason)
                 VALUES (?1,?2,?3,'carla','historical revocation')
                 """,
                 [revocation_id, assignment.id, closed_at]
               )

               Tightbeam.DB.Txn.q(
                 txn,
                 """
                 INSERT INTO assignment_revocation_generations (revocationId,assignmentId,reopeningId)
                 VALUES (?1,?2,NULL)
                 """,
                 [revocation_id, assignment.id]
               )

               Tightbeam.DB.Txn.q(
                 txn,
                 """
                 UPDATE assignments
                 SET state='closed',outcome='revoked',closedAt=?2,closedByUser='carla'
                 WHERE id=?1 AND state='open'
                 """,
                 [assignment.id, closed_at]
               )

               :ok
             end)

    {assignment, blocked, revocation_id, closed_at}
  end

  defp force_closed_assignment_reconciliation(ctx) do
    Tightbeam.SchemaShapeRuntimeFixture.downgrade_custody!(ctx.db)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE schema_stamp SET shape=?1,stampedAt=1",
               [@session_identity_shape]
             )

    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)
  end

  defp closed_assignment_reconciliation_snapshot(db, assignment_id, condition_id) do
    {:ok, [[request_id, wake_id]]} =
      DB.query(
        db,
        "SELECT decisionRequestId,decisionWakeId FROM assignment_cannot_proceed WHERE id=?1",
        [condition_id]
      )

    %{
      assignment:
        reconciliation_rows(
          db,
          "SELECT state,outcome,closedAt,closedByUser,closedBySession,closedByProcess,closingAttestId FROM assignments WHERE id=?1",
          [assignment_id]
        ),
      condition:
        reconciliation_rows(
          db,
          "SELECT * FROM assignment_cannot_proceed WHERE id=?1",
          [condition_id]
        ),
      request:
        reconciliation_rows(
          db,
          "SELECT status,withdrawnBy,withdrawnReason,withdrawnAt FROM decision_requests WHERE id=?1",
          [request_id]
        ),
      wake: reconciliation_rows(db, "SELECT state FROM wakes WHERE wakeId=?1", [wake_id]),
      cancellations:
        reconciliation_rows(
          db,
          "SELECT requesterId,reasonKind,causalSourceKind,causalSourceId,outcomeKind,dispositionKind,dispositionId FROM wake_cancellations WHERE wakeId=?1 ORDER BY canceledAt",
          [wake_id]
        ),
      attests:
        reconciliation_rows(
          db,
          "SELECT id,kind,verdictKind,note,bySession,byUser,ts FROM attests WHERE assignmentId=?1 ORDER BY ts,id",
          [assignment_id]
        ),
      withdrawal_events:
        reconciliation_rows(
          db,
          "SELECT kind,subject,detail FROM lifecycle_events WHERE kind='decision_request_withdrawn' AND subject=?1 ORDER BY id",
          [request_id]
        )
    }
  end

  defp reconciliation_rows(db, sql, args) do
    {:ok, rows} = DB.query(db, sql, args)
    rows
  end

  defp assign_call(principal, subject \\ "work", key \\ nil, work_item_id \\ nil) do
    call("assign", principal, "holder", %{
      subject: subject,
      idempotency_key: key,
      work_item_id: work_item_id
    })
    |> Map.merge(%{target_role: nil, role_fallback: false})
  end

  defp dispatch_call(principal, subject, brief, key \\ nil, work_item_id \\ nil) do
    call("dispatch", principal, "holder", %{
      subject: subject,
      brief: brief,
      idempotency_key: key,
      work_item_id: work_item_id
    })
    |> Map.merge(%{target_role: nil, role_fallback: false})
  end

  defp work_item_call(verb, principal, params), do: call(verb, principal, nil, params)

  defp attest_call(principal, id, kind),
    do: call("attest", principal, nil, %{assignment_id: id, kind: kind})

  defp fyi(fact), do: "FYI: " <> fact <> "; decide for yourself whether that is acceptable"

  # The FYI lines an attest read returns for one attest; nil when it has none.
  defp read_back_fyi(ctx, assignment_id, attest_id) do
    assert %{attests: attests} =
             handle(
               ctx,
               "attests",
               call("attests", {:user, "carla"}, nil, %{assignment_id: assignment_id})
             )

    assert [attest] = Enum.filter(attests, &(&1.id == attest_id))
    Map.get(attest, :fyi)
  end

  # An accepted completion that closed its assignment as completed, carrying
  # exactly the expected FYI lines in the result, on result.attest and on read.
  defp assert_completed_with_fyi(ctx, result, assignment_id, expected) do
    assert %{
             attest: %{kind: "completion", id: attest_id} = attest,
             assignment: %{id: ^assignment_id, state: "closed", outcome: "completed"}
           } = result

    refute Map.has_key?(result, :code)

    if expected == [] do
      refute Map.has_key?(result, :fyi)
      refute Map.has_key?(attest, :fyi)
      assert read_back_fyi(ctx, assignment_id, attest_id) == nil
    else
      assert result.fyi == expected
      assert attest.fyi == expected
      assert read_back_fyi(ctx, assignment_id, attest_id) == expected
    end

    assert {:ok, [[1, ^attest_id]]} =
             DB.query(
               ctx.db,
               """
               SELECT (SELECT count(*) FROM attests WHERE assignmentId=?1 AND kind='completion'),
                      closingAttestId
               FROM assignments WHERE id=?1
               """,
               [assignment_id]
             )

    attest_id
  end

  defp assignment_get_call(principal, id),
    do: call("assignment-get", principal, nil, %{assignment_id: id})

  defp revoke_call(principal, id),
    do:
      call("revoke-assignment", principal, nil, %{
        assignment_id: id,
        reason: "test authorized disposition"
      })

  defp query_call(principal, state, holder),
    do: call("assignments", principal, holder, %{state: state})

  defp call(verb, principal, target, params) do
    %{
      verb: verb,
      origin: origin(principal),
      principal: principal,
      session_key: target,
      params: params
    }
  end

  defp origin({:session, key}), do: "agent:#{key}"
  defp origin({:user, user}), do: "user:#{user}"
  defp origin({:process, process}), do: "process:#{process}"
  defp origin(nil), do: "agent:declared"

  defp session(db, key, owner, overrides \\ %{}) do
    input = %{
      session_key: key,
      display_name: key,
      kind: if(key == Org.personal_session_key(owner), do: "main", else: "custom"),
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable"),
      host: "lab1"
    }

    Org.create(db, Map.merge(input, overrides))
  end

  defp drain_queued_turns(db, session_key, owner) do
    case Ledger.claim_next(db, session_key, owner) do
      {:ok, turn} ->
        assert :ok =
                 Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

        drain_queued_turns(db, session_key, owner)

      :none ->
        :ok

      :busy ->
        flunk("cannot drain #{session_key}: a turn is still running")

      {:unclaimable, reason} ->
        flunk("cannot drain #{session_key}: #{inspect(reason)}")
    end
  end

  defp start_running_turn(db, session_key, prompt) do
    {:appended, message} =
      Projection.append(db, %{
        session_key: session_key,
        role: "user",
        content: "[from test:notice-batching]\n\n" <> prompt,
        sender: "test:notice-batching"
      })

    {:ok, _seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: message.id,
        origin: "test:notice-batching",
        prompt: prompt
      })

    assert {:ok, turn} = Ledger.claim_next(db, session_key, "notice-batching-fixture")
    turn
  end

  defp queue_assignment_turn!(ctx, assignment) do
    prompt = "Work on #{assignment.id}"

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: "holder",
        origin: "agent:holder",
        creator_session_key: "holder",
        prompt: prompt,
        due_at: System.system_time(:millisecond),
        assignment_id: assignment.id,
        work_item_id: assignment.workItemId
      })

    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: "holder",
        role: "user",
        content: "[from test:r01-start]\n\n" <> prompt,
        sender: "test:r01-start"
      })

    assert {:ok, seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: "holder",
               message_id: message.id,
               wake_id: wake.wake_id,
               origin: wake.origin,
               prompt: wake.prompt,
               assignment_id: assignment.id,
               work_item_id: assignment.workItemId
             })

    seq
  end

  defp legacy_attest_notice!(ctx, assignment, verdict_kind) do
    attest_id = "att_legacy_r01_#{System.unique_integer([:positive])}"

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO attests (id,assignmentId,kind,verdictKind,bySession,ts) VALUES(?1,?2,'verdict',?3,'holder',?4)",
               [attest_id, assignment.id, verdict_kind, System.system_time(:millisecond)]
             )

    Wakes.schedule(ctx.db, %{
      session_key: "notice-parent",
      origin: "agent:holder",
      creator_session_key: "holder",
      prompt: "Attest #{attest_id} (verdict) was filed on assignment #{assignment.id}.",
      due_at: System.system_time(:millisecond),
      assignment_id: assignment.id,
      work_item_id: assignment.workItemId
    })
  end

  defp enqueue_existing_wake!(ctx, assignment, wake) do
    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: wake.session_key,
        role: "user",
        content: "[from test:r01-cutover]\n\n" <> wake.prompt,
        sender: "test:r01-cutover"
      })

    assert {:ok, seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: wake.session_key,
               message_id: message.id,
               wake_id: wake.wake_id,
               origin: wake.origin,
               prompt: wake.prompt,
               assignment_id: assignment.id,
               work_item_id: assignment.workItemId
             })

    seq
  end

  defp finish_running_turn(db, turn) do
    assert :ok =
             Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
  end

  defp source_delivery_turns(db, source_wake_id) do
    carrier_ids =
      NoticeBatcher.source_refs(db, source_wake_id)
      |> Enum.map(& &1.delivery_wake_id)
      |> Enum.reject(&is_nil/1)

    wake_ids = MapSet.new([source_wake_id | carrier_ids])

    {:ok, rows} =
      DB.query(db, "SELECT seq,sessionKey,status,wakeId FROM turns ORDER BY seq")

    Enum.filter(rows, fn [_seq, _session_key, _status, wake_id] ->
      MapSet.member?(wake_ids, wake_id)
    end)
  end

  defp ownerless_fyi(id),
    do:
      "FYI: work item #{id} has no recorded delivery owner; decide for yourself whether that is acceptable"
end
