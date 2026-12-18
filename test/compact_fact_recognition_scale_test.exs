defmodule Tightbeam.CompactFactRecognitionScaleTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{ConditionFacts, DB, GuardRuntimeFixture, Schema, WakeStore, Wakes}
  alias Tightbeam.DB.Txn

  @pending 750
  @history 25_000
  @kind "flat-recognition"
  @samples 15

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp_dir} do
    # Two databases with the same pending set; only `db` later gains the fired
    # history, so `fresh` stays the day-one baseline it is timed against.
    [db, fresh] =
      for name <- ["aged", "fresh"] do
        prepared =
          GuardRuntimeFixture.prepare!(Path.join(tmp_dir, name), "schema_shape_runtime.exs")

        db =
          start_supervised!(
            Supervisor.child_spec(
              {DB,
               name: nil,
               path: Path.join(prepared.base, "state.db"),
               guard_inputs: [],
               payload_root: prepared.payload},
              id: name
            )
          )

        :ok = Schema.ensure_all(db)
        db
      end

    on_exit(fn -> Application.delete_env(:tightbeam, :compact_wake_writes) end)
    %{db: db, fresh: fresh}
  end

  # The fact writer recognizes eager waits inside its own transaction. Compact
  # trigger rows outlive their wake, so the cost must follow the pending
  # count, not the number of same-kind waits ever filed.
  @tag timeout: 600_000
  test "eager recognition stays flat as fired same-kind compact waits accumulate", %{
    db: db,
    fresh: fresh
  } do
    sql = WakeStore.fact_matches_sql("f.id=?1", :mixed, :wake_ids)

    seed_pending!(db)
    seed_pending!(fresh)
    {:ok, rows} = DB.query(db, sql, [1_000_000])
    matched = Enum.map(rows, &hd/1)
    assert length(matched) == @pending
    assert {:ok, ^rows} = DB.query(fresh, sql, [1_000_000])

    # Fired history: same-kind compact waits that resolved long ago.
    :ok =
      DB.execute(db, """
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<#{@history})
      INSERT INTO wakes(wakeId,sessionKey,origin,prompt,consumer,dueAt,state,createdAt,firedAt,firedBy)
      SELECT 'history-'||i,'recipient','process:test','Old','prompt',#{Wakes.no_deadline()},
        'fired',1,2,'condition' FROM n;
      INSERT INTO wake_triggers(wakeId,dueAt,conditionKind,conditionScope,conditionAfterId)
      SELECT wakeId,#{Wakes.no_deadline()},'#{@kind}','old-'||rowid,0 FROM wakes
      WHERE wakeId LIKE 'history-%';
      """)

    # Both are timed with their writes checkpointed into the database file, so
    # the history insert's write-ahead log does not count as history cost.
    for target <- [db, fresh] do
      assert {:ok, [[0, _, _]]} = DB.query(target, "PRAGMA wal_checkpoint(TRUNCATE)")
    end

    # The two databases are sampled alternately, so load on the runner falls
    # on both sides of the comparison rather than on whichever was timed last.
    {day_one, aged} = paired_medians(fresh, db, sql, matched)

    {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, [1_000_000])
    plan = Enum.map_join(plan, " | ", &List.last/1)
    refute plan =~ "wake_triggers_condition"

    IO.puts(
      "Compact fact recognition " <>
        JSON.encode!(%{
          pending: @pending,
          fired_same_kind_history: @history,
          day_one_median_ms: day_one,
          aged_median_ms: aged
        })
    )

    assert aged <= day_one * 3 + 2.0

    # Filing the fact recognizes exactly the pending waits in both layouts and
    # leaves the fired history alone.
    assert %{fact_id: fact_id} =
             ConditionFacts.file(db, :compact_recognition_scheduler, %{
               kind: @kind,
               scope: "probe",
               origin: "process:test",
               owner_user_id: "owner"
             })

    assert {:ok, [[@pending]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE wakeId LIKE 'pending-%' AND firedBy='condition' AND firedAt IS NOT NULL"
             )

    assert {:ok, [[@history]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE wakeId LIKE 'history-%' AND firedAt=2"
             )

    assert {:ok, []} =
             DB.transaction(db, &Wakes.recognize_condition_fact_in_txn(&1, fact_id))
  end

  defp seed_pending!(db) do
    :ok =
      DB.execute(db, """
      INSERT INTO users(userId,isAdmin,createdAt) VALUES ('owner',1,1);
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES ('recipient','Recipient','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1);
      """)

    # A pending set of production size: half compact, half inline, all on one kind
    # and scope.
    for i <- 1..@pending do
      Application.put_env(:tightbeam, :compact_wake_writes, rem(i, 2) == 0)

      Wakes.schedule(db, %{
        wake_id: "pending-#{i}",
        session_key: "recipient",
        origin: "process:test",
        prompt: "Pending #{i}",
        due_at: Wakes.no_deadline(),
        condition_kind: @kind,
        condition_scope: "probe",
        compact_trigger: true
      })
    end

    Application.put_env(:tightbeam, :compact_wake_writes, false)

    assert {:ok, [[compact]]} = DB.query(db, "SELECT COUNT(*) FROM wake_triggers")
    assert compact == div(@pending, 2)

    :ok =
      DB.execute(db, """
      INSERT INTO condition_facts(id,ts,kind,scope,origin)
      VALUES (1000000, 1, '#{@kind}', 'probe', 'process:test');
      """)
  end

  # Median query time on each database over interleaved samples, after
  # dropping the first rounds as warm-up. Each round alternates which database
  # goes first.
  defp paired_medians(fresh, aged, sql, matched) do
    rounds =
      for round <- 1..(@samples + 3) do
        order = if rem(round, 2) == 0, do: [fresh, aged], else: [aged, fresh]
        [first, second] = Enum.map(order, &time_once(&1, sql, matched))
        if rem(round, 2) == 0, do: {first, second}, else: {second, first}
      end
      |> Enum.drop(3)

    {median(Enum.map(rounds, &elem(&1, 0))), median(Enum.map(rounds, &elem(&1, 1)))}
  end

  defp time_once(db, sql, matched) do
    {:ok, {elapsed, rows}} =
      DB.transaction(db, fn txn ->
        started = System.monotonic_time(:microsecond)
        rows = Txn.q(txn, sql, [1_000_000])
        {System.monotonic_time(:microsecond) - started, rows}
      end)

    assert Enum.map(rows, &hd/1) == matched
    elapsed
  end

  defp median(times) do
    times = Enum.sort(times)
    Enum.at(times, div(length(times), 2)) / 1000
  end
end
