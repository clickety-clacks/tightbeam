defmodule Tightbeam.SessionCustodyTransferTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    DB,
    Gateway,
    Ledger,
    Model,
    NoticeBatcher,
    Org,
    Schema,
    Wakes
  }

  defp transfer(db, call), do: Gateway.handlers(%{db: db})["session-custody-transfer"].(call)

  setup ctx do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    {:ok, _} = DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1)")

    for key <- ["old", "successor", "holder"] do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        harness: "fixture",
        provider: "fixture_provider",
        model: Model.new("fixture"),
        host: "synthetic-host"
      })
    end

    {:ok, _} =
      DB.query(db, """
      INSERT INTO work_items(id,title,ownerUserId,state,createdByUser,createdContextKnown,createdAt)
      VALUES ('wi_transfer','transfer','owner','open','owner',0,1)
      """)

    {:ok, _} =
      DB.query(db, """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state,workItemId)
      VALUES ('asg_held','held','old','holder',1,'open','wi_transfer'),
             ('asg_opened','opened','holder','old',2,'open','wi_transfer')
      """)

    {:ok, wake} =
      DB.transaction(db, fn txn ->
        Wakes.schedule_in_txn(txn, %{
          session_key: "old",
          origin: "agent:holder",
          prompt: "pending accountable notice",
          due_at: System.system_time(:millisecond) + 60_000,
          target_gate: 0,
          assignment_id: "asg_opened",
          work_item_id: "wi_transfer"
        })
      end)

    {:ok, _} =
      DB.query(db, """
      INSERT INTO decision_requests
        (id,kind,raiserId,raiserSessionKey,ownerUserId,assignmentId,
         expecterSessionKey,expecterUserId,raisedAt,question,context,status)
      VALUES
        ('dr_raised','agent','session:old','old','owner','asg_held',
         'holder','owner',1,'question one','{}','open'),
        ('dr_asked','agent','session:holder','holder','owner','asg_opened',
         'old','owner',2,'question two','{}','open')
      """)

    if ctx[:start_law] do
      root =
        Path.join(System.tmp_dir!(), "custody-start-law-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(root) end)
      Tightbeam.TerminalReactionFixture.load!(root, Map.keys(Gateway.handlers(%{db: db})))
    end

    %{db: db, wake_id: wake.wake_id}
  end

  for caller <- [{:user, "owner"}, {:session, "old"}, {:session, "holder"}] do
    @caller caller
    test "#{inspect(caller)} transfers custody with replayable readback",
         ctx do
      {:ok, _} =
        DB.query(ctx.db, """
        INSERT INTO harklight_wake_handles
          (handle,sessionKey,host,state,createdAt,updatedAt)
        VALUES ('synthetic-handle','old','synthetic-host','active',1,1)
        """)

      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO harklight_wake_entries
            (handle,eventId,feedCursor,senderId,messageId,entryKind,entryAuthor,rawLine,wakeId,capturedAt)
          VALUES ('synthetic-handle','one',1,'sender','message','discussion','person','{}',?1,1)
          """,
          [ctx.wake_id]
        )

      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO harklight_wake_deliveries(handle,eventId,sessionKey,wakeId)
          VALUES ('synthetic-handle','one','old',?1)
          """,
          [ctx.wake_id]
        )

      {:ok, _} =
        DB.query(ctx.db, """
        INSERT INTO attests(id,assignmentId,kind,bySession,ts)
        VALUES ('att_held','asg_opened','cannot-proceed','holder',3)
        """)

      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO assignment_cannot_proceed
            (id,assignmentId,attestId,decisionRequestId,decisionWakeId,openerRef,
             disposerRef,reason,state,createdAt)
          VALUES ('cp_held','asg_opened','att_held','dr_asked',?1,
                  'session:old','session:old','blocked','standing',3)
          """,
          [ctx.wake_id]
        )

      params = %{
        from_session_key: "old",
        to_session_key: "successor",
        idempotency_key: "move-one"
      }

      call = %{principal: @caller, params: params}

      result = transfer(ctx.db, call)
      assert is_binary(result["eventId"])
      assert result["before"] != result["after"]
      assert result["principal"] == "#{elem(@caller, 0)}:#{elem(@caller, 1)}"

      assert Enum.find(result["before"]["assignments"], &(&1["id"] == "asg_held"))[
               "holderKey"
             ] == "old"

      assert Enum.find(result["after"]["assignments"], &(&1["id"] == "asg_held"))[
               "holderKey"
             ] == "successor"

      assert rows(
               ctx.db,
               "SELECT id,holderKey,openedBySession,currentOpenerSessionKey FROM assignments ORDER BY id"
             ) ==
               [
                 ["asg_held", "successor", "holder", nil],
                 ["asg_opened", "holder", "old", "successor"]
               ]

      assert rows(
               ctx.db,
               "SELECT id,raiserSessionKey,currentRaiserSessionKey,expecterSessionKey,currentExpecterSessionKey FROM decision_requests ORDER BY id"
             ) ==
               [
                 ["dr_asked", "holder", nil, "old", "successor"],
                 ["dr_raised", "old", "successor", "holder", nil]
               ]

      assert rows(
               ctx.db,
               "SELECT sessionKey,creatorSessionKey FROM wakes WHERE wakeId='#{ctx.wake_id}'"
             ) ==
               [["successor", nil]]

      assert rows(
               ctx.db,
               "SELECT sessionKey,currentRecipientSessionKey,wakeId FROM harklight_wake_deliveries"
             ) == [["old", "successor", ctx.wake_id]]

      assert rows(
               ctx.db,
               "SELECT sessionKey,currentReceiverSessionKey FROM harklight_wake_handles"
             ) == [["old", "successor"]]

      assert rows(ctx.db, "SELECT openerRef,disposerRef FROM assignment_cannot_proceed") ==
               [["session:old", "session:successor"]]

      assert transfer(ctx.db, call) == result

      assert rows(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='session_custody_transferred'"
             ) ==
               [[1]]

      assert %{code: "idempotency_conflict"} =
               transfer(ctx.db, %{
                 call
                 | params: %{params | to_session_key: "holder"}
               })

      assert :ok = Schema.ensure_all(ctx.db)
    end

    test "#{inspect(caller)} parent correction preserves real caller", ctx do
      call = %{
        principal: @caller,
        params: %{
          from_session_key: "old",
          to_session_key: "successor",
          parent_session_key: "holder",
          idempotency_key: "move-with-parent"
        }
      }

      result = transfer(ctx.db, call)
      assert is_binary(result["eventId"])
      assert result["before"]["currentParent"] == nil
      assert result["after"]["currentParent"] == "holder"

      assert rows(ctx.db, "SELECT principalKind,principalRef FROM session_reparent_events") == [
               [to_string(elem(@caller, 0)), "#{elem(@caller, 0)}:#{elem(@caller, 1)}"]
             ]

      assert result["after"]["coordinationParents"]["asg_held"] == "holder"

      assert rows(ctx.db, "SELECT holderKey FROM assignments WHERE id='asg_held'") ==
               [["successor"]]

      assert transfer(ctx.db, call) == result
      assert rows(ctx.db, "SELECT COUNT(*) FROM session_reparent_events") == [[1]]

      assert %{code: "idempotency_conflict"} =
               transfer(ctx.db, %{
                 call
                 | params: %{call.params | parent_session_key: "successor"}
               })

      assert rows(ctx.db, "SELECT COUNT(*) FROM session_reparent_events") == [[1]]
    end
  end

  test "custody transfer updates the item version and decision wait target", ctx do
    before_item =
      Tightbeam.StateResources.query_work_item(ctx.db, "wi_transfer", %{
        principal: {:user, "owner"}
      })

    transfer(ctx.db, %{
      principal: {:user, "owner"},
      params: %{
        from_session_key: "old",
        to_session_key: "successor",
        idempotency_key: "wait-link-transfer"
      }
    })

    after_item =
      Tightbeam.StateResources.query_work_item(ctx.db, "wi_transfer", %{
        principal: {:user, "owner"}
      })

    assert after_item.row_version > before_item.row_version
    principal = %{kind: "user", id: "owner", is_admin: false}
    {:ok, request} = Tightbeam.WaitLinks.request(%{}, "decision", "dr_asked")
    {:ok, page} = Tightbeam.WaitLinks.page(ctx.db, "decision", "dr_asked", principal, request)
    assert hd(page.items).to["id"] == "successor"
  end

  test "item ownership follows explicit open links, not transferred assignment membership", ctx do
    {:ok, _} =
      DB.query(ctx.db, """
      INSERT INTO work_items
        (id,title,ownerUserId,state,deliveryOwnerSessionKey,createdBySession,createdAt)
      VALUES ('wi_bare','bare','owner','open','old','old',1),
             ('wi_closed','closed','owner','closed','old','old',1),
             ('wi_iceboxed','iceboxed','owner','iceboxed','old','old',1),
             ('wi_failed','failed','owner','failed','old','old',1),
             ('wi_other','other','owner','open','holder','holder',1)
      """)

    {:ok, _} =
      DB.query(ctx.db, """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state,workItemId)
      VALUES ('asg_other_item','another owner','old','holder',3,'open','wi_other')
      """)

    before = rows(ctx.db, "SELECT * FROM work_items WHERE id<>'wi_bare' ORDER BY id")

    call = %{
      principal: {:user, "owner"},
      params: %{from_session_key: "old", to_session_key: "successor", idempotency_key: "items"}
    }

    result = transfer(ctx.db, call)

    assert [%{"id" => "wi_bare", "deliveryOwnerSessionKey" => "old", "rowVersion" => 1}] =
             result["before"]["workItems"]

    assert [
             %{
               "id" => "wi_bare",
               "deliveryOwnerSessionKey" => "successor",
               "rowVersion" => version,
               "createdBySession" => "old"
             }
           ] = result["after"]["workItems"]

    assert version > 1
    assert rows(ctx.db, "SELECT * FROM work_items WHERE id<>'wi_bare' ORDER BY id") == before
    # The other item keeps its owner; its transferred question still changes the wait summary.
    assert rows(ctx.db, "SELECT workItemId FROM work_item_versions ORDER BY workItemId") == [
             ["wi_bare"],
             ["wi_transfer"]
           ]

    assert rows(ctx.db, "SELECT holderKey FROM assignments WHERE id='asg_held'") == [
             ["successor"]
           ]

    assert transfer(ctx.db, call) == result

    assert rows(ctx.db, "SELECT rowVersion FROM work_item_versions WHERE workItemId='wi_bare'") ==
             [[version]]

    assert [[encoded]] =
             rows(
               ctx.db,
               "SELECT detail FROM lifecycle_events WHERE kind='session_custody_transferred'"
             )

    assert JSON.decode!(encoded)["after"]["workItems"] == result["after"]["workItems"]
  end

  test "a reviewer taking custody of the build loses independence at the transfer version", ctx do
    {:ok, _} =
      DB.query(ctx.db, """
      INSERT INTO work_items
        (id,title,ownerUserId,state,deliveryOwnerSessionKey,createdBySession,createdAt)
      VALUES ('widget','Widget','owner','open','old','old',1)
      """)

    {:ok, _} =
      DB.query(ctx.db, """
      INSERT INTO assignments
        (id,subject,holderKey,openedBySession,openedAt,state,workItemId,reviewsAssignmentId)
      VALUES ('build','Build','old','holder',1,'open','widget',NULL),
             ('review','Review','successor','holder',2,'open','widget','build')
      """)

    ref = %{"repo" => "github.com/example/widget", "commit" => String.duplicate("c", 40)}

    assert %{attest: _} =
             Tightbeam.Assignments.__handle__(ctx.db, "attest", %{
               verb: "attest",
               origin: "agent:successor",
               principal: {:session, "successor"},
               session_key: nil,
               params: %{
                 assignment_id: "review",
                 kind: "verdict",
                 verdict_kind: "reviewed-clean",
                 commit_refs: [ref]
               }
             })

    entry = %{
      "id" => "approval",
      "kind" => "review.verdict",
      "mode" => "current",
      "v" => 1,
      "subject" => %{"producerAssignment" => "build", "target" => %{"commits" => [ref]}},
      "want" => %{"verdict" => "reviewed-clean"}
    }

    step = %{"id" => "ready", "title" => "Ready", "status" => "done", "expects" => [entry]}

    assert %{plan: %{"steps" => [%{"witness" => %{"state" => "satisfied"}}]}} =
             Tightbeam.WorkItems.__handle__(ctx.db, "work-item-update", %{
               verb: "work-item-update",
               origin: "agent:holder",
               principal: {:session, "holder"},
               session_key: nil,
               params: %{work_item_id: "widget", plan: %{"steps" => [step]}}
             })

    call = %{
      principal: {:user, "owner"},
      params: %{from_session_key: "old", to_session_key: "successor", idempotency_key: "join"}
    }

    result = transfer(ctx.db, call)
    assert [%{"id" => "widget", "rowVersion" => version}] = result["after"]["workItems"]
    assert transfer(ctx.db, call) == result

    assert [[^version, ^version, "awaiting"]] =
             rows(ctx.db, """
             SELECT v.rowVersion,h.atVersion,json_extract(h.document,'$.state')
             FROM work_item_plan_history h JOIN work_item_versions v USING (workItemId)
             WHERE h.workItemId='widget' AND supersededAtVersion IS NULL
             """)
  end

  test "captured pending wake is delivered and its turn settles for the successor", ctx do
    {:ok, _} =
      DB.query(ctx.db, """
      INSERT INTO harklight_wake_handles
        (handle,sessionKey,host,state,createdAt,updatedAt)
      VALUES ('captured-handle','old','synthetic-host','active',1,1)
      """)

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO harklight_wake_entries
          (handle,eventId,feedCursor,senderId,messageId,entryKind,entryAuthor,rawLine,wakeId,capturedAt)
        VALUES ('captured-handle','one',1,'sender','message','discussion','person','{}',?1,1)
        """,
        [ctx.wake_id]
      )

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO harklight_wake_deliveries(handle,eventId,sessionKey,wakeId)
        VALUES ('captured-handle','one','old',?1)
        """,
        [ctx.wake_id]
      )

    assert %{"eventId" => _} =
             transfer(ctx.db, %{
               principal: {:user, "owner"},
               params: %{
                 from_session_key: "old",
                 to_session_key: "successor",
                 idempotency_key: "deliver-captured"
               }
             })

    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    scheduler = :"custody_scheduler_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Wakes,
         db: ctx.db,
         name: scheduler,
         tick_ms: 60_000,
         deliver: fn wake ->
           Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
             db: ctx.db,
             wake_id: wake.wake_id,
             sender: wake.origin,
             target_gate: if(wake.target_gate == 0, do: nil, else: wake),
             fire_wake_in_txn: wake.origin == "process:tightbeam",
             wake_scheduler: scheduler
           )
         end},
        id: scheduler
      )
    )

    {:ok, _} = DB.query(ctx.db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [ctx.wake_id])
    assert :ok = Wakes.fire_due(scheduler)

    assert [%{delivery_wake_id: carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, ctx.wake_id)

    assert Wakes.get(ctx.db, ctx.wake_id).state == "fired"

    assert rows(ctx.db, "SELECT currentRecipientSessionKey FROM harklight_wake_deliveries") ==
             [["successor"]]

    assert {:ok, [[seq, "successor", "queued"]]} =
             DB.query(ctx.db, "SELECT seq,sessionKey,status FROM turns WHERE wakeId=?1", [
               carrier_id
             ])

    assert {:ok, %{seq: ^seq} = turn} =
             Ledger.claim_next(ctx.db, "successor", "custody-test")

    assert :ok =
             Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

    assert rows(ctx.db, "SELECT status FROM turns WHERE seq=#{seq}") == [["delivered"]]
  end

  test "parent cycle refuses the entire transfer", ctx do
    assert %{code: "cycle_detected"} =
             transfer(ctx.db, %{
               principal: {:user, "owner"},
               params: %{
                 from_session_key: "old",
                 to_session_key: "successor",
                 parent_session_key: "old",
                 idempotency_key: "cycle"
               }
             })

    assert rows(ctx.db, "SELECT holderKey FROM assignments WHERE id='asg_held'") == [["old"]]
    assert rows(ctx.db, "SELECT COUNT(*) FROM session_reparent_events") == [[0]]
  end

  test "unknown session and cross-owner calls cannot transfer custody", ctx do
    params = %{from_session_key: "old", to_session_key: "successor", idempotency_key: "refuse"}

    assert %{code: "not_authorized"} =
             transfer(ctx.db, %{
               principal: {:session, "missing"},
               params: params
             })

    assert %{code: "not_authorized"} =
             transfer(ctx.db, %{principal: {:user, "other"}, params: params})

    assert rows(ctx.db, "SELECT holderKey FROM assignments WHERE id='asg_held'") == [["old"]]
  end

  for empty <- [false, true],
      caller <- [{:user, "owner"}, {:session, "old"}],
      carried <- [false, true] do
    @carried_start carried
    @empty_start empty
    @start_caller caller
    @tag start_law: true
    test "first start survives transfer empty=#{empty} caller=#{inspect(caller)} wake=#{carried}",
         ctx do
      if @empty_start do
        DB.query(ctx.db, "UPDATE assignments SET openedBySession='old' WHERE id='asg_held'", [])
      end

      first = claim_assignment_turn(ctx.db, "old", "initial-start")

      assert :ok =
               Ledger.finish(ctx.db, first.seq, "delivered", nil, owner_lease: first.owner_lease)

      original =
        rows(
          ctx.db,
          "SELECT event,facts FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
        )

      assert [[_, _]] = original

      actions =
        rows(
          ctx.db,
          "SELECT id FROM row_reaction_actions WHERE eventId='assignment-start:asg_held' ORDER BY id"
        )

      if @empty_start, do: assert(actions == []), else: assert(length(actions) == 1)

      assert %{"eventId" => _} =
               transfer(ctx.db, %{
                 principal: @start_caller,
                 params: %{
                   from_session_key: "old",
                   to_session_key: "successor",
                   idempotency_key: "start-custody"
                 }
               })

      second = claim_assignment_turn(ctx.db, "successor", "successor-start", @carried_start)
      assert second.seq != first.seq

      assert rows(
               ctx.db,
               "SELECT event,facts FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
             ) == original

      assert rows(
               ctx.db,
               "SELECT id FROM row_reaction_actions WHERE eventId='assignment-start:asg_held' ORDER BY id"
             ) == actions

      assert :ok =
               Ledger.finish(ctx.db, second.seq, "delivered", nil,
                 owner_lease: second.owner_lease
               )
    end
  end

  for carried <- [false, true] do
    @reference_carried carried
    @tag start_law: true
    test "a prior nonholder reference does not consume first start wake=#{carried}", ctx do
      reference =
        claim_assignment_turn(ctx.db, "holder", "nonholder-reference", @reference_carried)

      assert :ok =
               Ledger.finish(ctx.db, reference.seq, "delivered", nil,
                 owner_lease: reference.owner_lease
               )

      assert rows(
               ctx.db,
               "SELECT eventId FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
             ) == []

      first = claim_assignment_turn(ctx.db, "old", "genuine-holder-start")

      assert [[encoded]] =
               rows(
                 ctx.db,
                 "SELECT event FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
               )

      assert get_in(JSON.decode!(encoded), ["source", "id"]) == first.seq

      assert [[1]] =
               rows(
                 ctx.db,
                 "SELECT COUNT(*) FROM row_reaction_actions WHERE eventId='assignment-start:asg_held'"
               )

      assert :ok =
               Ledger.finish(ctx.db, first.seq, "delivered", nil, owner_lease: first.owner_lease)
    end
  end

  @tag start_law: true
  test "delivered first-start notice is not re-elected for a successor", ctx do
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
    first = claim_assignment_turn(ctx.db, "old", "delivered-start")

    assert :ok =
             Ledger.finish(ctx.db, first.seq, "delivered", nil, owner_lease: first.owner_lease)

    [[notice]] =
      rows(
        ctx.db,
        "SELECT json_extract(result,'$.wake_id') FROM row_reaction_actions WHERE eventId='assignment-start:asg_held' AND family='r01-attest-notice'"
      )

    _ = NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1000)
    assert Wakes.get(ctx.db, notice).delivered_turn_seq != nil
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    original =
      rows(
        ctx.db,
        "SELECT event,facts FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
      )

    effects =
      rows(
        ctx.db,
        "SELECT id,status,result FROM row_reaction_actions WHERE eventId='assignment-start:asg_held' ORDER BY id"
      )

    assert %{"eventId" => _} =
             transfer(ctx.db, %{
               principal: {:user, "owner"},
               params: %{
                 from_session_key: "old",
                 to_session_key: "successor",
                 idempotency_key: "delivered-custody"
               }
             })

    second = claim_assignment_turn(ctx.db, "successor", "delivered-successor")

    assert rows(
             ctx.db,
             "SELECT event,facts FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
           ) == original

    assert rows(
             ctx.db,
             "SELECT id,status,result FROM row_reaction_actions WHERE eventId='assignment-start:asg_held' ORDER BY id"
           ) == effects

    assert :ok =
             Ledger.finish(ctx.db, second.seq, "delivered", nil, owner_lease: second.owner_lease)
  end

  @tag start_law: true
  test "legacy started history across holders does not manufacture a retrospective election",
       ctx do
    DB.query(ctx.db, "UPDATE assignments SET openedBySession='old' WHERE id='asg_held'", [])
    first = claim_assignment_turn(ctx.db, "old", "legacy-start")

    assert :ok =
             Ledger.finish(ctx.db, first.seq, "delivered", nil, owner_lease: first.owner_lease)

    assert rows(
             ctx.db,
             "SELECT id FROM row_reaction_actions WHERE eventId='assignment-start:asg_held'"
           ) == []

    DB.query(
      ctx.db,
      "DELETE FROM row_reaction_events WHERE eventId='assignment-start:asg_held'",
      []
    )

    assert %{"eventId" => _} =
             transfer(ctx.db, %{
               principal: {:user, "owner"},
               params: %{
                 from_session_key: "old",
                 to_session_key: "successor",
                 idempotency_key: "legacy-custody"
               }
             })

    second = claim_assignment_turn(ctx.db, "successor", "legacy-successor")

    assert rows(
             ctx.db,
             "SELECT eventId FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
           ) == []

    assert :ok =
             Ledger.finish(ctx.db, second.seq, "delivered", nil, owner_lease: second.owner_lease)
  end

  @tag start_law: true
  test "an inconsistent captured start still refuses without rewriting history", ctx do
    first = claim_assignment_turn(ctx.db, "old", "corrupt-start")

    DB.query(
      ctx.db,
      "UPDATE row_reaction_events SET event=json_set(event,'$.generation',-1) WHERE eventId='assignment-start:asg_held'",
      []
    )

    before =
      rows(
        ctx.db,
        "SELECT event FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
      )

    assert {:error,
            %Tightbeam.RowReactions.CapturedAssignmentStartInvalid{
              message: "inconsistent captured assignment start"
            }} =
             DB.transaction(ctx.db, &Tightbeam.RowReactions.turn_started_in_txn(&1, first.seq))

    assert rows(
             ctx.db,
             "SELECT event FROM row_reaction_events WHERE eventId='assignment-start:asg_held'"
           ) == before
  end

  defp claim_assignment_turn(db, holder, message, carried \\ false) do
    wake_id =
      if carried do
        {:ok, wake} =
          DB.transaction(db, fn txn ->
            Wakes.schedule_in_txn(txn, %{
              session_key: holder,
              origin: "process:tightbeam",
              prompt: "Continue assigned work",
              due_at: 0,
              assignment_id: "asg_held"
            })
          end)

        wake.wake_id
      end

    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: holder,
        message_id: message,
        origin: "process:tightbeam",
        prompt: "Continue assigned work",
        assignment_id: "asg_held",
        wake_id: wake_id
      })

    if wake_id do
      {:ok, _} =
        DB.query(db, "UPDATE wakes SET state='fired',deliveredTurnSeq=?2 WHERE wakeId=?1", [
          wake_id,
          seq
        ])
    end

    assert {:ok, turn} = Ledger.claim_next(db, holder, "custody-continuity")
    assert turn.seq == seq
    turn
  end

  defp rows(db, sql) do
    assert {:ok, rows} = DB.query(db, sql)
    rows
  end
end
