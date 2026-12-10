defmodule Tightbeam.Firehose.VerbsDeclarationTest do
  use ExUnit.Case, async: true

  alias Tightbeam.{Gateway, StateResourceContract, StateResources}
  alias Tightbeam.Wire.CommandContract

  test "every publishing verb is a dispatch verb whose declared effects include its class" do
    effects = Gateway.handler_effects(%{db: nil})

    Code.ensure_loaded!(StateResources)

    for {verb, {class, serializer}} <- StateResourceContract.state_verbs() do
      assert Map.has_key?(effects, verb), "#{verb} is not a dispatch verb"
      assert class in effects[verb], "#{verb}: its handler does not declare #{class}"
      assert function_exported?(StateResources, serializer, 1)
    end
  end

  test "a command effect must name a declared change-stream class" do
    assert StateResourceContract.check_effects(CommandContract.commands()) == :ok

    assert StateResourceContract.check_effects(%{"probe" => %{effects: ["work_item.created"]}}) ==
             :ok

    assert StateResourceContract.check_effects(%{"probe" => %{effects: ["work_item.renamed"]}}) ==
             {:error, ~s(probe: effect "work_item.renamed" is not a declared change-stream class)}
  end

  @valid %{
    "version" => 1,
    "resources" => %{
      "roles" => %{
        "itemName" => "roles",
        "serializer" => "role",
        "primaryRefs" => ["role"],
        "classes" => %{
          "role.created" => %{"op" => "upsert", "verbs" => ["role-create"]},
          "role.bound" => %{"op" => "upsert", "verbs" => ["role-bind", "role-rebind"]},
          "role.removed" => %{"op" => "delete", "direct" => true}
        }
      }
    }
  }

  test "a declaration derives the verb table and direct classes" do
    assert {:ok, resources} = parse(@valid)

    assert StateResourceContract.state_verbs(resources) == %{
             "role-create" => {"role.created", :role},
             "role-bind" => {"role.bound", :role},
             "role-rebind" => {"role.bound", :role}
           }

    assert StateResourceContract.direct_state_classes(resources) == ["role.removed"]
  end

  test "a verb or direct declaration the reader does not understand is refused and named" do
    classes = ["resources", "roles", "classes"]

    for {change, reason} <- [
          {&put_in(&1, classes ++ ["role.removed", "verbs"], ["role-create"]),
           ~s(["role-create"] used as a publishing verb more than once)},
          {&put_in(&1, classes ++ ["role.created", "verbs"], ["Role Create"]),
           ~s("Role Create" is not a dispatch verb name)},
          {&put_in(&1, classes ++ ["role.created", "verbs"], ["role-create", "role-create"]),
           "role.created.verbs: repeated value"},
          {&put_in(&1, classes ++ ["role.removed", "direct"], false),
           "role.removed.direct: expected true, or omit it"},
          {&put_in(&1, classes ++ ["role.removed", "direct"], nil),
           "role.removed.direct: expected true, or omit it"}
        ] do
      assert {:error, message} = parse(change.(@valid))
      assert message =~ reason
    end
  end

  defp parse(document), do: document |> JSON.encode!() |> StateResourceContract.parse()
end
