defmodule Tightbeam.HarklightCapture do
  @moduledoc false

  # The Agent supplies Server JSON. Keep it intact for reads and replay.
  # The additional entry is the existing Tightbeam wake presentation.
  def decode(
        %{
          "version" => 1,
          "connectionId" => connection,
          "account" => account,
          "sessionHandle" => handle,
          "opId" => operation,
          "senderId" => sender,
          "itemId" => item,
          "requestRevision" => revision,
          "eventId" => event,
          "feedPosition" => position
        } = envelope
      )
      when (is_nil(account) or (is_binary(account) and account != "")) and
             (is_nil(revision) or (is_integer(revision) and revision > 0)) do
    ids = [connection, handle, operation, sender, item, event, position]

    raw = envelope["entry"] || envelope["terminal"]

    if Enum.all?(ids, &(is_binary(&1) and &1 != "")) and is_map(raw) and
         Map.get(raw, "item_id", item) == item and Map.get(raw, "sender", sender) == sender and
         Map.get(raw, "session", handle) == handle do
      presentation(envelope, Map.has_key?(envelope, "entry"), Map.has_key?(envelope, "terminal"))
    else
      {:error, "invalid_harklight_capture"}
    end
  end

  def decode(_), do: {:error, "invalid_harklight_capture"}

  defp presentation(
         %{"entry" => %{"kind" => "reply", "author" => "person", "entry_id" => id} = raw},
         true,
         false
       )
       when is_binary(id) and id != "" do
    {:ok, "entry", raw, Map.put(raw, "kind", "discussion")}
  end

  defp presentation(%{"terminal" => %{"state" => state} = raw}, false, true)
       when state in ["answered", "cleared", "expired", "retracted", "superseded"] do
    author = if state == "answered", do: "person", else: "server"
    entry = Map.merge(raw, %{"kind" => "terminal", "terminal_state" => state, "author" => author})
    {:ok, "message", %{"terminal" => raw}, entry}
  end

  defp presentation(%{"terminal" => %{"acknowledged" => true} = raw}, false, true),
    do: acknowledgment(raw)

  defp presentation(%{"terminal" => %{"event_id" => id} = raw}, false, true)
       when is_binary(id) and id != "",
       do: acknowledgment(raw)

  defp presentation(_, _, _), do: {:error, "invalid_harklight_capture"}

  defp acknowledgment(raw) do
    {:ok, "acknowledged", raw, %{"kind" => "acknowledged", "author" => "person"}}
  end
end
