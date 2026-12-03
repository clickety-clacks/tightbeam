defmodule Tightbeam.StateResourceContractTest do
  use ExUnit.Case, async: true

  alias Tightbeam.StateResourceContract

  # The hand-kept lists the declaration replaced, exactly as they were.
  @replaced_d1_resources %{
    config: %{resource: "config", route: "config.collection", filters: ~w(key), order: ~w(key)},
    host_environment: %{
      resource: "host environment",
      route: "host_environment.collection",
      filters: ~w(host harness name),
      order: ~w(host harness name)
    },
    hosts: %{resource: "hosts", route: "hosts.collection", filters: ~w(host), order: ~w(host)},
    users: %{
      resource: "users",
      route: "users.collection",
      filters: ~w(userId),
      order: ~w(userId)
    },
    identity: %{
      resource: "identity",
      route: "identity.collection",
      filters: ~w(name state),
      order: ~w(name)
    },
    kungfu: %{
      resource: "kungfu",
      route: "kungfu.collection",
      filters: ~w(status rootArchetype),
      order: ~w(name)
    }
  }

  @replaced_item_resource_aliases %{
    "work-items" => "work items",
    "decision-requests" => "decision requests",
    "read-markers" => "read markers",
    "messages" => "transcript messages",
    "turn-events" => "turn events",
    "condition-facts" => "condition facts",
    "critical-state" => "critical state"
  }

  @replaced_d1_visible_keys [:config, :host_environment, :hosts, :users, :identity, :kungfu]

  test "the derived D1 catalog equals the list it replaced" do
    assert StateResourceContract.d1_resources() == @replaced_d1_resources

    for {key, spec} <- @replaced_d1_resources do
      assert Tightbeam.D1Read.spec(key) == spec
      assert Tightbeam.D1Read.visible?(key, false)
    end

    assert Enum.sort(Map.keys(StateResourceContract.d1_resources())) ==
             Enum.sort(@replaced_d1_visible_keys)

    refute Tightbeam.D1Read.visible?(:work_items, false)
  end

  test "the derived alias table equals the list it replaced" do
    assert StateResourceContract.item_resource_aliases() == @replaced_item_resource_aliases
  end

  @valid %{
    "version" => 1,
    "resources" => %{
      "work-items" => %{"itemName" => "work items", "aliases" => ["work-items"]},
      "host environment" => %{
        "itemName" => "host environment",
        "d1Read" => %{
          "key" => "host_environment",
          "route" => "host_environment.collection",
          "filters" => ["host", "harness"],
          "order" => ["host"]
        }
      }
    }
  }

  test "a valid declaration derives both lists" do
    assert {:ok, resources} = parse(@valid)

    assert StateResourceContract.d1_resources(resources) == %{
             host_environment: %{
               resource: "host environment",
               route: "host_environment.collection",
               filters: ["host", "harness"],
               order: ["host"]
             }
           }

    assert StateResourceContract.item_resource_aliases(resources) == %{
             "work-items" => "work items"
           }
  end

  test "anything the reader does not understand is refused and named" do
    work_items = ["resources", "work-items"]
    d1 = ["resources", "host environment", "d1Read"]

    for {change, reason} <- [
          {&Map.put(&1, "version", 2), "unsupported version 2"},
          {&Map.put(&1, "extra", 1), "document: unknown field(s) extra"},
          {&put_in(&1, work_items ++ ["table"], "x"), "work-items: unknown field(s) table"},
          {&update_in(&1, work_items, fn spec -> Map.delete(spec, "itemName") end),
           "work-items: missing field(s) itemName"},
          {&put_in(&1, ["resources", "Work_Items"], %{"itemName" => "x"}), "not a resource name"},
          {&put_in(&1, work_items ++ ["itemName"], "work  items"), "not a resource name"},
          {&put_in(&1, work_items ++ ["aliases"], ["work-items", "work-items"]),
           "repeated value"},
          {&put_in(&1, ["resources", "other"], %{
             "itemName" => "other",
             "aliases" => ["work-items"]
           }), ~s(["work-items"] used as an alias more than once)},
          {&put_in(&1, work_items ++ ["aliases"], ["host environment"]),
           ~s(alias "host environment" is another resource's itemName)},
          {&put_in(&1, d1 ++ ["key"], "Host-Env"), "d1Read.key: expected an underscored name"},
          {&put_in(&1, d1 ++ ["route"], "collection"), "d1Read.route: expected a dotted name"},
          {&put_in(&1, d1 ++ ["filters"], ["host_name"]), "not a lowerCamelCase field"},
          {&update_in(&1, d1, fn spec -> Map.delete(spec, "order") end),
           "missing field(s) order"},
          {&put_in(&1, ["resources", "other"], %{
             "itemName" => "other",
             "d1Read" => %{
               "key" => "host_environment",
               "route" => "other.collection",
               "filters" => [],
               "order" => ["host"]
             }
           }), "[:host_environment] used as a d1Read key more than once"}
        ] do
      assert {:error, message} = parse(change.(@valid))
      assert message =~ reason
    end

    assert {:error, "not JSON" <> _} = StateResourceContract.parse("{")
  end

  test "a D1 collection must name at least one cursor field; its filters may be empty" do
    d1 = ["resources", "host environment", "d1Read"]

    assert {:error, message} = parse(put_in(@valid, d1 ++ ["order"], []))
    assert message =~ "host environment.d1Read.order: name at least one cursor field"

    assert {:ok, resources} = parse(put_in(@valid, d1 ++ ["filters"], []))
    assert StateResourceContract.d1_resources(resources).host_environment.filters == []
  end

  test "aliases and their targets are checked against every read-model item name" do
    canonical = ["work items", "sessions", "host environment"]
    assert {:ok, resources} = parse(@valid)
    assert StateResourceContract.check_item_names(resources, canonical) == :ok

    # sessions has no entry in the declaration, but is a read-model item name.
    assert {:ok, resources} =
             parse(put_in(@valid, ["resources", "work-items", "aliases"], ["sessions"]))

    assert {:error, message} = StateResourceContract.check_item_names(resources, canonical)
    assert message =~ ~s(work-items: alias "sessions" is itself a read-model item name)

    # An alias whose target the read model does not have.
    assert {:ok, resources} =
             parse(put_in(@valid, ["resources", "work-items", "itemName"], "work things"))

    assert {:error, message} = StateResourceContract.check_item_names(resources, canonical)
    assert message =~ ~s(work-items: itemName "work things" is not a read-model item name)
  end

  defp parse(document), do: document |> JSON.encode!() |> StateResourceContract.parse()
end
