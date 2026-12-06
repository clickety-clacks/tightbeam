defmodule Tightbeam.CoordinatorWakeCountTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Devices, Escalation, Schema, WakeMessages, WakeStore}

  # Check the plan for the coordinator count. The production read is tested below.
  @source File.read!(Path.expand("../lib/tightbeam/escalation.ex", __DIR__))
  @query_template @source
                  |> String.split("%{raiser_id: @coordinator_raiser} = request,")
                  |> List.last()
                  |> String.split("\"\"\"")
                  |> Enum.at(1)
                  |> String.replace(~S(#{prompt_sql}), WakeMessages.prompt_sql())
  @candidate_expression ~S|#{WakeStore.condition_candidates_sql("?1", "?2", layout)}|
  @sql String.replace(
         @query_template,
         @candidate_expression,
         WakeStore.condition_candidates_sql("?1", "?2")
       )
  @params ["decision-terminal", "request", "notification"]

  test "coordinator count seeks existing index across every stored state" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      WITH RECURSIVE history(n) AS (
        VALUES(1) UNION ALL SELECT n+1 FROM history WHERE n<100000
      )
      INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,conditionKind,conditionScope)
      SELECT 'noise-'||n,'synthetic','process:tightbeam','noise',0,
             CASE n%3 WHEN 0 THEN 'pending' WHEN 1 THEN 'fired' ELSE 'canceled' END,
             0,'decision-terminal','other-'||n FROM history
      """)

    for state <- ["pending", "fired", "canceled"],
        {prompt, suffix} <- [
          {"notification", "plain"},
          {"[woke: fact decision-terminal/request]\n\nnotification", "wrapped"},
          {"wrong", "wrong"}
        ] do
      assert {:ok, []} =
               DB.query(
                 db,
                 """
                 INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,conditionKind,conditionScope)
                 VALUES(?1,'synthetic','process:tightbeam',?2,0,?3,0,'decision-terminal','request')
                 """,
                 [state <> suffix, prompt, state]
               )
    end

    assert {:ok, []} =
             DB.query(db, """
             INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,conditionKind,conditionScope)
             VALUES('other-origin','synthetic','other','notification',0,'pending',0,'decision-terminal','request')
             """)

    old_sql =
      String.replace(
        @query_template,
        @candidate_expression,
        "SELECT wakeId FROM wakes WHERE conditionKind=?1 AND conditionScope=?2"
      )

    assert {:ok, old_plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> old_sql, @params)
    assert Enum.any?(old_plan, &(List.last(&1) == "SCAN wakes"))
    assert {:ok, [[6]]} = DB.query(db, old_sql, @params)

    :ok =
      DB.execute(db, """
      INSERT INTO wake_triggers(wakeId, dueAt, conditionKind, conditionScope)
        VALUES ('pendingplain', 1, 'decision-terminal', 'request');
      """)

    # Re-opening/upgrading an existing database needs no new index or data rewrite.
    for _ <- 1..2 do
      :ok = Schema.ensure_all(db)
      assert {:ok, [[6]]} = DB.transaction(db, &DB.Txn.q(&1, @sql, @params))
      assert {:ok, [[0]]} = DB.query(db, @sql, ["decision-terminal", "absent", "notification"])
      assert {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> @sql, @params)

      assert Enum.any?(
               plan,
               &String.contains?(List.last(&1), "SEARCH w USING INDEX wakes_condition")
             )

      assert Enum.any?(
               plan,
               &String.contains?(List.last(&1), "SEARCH t USING INDEX wake_triggers_condition")
             )

      assert Enum.any?(
               plan,
               &String.contains?(
                 List.last(&1),
                 "SEARCH link USING INDEX sqlite_autoindex_wake_message_links_1"
               )
             )

      refute Enum.any?(plan, &(List.last(&1) == "SCAN wakes"))
    end

    assert {:ok, [[100_010]]} = DB.query(db, "SELECT COUNT(*) FROM wakes")
    assert {:ok, [[ddl]]} = DB.query(db, "SELECT sql FROM sqlite_master WHERE name='wakes'")
    assert ddl =~ "CHECK (state IN ('pending','fired','canceled'))"
  end

  test "coordinator decision validation reads the linked notification prompt" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    owner = "fixture-owner"
    Devices.add_user(db, owner, true)

    assert {:ok, %{id: id}} =
             DB.transaction(db, fn txn ->
               Escalation.file_coordinator_hold_in_txn(
                 txn,
                 owner,
                 "fixture-hold",
                 "Continue?",
                 ["Wait"],
                 10
               )
             end)

    call = %{origin: "user:" <> owner, principal: {:user, owner}}
    rule = Map.put(call, :params, %{request_id: id, decision: "Wait"})
    assert %{id: ^id, status: "ruled"} = Escalation.operator_rule(db, rule)
    assert [%{id: ^id}] = Escalation.list(db, call, "ruled")

    notification =
      "Decision request #{id} was ruled. Read it with tightbeam decision-request --request #{id}."

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,conditionKind,conditionScope)
               VALUES('linked','synthetic','process:tightbeam','unrelated prompt',0,'pending',0,NULL,NULL)
               """,
               []
             )

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO wake_triggers(wakeId,dueAt,conditionKind,conditionScope)
               VALUES('linked',0,'escalation-ruled',?1)
               """,
               [id]
             )

    assert {:ok, []} =
             DB.query(db, "INSERT INTO wake_messages(messageId,prompt) VALUES (1,?1)", [
               notification
             ])

    :ok =
      DB.execute(db, "INSERT INTO wake_message_links(wakeId,messageId) VALUES ('linked',1)")

    assert %{
             partial: true,
             decision_requests: [],
             omissions: [%{request_id: ^id, fields: ["raiserNotificationWake"]}]
           } = Escalation.list(db, call, "ruled")

    assert {:ok, []} =
             DB.query(db, "UPDATE wakes SET prompt=?1 WHERE wakeId='linked'", [notification])

    :ok = DB.execute(db, "UPDATE wake_messages SET prompt='unrelated prompt' WHERE messageId=1")
    assert [%{id: ^id}] = Escalation.list(db, call, "ruled")
  end
end
