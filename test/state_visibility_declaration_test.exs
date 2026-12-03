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

  test "an additional admin class is admitted and dispatched by the production module" do
    # Compile the production StateVisibility source under another name, with
    # its declaration read replaced by one that adds an admin class. Restoring
    # hand-written per-class dispatch makes the new class raise here.
    source = File.read!(Path.expand("../lib/tightbeam/state_visibility.ex", __DIR__))
    probe = :"Elixir.Tightbeam.StateVisibilityProbe#{System.unique_integer([:positive])}"

    declaration =
      StateResourceContract.admin_visibility()
      |> Map.put("host.renamed", :host_visible?)
      |> inspect()

    probe_source =
      source
      |> String.replace(
        "defmodule Tightbeam.StateVisibility do",
        "defmodule #{inspect(probe)} do"
      )
      |> String.replace("Tightbeam.StateResourceContract.admin_visibility()", declaration)

    refute probe_source == source
    [{^probe, _bytecode}] = Code.compile_string(probe_source, "state_visibility_probe.ex")

    on_exit(fn ->
      :code.purge(probe)
      :code.delete(probe)
    end)

    assert probe.visible?(nil, %{"class" => "host.renamed"}, "user_probe", false) ==
             Tightbeam.StateVisibility.host_visible?(false)

    assert probe.visible?(nil, %{"class" => "host.registered"}, "user_probe", false) ==
             Tightbeam.StateVisibility.host_visible?(false)
  end

  test "the admin dispatch is the replaced one, class by class" do
    assert StateResourceContract.admin_visibility() == %{
             "config.updated" => :config_visible?,
             "host_env.updated" => :host_environment_visible?,
             "host.registered" => :host_visible?,
             "user.added" => :user_visible?,
             "user.promoted" => :user_visible?,
             "user.demoted" => :user_visible?,
             "identity.updated" => :identity_visible?,
             "kungfu.updated" => :kungfu_visible?
           }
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
