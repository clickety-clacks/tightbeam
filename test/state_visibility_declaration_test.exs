defmodule Tightbeam.StateVisibilityDeclarationTest do
  use ExUnit.Case, async: true

  alias Tightbeam.StateResourceContract

  # The hand-kept lists the declaration replaced, exactly as they were. Both
  # are only used with `in`, so their order never mattered.
  @replaced_admin_classes ~w(config.updated host_env.updated host.registered user.added user.promoted user.demoted identity.updated kungfu.updated)
  @replaced_decision_request_classes ~w(
    decision_request.opened decision_request.updated decision_request.answered
    decision_request.returned decision_request.ruled decision_request.consumed
    decision_request.withdrawn decision_request.superseded
  )

  test "the derived admin classes equal the list they replaced" do
    assert StateResourceContract.admin_classes() == Enum.sort(@replaced_admin_classes)
  end

  test "the derived decision request classes equal the list they replaced" do
    assert StateResourceContract.resource_classes("decision requests") ==
             Enum.sort(@replaced_decision_request_classes)
  end

  test "an admin resource's classes reach a non-admin only through its predicate" do
    # Every admin predicate today answers true for a non-admin; a class that is
    # not an admin class and has no other grant is not delivered.
    for class <- @replaced_admin_classes do
      assert Tightbeam.StateVisibility.visible?(nil, %{"class" => class}, "user_probe", false)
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
    assert StateResourceContract.resource_classes("roles", resources) == ["role.created"]
  end

  test "an admin declaration the reader does not understand is refused and named" do
    for {change, reason} <- [
          {&put_in(&1, ["resources", "hosts", "admin"], false),
           "hosts.admin: expected true, or omit it"},
          {&put_in(&1, ["resources", "hosts", "admin"], nil),
           "hosts.admin: expected true, or omit it"},
          {&put_in(&1, ["resources", "plain"], %{"itemName" => "plain", "admin" => true}),
           "plain.admin: only a resource with classes has admin visibility"}
        ] do
      assert {:error, message} = parse(change.(@valid))
      assert message =~ reason
    end
  end

  defp parse(document), do: document |> JSON.encode!() |> StateResourceContract.parse()
end
