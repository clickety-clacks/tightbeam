defmodule Tightbeam.Capacity.Collector do
  @moduledoc false

  require Logger

  alias Tightbeam.{AccountServing, DB, ErrorDiagnostic, Harness, ProviderAccounts}
  alias Tightbeam.Capacity.{Selection, Store}
  alias Tightbeam.Firehose.Publisher
  alias Tightbeam.RowReactions.CapacityEvents
  alias Tightbeam.HarnessHealth.AccountLogin

  @login_generation ~w(id host provider harness kind slot identityKey signedInAt)

  def firehose_sources, do: [{:record, "capacity.changed"}]

  @doc """
  Commit normalized usage only while it still belongs to the login that was read.

  This runs inside the caller's account lease for a refresh-capable read. The
  selection projection and retained sample commit together. A read-only probe
  can run beside an adapter, but a result from a superseded login is discarded.
  """
  def record(db, account, outcome, attempted_at, received_at, opts \\ []) do
    account_id = Map.fetch!(account, "id")

    case DB.transaction(db, fn txn ->
           current = ProviderAccounts.get(txn, account_id)

           revision = Tightbeam.AllowanceBindings.revision(txn, account_id)

           if same_login?(account, current) and account["allowanceRevision"] == revision do
             outcome =
               case outcome do
                 {:ok, sample} when is_binary(revision) ->
                   {:ok, Map.put(sample, :allowance_revision, revision)}

                 {:ok, sample} ->
                   {:ok, Map.delete(sample, :allowance_revision)}

                 error ->
                   error
               end

             case Store.record_in_txn(txn, account_id, outcome, attempted_at, received_at) do
               {:ok, previous, next} ->
                 :ok = Selection.put_in_txn(txn, account_id, next)
                 :ok = recognize_shared_login(txn, current, outcome, opts)
                 :ok = CapacityEvents.quota_in_txn(txn, current, previous, next)
                 publish_change(txn, opts[:hub], account_id, previous, next)
                 {:ok, previous, next}

               :superseded ->
                 :superseded
             end
           else
             :superseded
           end
         end) do
      {:ok, result} ->
        result

      {:error, reason} ->
        Logger.warning(
          "Capacity history transaction failed (#{ErrorDiagnostic.safe_log_summary(reason)})"
        )

        {:error, %{code: "HISTORY_PERSISTENCE_ERROR"}}
    end
  end

  defp recognize_shared_login(
         txn,
         %{"id" => id, "host" => host, "harness" => harness, "slot" => "shared"},
         {:ok, _sample},
         opts
       ) do
    with true <- opts[:provider_accounts_enabled],
         module when not is_nil(module) <- Harness.enabled_module(harness),
         true <- Harness.discovers_capacity_shared_account?(module) do
      :ok = AccountLogin.mark_found_login_working_in_txn(txn, id)
      AccountServing.select_missing_shared_in_txn(txn, harness, host)
    end

    :ok
  end

  defp recognize_shared_login(_txn, _account, _outcome, _opts), do: :ok

  defp publish_change(txn, hub, id, previous, next) do
    if hub &&
         {previous.sample, previous.error, previous.retry_at} !=
           {next.sample, next.error, next.retry_at} do
      Publisher.source_invalidation_in_txn(
        txn,
        hub,
        "capacity.changed",
        next.completed_at,
        next.completed_at,
        %{"accountId" => id}
      )
    end

    :ok
  end

  defp same_login?(account, %{"loginState" => state} = current) when state != "removed",
    do: Map.take(current, @login_generation) == Map.take(account, @login_generation)

  defp same_login?(_, _), do: false
end
