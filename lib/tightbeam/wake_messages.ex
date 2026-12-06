defmodule Tightbeam.WakeMessages do
  @moduledoc false

  alias Tightbeam.DB.Txn

  def prompt_sql(wake \\ "wakes") do
    """
    COALESCE((SELECT message.prompt
      FROM wake_message_links link
      JOIN wake_messages message ON message.messageId=link.messageId
      WHERE link.wakeId=#{wake}.wakeId), #{wake}.prompt)
    """
    |> String.trim()
  end

  def link_retry_in_txn(txn, predecessor_id, retry_id, prompt) do
    [[message_id]] =
      case Txn.q(
             txn,
             """
             SELECT message.messageId FROM wake_message_links link
             JOIN wake_messages message ON message.messageId=link.messageId
             WHERE link.wakeId=?1 AND message.prompt=?2
             """,
             [predecessor_id, prompt]
           ) do
        [] ->
          Txn.q(txn, "INSERT INTO wake_messages(prompt) VALUES (?1) RETURNING messageId", [prompt])

        existing ->
          existing
      end

    Txn.q(txn, "INSERT INTO wake_message_links(wakeId,messageId) VALUES (?1,?2)", [
      retry_id,
      message_id
    ])
  end
end
