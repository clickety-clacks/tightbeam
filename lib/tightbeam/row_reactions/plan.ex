defmodule Tightbeam.RowReactions.Plan do
  @moduledoc false
  alias Tightbeam.{ErrorDiagnostic, FeatureFlags, SubtreeScope}
  alias Tightbeam.RowReactions.Expression
  require Logger

  @subtree_facts "scope_subtree"

  @doc false
  # The facts key holding subtree-rule inputs; present only with the flag on.
  def subtree_facts_key, do: @subtree_facts

  def compile!(rail, provenance, owner \\ :substrate, owned_archetypes \\ [])

  def compile!(%{"settings" => _settings} = rail, provenance, owner, owned_archetypes) do
    fields!(rail, ~w(name family settings english), ["archetypes"])
    Enum.each(~w(name family english), &text!(rail[&1]))
    archetypes = validate_archetypes!(rail, owner, owned_archetypes)

    settings = rail["settings"]

    unless is_map(settings) and settings != %{},
      do: raise(ArgumentError, "reaction settings must be a nonempty table")

    Enum.each(settings, fn {key, value} ->
      text!(key)
      validate_setting!(value)
    end)

    %{
      mode: :settings,
      name: Tightbeam.Identity.Provenance.qualify(owner, rail["name"]),
      short_name: rail["name"],
      owner: owner,
      archetypes: archetypes,
      owned_archetypes:
        Enum.map(owned_archetypes, &Tightbeam.Identity.Provenance.qualify(owner, &1)),
      family: rail["family"],
      settings: settings,
      english: rail["english"],
      provenance: provenance
    }
  end

  def compile!(rail, provenance, owner, owned_archetypes) do
    subtree? = FeatureFlags.subtree_rules?()
    optional = ~w(bind english archetypes policy_context)
    optional = if subtree?, do: optional ++ ~w(scope roles), else: optional
    fields!(rail, ~w(name family events when effects), optional)
    Enum.each(~w(name family), &text!(rail[&1]))
    archetypes = validate_archetypes!(rail, owner, owned_archetypes)

    subtree =
      if subtree?,
        do: SubtreeScope.parse!(rail, &raise(ArgumentError, "reaction #{rail["name"]}: " <> &1)),
        else: %{}

    archetypes =
      if subtree? and owner == :substrate and archetypes == [] and
           not Map.has_key?(rail, "archetypes") and not Map.has_key?(rail, "roles"),
         do: ["*"],
         else: archetypes

    policy_context = Map.get(rail, "policy_context", "participants")

    unless policy_context in ["participants", "organization"],
      do: raise(ArgumentError, "unsupported reaction policy context")

    english = Map.get(rail, "english")
    if english, do: text!(english)

    unless is_list(rail["events"]) and rail["events"] != [],
      do: raise(ArgumentError, "reaction requires events")

    Enum.each(rail["events"], &text!/1)
    bindings = Map.get(rail, "bind", [])

    Enum.each(bindings, fn binding ->
      fields!(binding, ~w(name value), [])
      name = binding["name"]

      reserved = if subtree?, do: ~w(event facts anchor), else: ~w(event facts)

      unless is_binary(name) and Regex.match?(~r/^[a-zA-Z_][a-zA-Z0-9_]*$/, name) and
               name not in reserved,
             do: raise(ArgumentError, "invalid reaction binding")

      Expression.validate!(binding["value"])
      validate_scope_expressions!(binding["value"], owner, owned_archetypes, rail["name"])
    end)

    unique!(Enum.map(bindings, & &1["name"]))
    Expression.validate!(rail["when"])
    validate_scope_expressions!(rail["when"], owner, owned_archetypes, rail["name"])
    effects = rail["effects"]

    unless is_list(effects) and effects != [],
      do: raise(ArgumentError, "reaction requires effects")

    Enum.each(effects, fn effect ->
      fields!(effect, ~w(slot kind when value), ~w(withdraw))
      text!(effect["slot"])

      unless effect["kind"] in ["notice", "cancel_notice", "assign"],
        do: raise(ArgumentError, "unsupported reaction effect")

      Enum.each(~w(when value withdraw), fn key ->
        Expression.validate!(effect[key])
        validate_scope_expressions!(effect[key], owner, owned_archetypes, rail["name"])
      end)
    end)

    unique!(Enum.map(effects, & &1["slot"]))

    %{
      mode: :event,
      policy_context: policy_context,
      name: Tightbeam.Identity.Provenance.qualify(owner, rail["name"]),
      short_name: rail["name"],
      owner: owner,
      archetypes: archetypes,
      owned_archetypes:
        Enum.map(owned_archetypes, &Tightbeam.Identity.Provenance.qualify(owner, &1)),
      family: rail["family"],
      events: rail["events"],
      bindings: bindings,
      condition: rail["when"],
      effects: effects,
      english: english,
      provenance: provenance
    }
    |> Map.merge(subtree)
  end

  @doc false
  def handoff_default?(%{owner: :substrate, archetypes: archetypes} = rail) do
    (archetypes == ["*"] or Map.get(rail, :policy_context) == "organization") and
      terminal_handoff?(rail)
  end

  def handoff_default?(_rail), do: false

  defp terminal_handoff?(%{
         mode: :event,
         short_name: "assignment-terminal-handoff",
         family: "terminal-handoff",
         events: events,
         effects: effects
       }) do
    "assignment" in events and
      Enum.any?(effects, &match?(%{"slot" => "handoff", "kind" => "notice"}, &1))
  end

  defp terminal_handoff?(_rail), do: false

  @current_state_kinds ~w(work_item_current_state assignment_current_state)

  def current_state_kind?(kind), do: kind in @current_state_kinds

  @filed_or_modified "work_item_filed_or_modified"

  def matches_event?(%{mode: :event, events: events}, event) do
    kind = event["kind"]

    if Enum.any?(events, &current_state_kind?/1) do
      current_state_kind?(kind) and kind in events
    else
      kind in events or (@filed_or_modified in events and filed_or_modified?(event))
    end
  end

  def matches_event?(_rail, _event), do: false

  defp filed_or_modified?(%{"kind" => "work_item_observation", "operation" => "created"}),
    do: true

  defp filed_or_modified?(%{
         "kind" => "work_item_observation",
         "source" => %{"kind" => "work_item_transition"}
       }),
       do: true

  defp filed_or_modified?(%{"kind" => "work_item_state_created"} = event),
    do: not Map.has_key?(event, "canonicalFiling")

  defp filed_or_modified?(%{"kind" => kind}),
    do: kind in ["work_item_modified", "work_item_state_change"]

  # A nonmatching rail still supplies its typed withdrawal parameters. They
  # cannot admit work; they describe how an already pending output is canceled.
  def evaluate(rails, event, facts, audience_overrides \\ %{}) do
    plans =
      for rail <- rails,
          matches_event?(rail, event),
          context = context(rail, event, facts),
          effect <- rail.effects do
        identity = [event["org"], rail.family, event["id"], effect["slot"]]

        %{
          identity: identity,
          family: rail.family,
          source_event_id: event["id"],
          slot: effect["slot"],
          rule: rail.name,
          provenance: rail.provenance,
          kind: effect["kind"],
          rail: rail,
          selected:
            Expression.boolean!(Expression.evaluate(rail.condition, context)) and
              Expression.boolean!(Expression.evaluate(effect["when"], context)),
          value: effect["value"],
          context: context,
          withdraw: Expression.evaluate(effect["withdraw"], context)
        }
      end

    plans =
      Enum.map(plans, fn plan ->
        if plan.selected do
          value =
            plan.value
            |> Expression.evaluate(plan.context)
            |> coverage_notice(plan, event, facts)

          audience_value =
            case Map.fetch(audience_overrides, plan.identity) do
              # Audience selection reads only the effect's recipient. Keep the
              # frozen one even if a conditional expression now yields a scalar.
              {:ok, recipient} -> %{"session_key" => recipient}
              _ -> value
            end

          scoped? = scope_matches?(plan.rail, event, facts, audience_value)

          plan
          |> Map.put(:selected, scoped?)
          |> Map.put(:value, value)
          |> then(fn scoped_plan ->
            if scoped?, do: scoped_plan, else: Map.put(scoped_plan, :withdraw, nil)
          end)
        else
          Map.put(plan, :value, nil)
        end
      end)

    plans = Enum.map(plans, &item_wait_plan(&1, event, facts))
    plans = select_terminal_handoff(plans, event)
    unique!(Enum.map(plans, & &1.identity))

    Enum.map(plans, fn plan ->
      plan =
        if plan.kind == "assign",
          do: Map.put(plan, :scope_role, Map.get(plan.rail, :scope_role)),
          else: plan

      plan |> Map.delete(:context) |> Map.delete(:rail)
    end)
  end

  # The canonical organization-wide handoff may be the built-in, the stock
  # seed, or an operator edit. A matching bundle uses the same action identity,
  # so the election must happen after scope matching and before admission.
  defp select_terminal_handoff(plans, %{"kind" => "assignment", "org" => org, "id" => id}) do
    identity = [org, "terminal-handoff", id, "handoff"]
    handoffs = Enum.filter(plans, &(&1.identity == identity))

    with {[_global], [_ | _] = candidates} <- Enum.split_with(handoffs, &global_handoff?/1),
         true <- Enum.all?(candidates, &bundle_handoff?/1) do
      case Enum.filter(candidates, & &1.selected) do
        [] -> plans -- candidates
        [winner] -> plans -- (handoffs -- [winner])
        _ -> plans
      end
    else
      _ -> plans
    end
  end

  defp select_terminal_handoff(plans, _event), do: plans

  defp global_handoff?(%{kind: "notice", rail: rail}), do: handoff_default?(rail)
  defp global_handoff?(_plan), do: false

  defp bundle_handoff?(%{
         kind: "notice",
         rail: %{owner: {:kungfu, _}, short_name: "assignment-terminal-handoff"}
       }),
       do: true

  defp bundle_handoff?(_plan), do: false

  defp validate_archetypes!(rail, owner, owned_archetypes) do
    names = Map.get(rail, "archetypes", [])

    unless is_list(names) and Enum.all?(names, &is_binary/1),
      do: raise(ArgumentError, "archetypes must be a list of strings")

    if Enum.uniq(names) != names,
      do: raise(ArgumentError, "archetypes must not contain duplicates")

    if "*" in names and names != ["*"],
      do: raise(ArgumentError, ~s(archetypes "*" must be the only entry))

    case owner do
      :substrate ->
        names

      {:kungfu, name} ->
        allowed =
          owned_archetypes
          |> Enum.map(&Tightbeam.Identity.Provenance.qualify(owner, &1))
          |> MapSet.new()

        foreign = Enum.reject(names, &MapSet.member?(allowed, &1))

        if foreign != [] do
          raise ArgumentError,
                "reaction #{rail["name"]} archetypes contain #{inspect(foreign)}; " <>
                  "kungfu #{name} may name only its own archetypes; allowed names: " <>
                  Enum.join(MapSet.to_list(allowed) |> Enum.sort(), ", ")
        end

        names
    end
  end

  defp validate_scope_expressions!(_expression, :substrate, _owned_archetypes, _rail), do: :ok

  defp validate_scope_expressions!(expression, {:kungfu, name} = owner, owned_archetypes, rail) do
    allowed =
      owned_archetypes
      |> Enum.map(&Tightbeam.Identity.Provenance.qualify(owner, &1))
      |> MapSet.new()

    Enum.each(Expression.archetype_comparisons(expression), fn {fact, op, value} ->
      values = if op in ["in", "not_in"], do: value, else: [value]
      foreign = Enum.reject(List.wrap(values), &MapSet.member?(allowed, &1))

      if foreign != [] do
        raise ArgumentError,
              "reaction #{rail} in kungfu #{name} compares #{fact} against foreign " <>
                "archetype(s) #{inspect(foreign)}; allowed names: " <>
                Enum.join(MapSet.to_list(allowed) |> Enum.sort(), ", ")
      end
    end)
  end

  # Organization-level declarations elect policy independently of their audience.
  # Session-scoped declarations retain the existing participant restrictions.
  defp scope_matches?(rail, event, facts, value) do
    who_matches?(rail, event, facts, value) and where_matches?(rail, facts)
  rescue
    error ->
      Logger.warning(
        "reaction #{ErrorDiagnostic.redact_text(rail.name)} scope evaluation failed: " <>
          ErrorDiagnostic.safe_log_summary(error)
      )

      false
  end

  defp who_matches?(%{policy_context: "organization"}, _event, _facts, _value), do: true

  defp who_matches?(rail, _event, facts, value) do
    base = Map.get(facts, "scope_participant_archetypes", [])

    effect_key =
      case value do
        %{"session_key" => key} when is_binary(key) -> key
        %{session_key: key} when is_binary(key) -> key
        _ -> nil
      end

    effect = if effect_key, do: [scope_session_archetype(facts, effect_key)], else: []

    participants = base ++ effect

    cond do
      participants != [] ->
        case Map.get(rail, :roles, []) do
          [] ->
            Tightbeam.RailScope.matches_agents?(rail.archetypes, participants)

          roles ->
            keys =
              get_in(facts, [@subtree_facts, "participants"]) ++ List.wrap(effect_key)

            Tightbeam.RailScope.matches_participants?(
              rail.archetypes,
              roles,
              Enum.zip_with(participants, keys, fn archetype, key ->
                %{archetype: archetype, roles: held_roles(facts, key)}
              end)
            )
        end

      rail.owner == :substrate ->
        true

      true ->
        scope_records_belong?(rail, facts)
    end
  end

  # A reaction anchored to a role covers only work owed to that role's current
  # active holder or to a session under it; an unbound role covers nobody.
  defp where_matches?(rail, facts) do
    case Map.get(rail, :scope_role) do
      nil ->
        true

      role ->
        subtree = Map.fetch!(facts, @subtree_facts)
        holder = get_in(subtree, ["anchors", role, "session_key"])
        is_binary(holder) and holder in Map.get(subtree, "owner_lineage", [])
    end
  end

  defp held_roles(facts, key) do
    facts
    |> get_in([@subtree_facts, "role_bindings"])
    |> Enum.flat_map(fn {role, holder} -> if holder == key, do: [role], else: [] end)
    |> Enum.sort()
  end

  defp scope_session_archetype(facts, key) do
    facts
    |> Map.get("sessions", [])
    |> Enum.find_value(fn
      %{"sessionKey" => ^key, "archetype" => archetype} -> archetype
      _ -> nil
    end) || get_in(facts, [@subtree_facts, "holder_archetypes", key])
  end

  defp scope_records_belong?(%{owned_archetypes: owned_archetypes} = rail, facts)
       when is_list(owned_archetypes) do
    allowed = MapSet.new(owned_archetypes)
    roles = Map.get(rail, :roles, [])
    groups = Map.get(facts, "scope_record_session_groups", [])

    groups != [] and
      Enum.all?(groups, fn keys ->
        keys != [] and
          Enum.all?(keys, fn key ->
            archetype = scope_session_archetype(facts, key)

            # A role the kungfu names reaches its holder whatever the agent type.
            (is_binary(archetype) and MapSet.member?(allowed, archetype)) or
              (roles != [] and SubtreeScope.role_admits?(roles, held_roles(facts, key)))
          end)
      end)
  end

  defp scope_records_belong?(_rail, _facts), do: false

  # A wait is elected by the work-item command, independently of the installed
  # rail revision. The durable source remains wait_ended; only these two notice
  # families reuse their existing initial-bracket expressions for resumption.
  defp context(rail, event, facts) do
    evaluated_event =
      rail |> coverage_notice_event(event) |> then(&item_wait_resume_event(rail, &1, facts))

    Enum.reduce(rail.bindings, base_context(rail, evaluated_event, facts), fn binding, context ->
      value = Expression.evaluate(binding["value"], context)
      value = slate_attempt_binding(rail, binding["name"], value, facts)
      Map.put(context, binding["name"], value)
    end)
  end

  # A transport retry retains the same elected notice identity. Older served
  # rails compare the saved pointer with their wake_id binding; resolve that
  # binding to the current attempt without changing recorded source facts.
  defp slate_attempt_binding(%{family: "r05-work-item"}, "wake_id", value, facts) do
    Enum.find_value(Map.get(facts, "reaction_actions", []), value, fn action ->
      result = action["result"] || %{}

      if action["family"] == "r05-work-item" and action["slot"] == "notice" and
           result["intent_wake_id"] == value and is_binary(result["wake_id"]) and
           result["wake_id"] == get_in(facts, ["work_item", "slateWakeId"]),
         do: result["wake_id"]
    end)
  end

  defp slate_attempt_binding(_rail, _name, value, _facts), do: value

  defp item_wait_resume_event(
         rail,
         %{"kind" => "work_item_observation", "operation" => "wait_ended"} = event,
         facts
       ) do
    case {rail.family, facts["has_assignments"], facts["open_assignment_count"]} do
      {"r04-work-item", false, 0} -> Map.put(event, "operation", "created")
      {"r05-work-item", true, 0} -> Map.put(event, "operation", "assignment_closed")
      _ -> event
    end
  end

  defp item_wait_resume_event(_rail, event, _facts), do: event

  defp item_wait_plan(
         %{kind: "notice", family: family} = plan,
         %{"kind" => "work_item_observation"} = event,
         facts
       )
       when family in ["r04-work-item", "r05-work-item"] do
    cond do
      facts["work_item_wait_active"] == true ->
        Map.put(plan, :selected, false)

      plan.selected and family == "r05-work-item" and event["operation"] == "wait_ended" ->
        # The resolution wake already asks the owner to act. Resume the ordinary
        # reminder at its triage horizon, retaining a later custom initial due.
        interval =
          plan.context["interval"] || facts["configured_triage_deadline_ms"] || 86_400_000

        put_in(plan, [:value, "due_at"], max(plan.value["due_at"], event["at"] + interval))

      true ->
        plan
    end
  end

  defp item_wait_plan(plan, _event, _facts), do: plan

  # Bind the live anchor separately for each rule, preserving other names.
  defp base_context(%{scope_role: role}, event, facts) do
    anchor = get_in(facts, [@subtree_facts, "anchors", role]) || %{}
    names = Map.put(Map.get(facts, "names", %{}), "anchor", anchor["name"])

    %{
      "event" => event,
      "facts" => Map.put(facts, "names", names),
      "anchor" => %{"role" => role, "session_key" => anchor["session_key"]}
    }
  end

  defp base_context(_rail, event, facts), do: %{"event" => event, "facts" => facts}

  # Installed r05 rules already understand the initial last-close bracket. Use
  # that bracket for owner changes too, while retaining the real durable event.
  defp coverage_notice_event(
         %{family: "r05-work-item"},
         %{"kind" => "work_item_observation", "operation" => "coverage_changed"} = event
       ),
       do: Map.put(event, "operation", "assignment_closed")

  defp coverage_notice_event(_rail, event), do: event

  # Adoption supplies a synthetic last-close event for an already written wake.
  # Keep its wording while allowing normal recipient reconciliation.
  defp coverage_notice(
         value,
         %{kind: "notice", family: "r05-work-item"},
         _event,
         %{"legacy_slate_prompt" => prompt, "coverage_recipient" => recipient}
       )
       when is_binary(prompt),
       do: Map.merge(value, %{"prompt" => prompt, "session_key" => recipient})

  # Ordinary coverage still owns fallback and custody changes. Preserve an
  # explicitly elected escalation only for the same current owner episode.
  defp coverage_notice(
         %{"session_key" => recipient} = value,
         %{kind: "notice", family: "r05-work-item"},
         %{
           "kind" => "work_item_observation",
           "operation" => "owner_turn_completed",
           "sourceAfter" => %{"followThrough" => %{"ownerSessionKey" => owner, "misses" => misses}}
         },
         %{
           "work_item_followthrough_enabled" => true,
           "work_item" => %{"deliveryOwnerSessionKey" => owner},
           "work_item_supervision" => %{"status" => "available", "recipient" => recipient}
         }
       )
       when is_integer(misses) and misses >= 2,
       do: value

  defp coverage_notice(
         value,
         %{kind: "notice", family: "r05-work-item"},
         %{"kind" => "work_item_observation"} = event,
         %{"work_item" => item, "coverage_recipient" => recipient}
       ) do
    value = Map.put(value, "session_key", recipient)

    if event["operation"] in ["assignment_closed", "coverage_changed"] do
      details = coverage_notice_details(event)

      Map.put(
        value,
        "prompt",
        "Work item #{item["id"]} (#{item["title"]}) is open with no open assignment. " <>
          details <>
          "Open a card, record a wait, close, icebox, or fail the item."
      )
    else
      value
    end
  end

  defp coverage_notice(value, _plan, _event, _facts), do: value

  defp coverage_notice_details(
         %{"sourceAfter" => %{"id" => id, "outcome" => outcome} = card} = event
       ) do
    actor =
      Enum.find_value(~w(Session User Process), fn kind ->
        if id = card["closedBy" <> kind], do: "#{String.downcase(kind)}:#{id}"
      end)

    by =
      case event["principal"] do
        %{"kind" => kind, "id" => principal} -> "#{kind}:#{principal}"
        _ -> "an unrecorded principal"
      end

    "Assignment #{id} was #{outcome} by #{actor || by}. "
  end

  defp coverage_notice_details(%{"principal" => %{"kind" => kind, "id" => id}}),
    do: "Delivery ownership changed through #{kind}:#{id}. "

  defp coverage_notice_details(%{"coverage" => %{"actor" => actor}}),
    do: "The delivery owner was retired by #{actor}. "

  defp coverage_notice_details(_event), do: "Delivery ownership changed. "

  defp text!(value) when is_binary(value) and value != "", do: value
  defp text!(_), do: raise(ArgumentError, "reaction name must be nonempty text")

  defp validate_setting!(value)
       when is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value),
       do: :ok

  defp validate_setting!(values) when is_list(values), do: Enum.each(values, &validate_setting!/1)

  defp validate_setting!(values) when is_map(values) do
    Enum.each(values, fn {key, value} ->
      text!(key)
      validate_setting!(value)
    end)
  end

  defp validate_setting!(_),
    do: raise(ArgumentError, "reaction settings must contain only static TOML values")

  defp unique!(values) do
    unless length(values) == length(Enum.uniq(values)),
      do: raise(ArgumentError, "duplicate reaction identity or name")
  end

  defp fields!(record, required, optional) when is_map(record) do
    unless required -- Map.keys(record) == [] and Map.keys(record) -- (required ++ optional) == [],
      do: raise(ArgumentError, "invalid reaction fields")
  end

  defp fields!(_, _, _), do: raise(ArgumentError, "reaction must be a table")
end
