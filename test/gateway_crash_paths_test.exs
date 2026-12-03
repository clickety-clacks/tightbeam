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
        %{start: {module, _, _}} = Supervisor.child_spec(spec, [])
        inspect(module)
      end)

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
  test "a replacement database owner completes a filing remedy once", %{tmp_dir: tmp} do
    output = runtime_output!(tmp, "database-owner-restart")
    assert output =~ "gateway recovery: replacement database owner completed one filing remedy"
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
