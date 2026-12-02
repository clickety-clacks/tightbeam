defmodule Tightbeam.SchemaUpgradePlanTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, GuardRuntimeFixture, LiveBaseAdmission, Schema}
  alias Tightbeam.Schema.UpgradePlan

  for fixture <- Path.wildcard(Path.join(__DIR__, "fixtures/releases/*.sql")) do
    @tag :tmp_dir
    test "plan matches the upgrade of #{Path.basename(fixture)}", %{tmp_dir: tmp} do
      db = restore_fixture(tmp, unquote(fixture))

      assert {:ok, planned} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
      assert {:ok, actual} = observed_upgrade(db)
      assert Enum.map(planned, &Map.delete(&1, :name)) == actual

      assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
      assert {:ok, []} = observed_upgrade(db)
    end
  end

  @tag :tmp_dir
  test "every admitted stamp has a continuous path to the target stamp", %{tmp_dir: tmp} do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)
    observed = UpgradePlan.snapshot(db)
    [current | supported] = Schema.guard_compatible_stamps()

    for stamp <- supported do
      assert {:ok, steps} = UpgradePlan.plan(%{observed | stamp: stamp})
      stamped_steps = Enum.filter(steps, &(&1.selected_by == :schema_stamp))

      assert current ==
               Enum.reduce(stamped_steps, stamp, fn step, predecessor ->
                 assert step.predecessor == predecessor
                 step.target
               end)
    end

    assert {:error, {:unsupported_schema_stamp, "unknown"}} =
             UpgradePlan.plan(%{observed | stamp: "unknown"})
  end

  @tag :tmp_dir
  test "a marker-selected step runs before the route rebuild", %{tmp_dir: tmp} do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)

    assert :ok =
             DB.execute(db, """
             DROP INDEX row_reaction_receipt_candidates;
             DELETE FROM supervision_liveness_migrations
             WHERE migrationId='terminal-row-reaction-receipts/v1';
             """)

    assert {:ok, planned} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert {:ok, actual} = observed_upgrade(db)
    assert Enum.map(planned, &Map.delete(&1, :name)) == actual

    receipt_marker =
      {:marker, {"supervision_liveness_migrations", "terminal-row-reaction-receipts/v1"}}

    route_shape = {:stored_shape, :route_identifiers}

    assert Enum.filter(Enum.map(actual, & &1.selected_by), &(&1 in [receipt_marker, route_shape])) ==
             [receipt_marker, route_shape]

    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
  end

  @tag :tmp_dir
  test "a pending hot-query index marker matches the index changes that run", %{tmp_dir: tmp} do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)

    assert :ok =
             DB.execute(db, """
             DROP INDEX assignments_reviews_assignment;
             DROP INDEX assignment_revocation_generation_reopened;
             CREATE UNIQUE INDEX assignment_revocation_generation_reopened
               ON assignment_revocation_generations(assignmentId, reopeningId)
               WHERE reopeningId IS NOT NULL;
             DELETE FROM hot_query_indexes_migration;
             """)

    assert {:ok, planned} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert {:ok, actual} = observed_upgrade(db)
    assert Enum.map(planned, &Map.delete(&1, :name)) == actual
    assert Enum.any?(actual, &(&1.selected_by == {:marker, "hot_query_indexes_migration"}))

    assert {:ok, [[0]]} = DB.query(db, "SELECT id FROM hot_query_indexes_migration")

    assert {:ok, [["assignments_reviews_assignment", 0]]} =
             DB.query(
               db,
               "SELECT name, partial FROM pragma_index_list('assignments') WHERE name='assignments_reviews_assignment'"
             )

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT partial FROM pragma_index_list('assignment_revocation_generations') WHERE name='assignment_revocation_generation_reopened'"
             )

    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert {:ok, []} = observed_upgrade(db)
  end

  for {source, normalization?} <- [{"human", false}, {"legacy-input", true}] do
    @tag :tmp_dir
    test "unconstrained turns with #{source} converge after upgrade", %{tmp_dir: tmp} do
      fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
      db = restore_fixture(tmp, fixture, &remove_turn_trigger_source_check/1)

      assert {:ok, _} =
               DB.query(
                 db,
                 """
                 INSERT INTO turns (sessionKey, messageId, origin, prompt, createdAt, triggerSource)
                 VALUES ('fixture-session', 'fixture-message', 'user:fixture', 'fixture prompt', 1, ?1)
                 """,
                 [unquote(source)]
               )

      assert {:ok, planned} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
      assert {:ok, actual} = observed_upgrade(db)
      assert Enum.map(planned, &Map.delete(&1, :name)) == actual

      assert Enum.any?(actual, &(&1.selected_by == {:stored_shape, :neutral_turn_trigger_source})) ==
               unquote(normalization?)

      assert {:ok, [["human"]]} =
               DB.query(db, "SELECT triggerSource FROM turns WHERE messageId='fixture-message'")

      after_upgrade = UpgradePlan.snapshot(db)
      assert after_upgrade.stored_shapes.neutral_turn_trigger_source == :neutral_rows
      assert {:ok, []} = UpgradePlan.plan(after_upgrade)
      assert {:ok, []} = observed_upgrade(db)
    end
  end

  test "the session-reparent predecessor adds provenance without a row normalization" do
    fixture = Path.join(__DIR__, "fixtures/artifact_durability_reparent_9082cb14.sql")
    db = start_supervised!({DB, path: ":memory:", name: nil})
    assert :ok = DB.execute(db, File.read!(fixture))
    assert :ok = DB.execute(db, "PRAGMA foreign_keys=ON")

    snapshot = UpgradePlan.snapshot(db)
    assert snapshot.stamp == "session-reparent-v1-019"
    assert snapshot.stored_shapes.neutral_turn_trigger_source == :missing_column
    assert {:ok, planned} = UpgradePlan.plan(snapshot)

    assert {:ok, actual} = observed_upgrade(db)
    expected = Enum.map(planned, &Map.delete(&1, :name))
    assert turn_provenance_steps(actual) == turn_provenance_steps(expected)
    assert stamped_steps(actual) == stamped_steps(expected)

    assert [%{selected_by: {:stored_shape, :turn_chat_provenance}}] =
             turn_provenance_steps(actual)

    after_upgrade = UpgradePlan.snapshot(db)
    assert after_upgrade.stored_shapes.neutral_turn_trigger_source == :neutral_rows
    assert {:ok, []} = UpgradePlan.plan(after_upgrade)
    assert {:ok, []} = observed_upgrade(db)
  end

  defp stamped_steps(steps), do: Enum.filter(steps, &match?(%{selected_by: :schema_stamp}, &1))

  defp turn_provenance_steps(steps) do
    Enum.filter(steps, fn
      %{selected_by: {:stored_shape, kind}} ->
        kind in [:turn_chat_provenance, :neutral_turn_trigger_source]

      _ ->
        false
    end)
  end

  @tag :tmp_dir
  test "a rolled-back route identifier rebuild is still pending", %{tmp_dir: tmp} do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)

    assert :ok =
             DB.execute(
               db,
               "CREATE TABLE subagent_markers_route_identifiers_v1 (sentinel TEXT)"
             )

    assert {:ok, before} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert Enum.any?(before, &(&1.name == :route_identifiers))

    assert_raise Schema.ShapeError, ~r/could not create the subagent_markers replacement/, fn ->
      Schema.ensure_all(db)
    end

    after_failure_snapshot = UpgradePlan.snapshot(db)
    assert after_failure_snapshot.route_identifiers_rebuild?
    assert {:ok, after_failure} = UpgradePlan.plan(after_failure_snapshot)

    assert Enum.find(after_failure, &(&1.name == :route_identifiers)) ==
             Enum.find(before, &(&1.name == :route_identifiers))

    assert :ok = DB.execute(db, "DROP TABLE subagent_markers_route_identifiers_v1")
    assert :ok = Schema.ensure_all(db)
    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
  end

  defp restore_fixture(tmp, fixture, prepare_db \\ fn _path -> :ok end) do
    %{base: base, payload: payload} =
      GuardRuntimeFixture.prepare!(tmp, "release_upgrade_boot.exs")

    File.mkdir_p!(base)
    path = Path.join(base, "state.db")
    assert {"", 0} = System.cmd("sqlite3", ["-batch", "-bail", path, ".read \"#{fixture}\""])

    prepare_db.(path)

    assert {stamp, 0} =
             System.cmd("sqlite3", ["-batch", "-bail", path, "SELECT shape FROM schema_stamp"])

    %{identity: target} =
      LiveBaseAdmission.prepare!(base <> "-unpopulated", payload_root: payload)

    transition =
      JSON.encode!(%{
        "base" => LiveBaseAdmission.canonical!(base),
        "source" => "unmarked",
        "target" => target,
        "expectedSchema" => String.trim(stamp)
      })

    start_supervised!(
      {DB, path: path, name: nil, payload_root: payload, guard_inputs: [transition: transition]}
    )
  end

  defp remove_turn_trigger_source_check(path) do
    assert {ddl, 0} =
             System.cmd("sqlite3", [
               "-batch",
               "-bail",
               path,
               "SELECT sql FROM sqlite_schema WHERE name='turns'"
             ])

    without_check =
      Regex.replace(~r/triggerSource TEXT CHECK \(.*?\n  \),/s, ddl, "triggerSource TEXT,")

    refute without_check == ddl
    escaped = String.replace(without_check, "'", "''")

    assert {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      assert :ok =
               Exqlite.Sqlite3.execute(conn, """
               PRAGMA writable_schema=ON;
               UPDATE sqlite_schema SET sql='#{escaped}' WHERE name='turns';
               PRAGMA writable_schema=RESET;
               """)
    after
      assert :ok = Exqlite.Sqlite3.close(conn)
    end
  end

  defp observed_upgrade(db) do
    # Observe mutations inside the production transaction. Calls to the
    # migration entry points also occur on the no-op branches.
    calls = [{Exqlite.Sqlite3, :execute, 2}, {DB.Txn, :q, 3}]
    for call <- calls, do: assert(1 == :erlang.trace_pattern(call, true, [:local]))
    assert 1 == :erlang.trace(db, true, [:call])
    assert {:ok, [[stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    try do
      assert :ok = Schema.ensure_all(db)
      barrier = :erlang.trace_delivered(db)
      {:ok, collect_steps(db, barrier, stamp, [])}
    after
      :erlang.trace(db, false, [:call])
      for call <- calls, do: :erlang.trace_pattern(call, false, [:local])
    end
  end

  defp collect_steps(db, barrier, stamp, steps) do
    receive do
      {:trace, ^db, :call, {Exqlite.Sqlite3, :execute, [_conn, sql]}} ->
        {next_stamp, next_steps} = observe_query(sql, [], stamp, steps)
        collect_steps(db, barrier, next_stamp, next_steps)

      {:trace, ^db, :call, {DB.Txn, :q, [_txn, sql, params]}} ->
        {next_stamp, next_steps} = observe_query(sql, params, stamp, steps)
        collect_steps(db, barrier, next_stamp, next_steps)

      {:trace_delivered, ^db, ^barrier} ->
        Enum.reverse(steps)
    after
      5_000 -> flunk("schema upgrade trace was not delivered")
    end
  end

  defp observe_query("INSERT INTO supervision_liveness_migrations" <> _, [id | _], stamp, steps) do
    step = %{
      selected_by: {:marker, {"supervision_liveness_migrations", id}},
      predecessor: :missing,
      target: :present
    }

    {stamp, [step | steps]}
  end

  defp observe_query("INSERT INTO provider_account_schema_stamp" <> _, [shape], stamp, steps) do
    step = %{
      selected_by: {:marker, "provider_account_schema_stamp"},
      predecessor: :missing,
      target: shape
    }

    {stamp, [step | steps]}
  end

  defp observe_query("UPDATE schema_stamp" <> _ = sql, params, stamp, steps) do
    [target, predecessor] =
      case Regex.run(~r/SET shape\s*=\s*\?(\d).*WHERE shape\s*=\s*\?(\d)/s, sql,
             capture: :all_but_first
           ) do
        [target, predecessor] ->
          Enum.map([target, predecessor], &Enum.at(params, String.to_integer(&1) - 1))
      end

    if predecessor == stamp and target != stamp do
      {target, [%{selected_by: :schema_stamp, predecessor: predecessor, target: target} | steps]}
    else
      {stamp, steps}
    end
  end

  defp observe_query("ALTER TABLE turns ADD COLUMN " <> add_column, [], stamp, steps)
       when add_column in [
              "triggerSource TEXT",
              "batchMemberCount INTEGER",
              "isBatchCarrier INTEGER"
            ] do
    [column, _type] = String.split(add_column)

    step = %{
      selected_by: {:stored_shape, :turn_chat_provenance},
      predecessor: {:missing_columns, [column]},
      target: :current
    }

    case steps do
      [
        %{
          selected_by: {:stored_shape, :turn_chat_provenance},
          predecessor: {:missing_columns, earlier}
        }
        | rest
      ] ->
        {stamp, [%{step | predecessor: {:missing_columns, earlier ++ [column]}} | rest]}

      _ ->
        {stamp, [step | steps]}
    end
  end

  defp observe_query("ALTER TABLE " <> sql, [], stamp, steps)
       when sql in [
              "sessions_route_identifiers_v1 RENAME TO sessions",
              "subagent_markers_route_identifiers_v1 RENAME TO subagent_markers"
            ] do
    step = %{
      selected_by: {:stored_shape, :route_identifiers},
      predecessor: :restricted,
      target: :open
    }

    if List.first(steps) == step, do: {stamp, steps}, else: {stamp, [step | steps]}
  end

  defp observe_query(drop, [], stamp, steps)
       when drop in ["DROP TABLE sessions", "DROP TABLE subagent_markers"],
       do: {stamp, steps}

  defp observe_query(
         "UPDATE turns SET triggerSource='human' WHERE triggerSource=?1" <> _,
         [source],
         stamp,
         steps
       ) do
    step = %{
      selected_by: {:stored_shape, :neutral_turn_trigger_source},
      predecessor: {:legacy_rows, source},
      target: :neutral_rows
    }

    {stamp, [step | steps]}
  end

  defp observe_query("CREATE INDEX assignments_reviews_assignment " <> _, [], stamp, steps),
    do: {stamp, [:create_reviews_index | steps]}

  defp observe_query("DROP INDEX assignment_revocation_generation_reopened", [], stamp, steps),
    do: {stamp, [:drop_reopening_index | steps]}

  defp observe_query(
         "CREATE UNIQUE INDEX assignment_revocation_generation_reopened " <> _,
         [],
         stamp,
         steps
       ),
       do: {stamp, [:create_reopening_index | steps]}

  defp observe_query("INSERT INTO hot_query_indexes_migration" <> _, [_applied_at], stamp, steps) do
    assert [:create_reopening_index, :drop_reopening_index, :create_reviews_index | earlier] =
             steps

    step = %{
      selected_by: {:marker, "hot_query_indexes_migration"},
      predecessor: :missing,
      target: :present
    }

    {stamp, [step | earlier]}
  end

  defp observe_query(sql, _params, stamp, steps) do
    # Fail the comparison if a new destructive change is introduced without a
    # corresponding observation. Routine IF NOT EXISTS bootstrap is idempotent.
    if String.starts_with?(sql, [
         "ALTER TABLE",
         "DROP TABLE",
         "DROP TRIGGER",
         "UPDATE sqlite_master"
       ]) do
      {stamp, [{:unrecognized_schema_transition, sql} | steps]}
    else
      {stamp, steps}
    end
  end
end
