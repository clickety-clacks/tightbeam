defmodule Tightbeam.RuleFactCatalogTest do
  use ExUnit.Case, async: true

  alias Tightbeam.{RuleFactCatalog, Rules}

  # The hand-kept lists the catalog replaced, exactly as they were.
  @replaced_facts %{
    "caller.origin_class" => :string,
    "caller.user" => :string,
    "caller.is_admin" => :bool,
    "caller.roles" => {:list, :string},
    "caller.delivery_responsibility" => :string,
    "target.owner" => :string,
    "target.archetype" => :string,
    "target.host" => :string,
    "target.kind" => :string,
    "target.state" => :string,
    "target.delivery_responsibility" => :string,
    "spawn.archetype" => :string,
    "spawn.itemless_ephemeral_caller_qualified" => :bool,
    "org.live_sessions_owned_by_caller" => :int,
    "caller.verb_count_24h" => :int,
    "attest.kind" => :string,
    "call.file_effect_manifest.valid" => :bool,
    "assignment.verdicts" => {:list, :string},
    "assignment.is_producing_card" => :bool,
    "assignment.effect_kind" => :string,
    "assignment.declared_files_present" => :bool,
    "assignment.state" => :string,
    "assignment.outcome" => :string,
    "assignment.holder_noted_verdict_kinds" => {:list, :string},
    "assignment.independent_verdict_kinds" => {:list, :string},
    "assignment.qualifying_review_verdict_kinds" => {:list, :string},
    "assignment.qualifying_verification_verdict_kinds" => {:list, :string},
    "assignment.artifact_kinds" => {:list, :string},
    "assignment.holder_archetype" => :string,
    "assignment.caller_is_holder" => :bool,
    "work_item.is_bug" => :bool,
    "work_item.state" => :string,
    "work_item.has_topline" => :bool,
    "work_item.has_spec_ref" => :bool,
    "work_item.verdict_kinds" => {:list, :string},
    "work_item.reference_state" => :string,
    "work_item.has_delivery_owner" => :bool,
    "work_item.delivery_owner_ref" => :string,
    "work_item.delivery_owner_state" => :string,
    "assignment.review_verdict_count" => :int,
    "assignment.prior_completed_fix_count" => :int,
    "work_item.review_verdict_count" => :int,
    "work_item.changes_requested_count" => :int,
    "work_item.fourth_round_kind" => :string,
    "turn.queued_count" => :int,
    "turn.oldest_age_ms" => :int,
    "turn.caller_queued_count" => :int,
    "turn.backlogged" => :bool,
    "turn.backlog_episode_id" => :string,
    "turn.caller_threshold_seq" => :int,
    "session.working_without_open_assignment" => :bool,
    "session.unassigned_stretch_id" => :string,
    "assign.is_linked_review" => :bool,
    "assign.effect_kind" => :string,
    "assign.declared_files_overlap_open" => :bool,
    "assign.delegates_delivery" => :bool,
    "decision_request.status" => :string,
    "decision_request.addressed_principal" => :string,
    "artifact.present" => :bool,
    "artifact.content_sha256" => :string,
    "review.qualifying_verdict_kinds" => {:list, :string},
    "condition_fact.matches" => :bool,
    "condition_fact.kind" => :string,
    "wait.obligation_matches" => :bool,
    "wait.admitted" => :bool,
    "wait.after_turn_eligible" => :bool,
    "wait.coverage_valid" => :bool,
    "wait.continuation_state" => :string,
    "wait.recognized" => :bool,
    "wait.declaration_complete" => :bool,
    "wait.verification_accountable" => :bool,
    "wait.verification_state" => :string,
    "resolver.open" => :bool,
    "resolver.owed_by_other" => :bool,
    "wake.has_obligation" => :bool,
    "wake.registrant_is_holder" => :bool,
    "wake.registrant_is_ancestor" => :bool,
    "verifier.open" => :bool,
    "verifier.holder_is_other" => :bool
  }

  @replaced_verdict_facts ~w(
    assignment.verdicts
    assignment.independent_verdict_kinds
    assignment.qualifying_review_verdict_kinds
    assignment.qualifying_verification_verdict_kinds
    work_item.verdict_kinds
  )

  @replaced_linked_review_facts ~w(
    assignment.independent_verdict_kinds
    assignment.qualifying_review_verdict_kinds
  )

  @replaced_artifact_facts ~w(artifact.present artifact.content_sha256 review.qualifying_verdict_kinds)

  @replaced_archetype_facts MapSet.new([
                              "spawn.archetype",
                              "target.archetype",
                              "assignment.holder_archetype"
                            ])

  @replaced_predicate_transition_contracts %{
    "work_item.state" => %{kind: :row, domains: ["work_item"], binding: "workItemId"},
    "assignment.state" => %{kind: :row, domains: ["assignment"], binding: "assignmentId"},
    "assignment.outcome" => %{kind: :row, domains: ["assignment"], binding: "assignmentId"},
    "decision_request.status" => %{
      kind: :row,
      domains: ["decision_request"],
      binding: "decisionRequestId"
    },
    "artifact.present" => %{kind: :artifact, domains: ["artifact"], binding: "artifact"},
    "artifact.content_sha256" => %{
      kind: :artifact,
      domains: ["artifact"],
      binding: "artifact"
    },
    "review.qualifying_verdict_kinds" => %{
      kind: :artifact,
      domains: ["artifact", "attest"],
      binding: "artifact"
    },
    "condition_fact.matches" => %{kind: :condition_fact, domains: ["condition_fact"]}
  }

  @replaced_row_commit_fact_domains %{
    "condition_fact.kind" => ["condition_fact"],
    "decision_request.addressed_principal" => ["condition_fact"],
    "turn.queued_count" => ["queued_turn"],
    "turn.oldest_age_ms" => ["queued_turn"],
    "turn.caller_queued_count" => ["queued_turn"],
    "turn.backlogged" => ["queued_turn"],
    "turn.backlog_episode_id" => ["queued_turn"],
    "turn.caller_threshold_seq" => ["queued_turn"],
    "session.working_without_open_assignment" => ["running_turn"],
    "session.unassigned_stretch_id" => ["running_turn"],
    "work_item.fourth_round_kind" => ["assignment", "attest"],
    "work_item.changes_requested_count" => ["attest"],
    "work_item.review_verdict_count" => ["attest"],
    "assignment.review_verdict_count" => ["assignment", "attest"],
    "assignment.prior_completed_fix_count" => ["assignment"]
  }

  @replaced_fact_roots ~w(assignment assignment_owner_user_id assignments attests child
    configured_triage_deadline_ms coordination_parent current_opener delivery_owner
    hold open_assignment_count opener_responsibility parent_activity_at personal_session_key
    process_notification_recipient recovery_check request ruling_result_recipients
    scope_participant_archetypes scope_record_session_groups sessions terminal_sources
    wakes work_item work_item_followthrough_enabled work_item_slate_action_current work_item_supervision)

  @replaced_work_item_facts ~w(work_item.title work_item.state work_item.artifact_titles work_item.artifact_kinds)
  @replaced_assignment_facts ~w(assignment.effect_kind assignment.is_review assignment.notes assignment.verdicts) ++
                               @replaced_work_item_facts
  @replaced_list_facts ~w(assignment.notes assignment.verdicts work_item.artifact_titles work_item.artifact_kinds)
  @replaced_people_facts ~w(holder opener delivery_owner)

  test "the derived public facts and their types equal the map they replaced" do
    types = RuleFactCatalog.rule_fact_types()
    assert Enum.sort(Map.keys(types)) == Enum.sort(Map.keys(@replaced_facts))

    for {fact, type} <- @replaced_facts do
      assert {fact, types[fact]} == {fact, type}
      # The production lookup rule validation uses.
      assert Rules.fact_type(fact) == type
    end

    assert types == @replaced_facts
  end

  test "the derived fact subsets equal the ones they replaced, in order" do
    assert RuleFactCatalog.tagged("verdict") == @replaced_verdict_facts
    assert RuleFactCatalog.tagged("linked_review") == @replaced_linked_review_facts
    assert RuleFactCatalog.tagged("artifact") == @replaced_artifact_facts
    assert MapSet.new(RuleFactCatalog.tagged("archetype")) == @replaced_archetype_facts
  end

  # The compute_fact guard that read these from the wait context.
  @replaced_wait_context_guard ~w(wait.obligation_matches wait.admitted wait.after_turn_eligible
                      wait.coverage_valid wait.continuation_state wait.recognized
                      wait.declaration_complete wait.verification_accountable
                      wait.verification_state resolver.open resolver.owed_by_other)

  test "the derived wait-context facts equal the guard they replaced, in order" do
    assert RuleFactCatalog.sourced("wait_context") == @replaced_wait_context_guard
  end

  test "the derived row-commit domains and transition contracts equal the ones they replaced" do
    assert RuleFactCatalog.row_commit_domains() == @replaced_row_commit_fact_domains
    assert RuleFactCatalog.transition_contracts() == @replaced_predicate_transition_contracts
  end

  # The fixed names MementoFacts.type/1 matched clause by clause, and the fixed
  # selector properties its selector_type/2 clauses typed.
  @replaced_memento_types %{
    "call.comparison_value" => :string,
    "call.has_comparison_value" => :bool,
    "call.memento_names" => {:list, :string},
    "assignment.latest_linked_review.present" => :bool,
    "assignment.latest_linked_review.has_judgment_kind" => :bool,
    "assignment.latest_linked_review.judgment_kind" => :string,
    "assignment.latest_linked_review.independent" => :bool,
    "assignment.latest_holder_verdict.present" => :bool,
    "assignment.latest_holder_verdict.has_judgment_kind" => :bool,
    "assignment.latest_holder_verdict.judgment_kind" => :string
  }

  test "the fixed memento facts equal the clauses they replaced and resolve in production" do
    assert RuleFactCatalog.memento_types() == @replaced_memento_types

    for {fact, type} <- @replaced_memento_types do
      assert Tightbeam.MementoFacts.type(fact) == type
      assert Rules.fact_type(fact) == type
    end

    # A selector property that is not fixed and names no declaration has no type.
    assert Tightbeam.MementoFacts.type("assignment.latest_holder_verdict.independent") == nil
    assert Rules.fact_type("assignment.latest_holder_verdict.independent") == nil
  end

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

  test "the derived row-reaction roots equal the list they replaced, in order" do
    assert RuleFactCatalog.row_reaction_roots() == @replaced_fact_roots
  end

  test "the derived reminder vocabulary equals the lists it replaced, in order" do
    assert RuleFactCatalog.reminder_facts("work_item") == @replaced_work_item_facts
    assert RuleFactCatalog.reminder_facts("assignment") == @replaced_assignment_facts
    assert RuleFactCatalog.reminder_tagged("list") == @replaced_list_facts
    assert RuleFactCatalog.reminder_tagged("people") == @replaced_people_facts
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
