defmodule Tightbeam.AccountPointerResidency do
  @moduledoc false

  alias Tightbeam.DB.Txn

  @doc false
  def pointer_model_scope_in_txn(_txn, nil), do: {"shared", nil}

  def pointer_model_scope_in_txn(txn, %{id: pointer_id}) do
    if Txn.q(txn, "SELECT 1 FROM pragma_table_info('account_pointer_residency') WHERE name='reportAfter'") == [[1]] do
      case Txn.q(
             txn,
             """
             SELECT accounts.slot, resident.reportAfter FROM account_pointer_residency AS resident
             JOIN provider_accounts AS accounts ON accounts.id = resident.accountId
             WHERE resident.pointerId = ?1
             """,
             [pointer_id]
           ) do
        [[slot, report_after]] -> {slot, report_after}
        [] -> {"shared", nil}
      end
    else
      {"shared", nil}
    end
  end

  @doc false
  def bind_pointer_in_txn(txn, pointer_id, {account_id, report_after}) do
    Txn.q(
      txn,
      """
      INSERT INTO account_pointer_residency (pointerId, accountId, reportAfter)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(pointerId) DO UPDATE SET accountId=excluded.accountId
      WHERE account_pointer_residency.accountId=excluded.accountId
      """,
      [pointer_id, account_id, report_after]
    )

    if Txn.changes(txn) == 1, do: :ok, else: {:error, :account_pointer_changed}
  end
end
