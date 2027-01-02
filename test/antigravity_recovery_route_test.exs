defmodule Tightbeam.AntigravityRecoveryRouteTest do
  # An account's Antigravity route reaches the harness's own recovery check only
  # while the route still names that account as it is: enabled, signed in, and
  # at the slot and version the route recorded. Antigravity is enabled with
  # absolute CLI and native-home paths, so its adapter and own check are
  # registered, but no CLI exists at that path: the launch's runtime
  # verification refuses it. The check therefore ends in the launch's refusal,
  # which shows the route got through to the adapter without running,
  # provisioning or downloading any CLI or contacting a provider.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Homes, Placement, ProviderAccounts, Schema}
  alias Tightbeam.Harness.RecoveryProbe

  @unresolved {:uncheckable, "the constituent route cannot be resolved"}

  setup do
    db = start_supervised!({DB, path: ":memory:", name: :antigravity_recovery_route_fixture})

    for {key, value} <- [
          provider_accounts_enabled: true,
          antigravity_interactive: true,
          antigravity_cli: "/nonexistent/tightbeam-route-fixture/agy",
          antigravity_native_home: "/nonexistent/tightbeam-route-fixture/home"
        ] do
      previous = Application.fetch_env(:tightbeam, key)
      Application.put_env(:tightbeam, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, key, value)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)
    end

    :ok = Schema.ensure_all(db)
    :ok = ProviderAccounts.ensure_home_schema(db)
    %{db: db}
  end

  @tag :tmp_dir
  test "only the account as the route recorded it is checked", %{db: db, tmp_dir: base} do
    host = Placement.local_host_name()

    {:ok, %{"id" => id, "slot" => slot}} =
      ProviderAccounts.onboarding_target(db, host, "antigravity", "antigravity", "new", "Held")

    home = Homes.login_home(Homes.home_path(base, host, :antigravity, slot), "route-fixture")
    File.mkdir_p!(home)

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(
               db,
               id,
               %{"identityReason" => "not_checked"},
               :subscription,
               %{epoch: "route-fixture", path: home}
             )

    version = ProviderAccounts.get(db, id)["rowVersion"]

    route = %{
      "harness" => "antigravity",
      "host" => host,
      "model" => "gemini-held",
      "sharedAccount" => slot,
      "accountId" => id,
      "accountVersion" => version
    }

    assert RecoveryProbe.supported_route?(route)

    assert {:uncheckable, reached} = RecoveryProbe.run_route(base, db, route, 5_000)
    refute {:uncheckable, reached} == @unresolved
    assert reached == "Antigravity cannot launch on this placement."

    assert RecoveryProbe.run_route(base, db, %{route | "accountVersion" => version + 1}, 5_000) ==
             @unresolved

    assert RecoveryProbe.run_route(base, db, %{route | "sharedAccount" => "shared"}, 5_000) ==
             @unresolved

    assert RecoveryProbe.run_route(base, db, %{route | "host" => "another-host"}, 5_000) ==
             @unresolved

    assert {:ok, :ok} = ProviderAccounts.set_enabled(db, id, false)
    disabled = %{route | "accountVersion" => ProviderAccounts.get(db, id)["rowVersion"]}
    assert RecoveryProbe.run_route(base, db, disabled, 5_000) == @unresolved
  end
end
