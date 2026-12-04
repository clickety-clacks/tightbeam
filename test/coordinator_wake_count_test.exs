defmodule Tightbeam.CoordinatorWakeCountTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Schema}

  # Exercise the runtime SQL, so a removed seek predicate fails this test.
  @source File.read!(Path.expand("../lib/tightbeam/escalation.ex", __DIR__))
  @sql @source
       |> String.split("%{raiser_id: @coordinator_raiser} = request,")
       |> List.last()
       |> String.split("\"\"\"")
       |> Enum.at(1)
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

    old_sql = String.replace(@sql, "AND state IN ('pending','fired','canceled')", "")
    assert {:ok, old_plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> old_sql, @params)
    assert Enum.any?(old_plan, &(List.last(&1) == "SCAN wakes"))
    assert {:ok, [[6]]} = DB.query(db, old_sql, @params)

    # Re-opening/upgrading an existing database needs no new index or data rewrite.
    for _ <- 1..2 do
      :ok = Schema.ensure_all(db)
      assert {:ok, [[6]]} = DB.transaction(db, &DB.Txn.q(&1, @sql, @params))
      assert {:ok, [[0]]} = DB.query(db, @sql, ["decision-terminal", "absent", "notification"])
      assert {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> @sql, @params)

      assert Enum.any?(
               plan,
               &String.contains?(List.last(&1), "SEARCH wakes USING INDEX wakes_condition")
             )

      refute Enum.any?(plan, &(List.last(&1) == "SCAN wakes"))
    end

    assert {:ok, [[100_010]]} = DB.query(db, "SELECT COUNT(*) FROM wakes")
    assert {:ok, [[ddl]]} = DB.query(db, "SELECT sql FROM sqlite_master WHERE name='wakes'")
    assert ddl =~ "CHECK (state IN ('pending','fired','canceled'))"
  end
end
