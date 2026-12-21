defmodule Tightbeam.Capacity.Discovery do
  @moduledoc false

  # Registers the shared logins that registered harnesses already hold on each
  # host. A harness opts in by implementing `capacity_shared_account/1`.
  # Registration leaves account selection to a successful authenticated read.
  # Discovery runs when capacity starts and again on each capacity refresh cycle, so a host
  # registered or provisioned later appears without a restart; a host that
  # already has the shared account is skipped.

  require Logger

  alias Tightbeam.{AccountServing, DB, Harness, Placement, ProviderAccounts}

  @doc "Register missing shared accounts. Returns how many were added."
  def run(config) do
    db = config.db
    hosts = Placement.hosts(config.base_dir, db)

    for module <- Harness.all(),
        {host, host_config} <- hosts,
        is_nil(ProviderAccounts.shared_id(db, module.id(), host)),
        reduce: 0 do
      added -> added + register(config, module, host, host_config)
    end
  end

  # Recover defaults for formerly discovered logins before serving capacity
  # snapshots. Startup can do this from the stored verification alone.
  def restore_shared_selection(%{provider_accounts_enabled: true} = config) do
    modules = Enum.filter(Harness.all(), &Harness.discovers_capacity_shared_account?/1)
    hosts = Map.keys(Placement.hosts(config.base_dir, config.db))

    if modules != [] do
      DB.transaction(config.db, fn txn ->
        for module <- modules, host <- hosts do
          AccountServing.select_missing_shared_in_txn(txn, module.wire_name(), host)
        end
      end)
    end

    :ok
  end

  def restore_shared_selection(_config), do: :ok

  defp register(config, module, host, host_config) do
    with {:ok, target} <- Placement.account_target(config, host),
         {:ok, found} <- Harness.capacity_shared_account(module, target),
         {:ok, :ok} <-
           ProviderAccounts.record_existing_shared(
             config.db,
             host,
             module.credential_provider(),
             module.id(),
             found.kind,
             found.login_state,
             found.login_reason,
             found.signed_in_at,
             if(host != Placement.local_host_name(),
               do: {host_config.base_dir, host_config.ssh}
             ),
             serving: false
           ),
         false <- is_nil(ProviderAccounts.shared_id(config.db, module.id(), host)) do
      1
    else
      _ -> 0
    end
  catch
    # One host or harness failing, by exit or by raise, must not stop the rest.
    kind, reason ->
      Logger.warning(
        "capacity discovery for #{module.wire_name()}@#{host} failed: " <>
          Exception.format_banner(kind, reason, __STACKTRACE__)
      )

      0
  end
end
