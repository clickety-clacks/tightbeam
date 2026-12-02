defmodule Tightbeam.Wire.CommandContractTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Wire.CommandContract

  @valid %{
    "version" => 1,
    "commands" => %{
      "example-verb" => %{
        "surface" => "cli",
        "callers" => ["session", "organization"],
        "target" => "none",
        "effects" => [],
        "params" => %{
          "workItemId" => %{"type" => "string"},
          "reviews" => %{"type" => "string", "handler" => "reviews_assignment_id"},
          "at" => %{"type" => "integer", "required" => true},
          "subject" => %{"type" => "string", "positional" => 1},
          "turnSeq" => %{"type" => "integer", "substrateOnly" => true},
          "all" => %{"type" => "boolean", "flag" => "every"}
        },
        "exactlyOne" => [["workItemId", "all"]]
      }
    }
  }

  test "the packaged description parses and describes harklight-retry" do
    assert {:ok, command} = CommandContract.fetch("harklight-retry")
    assert command.surface == :cli
    assert command.callers == [:session, :organization]
    assert command.target == :none
    assert command.effects == []
    assert command.exactly_one == [["all", "messageId", "handle"]]

    assert %{
             "all" => %{type: :boolean, flag: "all", handler: :all},
             "messageId" => %{type: :string, flag: "message", handler: :message_id},
             "handle" => %{type: :string, flag: "session", handler: :handle}
           } = command.params
  end

  test "a parameter's defaults come from its wire name" do
    assert {:ok, %{"example-verb" => command}} = parse(@valid)

    assert %{
             flag: "work-item-id",
             handler: :work_item_id,
             required: false,
             substrate_only: false,
             positional: nil
           } = command.params["workItemId"]

    assert %{flag: nil, positional: 1} = command.params["subject"]
    assert %{flag: nil, substrate_only: true, handler: :turn_seq} = command.params["turnSeq"]
    assert %{handler: :reviews_assignment_id, flag: "reviews"} = command.params["reviews"]
    assert %{required: true, type: :integer} = command.params["at"]
    assert %{flag: "every", type: :boolean} = command.params["all"]
  end

  test "a typed target names its kinds and whether it is required" do
    document =
      put_in(@valid, ["commands", "example-verb", "target"], %{
        "kinds" => ["sessionKey", "role"],
        "required" => true
      })

    assert {:ok, %{"example-verb" => %{target: %{kinds: ["sessionKey", "role"], required: true}}}} =
             parse(document)
  end

  test "anything the reader does not understand is refused and named" do
    command = ["commands", "example-verb"]
    params = command ++ ["params"]

    for {change, reason} <- [
          {&Map.put(&1, "version", 2), "unsupported version 2"},
          {&Map.put(&1, "extra", true), "document: unknown field(s) extra"},
          {&put_in(&1, command ++ ["owner"], "x"), "example-verb: unknown field(s) owner"},
          {&pop(&1, command ++ ["effects"]), "example-verb: missing field(s) effects"},
          {&put_in(&1, command ++ ["surface"], "web"), "example-verb.surface"},
          {&put_in(&1, command ++ ["callers"], ["anyone"]), "example-verb.callers"},
          {&put_in(&1, command ++ ["callers"], []), "example-verb.callers"},
          {&put_in(&1, command ++ ["target"], %{"kinds" => ["host"], "required" => false}),
           "example-verb.target"},
          {&put_in(&1, params ++ ["at", "type"], "time"), "example-verb.params.at.type"},
          {&put_in(&1, params ++ ["at", "default"], 0),
           "example-verb.params.at: unknown field(s) default"},
          {&put_in(&1, params ++ ["Bad_name"], %{"type" => "string"}), "lowerCamelCase"},
          {&put_in(&1, params ++ ["all", "flag"], "work-item-id"),
           "flag \"work-item-id\" is used twice"},
          {&put_in(&1, params ++ ["subject", "flag"], "subject"),
           "flag and positional are exclusive"},
          {&put_in(&1, params ++ ["turnSeq", "flag"], "turn-seq"), "substrate-only"},
          {&put_in(&1, command ++ ["exactlyOne"], [["workItemId", "missing"]]),
           "undeclared parameter"},
          {&put_in(&1, command ++ ["exactlyOne"], [["workItemId", "at"]]),
           "optional caller parameters"},
          {&put_in(&1, command ++ ["surface"], "server-only"), "server-only command has no CLI"}
        ] do
      assert {:error, message} = parse(change.(@valid))
      assert message =~ reason
    end
  end

  # The CLI reader runs the same cases (cli/src/command_contract.rs), so the two
  # readers accept exactly the same documents.
  test "the shared reader cases are accepted or refused as recorded" do
    %{"base" => base, "cases" => cases} =
      Path.expand("fixtures/wire_commands_reader_cases.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()

    for %{"case" => name, "accepted" => accepted} = test_case <- cases do
      document =
        case test_case do
          %{"set" => path, "value" => value} -> put_in(base, path, value)
          _ -> base
        end

      assert match?({:ok, _}, parse(document)) == accepted, name
    end
  end

  test "a document that is not JSON is refused" do
    assert {:error, "not JSON" <> _} = CommandContract.parse("{")
  end

  defp parse(document), do: document |> JSON.encode!() |> CommandContract.parse()

  defp pop(document, path), do: elem(pop_in(document, path), 1)
end
