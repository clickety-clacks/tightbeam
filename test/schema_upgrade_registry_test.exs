defmodule Tightbeam.SchemaUpgradeRegistryTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Schema
  alias Tightbeam.Schema.UpgradeRegistry

  test "registered transitions run from the declared predecessor in chain order" do
    first = step(:first, "v1", "v2")
    second = step(:second, "v2", "v3")

    assert Enum.map(UpgradeRegistry.order!([second, first], %{global: "v1"}), & &1.id) ==
             [:first, :second]
  end

  test "a registered domain rejects duplicate IDs, forks, gaps and cycles" do
    first = step(:first, "v1", "v2")

    for {message, second} <- [
          {~r/duplicate upgrade step ID/, step(:first, "v2", "v3")},
          {~r/fork in upgrade domain/, step(:second, "v1", "v3")},
          {~r/unreachable upgrade predecessor/, step(:second, "v3", "v4")},
          {~r/cycle in upgrade chain/, step(:second, "v2", "v1")}
        ] do
      assert_raise ArgumentError, message, fn ->
        UpgradeRegistry.order!([first, second], %{global: "v1"})
      end
    end
  end

  test "a named domain requires a condition or compatibility with the previous release" do
    global = step(:update, "v1", "v2")
    local = Map.put(global, :domain, :optional)

    assert_raise ArgumentError, ~r/qualifying named domain/, fn ->
      UpgradeRegistry.order!([local], %{optional: "v1"})
    end

    compatible =
      Map.merge(local, %{
        domain_reason: "Storage is independent of the global stamp.",
        previous_release: {:starts, "The previous release recognizes the objects."}
      })

    assert UpgradeRegistry.order!([compatible], %{optional: "v1"}) == [compatible]

    assert_raise ArgumentError, ~r/invalid registered upgrade step/, fn ->
      UpgradeRegistry.order!([Map.delete(global, :previous_release)], %{global: "v1"})
    end
  end

  test "an unconditional named domain needs each requirement on its own" do
    compatible =
      step(:companion, "v1", "v2")
      |> Map.merge(%{
        domain: :optional,
        domain_reason: "A companion table.",
        previous_release: {:starts, "The previous release ignores the new table."}
      })

    assert [%{id: :companion}] = UpgradeRegistry.order!([compatible], %{optional: "v1"})

    # Each declaration differs from the accepted one in exactly one requirement.
    for {message, refused} <- [
          {~r/qualifying named domain/, %{compatible | previous_release: :refuses_to_start}},
          {~r/requires a description/, %{compatible | domain_reason: " "}},
          {~r/qualifying named domain/, Map.delete(compatible, :domain_reason)}
        ] do
      assert_raise ArgumentError, message, fn ->
        UpgradeRegistry.order!([refused], %{optional: "v1"})
      end
    end
  end

  test "assembly rejects a registered global target already used by a legacy edge" do
    [current, previous | _] = Schema.guard_compatible_stamps()
    edge = step(:reuses_predecessor, current, previous)

    assert_raise ArgumentError, ~r/registered global target reuses legacy stamp/, fn ->
      UpgradeRegistry.assemble!(Schema.legacy_upgrade_edges(), [:upgrade], [edge])
    end
  end

  test "assembly rejects phases absent from boot dispatch" do
    [current | _] = Schema.guard_compatible_stamps()
    edge = %{step(:unhandled, current, "new-stamp") | phase: :misspelled}

    assert_raise ArgumentError, "upgrade phase :misspelled has no boot dispatch", fn ->
      UpgradeRegistry.assemble!(Schema.legacy_upgrade_edges(), [:upgrade], [edge])
    end
  end

  defp step(id, predecessor, target) do
    %{
      id: id,
      predecessor: predecessor,
      target: target,
      phase: :upgrade,
      transformation: :qualify_guard_stamp!,
      previous_release: :refuses_to_start
    }
  end
end
