defmodule Tightbeam.RuleFactCatalogTest do
  use ExUnit.Case, async: true

  alias Tightbeam.{RuleFactCatalog, Rules}

  test "the memento provider is documented, and every memento fact names it" do
    assert %{"memento" => %{"patterns" => [_ | _]}} =
             Path.expand("../priv/rule_facts.json", __DIR__)
             |> File.read!()
             |> JSON.decode!()
             |> Map.fetch!("providers")

    for %{family: :memento} = fact <- RuleFactCatalog.facts(),
        do: assert(fact.provider == "memento")

    memento = %{
      "path" => "call.x_y",
      "family" => "memento",
      "type" => "bool",
      "provider" => "elsewhere"
    }

    assert {:error, message} = parse(catalog([memento]))
    assert message =~ "call.x_y: provider is not declared"
  end

  @rule %{
    "path" => "work_item.state",
    "family" => "rule",
    "eventKind" => "work_item",
    "type" => "string",
    "presence" => "when_available",
    "source" => "compute",
    "audience" => "work_item",
    "provenance" => "computed"
  }

  defp catalog(facts), do: %{"version" => 1, "facts" => facts}

  test "a descriptor the reader does not understand is refused and named" do
    for {facts, reason} <- [
          {[Map.put(@rule, "table", "work_items")], "unknown field(s) table"},
          {[Map.delete(@rule, "audience")], "missing field(s) audience"},
          {[Map.put(@rule, "type", "float")], ~s("float" is not a fact type)},
          {[Map.put(@rule, "presence", "sometimes")], "presence"},
          {[Map.put(@rule, "path", "Work.State")], "is not a fact path"},
          {[Map.put(@rule, "provenance", "row_commit")], "a row_commit fact names its domains"},
          {[Map.put(@rule, "domains", ["attest"])], "only a row_commit fact has domains"},
          {[Map.put(@rule, "tags", ["policy"])], ~s("policy" is not one of)},
          {[Map.put(@rule, "transition", %{"kind" => "edge", "domains" => []})],
           ~s("edge" is not a transition kind)},
          {[@rule, @rule], "declared more than once: rule work_item.state"},
          {[%{"path" => "x", "family" => "derived"}], ~s("derived" is not one of)},
          {[%{"path" => "Bad Root", "family" => "row_reaction"}], "is not a lowercase name"},
          {[%{"path" => "x.y", "family" => "reminder", "events" => ["turn"]}],
           ~s("turn" is not one of)}
        ] do
      assert {:error, message} = parse(catalog(facts))
      assert message =~ reason
    end

    assert {:error, "unsupported version 2"} = parse(%{"version" => 2, "facts" => []})
  end

  defp parse(document), do: document |> JSON.encode!() |> RuleFactCatalog.parse()
end
