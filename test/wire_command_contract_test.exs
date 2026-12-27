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

  defp parse(document), do: document |> JSON.encode!() |> CommandContract.parse()

  defp pop(document, path), do: elem(pop_in(document, path), 1)
end
