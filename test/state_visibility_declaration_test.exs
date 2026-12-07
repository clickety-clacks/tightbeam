defmodule Tightbeam.StateVisibilityDeclarationTest do
  use ExUnit.Case, async: true

  alias Tightbeam.StateResourceContract

  test "every declared admin class is dispatched to its resource's predicate" do
    # The guard and the dispatch clauses are generated from the same map, so a
    # class added to an admin resource is admitted and dispatched together.
    visibility = StateResourceContract.admin_visibility()
    assert Enum.sort(Map.keys(visibility)) == StateResourceContract.admin_classes()

    for {class, predicate} <- visibility do
      expected = apply(Tightbeam.StateVisibility, predicate, [false])

      assert Tightbeam.StateVisibility.visible?(nil, %{"class" => class}, "user_probe", false) ==
               expected
    end
  end

  @valid %{
    "version" => 1,
    "resources" => %{
      "hosts" => %{
        "itemName" => "hosts",
        "admin" => true,
        "serializer" => "host",
        "primaryRefs" => ["host"],
        "rebuild" => %{
          "query" => "query_host",
          "visibility" => "host_visible?",
          "versionSource" => "admin_projection_versions"
        },
        "classes" => %{
          "host.registered" => %{"op" => "upsert"},
          "host.renamed" => %{"op" => "upsert"}
        }
      },
      "roles" => %{
        "itemName" => "roles",
        "serializer" => "role",
        "primaryRefs" => ["role"],
        "classes" => %{"role.created" => %{"op" => "upsert"}}
      }
    }
  }

  test "a declaration derives the admin classes and each resource's classes" do
    assert {:ok, resources} = parse(@valid)
    assert StateResourceContract.admin_classes(resources) == ["host.registered", "host.renamed"]

    # An additional admin class is dispatched to its resource's predicate.
    assert StateResourceContract.admin_visibility(resources) == %{
             "host.registered" => :host_visible?,
             "host.renamed" => :host_visible?
           }

    assert StateResourceContract.resource_classes("roles", resources) == ["role.created"]
  end

  test "an admin declaration the reader does not understand is refused and named" do
    for {change, reason} <- [
          {&put_in(&1, ["resources", "hosts", "admin"], false),
           "hosts.admin: expected true, or omit it"},
          {&put_in(&1, ["resources", "hosts", "admin"], nil),
           "hosts.admin: expected true, or omit it"},
          {&put_in(&1, ["resources", "plain"], %{"itemName" => "plain", "admin" => true}),
           "plain.admin: only a resource with classes has admin visibility"},
          {&update_in(&1, ["resources", "hosts"], fn spec -> Map.delete(spec, "rebuild") end),
           "hosts.admin: host.registered, host.renamed has no rebuild visibility"}
        ] do
      assert {:error, message} = parse(change.(@valid))
      assert message =~ reason
    end
  end

  defp parse(document), do: document |> JSON.encode!() |> StateResourceContract.parse()
end
