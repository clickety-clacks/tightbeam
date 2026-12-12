defmodule Tightbeam.SchemaUpgradePlanTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, GuardRuntimeFixture, LiveBaseAdmission, Schema}
  alias Tightbeam.Schema.UpgradePlan

  @binding_transition Path.join(__DIR__, "fixtures/harklight_connection_binding_transition.sql")
  @external_resource @binding_transition

  # Match the identified migration and its specific constituent SQL. A
  # recognized stamp or marker gives no blanket exemption to other DDL.
  @constituent_statements %{
    {:marker, "harklight_connection_binding_migration"} => [
      Regex.compile!("\\A" <> Regex.escape(String.trim(File.read!(@binding_transition))) <> "\\z")
    ],
    {:marker, {"supervision_liveness_migrations", "holder-prod-unused-indexes-retired/v1"}} => [
      ~r/\ADROP INDEX IF EXISTS holder_prod_(own_wake|quiet_wake|pending_wake)\z/
    ],
    {:marker, {"supervision_liveness_migrations", "wake-holder-activity-retired/v1"}} => [
      ~r/\ADROP INDEX IF EXISTS wakes_holder_activity\z/
    ],
    {:stored_shape, :record_fyis} => [~r/\ADROP TABLE record_fyis\z/],
    {:stored_shape, :assignment_commit_ref_corrections} => [
      ~r/\ADROP TABLE assignment_commit_ref_corrections\z/
    ],
    {:marker, "tool_call_transition_migration"} => [
      ~r/\ADROP INDEX messages_session;\s+DROP INDEX messages_client_dedupe;\s+DROP TABLE messages;\s+ALTER TABLE messages_new RENAME TO messages;\s+CREATE INDEX messages_session ON messages \(sessionKey, seq\);\s+CREATE UNIQUE INDEX messages_client_dedupe\s+ON messages \(sessionKey, deviceId, clientMessageId\)\s+WHERE clientMessageId IS NOT NULL AND deviceId IS NOT NULL;\z/
    ],
    {:marker, {"supervision_liveness_migrations", "pending-recognition-data-format/v1"}} => [
      ~r/\AUPDATE sqlite_master SET sql=\?1 WHERE type='table' AND name='pending_recognition'\z/
    ],
    {:marker, {"supervision_liveness_migrations", "harklight-briefing-binding-key/v1"}} => [
      ~r/\AALTER TABLE harklight_decision_briefings ADD COLUMN bindingKey TEXT NOT NULL DEFAULT 'legacy'\z/,
      ~r/\ACREATE UNIQUE INDEX harklight_decision_briefings_binding\s+ON harklight_decision_briefings\(requestId,bindingKey\)\s*\z/
    ],
    {:marker, {"supervision_liveness_migrations", "harklight-briefing-multi-binding/v1"}} => [
      ~r/\ADROP TABLE harklight_decision_briefings\z/,
      ~r/\AALTER TABLE harklight_decision_briefings_multi_binding RENAME TO harklight_decision_briefings\z/
    ],
    {:stored_shape, :route_identifiers} => [
      ~r/\ADROP TABLE (sessions|subagent_markers)\z/
    ],
    {:stored_shape, :compactor_model_rate_limit_source} => [
      ~r/\ADROP TABLE harness_model_rate_limits_legacy\z/
    ],
    {:stored_shape, :record_events} => [
      ~r/\AALTER TABLE wakes ADD COLUMN recordEventIds TEXT\z/
    ],
    {:stored_shape, :toplines_titles} => [
      ~r/\ADROP TABLE (toplines|topline_concerns|toplines_v6_toplines_copy|toplines_v6_topline_concerns_copy)\z/
    ],
    {:marker, "wake_delivery_backfill"} => [
      ~r/\AALTER TABLE wakes ADD COLUMN deliveredTurnSeq INTEGER\z/
    ],
    {:marker, "subscription_schema"} => [
      ~r/\AALTER TABLE sentinel_subscriptions ADD COLUMN (mode|afterFact|fallbackMs|fallbackAt|fulfilledAt)\b[^;]*\z/
    ],
    {:marker, "supervision_receipt_cancellation_epoch"} => [
      ~r/\ADROP TRIGGER (wake_cancellations_pending_insert|wakes_typed_cancellation_required)\z/,
      ~r/\AALTER TABLE wake_cancellations RENAME TO wake_cancellations_receipt_source_previous_v1\z/,
      ~r/\ADROP TABLE wake_cancellations_receipt_source_previous_v1\z/
    ],
    {:marker, "effort_holder_activity_cancellation_epoch"} => [
      ~r/\AUPDATE sqlite_master SET sql=\?1 WHERE type='table' AND name='wake_cancellations'\z/
    ],
    {:marker, {"supervision_liveness_migrations", "row-reaction-cancellation/v1"}} => [
      ~r/\AUPDATE sqlite_master SET sql=\?1 WHERE type='table' AND name='wake_cancellations'\z/
    ],
    {:marker, {"supervision_liveness_migrations", "retirement-continuation-cancellation/v1"}} => [
      ~r/\AUPDATE sqlite_master SET sql=\?1 WHERE type='table' AND name='wake_cancellations'\z/
    ],
    {:marker, "harness_health_schema_stamp"} => [
      ~r/\ADROP TRIGGER IF EXISTS harness_health_(observation_(assignment_holder|identity_immutable|attachment_once|no_delete)|incident_(identity_immutable|resolution_once|no_delete)|member_immutable_(update|delete)|assignment_(holder|immutable_update|immutable_delete))\z/,
      ~r/\AALTER TABLE harness_health_(observations|incidents|members|assignments) RENAME TO harness_health_\1__pre_other\z/,
      ~r/\ADROP TABLE harness_health_(observations|incidents|members|assignments)__pre_other\z/
    ],
    {:stamp, "cannot-proceed-v1-019"} => [
      ~r/\ADROP TRIGGER (wakes_typed_cancellation_required|wake_cancellations_pending_insert)\z/,
      ~r/\AALTER TABLE wake_cancellations RENAME TO wake_cancellations_before_cannot_proceed\z/,
      ~r/\ADROP TABLE (wake_cancellations_before_cannot_proceed|attests)\z/,
      ~r/\AALTER TABLE attests_cannot_proceed_v1 RENAME TO attests\z/
    ],
    {:stamp, "delivery-owner-reparent-v1-019"} => [
      ~r/\ADROP TABLE (session_reparent_events|session_reparent_events_agent_v1)\z/
    ],
    {:stamp, "artifact-origin-v1-019"} => [
      ~r/\AALTER TABLE artifacts ADD COLUMN (originHost|originWorkspace) TEXT\z/
    ],
    {:stamp, "identity-publication-denial-diagnostic-v1-019"} => [
      ~r/\AALTER TABLE identity_publication_markers ADD COLUMN denialDiagnostic TEXT\z/
    ],
    {:stamp, "work-item-delivery-owner-v1-019"} => [
      ~r/\AALTER TABLE work_items ADD COLUMN deliveryOwnerSessionKey TEXT NULL REFERENCES sessions\(sessionKey\)\z/
    ],
    {:stamp, "assignment-source-replacement-v1-019"} => [
      ~r/\ADROP TRIGGER (wake_cancellations_pending_insert|wakes_typed_cancellation_required)\z/,
      ~r/\AALTER TABLE wake_cancellations RENAME TO wake_cancellations_assignment_replacement_previous_v1\z/,
      ~r/\ADROP TABLE wake_cancellations_assignment_replacement_previous_v1\z/
    ],
    {:stamp, "notice-source-storage-v1-019"} => [
      ~r/\AALTER TABLE wakes ADD COLUMN (sourceClientIdentity|sourceAttachments|sourceVisibilityScope|sourceAddress)\b[^;]*\z/,
      ~r/\ADROP TABLE notice_batch_members; ALTER TABLE notice_source_members_migration RENAME TO notice_batch_members\z/,
      ~r/\ADROP TABLE (notice_delivery_policies|notice_batching_lane_policies)\z/
    ],
    {:stamp, "decision-request-row-schema-v2-019"} => [
      ~r/\AALTER TABLE decision_requests ADD COLUMN rowSchemaRevision INTEGER NOT NULL DEFAULT 1\z/
    ],
    {:stamp, "launch-preparation-boot-v1-0110"} => [
      ~r/\AALTER TABLE harness_processes ADD COLUMN preparationBootIdentity TEXT\z/,
      ~r/\AALTER TABLE harness_park_fences ADD COLUMN generation TEXT\z/
    ],
    {:stamp, "session-identity-v1-0114"} => [
      ~r/\AUPDATE sqlite_master table (work_items|work_item_bodies|assignments|attests|assignment_reopenings|assignment_revocations|assignment_cannot_proceed|assignment_commit_ref_corrections|memento_history|session_reparent_events|topline\w*)\z/
    ],
    {:stamp, "artifact-process-attribution-v1-015"} => [
      ~r/\ADROP TRIGGER (artifacts_origin_immutable|artifacts_released_requires_content_insert|artifacts_released_requires_content_update)\z/,
      ~r/\AALTER TABLE artifacts RENAME TO artifacts_process_attribution_source_v1\z/,
      ~r/\ADROP TABLE artifacts_process_attribution_source_v1\z/
    ],
    {:stamp, "session-custody-artifact-process-attribution-v1-0117"} => [
      ~r/\ADROP TABLE (session_reparent_events|session_reparent_events_custody)\z/,
      ~r/\AALTER TABLE assignments ADD COLUMN currentOpenerSessionKey TEXT REFERENCES sessions\(sessionKey\)\z/,
      ~r/\AALTER TABLE decision_requests ADD COLUMN current(Raiser|Expecter)SessionKey TEXT REFERENCES sessions\(sessionKey\)\z/,
      ~r/\AALTER TABLE harklight_(wake_deliveries|wake_handles|send_operations) ADD COLUMN current(Recipient|Receiver)SessionKey TEXT REFERENCES sessions\(sessionKey\)\z/
    ],
    {:stamp, "attest-lifecycle-actor-v1-0117"} => [
      ~r/\AUPDATE sqlite_master SET sql=\?1 WHERE type='table' AND name='attests'\z/
    ]
  }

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
    assert Enum.map(planned, &Map.delete(&1, :name)) == actual

    delegated_markers =
      Enum.map(
        ~w(harklight_connection_binding_migration harklight_pending_supersedes_migration
           tool_call_transition_migration
           tool_call_full_output_migration turn_event_migration),
        &{:marker, &1}
      )

    assert Enum.filter(Enum.map(actual, & &1.selected_by), &(&1 in delegated_markers)) ==
             delegated_markers

    after_upgrade = UpgradePlan.snapshot(db)
    assert after_upgrade.stored_shapes.neutral_turn_trigger_source == :neutral_rows
    assert {:ok, []} = UpgradePlan.plan(after_upgrade)
    assert {:ok, []} = observed_upgrade(db)
  end

  test "interrupted O2 boot observes activation and stamp in the same commit" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    fixture = Path.join(__DIR__, "fixtures/o2_admission_v1.sql")
    assert :ok = DB.execute(db, File.read!(fixture))

    :ok = DB.execute(db, "PRAGMA foreign_keys=OFF")

    for name <-
          ~w(supervision_liveness_retirement_immutable_delete
      supervision_liveness_retirement_immutable_update
      supervision_pending_controller_wake_identity_immutable
      supervision_pending_controller_sidecar_delete supervision_pending_controller_sidecar_update
      supervision_liveness_sidecar_insert_coherent supervision_checkpoint_binding_insert_coherent
      supervision_fired_lineage_turn_immutable_delete supervision_fired_lineage_turn_immutable_update
      supervision_fired_lineage_sidecar_identity_immutable supervision_fired_lineage_sidecar_required_delete
      supervision_lineage_fire_requires_sidecar wakes_typed_cancellation_required wake_cancellations_pending_insert) do
      :ok = DB.execute(db, "DROP TRIGGER IF EXISTS #{name}")
    end

    for name <-
          ~w(wake_cancellations supervision_liveness_sidecar supervision_progress_absorptions
      supervision_liveness_receipt_state supervision_liveness_receipts supervision_liveness_checkpoint_bindings
      supervision_entitlements supervision_liveness_epoch supervision_liveness_migrations) do
      :ok = DB.execute(db, "DROP TABLE #{name}")
    end

    :ok = DB.execute(db, "DROP INDEX wakes_cancellation_state")

    :ok =
      DB.execute(db, "UPDATE schema_stamp SET shape='row-driven-admission-pre-liveness-v1-019'")

    :ok = DB.execute(db, "PRAGMA foreign_keys=ON")

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER fixture_refuse_activation BEFORE UPDATE ON schema_stamp
             WHEN NEW.shape='row-driven-o2-v1-019'
             BEGIN SELECT RAISE(ABORT, 'fixture activation failure'); END
             """)

    assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert :ok = DB.execute(db, "DROP TRIGGER fixture_refuse_activation")

    snapshot = UpgradePlan.snapshot(db)
    assert snapshot.stamp == "row-driven-o2-pre-liveness-v1-019"
    assert {:ok, planned} = UpgradePlan.plan(snapshot)
    assert {:ok, actual} = observed_upgrade(db)

    activation? = fn
      %{selected_by: {:stored_shape, :supervision_liveness_activation}} -> true
      %{selected_by: :schema_stamp, predecessor: "row-driven-o2-pre-liveness-v1-019"} -> true
      _ -> false
    end

    activated = Enum.filter(actual, activation?)

    assert [
             %{selected_by: {:stored_shape, :supervision_liveness_activation}},
             %{selected_by: :schema_stamp}
           ] = activated

    assert planned |> Enum.filter(activation?) |> Enum.map(&Map.delete(&1, :name)) == activated
    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
  end

  test "unexpected DDL stays visible beside recognized route changes in one commit" do
    {_, observed, nil} =
      [
        "BEGIN IMMEDIATE",
        "DROP TABLE sessions",
        "ALTER TABLE sessions_route_identifiers_v1 RENAME TO sessions",
        "ALTER TABLE sessions ADD COLUMN unexpected TEXT",
        "COMMIT"
      ]
      |> Enum.reduce({"fixture", [], nil}, &observe_statement(&1, [], &2))

    assert [
             %{selected_by: {:stored_shape, :route_identifiers}},
             {:unrecognized_schema_transition, "ALTER TABLE sessions ADD COLUMN unexpected TEXT"}
           ] = Enum.reverse(observed)
  end

  test "connection binding DDL is recognized only with its committed marker" do
    migration = File.read!(@binding_transition)
    marker = "INSERT INTO harklight_connection_binding_migration VALUES(0,?1)"
    unexpected = "ALTER TABLE harklight_wake_requests ADD COLUMN unexpected TEXT"

    observe = fn statements ->
      {_, steps, nil} =
        Enum.reduce(statements, {"fixture", [], nil}, fn {sql, params}, state ->
          observe_statement(sql, params, state)
        end)

      Enum.reverse(steps)
    end

    assert [
             %{selected_by: {:marker, "harklight_connection_binding_migration"}},
             {:unrecognized_schema_transition, ^unexpected}
           ] =
             observe.([
               {"BEGIN IMMEDIATE", []},
               {migration, []},
               {marker, [1]},
               {unexpected, []},
               {"COMMIT", []}
             ])

    # The marker cannot hide a changed migration batch or DDL in another commit.
    changed = String.trim(migration <> unexpected)

    assert [
             {:unrecognized_schema_transition, ^changed},
             %{selected_by: {:marker, "harklight_connection_binding_migration"}}
           ] =
             observe.([
               {"BEGIN IMMEDIATE", []},
               {changed, []},
               {marker, [1]},
               {"COMMIT", []}
             ])

    assert [
             {:unrecognized_schema_transition, _},
             %{selected_by: {:marker, "harklight_connection_binding_migration"}}
           ] =
             observe.([
               {"BEGIN IMMEDIATE", []},
               {migration, []},
               {"COMMIT", []},
               {"BEGIN IMMEDIATE", []},
               {marker, [1]},
               {"COMMIT", []}
             ])

    assert [] =
             observe.([
               {"BEGIN IMMEDIATE", []},
               {migration, []},
               {marker, [1]},
               {"ROLLBACK", []}
             ])
  end

  @tag :tmp_dir
  test "the snapshot and boot both refuse malformed record-event activation evidence", %{
    tmp_dir: tmp
  } do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)

    assert {:ok, []} =
             DB.query(
               db,
               "UPDATE org_settings SET value=CAST(updatedAt+1 AS TEXT) WHERE key='record-event-feed-activation:work_item.filed'"
             )

    error = ~r/incompatible record-event feed stage-one activation rows/
    assert_raise Tightbeam.RecordEvents.ShapeError, error, fn -> UpgradePlan.snapshot(db) end
    assert_raise Tightbeam.RecordEvents.ShapeError, error, fn -> Schema.ensure_all(db) end
  end

  @tag :tmp_dir
  test "the snapshot and boot both refuse a partial record-event activation", %{tmp_dir: tmp} do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)

    assert {:ok, []} =
             DB.query(
               db,
               "DELETE FROM org_settings WHERE key='record-event-feed-activation:work_item.filed'"
             )

    error = ~r/incompatible record-event feed stage-one shape/
    assert_raise Tightbeam.RecordEvents.ShapeError, error, fn -> UpgradePlan.snapshot(db) end
    assert_raise Tightbeam.RecordEvents.ShapeError, error, fn -> Schema.ensure_all(db) end
  end

  @tag :tmp_dir
  test "the attest-only FYI rebuild is observed and preserves its row", %{tmp_dir: tmp} do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)
    assert :ok = DB.execute(db, "DROP TABLE record_fyis")
    assert :ok = DB.execute(db, Tightbeam.RecordFyis.attest_only_table_sql())

    assert {:ok, []} =
             DB.query(db, """
             INSERT INTO record_fyis (recordKind, recordId, fyi, createdAt)
             VALUES ('attest', 'fixture-attest', '["earlier fact"]', 7)
             """)

    assert {:ok, planned} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert {:ok, actual} = observed_upgrade(db)
    assert Enum.map(planned, &Map.delete(&1, :name)) == actual
    assert Enum.any?(actual, &(&1.selected_by == {:stored_shape, :record_fyis}))

    assert {:ok, [["attest", "fixture-attest", ~s(["earlier fact"]), 7]]} =
             DB.query(db, "SELECT recordKind, recordId, fyi, createdAt FROM record_fyis")

    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert {:ok, []} = observed_upgrade(db)
  end

  for {table, refusal} <- [
        {"tool_call_transition_migration", ~r/incompatible_tool_call_transition_migration_stamp/},
        {"tool_call_full_output_migration", ~r/incompatible_tool_call_full_output_stamp/},
        {"turn_event_migration", ~r/incompatible_turn_event_migration_stamp/}
      ] do
    @tag :tmp_dir
    test "snapshot and boot refuse an empty #{table} marker table", %{tmp_dir: tmp} do
      fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
      db = restore_fixture(tmp, fixture)
      assert :ok = DB.execute(db, "DELETE FROM " <> unquote(table))

      assert_raise Schema.ShapeError, unquote(Macro.escape(refusal)), fn ->
        UpgradePlan.snapshot(db)
      end

      assert_raise Schema.ShapeError, unquote(Macro.escape(refusal)), fn ->
        Schema.ensure_all(db)
      end
    end
  end

  @tag :tmp_dir
  test "the tool-call migration refuses a missing marker after its admitted predecessor", %{
    tmp_dir: tmp
  } do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)
    assert :ok = DB.execute(db, "DROP TABLE tool_call_transition_migration")

    snapshot = UpgradePlan.snapshot(db)
    refute snapshot.markers.tool_call_transition
    refusal = ~r/incompatible_tool_call_transition_predecessor/

    assert_raise Schema.ShapeError, refusal, fn -> UpgradePlan.plan(snapshot) end
    assert_raise Schema.ShapeError, refusal, fn -> Schema.ensure_all(db) end
  end

  @tag :tmp_dir
  test "on-disk recognition requires its exact format-1 definition while unmarked", %{
    tmp_dir: tmp
  } do
    fixture = Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql")
    db = restore_fixture(tmp, fixture)

    assert UpgradePlan.snapshot(db).pending_recognition_data_format == :format_1
    assert :ok = Schema.ensure_all(db)
    assert UpgradePlan.snapshot(db).pending_recognition_data_format == :applied

    assert :ok =
             DB.execute(db, """
             DELETE FROM supervision_liveness_migrations
             WHERE migrationId='pending-recognition-data-format/v1'
             """)

    refusal = ~r/incompatible pending_recognition predecessor/
    assert_raise Schema.ShapeError, refusal, fn -> UpgradePlan.snapshot(db) end
    assert_raise Schema.ShapeError, refusal, fn -> Schema.ensure_all(db) end
  end

  @tag :tmp_dir
  test "the first Toplines activation is observed at bootstrap", %{tmp_dir: tmp} do
    db = restore_fixture(tmp, Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql"))

    assert {:ok, :ok} =
             DB.migration_transaction(
               db,
               :toplines_fixture,
               ["PRAGMA foreign_keys=OFF"],
               ["PRAGMA foreign_keys=ON"],
               &drop_toplines_objects/1
             )

    assert {:ok, planned} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert {:ok, actual} = observed_upgrade(db)
    assert Enum.map(planned, &Map.delete(&1, :name)) == actual

    assert [
             %{
               selected_by: {:stored_shape, :toplines_bootstrap},
               predecessor: :uninstalled,
               target: "standalone-toplines-v6"
             }
             | _
           ] = actual

    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert {:ok, []} = observed_upgrade(db)
  end

  test "cannot-proceed bootstrap installs HarnessHealth before Toplines" do
    db = start_supervised!({DB, path: ":memory:", name: nil})

    Tightbeam.HistoricalSchemaFixture.load!(
      db,
      "cannot_proceed_predecessor_2d70e49b",
      "4fd9dd1992166594cd3da01c56a5cd50587463dce2dcb1b76106b1c2c6c21131"
    )

    assert {:ok, :ok} =
             DB.migration_transaction(
               db,
               :uninstalled_bootstrap_fixture,
               ["PRAGMA foreign_keys=OFF"],
               ["PRAGMA foreign_keys=ON"],
               fn txn ->
                 :ok = drop_toplines_objects(txn)

                 for [name] <-
                       DB.Txn.q(
                         txn,
                         "SELECT name FROM sqlite_schema WHERE type='table' AND name GLOB 'harness_health_*'"
                       ) do
                   :ok = DB.Txn.exec(txn, "DROP TABLE #{name}")
                 end

                 :ok
               end
             )

    snapshot = UpgradePlan.snapshot(db)
    assert snapshot.stamp == "cannot-proceed-v1-019"
    assert snapshot.harness_health == :absent
    assert snapshot.stored_shapes.toplines_titles == :uninstalled
    assert {:ok, planned} = UpgradePlan.plan(snapshot)
    assert {:ok, actual} = observed_upgrade(db)

    bootstrap_stamp? = fn
      %{selected_by: {:marker, "harness_health_schema_stamp"}} -> true
      %{selected_by: {:stored_shape, :toplines_bootstrap}} -> true
      _ -> false
    end

    installs = Enum.filter(actual, bootstrap_stamp?)

    assert [
             %{
               selected_by: {:marker, "harness_health_schema_stamp"},
               target: "harness-health-other-v1-019"
             },
             %{
               selected_by: {:stored_shape, :toplines_bootstrap},
               target: "standalone-toplines-v6"
             }
           ] = installs

    assert planned |> Enum.filter(bootstrap_stamp?) |> Enum.map(&Map.delete(&1, :name)) ==
             installs

    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
  end

  defp drop_toplines_objects(txn) do
    Tightbeam.Toplines.Schema.manifest()
    |> Enum.reverse()
    |> Enum.each(fn %{type: type, name: name} ->
      :ok = DB.Txn.exec(txn, "DROP #{type} IF EXISTS #{name}")
    end)
  end

  for {update, refusal} <- [
        {"UPDATE subscription_schema SET version=2", "unknown subscription schema [[2]]"},
        {"DELETE FROM subscription_schema", "unknown subscription predecessor schema"}
      ] do
    @tag :tmp_dir
    test "subscription snapshot and boot refuse #{refusal}", %{tmp_dir: tmp} do
      db = restore_fixture(tmp, Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql"))
      assert :ok = DB.execute(db, unquote(update))

      assert_raise DB.Error, unquote(refusal), fn -> UpgradePlan.snapshot(db) end
      error = assert_raise MatchError, fn -> Schema.ensure_all(db) end
      assert {:error, %DB.Error{message: unquote(refusal)}} = error.term
    end
  end

  @tag :tmp_dir
  test "snapshot and boot refuse an unknown Toplines stamp", %{tmp_dir: tmp} do
    db = restore_fixture(tmp, Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql"))
    assert :ok = DB.execute(db, "UPDATE topline_schema_stamp SET shape='unrecognized-shape'")

    for run <- [&UpgradePlan.snapshot/1, &Schema.ensure_all/1] do
      error = assert_raise MatchError, fn -> run.(db) end
      assert {:error, %{code: "unknown_toplines_schema_stamp"}} = error.term
    end
  end

  @tag :tmp_dir
  test "snapshot and boot refuse an unknown enabled provider account stamp", %{tmp_dir: tmp} do
    previous = Application.fetch_env(:tightbeam, :provider_accounts_enabled)
    Application.put_env(:tightbeam, :provider_accounts_enabled, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :provider_accounts_enabled, value)
        :error -> Application.delete_env(:tightbeam, :provider_accounts_enabled)
      end
    end)

    db = restore_fixture(tmp, Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql"))

    assert :ok =
             DB.execute(db, """
             CREATE TABLE provider_account_schema_stamp (
               id INTEGER PRIMARY KEY CHECK (id = 0), shape TEXT NOT NULL
             );
             INSERT INTO provider_account_schema_stamp VALUES (0, 'unrecognized-shape');
             """)

    for run <- [&UpgradePlan.snapshot/1, &Schema.ensure_all/1] do
      assert_raise Schema.ShapeError, ~r/incompatible provider account schema stamp/, fn ->
        run.(db)
      end
    end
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

  @tag :tmp_dir
  test "briefing migrations preserve legacy rows and the rollback floor's write contract", %{
    tmp_dir: tmp
  } do
    db = restore_fixture(tmp, Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql"))
    request = "dr_00000000-0000-4000-8000-000000000001"

    assert :ok =
             DB.execute(db, """
             INSERT INTO harklight_decision_briefings
               (requestId,ownerUserId,state,disposition,sessionKey,wakeId,sendOpId,
                handle,senderId,messageId,createdAt,updatedAt)
             VALUES ('#{request}','fixture','bound','original','fixture-compiler','fixture-wake',
                     'fixture-op','fixture-handle','fixture-sender','fixture-item',1,1)
             """)

    assert {:ok, steps} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert Enum.any?(steps, &(&1.name == :harklight_briefing_binding_key))
    assert Enum.any?(steps, &(&1.name == :harklight_briefing_multi_binding))
    assert :ok = Schema.ensure_all(db)

    assert {:ok,
            [
              [
                "legacy",
                "fixture-compiler",
                "fixture-wake",
                "fixture-op",
                "fixture-handle",
                "fixture-sender",
                "fixture-item"
              ]
            ]} =
             DB.query(
               db,
               """
               SELECT bindingKey,sessionKey,wakeId,sendOpId,handle,senderId,messageId
               FROM harklight_decision_briefings WHERE requestId=?1 AND bindingKey='legacy'
               """,
               [request]
             )

    # The rollback floor, v0.1.17+7322, upserts by request and binding.
    assert {:ok, _} =
             DB.query(
               db,
               """
               INSERT INTO harklight_decision_briefings
                 (requestId,bindingKey,ownerUserId,state,disposition,createdAt,updatedAt)
               VALUES (?1,'legacy','fixture','bound','rollback floor writer',2,2)
               ON CONFLICT(requestId,bindingKey) DO UPDATE SET disposition=excluded.disposition
               """,
               [request]
             )

    assert {:ok, [["legacy", "rollback floor writer", "fixture-op"]]} =
             DB.query(
               db,
               """
               SELECT bindingKey,disposition,sendOpId
               FROM harklight_decision_briefings WHERE requestId=?1
               """,
               [request]
             )

    # Releases before the floor upsert by requestId alone, which the rebuilt
    # ledger no longer supports.
    assert {:error, error} =
             DB.query(
               db,
               """
               INSERT INTO harklight_decision_briefings
                 (requestId,ownerUserId,state,disposition,createdAt,updatedAt)
               VALUES (?1,'fixture','bound','previous writer',3,3)
               ON CONFLICT(requestId) DO UPDATE SET disposition=excluded.disposition
               """,
               [request]
             )

    assert Exception.message(error) =~ "ON CONFLICT clause does not match"

    assert :ok = Schema.ensure_all(db)
    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
  end

  @tag :tmp_dir
  test "the multi-binding rebuild keeps every briefing and keys the ledger by binding", %{
    tmp_dir: tmp
  } do
    db = restore_fixture(tmp, Path.join(__DIR__, "fixtures/releases/0.1.17+7322.sql"))

    assert :ok =
             DB.execute(db, """
             INSERT INTO harklight_decision_briefings
               (requestId,bindingKey,ownerUserId,state,disposition,actorSessionKey,sessionKey,
                wakeId,sendOpId,handle,senderId,messageId,createdAt,updatedAt)
             VALUES
               ('dr_00000000-0000-4000-8000-000000000001','legacy','fixture','bound','bound',
                'fixture-actor','fixture-compiler','fixture-wake-1','fixture-op-1',
                'fixture-handle','fixture-sender','fixture-item',1,2),
               ('dr_00000000-0000-4000-8000-000000000002','legacy','fixture','pending','pending',
                NULL,'fixture-compiler','fixture-wake-2','fixture-op-2',NULL,NULL,NULL,3,4),
               ('dr_00000000-0000-4000-8000-000000000003','fixture-action','fixture','reserved',
                'reserved',NULL,'fixture-compiler','fixture-wake-3','fixture-op-3',
                NULL,NULL,NULL,5,6),
               ('dr_00000000-0000-4000-8000-000000000004','legacy','fixture','staged','staged',
                NULL,NULL,NULL,NULL,NULL,NULL,NULL,7,8)
             """)

    before = briefing_rows(db)

    assert {:ok, steps} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()

    assert [:harklight_connection_binding, :harklight_briefing_multi_binding] =
             Enum.map(steps, & &1.name)

    assert :ok = Schema.ensure_all(db)

    assert briefing_rows(db) == before

    assert {:ok, [["requestId", 1], ["bindingKey", 2]]} =
             DB.query(db, """
             SELECT name,pk FROM pragma_table_info('harklight_decision_briefings')
             WHERE pk>0 ORDER BY pk
             """)

    assert {:ok, indexes} =
             DB.query(db, """
             SELECT name,sql FROM sqlite_schema
             WHERE type='index' AND tbl_name='harklight_decision_briefings'
             ORDER BY name
             """)

    assert [
             ["harklight_decision_briefings_operation", operation_sql],
             ["harklight_decision_briefings_thread", thread_sql],
             ["sqlite_autoindex_harklight_decision_briefings_1", nil]
           ] = indexes

    assert operation_sql =~ ~r/\(sendOpId\) WHERE sendOpId IS NOT NULL/
    assert thread_sql =~ ~r/\(handle,senderId,messageId\)/

    assert {:ok, [[4, "release_upgrade"]]} =
             DB.query(db, """
             SELECT affectedRows,cause FROM supervision_liveness_migrations
             WHERE migrationId='harklight-briefing-multi-binding/v1'
             """)

    # Two bindings for one request and a reused operation is refused.
    assert {:ok, []} =
             DB.query(db, """
             INSERT INTO harklight_decision_briefings
               (requestId,bindingKey,ownerUserId,state,disposition,sendOpId,createdAt,updatedAt)
             VALUES ('dr_00000000-0000-4000-8000-000000000001','fixture-action','fixture',
                     'reserved','second binding','fixture-op-5',9,9)
             """)

    assert {:error, error} =
             DB.query(db, """
             INSERT INTO harklight_decision_briefings
               (requestId,bindingKey,ownerUserId,state,disposition,sendOpId,createdAt,updatedAt)
             VALUES ('dr_00000000-0000-4000-8000-000000000001','fixture-other','fixture',
                     'reserved','reused operation','fixture-op-5',9,9)
             """)

    assert Exception.message(error) =~ "UNIQUE constraint failed"

    after_insert = briefing_rows(db)
    assert :ok = Schema.ensure_all(db)
    assert briefing_rows(db) == after_insert
    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
    assert {:ok, [["ok"]]} = DB.query(db, "PRAGMA integrity_check")
  end

  @tag :tmp_dir
  test "an interrupted multi-binding rebuild keeps the request key and resumes on boot", %{
    tmp_dir: tmp
  } do
    db = restore_fixture(tmp, Path.join(__DIR__, "fixtures/releases/0.1.17+7322.sql"))

    assert :ok =
             DB.execute(db, """
             INSERT INTO harklight_decision_briefings
               (requestId,ownerUserId,state,disposition,sendOpId,createdAt,updatedAt)
             VALUES ('dr_00000000-0000-4000-8000-000000000001','fixture','reserved',
                     'reserved','fixture-op',1,1)
             """)

    before = briefing_rows(db)

    assert :ok =
             DB.execute(db, """
             CREATE TEMP TRIGGER interrupt_multi_binding_upgrade
             BEFORE INSERT ON supervision_liveness_migrations
             WHEN NEW.migrationId='harklight-briefing-multi-binding/v1'
             BEGIN SELECT RAISE(ABORT, 'interrupted multi-binding upgrade'); END;
             """)

    assert_raise DB.Error, ~r/interrupted multi-binding upgrade/, fn -> Schema.ensure_all(db) end

    assert {:ok, [["requestId", 1]]} =
             DB.query(db, """
             SELECT name,pk FROM pragma_table_info('harklight_decision_briefings') WHERE pk>0
             """)

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT name FROM sqlite_schema WHERE name='harklight_decision_briefings_multi_binding'"
             )

    assert briefing_rows(db) == before

    assert :ok = DB.execute(db, "DROP TRIGGER interrupt_multi_binding_upgrade")
    assert :ok = Schema.ensure_all(db)
    assert briefing_rows(db) == before

    assert {:ok, [["requestId", 1], ["bindingKey", 2]]} =
             DB.query(db, """
             SELECT name,pk FROM pragma_table_info('harklight_decision_briefings')
             WHERE pk>0 ORDER BY pk
             """)

    assert {:ok, []} = db |> UpgradePlan.snapshot() |> UpgradePlan.plan()
  end

  defp briefing_rows(db) do
    {:ok, rows} =
      DB.query(db, """
      SELECT requestId,bindingKey,ownerUserId,state,disposition,actorSessionKey,sessionKey,
             wakeId,sendOpId,handle,senderId,messageId,createdAt,updatedAt
      FROM harklight_decision_briefings ORDER BY requestId,bindingKey
      """)

    rows
  end

  @tag :tmp_dir
  test "an interrupted briefing upgrade rolls back its column and resumes on boot", %{
    tmp_dir: tmp
  } do
    db = restore_fixture(tmp, Path.join(__DIR__, "fixtures/releases/0.1.17+5741.sql"))

    assert :ok =
             DB.execute(db, """
             CREATE TEMP TRIGGER interrupt_briefing_upgrade
             BEFORE INSERT ON supervision_liveness_migrations
             WHEN NEW.migrationId='harklight-briefing-binding-key/v1'
             BEGIN SELECT RAISE(ABORT, 'interrupted briefing upgrade'); END;
             """)

    assert_raise DB.Error, ~r/interrupted briefing upgrade/, fn -> Schema.ensure_all(db) end

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT name FROM pragma_table_info('harklight_decision_briefings') WHERE name='bindingKey'"
             )

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT name FROM sqlite_schema WHERE name='harklight_decision_briefings_binding'"
             )

    assert :ok = DB.execute(db, "DROP TRIGGER interrupt_briefing_upgrade")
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
      {:ok, collect_steps(db, barrier, {stamp, [], nil})}
    after
      :erlang.trace(db, false, [:call])
      for call <- calls, do: :erlang.trace_pattern(call, false, [:local])
    end
  end

  defp collect_steps(db, barrier, state) do
    receive do
      {:trace, ^db, :call, {Exqlite.Sqlite3, :execute, [_conn, sql]}} ->
        collect_steps(db, barrier, observe_statement(sql, [], state))

      {:trace, ^db, :call, {DB.Txn, :q, [_txn, sql, params]}} ->
        collect_steps(db, barrier, observe_statement(sql, params, state))

      {:trace_delivered, ^db, ^barrier} ->
        {_stamp, reversed, nil} = state
        Enum.reverse(reversed)
    after
      5_000 -> flunk("schema upgrade trace was not delivered")
    end
  end

  defp observe_statement("BEGIN" <> _, [], {stamp, steps, nil}), do: {stamp, steps, []}

  defp observe_statement("ROLLBACK", [], {stamp, steps, pending}) when is_list(pending),
    do: {stamp, steps, nil}

  defp observe_statement("COMMIT", [], {stamp, steps, pending}) when is_list(pending) do
    {new_stamp, observed} =
      pending
      |> Enum.reverse()
      |> Enum.reduce({stamp, []}, fn {sql, params}, {current, observed} ->
        observe_query(sql, params, current, observed)
      end)

    observed = account_for_migration_statements(observed)

    {new_stamp, observed ++ steps, nil}
  end

  defp account_for_migration_statements(observed) do
    scopes =
      for %{selected_by: selected_by, target: target} <- observed do
        if selected_by == :schema_stamp, do: {:stamp, target}, else: selected_by
      end

    Enum.reject(observed, fn
      {:unrecognized_schema_transition, sql} ->
        Enum.any?(scopes, &constituent_statement?(&1, sql))

      %{selected_by: {:stored_shape, :coordinator_operator}} ->
        # Session identity also rewrites this table, using the same SQL.
        {:stamp, "session-identity-v1-0114"} in scopes

      _ ->
        false
    end)
  end

  defp constituent_statement?(scope, sql) do
    normalized = String.trim(sql)
    identifiers = Map.get(@constituent_statements, scope, [])
    Enum.any?(identifiers, &Regex.match?(&1, normalized))
  end

  defp observe_statement(sql, params, {stamp, steps, pending}) when is_list(pending),
    do: {stamp, steps, [{String.trim_leading(sql), params} | pending]}

  defp observe_statement(sql, params, {stamp, steps, nil}) do
    {next_stamp, next_steps} = observe_query(String.trim_leading(sql), params, stamp, steps)
    {next_stamp, next_steps, nil}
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

    if step in steps, do: {stamp, steps}, else: {stamp, [step | steps]}
  end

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

  defp observe_query("INSERT INTO harness_health_schema_stamp" <> sql, [shape | _], stamp, steps) do
    predecessor = if String.contains?(sql, "'fresh'"), do: :absent, else: :unstamped_objects
    {stamp, [observed_step({:marker, "harness_health_schema_stamp"}, predecessor, shape) | steps]}
  end

  defp observe_query("INSERT INTO work_item_body_activation" <> _, _, stamp, steps),
    do: {stamp, [observed_step({:stored_shape, :work_item_body}, :missing, :present) | steps]}

  defp observe_query("INSERT INTO topline_schema_stamp" <> _, [shape | _], stamp, steps),
    do:
      {stamp, [observed_step({:stored_shape, :toplines_bootstrap}, :uninstalled, shape) | steps]}

  defp observe_query("UPDATE topline_schema_stamp SET shape=?1" <> _, [shape | _], stamp, steps),
    do:
      {stamp,
       [observed_step({:stored_shape, :toplines_titles}, "standalone-toplines-v5", shape) | steps]}

  defp observe_query(
         "ALTER TABLE assignments ADD COLUMN parentAssignmentId" <> _,
         [],
         stamp,
         steps
       ),
       do: {stamp, [column_step(:assignment_parent, ["parentAssignmentId"]) | steps]}

  defp observe_query(
         "ALTER TABLE notice_batches ADD COLUMN chatMessageFormat" <> _,
         [],
         stamp,
         steps
       ),
       do:
         {stamp, [column_step(:notice_batch_chat_message_format, ["chatMessageFormat"]) | steps]}

  defp observe_query("ALTER TABLE messages ADD COLUMN submitter TEXT", [], stamp, steps),
    do: {stamp, [column_step(:message_submitter, ["submitter"]) | steps]}

  defp observe_query("ALTER TABLE sessions ADD COLUMN runningModel" <> update, [], stamp, steps) do
    [suffix, "TEXT"] = String.split(update)
    column = "runningModel" <> suffix

    case steps do
      [
        %{selected_by: {:stored_shape, :running_model}, predecessor: {:missing_columns, earlier}}
        | rest
      ] ->
        {stamp, [column_step(:running_model, earlier ++ [column]) | rest]}

      _ ->
        {stamp, [column_step(:running_model, [column]) | steps]}
    end
  end

  defp observe_query(
         "ALTER TABLE harklight_listener_outages ADD COLUMN checkpoint" <> _,
         [],
         stamp,
         steps
       ),
       do: {stamp, [column_step(:harklight_outage_checkpoint, ["checkpoint"]) | steps]}

  defp observe_query("DROP TABLE record_fyis_rebuild", [], stamp, steps),
    do: {stamp, [observed_step({:stored_shape, :record_fyis}, :attest_only, :current) | steps]}

  defp observe_query(
         "ALTER TABLE assignment_commit_ref_corrections_unverified_v1 RENAME TO assignment_commit_ref_corrections",
         [],
         stamp,
         steps
       ) do
    step =
      observed_step(
        {:stored_shape, :assignment_commit_ref_corrections},
        :required_verification,
        :current
      )

    {stamp, [step | steps]}
  end

  defp observe_query("ALTER TABLE messages ADD COLUMN recordEventIds TEXT", [], stamp, steps),
    do: {stamp, [observed_step({:stored_shape, :record_events}, :predecessor, :current) | steps]}

  defp observe_query(
         "ALTER TABLE work_items ADD COLUMN closeReason TEXT CHECK (closeReason IS NULL OR " <>
           "(state = 'closed' AND closeReason IN ('completed', 'canceled', 'superseded')))",
         [],
         stamp,
         steps
       ),
       do: {stamp, [column_step(:work_item_close_reason, ["closeReason"]) | steps]}

  defp observe_query(
         "ALTER TABLE harness_model_rate_limits RENAME TO harness_model_rate_limits_legacy",
         [],
         stamp,
         steps
       ),
       do:
         {stamp,
          [column_step(:compactor_model_rate_limit_source, ["compactionAttemptKey"]) | steps]}

  defp observe_query(
         "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='decision_requests'",
         [_ddl],
         stamp,
         steps
       ),
       do:
         {stamp,
          [observed_step({:stored_shape, :coordinator_operator}, :predecessor, :current) | steps]}

  defp observe_query(
         "DROP TRIGGER supervision_liveness_sidecar_insert_coherent",
         [],
         stamp,
         steps
       ),
       do:
         {stamp,
          [
            observed_step({:stored_shape, :continuation_retry_guard}, :predecessor, :current)
            | steps
          ]}

  defp observe_query("DROP TRIGGER supervision_" <> trigger, [], stamp, steps)
       when trigger in [
              "lineage_fire_requires_sidecar",
              "fired_lineage_sidecar_required_delete",
              "fired_lineage_sidecar_identity_immutable"
            ] do
    name = "supervision_" <> trigger

    case steps do
      [
        %{
          selected_by: {:stored_shape, :supervision_batch_delivery_guards},
          predecessor: {:pending_triggers, earlier}
        }
        | rest
      ] ->
        {stamp,
         [
           observed_step(
             {:stored_shape, :supervision_batch_delivery_guards},
             {:pending_triggers, earlier ++ [name]},
             :current
           )
           | rest
         ]}

      _ ->
        {stamp,
         [
           observed_step(
             {:stored_shape, :supervision_batch_delivery_guards},
             {:pending_triggers, [name]},
             :current
           )
           | steps
         ]}
    end
  end

  defp column_step(name, columns),
    do: observed_step({:stored_shape, name}, {:missing_columns, columns}, :current)

  defp observed_step(discriminator, predecessor, target),
    do: %{selected_by: discriminator, predecessor: predecessor, target: target}

  defp observe_query(
         "UPDATE sqlite_master SET sql=?2 WHERE type='table' AND name=?1",
         [table, _ddl],
         stamp,
         steps
       ),
       do:
         {stamp,
          [{:unrecognized_schema_transition, "UPDATE sqlite_master table " <> table} | steps]}

  defp observe_query(sql, _params, stamp, steps) do
    # Fail the comparison if a new destructive change is introduced without a
    # corresponding observation. Routine IF NOT EXISTS bootstrap is idempotent.
    cond do
      match =
          Regex.run(
            ~r/\bINSERT INTO (decision_request_terminal_epoch|supervision_liveness_epoch|supervision_receipt_cancellation_epoch|effort_holder_activity_cancellation_epoch|wake_delivery_backfill|subscription_schema|harklight_pending_supersedes_migration|harklight_connection_binding_migration|tool_call_transition_migration|tool_call_full_output_migration|turn_event_migration|retired_workspace_cleanup_migration|ephemeral_migration|cron_wake_migration)\b/,
            sql
          ) ->
        [_, marker] = match

        observed =
          if marker == "supervision_liveness_epoch",
            do:
              observed_step(
                {:stored_shape, :supervision_liveness_activation},
                :uninstalled,
                :current
              ),
            else: observed_step({:marker, marker}, :missing, :present)

        {stamp, [observed | steps]}

      String.contains?(
        sql,
        "ALTER TABLE wake_retry_attempts_source_scope RENAME TO wake_retry_attempts"
      ) ->
        {stamp,
         [
           observed_step({:stored_shape, :wake_retry_source_scope}, :predecessor, :source_scoped)
           | steps
         ]}

      match =
          Regex.run(
            ~r/\ACREATE (?:TABLE|INDEX|TRIGGER) (session_retirement_parent_moves\w*)/,
            sql
          ) ->
        [_, name] = match

        case steps do
          [
            %{
              selected_by: {:stored_shape, :retirement_parent_moves},
              predecessor: {:pending_objects, earlier}
            }
            | rest
          ] ->
            {stamp,
             [
               observed_step(
                 {:stored_shape, :retirement_parent_moves},
                 {:pending_objects, earlier ++ [name]},
                 :current
               )
               | rest
             ]}

          _ ->
            {stamp,
             [
               observed_step(
                 {:stored_shape, :retirement_parent_moves},
                 {:pending_objects, [name]},
                 :current
               )
               | steps
             ]}
        end

      Regex.match?(
        ~r/\bINSERT INTO \w+(?:_migration|_schema_stamp)\s*(?:\([^)]*\)\s*)?VALUES\b/is,
        sql
      ) ->
        {stamp, [{:unrecognized_migration_marker, sql} | steps]}

      String.starts_with?(sql, "DROP INDEX messages_session;") ->
        {stamp, [{:unrecognized_schema_transition, sql} | steps]}

      String.starts_with?(sql, [
        "DROP INDEX IF EXISTS harklight_send_bound_request;",
        "ALTER TABLE",
        "DROP TABLE",
        "DROP TRIGGER",
        "UPDATE sqlite_master"
      ]) ->
        {stamp, [{:unrecognized_schema_transition, sql} | steps]}

      true ->
        {stamp, steps}
    end
  end
end
