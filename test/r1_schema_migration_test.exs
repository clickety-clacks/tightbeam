defmodule Tightbeam.R1SchemaMigrationTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Schema}
  @fixture Path.expand("fixtures/r1_o2_v1.sql", __DIR__)
  @fixture_sha "065102fc0394262f6a7f3e71f0a8bc021fe02833875e840739c743f6837797bc"
  setup do
    db = start_supervised!({DB, name: :r1_schema_db, path: ":memory:"})
    %{db: db}
  end

  test "fresh bootstrap writes nullable R1 shape and restarts without duplicate columns", %{
    db: db
  } do
    assert :ok = Schema.ensure_all(db)
    assert shape(db) == [["decision-request-concise-ask-v1"]]
    assert_columns(db)
    seed(db)
    assert rows(db, "SELECT reminderState FROM assignments") == [[nil]]
    assert rows(db, "SELECT payload FROM condition_facts") == [[nil]]
    assert :ok = Schema.ensure_all(db)
    assert_columns(db)
    assert rows(db, "PRAGMA foreign_key_check") == []
  end

  test "exact O2 upgrade preserves old rows, nulls, O2 objects and stored payload on restart", %{
    db: db
  } do
    load_o2(db)
    seed(db)
    assignment_columns = columns(db, "assignments")
    assignments = rows(db, "SELECT * FROM assignments")
    facts = rows(db, "SELECT * FROM condition_facts")
    objects = guards(db)
    assert :ok = Schema.ensure_all(db)
    assert shape(db) == [["decision-request-concise-ask-v1"]]
    # Preserve every historical value despite Firehose's explicit table rebuild.
    assert rows(db, "SELECT #{Enum.join(assignment_columns, ",")} FROM assignments") ==
             assignments

    assert rows(db, "SELECT reminderState,closedByProcess FROM assignments") == [[nil, nil]]
    assert rows(db, "SELECT * FROM condition_facts") == Enum.map(facts, &(&1 ++ [nil]))
    # HarnessHealth owns a stamped copy migration after R1/O2 activation; its
    # old six-class guards are intentionally replaced by the exact other-class
    # target set and are covered by harness_health_test.
    preserved_objects =
      Enum.reject(objects, &String.starts_with?(Enum.at(&1, 1), "harness_health_"))

    object_names = Enum.map(preserved_objects, &Enum.at(&1, 1))

    assert Enum.filter(guards(db), &(Enum.at(&1, 1) in object_names)) ==
             Enum.map(preserved_objects, fn [type, name, sql] ->
               [type, name, successor_guard(name, sql)]
             end)

    assert_columns(db)
    :ok = DB.execute(db, ~s(UPDATE assignments SET reminderState='{"version":1}'))
    :ok = DB.execute(db, ~s(UPDATE condition_facts SET payload='{"version":1}'))
    assert :ok = Schema.ensure_all(db)
    assert rows(db, "SELECT reminderState FROM assignments") == [[~s({"version":1})]]
    assert rows(db, "SELECT payload FROM condition_facts") == [[~s({"version":1})]]
    assert rows(db, "PRAGMA foreign_keys") == [[1]]
    assert rows(db, "PRAGMA foreign_key_check") == []
  end

  test "R1 stamp refusal rolls back both columns and preserves old rows and predecessor stamp", %{
    db: db
  } do
    load_o2(db)
    seed(db)

    :ok =
      DB.execute(
        db,
        "CREATE TRIGGER refuse_r1 BEFORE UPDATE ON schema_stamp WHEN NEW.shape='row-driven-r1-v1-019' BEGIN SELECT RAISE(ABORT, 'R1 fixture refusal'); END"
      )

    :ok =
      DB.execute(
        db,
        "INSERT INTO work_items (id,title,ownerUserId,state,createdByUser,createdAt) VALUES ('wi_r1','Historical close','fixture','closed','fixture',1)"
      )

    assignments = rows(db, "SELECT * FROM assignments")
    facts = rows(db, "SELECT * FROM condition_facts")
    old_columns = rows(db, "PRAGMA table_info(work_items)")
    old_fields = columns(db, "work_items") |> Enum.join(",")
    old_items = rows(db, "SELECT #{old_fields} FROM work_items")
    before = snapshot(db)
    assert_raise DB.Error, fn -> Schema.ensure_all(db) end
    assert snapshot(db) == before
    assert plan_history_objects(db) == []
    assert sentinel_launch_objects(db) == []
    refute "activity" in columns(db, "turn_events")
    assert rows(db, "PRAGMA table_info(work_items)") == old_columns
    assert rows(db, "SELECT * FROM work_items") == old_items

    assert rows(
             db,
             "SELECT name FROM sqlite_master WHERE name LIKE 'harness_compaction_observations%'"
           ) == []

    assert rows(
             db,
             "SELECT name FROM sqlite_master WHERE name LIKE 'harness_switch_context%' ORDER BY name"
           ) == []

    assert rows(db, "SELECT * FROM assignments") == assignments
    assert rows(db, "SELECT * FROM condition_facts") == facts
    assert shape(db) == [["row-driven-o2-v1-019"]]
    refute "reminderState" in columns(db, "assignments")
    refute "payload" in columns(db, "condition_facts")
    :ok = DB.execute(db, "DROP TRIGGER refuse_r1")
    assert :ok = Schema.ensure_all(db)

    assert plan_history_objects(db) == [
             ["index", "work_item_plan_current"],
             ["table", "work_item_plan_history"]
           ]

    assert sentinel_launch_objects(db) == [
             ["table", "condition_fact_sentinel_launch"],
             ["index", "condition_fact_sentinel_launch_by_launch"],
             ["table", "sentinel_launches"],
             ["index", "sentinel_launches_open"],
             ["table", "sentinel_observations"],
             ["index", "sentinel_observations_order"]
           ]

    assert_columns(db)
    assert ["closeReason"] -- columns(db, "work_items") == []
    assert "activity" in columns(db, "turn_events")

    assert rows(db, "SELECT #{old_fields},closeReason FROM work_items") ==
             Enum.map(old_items, &(&1 ++ [nil]))

    :ok = DB.execute(db, "UPDATE work_items SET closeReason='completed' WHERE id='wi_r1'")
    assert :ok = Schema.ensure_all(db)
    assert rows(db, "SELECT closeReason FROM work_items") == [["completed"]]

    assert rows(
             db,
             "SELECT name FROM sqlite_master WHERE name LIKE 'harness_switch_context%' ORDER BY name"
           ) ==
             [
               ["harness_switch_context_message"],
               ["harness_switch_context_pending"],
               ["harness_switch_contexts"]
             ]
  end

  test "unknown shape refuses without changing rows or adopting R1", %{db: db} do
    load_o2(db)
    seed(db)
    :ok = DB.execute(db, "UPDATE schema_stamp SET shape='unknown-r1-predecessor'")
    before = snapshot(db)
    assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert snapshot(db) == before
  end

  defp load_o2(db) do
    sql = File.read!(@fixture)
    # Exact generated DDL from eff3da0a, not a relabeled successor database.
    assert Base.encode16(:crypto.hash(:sha256, sql), case: :lower) == @fixture_sha
    :ok = DB.execute(db, sql)
    assert shape(db) == [["row-driven-o2-v1-019"]]
  end

  defp seed(db) do
    :ok =
      DB.execute(
        db,
        "INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,createdAt,updatedAt) VALUES ('r1-fixture','r1','fixture','user:fixture','coder','fixture','fixture_provider','fixture-model',1,1)"
      )

    :ok =
      DB.execute(
        db,
        "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt) VALUES ('r1-old','old row','r1-fixture','fixture',1)"
      )

    :ok =
      DB.execute(
        db,
        "INSERT INTO condition_facts(ts,kind,scope,origin,ownerUserId) VALUES (1,'fixture','r1-old','user:fixture','fixture')"
      )
  end

  defp assert_columns(db) do
    for {table, column} <- [{"assignments", "reminderState"}, {"condition_facts", "payload"}] do
      assert [[_, ^column, "TEXT", 0, nil, 0]] =
               Enum.filter(rows(db, "PRAGMA table_info(#{table})"), &(Enum.at(&1, 1) == column))
    end
  end

  defp columns(db, table), do: Enum.map(rows(db, "PRAGMA table_info(#{table})"), &Enum.at(&1, 1))

  defp shape(db), do: rows(db, "SELECT shape FROM schema_stamp")

  # Preserve terminal-principal predicates while adding the explicit rowVersion checks.
  defp successor_guard(name, sql)
       when name in ~w(decision_requests_terminal_insert_guard decision_requests_terminal_update_guard) do
    assert String.contains?(sql, "\nWHEN ")
    assert String.contains?(sql, "))\nBEGIN\n")

    sql
    |> String.replace("BEFORE UPDATE OF status ON", "BEFORE UPDATE ON")
    |> String.replace(
      "\nWHEN ",
      "\nWHEN typeof(NEW.rowVersion) <> 'integer' OR NEW.rowVersion < 1 OR\n  ("
    )
    |> String.replace("))\nBEGIN\n", ")))\nBEGIN\n")
  end

  defp successor_guard("supervision_liveness_sidecar_insert_coherent", sql) do
    # Qualify the exact historical guard before expecting its lineage and
    # leased continuation-retry successor; all other objects stay byte exact.
    Tightbeam.SchemaShapeRuntimeFixture.continuation_retry_successor_guard!(sql)
  end

  defp successor_guard(name, sql)
       when name in [
              "supervision_fired_lineage_sidecar_identity_immutable",
              "supervision_fired_lineage_sidecar_required_delete"
            ] do
    marker = "w.reresolve = 'lineage'\n)"

    replacement =
      "w.reresolve = 'lineage'\n  UNION ALL\n" <>
        "  SELECT 1 FROM notice_batch_members m\n" <>
        "  JOIN notice_batches b ON b.batchId=m.batchId AND b.deliveryWakeId=OLD.wakeId\n" <>
        "  JOIN wakes w ON w.wakeId=m.sourceWakeId\n" <>
        "  WHERE m.state='included' AND w.state='fired' AND w.consumer='prompt'\n" <>
        "    AND w.origin='process:tightbeam' AND w.reresolve='lineage'\n)"

    assert String.contains?(sql, marker)
    String.replace(sql, marker, replacement)
  end

  defp successor_guard("supervision_lineage_fire_requires_sidecar", sql) do
    marker = "WHERE t.wakeId = NEW.wakeId AND t.assignmentId = NEW.assignmentId\n    )"

    replacement =
      "WHERE t.wakeId = NEW.wakeId AND t.assignmentId = NEW.assignmentId\n" <>
        "      UNION ALL\n" <>
        "      SELECT 1 FROM turns t\n" <>
        "      JOIN notice_batches b ON b.deliveryWakeId=t.wakeId\n" <>
        "      JOIN notice_batch_members m ON m.batchId=b.batchId AND m.state='included'\n" <>
        "      JOIN wakes source ON source.wakeId=m.sourceWakeId\n" <>
        "      WHERE source.wakeId=NEW.wakeId AND source.assignmentId=NEW.assignmentId\n    )"

    assert String.contains?(sql, marker)
    String.replace(sql, marker, replacement)
  end

  defp successor_guard(_name, sql), do: sql

  defp plan_history_objects(db) do
    rows(db, """
    SELECT type,name FROM sqlite_master
    WHERE name IN ('work_item_plan_history','work_item_plan_current') ORDER BY name
    """)
  end

  defp sentinel_launch_objects(db) do
    rows(db, """
    SELECT type,name FROM sqlite_master
    WHERE name IN ('sentinel_launches','sentinel_launches_open',
                   'condition_fact_sentinel_launch','condition_fact_sentinel_launch_by_launch',
                   'sentinel_observations','sentinel_observations_order')
    ORDER BY name
    """)
  end

  defp guards(db),
    do:
      rows(
        db,
        "SELECT type,name,sql FROM sqlite_master WHERE type IN ('index','trigger') AND sql IS NOT NULL ORDER BY name"
      )

  defp snapshot(db),
    do:
      {rows(db, "SELECT * FROM assignments"), rows(db, "SELECT * FROM condition_facts"),
       rows(db, "SELECT * FROM schema_stamp"), rows(db, "PRAGMA table_info(assignments)"),
       rows(db, "PRAGMA table_info(condition_facts)"), guards(db)}

  defp rows(db, sql) do
    {:ok, rows} = DB.query(db, sql)
    rows
  end
end
