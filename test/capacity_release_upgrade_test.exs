defmodule Tightbeam.CapacityReleaseUpgradeTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.ReleaseUpgradeFixture, as: Fixture

  @check Path.expand("support/upgrade_checks/capacity.exs", __DIR__)
  @predecessor "0.1.17+5741.sql"

  for {label, setting, enabled?} <- [
        {"unset", nil, false},
        {"explicit off", "0", false},
        {"opt-in", "1", true}
      ] do
    @tag timeout: 120_000
    test "fresh capacity boot with #{label}" do
      runtime = Fixture.fixture_runtime()
      db = Path.join(runtime.base, "state.db")
      refute File.exists?(db)
      assert_boot(runtime, db, unquote(setting), unquote(enabled?))
    end
  end

  for {label, setting} <- [{"unset", nil}, {"explicit off", "false"}] do
    @tag timeout: 120_000
    test "0.1.17 capacity upgrade with #{label}" do
      {runtime, db} = Fixture.restore(@predecessor)
      assert_boot(runtime, db, unquote(setting), false)
    end
  end

  defp assert_boot(runtime, db, setting, enabled?) do
    env = [
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", setting},
      {"TB_UPGRADE_CHECK", @check},
      {"TB_UPGRADE_EXPECT_CAPACITY", to_string(enabled?)}
    ]

    {status, ready?, output} = runtime |> Fixture.boot(db, env) |> Fixture.await_exit()
    assert {status, ready?} == {0, true}, output
    assert Fixture.intact?(db)
  end
end
