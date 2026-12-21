defmodule Tightbeam.AccountServing do
  @moduledoc false

  alias Tightbeam.DB.Txn

  # An initial selection is a default. A manual selection or a later switch is
  # already the source of truth for turns, even if that account needs sign-in.
  def reconcile_initial_account(db, harness, host, shared_readiness) do
    Tightbeam.DB.transaction(db, fn txn ->
      case Txn.q(
             txn,
             """
             SELECT serving.revision, serving.reason, account.slot
             FROM account_serving AS serving
             LEFT JOIN provider_accounts AS account ON account.id=serving.accountId
             WHERE serving.harness=?1 AND serving.host=?2
             """,
             [harness, host]
           ) do
        [] when shared_readiness == :unavailable ->
          choose_sole_added(txn, harness, host, 0, nil)

        [[revision, "initial", slot]] when shared_readiness == :unavailable ->
          choose_sole_added(txn, harness, host, revision, slot)

        [[revision, "initial", slot]] when shared_readiness == :ready and slot != "shared" ->
          restore_initial_shared(txn, harness, host, revision)

        _ ->
          :ok
      end
    end)
  end

  defp choose_sole_added(txn, harness, host, revision, slot) do
    case Txn.q(
           txn,
           """
           SELECT id FROM provider_accounts
           WHERE harness=?1 AND host=?2 AND slot GLOB 'acct_*'
             AND loginState='signed_in' AND enabled=1
           """,
           [harness, host]
         ) do
      [[id]] ->
        choose_serving_in_txn(txn, harness, host, id, revision, "initial")

      _ when is_binary(slot) and slot != "shared" ->
        choose_serving_in_txn(txn, harness, host, nil, revision, "initial")

      _ ->
        :ok
    end
  end

  # Discovery can fill an absent default after a successful capacity read.
  # An existing row, including an explicit selection of no account, wins.
  def select_missing_shared_in_txn(txn, harness, host) do
    with [] <-
           Txn.q(txn, "SELECT 1 FROM account_serving WHERE harness=?1 AND host=?2", [
             harness,
             host
           ]),
         [[id]] <- ready_shared(txn, harness, host) do
      {:ok, _} = choose_serving_in_txn(txn, harness, host, id, 0, "initial")
    end

    :ok
  end

  defp restore_initial_shared(txn, harness, host, revision) do
    case ready_shared(txn, harness, host) do
      [[id]] ->
        choose_serving_in_txn(txn, harness, host, id, revision, "initial")

      [] ->
        Txn.q(txn, "DELETE FROM account_serving WHERE harness=?1 AND host=?2", [harness, host])
        Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
    end
  end

  defp ready_shared(txn, harness, host) do
    Txn.q(
      txn,
      """
      SELECT id FROM provider_accounts
      WHERE harness=?1 AND host=?2 AND slot='shared' AND loginState='signed_in' AND enabled=1
      """,
      [harness, host]
    )
  end

  def choose_serving_in_txn(txn, harness, host, account_id, revision, reason) do
    now = System.system_time(:millisecond)

    case Txn.q(
           txn,
           "SELECT accountId, revision, reason FROM account_serving WHERE harness = ?1 AND host = ?2",
           [harness, host]
         ) do
      [[^account_id, ^revision, previous_reason]]
      when reason != "operator" or previous_reason == "operator" ->
        {:ok, revision}

      [[_previous, ^revision, _previous_reason]] ->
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
