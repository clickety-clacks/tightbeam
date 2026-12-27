defmodule Tightbeam.HolderProdUpgradeTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, GuardRuntimeFixture, HolderProd, LiveBaseAdmission, Model, Org, Schema}
  alias Tightbeam.Schema.UpgradePlan

  @fixture Path.expand("fixtures/releases/0.1.17+5741.sql", __DIR__)
  @marker "holder-prod-agent-pending/v1"

  @tag :tmp_dir
  test "shipped schema upgrades by retiring the unused quiet index and repeat boot is inert", %{
    tmp_dir: tmp
  } do
    db = restore(tmp)

    # The shipped +5741 fixture predates this access path. Add the later
    # predecessor's exact index to exercise the upgrade that previously failed.
    assert :ok =
             DB.execute(db, """
             CREATE INDEX holder_prod_quiet_wake
             ON wakes(sessionKey, assignmentId,
               MAX(createdAt, COALESCE(firedAt,0), COALESCE(canceledAt,0)) DESC)
             WHERE state IN ('fired','canceled') AND consumer='prompt' AND digest=0
               AND NOT (waitMode IS 'dependency' AND assignmentId IS NULL
                 AND work_item_id IS NOT NULL AND obligationRef IS work_item_id)
               AND NOT (origin='process:tightbeam'
                 AND COALESCE(substr(obligationRef,1,26)='assignment-holder-prod-v1:',0))
               AND (creatorSessionKey=sessionKey OR (assignmentId IS NOT NULL AND (
                 deliveredTurnSeq IS NOT NULL OR firedAt IS NOT NULL OR
                 (canceledAt>=dueAt AND waitMode IS NULL AND conditionKind IS NULL)
               )))
             """)

    assert [[_]] = query!(db, "SELECT sql FROM sqlite_schema WHERE name='holder_prod_quiet_wake'")

    assert {:ok, plan} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert Enum.any?(plan, &(&1.name == :holder_prod_agent_pending))
    assert :ok = Schema.ensure_all(db)

    assert [] == query!(db, "SELECT sql FROM sqlite_schema WHERE name='holder_prod_quiet_wake'")

    assert_pinned_objects(db)

    marker =
      query!(db, "SELECT * FROM supervision_liveness_migrations WHERE migrationId=?1", [@marker])

    assert :ok = Schema.ensure_all(db)

    assert query!(db, "SELECT * FROM supervision_liveness_migrations WHERE migrationId=?1", [
             @marker
           ]) == marker

    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert_prod_queries(db)
  end

  @tag :tmp_dir
  test "interruption before the agent index marker rolls back its exact DDL and retry completes",
       %{
         tmp_dir: tmp
       } do
    db = restore(tmp)

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER interrupt_bundle_upgrade
             BEFORE INSERT ON supervision_liveness_migrations
             WHEN NEW.migrationId='holder-prod-agent-pending/v1'
             BEGIN SELECT RAISE(ABORT, 'fixture interrupted agent index upgrade'); END;
             """)

    assert_raise MatchError, fn -> Schema.ensure_all(db) end

    assert [] ==
             query!(db, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
               @marker
             ])

    assert [[0]] ==
             query!(db, """
             SELECT COUNT(*) FROM sqlite_schema
             WHERE name='holder_prod_agent_pending_creator'
             """)

    assert :ok = DB.execute(db, "DROP TRIGGER interrupt_bundle_upgrade")
    # Admit earlier committed stamp transitions as a restarted owner would.
    stop_supervised!(DB)
    base = Path.join(tmp, "base")
    db = open_fixture(base, Path.join(tmp, "tightbeam"), Path.join(base, "state.db"))
    assert :ok = Schema.ensure_all(db)
    assert_pinned_objects(db)
    assert :ok = Schema.ensure_all(db)
    assert_prod_queries(db)
  end

  defp restore(tmp) do
    %{base: base, payload: payload} =
      GuardRuntimeFixture.prepare!(tmp, "release_upgrade_boot.exs")

    File.mkdir_p!(base)
    path = Path.join(base, "state.db")
    assert {"", 0} = System.cmd("sqlite3", ["-batch", "-bail", path, ".read \"#{@fixture}\""])

    open_fixture(base, payload, path)
  end

  defp open_fixture(base, payload, path) do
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

  defp assert_pinned_objects(db) do
    assert [[actual]] =
             query!(
               db,
               "SELECT sql FROM sqlite_schema WHERE name='holder_prod_agent_pending_creator'"
             )

    assert actual == HolderProd.agent_pending_index_statement()

    assert [] ==
             query!(
               db,
               "SELECT name FROM sqlite_schema WHERE name IN ('holder_prod_bundle_members','holder_prod_attempt_history')"
             )
  end

  defp assert_prod_queries(db) do
    :ok = Org.put_setting(db, "holder-prod-mode", "sending")
    query!(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('upgrade-owner',0,1)")

    Org.create(db, %{
      session_key: "upgrade-holder",
      display_name: "Upgrade holder",
      owner_user_id: "upgrade-owner",
      origin: "user:upgrade-owner",
      archetype: "default",
      harness: "codex",
      provider: "openai",
      model: Model.new("fixture"),
      host: "test-host"
    })

    at = System.system_time(:millisecond)

    query!(
      db,
      """
      INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
      VALUES ('upgrade-assignment','upgrade query proof','upgrade-holder','upgrade-holder',?1,'open')
      """,
      [at - 3_600_000]
    )

    # Readback uses the forced-index single-assignment query; sweep uses the
    # global query, then rechecks through that same single-assignment query.
    assert %{state: "scheduled"} = HolderProd.evidence(db, "upgrade-assignment", "upgrade-holder")
    # The shipped fixture also has one stalled agent besides our query-proof agent.
    assert {:ok, {"sending", 2}} = HolderProd.sweep(db, at)

    assert %{state: "pending", wakeId: id} =
             HolderProd.evidence(db, "upgrade-assignment", "upgrade-holder")

    assert is_binary(id)

    query!(db, """
    WITH RECURSIVE history(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM history WHERE n<100000)
    INSERT INTO assignment_holder_prod_attempts
      (episodeId,assignmentId,holderKey,repeatNumber,admittedAt,wakeId)
    SELECT 'historical-' || n,'upgrade-assignment','upgrade-holder',0,1,NULL FROM history
    """)

    for sql <- HolderProd.candidate_queries() do
      plan =
        query!(db, "EXPLAIN QUERY PLAN " <> sql, [
          "upgrade-assignment",
          "assignment-holder-prod-v1:",
          at,
          0
        ])
        |> Enum.map_join("\n", fn row -> List.last(row) end)

      assert plan =~ "holder_prod_attempt_episode (episodeId=?)"
      assert plan =~ "holder_prod_agent_pending_creator (creatorSessionKey=?)"
      refute plan =~ "SCAN n"
    end

    assert %{state: "pending", wakeId: ^id} =
             HolderProd.evidence(db, "upgrade-assignment", "upgrade-holder")
  end

  defp query!(db, sql, params \\ []) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end
end
