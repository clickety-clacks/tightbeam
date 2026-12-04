defmodule Tightbeam.Delivery do
  @moduledoc "Resolves prompt recipients in the caller's transaction."

  alias Tightbeam.DB

  def delivery_target(_txn, session_key, nil), do: {session_key, nil, false}

  def delivery_target(txn, _session_key, %{target_role: role}) when is_binary(role) do
    case DB.Txn.q(txn, "SELECT boundSessionKey, ownerUserId FROM roles WHERE name = ?1", [role]) do
      [[bound, _owner]] when is_binary(bound) ->
        if active_session?(txn, bound), do: {bound, role, false}, else: nil

      [[nil, _owner]] ->
        nil

      [] ->
        nil
    end
  end

  def delivery_target(txn, session_key, _gate) do
    case DB.Txn.q(txn, "SELECT state FROM sessions WHERE sessionKey = ?1", [session_key]) do
      [["active"]] ->
        {session_key, nil, false}

      _ ->
        nil
    end
  end

  defp active_session?(_txn, nil), do: false

  defp active_session?(txn, session_key) do
    DB.Txn.q(txn, "SELECT state FROM sessions WHERE sessionKey = ?1", [session_key]) == [
      ["active"]
    ]
  end
end
