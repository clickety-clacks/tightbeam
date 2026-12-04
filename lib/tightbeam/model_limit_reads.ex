defmodule Tightbeam.ModelLimitReads do
  @moduledoc false

  alias Tightbeam.DB

  def account_schema?(db) do
    case DB.query(
           db,
           "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='harness_model_rate_limit_accounts'"
         ) do
      {:ok, [[1]]} -> true
      {:ok, []} -> false
    end
  end

  def account_held?(db, harness, host, model, account_id) when is_binary(account_id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT 1 FROM harness_model_rate_limits held
        JOIN harness_model_rate_limit_accounts scope ON scope.limitId=held.id
        WHERE held.harness=?1 AND held.host=?2 AND held.model=?3
          AND scope.accountId=?4 AND held.releasedAt IS NULL LIMIT 1
        """,
        [harness, host, model, account_id]
      )

    rows != []
  end

  def account_held?(_db, _harness, _host, _model, _account_id), do: false
end
