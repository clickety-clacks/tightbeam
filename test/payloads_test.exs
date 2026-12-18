defmodule Tightbeam.Wire.PayloadsTest do
  use ExUnit.Case, async: true
  alias Tightbeam.Model

  alias Tightbeam.Wire.Payloads

  test "stream payload keeps its keys and provenance" do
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
  end
end
