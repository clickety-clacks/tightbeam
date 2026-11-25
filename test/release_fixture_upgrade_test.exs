defmodule Tightbeam.ReleaseFixtureUpgradeTest do
  use Tightbeam.TestCase, async: false

  @fixtures Path.join(__DIR__, "fixtures/releases")
  @boot "release_upgrade_boot.exs"
  @predecessor "0.1.17+5505.sql"
  # Add a filename here when direct skip-release upgrades are supported.
  @direct_upgrades []
  @preserved_tables ~w(sessions assignments attests artifacts wakes decision_requests work_items)

  @tag timeout: 120_000
  test "default boot preserves the predecessor without creating optional storage" do
    {runtime, db} = restore(@predecessor)
    original = preserved_rows(db)

    {status, ready?, output} = await_exit(boot(runtime, db, false, false))
    assert {status, ready?} == {0, true}, "default boot did not complete:\n#{output}"
    assert intact?(db)
    assert preserved_rows(db) == original
    assert_default_schema(db)
  end

  @tag timeout: 120_000
  test "fresh default boot leaves optional storage absent" do
    runtime = fixture_runtime()
    db = Path.join(runtime.base, "state.db")
    refute File.exists?(db)

    {status, ready?, output} = await_exit(boot(runtime, db, false, false))
    assert {status, ready?} == {0, true}, "fresh boot did not complete:\n#{output}"
    assert intact?(db)
    assert_default_schema(db)
    assert sqlite(db, "SELECT value FROM org_settings WHERE key='first-run-tour'") == "pending\n"
    assert File.regular?(Path.join(runtime.base, "identity/archetypes/tour-guide.toml"))
  end

  @tag timeout: 120_000
  test "boot preserves pending switch context on upgrade without creating a Tour Guide" do
    {runtime, db} = restore("0.1.17+5741.sql")
    sessions = "SELECT rowid,sessionKey,harness,provider,model FROM sessions ORDER BY rowid"
    original_sessions = sqlite(db, sessions)

    assert sqlite(db, """
           INSERT INTO subagent_markers(kind,principal,subagentRef,sourceEventRef,harness,at)
           VALUES ('subagent_start','agent:fixture:holder','fixture-child','fixture-marker','claude',1);
           UPDATE sqlite_sequence SET seq=900 WHERE name='subagent_markers';
           """) == ""

    markers = "SELECT rowid,* FROM subagent_markers ORDER BY id"
    original_markers = sqlite(db, markers)

    objects = """
    SELECT type,name,sql FROM sqlite_schema
    WHERE tbl_name IN ('sessions','subagent_markers') AND type IN ('index','trigger')
      AND sql IS NOT NULL ORDER BY name
    """

    assert sqlite(db, """
           CREATE INDEX fixture_sessions_model ON sessions(model);
           CREATE TRIGGER fixture_sessions_display_name
             BEFORE UPDATE OF displayName ON sessions
             WHEN NEW.displayName = 'Blocked fixture name'
             BEGIN SELECT RAISE(ABORT, 'fixture display name blocked'); END;
           """) == ""

    original_objects = sqlite(db, objects) |> String.split("\n", trim: true)

    assert sqlite(db, """
           INSERT INTO harness_switch_contexts
             (contextId,sessionKey,sourceHarness,sourceModel,sourceClearedThroughSeq,
              processedMessageIds,processedWindowCount,processedWindowTruncated,
              pendingMessageIds,excludedMessageIds,excludedWindowCount,excludedWindowTruncated,
              summaryStatus,summaryReason,destinationHarness,destinationModel,
              destinationPayloadEvidence,state,createdAt)
           VALUES ('fixture-switch','agent:fixture:holder','claude','source-model',0,
                   '["fixture-processed"]',1,0,'["fixture-pending"]','[]',0,0,
                   'unavailable','fixture','codex','destination-model','{}','pending',1);
           """) == ""

    before = sqlite(db, "SELECT * FROM harness_switch_contexts ORDER BY contextId")

    tables =
      "SELECT name,sql FROM sqlite_schema WHERE name IN ('sessions','subagent_markers') ORDER BY name"

    original_tables = sqlite(db, tables)
    sequence = "SELECT seq FROM sqlite_sequence WHERE name='subagent_markers'"

    # The sessions swap has already run when the marker replacement hits this name collision.
    assert sqlite(db, "CREATE TABLE subagent_markers_route_identifiers_v1 (sentinel TEXT)") == ""

    {failed_status, ready?, output} = await_exit(boot(runtime, db, false, false))
    assert failed_status != 0
    refute ready?
    assert output =~ "could not create the subagent_markers replacement"
    assert sqlite(db, tables) == original_tables
    assert sqlite(db, sessions) == original_sessions
    assert sqlite(db, markers) == original_markers
    assert sqlite(db, sequence) == "900\n"
    assert (original_objects -- String.split(sqlite(db, objects), "\n", trim: true)) == []
    assert intact?(db)

    assert sqlite(db, "DROP TABLE subagent_markers_route_identifiers_v1") == ""

    {status, ready?, output} = await_exit(boot(runtime, db, false, false))
    assert {status, ready?} == {0, true}, "upgrade boot did not complete:\n#{output}"
    assert intact?(db)
    assert sqlite(db, sessions) == original_sessions
    assert sqlite(db, markers) == original_markers
    assert sqlite(db, sequence) == "900\n"
    assert (original_objects -- String.split(sqlite(db, objects), "\n", trim: true)) == []
    assert_open_route_storage(db)
    assert sqlite(db, "SELECT * FROM harness_switch_contexts ORDER BY contextId") == before

    {status, ready?, output} = await_exit(boot(runtime, db, false, false))
    assert {status, ready?} == {0, true}, "reopening opaque routes failed:\n#{output}"
    assert intact?(db)

    assert sqlite(db, """
           SELECT hex(sessions.harness),hex(sessions.provider),hex(subagent_markers.harness),
                  subagent_markers.id
           FROM sessions JOIN subagent_markers ON subagent_markers.principal=sessions.sessionKey
           WHERE sessions.sessionKey='agent:fixture:opaque';
           """) ==
             Enum.join(
               Enum.map([" opaque-harness", "opaque-provider ", " opaque-harness "], &Base.encode16/1) ++
                 ["901"],
               "|"
             ) <> "\n"

    assert (original_objects -- String.split(sqlite(db, objects), "\n", trim: true)) == []
    assert sqlite(db, "SELECT value FROM org_settings WHERE key='first-run-tour'") == ""
    refute File.exists?(Path.join(runtime.base, "identity/archetypes/tour-guide.toml"))
  end

  defp assert_open_route_storage(db) do
    assert sqlite(db, """
           BEGIN;
           INSERT INTO sessions
             (sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,createdAt,updatedAt)
           SELECT 'agent:fixture:opaque','Opaque fixture',ownerUserId,origin,archetype,
                  ' opaque-harness','opaque-provider ','opaque-model',createdAt,updatedAt
           FROM sessions WHERE sessionKey='agent:fixture:holder';
           INSERT INTO subagent_markers(kind,principal,subagentRef,sourceEventRef,harness,at)
           VALUES ('subagent_start','agent:fixture:opaque','opaque-child','opaque-marker',' opaque-harness ',1);
           SELECT sessions.harness, sessions.provider, subagent_markers.id
           FROM sessions JOIN subagent_markers ON subagent_markers.principal=sessions.sessionKey
           WHERE sessions.sessionKey='agent:fixture:opaque';
           COMMIT;
           """) == " opaque-harness|opaque-provider |901\n"

    assert_route_storage_types(db)

    assert_sql_check_refused(
      db,
      "UPDATE subagent_markers SET kind='unrelated-invalid' WHERE sourceEventRef='fixture-marker'"
    )
  end

  defp assert_route_storage_types(db) do
    columns = [{"sessions", "harness"}, {"sessions", "provider"}, {"subagent_markers", "harness"}]

    for {table, column} <- columns, value <- ["''", "char(9)", "char(10)", "X'616263'"] do
      assert_sql_check_refused(db, "UPDATE #{table} SET #{column}=#{value}")
    end
  end

  defp assert_sql_check_refused(db, sql) do
    {output, code} =
      System.cmd("sqlite3", ["-batch", "-bail", db, sql], stderr_to_stdout: true)

    assert code != 0
    assert output =~ "CHECK constraint failed"
  end

  @tag timeout: 120_000
  test "disabling provider accounts requires settled writers and preserves account data" do
    runtime = fixture_runtime()
    db = Path.join(runtime.base, "state.db")

    {status, ready?, output} = await_exit(boot(runtime, db, false))
    assert {status, ready?} == {0, true}, "opt-in boot did not complete:\n#{output}"

    sqlite(db, """
    INSERT INTO provider_accounts
      (id, host, provider, harness, label, kind, slot, loginState, loginReason,
       identityReason, enabled, updatedAt, rowVersion)
    VALUES ('acct_fixture', 'fixture', 'anthropic', 'claude', 'default',
            'subscription', 'shared', 'signed_in', 'ok', 'not_checked', 1, 1, 1);
    INSERT INTO account_writer_leases VALUES ('claude:shared@fixture', 'fixture-writer', 1);
    """)

    account = sqlite(db, "SELECT * FROM provider_accounts")
    writer = sqlite(db, "SELECT * FROM account_writer_leases")
    credential = Path.join([runtime.base, "homes", "fixture", "claude", ".credentials.json"])
    File.mkdir_p!(Path.dirname(credential))
    File.write!(credential, "synthetic credential")

    {status, ready?, output} = await_exit(boot(runtime, db, false, false))
    refute status == 0
    refute ready?
    assert output =~ "cannot disable provider accounts while a credential writer lease remains unsettled"
    assert sqlite(db, "SELECT * FROM account_writer_leases") == writer
    assert sqlite(db, "SELECT * FROM provider_accounts") == account
    assert File.read!(credential) == "synthetic credential"

    # This fixture has no real writer. Model confirmed settlement before opting out.
    sqlite(db, "DELETE FROM account_writer_leases WHERE leaseId='fixture-writer'")

    {status, ready?, output} = await_exit(boot(runtime, db, false, false))
    assert {status, ready?} == {0, true}, "quiescent opt-out did not complete:\n#{output}"
    assert sqlite(db, "SELECT * FROM account_writer_leases") == ""
    assert sqlite(db, "SELECT * FROM provider_accounts") == account
    assert File.read!(credential) == "synthetic credential"
    assert intact?(db)
  end

  @tag timeout: 120_000
  test "opt-out refuses a managed native home even when legacy metadata remains" do
    runtime = fixture_runtime()
    db = Path.join(runtime.base, "state.db")
    {status, ready?, output} = await_exit(boot(runtime, db, false))
    assert {status, ready?} == {0, true}, "opt-in boot did not complete:\n#{output}"

    sqlite(db, """
    INSERT INTO provider_accounts
      (id, host, provider, harness, label, kind, slot, loginState, loginReason,
       identityReason, enabled, updatedAt, rowVersion)
    VALUES ('acct_fixture', 'fixture', 'anthropic', 'claude', 'default',
            'subscription', 'shared', 'signed_in', 'ok', 'not_exposed_by_provider', 1, 1, 1);
    INSERT INTO account_home_epochs VALUES ('acct_fixture', 'committed', '/fixture/claude/committed');
    """)

    canonical = Path.join([runtime.base, "homes", "fixture", "claude"])
    metadata = Path.join([canonical, ".tightbeam", "credential.json"])
    File.mkdir_p!(Path.dirname(metadata))
    legacy = JSON.encode!(%{"kind" => "api_key", "onboarded" => true})
    File.write!(metadata, legacy)

    {status, ready?, output} = await_exit(boot(runtime, db, false, false))
    refute status == 0
    refute ready?
    assert output =~ "cannot disable provider accounts while a managed Claude home is committed"
    assert sqlite(db, "SELECT epoch FROM account_home_epochs") == "committed\n"
    assert File.read!(metadata) == legacy
    assert intact?(db)
  end

  defp assert_default_schema(db) do
    assert sqlite(db, """
           SELECT name FROM sqlite_schema
           WHERE name IN (
             'account_writer_leases', 'account_writer_launches',
             'provider_accounts', 'provider_account_schema_stamp',
             'account_serving', 'account_limits', 'capacity_windows', 'account_home_epochs',
             'execution_map_turn_versions', 'execution_map_turn_version_activation',
             'execution_map_revisions', 'harklight_pending_opens', 'harklight_item_ids',
             'harklight_outage_recoveries', 'people_conversations'
           )
              OR name GLOB 'execution_map_revision_*'
              OR name GLOB 'execution_map_turn_versions_*';
           SELECT name FROM pragma_table_info('turns') WHERE name = 'accountId';
           """) == ""
  end

  @tag timeout: 120_000
  test "killing first startup during the provider-account migration rolls back and can restart" do
    filename =
      if File.exists?(Path.join(@fixtures, @predecessor)) do
        @predecessor
      else
        # Continue exercising startup interruption when the initial fixture ages out.
        @fixtures |> Path.join("*.sql") |> Path.wildcard() |> Enum.min() |> Path.basename()
      end

    {runtime, db} = restore(filename)
    original = preserved_rows(db)
    schema_existed? = provider_schema?(db)
    if filename == @predecessor, do: refute(schema_existed?)

    port = boot(runtime, db, true)
    pid = await_checkpoint(port)
    assert {_, 0} = System.cmd("kill", ["-KILL", pid])
    assert {137, false, _output} = await_exit(port)

    assert provider_schema?(db) == schema_existed?
    assert intact?(db)
    assert preserved_rows(db) == original

    assert_upgrade(runtime, db, original)
  end

  for filename <- @direct_upgrades do
    @tag timeout: 120_000
    test "can upgrade #{filename} directly" do
      {runtime, db} = restore(unquote(filename))
      assert_upgrade(runtime, db, preserved_rows(db))
    end
  end

  @tag timeout: 120_000
  test "upgrade creates saved-rule storage with the default off and honors explicit options" do
    for {override, enabled?} <- [{nil, false}, {"false", false}, {"true", true}] do
      {runtime, db} = restore("0.1.17+5741.sql")
      original = preserved_rows(db)
      assert sqlite(db, "SELECT name FROM sqlite_schema WHERE name='saved_rules'") == ""

      runtime = %{runtime | env: runtime.env ++ [{"TIGHTBEAM_SUBTREE_RULES", override}]}
      {status, ready?, output} = await_exit(boot(runtime, db, false, false))
      assert {status, ready?} == {0, true}, "upgrade did not complete:\n#{output}"
      assert output =~ "UPGRADE_SUBTREE_RULES #{enabled?}"
      assert sqlite(db, "SELECT count(*) FROM saved_rules") == "0\n"
      assert intact?(db)
      assert preserved_rows(db) == original
    end
  end

  @tag timeout: 120_000
  test "fresh boot defaults off and opted-in saved rules survive restart" do
    runtime = fixture_runtime()
    db = Path.join(runtime.base, "state.db")
    default = %{runtime | env: runtime.env ++ [{"TIGHTBEAM_SUBTREE_RULES", nil}]}
    {status, ready?, output} = await_exit(boot(default, db, false, false))
    assert {status, ready?} == {0, true}, "fresh default boot did not complete:\n#{output}"
    assert output =~ "UPGRADE_SUBTREE_RULES false"
    assert sqlite(db, "SELECT count(*) FROM saved_rules") == "0\n"

    runtime = %{runtime | env: runtime.env ++ [{"TIGHTBEAM_SUBTREE_RULES", "true"}]}
    writer = with_subtree_probe(runtime, "set")

    {status, ready?, output} = await_exit(boot(writer, db, false, false))
    assert {status, ready?} == {0, true}, "fresh boot did not complete:\n#{output}"
    assert output =~ "UPGRADE_SUBTREE_RULES true"
    assert output =~ "UPGRADE_SUBTREE_SAVED on-start"
    assert sqlite(db, "SELECT count(*) FROM saved_rules") == "1\n"

    reader = with_subtree_probe(runtime, "show")
    {status, ready?, output} = await_exit(boot(reader, db, false, false))
    assert {status, ready?} == {0, true}, "restart did not complete:\n#{output}"
    assert output =~ "UPGRADE_SUBTREE_SAVED on-start"
    assert sqlite(db, "SELECT count(*) FROM saved_rules") == "1\n"
    assert intact?(db)
  end

  defp with_subtree_probe(runtime, operation) do
    %{runtime | env: runtime.env ++ [{"TB_UPGRADE_SUBTREE_PROBE", operation}]}
  end

  defp fixture_runtime do
    tmp = Path.join(System.tmp_dir!(), "release-upgrade-#{Tightbeam.Id.uuid4()}")
    on_exit(fn -> File.rm_rf!(tmp) end)
    runtime = Tightbeam.GuardRuntimeFixture.prepare!(tmp, @boot)
    File.mkdir_p!(runtime.base)

    File.write!(
      Path.join(runtime.base, ".soak-arena"),
      "tightbeam recovery acceptance arena v1\n"
    )

    Tightbeam.RecoveryFixture.place_adapter!(runtime.base, seed_credential: false)
    runtime
  end

  defp restore(filename) do
    runtime = fixture_runtime()
    db = Path.join(runtime.base, "state.db")
    dump = Path.join(@fixtures, filename)
    assert {"", 0} = System.cmd("sqlite3", ["-batch", "-bail", db, ".read \"#{dump}\""])
    assert intact?(db)
    {runtime, db}
  end

  defp boot(runtime, db, interrupt?, accounts? \\ true) do
    stamp =
      if File.exists?(db),
        do: db |> sqlite("SELECT shape FROM schema_stamp") |> String.trim(),
        else: ""

    env =
      runtime.env ++
        [
          {"npm_config_offline", "true"},
          {"TB_UPGRADE_INTERRUPT", if(interrupt?, do: "1", else: "0")},
          {"TB_UPGRADE_ACCOUNTS", if(accounts?, do: "1", else: "0")}
        ]

    Port.open({:spawn_executable, runtime.executable}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:line, 8192},
      {:args, runtime.args ++ [stamp]},
      {:env,
       Enum.map(env, fn
         {key, nil} -> {String.to_charlist(key), false}
         {key, value} -> {String.to_charlist(key), String.to_charlist(value)}
       end)}
    ])
  end

  defp await_checkpoint(port, output \\ []) do
    receive do
      {^port, {:data, {:eol, "UPGRADE_TRANSACTION_OPEN " <> pid}}} ->
        pid

      {^port, {:data, {_, line}}} ->
        await_checkpoint(port, [line | output])

      {^port, {:exit_status, status}} ->
        flunk(
          "first boot exited with #{status} before migration checkpoint:\n#{boot_log(output)}"
        )
    after
      30_000 -> flunk("first boot did not enter the migration transaction:\n#{boot_log(output)}")
    end
  end

  defp await_exit(port, ready? \\ false, output \\ []) do
    receive do
      {^port, {:data, {:eol, "UPGRADE_READY"}}} -> await_exit(port, true, output)
      {^port, {:data, {_, line}}} -> await_exit(port, ready?, [line | output])
      {^port, {:exit_status, status}} -> {status, ready?, boot_log(output)}
    after
      30_000 -> flunk("upgrade subprocess did not exit:\n#{boot_log(output)}")
    end
  end

  defp boot_log(output), do: output |> Enum.reverse() |> Enum.join("\n")

  defp assert_upgrade(runtime, db, original) do
    {status, ready?, output} = await_exit(boot(runtime, db, false))
    assert {status, ready?} == {0, true}, "restart did not complete:\n#{output}"
    assert provider_schema?(db)

    assert sqlite(db, "SELECT name FROM sqlite_schema WHERE name = 'account_home_epochs'") ==
             "account_home_epochs\n"

    assert sqlite(db, "SELECT name FROM sqlite_schema WHERE name = 'account_writer_leases'") ==
             "account_writer_leases\n"

    assert sqlite(db, "SELECT name FROM sqlite_schema WHERE name = 'account_writer_launches'") ==
             "account_writer_launches\n"

    assert intact?(db)
    assert preserved_rows(db) == original
  end

  defp intact?(db), do: sqlite(db, "PRAGMA integrity_check; PRAGMA foreign_key_check;") == "ok\n"

  defp provider_schema?(db) do
    sqlite(db, "SELECT name FROM sqlite_schema WHERE name = 'provider_account_schema_stamp'") !=
      ""
  end

  defp preserved_rows(db) do
    # The provider migration adds schema without rewriting these seeded tables.
    Map.new(@preserved_tables, fn table -> {table, sqlite(db, "SELECT * FROM #{table}")} end)
  end

  defp sqlite(db, statement) do
    assert {result, 0} = System.cmd("sqlite3", ["-batch", "-bail", db, statement])
    result
  end
end
