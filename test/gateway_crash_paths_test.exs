defmodule Tightbeam.GatewayCrashPathsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Ledger}

  test "the inventory covers the ordered root children and runtime attachment" do
    inventory = File.read!(Path.expand("../docs/gateway-crash-paths.md", __DIR__))

    documented =
      Regex.scan(~r/^\| `([^`]+)` \|/m, inventory, capture: :all_but_first)
      |> List.flatten()

    children = Tightbeam.Application.children(%{base_dir: "/unused"})

    modules =
      Enum.map(children, fn spec ->
        case Supervisor.child_spec(spec, []) do
          %{id: DB, start: {Tightbeam.Application, :start_database, _}} -> inspect(DB)
          %{start: {module, _, _}} -> inspect(module)
        end
      end)

    known_models = inspect(Tightbeam.KnownModels)
    assert known_models in documented

    documented =
      if Tightbeam.FeatureFlags.known_models?(),
        do: documented,
        else: List.delete(documented, known_models)

    runtime = Tightbeam.Application.runtime_child([])
    assert documented == modules ++ [inspect(runtime.id)]
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "boot and lane repair keep deferred work while a healthy peer completes", %{tmp_dir: tmp} do
    output = runtime_output!(tmp, "record-recovery")
    assert output =~ ~r/recovery unresolved: [^\n]*Tightbeam\.DB\.Error: exception raised/
    refute output =~ "fixture deferred settlement"
    assert output =~ "gateway recovery: guarded boot, peer service and reconciled original turn"
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "a follow-up whose commit signal was lost is replayed once by the restarted database owner",
       %{tmp_dir: tmp} do
    output = runtime_output!(tmp, "recognition-lost-signal")
    assert output =~ "gateway recovery: replacement owner replayed the lost-signal row once"
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "database and lane manager restarts preserve boot scope and complete a filing remedy once",
       %{tmp_dir: tmp} do
    output = runtime_output!(tmp, "database-owner-restart")
    assert output =~ "gateway recovery: replacement database owner completed one filing remedy"

    assert length(Regex.scan(~r/database owner exited \(exit killed: process killed\)/, output)) ==
             1

    assert output =~ "startup recover_prior_run: skipped (root already started)"
    # Preparation runs for the fixture's seed connection, cold boot, and the
    # replacement owner. Restarting only the manager leaves the store prepared.
    assert length(Regex.scan(~r/startup prepare_store_and_law: succeeded/, output)) == 3
    assert length(Regex.scan(~r/startup open_database: succeeded/, output)) == 2
  end

  test "one deferred turn preserves the successful results of the same boot scan" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)
    %{held: held, healthy: healthy} = Tightbeam.GatewayRecoveryFixture.seed!(db)

    assert Ledger.recover_running(db) == [healthy.seq]

    assert {:ok, [["running", "fixture-owner"], ["failed_unknown", "fixture-owner"]]} =
             DB.query(db, "SELECT status,owner FROM turns WHERE seq IN (?1,?2) ORDER BY seq", [
               held.seq,
               healthy.seq
             ])
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "a shared store refusal prevents runtime admission and reaches the startup caller", %{
    tmp_dir: tmp
  } do
    output = runtime_output!(tmp, "shared-store-refusal")

    assert output =~
             "gateway recovery: supervisor reported shared epoch refusal before runtime admission"

    assert output =~
             ~r/startup recover_prior_run: failed \([^\n]*fixture shared epoch write unavailable/
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "database admission reports its cause before boot and retains the child refusal", %{
    tmp_dir: tmp
  } do
    output = runtime_output!(tmp, "database-admission-refusal")
    assert output =~ "gateway recovery: supervisor reported database admission refusal"

    assert output =~
             "startup open_database: failed (ArgumentError: guard inputs accept only an exact transition)"

    refute output =~ "startup prepare_store_and_law: failed"
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "boot recovery retains SQLite's native prepare failure", %{tmp_dir: tmp} do
    output = runtime_output!(tmp, "sqlite-prepare-refusal")

    assert output =~
             "gateway recovery: supervisor reported shared epoch refusal before runtime admission"

    assert output =~
             ~r/startup recover_prior_run: failed \((?:MatchError: )+no such table: (?:main\.)?fixture_missing_epoch_table\)/
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "catalog publication failures keep the operation and path", %{tmp_dir: tmp} do
    output = runtime_output!(tmp, "catalog-publication-refusal")
    assert output =~ "gateway recovery: supervisor reported catalog rename refusal"

    assert output =~
             ~r/startup publish_harness_catalog: failed \(File.Error: could not write[^\n]*\/missing-catalog-directory\/harnesses.json/

    assert output =~
             ~r/startup publish_harness_catalog: failed \(File.RenameError: could not rename[^\n]*\/harnesses.json/
  end

  defp runtime_output!(tmp, mode) do
    fixture = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "full_runtime_overload.exs")

    {output, status} =
      System.cmd(fixture.executable, fixture.args ++ [mode],
        env: [{"MIX_ENV", "test"} | fixture.env],
        stderr_to_stdout: true
      )

    File.write!(Path.join(tmp, "runtime.log"), output)
    assert status == 0, output
    output
  end
end
