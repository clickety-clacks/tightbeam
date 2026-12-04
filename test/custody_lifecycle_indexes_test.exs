defmodule Tightbeam.CustodyLifecycleIndexesTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Schema}

  # Runtime access paths used by RowReactions.historical_holder_start/5 and
  # Escalation.terminal_historical_notification_ids_in_txn/2.
  @assignment_sql """
  SELECT e.ts,json_extract(e.detail,'$.fromSessionKey'),
               json_extract(e.detail,'$.toSessionKey'),
               json_extract(b.value,'$.holderKey'),json_extract(a.value,'$.holderKey')
        FROM lifecycle_events e,
             json_each(e.detail,'$.before.assignments') b,
             json_each(e.detail,'$.after.assignments') a
        WHERE e.kind='session_custody_transferred' AND e.ts>=?1
          AND json_extract(b.value,'$.id')=?2 AND json_extract(a.value,'$.id')=?2
          AND json_extract(b.value,'$.holderKey')!=json_extract(a.value,'$.holderKey')
        ORDER BY e.id DESC
  """

  @decision_sql """
  SELECT e.ts,json_extract(e.detail,'$.fromSessionKey'),
                 json_extract(e.detail,'$.toSessionKey'),
                 COALESCE(json_extract(b.value,'$.currentRaiserSessionKey'),json_extract(b.value,'$.raiserSessionKey')),
                 COALESCE(json_extract(a.value,'$.currentRaiserSessionKey'),json_extract(a.value,'$.raiserSessionKey'))
          FROM lifecycle_events e,
               json_each(e.detail,'$.before.decisions') b,
               json_each(e.detail,'$.after.decisions') a
          WHERE e.kind='session_custody_transferred' AND e.ts>=?1
            AND json_extract(b.value,'$.id')=?2 AND json_extract(a.value,'$.id')=?2
            AND json_extract(b.value,'$.raiserSessionKey')=?3
            AND json_extract(a.value,'$.raiserSessionKey')=?3
            AND COALESCE(json_extract(b.value,'$.currentRaiserSessionKey'),json_extract(b.value,'$.raiserSessionKey'))
                != COALESCE(json_extract(a.value,'$.currentRaiserSessionKey'),json_extract(a.value,'$.raiserSessionKey'))
          ORDER BY e.id DESC
  """

  test "custody validation skips unrelated lifecycle history and preserves transfer order" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "DROP INDEX lifecycle_events_custody_kind_id")

    :ok =
      DB.execute(db, """
      WITH RECURSIVE history(n) AS (
        VALUES(1) UNION ALL SELECT n+1 FROM history WHERE n<100000
      )
      INSERT INTO lifecycle_events(ts,kind,subject,detail)
      SELECT n,'unrelated','synthetic-' || n, printf('%0256d',n) FROM history;
      """)

    for {at, from, to} <- [{10, "a", "b"}, {20, "b", "c"}] do
      detail =
        JSON.encode!(%{
          fromSessionKey: from,
          toSessionKey: to,
          before: %{
            assignments: [%{id: "assignment", holderKey: from}],
            decisions: [
              %{id: "decision", raiserSessionKey: "original", currentRaiserSessionKey: from}
            ]
          },
          after: %{
            assignments: [%{id: "assignment", holderKey: to}],
            decisions: [
              %{id: "decision", raiserSessionKey: "original", currentRaiserSessionKey: to}
            ]
          }
        })

      assert {:ok, []} =
               DB.query(
                 db,
                 "INSERT INTO lifecycle_events(ts,kind,subject,detail) VALUES(?1,'session_custody_transferred','transfer',?2)",
                 [at, detail]
               )
    end

    cases = [
      {@assignment_sql, [0, "assignment"]},
      {@decision_sql, [0, "decision", "original"]}
    ]

    expected = [[20, "b", "c", "b", "c"], [10, "a", "b", "a", "b"]]

    for {sql, params} <- cases do
      assert {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, params)
      assert Enum.any?(plan, &(List.last(&1) == "SCAN e"))
      assert {:ok, ^expected} = DB.transaction(db, &DB.Txn.q(&1, sql, params))
    end

    :ok = Schema.ensure_all(db)
    :ok = Schema.ensure_all(db)

    for {sql, params} <- cases do
      assert {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, params)

      assert Enum.any?(
               plan,
               &String.contains?(List.last(&1), "USING INDEX lifecycle_events_custody_kind_id")
             )

      refute Enum.any?(plan, &(List.last(&1) == "SCAN e"))
      assert {:ok, ^expected} = DB.transaction(db, &DB.Txn.q(&1, sql, params))

      assert {:ok, [[20, "b", "c", "b", "c"]]} =
               DB.transaction(db, &DB.Txn.q(&1, sql, List.replace_at(params, 0, 15)))
    end

    assert {:ok, [[100_002]]} = DB.query(db, "SELECT COUNT(*) FROM lifecycle_events")
  end
end
