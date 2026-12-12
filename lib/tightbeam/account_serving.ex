defmodule Tightbeam.AccountServing do
  @moduledoc false

  alias Tightbeam.DB.Txn

  def choose_serving_in_txn(txn, harness, host, account_id, revision, reason) do
    now = System.system_time(:millisecond)

    case Txn.q(
           txn,
           "SELECT accountId, revision FROM account_serving WHERE harness = ?1 AND host = ?2",
           [harness, host]
         ) do
      [[^account_id, ^revision]] ->
        {:ok, revision}

      [[_previous, ^revision]] ->
        Txn.q(
          txn,
          """
          UPDATE account_serving
          SET previousAccountId = accountId, accountId = ?3, revision = revision + 1,
              reason = ?4, sinceAt = ?5
          WHERE harness = ?1 AND host = ?2 AND revision = ?6
          """,
          [harness, host, account_id, reason, now, revision]
        )

        Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        _ = Tightbeam.Wakes.redeliver_account_model_holds_in_txn(txn, harness, host)
        {:ok, revision + 1}

      [] when revision == 0 ->
        Txn.q(
          txn,
          """
          INSERT INTO account_serving (harness, host, accountId, revision, reason, sinceAt)
          VALUES (?1, ?2, ?3, 1, ?4, ?5)
          """,
          [harness, host, account_id, reason, now]
        )

        Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        {:ok, 1}

      _ ->
        {:error, :serving_revision_changed}
    end
  end
end
