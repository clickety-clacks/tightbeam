defmodule Tightbeam.ProviderAccountRows do
  @moduledoc false

  alias Tightbeam.DB

  @account_fields ~w(id host provider harness label kind slot loginState loginReason identityKey identityReason enabled signedInAt updatedAt rowVersion)
  @account_select Enum.join(@account_fields, ",")

  def list(db \\ DB) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{@account_select} FROM provider_accounts ORDER BY host, harness, label, id"
      )

    Enum.map(rows, &account_row/1)
  end

  @doc "Read one account by its stable ID."
  def get(db \\ DB, id) do
    {:ok, rows} =
      DB.query(db, "SELECT #{@account_select} FROM provider_accounts WHERE id = ?1", [id])

    one(rows, &account_row/1)
  end

  def for_slot(db, host, harness, slot) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{@account_select} FROM provider_accounts WHERE host=?1 AND harness=?2 AND slot=?3",
        [host, to_string(harness), slot]
      )

    one(rows, &account_row/1)
  end

  def mark_login_unusable(db, id, signed_in_at) do
    now = System.system_time(:millisecond)

    DB.query(
      db,
      """
      UPDATE provider_accounts SET loginState = 'needs_sign_in', loginReason = 'rejected_by_provider',
        updatedAt = ?2, rowVersion = MAX(rowVersion + 1, ?2)
      WHERE id = ?1 AND loginState = 'signed_in' AND signedInAt IS ?3
      """,
      [id, now, signed_in_at]
    )
  end

  defp account_row(values) do
    @account_fields
    |> Enum.zip(values)
    |> Map.new()
    |> Map.update!("enabled", &(&1 == 1))
  end

  defp one([], _decode), do: nil
  defp one([row], decode), do: decode.(row)
end
