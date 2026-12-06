defmodule Tightbeam.RowReactionPolicyTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Rules

  test "the base seed elects unaltered organization work-item rails" do
    base =
      Path.join(System.tmp_dir!(), "work-item-election-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(base) end)
    assert :initialized = Tightbeam.Identity.init!(base)

    assert File.read!(Path.join([base, "identity", "rules/row-reaction-work-items.toml"])) ==
             File.read!(
               Path.join(:code.priv_dir(:tightbeam), "seed/rules/row-reaction-work-items.toml")
             )

    Rules.load!(base, Map.keys(Tightbeam.Gateway.handlers(%{db: :unused_election_database})))

    item = %{
      "id" => "wi_fixture",
      "state" => "open",
      "title" => "Election",
      "ownerUserId" => "owner",
      "deliveryOwnerSessionKey" => "delivery",
      "routingWakeId" => nil,
      "slateWakeId" => nil
    }

    event = %{
      "id" => "fixture-close",
      "org" => "owner",
      "kind" => "work_item_observation",
      "workItemId" => item["id"],
      "operation" => "assignment_closed",
      "at" => 10,
      "before" => %{"deliveredWakeId" => nil},
      "after" => item
    }

    facts = %{
      "work_item" => item,
      "open_assignment_count" => 0,
      "personal_session_key" => "personal",
      "sessions" => [
        %{"sessionKey" => "personal", "archetype" => "default", "state" => "active"},
        %{
          "sessionKey" => "delivery",
          "archetype" => "uncle-enzo.deliverator",
          "state" => "active"
        }
      ]
    }

    plans = Rules.reaction_plans(event, facts)
    assert length(plans) == 4
    selected = Enum.filter(plans, & &1.selected)

    assert [
             %{
               family: "r05-work-item",
               provenance: %{"bundle" => "substrate"},
               value: %{"session_key" => "delivery"}
             }
           ] = selected

    item = Map.put(item, "slateWakeId", "legacy-slate")

    withdrawal =
      event
      |> Map.put("id", "fixture-assign")
      |> Map.put("operation", "transition")
      |> Map.put("after", item)

    assert [%{family: "r05-work-item-withdraw", selected: true}] =
             Rules.reaction_plans(withdrawal, Map.put(facts, "work_item", item))
             |> Enum.filter(& &1.selected)
  end

  test "a settings-only reaction rail does not create a row action" do
    assert [] = Rules.reaction_plans(%{"kind" => "assignment"}, %{})
  end

  test "a frozen recipient is checked against the live audience when a conditional value becomes scalar" do
    previous = Application.get_env(:tightbeam, :subtree_rules)
    Application.put_env(:tightbeam, :subtree_rules, true)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :subtree_rules),
        else: Application.put_env(:tightbeam, :subtree_rules, previous)
    end)

    rail =
      Tightbeam.RowReactions.Plan.compile!(
        %{
          "name" => "conditional-audience",
          "family" => "conditional-audience",
          "archetypes" => ["other-agent"],
          "roles" => ["audience:*"],
          "events" => ["work_item_observation"],
          "when" => true,
          "effects" => [
            %{
              "slot" => "assignment",
              "kind" => "assign",
              "when" => true,
              "value" => %{
                "op" => "if",
                "args" => [
                  %{
                    "op" => "eq",
                    "args" => [%{"ref" => "facts.people.delivery_owner.session_key"}, "holder"]
                  },
                  %{
                    "target_role" => "reopen-handler",
                    "session_key" => "holder",
                    "work_item_id" => "wi_fixture",
                    "subject" => "conditional assignment"
                  },
                  "scalar"
                ]
              }
            }
          ]
        },
        %{"revision" => "fixture"},
        :substrate,
        []
      )

    event = %{
      "id" => "event",
      "org" => "owner",
      "kind" => "work_item_observation",
      "operation" => "reopened"
    }

    facts = %{
      "people" => %{"delivery_owner" => %{"session_key" => "new-owner"}},
      "scope_participant_archetypes" => [],
      "scope_subtree" => %{
        "participants" => [],
        "role_bindings" => %{
          "audience:assign" => "new-owner",
          "reopen-handler" => "holder"
        },
        "holder_archetypes" => %{"holder" => "default", "new-owner" => "default"}
      }
    }

    identity = ["owner", "conditional-audience", "event", "assignment"]

    assert [%{selected: true, value: "scalar"}] =
             Tightbeam.RowReactions.Plan.evaluate([rail], event, facts)

    assert [%{selected: false, value: "scalar"}] =
             Tightbeam.RowReactions.Plan.evaluate([rail], event, facts, %{identity => "holder"})
  end

  test "harness recovery defaults are seed-elected and limited to rate-limit-dead" do
    assert %{settings: settings, english: english, provenance: provenance} =
             Rules.reaction_policy("harness-health-recovery")

    assert settings["eligible_failure_classes"] == ["rate-limit-dead"]
    assert settings["interval_ms"] == 120_000
    assert settings["timeout_ms"] == 120_000
    assert settings["start"] == "schedule_one_cycle_for_eligible_open_hold"
    assert settings["withdraw"] == "withdraw_resolved_or_ineligible_cycle_at_delivery"
    assert settings["reschedule"] == "move_the_single_pending_cycle_in_place"
    assert settings["release"] == "resolve_only_after_all_constituent_routes_succeed"
    assert english =~ "Owning bundle: substrate base seed."
    assert english =~ "first cycle is due after two minutes"
    assert provenance["source"] == "rules/harness-health-recovery.toml"
  end

  test "the removed inactivity behavior has no compiled policy fallback" do
    empty =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-no-assignment-inactivity-#{System.unique_integer([:positive])}"
      )

    assert [] = Rules.load!(empty, [])
    assert is_nil(Rules.reaction_policy("assignment-inactivity"))
  end
end
