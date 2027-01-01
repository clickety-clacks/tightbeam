defmodule Tightbeam.PeopleMessagesTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Devices, Escalation, Model, Org, PeopleMessages, PeopleReadiness, Wakes}

  alias Tightbeam.Firehose.Hub

  @sender "agent:people:sender"
  @relay "agent:people:relay"
  @work "wi-people"
  @owner "fixture-owner"
  @parent "agent:people:parent"

  setup tags do
    if tags[:without_relay],
      do: Application.delete_env(:tightbeam, :people_messaging_enabled),
      else: Application.put_env(:tightbeam, :people_messaging_enabled, true)

    db = :people_messages_test_db
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!(PeopleReadiness)
    :ok = Tightbeam.Schema.ensure_all(db)

    Devices.pair(db, %{
      device_id: "people-device",
      claimed_name: @owner,
      platform: nil,
      model: nil
    })

    parent = if tags[:with_parent], do: @parent
    if parent, do: create_session(db, parent, "other-test-host", nil)
    create_session(db, @sender, "test-host", parent)

    {:ok, []} =
      DB.query(
        db,
        """
        INSERT INTO work_items (id,title,ownerUserId,createdByUser,createdAt)
        VALUES (?1,'Fixture work',?2,?2,1)
        """,
        [@work, @owner]
      )

    %{db: db}
  end

  test "blocking collect returns committed enqueue and reconnect replays the same ID", %{db: db} do
    caller = Task.async(fn -> call(db, @relay, "wait", %{"timeout_ms" => 5_000}) end)
    id = send_request(db, %{})

    assert %{records: [%{"id" => ^id} = record]} = Task.await(caller)
    assert %{records: [^record]} = call(db, @relay, "wait", %{"timeout_ms" => 0})
    assert %{records: [^record]} = call(db, @relay, "collect", %{})
  end

  test "an enqueue between the empty read and park is not lost", %{db: db} do
    caller = wait_after_empty_read(db)
    assert_receive {:empty_snapshot, waiting_pid}
    id = send_request(db, %{})
    send(waiting_pid, :park)

    assert %{records: [%{"id" => ^id}]} = Task.await(caller)
  end

  test "a committed report signals when the next operation can be collected", %{db: db} do
    first = send_request(db, %{})

    assert %{"record" => %{"id" => next}} =
             call(db, @sender, "reply", %{"conversation_id" => first, "body" => "Next"})

    assert %{records: [%{"id" => ^first}]} = call(db, @relay, "collect", %{})
    assert %{} == :sys.get_state(PeopleReadiness)
    caller = wait_after_empty_read(db)
    assert_receive {:empty_snapshot, waiting_pid}
    bind_remote(db, first)
    send(waiting_pid, :park)

    assert %{records: [%{"id" => ^next, "server_id" => "service"}]} = Task.await(caller)
  end

  test "timeout and caller cancellation leave no claim and reconnect can read", %{db: db} do
    assert %{records: []} = call(db, @relay, "wait", %{"timeout_ms" => 10})
    assert %{code: "invalid"} = call(db, @relay, "wait", %{"timeout_ms" => 20_001})
    assert %{code: "forbidden"} = call(db, @sender, "wait", %{})

    caller = wait_after_empty_read(db)
    assert_receive {:empty_snapshot, waiting_pid}
    Task.shutdown(caller, :brutal_kill)

    id = send_request(db, %{})
    assert %{records: [%{"id" => ^id}]} = call(db, @relay, "wait", %{"timeout_ms" => 500})
    refute Process.alive?(waiting_pid)
  end

  test "broker exit ends a parked call without changing queued records", %{db: db} do
    caller = wait_after_empty_read(db)
    assert_receive {:empty_snapshot, waiting_pid}
    assert :ok = stop_supervised(PeopleReadiness)
    send(waiting_pid, :park)

    assert %{code: "people_readiness_unavailable"} = Task.await(caller)
    id = send_request(db, %{})
    start_supervised!(PeopleReadiness)
    assert %{records: [%{"id" => ^id}]} = call(db, @relay, "wait", %{})
  end

  defp wait_after_empty_read(db) do
    parent = self()

    Task.async(fn ->
      # A captured empty snapshot makes the otherwise tiny read-to-park
      # window deterministic. Every later read uses the real durable outbox.
      Process.put(:first_read, true)

      PeopleReadiness.wait(5_000, fn ->
        if Process.delete(:first_read) do
          send(parent, {:empty_snapshot, self()})

          receive do
            :park -> %{records: []}
          end
        else
          call(db, @relay, "collect", %{})
        end
      end)
    end)
  end

  test "the owner default remains visible while queued and a whole refusal is durable", %{db: db} do
    params = %{"title" => "Progress", "body" => "Done", "work_item_id" => @work, "key" => "one"}

    assert %{"relay_configured" => false, "record" => sent} =
             call(db, @sender, "send", params, nil)

    assert sent["addresses"] == ["user:" <> @owner]
    assert sent["delivery_state"] == "waiting_undelivered"
    assert %{"record" => ^sent} = call(db, @sender, "send", params)
    assert %{code: "forbidden"} = call(db, @sender, "collect", %{})
    assert %{records: [^sent]} = call(db, @relay, "collect", %{})

    report = %{
      "id" => sent["id"],
      "outcomes" => [],
      "refusal" => %{
        "code" => "recipient_refused",
        "message" => "Recipient is outside the organization"
      }
    }

    assert %{accepted: true, duplicate: false} = call(db, @relay, "report", report)
    assert %{accepted: true, duplicate: true} = call(db, @relay, "report", report)
    assert %{records: []} = call(db, @relay, "collect", %{})

    assert %{"operations" => [%{"report" => ^report, "delivery_state" => "reported"}]} =
             call(db, @sender, "status", %{"conversation_id" => sent["id"]})
  end

  test "availability failure preserves named outcomes and consumes dependent operations", %{
    db: db
  } do
    id = send_request(db, %{"addresses" => ["user:" <> @owner, "user:another-person"]})

    assert %{"record" => %{"id" => reply_id}} =
             call(db, @sender, "reply", %{"conversation_id" => id, "body" => "Early reply"})

    report = %{
      "id" => id,
      "outcomes" => [
        %{"address" => "user:" <> @owner, "status" => "not_reachable"},
        %{"address" => "user:another-person", "status" => "refused", "reason" => "not_delivered"}
      ],
      "refusal" => %{"code" => "decider_unreachable", "message" => "The decider is unavailable"}
    }

    assert %{accepted: true} = call(db, @relay, "report", report)
    assert %{records: []} = call(db, @relay, "collect", %{})

    assert %{
             "state" => "undelivered",
             "operations" => [
               %{"report" => ^report},
               %{
                 "id" => ^reply_id,
                 "report" => %{"refusal" => %{"code" => "initial_send_undelivered"}}
               }
             ]
           } = call(db, @sender, "status", %{"conversation_id" => id})
  end

  test "a repeated attributed event commits one wake and chat and answers have distinct IDs", %{
    db: db
  } do
    id = send_request(db, %{"answer_rule" => %{"kind" => "first"}})
    bind_remote(db, id)

    answer = event("answer", "shared-id", %{"answer" => "yes"})
    chat = event("chat", "shared-id", %{"body" => "Follow-up"})
    assert %{accepted: true, duplicate: false} = call(db, @relay, "event", answer)
    assert %{accepted: true, duplicate: true} = call(db, @relay, "event", answer)
    assert %{accepted: true, duplicate: false} = call(db, @relay, "event", chat)

    assert {:ok, [["answer", answer_prompt], ["chat", chat_prompt]]} =
             DB.query(
               db,
               """
               SELECT e.kind,w.prompt FROM people_events e JOIN wakes w ON w.wakeId=e.wakeId
               WHERE w.sessionKey=?1 ORDER BY e.kind
               """,
               [@sender]
             )

    assert answer_prompt =~ "Fixture Person"
    assert answer_prompt =~ ~s("answer_disposition":"settled")
    assert chat_prompt =~ "Follow-up"
  end

  test "refused updates leave durable revision gaps and replay uses the delivered revision", %{
    db: db
  } do
    id = send_request(db, %{"answer_rule" => %{"kind" => "first"}})
    bind_remote(db, id)

    assert %{"record" => %{"id" => rejected}} =
             call(db, @sender, "update", %{
               "conversation_id" => id,
               "revision" => 1,
               "title" => "Revision 2",
               "body" => "Rejected"
             })

    assert %{accepted: true} =
             call(db, @relay, "report", %{
               "id" => rejected,
               "outcomes" => [],
               "refusal" => %{"code" => "update_refused", "message" => "Update was refused"}
             })

    scope = %{"server_id" => "service", "remote_conversation_id" => "thread"}

    assert %{
             "conversation_id" => ^id,
             "revisions" => [%{"remote_revision" => 1, "revision" => 1}]
           } = call(db, @relay, "lookup", scope)

    assert %{code: "forbidden"} = call(db, @sender, "lookup", scope)

    assert %{"record" => %{"id" => accepted}} =
             call(db, @sender, "update", %{
               "conversation_id" => id,
               "revision" => 2,
               "title" => "Revision 3",
               "body" => "Delivered"
             })

    current_answer =
      event("answer", "current", %{"answer" => "yes"}) |> Map.put("remote_revision", 2)

    assert %{code: "revision_unbound"} = call(db, @relay, "event", current_answer)

    assert %{accepted: true} =
             call(db, @relay, "report", %{
               "id" => accepted,
               "outcomes" => [],
               "remote_revision" => 2
             })

    assert %{
             "revisions" => [
               %{"remote_revision" => 1, "revision" => 1},
               %{"remote_revision" => 2, "revision" => 3}
             ]
           } =
             call(db, @relay, "lookup", scope)

    assert %{accepted: true} =
             call(db, @relay, "event", event("answer", "old", %{"answer" => "no"}))

    assert %{accepted: true} = call(db, @relay, "event", current_answer)

    assert {:ok, [[current], [old]]} =
             DB.query(db, "SELECT payload FROM people_events ORDER BY event")

    assert %{"answer_disposition" => "settled", "revision" => 3} = JSON.decode!(current)
    assert %{"answer_disposition" => "advice", "revision" => 1} = JSON.decode!(old)
  end

  @tag without_relay: true
  test "declaring an unbound choice leaves the optional relay disabled", %{db: db} do
    refute PeopleMessages.enabled?()
    assert %{code: "invalid_plan"} = declare(db, choice_fixture()["declaration"])
    assert %{code: "people_messaging_not_enabled"} = call(db, @relay, "collect", %{})
  end

  @tag :tmp_dir
  test "only the named ruling on the selected publication witnesses the exact choice",
       %{db: db, tmp_dir: root} do
    {fixture, entry} = decision_entry(db)
    id = entry["subject"]["conversationId"]
    request = entry["subject"]["decisionRequestId"]
    original = put_in(entry, ["subject", "revision"], 1)

    for invalid <- [
          entry,
          put_in(original, ["subject", "decisionRequestId"], "different"),
          put_in(original, ["subject", "conversationId"], "different"),
          put_in(original, ["want", "choiceId"], "dismiss"),
          Map.put(original, "mode", "current")
        ] do
      assert %{code: "invalid_plan"} = declare(db, invalid)
    end

    assert :ok =
             DB.execute(db, """
             INSERT INTO work_items (id,title,ownerUserId,createdByUser,createdAt)
             SELECT 'unrelated',title,ownerUserId,createdByUser,createdAt FROM work_items
             WHERE id='wi-people'
             """)

    assert %{code: "invalid_plan"} = declare(db, original, "unrelated")
    assert %{plan: _} = declare(db, original)
    {initial, %{"state" => "awaiting"} = report} = read_choice(db)

    assert %{"record" => %{"id" => update}} =
             call(db, @sender, "update", %{
               "conversation_id" => id,
               "revision" => 1,
               "title" => "Revised question",
               "body" => "Proceed with the revised file?"
             })

    assert read_choice(db) == {initial, report}

    assert %{accepted: true} =
             call(db, @relay, "report", %{
               "id" => update,
               "outcomes" => [],
               "remote_revision" => fixture["answer"]["remote_revision"]
             })

    {replaced, %{"state" => "unknown"}} = read_choice(db)
    assert replaced > initial
    assert %{plan: _} = declare(db, entry)
    {waiting, %{"state" => "awaiting"} = pending} = read_choice(db)

    answer =
      event("answer", "ruling", fixture["answer"]["content"])
      |> put_in(["speaker", "address"], "user:" <> @owner)

    assert %{accepted: true} = call(db, @relay, "event", Map.put(answer, "event_id", "old"))
    current = Map.merge(answer, fixture["answer"])

    advice =
      current
      |> Map.put("event_id", "advice")
      |> put_in(["speaker", "address"], "user:another-person")

    assert %{accepted: true} = call(db, @relay, "event", advice)
    assert %{code: "forbidden"} = call(db, @sender, "event", current)
    assert read_choice(db) == {waiting, pending}
    observe_choice_gain(db, root)
    watch_item(db)
    assert %{accepted: true, duplicate: false} = call(db, @relay, "event", current)
    {ruled, witness} = read_choice(db)
    assert ruled > waiting

    assert {:ok, [["dismiss", at]]} =
             DB.query(db, "SELECT decision,ruledAt FROM decision_requests WHERE id=?1", [request])

    expected =
      fixture["witness"]
      |> Map.put("incarnation", report["incarnation"])
      |> Map.put("reportedAt", report["reportedAt"])
      |> put_in(["results", Access.at(0), "asOf"], at)

    assert witness == expected
    assert_receive {:firehose_notice, %{"class" => "work_item.updated", "payload" => payload}}
    assert payload["rowVersion"] == ruled
    refute_receive {:firehose_notice, %{"class" => "work_item.updated"}}
    assert hd(payload["plan"]["steps"])["witness"] == expected
    refute JSON.encode!(payload) =~ request
    refute JSON.encode!(payload) =~ id
    assert %{accepted: true, duplicate: true} = call(db, @relay, "event", current)
    assert read_choice(db) == {ruled, witness}

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE origin='remedy:choice-gained'")

    assert %{accepted: true} = call(db, @relay, "event", event("closed", "close", %{}))
    assert read_choice(db) == {ruled, witness}

    assert {^ruled, rows, _} =
             Tightbeam.StateResources.Witnesses.read(db, @work, reader(), %{}, :latest, 10)

    versions = [ruled, waiting, replaced, initial]

    expected_rows =
      Enum.zip_with(fixture["collection"]["items"], versions, fn row, v ->
        Map.merge(row, %{"incarnation" => report["incarnation"], "atVersion" => v})
      end)

    assert rows == expected_rows
    Application.put_env(:tightbeam, :people_messaging_enabled, false)
    assert %{plan: _} = declare(db, nil)
    assert read_choice(db) == {ruled, witness}
    Application.put_env(:tightbeam, :people_messaging_enabled, true)

    assert %{plan: _} = declare(db, put_in(entry, ["want", "choiceId"], "go"))
    assert {_, %{"state" => "contradicted"}} = read_choice(db)
    assert %{plan: _} = declare(db, original)
    assert {_, %{"state" => "unknown"}} = read_choice(db)
  end

  test "operator attribution and matching text cannot replace an authenticated choice", %{db: db} do
    {_, entry} = decision_entry(db)
    assert %{plan: _} = declare(db, put_in(entry, ["subject", "revision"], 1))

    assert %{status: "ruled"} =
             Escalation.operator_rule(db, %{
               verb: "operator-rule",
               principal: {:user, @owner},
               origin: "user:" <> @owner,
               params: %{request_id: entry["subject"]["decisionRequestId"], response: "dismiss"}
             })

    assert {_, %{"state" => "unknown", "results" => [%{"asOf" => nil}]}} = read_choice(db)
  end

  test "withdrawal closes a pending choice without erasing its report", %{db: db} do
    {_, entry} = decision_entry(db)
    assert %{plan: _} = declare(db, put_in(entry, ["subject", "revision"], 1))
    {pending, report} = read_choice(db)

    assert %{status: "withdrawn"} =
             Escalation.operator_withdraw(db, %{
               verb: "operator-withdraw",
               principal: {:user, @owner},
               origin: "user:" <> @owner,
               params: %{request_id: entry["subject"]["decisionRequestId"], reason: "Cancelled"}
             })

    {changed, witness} = read_choice(db)
    assert changed > pending
    assert witness["reportedAt"] == report["reportedAt"]
    assert [%{"state" => "unknown", "reason" => "withdrawn"}] = witness["results"]
  end

  test "superseding a pending choice publishes one final version for both waits", %{db: db} do
    {_, entry} = decision_entry(db)
    assert %{plan: _} = declare(db, put_in(entry, ["subject", "revision"], 1))
    watch_item(db)

    assert %{status: "open"} =
             Escalation.operator_ask(db, %{
               verb: "operator-ask",
               origin: "agent:people",
               principal: {:session, @sender},
               transport_session_key: @sender,
               params: %{
                 question: "Try the replacement?",
                 project: "Fixture",
                 work_item_id: @work,
                 supersedes: entry["subject"]["decisionRequestId"]
               }
             })

    {version, %{"state" => "unknown"} = witness} = read_choice(db)
    assert_receive {:firehose_notice, %{"class" => "work_item.updated", "payload" => payload}}
    assert payload["rowVersion"] == version
    assert hd(payload["plan"]["steps"])["witness"] == witness
    refute_receive {:firehose_notice, %{"class" => "work_item.updated"}}

    assert {^version, [%{"atVersion" => ^version, "reason" => "withdrawn"}, _], _} =
             Tightbeam.StateResources.Witnesses.read(db, @work, reader(), %{}, :latest, 10)
  end

  defp observe_choice_gain(db, root) do
    dir = Path.join(root, "identity/rules")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "choice-gained.toml"), """
    [[rule]]
    name = "choice-gained"
    archetypes = ["*"]
    verb = "work-item-update"
    edges = ["row-commit"]
    effect = "notice"
    text = "Record a witnessed choice"
    deny_when = [
      { fact = "work_item.witness_edge", op = "eq", value = "gained" },
      { fact = "caller.origin_class", op = "eq", value = "process" }
    ]

    [rule.notice]
    target_session = "#{@sender}"
    prompt = "Choice recorded"
    """)

    Tightbeam.Rules.load!(root, Map.keys(Tightbeam.Gateway.handlers(%{db: db})))
    :ok = Wakes.activate_wait_recognition(db)
  end

  defp watch_item(db) do
    start_supervised!({Hub, name: Hub})
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: @owner, is_admin: false})
  end

  defp choice_fixture do
    Path.join(__DIR__, "fixtures/decision_choice_v1.json") |> File.read!() |> JSON.decode!()
  end

  defp decision_entry(db) do
    fixture = choice_fixture()

    request =
      Escalation.operator_ask(db, %{
        verb: "operator-ask",
        origin: "agent:people",
        principal: {:session, @sender},
        transport_session_key: @sender,
        params: %{question: "Proceed?", project: "Fixture", work_item_id: @work}
      })

    id =
      send_request(db, %{
        "answer_rule" => %{"kind" => "named", "address" => "user:" <> @owner},
        "decision_request_id" => request.id,
        "choices" => fixture["choices"]
      })

    bind_remote(db, id)

    entry =
      fixture["declaration"]
      |> put_in(["subject", "decisionRequestId"], request.id)
      |> put_in(["subject", "conversationId"], id)

    {fixture, entry}
  end

  defp declare(db, entry, work \\ @work) do
    step = %{"id" => "respond", "title" => "Respond", "status" => "done"}
    step = if entry, do: Map.put(step, "expects", [entry]), else: step

    Tightbeam.WorkItems.__handle__(db, "work-item-update", %{
      principal: {:session, @sender},
      session_key: @sender,
      origin: "agent:people",
      params: %{work_item_id: work, plan: %{"steps" => [step]}}
    })
  end

  defp reader, do: %{kind: "user", id: @owner, is_admin: false}

  defp read_choice(db) do
    row = Tightbeam.StateResources.query_work_item(db, @work, %{rest_principal: reader()})
    {row.row_version, hd(row.plan["steps"])["witness"]}
  end

  for layout <- [:inline, :compact] do
    @tag with_parent: true, ruling_layout: layout
    test "named decider reuses the #{layout} ruling wake and hands its context to the successor",
         %{
           db: db,
           ruling_layout: layout
         } do
      if layout == :compact do
        :ok =
          DB.execute(db, """
          CREATE TRIGGER compact_ruling_fixture AFTER INSERT ON wakes
          WHEN NEW.conditionKind='escalation-ruled'
          BEGIN
            INSERT INTO wake_triggers(wakeId,dueAt,conditionKind,conditionScope,conditionAfterId)
            VALUES (NEW.wakeId,NEW.dueAt,NEW.conditionKind,NEW.conditionScope,NEW.conditionAfterId);
            UPDATE wakes SET dueAt=253402300799000,conditionKind=NULL,conditionScope=NULL,conditionAfterId=NULL
            WHERE wakeId=NEW.wakeId;
          END;
          """)
      end

      request =
        Escalation.operator_ask(db, %{
          verb: "operator-ask",
          origin: "agent:people",
          principal: {:session, @sender},
          transport_session_key: @sender,
          params: %{question: "Proceed?", project: "Fixture", work_item_id: @work}
        })

      id =
        send_request(db, %{
          "answer_rule" => %{"kind" => "named", "address" => "user:" <> @owner},
          "decision_request_id" => request.id,
          "choices" => [%{"id" => "yes", "label" => "accept"}]
        })

      bind_remote(db, id)

      advice = event("answer", "advice", %{"answer" => "yes"})
      assert %{accepted: true} = call(db, @relay, "event", advice)

      assert {:ok, [["open"]]} =
               DB.query(db, "SELECT status FROM decision_requests WHERE id=?1", [request.id])

      answer = event("answer", "ruling", %{"answer" => "yes"})
      answer = put_in(answer, ["speaker", "address"], "user:" <> @owner)
      assert %{accepted: true} = call(db, @relay, "event", answer)
      assert %{accepted: true, duplicate: true} = call(db, @relay, "event", answer)

      assert {:ok, [[ruling_wake]]} =
               DB.query(
                 db,
                 "SELECT wakeId FROM people_events WHERE kind='answer' AND event='ruling'"
               )

      request_id = request.id

      assert %{
               state: "pending",
               condition_kind: "escalation-ruled",
               condition_scope: ^request_id
             } =
               Wakes.get(db, ruling_wake)

      assert {:ok, [[^ruling_wake]]} =
               DB.query(
                 db,
                 """
                 SELECT w.wakeId FROM wakes w
                 LEFT JOIN wake_triggers t ON t.wakeId=w.wakeId
                 WHERE (CASE WHEN t.wakeId IS NULL THEN w.conditionKind ELSE t.conditionKind END)
                         ='escalation-ruled'
                   AND (CASE WHEN t.wakeId IS NULL THEN w.conditionScope ELSE t.conditionScope END)
                         =?1
                 """,
                 [request_id]
               )

      assert {:ok, prompt} =
               DB.transaction(db, &Wakes.delivery_prompt_in_txn(&1, ruling_wake))

      assert prompt =~ "Fixture Person"
      assert prompt =~ ~s("answer_disposition":"ruled")

      assert {:ok, [[0]]} =
               DB.query(
                 db,
                 "SELECT COUNT(*) FROM wakes WHERE prompt LIKE '%answer_disposition%ruled%'"
               )

      assert {:ok, [["ruled", "user:" <> @owner, "accept"]]} =
               DB.query(db, "SELECT status,ruledBy,decision FROM decision_requests WHERE id=?1", [
                 request.id
               ])

      Org.retire(db, @sender, "process:tightbeam")

      assert {:ok, [[successor_wake]]} =
               DB.query(
                 db,
                 "SELECT wakeId FROM people_events WHERE kind='answer' AND event='ruling'"
               )

      refute successor_wake == ruling_wake

      assert %{session_key: @parent, condition_kind: nil, prompt: successor_prompt} =
               Wakes.get(db, successor_wake)

      assert successor_prompt =~ "Fixture Person"
      assert successor_prompt =~ ~s("answer_disposition":"ruled")
    end
  end

  @tag with_parent: true
  test "a retired origin hands its pending events to its cross-host parent", %{db: db} do
    parent = @parent
    id = send_request(db, %{})
    bind_remote(db, id)

    assert %{accepted: true} =
             call(db, @relay, "event", event("chat", "before", %{"body" => "Pending"}))

    Org.retire(db, @sender, "process:tightbeam")

    assert {:ok, [[^parent]]} =
             DB.query(db, """
             SELECT w.sessionKey FROM people_events e JOIN wakes w ON w.wakeId=e.wakeId
             WHERE e.event='before'
             """)

    assert %{accepted: true} =
             call(db, @relay, "event", event("chat", "after", %{"body" => "Next"}))

    assert %{"record" => %{"kind" => "reply", "sender_session" => @sender}} =
             call(db, parent, "reply", %{"conversation_id" => id, "body" => "Understood"})

    assert %{code: _} = call(db, parent, "withdraw", %{"conversation_id" => id})
  end

  test "retirement without a successor queues one closing line", %{db: db} do
    id = send_request(db, %{})
    bind_remote(db, id)
    Org.retire(db, @sender, "process:tightbeam")

    assert %{
             records: [
               %{
                 "kind" => "close",
                 "conversation_id" => ^id,
                 "body" => body,
                 "server_id" => "service",
                 "remote_conversation_id" => "thread"
               }
             ]
           } =
             call(db, @relay, "collect", %{})

    assert body =~ "no agent inherited it"
  end

  defp call(db, session, command, params, relay \\ @relay) do
    PeopleMessages.dispatch(
      db,
      %{
        verb: "people-" <> command,
        principal: {:session, session},
        transport_session_key: session,
        params: params
      },
      relay
    )
  end

  defp send_request(db, params) do
    fields = %{"title" => "Fixture", "body" => "Message", "work_item_id" => @work}
    assert %{"record" => %{"id" => id}} = call(db, @sender, "send", Map.merge(fields, params))
    id
  end

  defp bind_remote(db, id) do
    assert %{accepted: true} =
             call(db, @relay, "report", %{
               "id" => id,
               "server_id" => "service",
               "remote_conversation_id" => "thread",
               "remote_revision" => 1,
               "outcomes" => [%{"address" => "user:" <> @owner, "status" => "reached"}]
             })
  end

  defp event(kind, id, content) do
    %{
      "kind" => kind,
      "event_id" => id,
      "server_id" => "service",
      "remote_conversation_id" => "thread",
      "remote_revision" => 1,
      "content" => content,
      "speaker" => %{"address" => "user:another-person", "display_name" => "Fixture Person"}
    }
  end

  defp create_session(db, key, host, parent) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: @owner,
      origin: "user:" <> @owner,
      archetype: "default",
      host: host,
      spawned_by: parent,
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end
end
