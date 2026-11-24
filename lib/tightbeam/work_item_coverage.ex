defmodule Tightbeam.WorkItemCoverage do
  @moduledoc false
  alias Tightbeam.Org
  alias Tightbeam.DB.Txn

  def recipient_in_txn(txn, item_id, source \\ %{}) do
    [[owner, delivery_owner]] =
      Txn.q(txn, "SELECT ownerUserId,deliveryOwnerSessionKey FROM work_items WHERE id=?1", [
        item_id
      ])

    retiring = source["retiring_session"]
    receiver = source["receiver"]
    predecessor = source["old_session"] || delivery_owner

    Enum.find([delivery_owner, receiver], fn session ->
      session != retiring and active_coverage_recipient?(txn, session)
    end) ||
      coverage_parent(txn, predecessor, retiring, MapSet.new()) ||
      Org.personal_session_key(owner)
  end

  defp active_coverage_recipient?(_txn, nil), do: false

  defp active_coverage_recipient?(txn, session) do
    Txn.q(
      txn,
      "SELECT 1 FROM sessions WHERE sessionKey=?1 AND state='active'",
      [session]
    ) == [[1]]
  end

  defp coverage_parent(txn, session, retiring, seen) when is_binary(session) do
    if MapSet.member?(seen, session) do
      nil
    else
      case Txn.q(
             txn,
             "SELECT #{Org.current_parent_sql("s")} FROM sessions s WHERE s.sessionKey=?1",
             [session]
           ) do
        [[parent]] ->
          if parent != retiring and active_coverage_recipient?(txn, parent),
            do: parent,
            else: coverage_parent(txn, parent, retiring, MapSet.put(seen, session))

        [] ->
          nil
      end
    end
  end

  defp coverage_parent(_txn, nil, _retiring, _seen), do: nil

end
