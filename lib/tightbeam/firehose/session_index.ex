defmodule Tightbeam.Firehose.SessionIndex do
  @moduledoc """
  Committed session lineage and resource attribution for Firehose matching.

  The Hub owns this persistent-map index. Readers never call the database or
  another process; parent updates replace one edge and membership walks depth.
  Retired session edges are retained, just as their durable rows are retained.
  """
  alias Tightbeam.{DB, Org}
  defstruct parents: %{}, assignments: %{}, work_items: %{}, decisions: %{}

  def load(nil), do: %__MODULE__{}

  def load(db) do
    {:ok, parents} = DB.query(db,
      "SELECT sessionKey, #{Org.current_parent_sql("sessions")} FROM sessions", [])
    {:ok, assignments} = DB.query(db,
      "SELECT id, holderKey, openedBySession, closedBySession FROM assignments", [])
    {:ok, items} = DB.query(db,
      "SELECT wi.id, wi.createdBySession, (SELECT json_group_array(a.holderKey) FROM assignments a WHERE a.workItemId=wi.id AND a.state='open') FROM work_items wi", [])
    {:ok, decisions} = DB.query(db,
      "SELECT id, raiserSessionKey, expecterSessionKey, currentRaiserSessionKey, currentExpecterSessionKey, ruledViaSessionKey FROM decision_requests", [])
    %__MODULE__{
      decisions: Map.new(decisions, fn [id | keys] -> {id, keys} end),
      parents: Map.new(parents, fn [key, parent] -> {key, parent} end),
      assignments: Map.new(assignments, fn [id, holder, opener, closer] -> {id, [holder, opener, closer]} end),
      work_items: Map.new(items, fn [id, creator, holders] -> {id, [creator | JSON.decode!(holders)]} end)
    }
  end

  def put_parent(index, key, parent), do: put_in(index.parents[key], parent)

  def track(index, %{"resource" => "assignments", "payload" => payload}) do
    put_in(index.assignments[payload["id"]], Enum.map(~w(holderKey openedBySession closedBySession), &payload[&1]))
  end

  def track(index, %{"resource" => resource, "payload" => payload}) when resource in ["work items", "work-items"] do
    put_in(index.work_items[payload["id"]], [payload["createdBySession"] | List.wrap(payload["holders"])])
  end

  def track(index, _), do: index

  def put_decision(index, id, keys), do: put_in(index.decisions[id], keys)

  # Used on canonical transaction rows before the lifecycle observation, which
  # may intentionally have a user-only delivery audience (operator decisions).
  def decision_participants(row) do
    Enum.map(~w(raiser_session_key expecter_session_key current_raiser_session_key current_expecter_session_key ruled_via_session_key)a, &Map.get(row, &1))
  end

  # Only fields whose contract denotes a session participate. User IDs, roles,
  # principals and organizational ownership do not create lineage edges.
  defp participants(payload) do
    Enum.map(~w(sessionKey holderKey createdBySession bySession openedBySession
      closedBySession creatorSessionKey boundSessionKey raiserSessionKey currentRaiserSessionKey
      expecterSessionKey currentExpecterSessionKey ruledViaSessionKey resolverSessionKey
      deliveryOwnerSessionKey targetSessionKey fromSessionKey toSessionKey), &payload[&1]) ++
      List.wrap(payload["holders"])
  end

  def matches?(index, notice, root) do
    refs = notice["refs"] || %{}
    payload = notice["payload"] || %{}
    # A session-scoped event has one subject. Shared work or an opener in
    # another subtree must never widen that subject's event stream.
    keys =
      if String.starts_with?(notice["class"] || "", ~w(session. session_record_event. message. turn. tool_call.)) do
        [refs["sessionKey"] || payload["sessionKey"]]
      else
        resource_keys =
          if String.starts_with?(notice["class"] || "", ~w(assignment. work_item. decision_request. attest. breathing.)) do
            Map.get(index.assignments, refs["assignmentId"] || payload["assignmentId"], []) ++
              Map.get(index.work_items, refs["workItemId"] || payload["workItemId"], []) ++
              Map.get(index.decisions, refs["decisionRequestId"] || payload["decisionRequestId"], [])
          else
            []
          end
        resource_keys ++ participants(refs) ++ participants(payload)
      end
    Enum.any?(keys, &(is_binary(&1) and descendant?(index, &1, root)))
  end

  def descendant?(_index, key, key) when is_binary(key), do: true
  def descendant?(_index, nil, _root), do: false
  def descendant?(index, key, root), do: descendant?(index, index.parents[key], root)
end
