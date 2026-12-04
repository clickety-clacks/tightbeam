defmodule Tightbeam.LateRulingWakeSeeksTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Schema}

  @receipt_sql File.read!(Path.expand("../lib/tightbeam/escalation.ex", __DIR__))
               |> String.split("defp late_ruling_wake_sessions_in_txn(txn, request_id) do")
               |> List.last()
               |> String.split("\"\"\"")
               |> Enum.at(1)
  @snapshot_sql File.read!(Path.expand("../lib/tightbeam/row_reactions/snapshot.ex", __DIR__))
                |> String.split("defp ruling_result_recipients(txn, id) do")
                |> List.last()
                |> String.split("\"\"\"")
                |> Enum.at(1)

  test "late ruling receipt and snapshot seek history without changing recipients or order" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      WITH RECURSIVE history(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM history WHERE n<100000)
      INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,conditionKind,conditionScope)
      SELECT 'noise-'||n,'synthetic','process:tightbeam','noise',0,
             CASE n%3 WHEN 0 THEN 'pending' WHEN 1 THEN 'fired' ELSE 'canceled' END,
             0,'escalation-ruled','other-'||n FROM history
      """)

    for {state, i} <- Enum.with_index(["fired", "canceled", "pending"]),
        {role, suffix} <- [{nil, "direct"}, {"role", "role"}] do
      assert {:ok, []} =
               DB.query(
                 db,
                 """
                 INSERT INTO wakes(wakeId,sessionKey,ownerUserId,origin,prompt,dueAt,state,createdAt,conditionKind,conditionScope,targetRole)
                 VALUES(?1,?1,?2,'process:tightbeam','notice',0,?3,0,'escalation-ruled','request',?4)
                 """,
                 ["recipient-#{i}-#{suffix}", "owner-#{i}", state, role]
               )
    end

    for {origin, kind, scope, id} <- [
          {"other", "escalation-ruled", "request", "other-origin"},
          {"process:tightbeam", "other", "request", "other-kind"},
          {"process:tightbeam", "escalation-ruled", "other", "other-scope"}
        ] do
      assert {:ok, []} =
               DB.query(
                 db,
                 """
                 INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,conditionKind,conditionScope)
                 VALUES(?1,?1,?2,'notice',0,'pending',0,?3,?4)
                 """,
                 [id, origin, kind, scope]
               )
    end

    expected_receipts = for i <- 0..2, do: ["recipient-#{i}-direct"]

    expected_snapshot =
      for i <- 0..2, suffix <- ["direct", "role"], do: ["recipient-#{i}-#{suffix}", "owner-#{i}"]

    for {sql, expected, ordered?} <- [
          {@receipt_sql, expected_receipts, false},
          {@snapshot_sql, expected_snapshot, true}
        ] do
      old_sql = String.replace(sql, "AND state IN ('pending','fired','canceled')", "")
      assert {:ok, old_plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> old_sql, ["request"])
      assert Enum.any?(old_plan, &(List.last(&1) == "SCAN wakes"))
      assert {:ok, old_rows} = DB.query(db, old_sql, ["request"])
      assert old_rows == expected
      assert {:ok, rows} = DB.transaction(db, &DB.Txn.q(&1, sql, ["request"]))
      assert if(ordered?, do: rows, else: Enum.sort(rows)) == expected
      assert {:ok, []} = DB.query(db, sql, ["absent"])
      assert {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, ["request"])

      assert Enum.any?(
               plan,
               &String.contains?(List.last(&1), "SEARCH wakes USING INDEX wakes_condition")
             )

      refute Enum.any?(plan, &(List.last(&1) == "SCAN wakes"))
    end

    assert {:ok, [[ddl]]} = DB.query(db, "SELECT sql FROM sqlite_master WHERE name='wakes'")
    assert ddl =~ "CHECK (state IN ('pending','fired','canceled'))"
    assert {:ok, [[100_009]]} = DB.query(db, "SELECT COUNT(*) FROM wakes")
  end
end
