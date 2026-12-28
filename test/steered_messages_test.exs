defmodule Tightbeam.SteeredMessagesTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Projection, SteeredMessages}

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)

    :ok =
      DB.execute(db, """
      INSERT INTO turns (sessionKey, messageId, origin, prompt, status, createdAt)
      VALUES ('agent:steered', 'm_first', 'user:u1', 'first', 'running', 1)
      """)

    {:ok, [[turn_seq]]} = DB.query(db, "SELECT seq FROM turns", [])

    request = %{
      id: "s_steered",
      session_key: "agent:steered",
      turn_seq: turn_seq,
      content: "use staging",
      attachments: [],
      submitter: %{"identity" => "u1", "displayName" => "U"},
      sender: "user:u1",
      device_id: "d1",
      client_message_id: "c1"
    }

    %{db: db, request: request}
  end

  test "a reservation holds the identity until a definite refusal releases it", ctx do
    assert :reserved = SteeredMessages.reserve(ctx.db, ctx.request)

    assert {:existing, %{state: "dispatching", message_id: "s_steered"} = prior} =
             SteeredMessages.reserve(ctx.db, %{ctx.request | id: "s_retry"})

    assert SteeredMessages.same_request?(prior, ctx.request)
    refute SteeredMessages.same_request?(prior, %{ctx.request | content: "use prod"})

    refute SteeredMessages.same_request?(prior, %{
             ctx.request
             | submitter: %{"identity" => "u2", "displayName" => "V"}
           })

    :ok = SteeredMessages.release(ctx.db, ctx.request)
    assert SteeredMessages.existing(ctx.db, ctx.request) == nil
    assert :reserved = SteeredMessages.reserve(ctx.db, ctx.request)
  end

  test "an injected request records once under its reserved id and keeps the identity", ctx do
    :reserved = SteeredMessages.reserve(ctx.db, ctx.request)
    :ok = SteeredMessages.mark_injected(ctx.db, ctx.request)

    # A late definite answer cannot free an identity the harness already took.
    :ok = SteeredMessages.release(ctx.db, ctx.request)
    assert %{state: "injected"} = SteeredMessages.existing(ctx.db, ctx.request)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               {:appended, message} =
                 Projection.append_in_txn(txn, %{
                   id: ctx.request.id,
                   session_key: ctx.request.session_key,
                   role: "user",
                   content: ctx.request.content,
                   device_id: ctx.request.device_id,
                   client_message_id: ctx.request.client_message_id
                 })

               SteeredMessages.mark_recorded_in_txn(txn, ctx.request, message.id)
             end)

    assert %{state: "recorded"} = SteeredMessages.existing(ctx.db, ctx.request)

    assert {:ok, [["use staging", "d1", "c1"]]} =
             DB.query(
               ctx.db,
               "SELECT content, deviceId, clientMessageId FROM messages WHERE id = 's_steered'",
               []
             )
  end

  test "an ordinary post cannot take a steer's identity, and a steer cannot take a post's",
       ctx do
    :reserved = SteeredMessages.reserve(ctx.db, ctx.request)

    post = %{
      session_key: "agent:steered",
      role: "user",
      content: "use staging",
      raw_content: "use staging",
      device_id: "d1",
      client_message_id: "c1"
    }

    assert {:ok, {:conflict, %{code: "client_message_conflict"}}} =
             DB.transaction(ctx.db, &Projection.prompt_message_result_in_txn(&1, post))

    other_post = post |> Map.delete(:raw_content) |> Map.put(:client_message_id, "c2")

    {:ok, {:appended, _}} =
      DB.transaction(ctx.db, &Projection.append_in_txn(&1, other_post))

    assert :taken =
             SteeredMessages.reserve(ctx.db, %{
               ctx.request
               | id: "s_other",
                 client_message_id: "c2"
             })
  end
end
