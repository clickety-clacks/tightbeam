defmodule Tightbeam.SteeredMessages do
  @moduledoc """
  Transcript records for messages steered into a running turn.

  A steered message is an ordinary user message. It does not start a turn, so
  the turn it joined cannot be found from `turns.messageId`; this table links
  it to that turn, and the transcript projection reads the link as the
  message's `turnSeq`. A link is written only after the running adapter
  answered that it injected the message.
  """

  alias Tightbeam.{DB, Projection}
  alias Tightbeam.DB.Txn
  alias Tightbeam.Firehose.Publisher

  @ddl """
  CREATE TABLE IF NOT EXISTS steered_messages (
    messageId  TEXT PRIMARY KEY,
    sessionKey TEXT NOT NULL,
    turnSeq    INTEGER NOT NULL REFERENCES turns(seq),
    createdAt  INTEGER NOT NULL CHECK (createdAt >= 0)
  );
  CREATE INDEX IF NOT EXISTS steered_messages_turn ON steered_messages (turnSeq);
  """

  @spec ensure_schema(DB.server()) :: :ok
  def ensure_schema(db) do
    {:ok, :ok} = DB.transaction(db, fn txn -> Txn.exec(txn, @ddl) end)
    :ok
  end

  @doc """
  The message this device and client message ID already name in the session,
  as `%{message_id, turn_seq, content, attachments}`, or nil. `turn_seq` is nil
  when the message was not steered.
  """
  @spec find(DB.server(), String.t(), String.t(), String.t()) :: map() | nil
  def find(db, session_key, device_id, client_message_id) do
    case DB.query(
           db,
           """
           SELECT m.id, s.turnSeq, m.content, m.attachments
           FROM messages AS m
           LEFT JOIN steered_messages AS s ON s.messageId = m.id
           WHERE m.sessionKey = ?1 AND m.deviceId = ?2 AND m.clientMessageId = ?3
           """,
           [session_key, device_id, client_message_id]
         ) do
      {:ok, [[message_id, turn_seq, content, attachments]]} ->
        %{
          message_id: message_id,
          turn_seq: turn_seq,
          content: content,
          attachments: if(attachments, do: JSON.decode!(attachments), else: [])
        }

      {:ok, []} -> nil
      {:error, error} -> raise error
    end
  end

  @doc """
  Record an injected message in the transcript, linked to the turn it joined,
  and queue its canonical `message.created` notice on the same transaction.
  """
  @spec record(DB.server(), map()) :: {:ok, String.t()} | {:error, term()}
  def record(db, %{session_key: session_key, turn_seq: turn_seq} = input) do
    DB.transaction(db, fn txn ->
      {:appended, message} =
        Projection.append_in_txn(txn, %{
          id: input.id,
          session_key: session_key,
          role: "user",
          content: input.content,
          attachments: input.attachments,
          sender: input.sender,
          submitter: input[:submitter],
          device_id: input.device_id,
          client_message_id: input.client_message_id
        })

      Txn.q(
        txn,
        "INSERT INTO steered_messages (messageId, sessionKey, turnSeq, createdAt) VALUES (?1, ?2, ?3, ?4)",
        [message.id, session_key, turn_seq, System.system_time(:millisecond)]
      )

      :ok = Publisher.message_in_txn(txn, session_key, message)
      message.id
    end)
  end
end
