defmodule Tightbeam.Firehose.VerbsDeclarationTest do
  use ExUnit.Case, async: true

  alias Tightbeam.{Gateway, StateResourceContract, StateResources}
  alias Tightbeam.Wire.CommandContract

  # The hand-kept lists the declaration replaced, exactly as they were.
  @replaced_state_verbs %{
    "work-item-create" => {"work_item.created", &StateResources.work_item/1},
    "work-item-update" => {"work_item.updated", &StateResources.work_item/1},
    "work-item-icebox" => {"work_item.iceboxed", &StateResources.work_item/1},
    "work-item-reopen" => {"work_item.reopened", &StateResources.work_item/1},
    "work-item-close" => {"work_item.closed", &StateResources.work_item/1},
    "work-item-fail" => {"work_item.failed", &StateResources.work_item/1},
    "assign" => {"assignment.opened", &StateResources.assignment/1},
    "dispatch" => {"assignment.opened", &StateResources.assignment/1},
    "revoke-assignment" => {"assignment.closed", &StateResources.assignment/1},
    "reopen-assignment" => {"assignment.reopened", &StateResources.assignment/1},
    "attest" => {"attest.filed", &StateResources.attest/1},
    "wake" => {"wake.scheduled", &StateResources.wake/1},
    "condition" => {"condition_fact.filed", &StateResources.condition_fact/1},
    "artifact-record" => {"artifact.recorded", &StateResources.artifact/1},
    "operator-ask" => {"decision_request.opened", &StateResources.decision_request/1},
    "operator-rule" => {"decision_request.ruled", &StateResources.decision_request/1},
    "operator-withdraw" => {"decision_request.withdrawn", &StateResources.decision_request/1},
    "approve-device" => {"device.approved", &StateResources.device/1},
    "deny-device" => {"device.denied", &StateResources.device/1},
    "revoke-device" => {"device.revoked", &StateResources.device/1},
    "role-create" => {"role.created", &StateResources.role/1},
    "role-bind" => {"role.bound", &StateResources.role/1},
    "role-rm" => {"role.removed", &StateResources.role/1},
    "spawn" => {"session.spawned", &StateResources.session/1},
    "add-user" => {"user.added", &StateResources.user/1},
    "read-marker-set" => {"read_marker.updated", &StateResources.read_marker/1},
    "read-marker-clear" => {"read_marker.updated", &StateResources.read_marker/1},
    "critical" => {"critical_lease.updated", &StateResources.critical_state/1}
  }

  @replaced_direct_state_classes ~w(message.created transition.recorded tool_call.started tool_call.ended wake.fired turn.started turn.ended artifact.archived artifact.released decision_request.consumed decision_request.superseded decision_request.updated)

  test "the derived publishing verb table equals the one it replaced" do
    # The publisher captures each serializer name in StateResources.
    replaced =
      Map.new(@replaced_state_verbs, fn {verb, {class, serializer}} ->
        assert Function.info(serializer, :module) == {:module, StateResources}
        assert Function.info(serializer, :arity) == {:arity, 1}
        {:name, name} = Function.info(serializer, :name)
        {verb, {class, name}}
      end)

    verbs = StateResourceContract.state_verbs()
    assert Enum.sort(Map.keys(verbs)) == Enum.sort(Map.keys(replaced))

    for {verb, entry} <- replaced do
      assert {verb, verbs[verb]} == {verb, entry}
    end

    assert verbs == replaced
  end

  test "the derived direct classes equal the ones they replaced" do
    # Gateway.emitted_state_classes/1 sorts and deduplicates them, so their
    # order never mattered.
    assert StateResourceContract.direct_state_classes() ==
             Enum.sort(@replaced_direct_state_classes)

    emitted = Gateway.emitted_state_classes(%{})
    assert emitted == Enum.sort(@replaced_direct_state_classes)
  end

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
