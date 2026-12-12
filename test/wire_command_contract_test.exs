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
    # An existing command stays lenient until it is explicitly switched.
    assert command.strict == false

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
          {&put_in(&1, command ++ ["surface"], "server-only"), "server-only command has no CLI"},
          {&put_in(&1, command ++ ["strict"], "yes"), "example-verb.strict: expected a boolean"}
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
        test_case
        |> Map.get("sets", [])
        |> Enum.reduce(base, fn %{"path" => path, "value" => value}, document ->
          put_in(document, path, value)
        end)

      assert match?({:ok, _}, parse(document)) == accepted, name
    end
  end

  test "strict defaults to false and is read when given" do
    assert {:ok, %{"example-verb" => %{strict: false}}} = parse(@valid)

    assert {:ok, %{"example-verb" => %{strict: true}}} =
             parse(put_in(@valid, ["commands", "example-verb", "strict"], true))
  end

  test "the router takes its entries for described commands from the description" do
    strict =
      @valid
      |> put_in(["commands", "example-verb", "strict"], true)
      |> put_in(["commands", "marker-verb"], %{
        "surface" => "server-only",
        "callers" => ["device", "organization"],
        "target" => %{"kinds" => ["userId", "role", "sessionKey"], "required" => false},
        "effects" => ["fixture"],
        "params" => %{"markerId" => %{"type" => "string", "required" => true}}
      })

    assert {:ok, commands} = parse(strict)

    assert CommandContract.router_entries(commands) ==
             {:ok,
              %{
                verbs: ["example-verb", "marker-verb"],
                agent_verbs: ["example-verb"],
                read_marker_verbs: ["marker-verb"],
                non_target_verbs: ["example-verb"],
                strict_verbs: ["example-verb"],
                param_keys: %{
                  "example-verb" => [:all, :at, :reviews, :subject, :work_item_id],
                  "marker-verb" => [:marker_id]
                },
                param_aliases: %{"example-verb" => %{reviews: :reviews_assignment_id}},
                substrate_only_params: %{"example-verb" => [:turn_seq]}
              }}
  end

  test "the packaged description gives the router harklight-retry's entries" do
    assert {:ok, entries} = CommandContract.router_entries()
    assert "harklight-retry" in entries.agent_verbs
    assert "harklight-retry" in entries.non_target_verbs
    refute "harklight-retry" in entries.strict_verbs
    assert entries.param_keys["harklight-retry"] == [:account, :all, :handle, :message_id]
  end

  test "a described verb's router entries come only from the description" do
    assert {:ok, commands} = parse(@valid)
    assert {:ok, entries} = CommandContract.router_entries(commands)

    # A stale hand entry for the described verb is dropped, not merged.
    assert CommandContract.override(~w(example-verb other-verb), entries, :agent_verbs) ==
             ~w(other-verb example-verb)

    assert CommandContract.override(~w(example-verb other-verb), entries, :read_marker_verbs) ==
             ~w(other-verb)

    hand = %{
      "example-verb" => [:stale_param],
      "other-verb" => [:kept]
    }

    assert CommandContract.override(hand, entries, :param_keys) == %{
             "example-verb" => [:all, :at, :reviews, :subject, :work_item_id],
             "other-verb" => [:kept]
           }

    assert CommandContract.override(hand, entries, :substrate_only_params) == %{
             "example-verb" => [:turn_seq],
             "other-verb" => [:kept]
           }

    without_aliases =
      put_in(@valid, ["commands", "example-verb", "params", "reviews"], %{"type" => "string"})

    assert {:ok, commands} = parse(without_aliases)
    assert {:ok, entries} = CommandContract.router_entries(commands)

    assert CommandContract.override(
             %{"example-verb" => %{stale: :alias}, "other-verb" => %{kept: :alias}},
             entries,
             :param_aliases
           ) == %{"other-verb" => %{kept: :alias}}
  end

  test "a shape the router cannot enforce yet is refused" do
    for {change, reason} <- [
          {&put_in(&1, ["commands", "example-verb", "callers"], ["session"]),
           "the router admits session and organization, or organization and device"},
          {&put_in(&1, ["commands", "example-verb", "target"], %{
             "kinds" => ["sessionKey", "role", "userId"],
             "required" => true
           }), "the router enforces a typed target only as"},
          {&put_in(&1, ["commands", "example-verb", "target"], %{
             "kinds" => ["sessionKey"],
             "required" => false
           }), "the router enforces a typed target only as"}
        ] do
      assert {:ok, commands} = parse(change.(@valid))
      assert {:error, message} = CommandContract.router_entries(commands)
      assert message =~ "example-verb: " <> reason
    end
  end

  test "a document that is not JSON is refused" do
    assert {:error, "not JSON" <> _} = CommandContract.parse("{")
  end

  defp parse(document), do: document |> JSON.encode!() |> CommandContract.parse()

  defp pop(document, path), do: elem(pop_in(document, path), 1)
end
