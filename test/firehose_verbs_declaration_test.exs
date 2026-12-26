defmodule Tightbeam.Firehose.VerbsDeclarationTest do
  use ExUnit.Case, async: true

  alias Tightbeam.StateResourceContract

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
