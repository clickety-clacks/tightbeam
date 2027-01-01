defmodule Tightbeam.AllowanceBindings do
  @moduledoc "Opaque revisions correlate capacity observations with verified membership."
  alias Tightbeam.{DB, Id}
  alias Tightbeam.DB.Txn

  def ensure_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS account_allowance_bindings (
      accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
      groupId TEXT, revision TEXT NOT NULL, sample TEXT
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

  # Internal normalized observation evidence, not a field accepted from the
  # membership API. Current provider adapters do not produce this evidence.
  def qualifies?(txn, id, revision, %{scope: :provider_allowance, group_id: group})
      when is_binary(revision) and is_binary(group) do
    Txn.q(
      txn,
      "SELECT 1 FROM account_allowance_bindings WHERE accountId=?1 AND revision=?2 AND groupId=?3",
      [id, revision, group]
    ) != []
  end

  def qualifies?(_, _, _, _), do: false

  def retain_sample_in_txn(txn, id, revision) do
    Txn.q(
      txn,
      """
      UPDATE account_allowance_bindings SET sample=(
        SELECT sample FROM capacity_observations WHERE accountId=?1
      ) WHERE accountId=?1 AND revision=?2 AND groupId IS NOT NULL
      """,
      [id, revision]
    )

    :ok
  end

  def sample(txn, id) do
    case Txn.q(
           txn,
           "SELECT sample, revision FROM account_allowance_bindings WHERE accountId=?1 AND groupId IS NOT NULL",
           [id]
         ) do
      [[raw, revision]] when is_binary(raw) ->
        value = Tightbeam.Capacity.Store.decode_sample(JSON.decode!(raw))
        if value[:allowance_revision] == revision, do: value

      _ ->
        nil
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
          INSERT INTO account_allowance_bindings (accountId, groupId, revision, sample) VALUES (?1, ?2, ?3, NULL)
          ON CONFLICT(accountId) DO UPDATE SET groupId=excluded.groupId, revision=excluded.revision, sample=NULL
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
