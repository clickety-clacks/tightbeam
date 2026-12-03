defmodule Tightbeam.DeliveryResponsibilitiesTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    Assignments,
    DB,
    DeliveryResponsibilities,
    Dispatch,
    Model,
    Org,
    Roles,
    Rules,
    Schema,
    SessionPoAssociations,
    WorkItems
  }

  @judgment_words ~w(must required requires should please invalid error forbidden refus denied violat cannot) ++
                    ["not allowed", "blocked by"]

  test "lookup logs a query error when the responsibility store is unavailable" do
    spec = Supervisor.child_spec({DB, path: ":memory:", name: nil}, id: :empty_responsibility_db)
    db = start_supervised!(spec)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert DeliveryResponsibilities.responsibility(
                 db,
                 "private-session-marker",
                 "private-work-marker"
               ) ==
                 "none"
      end)

    assert log =~ "Delivery responsibility lookup failed"
    assert log =~ "no such table"
    refute log =~ "no such table:"
    refute log =~ "private-session-marker"
    refute log =~ "private-work-marker"
  end

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1),('other',0,1),('admin',1,1)"
      )

    session(db, Org.personal_session_key("owner"), "owner", kind: "main")
    session(db, Org.personal_session_key("other"), "other", kind: "main")

    for {key, owner, archetype} <- [
          {"pdo-a", "owner", "agentic-engineering.pdo"},
          {"pdo-b", "owner", "agentic-engineering.pdo"},
          {"successor-a", "owner", "agentic-engineering.coder"},
          {"lane-a", "owner", "agentic-engineering.coder"},
          {"lane-b", "owner", "agentic-engineering.coder"},
          {"worker-a", "owner", "agentic-engineering.coder"},
          {"peer", "owner", "agentic-engineering.coder"},
          {"consult-po", "owner", "agentic-engineering.product-owner"},
          {"intake-pdo", "owner", "agentic-engineering.pdo"},
          {"office-orchestrator", "owner", "agentic-engineering.orchestrator"},
          {"reviewer", "owner", "agentic-engineering.reviewer-code"},
          {"foreign-pdo", "other", "agentic-engineering.pdo"},
          {"foreign-worker", "other", "agentic-engineering.coder"}
        ] do
      session(db, key, owner, archetype: archetype)
    end

    for {id, owner} <- [
          {"wi_a1", "owner"},
          {"wi_a2", "owner"},
          {"wi_b1", "owner"},
          {"wi_foreign", "other"}
        ] do
      item(db, id, owner)
    end

    Roles.create!(db, "product-owner:a", "owner", "pdo-a")
    Roles.create!(db, "product-owner:b", "owner", "pdo-b")

    %{db: db}
  end

  test "one explicit link belongs to the exact item and may be reused", %{db: db} do
    assert %{deliveryOwnerSessionKey: "pdo-a"} = set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")
    assert %{deliveryOwnerSessionKey: "pdo-a"} = set_owner(db, {:user, "owner"}, "wi_a2", "pdo-a")

    for work_item_id <- ["wi_a1", "wi_a2"] do
      assert %{
               "workItemId" => ^work_item_id,
               "ownerUserId" => "owner",
               "accountableSessionKey" => "pdo-a",
               "deliveryState" => "current"
             } = DeliveryResponsibilities.current_owner(db, work_item_id)

      item =
        WorkItems.__handle__(db, "work-item-get", work_item_call({:user, "owner"}, work_item_id))

      assert item.workItem.deliveryOwnerSessionKey == "pdo-a"
    end

    refute DeliveryResponsibilities.current_owner(db, "wi_b1")
  end

  test "owner updates retain ordinary work-item principal checks without a field-specific permission",
       %{db: db} do
    for principal <- [
          {:user, "owner"},
          {:user, "admin"},
          {:session, "peer"},
          {:session, "foreign-worker"}
        ] do
      assert %{deliveryOwnerSessionKey: "pdo-a"} = set_owner(db, principal, "wi_a1", "pdo-a")
      assert %{deliveryOwnerSessionKey: "pdo-b"} = set_owner(db, principal, "wi_a1", "pdo-b")
      assert %{deliveryOwnerSessionKey: nil} = set_owner(db, principal, "wi_a1", nil)
    end

    call = %{
      verb: "work-item-update",
      origin: "process:test",
      principal: {:process, "test"},
      params: %{work_item_id: "wi_a1", delivery_owner_session_key: "pdo-a"}
    }

    assert %{deliveryOwnerSessionKey: "pdo-a"} =
             WorkItems.__handle__(db, "work-item-update", call)

    assert DeliveryResponsibilities.current_owner(db, "wi_a1")["accountableSessionKey"] == "pdo-a"
  end

  test "staffing-owner facts are stated as neutral FYIs on the opened assignment", %{db: db} do
    assert %{id: missing_id, workItemId: "wi_a1", fyi: [missing]} =
             assign(db, {:session, "peer"}, "worker-a", "wi_a1")

    assert missing == fyi("work item wi_a1 has no recorded delivery owner")

    set_owner(db, {:session, "peer"}, "wi_a1", "pdo-a")

    assert %{fyi: [mismatch]} =
             assign(db, {:session, "pdo-a"}, "worker-a", "wi_a1",
               delivery_owner_ref: "session:pdo-b"
             )

    assert mismatch ==
             fyi(
               "work item wi_a1 records delivery owner session:pdo-a; this call names session:pdo-b"
             )

    {:ok, _} = DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey='pdo-a'")

    assert %{fyi: [unavailable]} = assign(db, {:session, "peer"}, "worker-a", "wi_a1")

    assert unavailable ==
             fyi("work item wi_a1 records delivery owner session:pdo-a, whose session is retired")

    for line <- [missing, mismatch, unavailable], word <- @judgment_words do
      refute String.contains?(String.downcase(line), word)
    end

    assert %{fyi: [^missing]} =
             Assignments.__handle__(db, "assignment-get", %{
               verb: "assignment-get",
               origin: "user:owner",
               principal: {:user, "owner"},
               session_key: nil,
               params: %{assignment_id: missing_id}
             })

    assert {:ok, [[stored]]} =
             DB.query(
               db,
               "SELECT fyi FROM record_fyis WHERE recordKind='assignment' AND recordId=?1",
               [missing_id]
             )

    assert JSON.decode!(stored) == [missing]
  end

  test "role names, shared human ownership, and ancestry do not elect an owner", %{db: db} do
    assert %{fyi: [missing]} = assign(db, {:session, "pdo-a"}, "worker-a", "wi_a1")
    assert missing == fyi("work item wi_a1 has no recorded delivery owner")
    assert is_nil(DeliveryResponsibilities.current_owner(db, "wi_a1"))

    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")
    {:ok, _} = DB.query(db, "UPDATE sessions SET spawnedBy='pdo-a' WHERE sessionKey='peer'")

    for caller <- ["peer", "foreign-worker"] do
      assert %{openedBySession: ^caller, holderKey: "worker-a"} =
               assign(db, {:session, caller}, "worker-a", "wi_a1")

      assert DeliveryResponsibilities.current_owner(db, "wi_a1")["accountableSessionKey"] ==
               "pdo-a"
    end
  end

  test "published delivery facts describe the direct owner and exact-item custody", %{db: db} do
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")
    assign(db, {:session, "pdo-a"}, "lane-a", "wi_a1")

    call = production_call("assign", {:session, "lane-a"}, "lane-a", "wi_a1")

    assert %{
             matched: true,
             facts: [
               {"work_item.has_delivery_owner", true},
               {"caller.delivery_responsibility", "delegated"},
               {"target.delivery_responsibility", "delegated"},
               {"assign.delegates_delivery", false}
             ]
           } =
             Rules.condition_evidence(
               db,
               call,
               [
                 %{fact: "work_item.has_delivery_owner", op: "eq", value: true},
                 %{fact: "caller.delivery_responsibility", op: "eq", value: "delegated"},
                 %{fact: "target.delivery_responsibility", op: "eq", value: "delegated"},
                 %{fact: "assign.delegates_delivery", op: "eq", value: false}
               ]
             )

    unowned_call = production_call("assign", {:session, "peer"}, "peer", "wi_a2")

    assert %{
             matched: true,
             facts: [
               {"work_item.has_delivery_owner", false},
               {"caller.delivery_responsibility", "none"},
               {"target.delivery_responsibility", "none"}
             ]
           } =
             Rules.condition_evidence(
               db,
               unowned_call,
               [
                 %{fact: "work_item.has_delivery_owner", op: "eq", value: false},
                 %{fact: "caller.delivery_responsibility", op: "eq", value: "none"},
                 %{fact: "target.delivery_responsibility", op: "eq", value: "none"}
               ]
             )
  end

  test "owner may hold a lawful assignment while human control remains itemless", %{db: db} do
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")

    assert %{holderKey: "pdo-a", workItemId: "wi_a1"} =
             assign(db, {:session, "pdo-a"}, "pdo-a", "wi_a1")

    before = count(db, "assignments")

    assert %{holderKey: "worker-a", workItemId: "wi_a1"} =
             assign(db, {:user, "owner"}, "worker-a", "wi_a1")

    assert count(db, "assignments") == before + 1

    assert %{holderKey: "worker-a", workItemId: nil} =
             assign(db, {:user, "owner"}, "worker-a", nil)

    after_success = count(db, "assignments")

    assert %{holderKey: "worker-a", workItemId: "wi_a2", fyi: [missing]} =
             assign(db, {:user, "owner"}, "worker-a", "wi_a2")

    assert missing == fyi("work item wi_a2 has no recorded delivery owner")
    assert count(db, "assignments") == after_success + 1
  end

  test "API intake admits first assign and dispatch without a reminder rail", %{db: db} do
    for verb <- ["assign", "dispatch"], principal <- [{:user, "owner"}, {:session, "peer"}] do
      item = api_item(db)

      assert {:ok, [[nil]]} =
               DB.query(db, "SELECT routingWakeId FROM work_items WHERE id=?1", [item.id])

      assert %{holderKey: "worker-a"} = assign(db, principal, "worker-a", item.id, verb: verb)
      assert is_nil(DeliveryResponsibilities.current_owner(db, item.id))
    end
  end

  test "nil reminder provenance does not admit raw, unattributed, foreign or owner-ref intake", %{
    db: db
  } do
    # An ownerless item is stated as an FYI on the opened assignment; none of
    # these intakes records an owner.
    assert %{fyi: [missing]} = assign(db, {:user, "owner"}, "worker-a", "wi_a1")
    assert missing == fyi("work item wi_a1 has no recorded delivery owner")
    assert is_nil(DeliveryResponsibilities.current_owner(db, "wi_a1"))

    unattributed = api_item(db)

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE work_items SET createdByUser=NULL,createdBySession=NULL WHERE id=?1",
               [unattributed.id]
             )

    assert %{fyi: [missing]} = assign(db, {:user, "owner"}, "worker-a", unattributed.id)
    assert missing == fyi("work item #{unattributed.id} has no recorded delivery owner")
    assert is_nil(DeliveryResponsibilities.current_owner(db, unattributed.id))

    item = api_item(db)

    assert %{fyi: [missing]} = assign(db, {:session, "foreign-worker"}, "foreign-worker", item.id)
    assert missing == fyi("work item #{item.id} has no recorded delivery owner")
    assert is_nil(DeliveryResponsibilities.current_owner(db, item.id))

    assert %{fyi: [_ | _]} =
             assign(db, {:user, "owner"}, "worker-a", item.id, delivery_owner_ref: "pdo-a")

    assert is_nil(DeliveryResponsibilities.current_owner(db, item.id))
  end

  test "API provenance never overrides canceled, mismatched or missing reminder references", %{
    db: db
  } do
    for status <- ["canceled", "mismatched", "missing"] do
      item = api_item(db)

      assert {:ok, wake} =
               DB.transaction(db, fn txn ->
                 Tightbeam.Wakes.schedule_in_txn(txn, %{
                   session_key: Org.personal_session_key("owner"),
                   origin: "process:tightbeam",
                   prompt: "Legacy reminder",
                   due_at: System.system_time(:millisecond) + 60_000,
                   work_item_id: if(status == "mismatched", do: "wi_a1", else: item.id)
                 })
               end)

      assert {:ok, _} =
               DB.query(db, "UPDATE work_items SET routingWakeId=?2 WHERE id=?1", [
                 item.id,
                 wake.wake_id
               ])

      if status == "missing" do
        assert {:ok, _} = DB.query(db, "DELETE FROM wakes WHERE wakeId=?1", [wake.wake_id])
      end

      if status == "canceled" do
        assert {:ok, true} =
                 DB.transaction(db, fn txn ->
                   command = %{
                     wake_id: wake.wake_id,
                     requester: %{kind: "process", id: "tightbeam:row-reactions"},
                     reason_kind: "superseded",
                     causal_source: %{kind: "wake", id: wake.wake_id}
                   }

                   {:ok, outcome} =
                     Tightbeam.Wakes.public_cancellation_outcome_in_txn(txn, command)

                   Tightbeam.Wakes.cancel_in_txn(txn, Map.put(command, :outcome, outcome))
                 end)
      end

      assert %{fyi: [missing]} = assign(db, {:user, "owner"}, "worker-a", item.id)
      assert missing == fyi("work item #{item.id} has no recorded delivery owner")
    end
  end

  test "nil-pointer API intake still obeys elected engineering delivery and topology rules", %{
    db: db
  } do
    item = api_item(db)

    tmp =
      Path.join(
        System.tmp_dir!(),
        "no-reminder-owner-rules-#{System.unique_integer([:positive])}"
      )

    load_delivery_rules!(tmp)
    File.rm!(Path.join(tmp, "identity/rules/row-reaction-work-items.toml"))
    Rules.load!(tmp, ["spawn", "assign", "dispatch"])
    on_exit(fn -> File.rm_rf!(tmp) end)

    for verb <- ["assign", "dispatch"] do
      assert {:error, %{code: "rule_denied"}} =
               Dispatch.dispatch(
                 db,
                 assignment_handlers(db),
                 production_call(verb, {:user, "owner"}, "worker-a", item.id)
               )
    end
  end

  defp api_item(db) do
    WorkItems.__handle__(db, "work-item-create", %{
      verb: "work-item-create",
      principal: {:user, "owner"},
      origin: "user:owner",
      params: %{title: "API intake"}
    })
  end

  test "authenticated unlinked control survives intake and is not creator-only", %{db: db} do
    item =
      WorkItems.__handle__(db, "work-item-create", %{
        verb: "work-item-create",
        principal: {:session, "pdo-a"},
        origin: "agent:pdo-a",
        params: %{title: "Existing unlinked control"}
      })

    assert %{holderKey: "worker-a"} =
             intake = assign(db, {:user, "owner"}, "worker-a", item.id)

    refute Map.has_key?(intake, :fyi)

    assert {:ok, [[nil]]} =
             DB.query(db, "SELECT routingWakeId FROM work_items WHERE id=?1", [item.id])

    assert %{holderKey: "lane-a"} = control = assign(db, {:session, "peer"}, "lane-a", item.id)
    refute Map.has_key?(control, :fyi)
    assert is_nil(DeliveryResponsibilities.current_owner(db, item.id))

    before = count(db, "assignments")

    # Outside authenticated intake, the ownerless item is stated as an FYI.
    assert %{holderKey: "foreign-worker", fyi: [missing]} =
             assign(db, {:session, "foreign-worker"}, "foreign-worker", item.id)

    assert missing == fyi("work item #{item.id} has no recorded delivery owner")
    assert count(db, "assignments") == before + 1
  end

  test "missing references, unavailable owners, and mismatched owner refs are named", %{db: db} do
    assert %{holderKey: "worker-a", workItemId: nil} =
             assign(db, {:session, "pdo-a"}, "worker-a", nil)

    assert %{code: "work_item_required"} =
             assign(db, {:session, "pdo-a"}, "worker-a", 123)

    assert %{code: "unknown_work_item", message: message} =
             assign(db, {:session, "pdo-a"}, "worker-a", "wi_missing")

    assert message =~ "wi_missing"
    assert message =~ "correct the item reference"

    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")

    assert %{fyi: [mismatch]} =
             assign(db, {:session, "pdo-a"}, "worker-a", "wi_a1",
               delivery_owner_ref: "session:successor-a"
             )

    assert mismatch ==
             fyi(
               "work item wi_a1 records delivery owner session:pdo-a; this call names session:successor-a"
             )

    {:ok, _} = DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey='pdo-a'")

    assert %{fyi: [unavailable]} = assign(db, {:session, "peer"}, "worker-a", "wi_a1")

    assert unavailable ==
             fyi("work item wi_a1 records delivery owner session:pdo-a, whose session is retired")
  end

  test "sessions can staff without becoming the delivery owner", %{db: db} do
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")
    before = count(db, "assignments")

    assert %{openedBySession: "peer", holderKey: "worker-a"} =
             assign(db, {:session, "peer"}, "worker-a", "wi_a1",
               delivery_owner_ref: "session:pdo-a"
             )

    assert count(db, "assignments") == before + 1
    assert DeliveryResponsibilities.responsibility(db, "peer", "wi_a1") == "none"

    assert %{holderKey: "worker-a"} = assign(db, {:session, "pdo-a"}, "worker-a", "wi_a1")
  end

  test "only an active open exact-item holder carries staffing responsibility", %{db: db} do
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")
    set_owner(db, {:user, "owner"}, "wi_b1", "pdo-b")

    lane = assign(db, {:session, "pdo-a"}, "lane-a", "wi_a1")
    assert DeliveryResponsibilities.responsibility(db, "lane-a", "wi_a1") == "delegated"
    assert DeliveryResponsibilities.responsibility(db, "lane-a", "wi_b1") == "none"

    assert %{openedBySession: "lane-a", holderKey: "worker-a"} =
             assign(db, {:session, "lane-a"}, "worker-a", "wi_b1")

    child = assign(db, {:session, "lane-a"}, "worker-a", "wi_a1")
    assert DeliveryResponsibilities.responsibility(db, "worker-a", "wi_a1") == "delegated"

    close_assignment(db, lane.id, "pdo-a")

    assert DeliveryResponsibilities.responsibility(db, "lane-a", "wi_a1") == "none"

    assert %{openedBySession: "lane-a", holderKey: "lane-b"} =
             assign(db, {:session, "lane-a"}, "lane-b", "wi_a1")

    assert %{holderKey: "peer"} = assign(db, {:session, "worker-a"}, "peer", "wi_a1")
    assert DeliveryResponsibilities.responsibility(db, "worker-a", "wi_a1") == "delegated"

    assert {:ok, [["open"]]} =
             DB.query(db, "SELECT state FROM assignments WHERE id=?1", [child.id])
  end

  test "completed and revoked assignments stop carrying responsibility", %{db: db} do
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")

    completed =
      assign(db, {:session, "pdo-a"}, "lane-a", "wi_a1", effect_kind: "coordination")

    assert %{assignment: %{state: "closed", outcome: "completed"}} =
             Assignments.__handle__(db, "attest", %{
               verb: "attest",
               origin: "agent:lane-a",
               principal: {:session, "lane-a"},
               session_key: nil,
               params: %{
                 assignment_id: completed.id,
                 kind: "completion"
               }
             })

    assert DeliveryResponsibilities.responsibility(db, "lane-a", "wi_a1") == "none"

    revoked = assign(db, {:session, "pdo-a"}, "lane-b", "wi_a1")
    close_assignment(db, revoked.id, "pdo-a")
    assert DeliveryResponsibilities.responsibility(db, "lane-b", "wi_a1") == "none"

    for holder <- ["lane-a", "lane-b"] do
      assert %{openedBySession: ^holder, holderKey: "worker-a"} =
               assign(db, {:session, holder}, "worker-a", "wi_a1")
    end
  end

  test "owner replacement preserves active lanes and never rewrites attribution", %{db: db} do
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")
    lane = assign(db, {:session, "pdo-a"}, "lane-a", "wi_a1")

    assert %{deliveryOwnerSessionKey: "successor-a"} =
             set_owner(db, {:user, "owner"}, "wi_a1", "successor-a")

    assert DeliveryResponsibilities.current_owner(db, "wi_a1")["accountableSessionKey"] ==
             "successor-a"

    assert DeliveryResponsibilities.responsibility(db, "lane-a", "wi_a1") == "delegated"

    assert %{assignment: %{state: "open"}} =
             Assignments.__handle__(db, "attest", %{
               verb: "attest",
               origin: "agent:lane-a",
               principal: {:session, "lane-a"},
               session_key: nil,
               params: %{assignment_id: lane.id, kind: "progress", note: "Owner link replaced."}
             })

    assert %{holderKey: "worker-a"} = assign(db, {:session, "lane-a"}, "worker-a", "wi_a1")

    assert %{openedBySession: "pdo-a", holderKey: "peer"} =
             assign(db, {:session, "pdo-a"}, "peer", "wi_a1")

    assert {:ok, [["pdo-a", "lane-a"]]} =
             DB.query(db, "SELECT openedBySession,holderKey FROM assignments WHERE id=?1", [
               lane.id
             ])
  end

  test "PO association edits cannot stale or move a direct item owner", %{db: db} do
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")

    assert %{"association" => %{"revision" => 1}} =
             associate(db, {:user, "owner"}, "pdo-a", "product-owner:a", "association-a")

    assert %{"association" => %{"revision" => 2}} =
             associate(db, {:user, "owner"}, "pdo-a", "product-owner:b", "association-b")

    assert DeliveryResponsibilities.current_owner(db, "wi_a1")["deliveryState"] == "current"

    assert DeliveryResponsibilities.current_owner(db, "wi_a1")["accountableSessionKey"] ==
             "pdo-a"
  end

  test "dispatch refusals name the one-call handoff and that route succeeds", %{db: db} do
    tmp =
      Path.join(System.tmp_dir!(), "delivery-handoff-rules-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp) end)
    load_delivery_rules!(tmp)
    handlers = assignment_handlers(db)

    item =
      WorkItems.__handle__(db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:owner",
        principal: {:user, "owner"},
        params: %{title: "Ownerless production intake"}
      })

    assert %{id: item_id} = item

    assert {:error,
            %{
              code: "rule_denied",
              rule: "engineering-dispatch-production-needs-delivery-owner",
              message: missing_owner
            }} =
             Dispatch.dispatch(
               db,
               handlers,
               production_call("dispatch", {:user, "owner"}, "worker-a", item_id)
             )

    assert missing_owner =~ "work-item-handoff --work-item #{item_id}"
    assert missing_owner =~ "--delivery-owner <sessionKey>"
    assert missing_owner =~ "--brief"
    refute missing_owner =~ "work-item-update --delivery-owner"

    handoff = fn brief ->
      Dispatch.dispatch(db, handlers, %{
        verb: "work-item-handoff",
        origin: "user:owner",
        principal: {:user, "owner"},
        params: %{
          work_item_id: item_id,
          delivery_owner_session_key: "pdo-a",
          brief: brief
        }
      })
    end

    first_brief = "The product office accepts this item and owns its delivery."

    assert {:ok, %{created: false, wakeScheduled: true, workItem: handed_off}} =
             handoff.(first_brief)

    assert handed_off.deliveryOwnerSessionKey == "pdo-a"

    assert {:ok, [["pdo-a", first_prompt]]} =
             DB.query(
               db,
               "SELECT sessionKey,prompt FROM wakes WHERE work_item_id=?1 AND prompt LIKE 'Delivery-owner handoff for work item %'",
               [item_id]
             )

    assert first_prompt =~ first_brief

    second_brief = "The office confirms its delivery plan."

    assert {:ok, %{created: false, wakeScheduled: true, workItem: second_handoff}} =
             handoff.(second_brief)

    assert second_handoff.deliveryOwnerSessionKey == "pdo-a"

    assert {:ok, [[2]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE work_item_id=?1 AND prompt LIKE 'Delivery-owner handoff for work item %'",
               [item_id]
             )

    assert {:ok, [[card_id, "pdo-a", "owner", "coordination"]]} =
             DB.query(
               db,
               """
               SELECT a.id,a.holderKey,a.openedByUser,e.effectKind
               FROM assignments a JOIN assignment_effects e ON e.assignmentId=a.id
               WHERE a.workItemId=?1 AND a.state='open'
               """,
               [item_id]
             )

    assert {:ok, [[2]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND prompt LIKE 'Delivery-owner handoff for work item %'",
               [card_id]
             )
  end

  test "production and linked reviews refuse office archetypes while coder work and coordination remain available",
       %{db: db} do
    tmp =
      Path.join(System.tmp_dir!(), "office-target-rules-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp) end)
    load_delivery_rules!(tmp)
    handlers = assignment_handlers(db)
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")

    topology =
      assign(db, {:session, "pdo-a"}, "lane-a", "wi_a1", effect_kind: "coordination")

    assert %{attest: %{verdictKind: "topology-decided"}} =
             attest_verdict(db, "lane-a", topology.id, "topology-decided")

    assert {:ok, producer} =
             Dispatch.dispatch(
               db,
               handlers,
               production_call("assign", {:user, "owner"}, "worker-a", "wi_a1")
             )

    before = count(db, "assignments")
    wakes_before = count(db, "wakes")

    for {target, archetype} <- [
          {"consult-po", "agentic-engineering.product-owner"},
          {"intake-pdo", "agentic-engineering.pdo"},
          {"office-orchestrator", "agentic-engineering.orchestrator"}
        ],
        verb <- ["assign", "dispatch"],
        effect <- ["code", "review"] do
      rule = "engineering-#{verb}-production-office-target-refused"

      call =
        production_call(verb, {:user, "owner"}, target, "wi_a1")
        |> put_in([:params, :effect_kind], effect)

      call =
        if effect == "review",
          do: put_in(call, [:params, :reviews_assignment_id], producer.id),
          else: call

      assert {:error, %{code: "rule_denied", rule: ^rule}} =
               Dispatch.dispatch(db, handlers, call),
             "#{archetype} #{verb} #{effect} must be refused"
    end

    assert count(db, "assignments") == before
    assert count(db, "wakes") == wakes_before

    assert {:ok, %{holderKey: "peer", effectKind: "code"}} =
             Dispatch.dispatch(
               db,
               handlers,
               production_call("assign", {:user, "owner"}, "peer", "wi_a1")
             )

    assert {:ok, %{holderKey: "reviewer", effectKind: "review"}} =
             Dispatch.dispatch(
               db,
               handlers,
               production_call("assign", {:user, "owner"}, "reviewer", "wi_a1")
               |> put_in([:params, :effect_kind], "review")
               |> put_in([:params, :reviews_assignment_id], producer.id)
             )

    for target <- ["consult-po", "intake-pdo", "office-orchestrator"] do
      assert {:ok, %{holderKey: ^target, effectKind: "coordination"}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call("assign", {:user, "owner"}, target, "wi_a1")
                 |> put_in([:params, :effect_kind], "coordination")
               )
    end
  end

  test "loaded engineering rules require owner and topology even with an authentic routing bracket",
       %{db: db} do
    tmp =
      Path.join(System.tmp_dir!(), "delivery-routing-rules-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp) end)
    load_delivery_rules!(tmp)
    handlers = assignment_handlers(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT OR IGNORE INTO hosts(name,baseDir) VALUES('synthetic-host','/synthetic-only')"
      )

    item =
      WorkItems.__handle__(db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:owner",
        principal: {:user, "owner"},
        params: %{title: "Authentic engineering intake"}
      })

    assert %{id: item_id} = item

    assert {:ok, [[1]]} =
             DB.query(
               db,
               """
               SELECT 1 FROM work_items wi JOIN wakes w ON w.wakeId=wi.routingWakeId
               WHERE wi.id=?1 AND wi.deliveryOwnerSessionKey IS NULL
                 AND w.work_item_id=wi.id AND w.origin='process:tightbeam'
                 AND w.sessionKey=?2 AND w.state='pending'
               """,
               [item_id, Org.personal_session_key("owner")]
             )

    before = count(db, "assignments")
    wakes_before = count(db, "wakes")

    for verb <- ["assign", "dispatch"],
        principal <- [{:user, "owner"}, {:session, "peer"}],
        {effect, rule_kind} <- [{"code", "production"}, {"coordination", "labeled-coordination"}] do
      rule = "engineering-#{verb}-#{rule_kind}-needs-delivery-owner"

      assert {:error, %{code: "rule_denied", rule: ^rule, message: message}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call(verb, principal, "worker-a", item_id)
                 |> put_in([:params, :effect_kind], effect)
               )

      assert message =~ item_id
      refute message =~ "human owner/admin"

      if rule in [
           "engineering-assign-production-needs-delivery-owner",
           "engineering-dispatch-production-needs-delivery-owner"
         ] do
        assert message =~ "work-item-handoff --work-item #{item_id}"
        assert message =~ "--delivery-owner <sessionKey>"
        assert message =~ "--brief"
        refute message =~ "work-item-update --delivery-owner"
      else
        assert message =~ "Set the intended owner explicitly"
        assert message =~ "work-item-update --delivery-owner"
      end
    end

    assert count(db, "assignments") == before
    assert count(db, "wakes") == wakes_before

    # Real coordination and linked review still admit before the link exists.
    intake =
      production_call("assign", {:user, "owner"}, "intake-pdo", item_id)
      |> put_in([:params, :effect_kind], "coordination")

    assert {:ok, coordination} = Dispatch.dispatch(db, handlers, intake)

    consultation =
      production_call("dispatch", {:user, "owner"}, "consult-po", item_id)
      |> put_in([:params, :effect_kind], "coordination")

    assert {:ok, %{holderKey: "consult-po"}} = Dispatch.dispatch(db, handlers, consultation)

    review =
      production_call("assign", {:user, "owner"}, "reviewer", item_id)
      |> put_in([:params, :effect_kind], "review")
      |> put_in([:params, :reviews_assignment_id], coordination.id)

    assert {:ok, %{holderKey: "reviewer"}} = Dispatch.dispatch(db, handlers, review)

    assert {:ok, %{holderKey: "reviewer"}} =
             Dispatch.dispatch(
               db,
               handlers,
               put_in(review, [:params, :effect_kind], "coordination")
             )

    # Existing intake assignments do not let production bypass the loaded rule.
    for verb <- ["assign", "dispatch"], effect <- ["code", "coordination"] do
      assert {:error, %{code: "rule_denied"}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call(verb, {:user, "owner"}, "worker-a", item_id)
                 |> put_in([:params, :effect_kind], effect)
               )
    end

    assert %{deliveryOwnerSessionKey: "pdo-a"} = set_owner(db, {:user, "owner"}, item_id, "pdo-a")

    for verb <- ["assign", "dispatch"], effect <- ["code", "coordination"] do
      rule_kind = if effect == "code", do: "production", else: "labeled-coordination"
      rule = "engineering-#{verb}-#{rule_kind}-needs-topology"

      assert {:error, %{code: "rule_denied", rule: ^rule}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call(verb, {:user, "owner"}, "worker-a", item_id)
                 |> put_in([:params, :effect_kind], effect)
               )
    end

    assert %{attest: %{verdictKind: "topology-decided"}} =
             attest_verdict(db, "intake-pdo", coordination.id, "topology-decided")

    for verb <- ["assign", "dispatch"], effect <- ["code", "coordination"] do
      assert {:ok, %{holderKey: "worker-a", workItemId: ^item_id}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call(verb, {:user, "owner"}, "worker-a", item_id)
                 |> put_in([:params, :effect_kind], effect)
               )
    end

    # Coordination with returned topology and genuine linked review remain reachable.
    for verb <- ["assign", "dispatch"] do
      call =
        production_call(verb, {:user, "owner"}, "worker-a", item_id)
        |> put_in([:params, :effect_kind], "coordination")

      assert {:ok, %{holderKey: "worker-a"}} = Dispatch.dispatch(db, handlers, call)

      assert {:ok, %{holderKey: "peer"}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call(verb, {:user, "owner"}, "peer", item_id)
               )
    end

    owner_review = %{review | session_key: "worker-a"}
    assert {:ok, %{holderKey: "worker-a"}} = Dispatch.dispatch(db, handlers, owner_review)

    # Production work may target the accountable delivery owner.
    for {verb, target} <- [{"assign", "successor-a"}, {"dispatch", "foreign-worker"}] do
      assert %{deliveryOwnerSessionKey: ^target} =
               set_owner(db, {:user, "owner"}, item_id, target)

      assert {:ok, %{holderKey: ^target, workItemId: ^item_id}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call(verb, {:user, "owner"}, target, item_id)
               )
    end

    # Production work may target another available session once owner and topology are set.
    for verb <- ["assign", "dispatch"] do
      assert {:ok, %{holderKey: "lane-b", workItemId: ^item_id}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call(verb, {:user, "owner"}, "lane-b", item_id)
               )
    end
  end

  test "assignment and dispatch share admission while intake and linked review stay reachable", %{
    db: db
  } do
    tmp = Path.join(System.tmp_dir!(), "delivery-rules-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(tmp) end)
    load_delivery_rules!(tmp)
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")

    topology = assign(db, {:session, "pdo-a"}, "lane-a", "wi_a1")

    assert %{attest: %{verdictKind: "topology-decided"}} =
             attest_verdict(db, "lane-a", topology.id, "topology-decided")

    handlers = assignment_handlers(db)
    before = count(db, "assignments")
    wakes_before = count(db, "wakes")

    {:ok, []} =
      DB.query(
        db,
        "INSERT OR IGNORE INTO hosts(name,baseDir) VALUES('synthetic-host','/synthetic-only')"
      )

    for caller <- ["peer", "foreign-worker"] do
      assert {:ok, %{openedBySession: ^caller, holderKey: "worker-a"}} =
               Dispatch.dispatch(
                 db,
                 handlers,
                 production_call("assign", {:session, caller}, "worker-a", "wi_a1")
               )
    end

    assert count(db, "assignments") == before + 2
    assert count(db, "wakes") >= wakes_before
    set_owner(db, {:user, "owner"}, "wi_a2", "pdo-b")
    {:ok, _} = DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey='pdo-b'")
    before = count(db, "assignments")
    wakes_before = count(db, "wakes")

    # The substrate states an ownerless item as an FYI; the loaded engineering
    # rules still refuse production staffing on it.
    for {verb, rule} <- [
          {"assign", "engineering-assign-production-needs-delivery-owner"},
          {"dispatch", "engineering-dispatch-production-needs-delivery-owner"}
        ] do
      call = production_call(verb, {:session, "peer"}, "worker-a", "wi_b1")

      assert {:error, %{code: "rule_denied", rule: ^rule}} =
               Dispatch.dispatch(db, handlers, call)

      assert count(db, "assignments") == before
      assert count(db, "wakes") == wakes_before
    end

    # No loaded rule covers a named owner that differs from the recorded one,
    # or a recorded owner whose session is retired: those are admitted with FYIs.
    for {verb, work_item_id, owner_ref, fact} <- [
          {"assign", "wi_a1", "session:successor-a",
           "work item wi_a1 records delivery owner session:pdo-a; this call names session:successor-a"},
          {"dispatch", "wi_a1", "session:successor-a",
           "work item wi_a1 records delivery owner session:pdo-a; this call names session:successor-a"},
          {"assign", "wi_a2", nil,
           "work item wi_a2 records delivery owner session:pdo-b, whose session is retired"},
          {"dispatch", "wi_a2", nil,
           "work item wi_a2 records delivery owner session:pdo-b, whose session is retired"}
        ] do
      call = production_call(verb, {:session, "peer"}, "worker-a", work_item_id)
      call = if owner_ref, do: put_in(call, [:params, :delivery_owner_ref], owner_ref), else: call
      line = fyi(fact)

      assert {:ok, %{holderKey: "worker-a", workItemId: ^work_item_id, fyi: [^line]}} =
               Dispatch.dispatch(db, handlers, call)
    end

    assert count(db, "assignments") == before + 4

    assert {:ok, %{holderKey: "worker-a"}} =
             Dispatch.dispatch(
               db,
               handlers,
               production_call("assign", {:session, "pdo-a"}, "worker-a", "wi_a1")
             )

    owner_dispatch = production_call("dispatch", {:session, "pdo-a"}, "peer", "wi_a1")

    assert {:ok, %{rumination_required: true, id: owner_assignment_id, workItemId: "wi_a1"}} =
             Dispatch.dispatch(db, handlers, owner_dispatch)

    pending_dispatch = production_call("dispatch", {:session, "pdo-a"}, "peer", "wi_a1")

    assert {:ok,
            %{
              rumination_required: true,
              rumination_status: :pending,
              state: "open",
              workItemId: "wi_a1"
            }} =
             Dispatch.dispatch(db, handlers, pending_dispatch)

    assert [owner_rumination] =
             Enum.filter(Tightbeam.Wakes.list_pending(db), fn wake ->
               wake.rumination and wake.work_item_id == "wi_a1" and
                 wake.creator_session_key == "pdo-a"
             end)

    assert {:ok, []} =
             DB.query(db, "UPDATE wakes SET state='fired',firedAt=?2 WHERE wakeId=?1", [
               owner_rumination.wake_id,
               System.system_time(:millisecond)
             ])

    assert Tightbeam.Wakes.rumination_exists?(db, "wi_a1", "pdo-a")

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM wakes WHERE rumination=1 AND work_item_id='wi_a1' AND creatorSessionKey='pdo-a' AND state='fired'"
             )

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM assignments WHERE id=?1 AND holderKey='peer' AND workItemId='wi_a1'",
               [owner_assignment_id]
             )

    delegated_dispatch = production_call("dispatch", {:session, "lane-a"}, "worker-a", "wi_a1")

    assert {:ok, %{rumination_required: true, holderKey: "worker-a"}} =
             Dispatch.dispatch(db, handlers, delegated_dispatch)

    set_owner(db, {:user, "owner"}, "wi_b1", "peer")

    intake = production_call("dispatch", {:session, "peer"}, "intake-pdo", "wi_b1")
    intake = put_in(intake, [:params, :effect_kind], "coordination")

    assert {:ok, %{rumination_required: true, workItemId: "wi_b1"}} =
             Dispatch.dispatch(db, handlers, intake)

    consultation = production_call("dispatch", {:session, "peer"}, "consult-po", "wi_b1")
    consultation = put_in(consultation, [:params, :effect_kind], "coordination")

    assert {:ok, %{rumination_required: true, workItemId: "wi_b1"}} =
             Dispatch.dispatch(db, handlers, consultation)

    producer = assign(db, {:session, "pdo-a"}, "worker-a", "wi_a1")
    producer_id = producer.id

    assert %{holderKey: "reviewer", reviewsAssignmentId: ^producer_id, effectKind: "review"} =
             assign(db, {:session, "peer"}, "reviewer", "wi_a1",
               reviews_assignment_id: producer_id,
               effect_kind: "review"
             )
  end

  test "only the exact internal spawn remedy admits itemless spawn and still checks item refs", %{
    db: db
  } do
    set_owner(db, {:user, "owner"}, "wi_a1", "pdo-a")

    assert {:ok, {:ok, :ok, mismatch, itemless_ref, spoofed}} =
             DB.transaction(db, fn txn ->
               remedy = %{
                 verb: "spawn",
                 origin: "remedy:review-before-merge",
                 session_key: nil,
                 principal: {:remedy, %{action: "spawn", owner: "owner"}},
                 params: %{}
               }

               linked = %{
                 remedy
                 | params: %{
                     work_item_id: "wi_a1",
                     delivery_owner_ref: "session:pdo-a"
                   }
               }

               wrong_link = put_in(linked, [:params, :delivery_owner_ref], "session:lane-a")

               reference_without_item = %{
                 remedy
                 | params: %{delivery_owner_ref: "session:pdo-a"}
               }

               public_origin_only = %{
                 remedy
                 | origin: "remedy:review-before-merge",
                   principal: {:session, "peer"}
               }

               {
                 DeliveryResponsibilities.check_staffing_owner_in_txn(
                   txn,
                   remedy,
                   owner_user_id: "owner"
                 ),
                 DeliveryResponsibilities.check_staffing_owner_in_txn(
                   txn,
                   linked,
                   owner_user_id: "owner"
                 ),
                 DeliveryResponsibilities.check_staffing_owner_in_txn(
                   txn,
                   wrong_link,
                   owner_user_id: "owner"
                 ),
                 DeliveryResponsibilities.check_staffing_owner_in_txn(
                   txn,
                   reference_without_item,
                   owner_user_id: "owner"
                 ),
                 DeliveryResponsibilities.check_staffing_owner_in_txn(
                   txn,
                   public_origin_only,
                   owner_user_id: "owner"
                 )
               }
             end)

    assert {:ok,
            [
              "work item wi_a1 records delivery owner session:pdo-a; this call names session:lane-a"
            ]} = mismatch

    assert %{code: "delivery_owner_reference_requires_work_item"} = itemless_ref
    # Outside the exact internal remedy, itemless spawn is stated as an FYI fact.
    assert {:ok, ["this production staffing names no work item"]} = spoofed
  end

  test "unlinked stores have no recipient or second delivery ledger", %{db: db} do
    assert {:ok, nil} =
             DB.transaction(db, fn txn ->
               DeliveryResponsibilities.current_accountable_recipient_in_txn(
                 txn,
                 "wi_a1",
                 "owner"
               )
             end)

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('assignment_delivery_delegations','delivery_scope_owner_events','work_item_delivery_scope_events')"
             )
  end

  defp set_owner(db, principal, work_item_id, session_key) do
    WorkItems.__handle__(db, "work-item-update", %{
      verb: "work-item-update",
      origin: origin(principal),
      principal: principal,
      session_key: nil,
      params: %{work_item_id: work_item_id, delivery_owner_session_key: session_key}
    })
  end

  defp assign(db, principal, target, work_item_id, options \\ []) do
    verb = Keyword.get(options, :verb, "assign")

    params = %{
      subject: "delivery test #{System.unique_integer([:positive])}",
      idempotency_key: nil,
      work_item_id: work_item_id,
      reviews_assignment_id: Keyword.get(options, :reviews_assignment_id),
      effect_kind: Keyword.get(options, :effect_kind, "code"),
      files: nil
    }

    params =
      Enum.reduce(
        [:delivery_owner_ref, :delivery_owner_session_key],
        params,
        fn key, acc ->
          if Keyword.has_key?(options, key),
            do: Map.put(acc, key, Keyword.fetch!(options, key)),
            else: acc
        end
      )

    Assignments.__handle__(db, verb, %{
      verb: verb,
      origin: origin(principal),
      principal: principal,
      session_key: target,
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000,
      params: Map.put(params, :brief, "Do the exact-item work.")
    })
  end

  defp production_call(verb, principal, target, work_item_id) do
    %{
      verb: verb,
      origin: origin(principal),
      principal: principal,
      session_key: target,
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000,
      params: %{
        subject: "production #{System.unique_integer([:positive])}",
        brief: "Do the exact-item work.",
        idempotency_key: nil,
        work_item_id: work_item_id,
        reviews_assignment_id: nil,
        effect_kind: "code",
        files: nil
      }
    }
  end

  defp assignment_handlers(db) do
    %{
      "assign" => fn call -> Assignments.__handle__(db, "assign", call) end,
      "dispatch" => fn call -> Assignments.__handle__(db, "dispatch", call) end,
      "work-item-handoff" => fn call -> WorkItems.__handle__(db, "work-item-handoff", call) end
    }
  end

  defp attest_verdict(db, holder, assignment_id, verdict_kind) do
    Assignments.__handle__(db, "attest", %{
      verb: "attest",
      origin: "agent:" <> holder,
      principal: {:session, holder},
      session_key: nil,
      params: %{
        assignment_id: assignment_id,
        kind: "verdict",
        verdict_kind: verdict_kind
      }
    })
  end

  defp close_assignment(db, assignment_id, opener) do
    Assignments.__handle__(db, "revoke-assignment", %{
      verb: "revoke-assignment",
      origin: "agent:" <> opener,
      principal: {:session, opener},
      session_key: nil,
      params: %{assignment_id: assignment_id, reason: "withdraw exact-item lane"}
    })
  end

  defp fyi(fact), do: "FYI: " <> fact <> "; decide for yourself whether that is acceptable"

  defp load_delivery_rules!(tmp) do
    rules_dir = Path.join([tmp, "identity", "rules"])
    File.mkdir_p!(rules_dir)

    File.cp!(
      Path.expand("support/fixtures/kungfu/agentic-engineering/rules/delivery.toml", __DIR__),
      Path.join(rules_dir, "delivery.toml")
    )

    Tightbeam.TerminalReactionFixture.load_work_items!(tmp, ["spawn", "assign", "dispatch"])
  end

  defp work_item_call(principal, work_item_id) do
    %{
      verb: "work-item-get",
      origin: origin(principal),
      principal: principal,
      session_key: nil,
      params: %{work_item_id: work_item_id}
    }
  end

  defp count(db, table) do
    {:ok, [[count]]} = DB.query(db, "SELECT COUNT(*) FROM #{table}")
    count
  end

  defp associate(db, principal, session_key, po_role, key) do
    SessionPoAssociations.handle(db, %{
      principal: principal,
      params: %{
        session_key: session_key,
        po_role: po_role,
        idempotency_key: key
      }
    })
  end

  defp origin({:user, user_id}), do: "user:" <> user_id
  defp origin({:session, session_key}), do: "agent:" <> session_key

  defp session(db, key, owner, options \\ []) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: owner,
      origin: "user:" <> owner,
      kind: options[:kind] || "custom",
      archetype: options[:archetype] || "default",
      harness: "fixture",
      provider: "fixture_provider",
      model: Model.new("fixture"),
      host: "synthetic-host"
    })
  end

  defp item(db, id, owner) do
    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO work_items
          (id,title,ownerUserId,state,createdByUser,createdContextKnown,createdAt)
        VALUES (?1,?1,?2,'open',?2,0,1)
        """,
        [id, owner]
      )

    id
  end
end
