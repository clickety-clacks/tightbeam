defmodule Tightbeam.HarnessHealth.AccountLogin do
  @moduledoc false

  alias Tightbeam.DB.Txn

  @doc false
  def mark_login_unusable_in_txn(txn, id, signed_in_at, now) do
    Txn.q(
      txn,
      """
      UPDATE provider_accounts SET loginState = 'needs_sign_in', loginReason = 'rejected_by_provider',
        updatedAt = ?2, rowVersion = MAX(rowVersion + 1, ?2)
      WHERE id = ?1 AND loginState = 'signed_in' AND kind='subscription' AND signedInAt IS ?3
      RETURNING harness,host,slot
      """,
      [id, now, signed_in_at]
    )
    |> case do
      [[harness, host, slot]] ->
        fact = "account-login:#{id}:#{signed_in_at || "initial"}"

        Txn.q(
          txn,
          "INSERT INTO account_login_failures (failureId,accountId,signedInAt,observedAt) VALUES (?1,?2,?3,?4)",
          [fact, id, signed_in_at, now]
        )

        Tightbeam.EventLog.lifecycle_in_txn(
          txn,
          "account_login_unusable",
          id,
          JSON.encode!(%{signedInAt: signed_in_at, reason: "rejected_by_provider"})
        )

        Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        {:confirmed, %{id: id, harness: harness, host: host, slot: slot, evidence: fact}}

      [] ->
        :unchanged
    end
  end

  def confirmed_login_failure_in_txn(txn, id, signed_in_at) do
    case Txn.q(
           txn,
           """
           SELECT failure.failureId FROM account_login_failures failure
           JOIN provider_accounts account ON account.id=failure.accountId
           WHERE account.id=?1 AND account.signedInAt IS ?2 AND failure.signedInAt IS ?2
             AND account.loginState='needs_sign_in' AND account.loginReason='rejected_by_provider'
           """,
           [id, signed_in_at]
         ) do
      [[failure_id]] -> failure_id
      [] -> nil
    end
  end
end
