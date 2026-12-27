defmodule Tightbeam.TerminalCredentialMigrationTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Schema}

  @predecessor "stale-turn-settlement-v1-019"
  @terminal_shape "terminal-credential-failure-v1-019"
  @artifact_origin_shape "artifact-origin-v1-019"
  @agent_reparent_shape "delivery-owner-reparent-v1-019"
  @successor "decision-request-concise-ask-v1"
  @identity_publication_denial_diagnostic_shape "identity-publication-denial-diagnostic-v1-019"

  @terminal_objects ~w(
    terminal_credential_deliveries
    terminal_credential_delivery_identity_immutable
    terminal_credential_delivery_incident
    terminal_credential_delivery_no_delete
    terminal_credential_incident_identity_immutable
    terminal_credential_incident_no_delete
    terminal_credential_incidents
    terminal_credential_observation_immutable
    terminal_credential_observation_incident
    terminal_credential_observation_no_delete
    terminal_credential_observations
    terminal_credential_one_open_key
    terminal_credential_open_provider
    terminal_credential_redirect_destinations
    terminal_credential_redirect_immutable
    terminal_credential_redirect_no_delete
    terminal_credential_redirects
    terminal_credential_resolution_immutable
  )

  setup do
    db = :"terminal_credential_migration_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    # Captured from 9f47967fb5656a53c33b5d28ee437efb89c0f582 through
    # that revision's unmodified Schema.ensure_all/1 and canonical wrapper.
    Tightbeam.HistoricalSchemaFixture.load!(
      db,
      "settlement_predecessor_9f47967f",
      "6a3bfab2fd5ef2ba8a132a19537f4f124c67d2018c64c0486ae37c1866f7085d"
    )

    assert stamp(db) == @predecessor
    assert terminal_objects(db) == []
    %{db: db}
  end

  test "exact settlement successor is additive, replay-safe, and infers no incident", %{db: db} do
    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO condition_facts(ts,kind,scope,origin) VALUES (1,'credential-present','testhost:openai','process:tightbeam')"
             )

    preserved_sql =
      "SELECT type,name,sql FROM sqlite_master WHERE name IN ('assignment_cannot_proceed','turn_lifecycle_epoch','turn_lifecycle_events','wire_idempotency') ORDER BY type,name"

    assert {:ok, preserved_before} = DB.query(db, preserved_sql)
    assert length(preserved_before) == 4

    # Check the additive credential transition at its own stamp. Later migrations
    # legitimately change process-actor nullability before ensure_all returns.
    assert :ok =
             DB.execute(db, """
             CREATE TABLE credential_schema_checkpoint AS #{preserved_sql} LIMIT 0;
             CREATE TRIGGER capture_credential_schema AFTER UPDATE ON schema_stamp
             WHEN NEW.shape='#{@terminal_shape}'
             BEGIN
               INSERT INTO credential_schema_checkpoint #{preserved_sql};
             END;
             """)

    assert :ok = Schema.ensure_all(db)
    assert stamp(db) == @successor
    assert terminal_objects(db) == @terminal_objects

    assert {:ok, ^preserved_before} =
             DB.query(
               db,
               "SELECT type,name,sql FROM credential_schema_checkpoint ORDER BY type,name"
             )

    expected_current =
      Enum.map(preserved_before, fn
        [type, "assignment_cannot_proceed", sql] ->
          [
            type,
            "assignment_cannot_proceed",
            sql
            |> String.replace("openerRef TEXT NOT NULL", "openerRef TEXT")
            |> String.replace("disposerRef TEXT NOT NULL", "disposerRef TEXT")
          ]

        # PR #737 intentionally rebuilds the idempotency table for custody transfer.
        [type, "wire_idempotency", _sql] ->
          [
            type,
            "wire_idempotency",
            String.trim_trailing("""
            CREATE TABLE "wire_idempotency" (
              ownerUserId TEXT NOT NULL,
              operation TEXT NOT NULL CHECK (operation IN
                ('spawn','retire','wake','assign','condition','work-item-create',
                 'session-reparent','session-po-set','settle-turn','session-custody-transfer')),
              idempotencyKey TEXT NOT NULL,
              sessionKey TEXT NOT NULL,
              requestFingerprint TEXT,
              canonicalResponse TEXT,
              responseJson TEXT,
              PRIMARY KEY(ownerUserId,operation,idempotencyKey),
              CHECK (operation NOT IN ('session-reparent','session-po-set','session-custody-transfer') OR
                (requestFingerprint IS NOT NULL AND canonicalResponse IS NOT NULL)),
              CHECK (operation != 'settle-turn' OR
                (requestFingerprint IS NOT NULL AND responseJson IS NOT NULL))
            )
            """)
          ]

        object ->
          object
      end)

    assert {:ok, ^expected_current} = DB.query(db, preserved_sql)
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM condition_facts")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM terminal_credential_incidents")
    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")

    assert :ok = Schema.ensure_all(db)
    assert stamp(db) == @successor
    assert terminal_objects(db) == @terminal_objects
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM terminal_credential_incidents")

    assert [
             @successor,
             "holder-role-provenance-v1-0118",
             "attest-lifecycle-actor-v1-0117",
             "session-custody-artifact-process-attribution-v1-0117",
             "session-custody-v1-0116",
             "artifact-process-attribution-v1-015",
             "closed-assignment-cannot-proceed-reconciliation-v1-015",
             "session-identity-v1-0114",
             "launch-preparation-evidence-v1-0112",
             "launch-preparation-boot-v1-0110",
             "decision-request-row-schema-v2-019",
             "notice-source-storage-v1-019",
             "assignment-source-replacement-v1-019",
             "work-item-delivery-owner-v1-019",
             @identity_publication_denial_diagnostic_shape,
             @artifact_origin_shape,
             @agent_reparent_shape,
             @terminal_shape,
             @predecessor | _
           ] =
             Schema.guard_compatible_stamps()
  end

  test "stamp refusal rolls back every terminal object and preserves settlement", %{db: db} do
    :ok =
      DB.execute(db, """
      CREATE TRIGGER reject_terminal_credential_stamp BEFORE UPDATE ON schema_stamp
      WHEN NEW.shape='#{@terminal_shape}'
      BEGIN SELECT RAISE(ABORT,'forced terminal credential rollback'); END;
      """)

    assert_raise Tightbeam.DB.Error, fn -> Schema.ensure_all(db) end

    assert stamp(db) == @predecessor
    assert terminal_objects(db) == []

    assert {:ok, [["turn_lifecycle_events"], ["wire_idempotency"]]} =
             DB.query(
               db,
               "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('turn_lifecycle_events','wire_idempotency') ORDER BY name"
             )

    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
  end

  defp stamp(db) do
    assert {:ok, [[shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    shape
  end

  defp terminal_objects(db) do
    assert {:ok, rows} =
             DB.query(
               db,
               "SELECT name FROM sqlite_master WHERE name GLOB 'terminal_credential_*' ORDER BY name"
             )

    List.flatten(rows)
  end
end
