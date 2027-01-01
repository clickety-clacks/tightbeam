defmodule Tightbeam.AllowanceBindings do
  @moduledoc "Opaque revisions correlate capacity observations with verified membership."
  alias Tightbeam.{DB, Id}
  alias Tightbeam.DB.Txn

  def ensure_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS account_allowance_bindings (
      accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
      groupId TEXT, revision TEXT NOT NULL
    )
    """)
  end

  def revision(db, id) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT revision FROM account_allowance_bindings WHERE accountId=?1 AND groupId IS NOT NULL",
        [id]
      )

    case rows do
      [[revision]] -> revision
      [] -> nil
    end
  end

  def revisions(txn, ids) do
    Txn.q(
      txn,
      "SELECT accountId, revision FROM account_allowance_bindings WHERE groupId IS NOT NULL"
    )
    |> Enum.filter(fn [id, _] -> id in ids end)
    |> Map.new(fn [id, revision] -> {id, revision} end)
  end

  def reconcile_in_txn(txn, groups) do
    current = Map.new(for group <- groups, id <- group["registrationIds"], do: {id, group["id"]})

    stored =
      Map.new(Txn.q(txn, "SELECT accountId, groupId FROM account_allowance_bindings"), fn [
                                                                                            id,
                                                                                            group
                                                                                          ] ->
        {id, group}
      end)

    Enum.each(Enum.uniq(Map.keys(stored) ++ Map.keys(current)), fn id ->
      if stored[id] != current[id] do
        Txn.q(
          txn,
          """
          INSERT INTO account_allowance_bindings VALUES (?1, ?2, ?3)
          ON CONFLICT(accountId) DO UPDATE SET groupId=excluded.groupId, revision=excluded.revision
          """,
          [id, current[id], "allowance_revision_" <> Id.uuid4()]
        )

        :ok = Tightbeam.Capacity.Store.delete_in_txn(txn, id)
        :ok = Tightbeam.Capacity.Selection.delete_in_txn(txn, id)
      end
    end)

    :ok
  end
end
