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

  test "every fixed fact the catalog declares is the one rule validation finds" do
    declared = Map.merge(RuleFactCatalog.rule_fact_types(), RuleFactCatalog.memento_types())

    for {fact, type} <- declared do
      assert {fact, Rules.fact_type(fact)} == {fact, type}
    end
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

  test "a catalog derives each list from its families and tags" do
    facts = [
      Map.merge(@rule, %{
        "tags" => ["verdict"],
        "transition" => %{"kind" => "row", "domains" => ["work_item"], "binding" => "workItemId"}
      }),
      Map.merge(@rule, %{
        "path" => "turn.queued_count",
        "type" => "int",
        "provenance" => "row_commit",
        "domains" => ["queued_turn"]
      }),
      %{"path" => "work_item", "family" => "row_reaction"},
      %{"path" => "work_item.state", "family" => "reminder", "events" => ["work_item"]},
      %{"path" => "holder", "family" => "reminder", "events" => [], "tags" => ["people"]}
    ]

    assert {:ok, parsed} = parse(catalog(facts))

    assert RuleFactCatalog.rule_fact_types(parsed) == %{
             "work_item.state" => :string,
             "turn.queued_count" => :int
           }

    assert RuleFactCatalog.tagged("verdict", parsed) == ["work_item.state"]
    assert RuleFactCatalog.row_commit_domains(parsed) == %{"turn.queued_count" => ["queued_turn"]}

    assert RuleFactCatalog.transition_contracts(parsed) == %{
             "work_item.state" => %{kind: :row, domains: ["work_item"], binding: "workItemId"}
           }

    assert RuleFactCatalog.row_reaction_roots(parsed) == ["work_item"]
    assert RuleFactCatalog.reminder_facts("work_item", parsed) == ["work_item.state"]
    assert RuleFactCatalog.reminder_tagged("people", parsed) == ["holder"]
  end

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

  test "work-item and assignment state facts supply row capture mappings" do
    assert RuleFactCatalog.capture_descriptors() == [
             {"assignment.state",
              %{
                table: "assignments",
                key_parts: ["id"],
                before: "state",
                after: "state",
                private_value: "plain"
              }},
             {"work_item.state",
              %{
                table: "work_items",
                key_parts: ["id"],
                before: "state",
                after: "state",
                private_value: "plain"
              }}
           ]

    descriptor =
      @rule
      |> Map.put("capture", %{
        "table" => "work_items",
        "keyParts" => ["id"],
        "before" => %{"column" => "state", "type" => "bool"},
        "after" => %{"column" => "state", "type" => "string"},
        "privateValue" => "plain"
      })

    assert {:error, message} = parse(catalog([descriptor]))
    assert message =~ "capture.before.type"
  end

  defp parse(document), do: document |> JSON.encode!() |> RuleFactCatalog.parse()
end
