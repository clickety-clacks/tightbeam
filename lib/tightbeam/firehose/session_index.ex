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
      "SELECT id, holderKey, COALESCE(currentOpenerSessionKey, openedBySession) FROM assignments", [])
    {:ok, items} = DB.query(db,
      "SELECT id, deliveryOwnerSessionKey, createdBySession FROM work_items", [])
    {:ok, decisions} = DB.query(db,
      "SELECT id, COALESCE(currentRaiserSessionKey, raiserSessionKey), COALESCE(currentExpecterSessionKey, expecterSessionKey) FROM decision_requests", [])
    %__MODULE__{
      decisions: Map.new(decisions, fn [id, raiser, expecter] -> {id, [raiser, expecter]} end),
      parents: Map.new(parents, fn [key, parent] -> {key, parent} end),
      assignments: Map.new(assignments, fn [id, holder, opener] -> {id, [holder, opener]} end),
      work_items: Map.new(items, fn [id, owner, creator] -> {id, [owner, creator]} end)
    }
  end

  def put_parent(index, key, parent), do: put_in(index.parents[key], parent)

  def track(index, %{"resource" => "assignments", "payload" => payload}) do
    put_in(index.assignments[payload["id"]], participants(payload))
  end

  def track(index, %{"resource" => resource, "payload" => payload}) when resource in ["work items", "work-items"] do
    put_in(index.work_items[payload["id"]], participants(payload))
  end

  def track(index, _), do: index

  def track_audience(index, notice, audience) do
    keys = for {:session, key} <- audience, do: key
    case get_in(notice, ["refs", "decisionRequestId"]) do
      id when is_binary(id) -> put_in(index.decisions[id], keys)
      _ -> index
    end
  end

  # Only fields whose contract denotes a session participate. User IDs, roles,
  # principals and organizational ownership do not create lineage edges.
  defp participants(payload) do
    Enum.map(~w(sessionKey holderKey createdBySession bySession openedBySession
      currentOpenerSessionKey raiserSessionKey currentRaiserSessionKey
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
        participants(refs) ++ participants(payload) ++
          Map.get(index.assignments, refs["assignmentId"] || payload["assignmentId"], []) ++
          Map.get(index.work_items, refs["workItemId"] || payload["workItemId"], []) ++
          Map.get(index.decisions, refs["decisionRequestId"] || payload["decisionRequestId"], [])
      end
    Enum.any?(keys, &(is_binary(&1) and descendant?(index, &1, root)))
  end

  def descendant?(_index, key, key) when is_binary(key), do: true
  def descendant?(_index, nil, _root), do: false
  def descendant?(index, key, root), do: descendant?(index, index.parents[key], root)
end
