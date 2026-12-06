defmodule Tightbeam.Capacity.Service do
  @moduledoc false

  alias Tightbeam.{Credentials, ProviderAccounts}
  alias Tightbeam.Capacity.{Collector, ReadPolicy, Refresh, Store, View}
  alias Tightbeam.Harness.{CapacityProbe, Support}

  @claude_provider to_string(Tightbeam.Harness.Claude.credential_provider())

  def start_link(config) do
    db = config.db

    case Refresh.start_link(
           name: __MODULE__,
           task_supervisor: Tightbeam.TurnTaskSupervisor,
           entry: &Store.entry(db, &1),
           eligible?: &eligible?(ProviderAccounts.get(db, &1)),
           collect: &collect(config, &1, &2)
         ) do
      {:ok, server} ->
        track(db, server)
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

  def accounts(db) do
    Enum.filter(ProviderAccounts.list(db), &eligible?/1)
  end

  defp eligible?(%{"kind" => "subscription", "loginState" => state}), do: state != "removed"
  defp eligible?(_), do: false

  def account_changed(account_id, reason),
    do: Refresh.account_changed(__MODULE__, account_id, reason)

  def usage(db, server, mode) do
    case accounts(db) do
      [] when mode != :snapshot ->
        {:error, %{code: "NO_ACCOUNTS_ONBOARDED"}}

      accounts ->
        results =
          if mode == :snapshot do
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

  def usage(db, server, account, mode) do
    id = account["id"]
    entry = Store.entry(db, id)

    result =
      if mode == :snapshot do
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
    View.health(inputs, CapacityProbe.local_cli_availability())
  end

  def error_message(code) do
    case code do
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
        attempted_at = now()
        outcome = read_only(config, account)

        case Collector.record(config.db, account, outcome, attempted_at, max(attempted_at, now()),
               hub: Tightbeam.Firehose.Hub
             ) do
          {:ok, _, current} ->
            maybe_renew_claude(config, account, outcome)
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

  defp maybe_renew_claude(
         %{provider_accounts_enabled: true} = config,
         %{"provider" => @claude_provider, "loginState" => "signed_in"} = account,
         {:error, %{code: "CREDENTIAL_EXPIRED"}}
       ) do
    result =
      Credentials.with_idle_account_writer(config, account, fn %{target: target, home: home} ->
        case ProviderAccounts.get(config.db, account["id"]) do
          %{"loginState" => "signed_in"} ->
            executable = Path.join(probe_bin_dir(target), "tightbeam")
            CapacityProbe.claude_renewal_argv(executable, home)

          _ ->
            {:error, :account_writer_target_changed}
        end
      end)

    CapacityProbe.log_claude_renewal_warnings(result)
    result
  end

  defp maybe_renew_claude(_, _, _), do: :ok

  defp read_only(config, %{"provider" => provider} = account) do
    case Credentials.account_target(config, account) do
      {:ok, %{target: target, home: home}} ->
        target = Map.put(target, :sh, config[:sh_out] || (&Support.system_cmd_out/1))
        executable = Path.join(probe_bin_dir(target), "tightbeam")
        path = Credentials.credential_path(home, CapacityProbe.provider_atom(provider))
        CapacityProbe.read(target, executable, provider, path)

      {:error, :unknown_host} ->
        {:error, %{code: "HOST_UNREACHABLE"}}
    end
  end

  defp probe_bin_dir(%{host_config: %{ssh: nil}, cli_bin: cli_bin}), do: cli_bin

  defp probe_bin_dir(%{host_config: host}),
    do: host[:cli_bin] || Path.join(host.base_dir, "bin")

  defp now, do: System.system_time(:millisecond)
end
