defmodule Tightbeam.Wire.PayloadsTest do
  use ExUnit.Case, async: true
  alias Tightbeam.Model

  alias Tightbeam.Wire.Payloads

  test "server message includes only non-nil conditional keys" do
    base = %{
      seq: 1,
      id: "m1",
      session_key: "s1",
      role: "user",
      content: "hi",
      timestamp: 1000,
      sender: nil,
      device_id: "dev-1",
      client_message_id: "client-1",
      reply_to_message_id: nil,
      reply_to_client_message_id: nil,
      llm_visible_message_id: "client-1",
      attachments: [],
      attention_tier: 0,
      message_type: nil,
      marker: nil
    }

    user = Payloads.server_message(base)
    assert user["streaming"] == false
    assert user["deviceId"] == "dev-1"
    assert user["clientMessageId"] == "client-1"
    refute Map.has_key?(user, "sender")
    refute Map.has_key?(user, "replyToMessageId")
    refute Map.has_key?(user, "messageType")
    refute Map.has_key?(user, "marker")

    assistant =
      Payloads.server_message(%{
        base
        | role: "assistant",
          sender: "tightbeam",
          device_id: nil,
          client_message_id: nil,
          reply_to_message_id: "m1",
          reply_to_client_message_id: "client-1",
          message_type: "assistant"
      })

    assert assistant["sender"] == "tightbeam"
    assert assistant["replyToMessageId"] == "m1"
    assert assistant["replyToClientMessageId"] == "client-1"
    assert assistant["messageType"] == "assistant"
    refute Map.has_key?(assistant, "deviceId")

    marker =
      Payloads.server_message(%{
        base
        | role: "assistant",
          sender: "process:tightbeam",
          device_id: nil,
          client_message_id: nil,
          message_type: "marker",
          marker: %{kind: "harness-switch", from: "claude", to: "codex"}
      })

    assert marker["type"] == "message"
    assert marker["messageType"] == "marker"

    assert marker["marker"] == %{
             "kind" => "harness-switch",
             "from" => "claude",
             "to" => "codex"
           }

    future = Payloads.server_message(%{base | message_type: "future-class"})
    assert future["messageType"] == "future-class"
  end

  test "stream builders preserve exact wrapper shapes" do
    session = %{
      session_key: "s1",
      display_name: "Main",
      kind: "main",
      order_index: 0,
      is_built_in: true,
      adopted: true,
      owner_user_id: "carla",
      origin: "user:carla",
      spawned_by: "agent:main:clawline:carla:main",
      handle: nil,
      archetype: "default",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable"),
      thinking_level: nil,
      state: "active",
      created_at: 1,
      updated_at: 2
    }

    existing_keys = %{
      "sessionKey" => "s1",
      "displayName" => "Main",
      "kind" => "main",
      "orderIndex" => 0,
      "isBuiltIn" => true,
      "createdAt" => 1,
      "updatedAt" => 2,
      "adopted" => true,
      "startedBy" => "user",
      "topologyParent" => nil
    }

    stream = Payloads.stream_session(session)

    assert stream ==
             Map.merge(existing_keys, %{
               "origin" => "user:carla",
               "spawnedBy" => "agent:main:clawline:carla:main"
             })

    # `origin` and `spawnedBy` drop out when absent; `startedBy` never does —
    # a client that has to handle a missing value has to invent a policy for it.
    stream_without_provenance =
      session
      |> Map.put(:origin, nil)
      |> Map.put(:spawned_by, nil)
      |> Payloads.stream_session()

    assert stream_without_provenance == %{existing_keys | "startedBy" => "substrate"}
    refute Map.has_key?(stream_without_provenance, "origin")
    refute Map.has_key?(stream_without_provenance, "spawnedBy")

    assert Payloads.stream_snapshot([stream]) == %{
             "type" => "stream_snapshot",
             "streams" => [stream]
           }

    assert Payloads.stream_created(stream) == %{"type" => "stream_created", "stream" => stream}
    assert Payloads.stream_updated(stream) == %{"type" => "stream_updated", "stream" => stream}
    assert Payloads.stream_deleted("s1") == %{"type" => "stream_deleted", "sessionKey" => "s1"}
  end
end
