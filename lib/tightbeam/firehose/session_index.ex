defmodule Tightbeam.Firehose.SessionIndex do
  @moduledoc """
  Committed session lineage and resource attribution for Firehose matching.

  The Hub owns this persistent-map index. Readers never call the database or
  another process; parent updates replace one edge and membership walks depth.
  Retired session edges are retained, just as their durable rows are retained.
  """
  alias Tightbeam.{DB, Org}
  alias Tightbeam.Firehose.Registry
  defstruct parents: %{}, assignments: %{}, work_items: %{}, decisions: %{}

  def load(nil), do: %__MODULE__{}

  @assignment_sql "SELECT id, holderKey, COALESCE(currentOpenerSessionKey,openedBySession), closedBySession FROM assignments"
  @item_sql "SELECT wi.id, wi.deliveryOwnerSessionKey, wi.createdBySession, (SELECT json_group_array(a.holderKey) FROM assignments a WHERE a.workItemId=wi.id AND a.state='open') FROM work_items wi"

  def load(db) do
    {:ok, parents} =
      DB.query(db, "SELECT sessionKey, #{Org.current_parent_sql("sessions")} FROM sessions", [])

    {:ok, assignments} = DB.query(db, @assignment_sql, [])
    {:ok, items} = DB.query(db, @item_sql, [])

    {:ok, decisions} =
      DB.query(
        db,
        "SELECT id, COALESCE(currentRaiserSessionKey,raiserSessionKey), COALESCE(currentExpecterSessionKey,expecterSessionKey), ruledViaSessionKey FROM decision_requests",
        []
      )

    %__MODULE__{
      decisions: Map.new(decisions, fn [id | keys] -> {id, keys} end),
      parents: Map.new(parents, fn [key, parent] -> {key, parent} end),
      assignments:
        Map.new(assignments, fn [id, holder, opener, closer] -> {id, [holder, opener, closer]} end),
      work_items:
        Map.new(items, fn [id, owner, creator, holders] ->
          {id, [owner, creator | JSON.decode!(holders)]}
        end)
    }
  end

  # Capture attribution in the committing mutation, never in Hub fanout. The
  # same SQL feeds bootstrap and these incremental snapshots, including fields
  # deliberately omitted from public projections.
  def capture_in_txn(txn, class, payload, refs, hub) do
    case Registry.fetch(class) do
      {:ok, %{resource: "assignments"}} ->
        id = refs["assignmentId"] || payload[:id] || payload["id"]

        case DB.Txn.q(txn, @assignment_sql <> " WHERE id=?1", [id]) do
          [[id, holder, opener, closer]] ->
            DB.Txn.handoff(
              txn,
              hub,
              {:resource_participants, :assignments, id, [holder, opener, closer]}
            )

          [] ->
            :ok
        end

        case DB.Txn.q(txn, "SELECT workItemId FROM assignments WHERE id=?1", [id]) do
          [[item]] when is_binary(item) -> capture_item(txn, item, hub)
          _ -> :ok
        end

      {:ok, %{resource: resource}} when resource in ["work items", "work-items"] ->
        capture_item(txn, refs["workItemId"] || payload[:id] || payload["id"], hub)

      _ ->
        :ok
    end
  end

  defp capture_item(txn, id, hub) do
    case DB.Txn.q(txn, @item_sql <> " WHERE wi.id=?1", [id]) do
      [[id, owner, creator, holders]] ->
        DB.Txn.handoff(
          txn,
          hub,
          {:resource_participants, :work_items, id, [owner, creator | JSON.decode!(holders)]}
        )

      [] ->
        :ok
    end
  end

  def put_resource(index, resource, id, keys), do: put_in(index, [Access.key(resource), id], keys)

  def put_parent(index, key, parent), do: put_in(index.parents[key], parent)

  def put_decision(index, id, keys), do: put_in(index.decisions[id], keys)

  # Used on canonical transaction rows before the lifecycle observation, which
  # may intentionally have a user-only delivery audience (operator decisions).
  def decision_participants(row) do
    [
      row[:current_raiser_session_key] || row[:raiser_session_key],
      row[:current_expecter_session_key] || row[:expecter_session_key],
      row[:ruled_via_session_key]
    ]
  end

  # Only fields whose contract denotes a session participate. User IDs, roles,
  # principals and organizational ownership do not create lineage edges.
  defp participants(payload) do
    Enum.map(
      ~w(sessionKey holderKey createdBySession bySession openedBySession
      closedBySession creatorSessionKey boundSessionKey raiserSessionKey currentRaiserSessionKey
      expecterSessionKey currentExpecterSessionKey ruledViaSessionKey resolverSessionKey
      deliveryOwnerSessionKey targetSessionKey fromSessionKey toSessionKey),
      &payload[&1]
    ) ++
      List.wrap(payload["holders"])
  end

  def matches?(index, notice, root) do
    refs = notice["refs"] || %{}
    payload = notice["payload"] || %{}

    resource =
      case Registry.fetch(notice["class"]) do
        {:ok, row} -> row.resource
        :error -> notice["resource"]
      end

    # Only intrinsically multi-session resources expand their own identity.
    # Neither a shared work item nor an assignment gives a different session's
    # transition, wake, marker or artifact the subtree's subject identity.
    keys =
      cond do
        resource == "assignments" or notice["class"] in ~w(assignment.changed breathing.changed) ->
          Map.get(index.assignments, refs["assignmentId"] || payload["id"], participants(payload))

        resource in ["work items", "work-items"] ->
          Map.get(index.work_items, refs["workItemId"] || payload["id"], participants(payload))

        resource in ["decision requests", "decision-requests"] or
            notice["class"] == "decision_request.changed" ->
          Map.get(
            index.decisions,
            refs["decisionRequestId"] || payload["id"],
            participants(payload)
          )

        true ->
          [
            refs["sessionKey"] || payload["sessionKey"] || payload["createdBySession"] ||
              payload["bySession"] || payload["creatorSessionKey"] || payload["boundSessionKey"]
          ]
      end

    Enum.any?(keys, &(is_binary(&1) and descendant?(index, &1, root)))
  end

  def descendant?(_index, key, key) when is_binary(key), do: true
  def descendant?(_index, nil, _root), do: false
  def descendant?(index, key, root), do: descendant?(index, index.parents[key], root)
end
