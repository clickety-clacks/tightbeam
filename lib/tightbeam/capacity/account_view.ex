defmodule Tightbeam.Capacity.AccountView do
  @moduledoc false

  alias Tightbeam.{AccountWriter, Org, ProviderAccounts, StateResources}
  alias Tightbeam.Capacity.{Service, Store}

  def list(db) do
    db
    |> ProviderAccounts.list()
    |> Enum.reject(&(&1["loginState"] == "removed"))
    |> Enum.map(&project(db, &1))
  end

  def get(db, id) do
    case ProviderAccounts.get(db, id) do
      %{"loginState" => state} = account when state != "removed" -> project(db, account)
      _ -> nil
    end
  end

  defp project(db, account) do
    id = account["id"]
    entry = Store.entry(db, id)
    serving = ProviderAccounts.serving(db, account["harness"], account["host"])

    limits =
      db
      |> ProviderAccounts.limits(id)
      |> Enum.reject(& &1["clearedAt"])
      |> Enum.map(fn row ->
        row |> StateResources.account_limit() |> Map.delete("identityKey")
      end)

    StateResources.provider_account(account)
    |> Map.delete("identityKey")
    |> Map.merge(%{
      "serving" => match?(%{"accountId" => ^id}, serving),
      "limits" => limits,
      "switchingEnabled" => switching_enabled?(db, account["harness"]),
      "lastCheckedAt" => entry.completed_at,
      "lastError" => error(entry.error),
      "working" => working?(account, entry),
      "activity" => activity(db, account)
    })
  end

  defp switching_enabled?(db, harness),
    do: Org.get_setting(db, ProviderAccounts.switching_setting_key(harness)) == "on"

  defp working?(%{"loginState" => "signed_in"}, %{error: nil}), do: true
  defp working?(_, _), do: false

  defp error(nil), do: nil

  defp error(%{code: code} = error) do
    error |> Map.put(:message, Service.error_message(code)) |> StateResources.observation()
  end

  defp activity(db, account) do
    key = "#{account["harness"]}:#{account["slot"]}@#{account["host"]}"
    # The typed reader arrives with the replacement lifecycle. A missing
    # reservation alone says nothing about a staged sign-in.
    if Code.ensure_loaded?(AccountWriter) and function_exported?(AccountWriter, :replacing?, 2) and
         apply(AccountWriter, :replacing?, [db, key]) do
      "signing_in"
    end
  end
end
