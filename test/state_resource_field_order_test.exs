defmodule Tightbeam.StateResourceFieldOrderTest do
  use ExUnit.Case, async: true

  alias Tightbeam.StateResourceContract

  test "every item name a reader uses is declared, and renaming one fails" do
    alias Tightbeam.StateResourceContract.ItemNameCheck

    declared = Map.keys(StateResourceContract.item_field_order())

    for reader <- [Tightbeam.StateResources, Tightbeam.Wire.Router] do
      names = reader.__item_names__()
      assert "work items" in names
      assert ItemNameCheck.check(names, declared) == :ok
    end

    for name <- [
          "condition facts",
          "roles",
          "provider accounts",
          "account serving",
          "account limits"
        ] do
      assert name in Tightbeam.StateResources.__item_names__()
    end

    # Renaming the work-items item in the declaration alone leaves the readers'
    # "work items" without a field order; the compile-time check refuses it.
    {:ok, packaged} =
      Path.expand("../priv/state_resources.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()
      |> put_in(["resources", "work-items", "itemName"], "work things")
      |> JSON.encode!()
      |> StateResourceContract.parse()

    renamed = Map.keys(StateResourceContract.item_field_order(packaged))

    for reader <- [Tightbeam.StateResources, Tightbeam.Wire.Router] do
      assert ItemNameCheck.check(reader.__item_names__(), renamed) ==
               {:error, ~s("work items" has no field order)}
    end

    # The account serializers name their item only through closed_projection/2.
    for {key, item} <- [
          {"provider accounts", "provider accounts"},
          {"account limits", "account limits"}
        ] do
      {:ok, packaged} =
        Path.expand("../priv/state_resources.json", __DIR__)
        |> File.read!()
        |> JSON.decode!()
        |> put_in(["resources", key, "itemName"], "renamed item")
        |> JSON.encode!()
        |> StateResourceContract.parse()

      renamed = Map.keys(StateResourceContract.item_field_order(packaged))

      assert ItemNameCheck.check(Tightbeam.StateResources.__item_names__(), renamed) ==
               {:error, ~s(#{inspect(item)} has no field order)}
    end
  end

  test "the condition-fact serializer emits exactly the declared fields" do
    row = %{
      "id" => 7,
      "ts" => 1,
      "kind" => "k",
      "scope" => "s",
      "origin" => "o",
      "rowVersion" => 7
    }

    assert Enum.sort(Map.keys(Tightbeam.StateResources.condition_fact(row))) ==
             Enum.sort(Map.fetch!(StateResourceContract.item_field_order(), "condition facts"))
  end

  @valid %{
    "version" => 1,
    "resources" => %{
      "hosts" => %{
        "itemName" => "hosts",
        "fields" => ["host", "rowVersion"],
        "wireCategories" => %{
          "strings" => ["host"],
          "integers" => ["rowVersion"],
          "booleans" => [],
          "nullable" => []
        }
      }
    }
  }

  test "a declaration derives the field order and wire categories" do
    assert {:ok, resources} = parse(@valid)

    assert StateResourceContract.item_field_order(resources) == %{
             "hosts" => ["host", "rowVersion"]
           }

    assert StateResourceContract.item_wire_categories(resources) == %{
             "hosts" => %{strings: ["host"], integers: ["rowVersion"], booleans: [], nullable: []}
           }
  end

  test "a wire shape the reader does not understand is refused and named" do
    hosts = ["resources", "hosts"]
    categories = hosts ++ ["wireCategories"]

    for {change, reason} <- [
          {&update_in(&1, hosts, fn spec -> Map.delete(spec, "wireCategories") end),
           "hosts: fields without wireCategories"},
          {&update_in(&1, hosts, fn spec -> Map.delete(spec, "fields") end),
           "hosts: wireCategories without fields"},
          {&put_in(&1, hosts ++ ["fields"], []), "hosts.fields: name at least one"},
          {&put_in(&1, hosts ++ ["fields"], ["host", "host"]), "hosts.fields: repeated value"},
          {&put_in(&1, hosts ++ ["fields"], ["host_name"]), "not a lowerCamelCase field"},
          {&put_in(&1, categories ++ ["floats"], []), "unknown field(s) floats"},
          {&update_in(&1, categories, fn spec -> Map.delete(spec, "nullable") end),
           "missing field(s) nullable"},
          {&put_in(&1, categories ++ ["booleans"], ["host"]), "host has two types"}
        ] do
      assert {:error, message} = parse(change.(@valid))
      assert message =~ reason
    end
  end

  defp parse(document), do: document |> JSON.encode!() |> StateResourceContract.parse()
end
