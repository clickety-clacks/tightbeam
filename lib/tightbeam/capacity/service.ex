defmodule Tightbeam.Capacity.Service do
  @moduledoc false

  alias Tightbeam.{Credentials, Harness, ProviderAccounts}
  alias Tightbeam.Capacity.{Collector, Discovery, ReadPolicy, Refresh, Store, View}
  alias Tightbeam.Harness.{CapacityProbe, SignInRenewal, Support}
  alias Tightbeam.HarnessHealth.AccountLogin

  def start_link(config) do
    db = config.db
    :ok = Discovery.restore_shared_selection(config)

    case Refresh.start_link(
           name: __MODULE__,
           task_supervisor: Tightbeam.TurnTaskSupervisor,
           entry: &Store.entry(db, &1),
           eligible?: &eligible?(ProviderAccounts.get(db, &1)),
           collect: &collect(config, &1, &2),
           on_cycle: fn -> discover(config) end
         ) do
      {:ok, server} ->
        track(db, server)
        discover(config, server)
        {:ok, server}

      error ->
        error
    end
  end

  def child_spec(config) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [config]}}
  end

  def track(db, server \\ __MODULE__) do
    Refresh.track(server, Enum.map(accounts(db), & &1["id"]))
  end

  @doc """
  Register the shared logins registered harnesses already hold on each host,
  then track whatever that added. Runs when capacity starts and on each refresh
  cycle, so a host registered or provisioned later appears without a restart.
  Runs off the caller's process because a harness may reach a remote host to
  find its login.
  """
  def discover(config, server \\ __MODULE__) do
    Task.Supervisor.start_child(Tightbeam.TurnTaskSupervisor, fn ->
      if Discovery.run(config) > 0, do: track(config.db, server)
    end)
  end

  def accounts(db) do
    Enum.filter(ProviderAccounts.list(db), &eligible?/1)
  end

  defp eligible?(%{"kind" => "subscription", "loginState" => state}), do: state != "removed"
  defp eligible?(_), do: false

  def account_changed(account_id, reason),
    do: Refresh.account_changed(__MODULE__, account_id, reason)

  def usage(db, server, :verified_snapshot) do
    {:ok, result} =
      Tightbeam.DB.transaction(db, fn txn ->
        results = Enum.map(accounts(txn), &usage(txn, server, &1, :verified_snapshot_in_txn))
        {:ok, View.aggregate_usage(results, now())}
      end)

    result
  end

  def usage(db, server, mode) do
    case accounts(db) do
      [] when mode != :snapshot ->
        {:error, %{code: "NO_ACCOUNTS_ONBOARDED"}}

      accounts ->
        results =
          if mode in [:snapshot, :verified_snapshot_in_txn] do
            Enum.map(accounts, &usage(db, server, &1, mode))
          else
            accounts
            |> Task.async_stream(&usage(db, server, &1, mode),
              ordered: true,
              timeout: :infinity,
              max_concurrency: max(1, length(accounts))
            )
            |> Enum.map(fn {:ok, result} -> result end)
          end

        {:ok, View.aggregate_usage(results, now())}
    end
  end

  def usage(db, server, account, :verified_snapshot) do
    {:ok, result} =
      Tightbeam.DB.transaction(db, fn txn ->
        usage(txn, server, account, :verified_snapshot_in_txn)
      end)

    result
  end

  def usage(db, server, account, mode) do
    id = account["id"]
    entry = Store.entry(db, id)

    entry =
      if mode == :verified_snapshot_in_txn do
        revision = Tightbeam.AllowanceBindings.revision(db, id)

        if (is_binary(revision) and entry.sample) && entry.sample[:allowance_revision] == revision,
          do: entry,
          else: %{entry | sample: nil, history: []}
      else
        entry
      end

    result =
      if mode in [:snapshot, :verified_snapshot_in_txn] do
        source = if ReadPolicy.cache_fresh?(entry.sample, now()), do: :snapshot, else: :retained
        ReadPolicy.result(id, entry.sample, entry.error, source)
      else
        Refresh.read(server, id, mode)
      end

    result =
      update_in(result.error, fn
        %{code: code} = error -> Map.put(error, :message, error_message(code))
        nil -> nil
      end)

    serving = ProviderAccounts.serving(db, account["harness"], account["host"])

    View.usage(
      account,
      result,
      List.last(entry.history),
      (serving && serving["accountId"] == id) || false,
      now()
    )
  end

  def history(db, account),
    do: View.history(account, Store.entry(db, account["id"]).history, now())

  def forecast(db, account), do: View.forecast(account, Store.entry(db, account["id"]), now())

  def forecast(db) do
    accounts(db)
    |> Enum.map(&{&1, Store.entry(db, &1["id"])})
    |> View.aggregate_forecast(now())
  end

  def health(db) do
    inputs = Enum.map(accounts(db), &{&1, Store.entry(db, &1["id"])})
    View.health(inputs, cli_availability())
  end

  defp cli_availability do
    Map.new(Harness.capacity_modules(), fn module ->
      {to_string(module.credential_provider()), Harness.capacity_cli_available?(module)}
    end)
  end

  def error_message(code) do
    case code do
      "CAPACITY_UNSUPPORTED" -> "This harness does not report quota usage."
      "NO_ACCOUNTS_ONBOARDED" -> "There are no subscription accounts to read."
      "CREDENTIAL_EXPIRED" -> "The credential is expired and could not safely be refreshed."
      "UPSTREAM_TIMEOUT" -> "The capacity request timed out."
      "UPSTREAM_RATE_LIMITED" -> "The provider asked Tightbeam to delay another read."
      "HISTORY_PERSISTENCE_ERROR" -> "Capacity observations could not be saved."
      _ -> "Capacity could not be read. Check the account and try again."
    end
  end

  defp collect(config, id, _requested_at) do
    case ProviderAccounts.get(config.db, id) do
      %{"loginState" => state} = account when state != "removed" ->
        account =
          Map.put(
            account,
            "allowanceRevision",
            Tightbeam.AllowanceBindings.revision(config.db, id)
          )

        attempted_at = now()
        outcome = read_only(config, account)

        case Collector.record(config.db, account, outcome, attempted_at, max(attempted_at, now()),
               hub: Tightbeam.Firehose.Hub,
               provider_accounts_enabled: Map.get(config, :provider_accounts_enabled, false)
             ) do
          {:ok, _, current} ->
            maybe_renew_credential(config, account, outcome)
            maybe_mark_found_login(config, account, outcome)
            maybe_report_working_sign_in(config, account, outcome)
            {:ok, current}

          :superseded ->
            {:error, %{code: "CREDENTIAL_CHANGED"}}

          error ->
            error
        end

      _ ->
        {:error, %{code: "ACCOUNT_NOT_FOUND"}}
    end
  end

  defp maybe_renew_credential(
         %{provider_accounts_enabled: true} = config,
         %{"loginState" => "signed_in"} = account,
         {:error, %{code: "CREDENTIAL_EXPIRED"}}
       ) do
    module = Harness.enabled_module(account["harness"])

    with true <- module != nil and Harness.capacity_credential_renewal?(module),
         {:ok, %{target: target, home: home}} <- Credentials.account_target(config, account) do
      path = Credentials.credential_path(home, module.credential_provider())

      metadata_context = Map.put(target, :options, %{sh: stdout_runner(config)})

      renewal =
        Support.renewal_by_file(metadata_context, path, fn ->
          renew_capacity_login(config, account, module)
        end)

      if renewal == :renewed,
        do: Tightbeam.HarnessHealth.RecoverySchedule.sign_in_renewed(config.db, account)
    end

    :ok
  end

  defp maybe_renew_credential(_, _, _), do: :ok

  defp renew_capacity_login(config, account, module) do
    result =
      Credentials.with_idle_account_writer(config, account, fn %{target: target, home: home} ->
        case ProviderAccounts.get(config.db, account["id"]) do
          %{"loginState" => "signed_in"} ->
            Harness.capacity_credential_renewal(module, CapacityProbe.executable(target), home)

          _ ->
            {:error, :account_writer_target_changed}
        end
      end)

    CapacityProbe.log_renewal_diagnostics(result, Harness.capacity_renewal_diagnostics(module))

    case result do
      {:ok, {_output, 0}} -> :ok
      _ -> {:refused, :capacity_renewal_failed}
    end
  end

  # A shared login discovery found is unverified until its provider answers.
  defp maybe_mark_found_login(config, %{"loginState" => state} = account, {:ok, _sample})
       when state in ["unknown", "needs_sign_in"],
       do: AccountLogin.mark_found_login_working(config.db, account)

  defp maybe_mark_found_login(_config, _account, _outcome), do: :ok

  # A usage read the provider answered means the sign-in works
  # (`TIGHTBEAM_SIGN_IN_RENEWAL`), so marks that recorded it as rejected are
  # cleared.
  defp maybe_report_working_sign_in(config, account, {:ok, _sample}) do
    module = Harness.enabled_module(account["harness"])

    if module && SignInRenewal.enabled?(),
      do: SignInRenewal.sign_in_works(config.db, account, module)

    :ok
  end

  defp maybe_report_working_sign_in(_config, _account, _outcome), do: :ok

  defp read_only(config, %{"harness" => harness} = account) do
    case Harness.enabled_module(harness) do
      nil ->
        {:error, %{code: "CAPACITY_UNSUPPORTED"}}

      module ->
        case Credentials.account_target(config, account) do
          {:ok, %{target: target, home: home}} ->
            target = Map.put(target, :sh, stdout_runner(config))

            request = %{
              account: account,
              home: home,
              probe_executable: CapacityProbe.executable(target)
            }

            case Harness.capacity_usage(module, target, request) do
              {:unsupported, _reason} -> {:error, %{code: "CAPACITY_UNSUPPORTED"}}
              result -> result
            end

          {:error, :unknown_host} ->
            {:error, %{code: "HOST_UNREACHABLE"}}
        end
    end
  end

  defp stdout_runner(config), do: config[:sh_out] || (&Support.system_cmd_out/1)

  defp now, do: System.system_time(:millisecond)
end
