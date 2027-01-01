defmodule Tightbeam.WorkItemPlans.History do
  @moduledoc false

  alias Tightbeam.{DB, Keyset}
  alias Tightbeam.DB.Txn
  alias Tightbeam.WorkItemPlans.{Sources, Witness}

  # The current projection lives on the plan. Store only changes, keeping
  # original conclusions addressable after a replacement or deletion.
  @ddl """
  CREATE TABLE work_item_plan_history (
    workItemId TEXT NOT NULL REFERENCES work_items(id),
    atVersion INTEGER NOT NULL,
    stepId TEXT NOT NULL,
    expectationId TEXT NOT NULL,
    incarnation TEXT NOT NULL,
    generation INTEGER NOT NULL,
    bindingVersion INTEGER NOT NULL,
    supersededAtVersion INTEGER,
    document TEXT NOT NULL CHECK(json_valid(document)),
    PRIMARY KEY(workItemId, atVersion, stepId, expectationId)
  )
  """

  def ddl, do: @ddl

  def record_in_txn(txn, item_id, old_plan, plan) do
    previous = declarations(old_plan)
    current = declarations(plan)

    if previous != current do
      [[version, owner]] =
        Txn.q(
          txn,
          """
          SELECT v.rowVersion,w.ownerUserId FROM work_items w
          JOIN work_item_versions v ON v.workItemId=w.id WHERE w.id=?1
          """,
          [item_id]
        )

      for id <- Enum.uniq(Map.keys(previous) ++ Map.keys(current)), previous[id] != current[id] do
        old = previous[id]
        new = current[id]
        {closed, opened} = Witness.changes(old, new)

        for {_incarnation, key, _generation, _binding} <- closed do
          Txn.q(
            txn,
            """
            UPDATE work_item_plan_history SET supersededAtVersion=?4
            WHERE workItemId=?1 AND stepId=?2 AND expectationId=?3
              AND supersededAtVersion IS NULL
            """,
            [item_id, id, key, version]
          )
        end

        for {{incarnation, key, generation, binding}, value} <- opened do
          document = JSON.encode!(Sources.index(value))

          Txn.q(
            txn,
            """
            INSERT INTO work_item_plan_history
              (workItemId,atVersion,stepId,expectationId,incarnation,generation,bindingVersion,document)
            VALUES (?1,?2,?3,?4,?5,?6,?7,?8)
            """,
            [item_id, version, id, key, incarnation, generation, binding, document]
          )
        end

        if edge = Witness.edge(old["witness"], new["witness"]) do
          {direction, declaration} = edge

          DB.record_row_commit(txn, %{
            verb: "work-item-update",
            domain: "work_item_plan",
            row_id: item_id,
            owner_user_id: owner,
            principal: "process:tightbeam",
            bindings: %{
              workItemId: item_id,
              stepId: id,
              incarnation: declaration["incarnation"],
              declarationVersion: declaration["revision"],
              workVersion: version,
              witnessEdge: direction
            },
            fields: %{satisfied: %{old: direction == "lost", new: direction == "gained"}}
          })
        end
      end
    end

    :ok
  end

  defp declarations(plan) do
    for step <- plan["steps"] || [], step["witness"], into: %{} do
      {step["id"], Map.take(step, ~w(witness confirmations))}
    end
  end

  # Only the scoped receipt reader may expose any of the stored references.
  def page_in_txn(txn, item_id, selectors, boundary, limit) do
    filters = Map.take(selectors, ~w(stepId incarnation expectationId generation bindingVersion))
    columns = Map.keys(filters)
    where = Enum.map_join(["workItemId" | columns], " AND ", &(&1 <> " = ?"))

    Keyset.page(
      &Txn.q(txn, &1, &2),
      """
      SELECT atVersion,stepId,expectationId,incarnation,generation,bindingVersion,
             supersededAtVersion,document FROM work_item_plan_history
      """,
      "work_item_plan_history",
      where,
      [item_id | Enum.map(columns, &Map.fetch!(filters, &1))],
      ~w(atVersion stepId expectationId),
      boundary,
      limit,
      &Enum.take(&1, 3),
      :desc
    )
  end
end
