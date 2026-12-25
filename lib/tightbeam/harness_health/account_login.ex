defmodule Tightbeam.HarnessHealth.AccountLogin do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.RowReactions.CapacityEvents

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
        # One sign-in can be rejected again after its mark was cleared, and each
        # rejection is its own evidence.
        fact = "account-login:#{id}:#{signed_in_at || "initial"}:#{Tightbeam.Id.uuid4()}"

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

  @doc """
  Clear the rejected mark on `account` once its sign-in is seen working again
  without a new sign-in: the harness renewed it or the provider answered a read
  with it. `account` is the row read before that renewal or read started; the
  mark is cleared only while the row still holds the same sign-in
  (`signedInAt`), so a later sign-in's state is never touched. A parked route
  is then probed with it, as after a sign-in.
  """
  def clear_rejected_login(db, %{"id" => id, "signedInAt" => signed_in_at}) do
    DB.transaction(db, fn txn ->
      now = System.system_time(:millisecond)
      episode = CapacityEvents.login_recovery_episode_in_txn(txn, id)

      Txn.q(
        txn,
        """
        UPDATE provider_accounts SET loginState = 'signed_in', loginReason = 'ok',
          updatedAt = ?3, rowVersion = MAX(rowVersion + 1, ?3)
        WHERE id = ?1 AND signedInAt IS ?2 AND kind = 'subscription'
          AND loginState = 'needs_sign_in' AND loginReason = 'rejected_by_provider'
        RETURNING id
        """,
        [id, signed_in_at, now]
      )
      |> case do
        [[_id]] ->
          Tightbeam.EventLog.lifecycle_in_txn(
            txn,
            "account_login_working",
            id,
            JSON.encode!(%{signedInAt: signed_in_at, reason: "sign_in_works_again"})
          )

          Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)

          :ok =
            CapacityEvents.account_login_recovered_in_txn(txn, episode, "sign_in_renewed", now)

          :ok = Tightbeam.AccountSelection.request_probe_if_parked_in_txn(txn, id, now)
          {:cleared, id}

        [] ->
          :unchanged
      end
    end)
  end

  @doc """
  Mark a shared login found on its host signed in, once its provider has
  answered a read with it. It has no `signedInAt`, because Tightbeam did not
  sign it in. A hold on its route stays as it is: the login was never the reason
  for that hold.
  """
  def mark_found_login_working(db, %{"id" => id}) do
    DB.transaction(db, &mark_found_login_working_in_txn(&1, id))
  end

  def mark_found_login_working_in_txn(txn, id) do
    Txn.q(
      txn,
      """
      UPDATE provider_accounts SET loginState = 'signed_in', loginReason = 'ok',
        updatedAt = ?2, rowVersion = MAX(rowVersion + 1, ?2)
      WHERE id = ?1 AND slot = 'shared' AND signedInAt IS NULL
        AND loginState IN ('unknown', 'needs_sign_in') AND loginReason = 'never_verified'
      """,
      [id, System.system_time(:millisecond)]
    )

    if Txn.changes(txn) == 1, do: Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
    :ok
  end

  def confirmed_login_failure_in_txn(txn, id, signed_in_at) do
    case Txn.q(
           txn,
           """
           SELECT failure.failureId FROM account_login_failures failure
           JOIN provider_accounts account ON account.id=failure.accountId
           WHERE account.id=?1 AND account.signedInAt IS ?2 AND failure.signedInAt IS ?2
             AND account.loginState='needs_sign_in' AND account.loginReason='rejected_by_provider'
           ORDER BY failure.observedAt DESC, failure.rowid DESC LIMIT 1
           """,
           [id, signed_in_at]
         ) do
      [[failure_id]] -> failure_id
      [] -> nil
    end
  end
end
