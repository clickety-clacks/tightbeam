defmodule Tightbeam.SteeredMessages do
  @moduledoc """
  Steer requests and the transcript records of the messages they delivered.

  A steer request is reserved under its client identity (session, device and
  client message ID) before the adapter is asked anything, so a retry with the
  same identity never reaches the harness a second time:

    * `dispatching`: the request may have been written to the adapter and no
      definite answer is known. A retry answers `steer_delivery_uncertain`.
    * `injected`: the adapter answered that it injected the message and the
      transcript record is not written yet. A retry writes it.
    * `recorded`: the message is in the transcript. A retry returns its receipt.

  A definite refusal releases the reservation, so the client may try again.

  A steered message is an ordinary user message. It does not start a turn, so
  the turn it joined cannot be found from `turns.messageId`; the transcript
  projection reads this table's `turnSeq` as the message's `turnSeq`.
  """

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @doc "The steer request that holds this client identity, or nil."
  @spec existing(DB.server(), map()) :: map() | nil
  def existing(db, input) do
    {:ok, request} = DB.transaction(db, &existing_in_txn(&1, input))
    request
  end

  @doc """
  Reserve a steer request under its client identity before it is dispatched.

  `{:existing, request}` when a steer already holds the identity, `:taken` when
  an ordinary post holds it (recorded, or queued as a wake), else `:reserved`.
  """
  @spec reserve(DB.server(), map()) :: :reserved | :taken | {:existing, map()}
  def reserve(db, input) do
    {:ok, result} =
      DB.transaction(db, fn txn ->
        case existing_in_txn(txn, input) do
          nil ->
            if post_holds_identity?(txn, input) do
              :taken
            else
              Txn.q(
                txn,
                """
                INSERT INTO steer_requests
                  (sessionKey, deviceId, clientMessageId, turnSeq, messageId, request, state,
                   createdAt)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'dispatching', ?7)
                """,
                [
                  input.session_key,
                  input.device_id,
                  input.client_message_id,
                  input.turn_seq,
                  input.id,
                  JSON.encode!(fingerprint(input)),
                  System.system_time(:millisecond)
                ]
              )

              :reserved
            end

          request ->
            {:existing, request}
        end
      end)

    result
  end

  @doc "Whether `request` is the same steer as the reserved `existing` one."
  @spec same_request?(map(), map()) :: boolean()
  def same_request?(existing, request),
    do:
      existing.turn_seq == request.turn_seq and
        existing.request == request |> fingerprint() |> JSON.encode!() |> JSON.decode!()

  @doc "Release a reservation the adapter definitely did not deliver."
  @spec release(DB.server(), map()) :: :ok
  def release(db, input), do: transition(db, input, "DELETE FROM steer_requests")

  @doc "Note that the adapter answered that it injected the reserved message."
  @spec mark_injected(DB.server(), map()) :: :ok
  def mark_injected(db, input),
    do: transition(db, input, "UPDATE steer_requests SET state = 'injected'")

  @doc """
  Mark the injected request recorded once its message `message_id` is in the
  transcript. The caller appends the message and queues its notice in the same
  transaction.
  """
  @spec mark_recorded_in_txn(Txn.t(), map(), String.t()) :: :ok
  def mark_recorded_in_txn(txn, input, message_id) do
    Txn.q(
      txn,
      """
      UPDATE steer_requests SET state = 'recorded'
      WHERE sessionKey = ?1 AND deviceId = ?2 AND clientMessageId = ?3
        AND state = 'injected' AND messageId = ?4
      """,
      [input.session_key, input.device_id, input.client_message_id, message_id]
    )

    :ok
  end

  @doc "Whether a steer request holds this client identity."
  @spec holds_identity_in_txn?(Txn.t(), String.t(), String.t(), String.t()) :: boolean()
  def holds_identity_in_txn?(txn, session_key, device_id, client_message_id) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM steer_requests
      WHERE sessionKey = ?1 AND deviceId = ?2 AND clientMessageId = ?3
      """,
      [session_key, device_id, client_message_id]
    ) != []
  end

  # Moves only a request still dispatching: a later answer cannot undo a record.
  defp transition(db, input, statement) do
    {:ok, _} =
      DB.transaction(db, fn txn ->
        Txn.q(
          txn,
          statement <>
            """
             WHERE sessionKey = ?1 AND deviceId = ?2 AND clientMessageId = ?3
              AND state = 'dispatching'
            """,
          [input.session_key, input.device_id, input.client_message_id]
        )
      end)

    :ok
  end

  defp existing_in_txn(txn, input) do
    case Txn.q(
           txn,
           """
           SELECT turnSeq, messageId, request, state FROM steer_requests
           WHERE sessionKey = ?1 AND deviceId = ?2 AND clientMessageId = ?3
           """,
           [input.session_key, input.device_id, input.client_message_id]
         ) do
      [[turn_seq, message_id, request, state]] ->
        %{
          turn_seq: turn_seq,
          message_id: message_id,
          request: JSON.decode!(request),
          state: state
        }

      [] ->
        nil
    end
  end

  # An ordinary post holds the identity once its message is recorded, and while
  # it waits in the queue as a wake carrying the same client identity.
  defp post_holds_identity?(txn, input) do
    args = [input.session_key, input.device_id, input.client_message_id]

    Txn.q(
      txn,
      "SELECT 1 FROM messages WHERE sessionKey = ?1 AND deviceId = ?2 AND clientMessageId = ?3",
      args
    ) != [] or
      Txn.q(
        txn,
        """
        SELECT 1 FROM wakes
        WHERE sourceClientIdentity IS NOT NULL
          AND json_extract(sourceClientIdentity,'$.targetSessionKey') = ?1
          AND json_extract(sourceClientIdentity,'$.deviceId') = ?2
          AND json_extract(sourceClientIdentity,'$.clientMessageId') = ?3
        """,
        args
      ) != []
  end

  # What makes two requests the same message: who sent it and what it carries.
  defp fingerprint(input) do
    %{
      "content" => input.content,
      "attachments" => input.attachments,
      "submitter" => input[:submitter],
      "sender" => input.sender
    }
  end
end
