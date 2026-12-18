defmodule Tightbeam.DecisionTerminalHistoryPlanTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Escalation, Schema, WakeStore}

  @kind "escalation-ruled"

  # Production databases carry no sqlite_stat1, so plans are checked without ANALYZE.
  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    assert {:ok, []} = DB.query(db, "SELECT name FROM sqlite_master WHERE name='sqlite_stat1'")
    %{db: db}
  end

  # The statement as it read before its join order was pinned.
  defp unpinned_sql(layout) do
    """
    WITH candidates AS (#{WakeStore.condition_candidates_sql("?1", "?2", layout)})
    SELECT w.wakeId,w.sessionKey,t.createdAt
    FROM candidates JOIN wakes w ON w.wakeId=candidates.wakeId
    JOIN turns t ON t.seq=w.deliveredTurnSeq
    WHERE w.state='fired'
      AND w.firedAt IS NOT NULL AND t.sessionKey=w.sessionKey
      AND w.sessionKey!=?3
    """
  end

  defp plan!(db, sql) do
    assert {:ok, rows} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, [@kind, "request", "raiser"])
    Enum.map(rows, &List.last/1)
  end

  defp rows!(db, sql, scope, raiser) do
    assert {:ok, rows} = DB.query(db, sql, [@kind, scope, raiser])
    Enum.sort(rows)
  end

  defp turn!(db, seq, session, created_at) do
    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO turns(seq,sessionKey,messageId,origin,prompt,status,createdAt)
               VALUES(?1,?2,?3,'test','p','delivered',?4)
               """,
               [seq, session, "m#{seq}", created_at]
             )
  end

  # `form` says where the wake's condition is stored: on the wake row, in
  # wake_triggers, or in both.
  defp wake!(db, id, session, state, fired_at, turn_seq, kind, scope, form) do
    {wake_kind, wake_scope} = if form == :trigger, do: {nil, nil}, else: {kind, scope}

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,firedAt,
                                 deliveredTurnSeq,conditionKind,conditionScope)
               VALUES(?1,?2,'process:tightbeam','notice',0,?3,0,?4,?5,?6,?7)
               """,
               [id, session, state, fired_at, turn_seq, wake_kind, wake_scope]
             )

    if form != :inline do
      assert {:ok, []} =
               DB.query(
                 db,
                 "INSERT INTO wake_triggers(wakeId,dueAt,conditionKind,conditionScope) VALUES(?1,0,?2,?3)",
                 [id, kind, scope]
               )
    end
  end

  test "historical notice lookup starts from the request's candidates, never from every fired wake",
       %{db: db} do
    for layout <- [:mixed, :inline] do
      details = plan!(db, Escalation.terminal_historical_notifications_sql(layout))

      refute Enum.any?(details, &(&1 =~ ~r/^SCAN (w|t)\b/)), inspect(details)

      # Every access to wakes, turns and wake_triggers is keyed by the request's
      # condition, a wake id or a turn's rowid. A search on state alone reads
      # every fired wake.
      for detail <- details, detail =~ ~r/^SEARCH (w|t) / do
        assert detail =~
                 ~r/\((wakeId=\?|rowid=\?|(state=\? AND )?conditionKind=\? AND conditionScope=\?)/,
               inspect(details)
      end

      assert Enum.any?(
               details,
               &String.contains?(
                 &1,
                 "SEARCH w USING INDEX wakes_condition (state=? AND conditionKind=? AND conditionScope=?)"
               )
             ),
             inspect(details)

      assert "SEARCH t USING INTEGER PRIMARY KEY (rowid=?)" in details, inspect(details)

      # Without the pinned order SQLite starts from every fired wake.
      unpinned = plan!(db, unpinned_sql(layout))

      assert Enum.any?(
               unpinned,
               &(&1 =~ ~r/^SEARCH w USING (COVERING )?INDEX \w+ \(state=\?\)$/)
             ),
             inspect(unpinned)
    end
  end

  test "historical notice lookup returns delivered notices to sessions other than the raiser",
       %{db: db} do
    for {seq, session, created_at} <- [
          {1, "holder-a", 11},
          {2, "holder-b", 22},
          {3, "raiser", 33},
          {4, "elsewhere", 44},
          {5, "holder-a", 55}
        ] do
      turn!(db, seq, session, created_at)
    end

    for {id, session, state, fired_at, turn_seq, kind, scope, form} <- [
          {"inline-delivered", "holder-a", "fired", 5, 1, @kind, "request", :inline},
          {"trigger-delivered", "holder-b", "fired", 5, 2, @kind, "request", :trigger},
          {"both-forms", "holder-a", "fired", 5, 5, @kind, "request", :both},
          {"to-raiser", "raiser", "fired", 5, 3, @kind, "request", :inline},
          {"turn-of-another-session", "holder-a", "fired", 5, 4, @kind, "request", :inline},
          {"undelivered", "holder-a", "fired", 5, nil, @kind, "request", :inline},
          {"pending", "holder-a", "pending", nil, 1, @kind, "request", :inline},
          {"canceled", "holder-a", "canceled", 5, 1, @kind, "request", :inline},
          {"fired-without-time", "holder-a", "fired", nil, 1, @kind, "request", :inline},
          {"other-request", "holder-a", "fired", 5, 1, @kind, "other", :inline},
          {"other-kind", "holder-a", "fired", 5, 1, "other", "request", :inline}
        ] do
      wake!(db, id, session, state, fired_at, turn_seq, kind, scope, form)
    end

    inline = [["both-forms", "holder-a", 55], ["inline-delivered", "holder-a", 11]]
    mixed = inline ++ [["trigger-delivered", "holder-b", 22]]

    for {layout, expected} <- [mixed: mixed, inline: inline] do
      sql = Escalation.terminal_historical_notifications_sql(layout)
      assert rows!(db, sql, "request", "raiser") == expected
      assert rows!(db, unpinned_sql(layout), "request", "raiser") == expected
      assert rows!(db, sql, "absent", "raiser") == []
    end
  end

  test "pinning the join order returns the same notices as the unpinned statement", %{db: db} do
    :rand.seed(:exsss, {11, 22, 33})
    sessions = for i <- 0..3, do: "s#{i}"
    scopes = for i <- 0..4, do: "r#{i}"

    for i <- 1..400 do
      session = Enum.random(sessions)
      state = Enum.random(["pending", "fired", "fired", "fired", "canceled"])
      fired_at = Enum.random([nil, 7, 7, 7])

      turn_seq =
        case Enum.random([:none, :own, :own, :other]) do
          :none ->
            nil

          delivery ->
            turn_session =
              if delivery == :own, do: session, else: Enum.random(sessions -- [session])

            turn!(db, i, turn_session, i * 10)
            i
        end

      kind = Enum.random([@kind, @kind, @kind, "other"])
      form = Enum.random([:inline, :trigger, :both])
      wake!(db, "w#{i}", session, state, fired_at, turn_seq, kind, Enum.random(scopes), form)
    end

    returned =
      for layout <- [:mixed, :inline], scope <- scopes, raiser <- sessions ++ ["nobody"] do
        pinned =
          rows!(db, Escalation.terminal_historical_notifications_sql(layout), scope, raiser)

        assert pinned == rows!(db, unpinned_sql(layout), scope, raiser)
        length(pinned)
      end

    # The comparison is over real results, not empty ones.
    assert Enum.sum(returned) > 100
    assert Enum.count(returned, &(&1 > 0)) > 20
  end
end
