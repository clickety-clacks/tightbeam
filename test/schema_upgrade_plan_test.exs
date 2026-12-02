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

  defp restore_fixture(tmp, fixture) do
    %{base: base, payload: payload} =
      GuardRuntimeFixture.prepare!(tmp, "release_upgrade_boot.exs")

    File.mkdir_p!(base)
    path = Path.join(base, "state.db")
    assert {"", 0} = System.cmd("sqlite3", ["-batch", "-bail", path, ".read \"#{fixture}\""])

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
