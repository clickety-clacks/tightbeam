defmodule Tightbeam.Capacity.Discovery do
  @moduledoc false

  # Registers the shared logins that registered harnesses already hold on each
  # host. A harness opts in by implementing `capacity_shared_account/1`; nothing
  # here names a harness. Registration records the account for capacity only:
  # it adds no serving row, so it does not change where turns run. It runs when
  # capacity starts and again on each capacity refresh cycle, so a host
  # registered or provisioned later appears without a restart; a host that
  # already has the shared account is skipped.

  require Logger

  alias Tightbeam.{Harness, Placement, ProviderAccounts}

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
