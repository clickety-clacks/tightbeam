defmodule Tightbeam.UserAccounts do
  @moduledoc """
  The accounts each user has on other services: a service, an account name and
  an optional default mark. The list tells agents which account to use or where
  to reach someone. Tightbeam stores it as given and does not interpret it.
  """

  # The `user_related_accounts` table is created by `Tightbeam.Schema`.

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @doc "The accounts of the user named in the call, or of `caller_user` when it names none."
  def list(db, caller_user, params),
    do: for_user(db, caller_user, params, fn _txn, _user -> :ok end)

  def add(db, caller_user, %{service: service, account: account} = params) do
    for_user(db, caller_user, params, fn txn, user ->
      Txn.q(
        txn,
        "INSERT OR IGNORE INTO user_related_accounts(userId,service,account) VALUES(?1,?2,?3)",
        [user, service, account]
      )

      if params[:default], do: mark_default(txn, user, service, account), else: :ok
    end)
  end

  def remove(db, caller_user, %{service: service, account: account} = params) do
    for_user(db, caller_user, params, fn txn, user ->
      Txn.q(
        txn,
        "DELETE FROM user_related_accounts WHERE userId=?1 AND service=?2 AND account=?3",
        [user, service, account]
      )

      if Txn.changes(txn) == 1, do: :ok, else: not_listed(user, service, account)
    end)
  end

  def set_default(db, caller_user, %{service: service, account: account} = params) do
    for_user(db, caller_user, params, &mark_default(&1, &2, service, account))
  end

  defp mark_default(txn, user, service, account) do
    case Txn.q(
           txn,
           "SELECT 1 FROM user_related_accounts WHERE userId=?1 AND service=?2 AND account=?3",
           [user, service, account]
         ) do
      [] ->
        not_listed(user, service, account)

      _ ->
        Txn.q(
          txn,
          "UPDATE user_related_accounts SET isDefault=(account=?3) WHERE userId=?1 AND service=?2",
          [user, service, account]
        )

        :ok
    end
  end

  # Every command answers with the user's list as it now stands.
  defp for_user(db, caller_user, params, fun) do
    case params[:user_id] || caller_user do
      nil ->
        %{code: "user_required", message: "this caller has no user; name one with --user"}

      user ->
        {:ok, result} =
          DB.transaction(db, fn txn ->
            with :ok <- known_user(txn, user),
                 :ok <- fun.(txn, user),
                 do: %{user_id: user, accounts: accounts(txn, user)}
          end)

        result
    end
  end

  defp known_user(txn, user) do
    case Txn.q(txn, "SELECT 1 FROM users WHERE userId=?1", [user]) do
      [] -> %{code: "unknown_user", message: "unknown user: #{user}"}
      _ -> :ok
    end
  end

  defp accounts(txn, user) do
    txn
    |> Txn.q(
      "SELECT service,account,isDefault FROM user_related_accounts WHERE userId=?1 ORDER BY service,account",
      [user]
    )
    |> Enum.map(fn [service, account, default] ->
      %{service: service, account: account, default: default == 1}
    end)
  end

  defp not_listed(user, service, account),
    do: %{code: "not_found", message: "#{user} has no #{service} account #{account} listed"}
end
