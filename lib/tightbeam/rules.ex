defmodule Tightbeam.Rules do
  @moduledoc """
  Operator-authored conditional statutes loaded from `identity/rules/*.toml`.
  Verb and turn-end rules evaluate at their existing chokepoints; row-commit
  notice rules evaluate after the owning business mutation commits.

  Facts are demand-driven, cached once per dispatch call, and are
  best-effort point-in-time snapshots. Their reads are intentionally not
  synchronized with concurrent organization changes. A stale snapshot can
  miss or spuriously fire a statute, but any call statutes allow still runs
  the live constitutional checks in its handler.

  A nil fact never satisfies any operator, including `ne` and `not_in`.
  An empty list is present, however: `caller.roles not_in ["admin"]` fires
  for a caller holding no roles, and `assignment.verdicts not_in
  ["reviewed-clean"]` fires for an assignment with no verdicts. With the
  `subtree_rules` switch on, `contains` is also accepted on text and list
  facts: it holds when any item contains any of the given texts, ignoring
  case, as plain text (no patterns). List facts are
  `caller.roles`, `assignment.verdicts`,
  `assignment.independent_verdict_kinds`,
  `assignment.qualifying_review_verdict_kinds`,
  `assignment.qualifying_verification_verdict_kinds`,
  `assignment.holder_providers`,
  `assignment.cross_provider_review_verdict_kinds`, and
  `assignment.artifact_kinds` (the distinct artifact kinds the assignment's
  holder recorded on its work item, in every artifact state). Assignment
  caller identity comes from the optional dispatch principal rather than the
  origin string.

  Check-tier facts are `attest.kind` (raw string on attest calls),
  `assignment.verdicts` (distinct filed verdict kinds),
  `assignment.is_producing_card`, `assignment.effect_kind`, `assignment.state`,
  `assignment.holder_noted_verdict_kinds`, `assignment.holder_archetype`, and
  `assignment.caller_is_holder`. The assignment facts resolve from the call's
  assignmentId, or from the reviewed assignment on an assign call, and are nil
  when that assignment cannot be resolved.

  Provider facts carry the provider string the harness adapter supplied; no
  provider is named here. `caller.provider` and `target.provider` are the live
  session's at the moment of the call. `assignment.holder_providers` is every
  provider the assignment's holders used while they held it open.
  `assignment.cross_provider_review_verdict_kinds` is
  `assignment.qualifying_review_verdict_kinds` kept only when the provider
  recorded on the verdict when it was filed is not one of those.
  `review.same_provider` compares the reviewer with the reviewed holder. A
  provider that was never recorded makes the fact nil. The law-minting skill
  states which moment counts when a session changes provider.

  Work-item facts include `work_item.is_bug` (the org-set work-item attribute),
  `assignment.prior_completed_fix_count` (completed, non-review assignments on
  the same work item, excluding the current assignment), and the row-commit-only
  `work_item.review_verdict_count` (review verdict attest rows on the item
  through the current row) and `work_item.changes_requested_count` (all
  changes-requested verdicts across its review assignments). On an
  implementation `dispatch`, the assignment facts project the latest completed
  fix for the supplied work item so a re-fix gate can inspect its commissioned
  verdicts before the next assignment exists.

  Rule denials and fact errors are written as `kind = "denied"` events by
  dispatch. That audit write is best-effort: an unavailable event sink never
  turns a denial into an allowed call.
  """

  alias Tightbeam.{
    Artifacts,
    Assignments,
    DB,
    DeliveryResponsibilities,
    Devices,
    ErrorDiagnostic,
    Escalation,
    EventLog,
    FeatureFlags,
    ObligationFacts,
    Org,
    RailEpisodes,
    RailRemedy,
    RailScript,
    RuleRuntime,
    Roles,
    SubtreeScope
  }

  alias Tightbeam.RowReactions.Notice

  import Bitwise

  @persist_key __MODULE__
  @policy_key {__MODULE__, :policies}
  @diagnostics_key {__MODULE__, :diagnostics}
  @snapshot_key {__MODULE__, :effective_snapshot}
  @call_snapshot_key {__MODULE__, :call_snapshot}
  @rule_keys MapSet.new([
               "name",
               "verb",
               "verbs",
               "deny_when",
               "text",
               "edges",
               "check",
               "effect",
               "notice",
               "remedy",
               "external_producer",
               "recurrence_suppression",
               "archetypes"
             ])
  @condition_keys MapSet.new(["fact", "op", "value"])
  @policy_keys MapSet.new([
                 "name",
                 "purpose",
                 "when",
                 "verification",
                 "evidence_memento",
                 "archetypes"
               ])
  @verification_keys MapSet.new(["trigger", "terminal", "fallback"])
  @policy_purposes ~w(wait-effort-relief wait-verification-admission attest-file-effect-evidence attest-operational-evidence)
  @recurrence_keys MapSet.new([
                     "scope",
                     "fingerprint",
                     "escalation_threshold",
                     "fallback",
                     "rearm"
                   ])
  @rearm_keys MapSet.new(["recovered_when", "recurred_when"])
  @recurrence_fingerprint ~w(statute target_session subject failure_class failure_code)
  @check_keys MapSet.new(["script", "returns", "timeout_ms", "effects"])
  @notice_keys MapSet.new(["target_role", "target_session", "prompt", "idempotency_key"])
  @remedy_keys MapSet.new([
                 "action",
                 "produces",
                 "target_role",
                 "target_session",
                 "name",
                 "harness",
                 "model",
                 "effort",
                 "context",
                 "archetype",
                 "host",
                 "on_rule_denied",
                 "accountable_notice",
                 "params"
               ])
  @binding_tokens ~w(
    assignment_id
    decision_request_id
    decision_request_transition
    decision_request_status
    decision_request_resolver_principal
    decision_request_resolver_session
    work_item_id
    holder_key
    holder_role
    holder_archetype
    assignment_opener_session
    assignment_opener_or_coordinator_session
    queue_backlog_recipient_session
    reviewed_producer_assignment_opener_session
    session_key
    session_unassigned_stretch_id
    caller_session_key
    caller_origin
    delivery_owner_ref
    work_item_fourth_round_kind
    turn_backlog_episode_id
    turn_caller_threshold_seq
  )
  @embedded_fields ~w(subject prompt display idempotency_key)
  @whole_fields ~w(target_role target_session reviews work_item name harness model effort context archetype host after at)
  # Subsets of the public facts, derived from the rule-fact catalog's tags
  # (priv/rule_facts.json).
  @verdict_facts Tightbeam.RuleFactCatalog.tagged("verdict")
  @linked_review_facts Tightbeam.RuleFactCatalog.tagged("linked_review")
  @name_re ~r/^[a-z0-9][a-z0-9-]*$/
  # The public rule facts and their types, derived from the rule-fact catalog
  # (priv/rule_facts.json); each fact's value is computed by compute_fact.
  @facts Tightbeam.RuleFactCatalog.rule_fact_types()
  # The facts read from the wait context rather than computed here.
  @wait_context_facts Tightbeam.RuleFactCatalog.sourced("wait_context")
  @operators ~w(eq ne gt gte lt lte in not_in)
  # Admitted only while role-scoped rules are switched on.
  @subtree_operators ~w(contains)
  @predicate_binding_keys ~w(
    workItemId assignmentId decisionRequestId artifact
    conditionKind conditionScope conditionAfterId conditionFactId
  )

  @assignment_review_verdict_count_sql """
  SELECT COUNT(*)
  FROM assignments review
  JOIN attests verdict ON verdict.assignmentId=review.id
  WHERE review.reviewsAssignmentId =
        (SELECT COALESCE(reviewsAssignmentId, id)
           FROM assignments WHERE id = ?1)
    AND verdict.kind = 'verdict'
  """

  @work_item_fourth_round_count_sql """
  SELECT SUM(count) FROM (
    SELECT COUNT(*) AS count
    FROM assignments review
    JOIN attests verdict ON verdict.assignmentId=review.id
    WHERE review.workItemId=?1
      AND review.reviewsAssignmentId IS NOT NULL
      AND verdict.kind='verdict'

    UNION ALL

    SELECT COUNT(*) AS count
    FROM assignments producer
    CROSS JOIN assignments review
    JOIN attests verdict ON verdict.assignmentId=review.id
    WHERE producer.workItemId=?1
      AND review.reviewsAssignmentId=producer.id
      AND review.workItemId IS NULL
      AND verdict.kind='verdict'
  )
  """

  @work_item_changes_requested_count_sql """
  SELECT SUM(count) FROM (
    SELECT COUNT(*) AS count
    FROM assignments review
    JOIN attests verdict ON verdict.assignmentId=review.id
    WHERE review.workItemId=?1
      AND review.reviewsAssignmentId IS NOT NULL
      AND verdict.kind='verdict'
      AND verdict.verdictKind='changes-requested'

    UNION ALL

    SELECT COUNT(*) AS count
    FROM assignments producer
    CROSS JOIN assignments review
    JOIN attests verdict ON verdict.assignmentId=review.id
    WHERE producer.workItemId=?1
      AND review.reviewsAssignmentId=producer.id
      AND review.workItemId IS NULL
      AND verdict.kind='verdict'
      AND verdict.verdictKind='changes-requested'
  )
  """

  @work_item_review_verdict_count_sql """
  SELECT SUM(count) FROM (
    SELECT COUNT(*) AS count
    FROM assignments review
    JOIN attests verdict ON verdict.assignmentId=review.id
    WHERE review.workItemId=?1
      AND review.reviewsAssignmentId IS NOT NULL
      AND verdict.kind='verdict'
      AND verdict.rowid <= (
        SELECT event_attest.rowid FROM attests event_attest WHERE event_attest.id=?2
      )

    UNION ALL

    SELECT COUNT(*) AS count
    FROM assignments producer
    CROSS JOIN assignments review
    JOIN attests verdict ON verdict.assignmentId=review.id
    WHERE producer.workItemId=?1
      AND review.reviewsAssignmentId=producer.id
      AND review.workItemId IS NULL
      AND verdict.kind='verdict'
      AND verdict.rowid <= (
        SELECT event_attest.rowid FROM attests event_attest WHERE event_attest.id=?2
      )
  )
  """

  @doc false
  def assignment_review_verdict_count_sql, do: @assignment_review_verdict_count_sql

  @doc false
  def work_item_fourth_round_count_sql, do: @work_item_fourth_round_count_sql

  @doc false
  def work_item_changes_requested_count_sql, do: @work_item_changes_requested_count_sql

  @doc false
  def work_item_review_verdict_count_sql, do: @work_item_review_verdict_count_sql
  @artifact_facts Tightbeam.RuleFactCatalog.tagged("artifact")
  @archetype_facts MapSet.new(Tightbeam.RuleFactCatalog.tagged("archetype"))
  @type condition :: %{fact: String.t(), op: String.t(), value: term()}
  @type rule :: %{
          name: String.t(),
          short_name: String.t(),
          owner: Tightbeam.Identity.Provenance.owner(),
          archetypes: [String.t()],
          verb: String.t(),
          text: String.t(),
          conditions: [condition()],
          edges: [String.t()],
          effect: String.t(),
          check: map() | nil,
          notice: map() | nil,
          remedy: map() | nil,
          external_producer: boolean()
        }

  @doc "Load and validate all rule files, replacing the currently active set."
  @spec load!(String.t(), Enumerable.t()) :: [rule()]
  def load!(base_dir, valid_verbs, opts \\ []) do
    verbs = MapSet.new(valid_verbs)
    law_base = Keyword.get(opts, :law_base, base_dir)
    revision = Keyword.get(opts, :revision)
    identity_manifest_sha = revision || identity_manifest_sha(base_dir)
    declarations = Tightbeam.Mementos.read_declarations!(law_base, identity_manifest_sha)

    :persistent_term.put({__MODULE__, :unavailable_verbs}, %{})
    :persistent_term.put(@diagnostics_key, %{unavailable_verbs: [], skipped_policies: []})

    entries =
      law_base
      |> rule_paths()
      |> Enum.sort()
      |> Enum.flat_map(fn path ->
        try do
          Tightbeam.Mementos.with_declarations(declarations, fn ->
            load_file!(path, verbs, law_base, identity_manifest_sha)
          end)
        rescue
          error ->
            log_rule_load_failure("rule file load unavailable", error)

            affected =
              case File.read(path) do
                {:ok, bytes} ->
                  case Toml.decode(bytes) do
                    {:ok, manifest} ->
                      case Map.get(manifest, "rule") do
                        rules when is_list(rules) ->
                          declared =
                            Enum.map(rules, fn rule ->
                              if is_map(rule), do: Map.get(rule, "verb"), else: nil
                            end)

                          if declared != [] and Enum.all?(declared, &MapSet.member?(verbs, &1)),
                            do: declared,
                            else: MapSet.to_list(verbs)

                        _ ->
                          MapSet.to_list(verbs)
                      end

                    {:error, reason} ->
                      unless match?(%Toml.Error{reason: ^reason}, error) do
                        log_rule_warning("rule file scope readback decode failed: invalid TOML")
                      end

                      MapSet.to_list(verbs)
                  end

                {:error, reason} ->
                  unless match?(
                           %File.Error{action: "read file", path: ^path, reason: ^reason},
                           error
                         ) do
                    log_rule_warning("rule file scope readback failed: File.Error: #{reason}")
                  end

                  MapSet.to_list(verbs)
              end

            mark_unavailable(
              affected,
              path,
              unavailable_scope_for_path(law_base, path)
            )

            Enum.each(affected, fn verb ->
              record_unavailable_verb(%{
                verb: verb,
                file: diagnostic_file(path, law_base),
                name: "<file>",
                reason: Exception.message(error)
              })
            end)

            []
        end
      end)
      |> add_builtin_defaults(
        Keyword.get(opts, :builtin_defaults, false),
        law_base,
        identity_manifest_sha
      )
      |> Enum.map(fn
        {:rule, rule} ->
          # Keep runtime effects in the real base. A recovery snapshot is removed
          # after loading, so pin executable checks as well as their declarations.
          check =
            if revision && rule.check do
              path = Path.join([law_base, "identity", rule.check.identity_path])
              Map.put(rule.check, :published_bytes, File.read!(path))
            else
              rule.check
            end

          {:rule, %{rule | base_dir: base_dir, check: check}}

        entry ->
          entry
      end)

    rules = for {:rule, rule} <- entries, do: rule
    policies = for {:policy, policy} <- entries, do: policy
    reactions = for {:reaction, reaction} <- entries, do: reaction

    named = rules ++ policies ++ reactions

    duplicates = named |> Enum.frequencies_by(& &1.name)

    Enum.each(named, fn entry ->
      if duplicates[entry.name] > 1 do
        require Logger

        Logger.warning(
          "rule or policy #{entry.name} unavailable: duplicate name in #{entry.source}"
        )
      end
    end)

    rules =
      Enum.reject(rules, fn rule ->
        if duplicates[rule.name] > 1 do
          require Logger
          Logger.warning("rule #{rule.name} unavailable: duplicate name in #{rule.source}")

          record_unavailable_verb(%{
            verb: rule.verb,
            file: diagnostic_file(rule.source, law_base),
            name: rule.name,
            reason: "duplicate name"
          })

          mark_unavailable(
            [rule.verb],
            rule.source,
            unavailable_scope(law_base, rule.owner, Map.get(rule, :roles, []))
          )

          true
        else
          false
        end
      end)

    policies =
      Enum.reject(policies, fn policy ->
        if duplicates[policy.name] > 1 do
          mark_unavailable(
            verbs,
            policy.source,
            unavailable_scope(law_base, policy.owner, Map.get(policy, :roles, []))
          )

          Enum.each(verbs, fn verb ->
            record_unavailable_verb(%{
              verb: verb,
              file: diagnostic_file(policy.source, law_base),
              name: policy.name,
              reason: "duplicate policy name"
            })
          end)

          true
        else
          false
        end
      end)

    rules =
      Enum.filter(rules, fn rule ->
        try do
          validate_rule_graph!(rule, rules, verbs)

          true
        rescue
          error ->
            log_rule_failure("rule graph validation unavailable", error)

            record_unavailable_verb(%{
              verb: rule.verb,
              file: diagnostic_file(rule.source, law_base),
              name: rule.name,
              reason: Exception.message(error)
            })

            mark_unavailable(
              [rule.verb],
              rule.source,
              unavailable_scope(law_base, rule.owner, Map.get(rule, :roles, []))
            )

            false
        end
      end)

    reactions = Enum.reject(reactions, &(duplicates[&1.name] > 1))

    :persistent_term.put(@persist_key, rules)
    :persistent_term.put(@policy_key, policies)

    :persistent_term.put(@snapshot_key, %{
      rules: rules,
      policies: policies,
      reactions: reactions,
      declarations: declarations,
      revision: identity_manifest_sha,
      active_admission_contract: %{"attest" => "legacy"},
      saved_rule_loader: %{base_dir: base_dir, verbs: verbs}
    })

    RuleRuntime.install_admission(&evaluate/2)

    RuleRuntime.install(%{
      row_commit_effects: &row_commit_effects_in_txn/2,
      resolve_notice: &resolve_notice_in_txn/3,
      evaluate_predicate: &evaluate_predicate_in_txn/2,
      select_policy: &select_policy_in_txn/3
    })

    rules
  end

  @doc "Return the rule availability diagnostics from the most recent load."
  def status do
    diagnostics =
      :persistent_term.get(@diagnostics_key, %{unavailable_verbs: [], skipped_policies: []})

    unavailable =
      diagnostics.unavailable_verbs
      |> Enum.sort_by(&{&1.verb, &1.file, &1.name || ""})

    skipped =
      diagnostics.skipped_policies
      |> Enum.sort_by(&{&1.file, &1.name})

    %{
      recording_available: unavailable == [],
      unavailable_verbs: unavailable,
      skipped_policies: skipped
    }
  end

  @doc false
  def reaction_plans(event, facts) do
    Tightbeam.RowReactions.Plan.evaluate(
      Map.get(effective_snapshot(), :reactions, []),
      event,
      facts
    )
  end

  @doc false
  def reaction_plans(db, event, facts, audience_overrides \\ %{}) do
    Tightbeam.RowReactions.Plan.evaluate(reaction_rails(db), event, facts, audience_overrides)
  end

  @doc false
  def reaction_rails(db),
    do:
      Map.get(effective_snapshot(), :reactions, []) ++
        Tightbeam.SavedRules.compiled(db, "reaction")

  @doc false
  def reaction_family_loaded?(family) when is_binary(family) do
    Enum.any?(
      Map.get(effective_snapshot(), :reactions, []),
      &(&1.mode == :event and &1.family == family)
    )
  end

  @doc false
  def reaction_policy(family) when is_binary(family) do
    policies =
      Map.get(effective_snapshot(), :reactions, [])
      |> Enum.filter(&(&1.mode == :settings and &1.family == family))

    case policies do
      [policy] ->
        %{
          name: policy.name,
          family: policy.family,
          settings: policy.settings,
          english: policy.english,
          provenance: policy.provenance
        }

      _ ->
        nil
    end
  end

  @doc false
  def effective_snapshot do
    Process.get(@call_snapshot_key) ||
      :persistent_term.get(@snapshot_key, %{
        rules: [],
        policies: [],
        declarations: %{revision: nil, names: %{}},
        revision: nil,
        active_admission_contract: %{"attest" => "legacy"}
      })
  end

  @doc false
  def with_snapshot(fun) when is_function(fun, 0) do
    case Process.get(@call_snapshot_key) do
      nil ->
        Process.put(@call_snapshot_key, effective_snapshot())

        try do
          fun.()
        after
          Process.delete(@call_snapshot_key)
        end

      _snapshot ->
        fun.()
    end
  end

  @doc false
  def with_snapshot(snapshot, fun) when is_map(snapshot) and is_function(fun, 0) do
    previous = Process.get(@call_snapshot_key, :absent)
    Process.put(@call_snapshot_key, snapshot)

    try do
      fun.()
    after
      if previous == :absent,
        do: Process.delete(@call_snapshot_key),
        else: Process.put(@call_snapshot_key, previous)
    end
  end

  @doc false
  def active_admission_contract(verb),
    do: Map.get(effective_snapshot().active_admission_contract, verb, "legacy")

  @doc false
  def assert_session_contract_in_txn!(_txn, %{verb: verb}) do
    case active_admission_contract(verb) do
      "legacy" ->
        :ok

      _ ->
        raise Tightbeam.Mementos.Refusal,
          code: "policy_revision_unavailable",
          message: "replacement session contract has not been activated"
    end
  end

  @doc "Select a declared evidence policy in the call's pinned snapshot."
  def select_policy(db, purpose, call) do
    with_snapshot(fn ->
      effective_snapshot().policies
      |> Enum.filter(&(&1.purpose == purpose))
      |> Enum.filter(&policy_scope_matches?(&1, db, call))
      |> Enum.sort_by(& &1.name)
      |> Enum.find_value(:none, fn policy ->
        case evaluate_conditions(policy.conditions, policy, db, call, %{}) do
          {:match, _cache} ->
            {:ok, policy}

          {:no_match, _cache} ->
            false

          {:error, fact} ->
            raise ArgumentError, "#{policy.source}: policy #{policy.name}: failed to read #{fact}"
        end
      end)
    end)
  end

  @doc "Select the bytewise-smallest matching predicate-only policy for one snapshot."
  @spec select_policy_in_txn(DB.Txn.t(), String.t(), map()) :: {:ok, map()} | :none
  def select_policy_in_txn(%DB.Txn{} = txn, purpose, context) do
    effective_snapshot().policies
    |> Enum.filter(&(&1.purpose == purpose))
    |> Enum.filter(
      &policy_scope_matches?(&1, txn, %{
        origin: "process:tightbeam",
        params: %{},
        policy_context: context
      })
    )
    |> Enum.sort_by(& &1.name)
    |> Enum.find_value(:none, fn policy ->
      call = %{origin: "process:tightbeam", params: %{}, policy_context: context}

      case evaluate_conditions(policy.conditions, policy, txn, call, %{}) do
        {:match, cache} ->
          {:ok, %{name: policy.name, facts: evidence_facts(policy.conditions, cache)}}

        {:no_match, _cache} ->
          false

        {:error, fact} ->
          raise ArgumentError, "failed to compute #{fact} for policy #{policy.name}"
      end
    end)
  end

  @doc "Evaluate the active statutes for a raw dispatch call."
  @spec evaluate(GenServer.server(), map()) :: :ok | {:deny, map()}
  def evaluate(db, call) do
    case decide(db, call) do
      {:allow, _to_close, _to_consume} -> :ok
      {{:deny, error}, _to_close, _to_consume} -> {:deny, error}
      {{:remedy, _statute, _ref, error}, _to_close, _to_consume} -> {:deny, error}
      {{:escalate, _statute, ctx, _dr_id}, _to_close, _to_consume} -> {:deny, ctx.error}
      {{:deny_escalate, _statute, ctx}, _to_close, _to_consume} -> {:deny, ctx.error}
    end
  end

  @doc "Return the dry statute decision and the actor-owned close/consume work."
  @spec decide(GenServer.server(), map()) :: {term(), [term()], [String.t()]}
  def decide(db, call) do
    # Inline metadata also has a separate write admission. Its narrowed
    # values belong to memento-set rules, not the already-checked host verb.
    verb = Map.get(call, :memento_rule_verb) || Map.fetch!(call, :verb)
    rules = effective_snapshot().rules ++ Tightbeam.SavedRules.compiled(db, "rule", verb)
    edge = edge(call)

    case unavailable_source(db, call, verb) do
      nil ->
        candidate_rules = Enum.filter(rules, &(&1.verb == verb and edge in &1.edges))

        decide_rules(candidate_rules, db, call, %{}, [], [])

      source ->
        {{:deny,
          %{
            code: "rule_unavailable",
            message: "#{verb} unavailable until rule #{source} is repaired"
          }}, [], []}
    end
  end

  @doc false
  @spec active_identity_manifest_sha() :: String.t() | nil
  def active_identity_manifest_sha do
    effective_snapshot().revision
  end

  @doc "Validate and evaluate an ad hoc predicate against one transaction snapshot."
  @spec evaluate_predicate(DB.server() | DB.Txn.t(), map()) ::
          {:ok, map()} | {:error, map()}
  def evaluate_predicate(%DB.Txn{} = txn, predicate),
    do: evaluate_predicate_in_txn(txn, predicate)

  def evaluate_predicate(db, predicate) do
    case DB.transaction(db, &evaluate_predicate_in_txn(&1, predicate)) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  @doc "Evaluate one validated predicate through the common condition and fact engine."
  @spec evaluate_predicate_in_txn(DB.Txn.t(), map()) :: {:ok, map()} | {:error, map()}
  def evaluate_predicate_in_txn(%DB.Txn{} = txn, predicate) when is_map(predicate) do
    owner_user_id = field(predicate, :owner_user_id)
    raw_conditions = field(predicate, :conditions)
    raw_bindings = field(predicate, :bindings) || %{}

    try do
      unless is_binary(owner_user_id) and String.trim(owner_user_id) != "",
        do: raise(ArgumentError, "predicate ownerUserId must be nonblank")

      conditions = normalize_predicate_conditions(raw_conditions)
      fail = fn message -> raise ArgumentError, message end
      validate_predicate_conditions!(conditions, fail)
      conditions = validate_conditions!(conditions, fail)
      bindings = validate_bindings_in_txn!(txn, conditions, raw_bindings)

      candidates = artifact_candidates_in_txn(txn, conditions, bindings)

      result =
        Enum.reduce_while(candidates, nil, fn candidate, _acc ->
          call = predicate_call(owner_user_id, bindings, candidate, field(predicate, :transition))

          case evaluate_conditions(conditions, %{name: "ad-hoc-predicate"}, txn, call, %{}) do
            {:match, cache} ->
              {:halt,
               %{
                 matched: true,
                 facts: evidence_facts(conditions, cache),
                 condition_match: Map.get(cache, "$condition_match"),
                 artifact_revision: candidate,
                 canonical: %{conditions: conditions, bindings: bindings}
               }}

            {:no_match, cache} ->
              {:cont,
               %{
                 matched: false,
                 facts: evidence_facts(conditions, cache),
                 condition_match: Map.get(cache, "$condition_match"),
                 artifact_revision: candidate,
                 canonical: %{conditions: conditions, bindings: bindings}
               }}

            {:error, fact} ->
              raise ArgumentError, "failed to compute #{fact}"
          end
        end)

      {:ok,
       result ||
         %{
           matched: false,
           facts: [],
           condition_match: nil,
           artifact_revision: nil,
           canonical: %{conditions: conditions, bindings: bindings}
         }}
    rescue
      error in ArgumentError -> {:error, %{code: "invalid_predicate", message: error.message}}
    end
  end

  def evaluate_predicate_in_txn(%DB.Txn{}, _predicate),
    do: {:error, %{code: "invalid_predicate", message: "predicate must be an object"}}

  @doc "Evaluate loaded row-commit notice rules into effects for Wakes to record."
  @spec row_commit_effects_in_txn(DB.Txn.t(), [map()] | map()) :: [tuple()]
  def row_commit_effects_in_txn(%DB.Txn{} = txn, transitions) do
    List.wrap(transitions)
    |> Enum.flat_map(&evaluate_row_transition_in_txn(txn, &1))
  end

  @doc """
  A stable, source-qualified selector for a row-commit remedy statute, as plain
  data. A saved rule is named by its role and name, without its revision; a
  statute from installed law by its owner and name. A filing remedy owed
  earlier stores this and resolves it with `row_commit_remedy/3` when it runs.
  """
  @spec remedy_selector(map()) :: map()
  defdelegate remedy_selector(rule), to: RuleRuntime, as: :source_selector

  @doc """
  The installed row-commit remedy statute a selector names, if it covers the
  verb, or nil. Only that exact source is searched: another statute that shares
  the name, from another role or source, never answers for it. A withdrawn
  saved rule, or saved rules while `subtree_rules` is off, resolve to nil.
  """
  @spec row_commit_remedy(DB.server(), map(), String.t()) :: map() | nil
  def row_commit_remedy(db, %{"source" => source} = selector, verb) when is_binary(verb) do
    candidates =
      case source do
        "saved" -> Tightbeam.SavedRules.compiled(db, "rule", verb)
        "identity" -> :persistent_term.get(@persist_key, [])
      end

    Enum.find(candidates, &(remedy_for?(&1, verb) and remedy_selector(&1) == selector))
  end

  defp remedy_for?(rule, verb),
    do: verb in rule.verbs and "row-commit" in rule.edges and rule.effect == "remedy"

  @doc "Resolve a validated notice against the same transaction snapshot as its rule."
  @spec resolve_notice_in_txn(DB.Txn.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def resolve_notice_in_txn(%DB.Txn{} = txn, rule, call) do
    case resolve_notice(txn, call, rule) do
      {:ok, resolved} ->
        {:ok,
         Map.put(resolved, :rule_provenance, %{
           "source" => RuleRuntime.source_selector(rule),
           "revision" => rule[:notice_revision] || rule.identity_manifest_sha
         })}

      error ->
        error
    end
  end

  defp normalize_predicate_conditions(conditions) when is_list(conditions) do
    Enum.map(conditions, fn
      condition when is_map(condition) ->
        Map.new(condition, fn {key, value} -> {predicate_key(key), value} end)

      other ->
        other
    end)
  end

  defp normalize_predicate_conditions(other), do: other

  defp predicate_key(key) when is_atom(key),
    do: key |> Atom.to_string() |> Macro.camelize() |> lower_first()

  defp predicate_key(key), do: key

  defp lower_first(value) do
    String.downcase(String.first(value)) <> String.slice(value, 1..-1//1)
  end

  # Bindings must name existing rows; whose rows they are does not matter.
  defp validate_bindings_in_txn!(txn, conditions, raw_bindings)
       when is_map(raw_bindings) do
    bindings = normalize_bindings(raw_bindings)
    unknown = Map.keys(bindings) -- @predicate_binding_keys

    if unknown != [],
      do:
        raise(ArgumentError, "bindings have unknown keys: #{Enum.join(Enum.sort(unknown), ", ")}")

    facts = MapSet.new(conditions, & &1.fact)

    if MapSet.member?(facts, "work_item.state") do
      id = required_binding!(bindings, "workItemId")
      ensure_row!(txn, "work item", id, "work_items", "id")
    end

    if Enum.any?(facts, &(&1 in ~w(assignment.state assignment.outcome))) do
      id = required_binding!(bindings, "assignmentId")

      unless assignment_exists?(txn, id),
        do: raise(ArgumentError, "unknown assignment binding")
    end

    if MapSet.member?(facts, "decision_request.status") do
      id = required_binding!(bindings, "decisionRequestId")

      ensure_row!(txn, "decision request", id, "decision_requests", "id")
    end

    bindings =
      if Enum.any?(facts, &(&1 in @artifact_facts)) do
        Map.put(
          bindings,
          "artifact",
          validate_artifact_binding_in_txn!(txn, Map.get(bindings, "artifact"))
        )
      else
        bindings
      end

    if MapSet.member?(facts, "condition_fact.matches") do
      kind = required_binding!(bindings, "conditionKind")
      after_id = required_binding!(bindings, "conditionAfterId")

      unless is_binary(kind) and String.trim(kind) != "",
        do: raise(ArgumentError, "conditionKind binding must be nonblank")

      unless is_integer(after_id) and after_id >= 0,
        do: raise(ArgumentError, "conditionAfterId binding must be a nonnegative integer")

      scope = Map.get(bindings, "conditionScope")

      unless is_nil(scope) or is_binary(scope),
        do: raise(ArgumentError, "conditionScope binding must be text or null")
    end

    bindings
  end

  defp validate_bindings_in_txn!(_txn, _conditions, _raw_bindings),
    do: raise(ArgumentError, "predicate bindings must be an object")

  defp predicate_binding_key(key) when is_atom(key) do
    case key do
      :work_item_id -> "workItemId"
      :assignment_id -> "assignmentId"
      :decision_request_id -> "decisionRequestId"
      :artifact_id -> "artifactId"
      :content_sha256 -> "contentSha256"
      :produced_by_assignment_id -> "producedByAssignmentId"
      :condition_kind -> "conditionKind"
      :condition_scope -> "conditionScope"
      :condition_after_id -> "conditionAfterId"
      :condition_fact_id -> "conditionFactId"
      _ -> Atom.to_string(key)
    end
  end

  defp predicate_binding_key(key), do: key

  defp required_binding!(bindings, key) do
    case Map.get(bindings, key) do
      value when is_binary(value) and value != "" -> value
      value when key == "conditionAfterId" and is_integer(value) -> value
      _ -> raise ArgumentError, "bindings are missing #{key}"
    end
  end

  defp ensure_row!(txn, label, id, table, id_column) do
    if DB.Txn.q(txn, "SELECT 1 FROM #{table} WHERE #{id_column}=?1", [id]) != [[1]],
      do: raise(ArgumentError, "unknown #{label} binding")
  end

  defp assignment_exists?(txn, id),
    do: DB.Txn.q(txn, "SELECT 1 FROM assignments WHERE id=?1", [id]) == [[1]]

  defp validate_artifact_binding_in_txn!(txn, binding) when is_map(binding) do
    binding = Map.new(binding, fn {key, value} -> {predicate_binding_key(key), value} end)
    keys = Map.keys(binding) |> Enum.sort()

    cond do
      keys == ["artifactId", "contentSha256"] ->
        artifact_id = Map.get(binding, "artifactId")
        hash = Map.get(binding, "contentSha256")

        unless is_binary(artifact_id) and artifact_id != "" and is_binary(hash) and hash != "",
          do:
            raise(
              ArgumentError,
              "artifact identity binding requires nonblank artifactId and contentSha256"
            )

        ensure_artifact!(txn, artifact_id)

      keys in [["producedByAssignmentId"], ["contentSha256", "producedByAssignmentId"]] ->
        producer = Map.get(binding, "producedByAssignmentId")
        hash = Map.get(binding, "contentSha256")

        unless is_binary(producer) and producer != "" and
                 (is_nil(hash) or (is_binary(hash) and hash != "")),
               do: raise(ArgumentError, "artifact producer binding is malformed")

        unless assignment_exists?(txn, producer),
          do: raise(ArgumentError, "unknown artifact producer binding")

      true ->
        raise ArgumentError,
              "artifact binding must name artifactId/contentSha256 or producedByAssignmentId with optional contentSha256"
    end

    binding
  end

  defp validate_artifact_binding_in_txn!(_txn, _binding),
    do: raise(ArgumentError, "bindings are missing artifact")

  defp ensure_artifact!(txn, artifact_id) do
    rows =
      DB.Txn.q(
        txn,
        "SELECT 1 FROM artifacts art JOIN work_items wi ON wi.id=art.workItemId WHERE art.artifactId=?1",
        [artifact_id]
      )

    if rows != [[1]], do: raise(ArgumentError, "unknown artifact binding")
  end

  defp artifact_candidates_in_txn(txn, conditions, bindings) do
    if Enum.any?(conditions, &(&1.fact in @artifact_facts)) do
      binding = Map.get(bindings, "artifact")

      rows =
        case binding do
          %{"artifactId" => artifact_id} ->
            DB.Txn.q(
              txn,
              """
              SELECT art.artifactId, art.contentSha256, art.producedByAssignmentId
              FROM artifacts art JOIN work_items wi ON wi.id=art.workItemId
              WHERE art.artifactId=?1
              """,
              [artifact_id]
            )

          %{"producedByAssignmentId" => producer} = artifact_binding ->
            expected_hash = Map.get(artifact_binding, "contentSha256")
            hash_clause = if is_binary(expected_hash), do: " AND art.contentSha256=?2", else: ""

            params =
              if is_binary(expected_hash),
                do: [producer, expected_hash],
                else: [producer]

            DB.Txn.q(
              txn,
              """
              SELECT art.artifactId, art.contentSha256, art.producedByAssignmentId
              FROM artifacts art JOIN work_items wi ON wi.id=art.workItemId
              WHERE art.producedByAssignmentId=?1#{hash_clause}
              ORDER BY art.createdAt, art.artifactId
              """,
              params
            )

          _ ->
            []
        end

      case rows do
        [] ->
          [nil]

        rows ->
          Enum.map(rows, fn [id, hash, producer] -> %{id: id, hash: hash, producer: producer} end)
      end
    else
      [nil]
    end
  end

  defp predicate_call(owner, bindings, artifact_candidate, transition) do
    params = %{
      work_item_id: Map.get(bindings, "workItemId"),
      assignment_id: Map.get(bindings, "assignmentId"),
      decision_request_id: Map.get(bindings, "decisionRequestId"),
      session_key: Map.get(bindings, "sessionKey"),
      caller_origin: Map.get(bindings, "callerOrigin")
    }

    %{
      verb: "wake",
      edge: :row_commit,
      origin: "process:tightbeam",
      principal: {:user, owner},
      params: params,
      predicate_owner_user_id: owner,
      predicate_bindings: bindings,
      artifact_candidate: artifact_candidate,
      transition: transition
    }
  end

  defp evaluate_row_transition_in_txn(txn, transition) when is_map(transition) do
    verb = field(transition, :verb)
    owner = field(transition, :owner_user_id)
    bindings = field(transition, :bindings) || %{}
    {origin, principal} = row_commit_principal(field(transition, :principal), owner)

    call =
      predicate_call(owner, normalize_bindings(bindings), nil, transition)
      |> Map.merge(%{verb: verb, origin: origin, principal: principal, edge: :row_commit})

    domain = field(transition, :domain)

    identity_rules = :persistent_term.get(@persist_key, [])
    saved_rules = Tightbeam.SavedRules.compiled(txn, "rule", verb)

    (identity_rules ++ saved_rules)
    |> Enum.filter(fn rule ->
      verb in rule.verbs and "row-commit" in rule.edges and
        rule.effect in ["notice", "remedy"] and
        row_domain_candidate?(rule, domain) and
        not (txn.settled_notice_occurrence? and rule.effect == "notice" and
               Notice.compatibility_rule?(rule.name, call, domain))
    end)
    |> Enum.flat_map(fn rule ->
      try do
        row_commit_candidate_calls_in_txn(txn, rule, call)
        |> Enum.flat_map(fn candidate_call ->
          candidates =
            artifact_candidates_in_txn(txn, rule.conditions, candidate_call.predicate_bindings)

          Enum.reduce_while(candidates, [], fn candidate, [] ->
            candidate_call = Map.put(candidate_call, :artifact_candidate, candidate)

            case evaluate_conditions(rule.conditions, rule, txn, candidate_call, %{}) do
              {:match, cache} ->
                if effect_scope_matches?(rule, rule.effect, txn, candidate_call) do
                  {:halt,
                   [
                     {row_commit_effect(rule, domain), rule, candidate_call,
                      evidence_facts(rule.conditions, cache)}
                   ]}
                else
                  {:cont, []}
                end

              {:no_match, _cache} ->
                {:cont, []}

              {:error, fact} ->
                raise "row-commit rule #{rule.name} failed to compute #{fact}"
            end
          end)
        end)
      rescue
        error ->
          [{:error, rule, Exception.message(error)}]
      end
    end)
  end

  defp evaluate_row_transition_in_txn(_txn, _transition), do: []

  defp row_commit_effect(%{effect: "notice", name: name}, domain) do
    if Notice.operational_rule?(name, domain), do: :reaction_notice, else: :notice
  end

  defp row_commit_effect(%{effect: "remedy"}, _domain), do: :remedy

  defp row_commit_candidate_calls_in_txn(txn, rule, call) do
    flood_rule? = Enum.any?(rule.conditions, &(&1.fact == "turn.caller_queued_count"))

    with true <- flood_rule?,
         "queued_turn" <- row_commit_domain(call),
         {true, _cache} <- compute_fact("turn.backlogged", txn, call, %{}),
         session_key when is_binary(session_key) <- Map.get(call.params, :session_key) do
      case DB.query(
             txn,
             "SELECT origin FROM turns WHERE sessionKey=?1 AND status='queued' " <>
               "AND (origin LIKE 'agent:%' OR origin LIKE 'session:%' OR origin LIKE 'user:%') " <>
               "GROUP BY origin HAVING COUNT(*)>=3 ORDER BY MIN(seq)",
             [session_key]
           ) do
        {:ok, rows} ->
          Enum.map(rows, fn [origin] ->
            %{
              call
              | origin: origin,
                principal:
                  row_commit_caller_principal(
                    txn,
                    origin,
                    Map.get(call, :predicate_owner_user_id)
                  ),
                params: Map.put(call.params, :caller_origin, origin)
            }
          end)

        {:error, reason} ->
          log_rule_failure("rule caller candidate lookup failed", reason)
          [call]
      end
    else
      _ -> [call]
    end
  end

  defp row_domain_candidate?(rule, domain) do
    Enum.any?(rule.conditions, fn condition ->
      domain in RuleRuntime.predicate_row_domains(condition.fact)
    end)
  end

  defp resolve_notice(db, call, rule) do
    bindings = notice_bindings(db, call, rule)

    prompt_overrides =
      case {row_commit_value(db, call, "condition_fact.kind"),
            bindings.decision_request_resolver_session} do
        {"decision-request-lifecycle", nil} -> %{decision_request_resolver_session: "none"}
        _ -> %{}
      end

    RailRemedy.resolve_notice(db, rule.notice, bindings, prompt_overrides)
  end

  defp notice_bindings(db, call, rule) do
    assignment =
      case fetch_fact("$assignment", db, call, %{}) do
        {:ok, value, _cache} -> value
        _ -> nil
      end

    work_item_id =
      case Map.get(call, :edge) do
        :row_commit -> row_commit_work_item_id(db, call, assignment)
        _ -> (assignment && assignment.work_item_id) || Map.get(call.params, :work_item_id)
      end

    assignment_opener_session =
      assignment && assignment_opener_session(db, assignment.id)

    reviewed_producer_assignment_opener_session =
      if assignment && is_binary(assignment.reviews_assignment_id) do
        assignment_opener_session(db, assignment.reviews_assignment_id)
      end

    active_assignment_opener_session = active_notice_session(db, assignment_opener_session)

    work_item_coordinator_session =
      if Map.get(call, :edge) == :row_commit and is_nil(active_assignment_opener_session) and
           work_item_id do
        work_item_coordinator_session(db, work_item_id)
      end

    queue_backlog_recipient_session =
      if Notice.queue_backlog_rule?(rule.name) do
        eligible_notice_session(db, rule, active_assignment_opener_session) ||
          eligible_notice_session(db, rule, work_item_coordinator_session) ||
          queue_owner_or_holder_session(db, Map.get(call.params, :session_key), rule)
      end

    delivery_owner_ref =
      case work_item_id && current_delivery_owner(db, work_item_id) do
        %{"accountableSessionKey" => session_key} -> "session:" <> session_key
        _ -> "none"
      end

    %{
      assignment_id: assignment && assignment.id,
      decision_request_id: Map.get(call.params, :decision_request_id),
      decision_request_transition:
        row_commit_value(db, call, "decision_request.lifecycle_transition"),
      decision_request_status: row_commit_value(db, call, "decision_request.lifecycle_status"),
      decision_request_resolver_principal:
        row_commit_value(db, call, "decision_request.lifecycle_resolver_principal"),
      decision_request_resolver_session:
        row_commit_value(db, call, "decision_request.lifecycle_resolver_session"),
      work_item_id: work_item_id,
      holder_key: assignment && assignment.holder_key,
      holder_role: assignment && assignment[:holder_role],
      holder_archetype: assignment && assignment.holder_archetype,
      assignment_opener_session: assignment_opener_session,
      reviewed_producer_assignment_opener_session: reviewed_producer_assignment_opener_session,
      assignment_opener_or_coordinator_session:
        active_assignment_opener_session || work_item_coordinator_session,
      queue_backlog_recipient_session: queue_backlog_recipient_session,
      session_key: Map.get(call.params, :session_key),
      session_unassigned_stretch_id: row_commit_value(db, call, "session.unassigned_stretch_id"),
      caller_session_key: caller_session_key(db, call),
      caller_origin: call.origin,
      delivery_owner_ref: delivery_owner_ref,
      work_item_fourth_round_kind: row_commit_value(db, call, "work_item.fourth_round_kind"),
      turn_backlog_episode_id: row_commit_value(db, call, "turn.backlog_episode_id"),
      turn_caller_threshold_seq:
        case row_commit_value(db, call, "turn.caller_threshold_seq") do
          seq when is_integer(seq) -> Integer.to_string(seq)
          _ -> nil
        end
    }
    |> put_anchor_binding(db, rule, call)
  end

  # `{anchor_session}`: the active holder, or Main for an omitted scope.
  defp put_anchor_binding(bindings, db, rule, call) do
    if FeatureFlags.subtree_rules?() do
      target =
        case rule[:scope_role] do
          nil ->
            with owner when is_binary(owner) <- notice_org_owner(db, call) do
              active_notice_session(db, Org.personal_session_key(owner))
            end

          role ->
            SubtreeScope.anchor_holder(db, role)
        end

      Map.put(bindings, :anchor_session, target)
    else
      bindings
    end
  end

  defp notice_org_owner(_db, %{predicate_owner_user_id: owner}), do: owner
  defp notice_org_owner(_db, %{principal: {:user, owner}}), do: owner

  defp notice_org_owner(db, %{principal: {:session, key}}) do
    case DB.query(db, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [key]) do
      {:ok, [[owner]]} -> owner
      _ -> nil
    end
  end

  defp notice_org_owner(_db, _call), do: nil

  # Row-commit notices already execute in the DB owner transaction.
  defp current_delivery_owner(%DB.Txn{} = txn, work_item_id),
    do: DeliveryResponsibilities.current_owner_in_txn(txn, work_item_id)

  defp current_delivery_owner(db, work_item_id),
    do: DeliveryResponsibilities.current_owner(db, work_item_id)

  defp assignment_opener_session(db, assignment_id) do
    case DB.query(
           db,
           "SELECT openedByUser,COALESCE(currentOpenerSessionKey,openedBySession) FROM assignments WHERE id=?1",
           [assignment_id]
         ) do
      {:ok, [[_opened_by_user, session_key]]} when is_binary(session_key) ->
        session_key

      {:ok, [[user_id, nil]]} when is_binary(user_id) ->
        Org.personal_session_key(user_id)

      _ ->
        nil
    end
  end

  defp row_commit_work_item_id(db, call, assignment) do
    case Map.get(call.params, :work_item_id) || (assignment && assignment.work_item_id) do
      work_item_id when is_binary(work_item_id) ->
        work_item_id

      _ ->
        case assignment && assignment.reviews_assignment_id do
          subject_id when is_binary(subject_id) ->
            case DB.query(db, "SELECT workItemId FROM assignments WHERE id=?1", [subject_id]) do
              {:ok, [[work_item_id]]} when is_binary(work_item_id) -> work_item_id
              _ -> nil
            end

          _ ->
            nil
        end
    end
  end

  defp work_item_coordinator_session(db, work_item_id) do
    case DB.query(db, "SELECT ownerUserId FROM work_items WHERE id=?1", [work_item_id]) do
      {:ok, [[owner_user_id]]} ->
        session_key =
          DeliveryResponsibilities.current_accountable_recipient_in_txn(
            db,
            work_item_id,
            owner_user_id
          )

        active_notice_session(db, session_key)

      {:error, reason} ->
        log_rule_failure("rule work item owner lookup failed", reason)

      _ ->
        nil
    end
  end

  defp active_notice_session(db, session_key) when is_binary(session_key) do
    case DB.query(
           db,
           "SELECT 1 FROM sessions WHERE sessionKey=?1 AND state='active'",
           [session_key]
         ) do
      {:ok, [[1]]} -> session_key
      {:error, reason} -> log_rule_failure("rule active notice session lookup failed", reason)
      _ -> nil
    end
  end

  defp active_notice_session(_db, _session_key), do: nil

  defp queue_owner_or_holder_session(db, holder_session_key, rule)
       when is_binary(holder_session_key) do
    owner_main =
      case DB.query(db, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [
             holder_session_key
           ]) do
        {:ok, [[owner_user_id]]} when is_binary(owner_user_id) ->
          active_notice_session(db, Org.personal_session_key(owner_user_id))

        _ ->
          nil
      end

    eligible_notice_session(db, rule, owner_main) ||
      eligible_notice_session(db, rule, holder_session_key)
  end

  defp queue_owner_or_holder_session(_db, _holder_session_key, _rule), do: nil

  defp eligible_notice_session(db, rule, key) do
    with key when is_binary(key) <- active_notice_session(db, key),
         true <-
           Tightbeam.RailScope.matches_agents?(rule.archetypes, [session_archetype(db, key)]) do
      key
    else
      _ -> nil
    end
  end

  defp caller_session_key(db, %{edge: :row_commit, params: params}) do
    caller_session_from_origin(db, Map.get(params, :caller_origin))
  end

  defp caller_session_key(_db, _call), do: nil

  defp caller_session_from_origin(db, "agent:" <> role) do
    case Tightbeam.Origin.resolve_agent(db, role) do
      {:ok, session_key, false} -> active_notice_session(db, session_key)
      _ -> nil
    end
  end

  defp caller_session_from_origin(db, "user:" <> user_id),
    do: active_notice_session(db, Org.personal_session_key(user_id))

  defp caller_session_from_origin(db, "session:" <> session_key),
    do: active_notice_session(db, session_key)

  defp caller_session_from_origin(_db, _origin), do: nil

  defp row_commit_caller_principal(db, "agent:" <> role, owner_user_id) do
    with {:ok, session_key, false} <- Tightbeam.Origin.resolve_agent(db, role),
         session_key when is_binary(session_key) <- active_notice_session(db, session_key) do
      {:session, session_key}
    else
      _ -> {:user, owner_user_id}
    end
  end

  defp row_commit_caller_principal(db, "session:" <> session_key, owner_user_id) do
    case active_notice_session(db, session_key) do
      session_key when is_binary(session_key) -> {:session, session_key}
      _ -> {:user, owner_user_id}
    end
  end

  defp row_commit_caller_principal(_db, "user:" <> user_id, _owner_user_id),
    do: {:user, user_id}

  defp row_commit_caller_principal(_db, "process:" <> name, _owner), do: {:process, name}

  defp row_commit_caller_principal(_db, _origin, owner_user_id), do: {:user, owner_user_id}

  defp row_commit_value(db, %{edge: :row_commit} = call, fact) do
    case compute_fact(fact, db, call, %{}) do
      {value, _cache} -> value
    end
  end

  defp row_commit_value(_db, _call, _fact), do: nil

  defp row_commit_principal("session:" <> session_key, _owner) do
    origin =
      case Tightbeam.Origin.parse(session_key) do
        {:agent, _} -> session_key
        _ -> "agent:#{session_key}"
      end

    {origin, {:session, session_key}}
  end

  defp row_commit_principal("user:" <> user_id, _owner),
    do: {"user:#{user_id}", {:user, user_id}}

  defp row_commit_principal("process:" <> process, _owner),
    do: {"process:#{process}", {:process, process}}

  defp row_commit_principal("remedy:" <> statute, owner),
    do: {"remedy:#{statute}", {:remedy, %{statute: statute, owner: owner}}}

  defp row_commit_principal(origin, owner) when is_binary(origin), do: {origin, {:user, owner}}
  defp row_commit_principal(_origin, owner), do: {"process:tightbeam", {:user, owner}}

  defp normalize_bindings(bindings) do
    bindings = Map.new(bindings, fn {key, value} -> {predicate_binding_key(key), value} end)

    case Map.get(bindings, "artifact") do
      artifact when is_map(artifact) ->
        Map.put(
          bindings,
          "artifact",
          Map.new(artifact, fn {key, value} -> {predicate_binding_key(key), value} end)
        )

      _ ->
        bindings
    end
  end

  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  # Rules every install gets whether or not its identity defines them. Each is
  # read from the release (`priv/seed`), never from the identity repository, and is
  # used only when the loaded law defines no entry with that compiled name. A
  # receipt-owned reaction has a qualified name and keeps its own scope.
  # Add a default here by naming the reaction and its seed file.
  @builtin_default_reactions [
    {"assignment-terminal-handoff", "rules/row-reaction-handoff.toml"},
    {"harness-health-recovery", "rules/harness-health-recovery.toml"}
  ]

  defp add_builtin_defaults(entries, false, _law_base, _sha), do: entries

  defp add_builtin_defaults(entries, true, law_base, sha) do
    Enum.reduce(@builtin_default_reactions, entries, fn {name, relative}, acc ->
      # Names are unique across rules, policies and reactions: a second entry of
      # any kind with the same name would make the loader drop both, including a
      # valid live one. Existing law is never disturbed for the default.
      cond do
        Enum.any?(acc, &match?({:reaction, %{name: ^name}}, &1)) ->
          acc

        # A settings policy is found by its family and must be the only one in
        # it. A settings default is named for its family, so a live policy of
        # that family under another name already fills the place.
        Enum.any?(acc, &match?({:reaction, %{mode: :settings, family: ^name}}, &1)) ->
          acc

        Enum.any?(acc, &match?({kind, %{name: ^name}} when kind in [:rule, :policy], &1)) ->
          require Logger

          Logger.warning(
            "built-in default rule #{name} is not used: the live identity already has a " <>
              "rule or policy with that name, which is not a reaction"
          )

          acc

        true ->
          acc ++ builtin_default(name, relative, law_base, sha)
      end
    end)
  end

  defp builtin_default(name, relative, law_base, sha) do
    require Logger
    shipped = Application.app_dir(:tightbeam, Path.join("priv/seed", relative))
    # Use the canonical identity-relative location for reporting. The bytes
    # come from the release, so an identity receipt cannot own this copy.
    virtual = Path.join([law_base, "identity", relative])
    bytes = File.read!(shipped)

    [{:reaction, %{name: ^name}}] =
      loaded =
      Tightbeam.RowReactions.Loader.compile!(
        Toml.decode!(bytes),
        virtual,
        law_base,
        sha,
        bytes,
        :substrate
      )

    Logger.info(
      "built-in default rule #{name} is in use: the live identity does not define it; " <>
        "`tightbeam identity relearn` installs an editable copy"
    )

    loaded
  rescue
    error ->
      log_rule_load_failure("built-in default rule #{name} load unavailable", error)
      []
  end

  defp rule_paths(base_dir) do
    root = Path.join(base_dir, "identity")

    (Path.wildcard(Path.join([root, "rules", "*.toml"])) ++
       Path.wildcard(Path.join([root, "kungfu", "*", "rules", "*.toml"])))
    |> Enum.filter(&rule_file_path?(Path.relative_to(&1, root)))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Whether an identity-relative path is a rule file the loader reads.

  The one definition, so a caller that lists a Git revision agrees with the
  loader: `rules/*.toml` and `kungfu/<name>/rules/*.toml`, never a dot-prefixed
  segment (as `Path.wildcard/1` never matches one).
  """
  @spec rule_file_path?(String.t()) :: boolean()
  def rule_file_path?(relative) do
    visible = &(not String.starts_with?(&1, "."))

    String.ends_with?(relative, ".toml") and
      case Path.split(relative) do
        ["rules", file] -> visible.(file)
        ["kungfu", name, "rules", file] -> visible.(name) and visible.(file)
        _ -> false
      end
  end

  defp owned_archetypes(_base_dir, :substrate), do: MapSet.new()

  defp owned_archetypes(base_dir, {:kungfu, name}) do
    base_dir
    |> Tightbeam.Identity.Provenance.archetype_names(name)
    |> Enum.map(&Tightbeam.Identity.Provenance.qualify({:kungfu, name}, &1))
    |> MapSet.new()
  end

  defp validate_archetypes!(entry, owner, owned_archetypes, fail) do
    names = Map.get(entry, "archetypes", [])

    unless is_list(names) and Enum.all?(names, &is_binary/1),
      do: fail.("archetypes must be a list of strings")

    if Enum.uniq(names) != names,
      do: fail.("archetypes must not contain duplicates")

    if "*" in names and names != ["*"],
      do: fail.(~s(archetypes "*" must be the only entry))

    case owner do
      :substrate ->
        names

      {:kungfu, name} ->
        foreign = Enum.reject(names, &MapSet.member?(owned_archetypes, &1))

        if foreign != [] do
          allowed = owned_archetypes |> MapSet.to_list() |> Enum.sort()

          fail.(
            "kungfu rail archetypes contain #{Enum.map_join(foreign, ", ", &inspect/1)}; " <>
              "kungfu #{name} may name only its own archetypes; allowed names: " <>
              Enum.join(allowed, ", ")
          )
        end

        names
    end
  end

  # Subtree rules (behind the flag) add two optional keys. Neither is accepted,
  # and the rule maps carry neither field, while the flag is off.
  defp subtree_keys(keys) do
    if FeatureFlags.subtree_rules?(),
      do: keys |> MapSet.put("scope") |> MapSet.put("roles"),
      else: keys
  end

  defp subtree_declarations!(entry, _owner, fail) do
    if FeatureFlags.subtree_rules?(), do: SubtreeScope.parse!(entry, fail), else: %{}
  end

  # With subtree rules on, an org-written entry that names neither agent types
  # nor roles concerns every session, matching its default scope at the root.
  # A kungfu entry keeps naming its own agent types, as rail isolation requires.
  defp default_archetypes(entry, :substrate, []) do
    if FeatureFlags.subtree_rules?() and not Map.has_key?(entry, "archetypes") and
         not Map.has_key?(entry, "roles"),
       do: ["*"],
       else: []
  end

  defp default_archetypes(_entry, _owner, archetypes), do: archetypes

  defp binding_tokens do
    if FeatureFlags.subtree_rules?(),
      do: ["anchor_session" | @binding_tokens],
      else: @binding_tokens
  end

  # An org-written entry without `archetypes` names no agent, so it can only
  # apply to records that involve no agent at all. Say so at load rather than
  # leaving it to be discovered when the entry never fires.
  defp warn_omitted_archetypes(entry, :substrate, path, label) do
    unless Map.has_key?(entry, "archetypes") or FeatureFlags.subtree_rules?() do
      require Logger

      Logger.warning(
        "#{path}: #{label} omits archetypes and applies to no agent; " <>
          ~s(add archetypes = ["*"] to apply it to every agent)
      )
    end

    :ok
  end

  defp warn_omitted_archetypes(_entry, _owner, _path, _label), do: :ok

  defp validate_kungfu_condition_names!(_conditions, :substrate, _owned_archetypes, _fail),
    do: :ok

  defp validate_kungfu_condition_names!(conditions, {:kungfu, name}, owned_archetypes, fail) do
    Enum.each(conditions, fn %{fact: fact, op: op, value: value} ->
      if MapSet.member?(@archetype_facts, fact) do
        values = if op in ["in", "not_in"], do: value, else: [value]
        foreign = Enum.reject(values, &MapSet.member?(owned_archetypes, &1))

        if foreign != [] do
          allowed = owned_archetypes |> MapSet.to_list() |> Enum.sort()

          fail.(
            "kungfu #{name} archetype comparison #{fact} #{op} #{inspect(value)} names " <>
              "foreign archetype(s) #{Enum.map_join(foreign, ", ", &inspect/1)}; " <>
              "allowed names: #{Enum.join(allowed, ", ")}"
          )
        end
      end
    end)
  end

  defp policy_scope_matches?(rail, db, call) do
    who? =
      case participant_entries(db, call) do
        [_ | _] = participants ->
          participants_match?(rail, db, participants)

        [] ->
          if rail.owner == :substrate,
            do: true,
            else: zero_agent_belongs?(rail, db, call)
      end

    who? and where_matches?(rail, db, call)
  rescue
    error ->
      log_rule_failure("policy scope evaluation failed", error)
      false
  end

  # Who: every participant must pass. Without a `roles` list this is exactly
  # agent-type matching; with one, a participant also passes by holding a
  # matching role at this moment.
  defp participants_match?(rail, db, participants) do
    case Map.get(rail, :roles, []) do
      [] ->
        Tightbeam.RailScope.matches_agents?(
          rail.archetypes,
          Enum.map(participants, &elem(&1, 1))
        )

      roles ->
        Tightbeam.RailScope.matches_participants?(
          rail.archetypes,
          roles,
          Enum.map(participants, fn {key, archetype} ->
            %{archetype: archetype, roles: SubtreeScope.held_roles(db, key)}
          end)
        )
    end
  end

  # Where: a rule anchored to a role covers only work owed to that role's
  # current holder or to a session under it. An unanchored rule covers all.
  defp where_matches?(rail, db, call) do
    case Map.get(rail, :scope_role) do
      nil -> true
      role -> SubtreeScope.covers?(db, role, scope_refs(db, call))
    end
  end

  defp scope_refs(db, call) do
    params = Map.get(call, :params, %{}) || %{}
    param = fn key -> present(Map.get(params, key) || Map.get(params, Atom.to_string(key))) end

    caller =
      case Map.get(call, :principal) do
        {:session, key} when is_binary(key) -> key
        _ -> nil
      end

    case call do
      %{edge: :row_commit, transition: transition} when is_map(transition) ->
        domain = Map.get(transition, :domain) || Map.get(transition, "domain")
        row_id = Map.get(transition, :row_id) || Map.get(transition, "row_id")

        {assignment_id, work_item_id} =
          row_scope_ids(db, domain, row_id, param.(:assignment_id), param.(:work_item_id))

        %{assignment_id: assignment_id, work_item_id: work_item_id, caller: caller}

      %{verb: verb} when verb in ["assign", "dispatch"] ->
        # The assignment does not exist yet; its opener is the caller. A
        # person or process opening it leaves the holder as its owner.
        %{caller: caller || param.(:session_key) || param.(:holder_key) || call[:session_key]}

      _ ->
        %{
          assignment_id: param.(:assignment_id),
          work_item_id: param.(:work_item_id),
          caller: caller
        }
    end
  end

  defp row_scope_ids(_db, "assignment", id, _assignment_id, _work_item_id) when is_binary(id),
    do: {id, nil}

  defp row_scope_ids(_db, "work_item", id, _assignment_id, _work_item_id) when is_binary(id),
    do: {nil, id}

  defp row_scope_ids(db, domain, id, assignment_id, work_item_id)
       when domain in ["attest", "artifact", "decision_request"] and is_binary(id) do
    sql =
      case domain do
        "attest" ->
          "SELECT assignmentId, NULL FROM attests WHERE id=?1"

        "artifact" ->
          "SELECT producedByAssignmentId, workItemId FROM artifacts WHERE artifactId=?1"

        "decision_request" ->
          "SELECT assignmentId, NULL FROM decision_requests WHERE id=?1"
      end

    case DB.query(db, sql, [id]) do
      {:ok, [[row_assignment, row_work_item]]} ->
        if domain == "artifact",
          do: {nil, present(row_work_item) || work_item_id},
          else: {present(row_assignment) || assignment_id, work_item_id}

      _ ->
        {assignment_id, work_item_id}
    end
  end

  defp row_scope_ids(_db, _domain, _id, assignment_id, work_item_id),
    do: {assignment_id, work_item_id}

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  # Each participant as {session_key | nil, archetype}. A spawn's new session
  # has no key yet.
  defp participant_entries(db, call) do
    principal_keys =
      case Map.get(call, :principal) do
        {:session, key} when is_binary(key) -> [key]
        _ -> []
      end

    params = Map.get(call, :params, %{}) || %{}

    explicit_keys =
      [
        :session_key,
        :holder_key,
        :parent_session_key,
        :new_parent_session_key,
        :delivery_owner_session_key,
        :target_session
      ]
      |> Enum.flat_map(fn key ->
        case Map.get(params, key) || Map.get(params, Atom.to_string(key)) do
          value when is_binary(value) and value != "" -> [value]
          _ -> []
        end
      end)

    target_keys =
      case Map.get(call, :session_key) do
        key when is_binary(key) and key != "" -> [key]
        _ -> []
      end

    assignment_keys =
      if Map.get(call, :verb) == "assign" do
        []
      else
        assignment_id = Map.get(params, :assignment_id) || Map.get(params, "assignment_id")

        case assignment_holder(db, assignment_id) do
          key when is_binary(key) -> [key]
          _ -> []
        end
      end

    session_archetypes =
      (principal_keys ++ explicit_keys ++ target_keys ++ assignment_keys)
      |> Enum.uniq()
      |> Enum.map(&{&1, session_archetype(db, &1)})

    spawn_archetypes =
      if Map.get(call, :verb) == "spawn" do
        [{nil, spawn_archetype(db, params)}]
      else
        []
      end

    session_archetypes ++ spawn_archetypes
  end

  defp session_archetype(db, key) do
    session =
      case db do
        %DB.Txn{} = txn -> Org.get_in_txn(txn, key)
        _ -> Org.get(db, key)
      end

    if session, do: session.archetype, else: nil
  end

  defp assignment_holder(_db, id) when not is_binary(id), do: nil

  defp assignment_holder(db, id) do
    case DB.query(db, "SELECT holderKey FROM assignments WHERE id=?1", [id]) do
      {:ok, [[key]]} -> key
      {:error, reason} -> log_rule_failure("assignment holder lookup failed", reason)
      _ -> nil
    end
  end

  defp spawn_archetype(db, params) do
    raw =
      Map.get(params, :archetype) || Map.get(params, "archetype") ||
        Org.get_setting(db, "default-archetype") || "default"

    case Tightbeam.Archetypes.resolve(raw) do
      {:ok, archetype} ->
        archetype.name

      {:error, %{code: "qualified_archetype_required"}} ->
        nil

      {:error, %{code: "unknown_archetype"}} ->
        require Logger

        message =
          if is_binary(raw), do: "unknown archetype", else: "archetype name must be a string"

        Logger.warning("spawn archetype lookup failed (unknown_archetype): #{message}")
        nil

      {:error, reason} ->
        log_rule_failure("spawn archetype lookup failed", reason)
    end
  rescue
    error -> log_rule_failure("spawn archetype lookup failed", error)
  end

  defp effect_scope_matches?(rail, effect, db, call) do
    case effect_scope_result(rail, effect, db, call) do
      {:ok, matches?} ->
        matches?

      {:error, reason} ->
        log_rule_failure("rule #{rail.name} scope evaluation failed", reason)
        false
    end
  end

  defp effect_scope_result(rail, effect, db, call) do
    base = participant_entries(db, call)
    recipients = effect_recipient_entries(rail, effect, db, call)
    participants = base ++ recipients

    matches? =
      cond do
        participants != [] ->
          participants_match?(rail, db, participants)

        rail.owner == :substrate ->
          true

        true ->
          zero_agent_belongs?(rail, db, call)
      end

    {:ok, matches? and where_matches?(rail, db, call)}
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp effect_recipient_entries(rail, "notice", db, call) do
    case resolve_notice(db, call, rail) do
      {:ok, %{bound_session: key}} when is_binary(key) ->
        [{key, session_archetype(db, key)}]

      {:error, :unbound_role} ->
        log_rule_warning("notice recipient resolution refused: unbound_role")
        []

      {:error, token} when is_binary(token) ->
        log_rule_warning("notice recipient resolution refused: missing binding")
        []

      {:error, reason} ->
        log_rule_failure("notice recipient resolution failed", reason)
        []

      _ ->
        []
    end
  end

  defp effect_recipient_entries(%{remedy: remedy} = rail, "remedy", db, call)
       when is_map(remedy) do
    bindings = notice_bindings(db, call, rail)
    target = Map.get(remedy, :target, %{})

    case remedy.action do
      "spawn" ->
        value = interpolate_scope_value(target[:archetype], bindings)
        [{nil, spawn_archetype(db, %{archetype: value})}]

      action when action in ["wake", "assign"] ->
        case remedy_target_session(db, remedy, bindings, action) do
          key when is_binary(key) -> [{key, session_archetype(db, key)}]
          _ -> []
        end

      _ ->
        []
    end
  end

  defp effect_recipient_entries(_rail, _effect, _db, _call), do: []

  defp remedy_target_session(db, remedy, bindings, action) do
    target = Map.get(remedy, :target, %{})

    cond do
      is_binary(target[:target_session]) ->
        interpolate_scope_value(target.target_session, bindings)

      is_binary(target[:target_role]) ->
        role = interpolate_scope_value(target.target_role, bindings)

        case Roles.resolve(db, role) do
          {:ok, key, _fallback?} ->
            key

          {:error, %{code: "unknown_role"}} ->
            log_rule_warning("remedy role resolution refused: unknown_role")

          {:error, reason} ->
            log_rule_failure("remedy role resolution failed", reason)

          _ ->
            nil
        end

      action == "spawn" ->
        nil

      true ->
        nil
    end
  end

  defp interpolate_scope_value(value, bindings) when is_binary(value) do
    Regex.replace(~r/\{([^{}]+)\}/, value, fn _match, token ->
      case Map.get(bindings, String.to_existing_atom(token)) do
        nil -> ""
        value when is_binary(value) -> value
        value -> to_string(value)
      end
    end)
  rescue
    error -> log_rule_failure("rule scope binding interpolation failed", error)
  end

  defp interpolate_scope_value(value, _bindings), do: value

  defp zero_agent_belongs?(%{owner: {:kungfu, name}, base_dir: base_dir} = rail, db, call) do
    groups = interaction_record_session_groups(db, call)

    own_archetypes = owned_archetypes(base_dir, {:kungfu, name})
    roles = Map.get(rail, :roles, [])

    groups != [] and
      Enum.all?(groups, fn sessions ->
        sessions != [] and
          Enum.all?(sessions, fn key ->
            own? =
              case session_archetype(db, key) do
                archetype when is_binary(archetype) -> MapSet.member?(own_archetypes, archetype)
                _ -> false
              end

            # A role the kungfu names reaches its holder whatever the agent type.
            own? or
              (roles != [] and SubtreeScope.role_admits?(roles, SubtreeScope.held_roles(db, key)))
          end)
      end)
  end

  defp zero_agent_belongs?(_rail, _db, _call), do: false

  defp interaction_record_session_groups(db, %{edge: :row_commit, transition: transition})
       when is_map(transition) do
    domain = Map.get(transition, :domain) || Map.get(transition, "domain")
    row_id = Map.get(transition, :row_id) || Map.get(transition, "row_id")
    record_session_groups(db, domain, row_id)
  end

  defp interaction_record_session_groups(db, call) do
    params = Map.get(call, :params, %{}) || %{}
    verb = Map.get(call, :verb)

    case {verb, Map.get(params, :work_item_id) || Map.get(params, "work_item_id")} do
      {verb, id}
      when verb in ~w(work-item-update work-item-handoff work-item-icebox work-item-reopen work-item-close work-item-fail) and
             is_binary(id) ->
        record_session_groups(db, "work_item", id)

      _ ->
        []
    end
  end

  defp record_session_groups(_db, _domain, nil), do: []

  defp record_session_groups(db, domain, id) when is_binary(id) do
    {table, key, fields} =
      case domain do
        "work_item" -> {"work_items", "id", ["createdBySession", "deliveryOwnerSessionKey"]}
        "assignment" -> {"assignments", "id", ["openedBySession", "holderKey"]}
        "attest" -> {"attests", "id", ["bySession"]}
        "decision_request" -> {"decision_requests", "id", ["raiserSessionKey"]}
        "artifact" -> {"artifacts", "artifactId", ["createdBySession"]}
        "wake" -> {"wakes", "wakeId", ["creatorSessionKey"]}
        "turn" -> {"turns", "seq", ["sessionKey"]}
        _ -> {nil, nil, []}
      end

    if table do
      case DB.query(db, "SELECT #{Enum.join(fields, ",")} FROM #{table} WHERE #{key}=?1", [id]) do
        {:ok, [row]} ->
          [row |> Enum.filter(&is_binary/1) |> Enum.uniq()]

        {:error, reason} ->
          log_rule_failure("rule scope subject lookup failed", reason)
          []

        _ ->
          []
      end
    else
      []
    end
  end

  # A refused rule makes its verb unavailable only where the rule would have
  # applied. A kungfu's refused rule is confined to that kungfu's own archetypes
  # (the way a refused tool-call rail is); substrate and org-written rules stay
  # unavailable for everyone.
  #
  # With subtree rules on, a refused kungfu rule that names roles also closes
  # its verb for the current holders of those roles, and for no one else.
  defp unavailable_scope(base_dir, owner, roles \\ [])

  defp unavailable_scope(base_dir, {:kungfu, _name} = owner, roles) do
    %{
      owner: owner,
      base_dir: base_dir,
      archetypes: base_dir |> owned_archetypes(owner) |> MapSet.to_list() |> Enum.sort()
    }
    |> then(fn scope -> if roles == [], do: scope, else: Map.put(scope, :roles, roles) end)
  rescue
    error ->
      log_rule_failure("refused rule scope archetype loading failed", error)
      :all
  end

  defp unavailable_scope(_base_dir, _owner, _roles), do: :all

  # The roles a refused entry names, when it names a well-formed list of them.
  defp refused_entry_roles(entry) when is_map(entry) do
    if FeatureFlags.subtree_rules?() do
      try do
        SubtreeScope.parse!(Map.delete(entry, "scope"), &raise(ArgumentError, &1)).roles
      rescue
        error ->
          log_rule_failure("refused rule role scope parsing failed", error)
          []
      end
    else
      []
    end
  end

  defp refused_entry_roles(_entry), do: []

  # The owner of a broken file may itself be unreadable (an unreadable or
  # conflicting receipt); that leaves the verb unavailable for everyone.
  defp unavailable_scope_for_path(base_dir, path) do
    owner =
      Tightbeam.Identity.Provenance.owner_for_path(
        base_dir,
        Path.relative_to(path, Path.join(base_dir, "identity"))
      )

    unavailable_scope(base_dir, owner)
  rescue
    error ->
      log_rule_failure("refused rule scope provenance lookup failed", error)
      :all
  end

  defp mark_unavailable(verbs, source, scope) do
    unavailable = :persistent_term.get({__MODULE__, :unavailable_verbs})

    :persistent_term.put(
      {__MODULE__, :unavailable_verbs},
      Enum.reduce(verbs, unavailable, fn verb, acc ->
        Map.update(acc, verb, [{source, scope}], &[{source, scope} | &1])
      end)
    )
  end

  defp unavailable_source(db, call, verb) do
    entries = Map.get(:persistent_term.get({__MODULE__, :unavailable_verbs}, %{}), verb, [])

    Enum.find_value(entries, fn {source, scope} ->
      if unavailable_scope_applies?(scope, db, call), do: source
    end)
  end

  defp unavailable_scope_applies?(:all, _db, _call), do: true

  defp unavailable_scope_applies?(scope, db, call) do
    case participant_entries(db, call) do
      [_ | _] = participants ->
        participants_match?(scope, db, participants)

      [] ->
        zero_agent_belongs?(scope, db, call)
    end
  rescue
    # A scope that cannot be resolved keeps the verb closed.
    error ->
      log_rule_failure("refused rule scope evaluation failed", error)
      true
  end

  @doc false
  def compile_saved!(role, kind, definition, hash, revision \\ nil, check_bytes \\ nil) do
    snapshot = effective_snapshot()
    %{base_dir: base_dir, verbs: verbs} = snapshot.saved_rule_loader
    identifier = Base.url_encode64(definition["name"], padding: false)
    short_name = definition["name"]
    name = "saved:#{role}/#{short_name}"
    path = Path.join([base_dir, "identity", "saved-rules", role, "#{identifier}.toml"])

    case kind do
      "rule" ->
        definition =
          if check_bytes do
            update_in(definition, ["check"], &Map.put(&1, :published_bytes, check_bytes))
          else
            definition
          end

        rule =
          validate_rule!(path, 1, definition, verbs, base_dir, snapshot.revision, :substrate, [])

        Map.merge(rule, %{name: "#{name}@#{revision || hash}", notice_revision: revision || hash})

      kind when kind in ["reaction", "reminder"] ->
        family = "#{name}@#{revision || hash}"

        definition =
          if kind == "reminder", do: Map.put(definition, "name", family), else: definition

        case Tightbeam.RowReactions.Loader.compile!(
               %{kind => [definition]},
               path,
               base_dir,
               hash,
               hash,
               :substrate
             ) do
          [{:reaction, %{mode: :event} = rail}] ->
            provenance =
              Map.merge(rail.provenance, %{
                "content_sha256" => hash,
                "saved_rule_revision" => revision
              })

            %{rail | name: name, short_name: short_name, family: family, provenance: provenance}

          _ ->
            raise ArgumentError, "#{kind} is unavailable or is not an event reaction"
        end
    end
  end

  @doc false
  def validate_saved_statutes!(definitions) do
    snapshot = effective_snapshot()
    rules = snapshot.rules ++ definitions
    Enum.each(definitions, &validate_rule_graph!(&1, rules, snapshot.saved_rule_loader.verbs))
  end

  defp load_file!(path, valid_verbs, base_dir, identity_manifest_sha) do
    contents = File.read!(path)

    case Toml.decode(contents) do
      {:ok, manifest} when map_size(manifest) == 0 ->
        require Logger
        Logger.warning("rule file #{path} contains no rules, policies, or reactions; skipping")
        []

      {:ok, manifest} ->
        compile_file!(manifest, contents, path, valid_verbs, base_dir, identity_manifest_sha)

      {:error, error} ->
        raise %Toml.Error{reason: error, message: "#{path}: invalid TOML: #{inspect(error)}"}
    end
  end

  defp compile_file!(manifest, contents, path, valid_verbs, base_dir, identity_manifest_sha) do
    relative = Path.relative_to(path, Path.join(base_dir, "identity"))
    owner = Tightbeam.Identity.Provenance.owner_for_path(base_dir, relative)
    owned_archetypes = owned_archetypes(base_dir, owner)

    root_keys =
      if Tightbeam.FeatureFlags.subtree_rules?(),
        do: ["rule", "policy", "reaction", "reminder"],
        else: ["rule", "policy", "reaction"]

    unknown = unknown_keys(manifest, MapSet.new(root_keys))

    if unknown != [],
      do: raise(ArgumentError, "#{path}: unknown root keys: #{Enum.join(unknown, ", ")}")

    rules =
      case Map.fetch(manifest, "rule") do
        {:ok, rules} when is_list(rules) and rules != [] ->
          rules
          |> Enum.with_index(1)
          |> Enum.map(fn {rule, ordinal} ->
            try do
              {:rule,
               validate_rule!(
                 path,
                 ordinal,
                 rule,
                 valid_verbs,
                 base_dir,
                 identity_manifest_sha,
                 owner,
                 owned_archetypes
               )}
            rescue
              error ->
                log_rule_failure("rule entry validation unavailable", error)

                verb = if is_map(rule), do: Map.get(rule, "verb"), else: nil
                affected = if MapSet.member?(valid_verbs, verb), do: [verb], else: valid_verbs

                mark_unavailable(
                  affected,
                  path,
                  unavailable_scope(base_dir, owner, refused_entry_roles(rule))
                )

                Enum.each(affected, fn affected_verb ->
                  record_unavailable_verb(%{
                    verb: affected_verb,
                    file: diagnostic_file(path, base_dir),
                    name: if(is_map(rule), do: Map.get(rule, "name"), else: "##{ordinal}"),
                    reason: Exception.message(error)
                  })
                end)

                {:unavailable, path}
            end
          end)

        :error ->
          []

        _ ->
          raise ArgumentError, "#{path}: [[rule]] must be a non-empty array of tables"
      end

    policy_entries = Map.get(manifest, "policy", [])

    policies =
      case Map.fetch(manifest, "policy") do
        {:ok, policies} when is_list(policies) and policies != [] ->
          policies
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {policy, ordinal} ->
            if retired_policy?(policy) do
              require Logger

              record_skipped_policy(
                path,
                base_dir,
                Map.get(policy, "name"),
                "skipped: purpose #{Map.get(policy, "purpose")} is retired"
              )

              []
            else
              if unsupported_policy_purpose?(policy) do
                require Logger

                record_skipped_policy(
                  path,
                  base_dir,
                  Map.get(policy, "name"),
                  "unsupported purpose: #{inspect(Map.get(policy, "purpose"))}"
                )

                []
              else
                [
                  {:policy,
                   validate_policy!(
                     path,
                     ordinal,
                     policy,
                     base_dir,
                     identity_manifest_sha,
                     owner,
                     owned_archetypes
                   )}
                ]
              end
            end
          end)

        :error ->
          []

        _ ->
          raise ArgumentError, "#{path}: [[policy]] must be a non-empty array of tables"
      end

    reactions =
      Tightbeam.RowReactions.Loader.compile!(
        manifest,
        path,
        base_dir,
        identity_manifest_sha,
        contents
      )

    only_skipped_policies? =
      rules == [] and policy_entries != [] and
        Enum.all?(policy_entries, &(retired_policy?(&1) or unsupported_policy_purpose?(&1)))

    if rules == [] and policies == [] and reactions == [] and not only_skipped_policies?,
      do: raise(ArgumentError, "#{path}: must contain one or more [[rule]] or [[policy]] tables")

    rules ++ policies ++ reactions
  end

  @doc false
  def retired_policy?(policy),
    do:
      is_map(policy) and
        Map.get(policy, "purpose") in ~w(wait-effort-relief wait-verification-admission)

  defp unsupported_policy_purpose?(policy) when is_map(policy) do
    purpose = Map.get(policy, "purpose")
    purpose not in @policy_purposes
  end

  defp unsupported_policy_purpose?(_policy), do: false

  defp record_skipped_policy(path, base_dir, name, reason) do
    file = diagnostic_file(path, base_dir)
    separator = if String.starts_with?(reason, "skipped:"), do: " ", else: ": "
    warning = "#{file}: policy #{inspect(name)}#{separator}#{reason}"
    require Logger
    Logger.warning("#{path}: policy #{inspect(name)}#{separator}#{reason}")
    item = %{file: file, name: name, reason: reason, message: warning}

    update_diagnostics(fn diagnostics ->
      %{diagnostics | skipped_policies: [item | diagnostics.skipped_policies]}
    end)
  end

  defp record_unavailable_verb(diagnostic) do
    update_diagnostics(fn diagnostics ->
      update_in(diagnostics.unavailable_verbs, &[diagnostic | &1])
    end)
  end

  defp update_diagnostics(fun) do
    current =
      :persistent_term.get(@diagnostics_key, %{unavailable_verbs: [], skipped_policies: []})

    :persistent_term.put(@diagnostics_key, fun.(current))
  end

  defp diagnostic_file(path, law_base) do
    identity_root = Path.expand(Path.join(law_base, "identity"))
    relative = Path.relative_to(Path.expand(path), identity_root)

    if String.starts_with?(relative, "../"), do: Path.basename(path), else: relative
  end

  defp validate_policy!(
         path,
         ordinal,
         policy,
         base_dir,
         identity_manifest_sha,
         owner,
         owned_archetypes
       )
       when is_map(policy) do
    raw_name = Map.get(policy, "name")

    label =
      if valid_name?(raw_name), do: "policy #{inspect(raw_name)}", else: "policy ##{ordinal}"

    fail = fn message -> raise ArgumentError, "#{path}: #{label}: #{message}" end

    unknown = unknown_keys(policy, subtree_keys(@policy_keys))
    if unknown != [], do: fail.("unknown keys: #{Enum.join(unknown, ", ")}")
    unless valid_name?(raw_name), do: fail.("invalid or missing name: #{inspect(raw_name)}")

    purpose = Map.get(policy, "purpose")
    unless purpose in @policy_purposes, do: fail.("unsupported purpose: #{inspect(purpose)}")

    conditions = validate_policy_conditions!(Map.get(policy, "when"), fail)
    archetypes = validate_archetypes!(policy, owner, owned_archetypes, fail)
    subtree = subtree_declarations!(policy, owner, fail)
    archetypes = default_archetypes(policy, owner, archetypes)
    warn_omitted_archetypes(policy, owner, path, label)
    validate_kungfu_condition_names!(conditions, owner, owned_archetypes, fail)
    verification = validate_policy_verification!(purpose, Map.get(policy, "verification"), fail)
    evidence_memento = Map.get(policy, "evidence_memento")

    if purpose in ~w(attest-file-effect-evidence attest-operational-evidence) do
      Enum.each(conditions, fn %{fact: fact} ->
        unless fact in ~w(assignment.effect_kind assignment.declared_files_present) or
                 String.starts_with?(fact, "assignment.memento."),
               do: fail.("when uses a fact unavailable to attest evidence selection: #{fact}")
      end)
    end

    case purpose do
      "attest-file-effect-evidence" ->
        case Tightbeam.Mementos.declarations().names[evidence_memento] do
          %{many: true, records: records} ->
            unless "attest" in records,
              do: fail.("evidence_memento must name a declared many attest memento")

          _ ->
            fail.("evidence_memento must name a declared many attest memento")
        end

      _ ->
        unless is_nil(evidence_memento),
          do: fail.("evidence_memento is valid only for attest-file-effect-evidence")
    end

    %{
      name: Tightbeam.Identity.Provenance.qualify(owner, raw_name),
      short_name: raw_name,
      owner: owner,
      archetypes: archetypes,
      purpose: purpose,
      conditions: conditions,
      verification: verification,
      evidence_memento: evidence_memento,
      source: path,
      base_dir: base_dir,
      identity_manifest_sha: identity_manifest_sha
    }
    |> Map.merge(subtree)
  end

  defp validate_policy!(
         path,
         ordinal,
         _policy,
         _base_dir,
         _identity_manifest_sha,
         _owner,
         _owned_archetypes
       ),
       do: raise(ArgumentError, "#{path}: policy ##{ordinal}: policy must be a table")

  defp validate_policy_conditions!(conditions, fail) do
    unless is_list(conditions) and conditions != [] and Enum.all?(conditions, &is_map/1),
      do: fail.("when must be a non-empty list of condition tables")

    conditions
    |> Enum.with_index(1)
    |> Enum.map(fn {condition, index} -> validate_condition!(condition, index, fail) end)
  end

  defp validate_policy_verification!("wait-verification-admission", verification, fail)
       when is_map(verification) do
    unknown = unknown_keys(verification, @verification_keys)
    if unknown != [], do: fail.("verification has unknown keys: #{Enum.join(unknown, ", ")}")

    expected = %{
      "trigger" => "registration",
      "terminal" => "bound-verdict-or-obligation-terminal",
      "fallback" => "wake-due-at"
    }

    unless verification == expected,
      do:
        fail.(
          "verification must declare registration, bound-verdict-or-obligation-terminal, and wake-due-at"
        )

    expected
  end

  defp validate_policy_verification!("wait-verification-admission", _verification, fail),
    do: fail.("verification admission requires a verification table")

  defp validate_policy_verification!(_purpose, nil, _fail), do: nil

  defp validate_policy_verification!(_purpose, _verification, fail),
    do: fail.("verification is valid only for wait-verification-admission")

  defp validate_rule!(
         path,
         ordinal,
         rule,
         valid_verbs,
         base_dir,
         identity_manifest_sha,
         owner,
         owned_archetypes
       )
       when is_map(rule) do
    raw_name = Map.get(rule, "name")
    label = if valid_name?(raw_name), do: "rule #{inspect(raw_name)}", else: "rule ##{ordinal}"
    fail = fn message -> raise ArgumentError, "#{path}: #{label}: #{message}" end

    unknown = unknown_keys(rule, subtree_keys(@rule_keys))
    if unknown != [], do: fail.("unknown keys: #{Enum.join(unknown, ", ")}")
    unless valid_name?(raw_name), do: fail.("invalid or missing name: #{inspect(raw_name)}")

    verb = Map.get(rule, "verb")
    unless is_binary(verb) and String.trim(verb) != "", do: fail.("missing or blank verb")
    unless MapSet.member?(valid_verbs, verb), do: fail.("unknown verb: #{inspect(verb)}")

    text = Map.get(rule, "text")
    unless is_binary(text) and String.trim(text) != "", do: fail.("missing or blank text")
    validate_tokens!(text, fail)

    conditions = validate_conditions!(Map.get(rule, "deny_when"), fail)
    archetypes = validate_archetypes!(rule, owner, owned_archetypes, fail)
    subtree = subtree_declarations!(rule, owner, fail)
    archetypes = default_archetypes(rule, owner, archetypes)
    warn_omitted_archetypes(rule, owner, path, label)
    validate_kungfu_condition_names!(conditions, owner, owned_archetypes, fail)
    check = validate_check!(Map.get(rule, "check"), base_dir, owner, fail)

    if conditions == [] and is_nil(check),
      do: fail.("must carry at least one of deny_when or [rule.check]")

    edges = validate_edges!(Map.get(rule, "edges", ["verb"]), verb, fail)
    verbs = validate_rule_verbs!(Map.get(rule, "verbs"), verb, edges, valid_verbs, fail)

    effect =
      validate_effect!(Map.get(rule, "effect", "deny"), check, Map.has_key?(rule, "effect"), fail)

    filing_remedy? =
      effect == "remedy" and edges == ["row-commit"] and verb == "condition" and
        Enum.any?(conditions, fn condition ->
          condition.fact == "condition_fact.kind" and condition.op == "eq" and
            condition.value == "decision-request-filed"
        end)

    if "row-commit" in edges and effect != "notice" and not filing_remedy?,
      do: fail.(~s(edge "row-commit" requires effect = "notice" or a filing-gated remedy))

    effects = if check, do: Map.values(check.effects), else: [effect]
    notice = validate_notice!(Map.get(rule, "notice"), effect, fail)

    remedy =
      validate_remedy!(
        Map.get(rule, "remedy"),
        conditions,
        check,
        effects,
        fail,
        filing_remedy?
      )

    recurrence_suppression =
      validate_recurrence_suppression!(Map.get(rule, "recurrence_suppression"), fail)

    if "remedy" in effects and is_nil(remedy),
      do: fail.("effect remedy requires [rule.remedy]")

    if remedy && "remedy" not in effects,
      do: fail.("[rule.remedy] requires a remedy effect")

    if recurrence_suppression && is_nil(remedy),
      do: fail.("[rule.recurrence_suppression] requires a remedy effect and [rule.remedy]")

    external_producer = Map.get(rule, "external_producer", false)
    unless is_boolean(external_producer), do: fail.("external_producer must be a boolean")

    if external_producer and verdict_requirements(conditions) == [],
      do: fail.("external_producer is valid only on a verdict-fact gate")

    %{
      name: Tightbeam.Identity.Provenance.qualify(owner, raw_name),
      short_name: raw_name,
      owner: owner,
      archetypes: archetypes,
      verb: verb,
      verbs: verbs,
      text: String.trim(text),
      conditions: conditions,
      edges: edges,
      effect: effect,
      check: check,
      notice: notice,
      remedy: remedy,
      recurrence_suppression: recurrence_suppression,
      external_producer: external_producer,
      source: path,
      base_dir: base_dir,
      identity_manifest_sha: identity_manifest_sha
    }
    |> Map.merge(subtree)
  end

  defp validate_rule!(
         path,
         ordinal,
         _rule,
         _valid_verbs,
         _base_dir,
         _identity_manifest_sha,
         _owner,
         _owned_archetypes
       ) do
    raise ArgumentError, "#{path}: rule ##{ordinal}: rule must be a table"
  end

  defp validate_rule_verbs!(nil, verb, _edges, _valid_verbs, _fail), do: [verb]

  defp validate_rule_verbs!(verbs, verb, edges, valid_verbs, fail) when is_list(verbs) do
    cond do
      "row-commit" not in edges ->
        fail.("verbs is valid only on row-commit rules")

      verbs == [] or not Enum.all?(verbs, &is_binary/1) ->
        fail.("verbs must be a non-empty list of strings")

      Enum.uniq(verbs) != verbs ->
        fail.("verbs must not contain duplicates")

      not Enum.all?(verbs, &MapSet.member?(valid_verbs, &1)) ->
        fail.("verbs contains an unknown verb")

      verb not in verbs ->
        fail.("verbs must include the rule's verb")

      true ->
        verbs
    end
  end

  defp validate_rule_verbs!(_verbs, _verb, _edges, _valid_verbs, fail),
    do: fail.("verbs must be a list")

  defp validate_conditions!(nil, _fail), do: []

  defp validate_conditions!(conditions, fail) do
    unless is_list(conditions) and conditions != [] and Enum.all?(conditions, &is_map/1) do
      fail.("deny_when must be a non-empty list of condition tables")
    end

    conditions
    |> Enum.with_index(1)
    |> Enum.map(fn {condition, index} -> validate_condition!(condition, index, fail) end)
  end

  defp validate_predicate_conditions!(conditions, fail) do
    unless is_list(conditions) and conditions != [] do
      fail.("predicate conditions must be a non-empty list of condition objects")
    end
  end

  defp validate_recurrence_suppression!(nil, _fail), do: nil

  defp validate_recurrence_suppression!(declaration, fail) when is_map(declaration) do
    unknown = unknown_keys(declaration, @recurrence_keys)

    if unknown != [],
      do: fail.("recurrence_suppression has unknown keys: #{Enum.join(unknown, ", ")}")

    scope = Map.get(declaration, "scope")

    unless scope == "target_session_subject",
      do: fail.("recurrence_suppression scope must be target_session_subject")

    fingerprint = Map.get(declaration, "fingerprint")

    unless is_list(fingerprint) and fingerprint != [] and
             Enum.all?(fingerprint, &is_binary/1) and Enum.uniq(fingerprint) == fingerprint,
           do:
             fail.(
               "recurrence_suppression fingerprint must be a non-empty unique list of strings"
             )

    unless fingerprint == @recurrence_fingerprint,
      do:
        fail.(
          "recurrence_suppression fingerprint must be exactly #{inspect(@recurrence_fingerprint)}"
        )

    threshold = Map.get(declaration, "escalation_threshold")

    unless is_integer(threshold) and threshold >= 1,
      do: fail.("recurrence_suppression escalation_threshold must be an integer of at least 1")

    fallback = Map.get(declaration, "fallback")

    unless fallback == "operational_parent_then_main",
      do: fail.("recurrence_suppression fallback must be operational_parent_then_main")

    rearm = Map.get(declaration, "rearm")
    unless is_map(rearm), do: fail.("recurrence_suppression rearm must be a table")
    rearm_unknown = unknown_keys(rearm, @rearm_keys)

    if rearm_unknown != [],
      do:
        fail.("recurrence_suppression rearm has unknown keys: #{Enum.join(rearm_unknown, ", ")}")

    recovered_when =
      validate_rearm_conditions!(Map.get(rearm, "recovered_when"), "recovered_when", fail)

    recurred_when =
      validate_rearm_conditions!(Map.get(rearm, "recurred_when"), "recurred_when", fail)

    %{
      scope: scope,
      fingerprint: fingerprint,
      escalation_threshold: threshold,
      fallback: fallback,
      rearm: %{recovered_when: recovered_when, recurred_when: recurred_when}
    }
  end

  defp validate_recurrence_suppression!(_declaration, fail),
    do: fail.("recurrence_suppression must be a table")

  defp validate_rearm_conditions!(conditions, name, fail) do
    unless is_list(conditions) and conditions != [] and Enum.all?(conditions, &is_map/1),
      do:
        fail.("recurrence_suppression rearm #{name} must be a non-empty list of condition tables")

    conditions
    |> Enum.with_index(1)
    |> Enum.map(fn {condition, index} -> validate_condition!(condition, index, fail) end)
  end

  @doc false
  def condition_evidence(db, call, conditions) when is_list(conditions) do
    case evaluate_conditions(conditions, %{name: "recurrence-suppression"}, db, call, %{}) do
      {:match, cache} -> %{matched: true, facts: evidence_facts(conditions, cache)}
      {:no_match, cache} -> %{matched: false, facts: evidence_facts(conditions, cache)}
      {:error, fact} -> %{matched: false, facts: [{fact, :error}]}
    end
  end

  defp evidence_facts(conditions, cache) do
    Enum.map(conditions, fn condition ->
      {condition.fact, Map.get(cache, condition.fact, :not_evaluated)}
    end)
  end

  defp validate_edges!(edges, verb, fail) do
    unless is_list(edges) and edges != [] and
             Enum.all?(edges, &(&1 in ~w(verb turn-end row-commit))) and
             Enum.uniq(edges) == edges do
      fail.(~s(edges must be a non-empty subset of ["verb", "turn-end", "row-commit"]))
    end

    if "turn-end" in edges and verb != "attest",
      do: fail.(~s(edge "turn-end" is legal only for verb "attest"))

    edges
  end

  defp validate_effect!(effect, check, explicit?, fail) do
    unless effect in ~w(deny remedy escalate notice),
      do: fail.("effect must be one of deny, remedy, escalate, notice")

    if check && explicit?,
      do: fail.("effect is valid only on predicate-only statutes")

    effect
  end

  defp validate_notice!(nil, "notice", fail),
    do: fail.(~s(effect notice requires [rule.notice]))

  defp validate_notice!(nil, _effect, _fail), do: nil

  defp validate_notice!(notice, "notice", fail) when is_map(notice) do
    unknown = unknown_keys(notice, @notice_keys)
    if unknown != [], do: fail.("notice has unknown keys: #{Enum.join(unknown, ", ")}")

    targets = Enum.filter(~w(target_role target_session), &Map.has_key?(notice, &1))

    if length(targets) != 1,
      do: fail.("notice requires exactly one of target_role or target_session")

    prompt = Map.get(notice, "prompt")

    unless is_binary(prompt) and String.trim(prompt) != "",
      do: fail.("notice prompt must be nonblank")

    Enum.each(notice, fn {field, value} -> validate_interpolation!(field, value, fail) end)

    notice
    |> Map.new(fn {key, value} -> {String.to_atom(key), value} end)
  end

  defp validate_notice!(_notice, "notice", fail), do: fail.("notice must be a table")

  defp validate_notice!(_notice, _effect, fail),
    do: fail.(~s([rule.notice] requires effect = "notice"))

  defp check_identity_path(_base_dir, :substrate, script, _fail),
    do: Path.join(["rails", "scripts", script])

  defp check_identity_path(base_dir, {:kungfu, name} = owner, script, fail) do
    # A learned check travels with its bundle. Legacy receipts may still name
    # the flat path; both loading and execution use the selected identity path.
    candidates = ["kungfu/#{name}/rails/scripts/#{script}", "rails/scripts/#{script}"]

    Enum.find(candidates, fn relative ->
      Tightbeam.Identity.Provenance.owner_for_path(base_dir, relative) == owner
    end) || fail.("check script #{script} is not supplied by kungfu #{name}")
  end

  defp validate_check!(nil, _base_dir, _owner, _fail), do: nil

  defp validate_check!(check, base_dir, owner, fail) when is_map(check) do
    {published_bytes, check} = Map.pop(check, :published_bytes)
    unknown = unknown_keys(check, @check_keys)
    if unknown != [], do: fail.("check has unknown keys: #{Enum.join(unknown, ", ")}")

    script = Map.get(check, "script")
    unless valid_name?(script), do: fail.("check script has an invalid or missing name")

    identity_path = check_identity_path(base_dir, owner, script, fail)
    path = Path.join([base_dir, "identity", identity_path])

    if is_nil(published_bytes) do
      case File.stat(path) do
        {:ok, %File.Stat{type: :regular, mode: mode}} when (mode &&& 0o111) != 0 -> :ok
        _ -> fail.("check script must be an existing executable regular file: #{path}")
      end
    end

    returns = Map.get(check, "returns")

    unless is_list(returns) and returns != [] and Enum.all?(returns, &valid_name?/1) and
             Enum.uniq(returns) == returns do
      fail.("check returns must be a non-empty unique list of tokens")
    end

    timeout_ms = Map.get(check, "timeout_ms", 5_000)

    unless is_integer(timeout_ms) and timeout_ms in 1..60_000,
      do: fail.("check timeout_ms must be an integer in 1..60000")

    effects = Map.get(check, "effects")
    unless is_map(effects), do: fail.("check effects must be a table")

    unless Map.keys(effects) |> Enum.sort() == Enum.sort(returns),
      do: fail.("check effects must map every declared return and no others")

    unless Enum.all?(effects, fn {_token, effect} -> effect in ~w(allow deny remedy escalate) end),
           do: fail.("check effects must be one of allow, deny, remedy, escalate")

    %{
      script: script,
      identity_path: identity_path,
      returns: returns,
      timeout_ms: timeout_ms,
      effects: effects
    }
    |> then(fn check ->
      if published_bytes, do: Map.put(check, :published_bytes, published_bytes), else: check
    end)
  end

  defp validate_check!(_check, _base_dir, _owner, fail), do: fail.("check must be a table")

  defp validate_remedy!(nil, _conditions, _check, _effects, _fail, _filing?), do: nil

  defp validate_remedy!(remedy, conditions, check, effects, fail, filing?)
       when is_map(remedy) do
    unknown = unknown_keys(remedy, @remedy_keys)
    if unknown != [], do: fail.("remedy has unknown keys: #{Enum.join(unknown, ", ")}")

    action = Map.get(remedy, "action")

    unless action in ~w(assign wake spawn),
      do: fail.("remedy action must be assign, wake, or spawn")

    params = Map.get(remedy, "params", %{})
    unless is_map(params), do: fail.("remedy params must be a table")

    on_rule_denied = Map.get(remedy, "on_rule_denied", "block")

    unless on_rule_denied in ~w(block surface),
      do: fail.("remedy on_rule_denied must be block or surface")

    accountable_notice = Map.get(remedy, "accountable_notice", false)

    unless is_boolean(accountable_notice),
      do: fail.("remedy accountable_notice must be a boolean")

    if accountable_notice and action != "wake",
      do: fail.("remedy accountable_notice is valid only on a wake remedy")

    {required_top, allowed_top, required_params, allowed_params} =
      case action do
        "assign" ->
          {~w(target_role), ~w(target_role), ~w(subject), ~w(subject reviews files work_item)}

        "wake" ->
          {[], ~w(target_role target_session), ~w(prompt), ~w(prompt after at)}

        "spawn" ->
          {~w(name harness model), ~w(name harness model effort context archetype host), [],
           ~w(display)}
      end

    present_top =
      remedy
      |> Map.keys()
      |> Enum.filter(&(&1 not in ~w(action produces on_rule_denied accountable_notice params)))

    missing_top = required_top -- present_top
    if missing_top != [], do: fail.("remedy #{action} is missing #{Enum.join(missing_top, ", ")}")

    extra_top = present_top -- allowed_top

    if extra_top != [],
      do: fail.("remedy #{action} has invalid targets: #{Enum.join(extra_top, ", ")}")

    if action == "wake" and Enum.count(present_top, &(&1 in ~w(target_role target_session))) != 1,
      do: fail.("remedy wake requires exactly one of target_role or target_session")

    missing_params = required_params -- Map.keys(params)

    if missing_params != [],
      do: fail.("remedy #{action} params are missing #{Enum.join(missing_params, ", ")}")

    extra_params = Map.keys(params) -- allowed_params

    if extra_params != [],
      do: fail.("remedy #{action} has invalid params: #{Enum.join(extra_params, ", ")}")

    Enum.each(Map.take(remedy, present_top), fn {field, value} ->
      validate_interpolation!(field, value, fail)
    end)

    Enum.each(params, fn
      {"files", files} when is_list(files) ->
        Enum.each(files, &validate_interpolation!("files", &1, fail))

      {"files", _} ->
        fail.("remedy files must be a non-empty list")

      {field, value} ->
        validate_interpolation!(field, value, fail)
    end)

    requirements = verdict_requirements(conditions)
    produces = Map.get(remedy, "produces")

    cond do
      check && not is_nil(produces) ->
        fail.("script-effect remedy must omit produces")

      is_nil(check) and requirements == [] and artifact_requirements(conditions) == [] and
          not filing? ->
        fail.("predicate remedy requires a verdict-fact or artifact-fact gate")

      is_nil(check) and requirements == [] and not is_nil(produces) ->
        fail.("remedy produces is valid only on a verdict-fact gate")

      is_nil(check) and requirements != [] and not valid_verdict_kind?(produces) ->
        fail.("remedy produces must be a verdictKind required by the gate")

      is_nil(check) and requirements != [] and
          not Enum.any?(requirements, fn {_fact, kinds} -> produces in kinds end) ->
        fail.("remedy produces #{inspect(produces)} but the gate does not require it")

      true ->
        :ok
    end

    # An accountable-notice remedy records one ordinary notice; it does not create a
    # linked review assignment or require the linked-review remedy binding.
    if not accountable_notice and
         is_nil(check) and
         Enum.any?(requirements, fn {fact, kinds} ->
           fact in @linked_review_facts and produces in kinds
         end) and params["reviews"] != "{assignment_id}" do
      fail.("linked-review-fact remedy requires reviews = \"{assignment_id}\"")
    end

    if "remedy" not in effects, do: fail.("[rule.remedy] requires a remedy effect")

    %{
      action: action,
      produces: produces,
      on_rule_denied: on_rule_denied,
      accountable_notice: accountable_notice,
      target:
        remedy
        |> Map.take(allowed_top)
        |> Map.new(fn {key, value} -> {String.to_atom(key), value} end),
      params: Map.new(params, fn {key, value} -> {String.to_atom(key), value} end)
    }
  end

  defp validate_remedy!(_remedy, _conditions, _check, _effects, fail, _filing?),
    do: fail.("remedy must be a table")

  defp validate_interpolation!(field, value, fail) when field in @embedded_fields do
    unless is_binary(value), do: fail.("remedy #{field} must be a string")
    validate_tokens!(value, fail)
  end

  defp validate_interpolation!("files", value, fail) do
    unless is_binary(value), do: fail.("remedy files entries must be strings")
    validate_whole_interpolation("files", value, fail)
  end

  defp validate_interpolation!(field, value, fail) when field in @whole_fields do
    validate_whole_interpolation(field, value, fail)
  end

  defp validate_whole_interpolation(field, value, fail) when is_binary(value) do
    validate_tokens!(value, fail)

    if Regex.match?(~r/\{[^{}]+\}/, value) and
         not Regex.match?(~r/^\{[a-z_]+\}$/, value) do
      fail.("remedy #{field} must be a whole token or literal")
    end
  end

  defp validate_whole_interpolation(field, value, _fail)
       when field in ~w(after at) and is_integer(value),
       do: :ok

  defp validate_whole_interpolation(field, _value, fail),
    do: fail.("remedy #{field} must be a whole token or literal")

  defp validate_tokens!(value, fail) do
    tokens =
      Regex.scan(~r/\{([^{}]+)\}/, value, capture: :all_but_first)
      |> List.flatten()

    case Enum.find(tokens, &(&1 not in binding_tokens())) do
      nil -> :ok
      token -> fail.("remedy uses unknown binding token {#{token}}")
    end
  end

  defp valid_verdict_kind?(kind) when is_binary(kind) do
    max = Application.get_env(:tightbeam, :max_verdict_kind_len, 64)
    String.length(kind) in 1..max and Regex.match?(@name_re, kind)
  end

  defp valid_verdict_kind?(_kind), do: false

  @doc false
  def fact_type(fact), do: Map.get(@facts, fact) || Tightbeam.MementoFacts.type(fact)

  @doc false
  def archetype_fact?(fact), do: MapSet.member?(@archetype_facts, fact)

  defp validate_condition!(condition, index, fail) do
    unknown = unknown_keys(condition, @condition_keys)

    if unknown != [],
      do: fail.("condition ##{index} has unknown keys: #{Enum.join(unknown, ", ")}")

    for key <- ["fact", "op", "value"] do
      unless Map.has_key?(condition, key), do: fail.("condition ##{index} is missing #{key}")
    end

    fact = Map.get(condition, "fact")
    op = Map.get(condition, "op")
    value = Map.get(condition, "value")

    if is_binary(fact) do
      try do
        ObligationFacts.register!(fact)
      rescue
        error in ArgumentError -> fail.(error.message)
      end
    end

    type = fact_type(fact)

    if is_nil(type), do: fail.("condition ##{index} has unknown fact: #{inspect(fact)}")

    unless op in @operators or
             (op in @subtree_operators and Tightbeam.FeatureFlags.subtree_rules?()),
           do: fail.("condition ##{index} has unknown op: #{inspect(op)}")

    validate_value!(type, op, value, index, fail)
    %{fact: fact, op: op, value: value}
  end

  defp validate_value!(type, "contains", value, index, fail) do
    unless type in [:string, {:list, :string}],
      do: fail.("condition ##{index} operator contains is invalid for #{inspect(type)}")

    unless (is_binary(value) or (is_list(value) and value != [])) and
             Enum.all?(List.wrap(value), &(is_binary(&1) and &1 != "")),
           do: fail.("condition ##{index} value must be nonempty text or a non-empty list of it")
  end

  defp validate_value!({:list, :string}, op, value, index, fail) do
    unless op in ~w(in not_in),
      do: fail.("condition ##{index} operator #{op} is invalid for a list fact")

    validate_nonempty_flat_list!(value, :string, index, fail)
  end

  defp validate_value!(type, op, value, index, fail) when op in ~w(eq ne) do
    unless typed?(value, type), do: fail.("condition ##{index} value does not match #{type}")
  end

  defp validate_value!(:int, op, value, index, fail) when op in ~w(gt gte lt lte) do
    unless is_integer(value), do: fail.("condition ##{index} value must be an integer")
  end

  defp validate_value!(type, op, value, index, fail) when op in ~w(gt gte lt lte) do
    fail.("condition ##{index} operator #{op} is invalid for #{type}")
    value
  end

  defp validate_value!(type, op, value, index, fail) when op in ~w(in not_in) do
    validate_nonempty_flat_list!(value, type, index, fail)
  end

  defp validate_nonempty_flat_list!(value, type, index, fail) do
    unless is_list(value) and value != [] and Enum.all?(value, &typed?(&1, type)) do
      fail.("condition ##{index} value must be a non-empty flat list of #{type} values")
    end
  end

  defp typed?(value, :string), do: is_binary(value)
  defp typed?(value, :bool), do: is_boolean(value)
  defp typed?(value, :int), do: is_integer(value)

  defp valid_name?(name), do: is_binary(name) and Regex.match?(@name_re, name)

  defp unknown_keys(map, allowed) do
    map
    |> Map.keys()
    |> MapSet.new()
    |> MapSet.difference(allowed)
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp validate_rule_graph!(rule, rules, verbs) do
    validate_producer_existence!(rule)
    validate_remedy_reachability!(rule, rules, verbs)

    if rule.remedy && not escaping_static_producer?(rule),
      do: validate_producer_cycles!(rule, rules)
  end

  defp validate_producer_existence!(%{check: check}) when not is_nil(check), do: :ok

  defp validate_producer_existence!(rule) do
    Enum.each(verdict_requirements(rule.conditions), fn {fact, kinds} ->
      covered? = rule.external_producer or remedy_covers?(rule.remedy, fact, kinds)

      unless covered? do
        raise ArgumentError,
              "#{rule.source}: rule #{inspect(rule.name)}: F1 unsatisfied verdict gate #{fact}; no producer for #{Enum.join(kinds, ", ")}"
      end
    end)
  end

  defp remedy_covers?(nil, _fact, _kinds), do: false

  defp remedy_covers?(remedy, fact, kinds) do
    remedy.produces in kinds and
      (fact not in @linked_review_facts or remedy.params[:reviews] == "{assignment_id}")
  end

  defp validate_remedy_reachability!(%{remedy: nil}, _rules, _valid_verbs), do: :ok

  defp validate_remedy_reachability!(rule, rules, valid_verbs) do
    action = rule.remedy.action

    unless MapSet.member?(valid_verbs, action) do
      raise ArgumentError,
            "#{rule.source}: rule #{inspect(rule.name)}: F2 handler #{inspect(action)} cannot admit remedy statute #{inspect(rule.name)}"
    end

    case Enum.find(rules, &provable_blocker?(&1, rule)) do
      nil ->
        :ok

      blocker ->
        raise ArgumentError,
              "#{rule.source}: rule #{inspect(rule.name)}: F2 remedy statute #{inspect(rule.name)} is blocked by statute #{inspect(blocker.name)}"
    end
  end

  defp provable_blocker?(candidate, remedy_rule) do
    candidate.verb == remedy_rule.remedy.action and
      is_nil(candidate.remedy) and
      is_nil(candidate.check) and
      candidate.effect == "deny" and
      candidate.conditions != [] and
      Enum.all?(candidate.conditions, &fixed_condition_true?(&1, remedy_rule.remedy))
  end

  defp fixed_condition_true?(
         %{fact: "caller.origin_class", op: op, value: value},
         _remedy
       ) do
    compare("remedy", op, value)
  end

  defp fixed_condition_true?(_condition, _remedy), do: false

  defp validate_producer_cycles!(rule, rules) do
    remedy_rules =
      Enum.filter(
        rules,
        &(not is_nil(&1.remedy) and not escaping_static_producer?(&1))
      )

    walk_producer_chain!(rule, rule, remedy_rules, [rule.name])
  end

  defp escaping_static_producer?(%{external_producer: true}), do: true

  # A statute whose gate requirements are all artifact requirements escapes the
  # chain walk: `artifact-record` is a constitutional verb available to every
  # session, so the requirement is statically satisfiable without any producer.
  defp escaping_static_producer?(rule) do
    verdict_requirements(rule.conditions) == [] and
      artifact_requirements(rule.conditions) != []
  end

  defp walk_producer_chain!(root, current, rules, path) do
    next_rules = Enum.filter(rules, &(&1.verb == current.remedy.action))

    Enum.each(next_rules, fn next ->
      if next.name in path do
        raise ArgumentError,
              "#{root.source}: rule #{inspect(root.name)}: F2 producer cycle between statutes #{inspect(current.name)} and #{inspect(next.name)}"
      else
        walk_producer_chain!(root, next, rules, [next.name | path])
      end
    end)
  end

  defp verdict_requirements(conditions) do
    Enum.flat_map(conditions, fn
      %{fact: fact, op: "not_in", value: kinds} when fact in @verdict_facts ->
        [{fact, kinds}]

      _ ->
        []
    end)
  end

  defp artifact_requirements(conditions) do
    Enum.flat_map(conditions, fn
      %{fact: "assignment.artifact_kinds", op: "not_in", value: kinds} ->
        [{"assignment.artifact_kinds", kinds}]

      _ ->
        []
    end)
  end

  defp decide_rules([], _db, _call, _cache, to_close, to_consume),
    do: {:allow, Enum.reverse(to_close), Enum.reverse(to_consume)}

  defp decide_rules([rule | rest], db, call, cache, to_close, to_consume) do
    case evaluate_conditions(rule.conditions, rule, db, call, cache) do
      {:no_match, cache} ->
        # Recovery is also a rail effect: an out-of-scope rule cannot close an episode.
        to_close =
          if rule.remedy && effect_scope_matches?(rule, rule.effect, db, call),
            do: maybe_close(rule, db, call, to_close),
            else: to_close

        decide_rules(rest, db, call, cache, to_close, to_consume)

      {:error, fact} ->
        # A demanded fact failure remains a failure, unless scope proves this
        # rule cannot affect the interaction. Preserve the fact diagnostic if
        # the same unavailable database also prevents resolving scope.
        case effect_scope_result(rule, rule.effect, db, call) do
          {:ok, false} ->
            decide_rules(rest, db, call, cache, to_close, to_consume)

          _ ->
            error =
              denial_error(rule, call, "rule_denied", nil)
              |> Map.merge(%{
                code: "rule_error",
                fact: fact,
                message: "#{rule.name}: failed to compute #{fact}"
              })

            {{:deny, error}, Enum.reverse(to_close), Enum.reverse(to_consume)}
        end

      {:match, cache} ->
        case effect_scope_result(rule, rule.effect, db, call) do
          {:ok, true} ->
            evaluate_reached_rule(rule, rest, db, call, cache, to_close, to_consume)

          {:ok, false} ->
            decide_rules(rest, db, call, cache, to_close, to_consume)

          {:error, reason} ->
            log_rule_failure("rule #{rule.name} scope evaluation failed", reason)

            error =
              denial_error(rule, call, "scope_unavailable", nil)
              |> Map.merge(%{
                code: "rule_error",
                fact: "rail.scope",
                message: "#{rule.name}: failed to resolve rail scope"
              })

            {{:deny, error}, Enum.reverse(to_close), Enum.reverse(to_consume)}
        end
    end
  end

  defp evaluate_reached_rule(rule, rest, db, call, cache, to_close, to_consume) do
    case rule.check do
      nil ->
        fold_effect(rule.effect, rule, rest, db, call, cache, to_close, to_consume, nil)

      _check ->
        case fetch_fact("$assignment", db, call, cache) do
          {:ok, assignment, cache} ->
            # Minted BEFORE the sensor looks. That ordering is the whole fix: a verdict may
            # only authorize closing episodes that already existed when its check started,
            # so a malfunction landing during or after this run — fresh or attach — cannot
            # be swept by it, however long the actor takes to enact. A cutoff taken after
            # the verdict could always grow to cover events the verdict never saw, which is
            # what two rounds of review kept finding. `nil` means nothing is open to
            # recover. Minting touches no episode state, so `decide` stays effect-free.
            position = RailEpisodes.evaluating(db, rule.name)

            case RailScript.run(db, rule.base_dir, rule, call, assignment) do
              # The sensor answered. Whatever the token maps to — allow or a genuine deny —
              # this statute's check is rendering verdicts again, which IS the repair for
              # any malfunction episode it left open (§A3). The close rides `to_close`
              # because it is an EFFECT and `decide` is effect-free on enforcement (§B):
              # the actors own it, at both edges, whatever the fold decides afterwards. The
              # read is what keeps `to_close` a list of work rather than a no-op on every
              # healthy check — the same shape `maybe_close/4` uses for remedy episodes.
              {:ok, token, exit_class} ->
                fold_effect(
                  rule.check.effects[token],
                  rule,
                  rest,
                  db,
                  call,
                  cache,
                  recovery(rule, position, to_close),
                  to_consume,
                  exit_class
                )

              # Everything else is a MALFUNCTION, not a verdict (§A3, the operator 2026-07-29,
              # generalized under dark-factory doctrine): a clock, a crash, a containment
              # refusal, a token outside the declared set, or one of the four paths that
              # reached a deny with nothing observed at all. A clock or a crash decided,
              # not a mind. The deny is byte-identical to what it always was — same reason,
              # same exit class, same legibility payload — and the event ALSO goes to the
              # escalation engine so a mind adjudicates the sensor instead of the deny
              # recurring silently on every retry. Only a declared token mapped to `deny`
              # above stays a bare deny; that one is the sensor answering.
              {:error, reason, exit_class} ->
                malfunction(rule, call, reason, exit_class, to_close, to_consume)
            end

          # The invocation context could not be resolved, so NO script was spawned — the
          # third `unreported` row of §A3's table, and a malfunction like the rest of it.
          # It recorded `error:1` until now: a child exit asserted for a child that never
          # existed, byte-identical to a script that really did exit 1. That is the task
          # #43 fabrication, surviving here because it sits a level above `rail_script.ex`
          # where the rest of it was cleaned out. The class no observation carried is
          # exactly what `unreported` exists to say.
          :error ->
            malfunction(rule, call, "script_error", "unreported", to_close, to_consume, true)
        end
    end
  end

  defp fold_effect(effect, rule, rest, db, call, cache, to_close, to_consume, exit_class) do
    fold_effect_matched(effect, rule, rest, db, call, cache, to_close, to_consume, exit_class)
  end

  defp fold_effect_matched(
         "allow",
         rule,
         rest,
         db,
         call,
         cache,
         to_close,
         to_consume,
         _exit_class
       ),
       do:
         decide_rules(
           rest,
           db,
           call,
           cache,
           maybe_close(rule, db, call, to_close),
           to_consume
         )

  defp fold_effect_matched(
         "notice",
         rule,
         rest,
         db,
         call,
         cache,
         to_close,
         to_consume,
         _exit_class
       ) do
    evidence = evidence_facts(rule.conditions, cache)

    decide_rules(
      rest,
      db,
      call,
      cache,
      [{:notice, rule, call, evidence} | maybe_close(rule, db, call, to_close)],
      to_consume
    )
  end

  defp fold_effect_matched(
         "deny",
         rule,
         _rest,
         db,
         call,
         _cache,
         to_close,
         to_consume,
         exit_class
       ) do
    error = denial_error(rule, call, "rule_denied", exit_class, notice_bindings(db, call, rule))
    {{:deny, error}, Enum.reverse(to_close), Enum.reverse(to_consume)}
  end

  defp fold_effect_matched(
         "remedy",
         rule,
         _rest,
         _db,
         call,
         _cache,
         to_close,
         to_consume,
         exit_class
       ) do
    error = denial_error(rule, call, "remedy_fired", exit_class)

    {{:remedy, rule, gated_ref(call), error}, Enum.reverse(to_close), Enum.reverse(to_consume)}
  end

  defp fold_effect_matched(
         "escalate",
         rule,
         rest,
         db,
         call,
         cache,
         to_close,
         to_consume,
         exit_class
       ) do
    ctx = %{
      question: rule.text,
      error: denial_error(rule, call, "escalated", exit_class)
    }

    case Escalation.resolve(db, call, rule) do
      :allow ->
        decide_rules(rest, db, call, cache, to_close, to_consume)

      {:allow, ruling_id} ->
        decide_rules(rest, db, call, cache, to_close, [ruling_id | to_consume])

      {:deny, error} ->
        error = enrich_denial(error, rule, call, "rule_denied", exit_class)
        {{:deny, error}, Enum.reverse(to_close), Enum.reverse(to_consume)}

      {:needs_request, dr_id} ->
        {{:escalate, rule, ctx, dr_id}, Enum.reverse(to_close), Enum.reverse(to_consume)}
    end
  end

  # The one shape every malfunction takes, so the two sites that reach one cannot drift:
  # the deny is byte-identical to what it always was, and the summons rides beside it.
  defp malfunction(
         rule,
         call,
         reason,
         exit_class,
         to_close,
         to_consume,
         source_unavailable \\ false
       ) do
    ctx = %{
      question: malfunction_question(rule, reason, exit_class),
      error: denial_error(rule, call, reason, exit_class),
      episode_key: exit_class,
      source_unavailable: source_unavailable
    }

    {{:deny_escalate, rule, ctx}, Enum.reverse(to_close), Enum.reverse(to_consume)}
  end

  # What the summoned mind is asked. It names the statute, the reason code, and the exit
  # class, because those are what separate the available repairs: raise the ceiling, fix
  # the script, repair the host, or reclassify the check as work.
  defp malfunction_question(rule, reason, exit_class) do
    "#{rule.name}: #{rule.text}\n" <>
      "The check rendered no verdict — denied #{reason}, script_exit_class " <>
      "#{exit_class}. A malfunction may bound a call; it may never be the last word on work."
  end

  defp denial_error(rule, call, reason, script_exit_class, bindings \\ %{}) do
    %{
      code: "rule_denied",
      rule: rule.name,
      edge: edge(call),
      reason: reason,
      script_exit_class: script_exit_class,
      ref: gated_ref(call),
      producer: nil,
      identity_manifest_sha: rule.identity_manifest_sha,
      message: "#{rule.name}: #{render_rule_text(rule.text, bindings)}"
    }
  end

  defp render_rule_text(text, bindings) do
    Regex.replace(~r/\{([^{}]+)\}/, text, fn _match, token ->
      case Map.get(bindings, String.to_existing_atom(token)) do
        nil -> "none"
        value when is_binary(value) -> value
        value -> to_string(value)
      end
    end)
  end

  defp enrich_denial(error, rule, call, reason, script_exit_class) do
    denial_error(rule, call, reason, script_exit_class) |> Map.merge(error)
  end

  defp edge(call) do
    case Map.get(call, :edge, :verb) do
      :turn_end -> "turn-end"
      :row_commit -> "row-commit"
      _ -> "verb"
    end
  end

  @doc false
  def gated_ref(call) do
    params = Map.fetch!(call, :params)

    params[:assignment_id] || params["assignment_id"] || params[:reviews_assignment_id] ||
      params["reviews_assignment_id"] || params[:work_item_id] || params["work_item_id"]
  end

  # The position rides the entry so the ACTOR can hand recovery to the writer; the writer,
  # not this list and not SQL, decides which episodes the position covers. `nil` means the
  # statute had nothing open when the check started, so there is no recovery to schedule
  # and `to_close` stays empty.
  defp recovery(_rule, nil, to_close), do: to_close
  defp recovery(rule, position, to_close), do: [{:episodes, rule.name, position} | to_close]

  defp maybe_close(rule, db, call, to_close) do
    subject = gated_ref(call)

    if not is_nil(rule.remedy) and is_binary(subject) do
      case RailRemedy.live?(db, rule.name, subject) do
        nil -> to_close
        occurrence -> [{rule.name, subject, occurrence} | to_close]
      end
    else
      to_close
    end
  end

  defp evaluate_conditions([], _rule, _db, _call, cache), do: {:match, cache}

  defp evaluate_conditions([condition | rest], rule, db, call, cache) do
    case fetch_fact(condition.fact, db, call, cache) do
      {:ok, nil, cache} ->
        {:no_match, cache}

      {:ok, value, cache} ->
        if compare(value, condition.op, condition.value) do
          evaluate_conditions(rest, rule, db, call, cache)
        else
          {:no_match, cache}
        end

      :error ->
        {:error, condition.fact}
    end
  end

  defp fetch_fact(fact, db, call, cache) do
    case Map.fetch(cache, fact) do
      {:ok, value} -> {:ok, value, cache}
      :error -> compute_fact_safely(fact, db, call, cache)
    end
  end

  defp compute_fact_safely(fact, db, call, cache) do
    try do
      {value, cache} = compute_fact(fact, db, call, cache)
      {:ok, value, Map.put(cache, fact, value)}
    catch
      kind, reason ->
        log_rule_failure("rule fact #{fact} evaluation failed", {kind, reason})
        :error
    end
  end

  defp log_rule_failure(message, reason) do
    log_rule_warning("#{message}: #{ErrorDiagnostic.safe_log_summary(reason)}")
  end

  defp log_rule_load_failure(message, %File.Error{reason: reason}) when is_atom(reason) do
    log_rule_warning("#{message}: File.Error: #{reason}")
  end

  defp log_rule_load_failure(message, %Toml.Error{}) do
    log_rule_warning("#{message}: Toml.Error: invalid TOML")
  end

  defp log_rule_load_failure(message, error), do: log_rule_failure(message, error)

  defp log_rule_warning(message) do
    require Logger

    Logger.warning(ErrorDiagnostic.redact_text(message))
    nil
  end

  defp compute_fact("caller.origin_class", _db, call, cache),
    do: {origin_part(call.origin, :class), cache}

  defp compute_fact("caller.user", db, call, cache), do: caller_user(db, call, cache)

  defp compute_fact("caller.is_admin", db, call, cache) do
    with_dependency("caller.user", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      user, cache ->
        value =
          case Devices.user(db, user) do
            nil -> nil
            row -> row.is_admin
          end

        {value, cache}
    end)
  end

  defp compute_fact("caller.roles", db, %{principal: {:session, key}}, cache),
    do: {Roles.for_session(db, key), cache}

  defp compute_fact("caller.roles", db, call, cache) do
    case parse_origin(call.origin) do
      :malformed ->
        {nil, cache}

      {:user, _} ->
        {[], cache}

      {:process, _} ->
        {[], cache}

      {:remedy, _} ->
        {[], cache}

      {:agent, role_name} ->
        case Roles.get(db, role_name) do
          %{bound_session_key: key} when is_binary(key) ->
            case Org.get(db, key) do
              %{state: "active"} ->
                roles =
                  Roles.list(db)
                  |> Enum.filter(&(&1.bound_session_key == key))
                  |> Enum.map(& &1.name)

                {roles, cache}

              _ ->
                {[], cache}
            end

          _ ->
            {[], cache}
        end
    end
  end

  # The live session's provider, as its harness adapter supplied it. Nil for a
  # caller that is not a session.
  defp compute_fact("caller.provider", db, call, cache) do
    session = caller_session(db, call)
    {session && session.provider, cache}
  end

  defp compute_fact("caller.delivery_responsibility", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        value =
          case Map.get(call, :principal) do
            {:session, session_key} ->
              DeliveryResponsibilities.responsibility(db, session_key, work_item_id)

            _ ->
              "none"
          end

        {value, cache}
    end)
  end

  defp compute_fact("target.delivery_responsibility", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        value =
          case Map.get(call, :session_key) do
            session_key when is_binary(session_key) ->
              DeliveryResponsibilities.responsibility(db, session_key, work_item_id)

            _ ->
              nil
          end

        {value, cache}
    end)
  end

  defp compute_fact("target." <> field, db, call, cache) do
    with_dependency("$target", db, call, cache, fn target, cache ->
      key = if field == "owner", do: :owner_user_id, else: String.to_existing_atom(field)
      value = if target, do: Map.fetch!(target, key), else: nil
      {value, cache}
    end)
  end

  defp compute_fact("spawn.archetype", db, call, cache) do
    requested =
      if call.verb == "spawn" do
        Map.get(call.params, :archetype) || Org.get_setting(db, "default-archetype") || "default"
      end

    value =
      case requested && Tightbeam.Archetypes.resolve(requested) do
        {:ok, archetype} -> archetype.name
        _ -> nil
      end

    {value, cache}
  end

  defp compute_fact("spawn.itemless_ephemeral_caller_qualified", db, call, cache) do
    target_archetype =
      Map.get(call.params, :archetype) || Org.get_setting(db, "default-archetype") || "default"

    {DeliveryResponsibilities.qualified_itemless_ephemeral_spawn?(
       db,
       call,
       target_archetype
     ), cache}
  end

  defp compute_fact("org.live_sessions_owned_by_caller", db, call, cache) do
    with_dependency("caller.user", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      user, cache ->
        {:ok, [[count]]} =
          DB.query(db, "SELECT COUNT(*) FROM sessions WHERE ownerUserId=?1 AND state='active'", [
            user
          ])

        {count, cache}
    end)
  end

  defp compute_fact("caller.verb_count_24h", db, call, cache) do
    case parse_origin(call.origin) do
      :malformed ->
        {nil, cache}

      _ ->
        {EventLog.verb_count(
           db,
           call.origin,
           call.verb,
           System.system_time(:millisecond) - 86_400_000
         ), cache}
    end
  end

  defp compute_fact("attest.kind", _db, call, cache) do
    value =
      case {call.verb, Map.get(call.params, :kind)} do
        {"attest", kind} when is_binary(kind) -> kind
        _ -> nil
      end

    {value, cache}
  end

  defp compute_fact("assignment.verdicts", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache -> {nil, cache}
      assignment, cache -> {Assignments.verdict_kinds(db, assignment.id), cache}
    end)
  end

  defp compute_fact("assignment.is_producing_card", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache -> {nil, cache}
      assignment, cache -> {is_nil(assignment.reviews_assignment_id), cache}
    end)
  end

  defp compute_fact("assignment.effect_kind", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache -> {nil, cache}
      assignment, cache -> {assignment.effect_kind, cache}
    end)
  end

  defp compute_fact("assignment.declared_files_present", db, %{verb: "attest"} = call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      assignment, cache ->
        {:ok, [[present]]} =
          query(
            db,
            "SELECT EXISTS(SELECT 1 FROM assignment_files WHERE assignmentId = ?1)",
            [assignment.id]
          )

        {present == 1, cache}
    end)
  end

  defp compute_fact("assignment.declared_files_present", _db, _call, cache),
    do: {nil, cache}

  defp compute_fact("assignment.state", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache -> {nil, cache}
      assignment, cache -> {assignment.state, cache}
    end)
  end

  defp compute_fact("assignment.outcome", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache -> {nil, cache}
      assignment, cache -> {assignment.outcome, cache}
    end)
  end

  defp compute_fact("assignment.holder_noted_verdict_kinds", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      assignment, cache ->
        {:ok, rows} =
          DB.query(
            db,
            """
            SELECT DISTINCT verdictKind FROM attests
            WHERE assignmentId = ?1
              AND kind = 'verdict'
              AND bySession = ?2
              AND note IS NOT NULL
              AND length(trim(note)) > 0
            ORDER BY verdictKind
            """,
            [assignment.id, assignment.holder_key]
          )

        {Enum.map(rows, fn [kind] -> kind end), cache}
    end)
  end

  defp compute_fact("assignment.independent_verdict_kinds", db, call, cache) do
    with_dependency("$verdict_authors", db, call, cache, fn
      nil, cache -> {nil, cache}
      authors, cache -> {distinct_verdict_kinds(authors), cache}
    end)
  end

  defp compute_fact("assignment.qualifying_review_verdict_kinds", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      assignment, cache ->
        {Assignments.qualifying_review_verdict_kinds(db, assignment.id, assignment.holder_key),
         cache}
    end)
  end

  defp compute_fact("assignment.holder_providers", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache -> {nil, cache}
      assignment, cache -> {Assignments.holder_providers(db, assignment.id), cache}
    end)
  end

  defp compute_fact("assignment.cross_provider_review_verdict_kinds", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      assignment, cache ->
        with_dependency("assignment.holder_providers", db, call, cache, fn providers, cache ->
          {Assignments.cross_provider_review_verdict_kinds(
             db,
             assignment.id,
             assignment.holder_key,
             providers
           ), cache}
        end)
    end)
  end

  # The reviewer is the session being assigned the review, or the session filing
  # an attest on it. Only `assign` can open a linked review.
  defp compute_fact("review.same_provider", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn assignment, cache ->
      {reviewed_id, reviewer} =
        case {call.verb, assignment} do
          {_verb, nil} ->
            {nil, nil}

          {"assign", _reviewed} ->
            linked? =
              call.params[:reviews_assignment_id] || call.params["reviews_assignment_id"]

            {linked? && assignment.id, "target.provider"}

          {"attest", review} ->
            {review.reviews_assignment_id, "caller.provider"}

          _ ->
            {nil, nil}
        end

      if is_nil(reviewed_id) do
        {nil, cache}
      else
        with_dependency(reviewer, db, call, cache, fn provider, cache ->
          providers = Assignments.holder_providers(db, reviewed_id)
          {if(provider && providers, do: provider in providers), cache}
        end)
      end
    end)
  end

  defp compute_fact("assignment.qualifying_verification_verdict_kinds", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      assignment, cache ->
        {Assignments.qualifying_verification_verdict_kinds(
           db,
           assignment.id,
           assignment.holder_key,
           get_in(call, [:params, :commit_refs])
         ), cache}
    end)
  end

  defp compute_fact("assignment.artifact_kinds", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      assignment, cache ->
        {Artifacts.recorded_kinds(db, assignment.work_item_id, assignment.holder_key), cache}
    end)
  end

  defp compute_fact("assignment.holder_archetype", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache -> {nil, cache}
      assignment, cache -> {assignment.holder_archetype, cache}
    end)
  end

  defp compute_fact("assignment.caller_is_holder", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache -> {nil, cache}
      _assignment, cache when not is_map_key(call, :principal) -> {nil, cache}
      _assignment, cache when is_nil(call.principal) -> {nil, cache}
      assignment, cache -> {call.principal == {:session, assignment.holder_key}, cache}
    end)
  end

  defp compute_fact("work_item.is_bug", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        value =
          case DB.query(db, "SELECT isBug FROM work_items WHERE id = ?1", [work_item_id]) do
            {:ok, [[is_bug]]} -> is_bug == 1
            {:ok, []} -> nil
          end

        {value, cache}
    end)
  end

  defp compute_fact("work_item.state", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        value =
          case DB.query(db, "SELECT state FROM work_items WHERE id=?1", [work_item_id]) do
            {:ok, [[state]]} -> state
            {:ok, []} -> nil
          end

        {value, cache}
    end)
  end

  defp compute_fact("work_item.reference_state", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {"missing", cache}

      work_item_id, cache ->
        value =
          case DB.query(db, "SELECT 1 FROM work_items WHERE id=?1", [work_item_id]) do
            {:ok, [[1]]} -> "known"
            {:ok, []} -> "unknown"
          end

        {value, cache}
    end)
  end

  defp compute_fact("work_item.delivery_owner_ref", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        value =
          case DeliveryResponsibilities.current_owner(db, work_item_id) do
            %{"accountableSessionKey" => session_key} -> "session:" <> session_key
            nil -> nil
          end

        {value, cache}
    end)
  end

  defp compute_fact("work_item.has_delivery_owner", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {false, cache}

      work_item_id, cache ->
        {not is_nil(DeliveryResponsibilities.current_owner(db, work_item_id)), cache}
    end)
  end

  defp compute_fact("work_item.delivery_owner_state", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        value =
          case DeliveryResponsibilities.current_owner(db, work_item_id) do
            %{"deliveryState" => state} -> state
            nil -> nil
          end

        {value, cache}
    end)
  end

  defp compute_fact("decision_request.status", db, call, cache) do
    decision_id = Map.get(call.params, :decision_request_id)

    value =
      case DB.query(
             db,
             "SELECT status FROM decision_requests WHERE id=?1 AND ?2 IS NOT NULL",
             [decision_id, Map.get(call, :predicate_owner_user_id)]
           ) do
        {:ok, [[status]]} -> status
        {:ok, []} -> nil
      end

    {value, cache}
  end

  defp compute_fact("decision_request.addressed_principal", db, call, cache) do
    decision_id = Map.get(call.params, :decision_request_id)

    value =
      case DB.query(
             db,
             "SELECT expecterSessionKey,expecterUserId,ownerUserId FROM decision_requests WHERE id=?1 AND ?2 IS NOT NULL",
             [decision_id, Map.get(call, :predicate_owner_user_id)]
           ) do
        {:ok, [[session, _user, _owner]]} when is_binary(session) -> "session:" <> session
        {:ok, [[_session, user, _owner]]} when is_binary(user) -> "user:" <> user
        {:ok, [[_session, _user, owner]]} -> "user:" <> owner
        {:ok, []} -> nil
      end

    {value, cache}
  end

  defp compute_fact("work_item.witness_edge", _db, call, cache) do
    {get_in(call, [:predicate_bindings, "witnessEdge"]), cache}
  end

  defp compute_fact("decision_request.lifecycle_transition", _db, call, cache) do
    {get_in(call, [:predicate_bindings, "decisionRequestTransition"]), cache}
  end

  defp compute_fact("decision_request.lifecycle_status", _db, call, cache) do
    {get_in(call, [:predicate_bindings, "decisionRequestStatus"]), cache}
  end

  defp compute_fact("decision_request.lifecycle_resolver_principal", _db, call, cache) do
    {get_in(call, [:predicate_bindings, "decisionRequestResolverPrincipal"]), cache}
  end

  defp compute_fact("decision_request.lifecycle_resolver_session", _db, call, cache) do
    {get_in(call, [:predicate_bindings, "decisionRequestResolverSession"]), cache}
  end

  defp compute_fact("condition_fact.kind", _db, call, cache) do
    {get_in(call, [:predicate_bindings, "conditionKind"]), cache}
  end

  defp compute_fact("artifact.present", _db, call, cache) do
    candidate = Map.get(call, :artifact_candidate)
    binding = get_in(call, [:predicate_bindings, "artifact"]) || %{}
    expected_hash = Map.get(binding, "contentSha256")

    present =
      is_map(candidate) and is_binary(candidate.hash) and
        (is_nil(expected_hash) or candidate.hash == expected_hash)

    {present, cache}
  end

  defp compute_fact("artifact.content_sha256", _db, call, cache) do
    value =
      case Map.get(call, :artifact_candidate) do
        %{hash: hash} -> hash
        _ -> nil
      end

    {value, cache}
  end

  defp compute_fact("review.qualifying_verdict_kinds", db, call, cache) do
    value =
      case Map.get(call, :artifact_candidate) do
        %{id: artifact_id, hash: hash, producer: producer}
        when is_binary(hash) and is_binary(producer) ->
          qualifying_revision_verdicts(db, artifact_id, hash, producer)

        _ ->
          []
      end

    {value, cache}
  end

  defp compute_fact("condition_fact.matches", db, call, cache) do
    bindings = Map.get(call, :predicate_bindings, %{})
    kind = Map.get(bindings, "conditionKind")
    scope = Map.get(bindings, "conditionScope")
    after_id = Map.get(bindings, "conditionAfterId")
    fact_id = Map.get(bindings, "conditionFactId")
    owner_user_id = Map.get(call, :predicate_owner_user_id)

    filter = if is_nil(scope), do: %{}, else: %{"scope" => [scope]}

    case Tightbeam.SentinelSubscriptions.matching_fact(
           db,
           kind,
           filter,
           after_id,
           owner_user_id,
           fact_id
         ) do
      nil -> {false, cache}
      match -> {true, Map.put(cache, "$condition_match", Map.take(match, [:id, :scope]))}
    end
  end

  defp compute_fact("wake.has_obligation", _db, call, cache) do
    {is_binary(call.params[:assignment_id]), cache}
  end

  defp compute_fact(fact, db, call, cache)
       when fact in ~w(wake.registrant_is_holder wake.registrant_is_ancestor) do
    registrant =
      case call[:principal] do
        {:session, key} -> key
        _ -> nil
      end

    {:ok, rows} =
      DB.query(
        db,
        """
        WITH RECURSIVE lineage(sessionKey,spawnedBy,holderKey,ownerUserId) AS (
          SELECT s.sessionKey,#{Tightbeam.Org.current_parent_sql("s")},s.sessionKey,s.ownerUserId
          FROM assignments a JOIN sessions s ON s.sessionKey=a.holderKey
          JOIN sessions caller ON caller.sessionKey=?2 AND caller.ownerUserId=s.ownerUserId
          WHERE a.id=?1 AND a.state='open'
          UNION
          SELECT s.sessionKey,#{Tightbeam.Org.current_parent_sql("s")},l.holderKey,l.ownerUserId
          FROM sessions s JOIN lineage l ON s.sessionKey=l.spawnedBy AND s.ownerUserId=l.ownerUserId
        )
        SELECT sessionKey=holderKey FROM lineage WHERE sessionKey=?2
        """,
        [call.params[:assignment_id], registrant]
      )

    value =
      case {fact, rows} do
        {"wake.registrant_is_holder", [[1]]} -> true
        {"wake.registrant_is_ancestor", [[0]]} -> true
        _ -> false
      end

    {value, cache}
  end

  defp compute_fact("verifier.open", _db, call, cache) do
    {get_in(call, [:policy_context, :verifier_state]) == "open", cache}
  end

  defp compute_fact(fact, _db, call, cache)
       when fact in @wait_context_facts do
    # Only the bound, checked wake snapshot supplies these facts. Missing context
    # remains nil (including for ne), never an invented negative observation.
    {get_in(call, [:policy_context, :wait_facts, fact]), cache}
  end

  defp compute_fact("verifier.holder_is_other", _db, call, cache) do
    context = Map.get(call, :policy_context, %{})
    {context[:verifier_holder_key] != context[:obligation_holder_key], cache}
  end

  # Explicit active membership is the sole Topline truth. Visibility is checked
  # before the count so an unknown item and another user's item are one nil
  # answer; ended episodes and Concern references cannot make this fact true.
  defp compute_fact("work_item.has_topline", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        with_dependency("caller.user", db, call, cache, fn
          nil, cache ->
            {nil, cache}

          caller_user, cache ->
            with_dependency("caller.is_admin", db, call, cache, fn
              nil, cache ->
                {nil, cache}

              is_admin, cache ->
                {:ok, rows} =
                  DB.query(
                    db,
                    """
                    SELECT EXISTS(
                      SELECT 1 FROM topline_work_memberships m
                      WHERE m.workItemId = wi.id AND m.unlinkedAt IS NULL
                    )
                    FROM work_items wi
                    WHERE wi.id = ?1 AND (?2 = 1 OR wi.ownerUserId = ?3)
                    """,
                    [work_item_id, if(is_admin, do: 1, else: 0), caller_user]
                  )

                case rows do
                  [[flag]] -> {flag == 1, cache}
                  [] -> {nil, cache}
                end
            end)
        end)
    end)
  end

  # Whether the call's work item pins a spec (specRefName). Neutral truth for
  # the spirit-gate statute: spec-backed work is a slice of product, and the
  # law can require a product-owner spirit verdict before its implementation
  # dispatches. The substrate answers has-a-spec; the PO judges the spec.
  defp compute_fact("work_item.has_spec_ref", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        {:ok, rows} =
          DB.query(db, "SELECT specRefName IS NOT NULL FROM work_items WHERE id = ?1", [
            work_item_id
          ])

        case rows do
          [[flag]] -> {flag == 1, cache}
          [] -> {nil, cache}
        end
    end)
  end

  # Verdict kinds across EVERY assignment of the call's work item — the
  # item-scoped sibling of assignment.verdict_kinds, because on a FIRST
  # dispatch no assignment exists to project and an assignment-scoped fact is
  # nil, which can never satisfy a conjunct: a gate meant to fire before the
  # first implementation must read the item. Empty list (never nil) once the
  # item is known: "no verdicts yet" is an answer, not an absence.
  defp compute_fact("work_item.verdict_kinds", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        {:ok, rows} =
          DB.query(
            db,
            """
            SELECT DISTINCT a.verdictKind
              FROM attests AS a
              JOIN assignments AS s ON s.id = a.assignmentId
             WHERE s.workItemId = ?1 AND a.kind = 'verdict'
             ORDER BY a.verdictKind
            """,
            [work_item_id]
          )

        {Enum.map(rows, &hd/1), cache}
    end)
  end

  # How many review-verdict attests have landed on this assignment's REVIEW
  # SUBJECT — the round counter. Anchored on COALESCE(reviewsAssignmentId, id)
  # so the answer is the same whether the call's assignment IS a review (an
  # attest landing on round N sees rounds 1..N-1 as its siblings) or is the
  # reviewed subject itself. Total attests, NOT distinct kinds: five
  # changes-requested verdicts are five rounds, and collapsing them would hide
  # exactly the spin the round-count doorbell exists to light up.
  defp compute_fact("assignment.review_verdict_count", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      assignment, cache ->
        {:ok, [[count]]} =
          DB.query(db, assignment_review_verdict_count_sql(), [assignment.id])

        {count, cache}
    end)
  end

  defp compute_fact("assignment.prior_completed_fix_count", db, call, cache) do
    with_dependency("$work_item_id", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      work_item_id, cache ->
        current_assignment_id =
          case Map.get(call.params, :assignment_id) do
            id when is_binary(id) -> id
            _ -> nil
          end

        {:ok, [[count]]} =
          DB.query(
            db,
            """
            SELECT count(*)
            FROM assignments
            WHERE workItemId = ?1
              AND reviewsAssignmentId IS NULL
              AND state = 'closed'
              AND outcome = 'completed'
              AND (?2 IS NULL OR id != ?2)
            """,
            [work_item_id, current_assignment_id]
          )

        {count, cache}
    end)
  end

  defp compute_fact("work_item.fourth_round_kind", db, call, cache) do
    case row_commit_domain(call) do
      "attest" ->
        case {row_commit_attest_record(db, call), fetch_fact("$assignment", db, call, cache)} do
          {%{kind: "verdict"}, {:ok, %{reviews_assignment_id: subject_id} = assignment, cache}}
          when is_binary(subject_id) ->
            case row_commit_work_item_id(db, call, assignment) do
              work_item_id when is_binary(work_item_id) ->
                {:ok, [[count]]} =
                  DB.query(db, work_item_fourth_round_count_sql(), [work_item_id])

                if count == 4, do: {"review", cache}, else: {nil, cache}

              _ ->
                {nil, cache}
            end

          {_attest_or_other, {:ok, _assignment, cache}} ->
            {nil, cache}

          _ ->
            {nil, cache}
        end

      "assignment" ->
        case fetch_fact("$assignment", db, call, cache) do
          {:ok, %{reviews_assignment_id: nil, effect_kind: "code"}, cache} ->
            case compute_fact("assignment.prior_completed_fix_count", db, call, cache) do
              {3, cache} -> {"fix", cache}
              {_count, cache} -> {nil, cache}
            end

          {:ok, _assignment, cache} ->
            {nil, cache}

          _ ->
            {nil, cache}
        end

      _ ->
        {nil, cache}
    end
  end

  defp row_commit_attest_record(db, call) do
    transition = Map.get(call, :transition, %{})
    attest_id = field(transition, :row_id)

    if row_commit_domain(call) == "attest" and is_binary(attest_id) do
      case DB.query(db, "SELECT assignmentId,kind,verdictKind FROM attests WHERE id=?1", [
             attest_id
           ]) do
        {:ok, [[assignment_id, kind, verdict_kind]]} ->
          %{assignment_id: assignment_id, kind: kind, verdict_kind: verdict_kind}

        {:error, reason} ->
          log_rule_failure("rule attest lookup failed", reason)

        _ ->
          nil
      end
    end
  end

  # Count only committed changes-requested verdicts, across every review
  # assignment whose reviewed producer belongs to this work item. No counter
  # is persisted, so later review assignments share the same threshold.
  defp compute_fact("work_item.changes_requested_count", db, call, cache) do
    case {row_commit_attest_record(db, call), fetch_fact("$assignment", db, call, cache)} do
      {%{kind: "verdict", verdict_kind: "changes-requested"},
       {:ok, %{reviews_assignment_id: reviewed_assignment_id} = assignment, cache}}
      when is_binary(reviewed_assignment_id) ->
        case row_commit_work_item_id(db, call, assignment) do
          work_item_id when is_binary(work_item_id) ->
            {:ok, [[count]]} =
              DB.query(db, work_item_changes_requested_count_sql(), [work_item_id])

            {count, cache}

          _ ->
            {nil, cache}
        end

      _ ->
        {nil, cache}
    end
  end

  # Keep the historical work-item-wide review count available to existing
  # operators, including all verdict kinds through the triggering row.
  defp compute_fact("work_item.review_verdict_count", db, call, cache) do
    attest_id = field(Map.get(call, :transition, %{}), :row_id)

    assignment =
      case fetch_fact("$assignment", db, call, cache) do
        {:ok, value, _cache} -> value
        _ -> nil
      end

    case {row_commit_work_item_id(db, call, assignment), attest_id} do
      {work_item_id, attest_id} when is_binary(work_item_id) and is_binary(attest_id) ->
        {:ok, [[count]]} =
          DB.query(db, work_item_review_verdict_count_sql(), [work_item_id, attest_id])

        {count, cache}

      _ ->
        {nil, cache}
    end
  end

  # These queue snapshots run only for the queued-turn commit that carries the
  # target session. They are read from the durable queue after the enqueue has
  # committed; no backlog classification is stored.
  defp compute_fact("turn.queued_count", db, call, cache) do
    with "queued_turn" <- row_commit_domain(call),
         session_key when is_binary(session_key) and session_key != "" <-
           Map.get(call.params, :session_key) do
      {:ok, [[count]]} =
        DB.query(
          db,
          "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND status='queued'",
          [session_key]
        )

      {count, cache}
    else
      _ -> {nil, cache}
    end
  end

  defp compute_fact("turn.oldest_age_ms", db, call, cache) do
    with "queued_turn" <- row_commit_domain(call),
         session_key when is_binary(session_key) and session_key != "" <-
           Map.get(call.params, :session_key) do
      {:ok, [[created_at]]} =
        DB.query(
          db,
          "SELECT MIN(createdAt) FROM turns WHERE sessionKey=?1 AND status='queued'",
          [session_key]
        )

      age =
        case created_at do
          value when is_integer(value) -> max(System.system_time(:millisecond) - value, 0)
          _ -> nil
        end

      {age, cache}
    else
      _ -> {nil, cache}
    end
  end

  defp compute_fact("turn.caller_queued_count", db, call, cache) do
    with "queued_turn" <- row_commit_domain(call),
         session_key when is_binary(session_key) and session_key != "" <-
           Map.get(call.params, :session_key),
         origin when is_binary(origin) and origin != "" <- Map.get(call.params, :caller_origin),
         true <- caller_origin?(origin) do
      {:ok, [[count]]} =
        DB.query(
          db,
          "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND origin=?2 AND status='queued'",
          [session_key, origin]
        )

      {count, cache}
    else
      _ -> {nil, cache}
    end
  end

  defp compute_fact("session.working_without_open_assignment", db, call, cache) do
    with "running_turn" <- row_commit_domain(call),
         session_key when is_binary(session_key) and session_key != "" <-
           Map.get(call.params, :session_key) do
      if agent_started_turn?(db, Map.get(call.params, :caller_origin), session_key) do
        {:ok, [[count]]} =
          DB.query(
            db,
            "SELECT COUNT(*) FROM assignments WHERE holderKey=?1 AND state='open'",
            [session_key]
          )

        {count == 0, cache}
      else
        {false, cache}
      end
    else
      _ -> {nil, cache}
    end
  end

  defp compute_fact("session.unassigned_stretch_id", db, call, cache) do
    with "running_turn" <- row_commit_domain(call),
         session_key when is_binary(session_key) and session_key != "" <-
           Map.get(call.params, :session_key),
         true <- agent_started_turn?(db, Map.get(call.params, :caller_origin), session_key) do
      {:ok, [[count]]} =
        DB.query(
          db,
          "SELECT COUNT(*) FROM assignments WHERE holderKey=?1 AND state='open'",
          [session_key]
        )

      if count == 0 do
        {:ok, rows} =
          DB.query(
            db,
            "SELECT id,closedAt FROM assignments WHERE holderKey=?1 AND state='closed' " <>
              "ORDER BY closedAt DESC,rowid DESC LIMIT 1",
            [session_key]
          )

        stretch_id =
          case rows do
            [[assignment_id, closed_at]] ->
              "after-assignment:" <> assignment_id <> ":" <> Integer.to_string(closed_at)

            [] ->
              "initial:" <> session_key
          end

        {stretch_id, cache}
      else
        {nil, cache}
      end
    else
      _ -> {nil, cache}
    end
  end

  defp compute_fact("turn.backlogged", db, call, cache) do
    case queued_turn_snapshot(db, call) do
      %{count: count, age_ms: age_ms} ->
        {count >= 20 or (is_integer(age_ms) and age_ms >= 60 * 60 * 1_000), cache}

      _ ->
        {nil, cache}
    end
  end

  defp compute_fact("turn.backlog_episode_id", db, call, cache) do
    case queued_turn_snapshot(db, call) do
      %{count: count, age_ms: age_ms, session_key: session_key, now: now}
      when count >= 20 or (is_integer(age_ms) and age_ms >= 60 * 60 * 1_000) ->
        case backlog_started_at(db, session_key, now) do
          nil -> {nil, cache}
          at -> {"queue:" <> session_key <> ":" <> Integer.to_string(at), cache}
        end

      _ ->
        {nil, cache}
    end
  end

  # Reconstruct the union of depth and age backlog intervals from queue residence,
  # not the oldest *remaining* turn. Claiming a head turn does not end a backlog.
  # Equal-millisecond boundaries are coalesced: durable timestamps cannot order
  # a claim and enqueue within that millisecond, so a zero-duration recovery
  # conservatively stays in the same episode. No classification is persisted.
  defp backlog_started_at(db, session_key, now) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT createdAt,CASE WHEN status='queued' THEN NULL " <>
          "ELSE COALESCE(startedAt,endedAt,createdAt) END FROM turns " <>
          "WHERE sessionKey=?1 AND origin NOT LIKE 'remedy:ac6a-%'",
        [session_key]
      )

    {_depth, _aged, started_at} =
      rows
      |> Enum.flat_map(fn [created_at, left_at] ->
        age_at = created_at + 60 * 60 * 1_000
        left_at = if is_integer(left_at), do: max(left_at, created_at), else: nil
        ages? = is_nil(left_at) or age_at < left_at
        events = [{created_at, 1, 0}]
        events = if ages?, do: [{age_at, 0, 1} | events], else: events

        if is_integer(left_at) do
          [{left_at, -1, if(ages?, do: -1, else: 0)} | events]
        else
          events
        end
      end)
      |> Enum.reject(fn {at, _, _} -> at > now end)
      |> Enum.group_by(fn {at, _, _} -> at end)
      |> Enum.sort_by(fn {at, _} -> at end)
      |> Enum.reduce({0, 0, nil}, fn {at, events}, {depth, aged, started_at} ->
        {depth, aged} =
          Enum.reduce(events, {depth, aged}, fn {_, depth_delta, age_delta}, {depth, aged} ->
            {depth + depth_delta, aged + age_delta}
          end)

        started_at = if depth >= 20 or aged > 0, do: started_at || at, else: nil
        {depth, aged, started_at}
      end)

    started_at
  end

  defp compute_fact("turn.caller_threshold_seq", db, call, cache) do
    with "queued_turn" <- row_commit_domain(call),
         session_key when is_binary(session_key) and session_key != "" <-
           Map.get(call.params, :session_key),
         origin when is_binary(origin) and origin != "" <- Map.get(call.params, :caller_origin),
         true <- caller_origin?(origin) do
      {:ok, rows} =
        DB.query(
          db,
          "SELECT seq,createdAt,CASE WHEN status='queued' THEN NULL " <>
            "ELSE COALESCE(startedAt,endedAt,createdAt) END FROM turns " <>
            "WHERE sessionKey=?1 AND origin=?2",
          [session_key, origin]
        )

      {sender_threshold_seq(rows), cache}
    else
      _ -> {nil, cache}
    end
  end

  # Identify the current continuous >=3 sender queue interval, not its moving
  # third remaining turn. As with backlog episodes, coalesce equal-ms events.
  # The earliest enqueue seq in the crossing batch stays stable even if more
  # enqueues or claims are recorded in that same millisecond later.
  defp sender_threshold_seq(rows) do
    {_count, threshold_seq} =
      rows
      |> Enum.flat_map(fn [seq, created_at, left_at] ->
        events = [{created_at, 1, seq}]

        if is_integer(left_at) do
          [{max(left_at, created_at), -1, nil} | events]
        else
          events
        end
      end)
      |> Enum.group_by(fn {at, _, _} -> at end)
      |> Enum.sort_by(fn {at, _} -> at end)
      |> Enum.reduce({0, nil}, fn {_at, events}, {count, threshold_seq} ->
        count = Enum.reduce(events, count, fn {_, delta, _}, count -> count + delta end)

        threshold_seq =
          if count >= 3 do
            threshold_seq ||
              events
              |> Enum.flat_map(fn
                {_, 1, seq} -> [seq]
                _ -> []
              end)
              |> Enum.min()
          end

        {count, threshold_seq}
      end)

    threshold_seq
  end

  defp queued_turn_snapshot(db, call) do
    with "queued_turn" <- row_commit_domain(call),
         session_key when is_binary(session_key) and session_key != "" <-
           Map.get(call.params, :session_key) do
      case DB.query(
             db,
             "SELECT COUNT(*),MIN(createdAt) FROM turns " <>
               "WHERE sessionKey=?1 AND status='queued' AND origin NOT LIKE 'remedy:ac6a-%'",
             [session_key]
           ) do
        {:ok, [[count, created_at]]} ->
          now = System.system_time(:millisecond)

          age_ms =
            case created_at do
              value when is_integer(value) -> max(now - value, 0)
              _ -> nil
            end

          %{count: count, age_ms: age_ms, session_key: session_key, now: now}

        {:error, reason} ->
          log_rule_failure("rule queued turn snapshot lookup failed", reason)

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp agent_started_turn?(_db, "session:" <> caller_session_key, target_session_key),
    do: caller_session_key != "" and caller_session_key == target_session_key

  defp agent_started_turn?(db, origin, target_session_key) when is_binary(origin) do
    case Tightbeam.Origin.parse(origin) do
      {:agent, role} ->
        case Tightbeam.Origin.resolve_agent(db, role) do
          {:ok, ^target_session_key, false} -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  defp agent_started_turn?(_db, _origin, _target_session_key), do: false

  defp caller_origin?(origin),
    do:
      String.starts_with?(origin, "agent:") or String.starts_with?(origin, "session:") or
        String.starts_with?(origin, "user:")

  defp row_commit_domain(call) do
    if Map.get(call, :edge) == :row_commit do
      field(Map.get(call, :transition, %{}), :domain)
    else
      nil
    end
  end

  defp compute_fact("assign.declared_files_overlap_open", db, call, cache) do
    value =
      case {call.verb, Map.get(call.params, :files)} do
        {"assign", files} when is_list(files) and files != [] ->
          if Enum.all?(files, fn path ->
               is_binary(path) and String.length(String.trim(path)) in 1..2_000
             end) do
            Assignments.open_assignments_touching(db, Enum.uniq(files)) != []
          else
            nil
          end

        _ ->
          nil
      end

    {value, cache}
  end

  defp compute_fact("assign.effect_kind", _db, %{verb: verb} = call, cache)
       when verb in ["assign", "dispatch"] do
    review = if verb == "assign", do: call.params[:reviews_assignment_id]
    {Assignments.effective_effect_kind(review, call.params[:effect_kind]), cache}
  end

  defp compute_fact("assign.effect_kind", _db, _call, cache), do: {nil, cache}

  defp compute_fact("assign.is_linked_review", db, %{verb: "assign"} = call, cache) do
    review_assignment_id =
      Map.get(call.params, :reviews_assignment_id) ||
        Map.get(call.params, "reviews_assignment_id")

    with_dependency("$work_item_id", db, call, cache, fn
      work_item_id, cache
      when is_binary(review_assignment_id) and is_binary(work_item_id) ->
        linked =
          match?(
            {:ok, [[1]]},
            DB.query(
              db,
              "SELECT 1 FROM assignments WHERE id=?1 AND workItemId=?2 LIMIT 1",
              [review_assignment_id, work_item_id]
            )
          )

        {linked, cache}

      _work_item_id, cache ->
        {false, cache}
    end)
  end

  defp compute_fact("assign.is_linked_review", _db, _call, cache), do: {false, cache}

  defp compute_fact("assign.delegates_delivery", _db, call, cache) do
    value = if call.verb in ["assign", "dispatch"], do: false
    {value, cache}
  end

  defp compute_fact("$target", db, call, cache) do
    target =
      case Map.get(call, :session_key) do
        nil -> nil
        key -> Org.get(db, key)
      end

    {target, cache}
  end

  defp compute_fact("$work_item_id", db, call, cache) do
    case Map.get(call.params, :work_item_id) do
      work_item_id when is_binary(work_item_id) ->
        {work_item_id, cache}

      _ ->
        with_dependency("$assignment", db, call, cache, fn
          nil, cache -> {nil, cache}
          assignment, cache -> {assignment.work_item_id, cache}
        end)
    end
  end

  defp compute_fact("$assignment", db, call, cache) do
    assignment =
      case Map.get(call.params, :assignment_id) || Map.get(call.params, "assignment_id") do
        id when is_binary(id) ->
          assignment_context(db, "WHERE a.id = ?1", [id])

        _ ->
          case Map.get(call.params, :reviews_assignment_id) ||
                 Map.get(call.params, "reviews_assignment_id") do
            id when call.verb == "assign" and is_binary(id) ->
              assignment_context(db, "WHERE a.id = ?1", [id])

            _ ->
              resolve_dispatch_assignment(db, call)
          end
      end

    {assignment, cache}
  end

  defp compute_fact("$verdict_authors", db, call, cache) do
    with_dependency("$assignment", db, call, cache, fn
      nil, cache ->
        {nil, cache}

      assignment, cache ->
        {Assignments.commissioned_review_authors(db, assignment.id, assignment.holder_key), cache}
    end)
  end

  defp compute_fact("call.comparison_value", _db, call, cache),
    do: {Tightbeam.MementoFacts.comparison_value(call), cache}

  defp compute_fact("call.file_effect_manifest.valid", _db, call, cache),
    do: {get_in(call, [:file_effect_manifest, :valid]) == true, cache}

  defp compute_fact("call.has_comparison_value", _db, call, cache),
    do: {Tightbeam.MementoFacts.has_comparison_value?(call), cache}

  defp compute_fact("call." <> _ = fact, _db, call, cache),
    do: {Tightbeam.MementoFacts.call_value(fact, Map.get(call, :memento_writes, [])), cache}

  defp compute_fact(fact, db, call, cache) do
    case String.split(fact, ".", parts: 3) do
      ["assignment", selector, property]
      when selector in ~w(latest_linked_review latest_holder_verdict) ->
        with_dependency("$assignment", db, call, cache, fn
          nil, cache ->
            {nil, cache}

          assignment, cache ->
            key = {:memento_judgment, selector}

            selected =
              case Map.fetch(cache, key) do
                {:ok, row} -> row
                :error -> Tightbeam.MementoFacts.select(db, assignment.id, selector)
              end

            cache = Map.put(cache, key, selected)

            case String.split(property, ".", parts: 2) do
              [operator, name] ->
                cached_memento_value(
                  db,
                  "attest",
                  selected && selected.id,
                  operator,
                  name,
                  call,
                  cache
                )

              [_] ->
                {Tightbeam.MementoFacts.judgment_value(db, selected, property, []), cache}
            end
        end)

      ["assignment", operator, name] ->
        with_dependency("$assignment", db, call, cache, fn
          nil, cache ->
            {nil, cache}

          assignment, cache ->
            cached_memento_value(db, "assignment", assignment.id, operator, name, call, cache)
        end)

      ["work_item", operator, name] ->
        with_dependency("$work_item_id", db, call, cache, fn
          nil, cache -> {nil, cache}
          id, cache -> cached_memento_value(db, "work_item", id, operator, name, call, cache)
        end)
    end
  end

  defp cached_memento_value(db, kind, id, operator, name, call, cache) do
    key = {:memento_value, kind, id, name}

    values =
      case Map.fetch(cache, key) do
        {:ok, values} -> values
        :error -> if id, do: Tightbeam.Mementos.current(db, kind, id, name), else: []
      end

    value =
      case operator do
        "memento_matches_call" ->
          proposed = call |> Map.get(:memento_writes, []) |> Map.new() |> Map.get(name, [])
          Tightbeam.MementoFacts.matches?(values, proposed)

        "memento_contains_comparison_value" ->
          Tightbeam.MementoFacts.contains_comparison?(values, call)

        _ ->
          Tightbeam.MementoFacts.value(operator, values)
      end

    {value, Map.put(cache, key, values)}
  end

  defp resolve_dispatch_assignment(db, call) do
    case {call.verb, Map.get(call.params, :work_item_id)} do
      {"dispatch", work_item_id} when is_binary(work_item_id) ->
        assignment_context(
          db,
          """
          WHERE a.workItemId = ?1
            AND a.reviewsAssignmentId IS NULL
            AND a.state = 'closed'
            AND a.outcome = 'completed'
          ORDER BY a.closedAt DESC, a.id DESC
          LIMIT 1
          """,
          [work_item_id]
        )

      _ ->
        nil
    end
  end

  defp with_dependency(fact, db, call, cache, fun) do
    case fetch_fact(fact, db, call, cache) do
      {:ok, value, cache} -> fun.(value, cache)
      :error -> throw({:dependency_error, fact})
    end
  end

  defp distinct_verdict_kinds(authors) do
    authors
    |> Enum.map(& &1.verdict_kind)
    |> Enum.uniq()
  end

  defp qualifying_revision_verdicts(db, artifact_id, hash, producer_assignment_id) do
    case DB.query(
           db,
           """
           WITH winner AS (
             SELECT v.verdictKind, r.holderKey AS reviewHolder, p.holderKey AS producerHolder
             FROM attests v
             JOIN assignments r ON r.id=v.assignmentId
             JOIN assignments p ON p.id=r.reviewsAssignmentId
             WHERE r.reviewsAssignmentId=?1
               AND v.kind='verdict'
               AND v.bySession=r.holderKey
               AND v.verdictKind IN ('reviewed-clean','changes-requested')
               AND v.artifactId=?2
               AND v.contentSha256=?3
             ORDER BY v.ts DESC, v.rowid DESC
             LIMIT 1
           )
           SELECT verdictKind FROM winner
           WHERE verdictKind='reviewed-clean' AND reviewHolder != producerHolder
           """,
           [producer_assignment_id, artifact_id, hash]
         ) do
      {:ok, [["reviewed-clean"]]} -> ["reviewed-clean"]
      {:ok, _} -> []
    end
  end

  defp assignment_context(db, where, params) do
    case query(
           db,
           """
           SELECT a.id, a.workItemId, a.reviewsAssignmentId, a.holderKey, a.holderRole,
                  a.state, a.outcome, s.archetype,
                  a.holderHarness, a.holderProvider,
                  COALESCE(e.effectKind,
                    CASE WHEN a.reviewsAssignmentId IS NULL THEN 'code' ELSE 'review' END)
           FROM assignments a
           JOIN sessions s ON s.sessionKey = a.holderKey
           LEFT JOIN work_items wi ON wi.id = a.workItemId
           LEFT JOIN assignment_effects e ON e.assignmentId = a.id
           #{where}
           """,
           params
         ) do
      {:ok,
       [
         [
           assignment_id,
           work_item_id,
           reviews_assignment_id,
           holder_key,
           holder_role,
           state,
           outcome,
           holder_archetype,
           holder_harness,
           holder_provider,
           effect_kind
         ]
       ]} ->
        %{
          id: assignment_id,
          work_item_id: work_item_id,
          reviews_assignment_id: reviews_assignment_id,
          holder_key: holder_key,
          holder_role: holder_role,
          state: state,
          outcome: outcome,
          holder_archetype: holder_archetype,
          holder_harness: holder_harness,
          holder_provider: holder_provider,
          effect_kind: effect_kind
        }

      {:ok, []} ->
        nil
    end
  end

  defp caller_user(db, call, cache) do
    case Map.get(call, :principal) do
      {:session, session_key} ->
        value =
          case Org.get(db, session_key) do
            nil -> nil
            session -> session.owner_user_id
          end

        {value, cache}

      _ ->
        caller_user_from_origin(db, call, cache)
    end
  end

  defp caller_user_from_origin(db, call, cache) do
    case parse_origin(call.origin) do
      :malformed ->
        {nil, cache}

      {:user, user} ->
        {user, cache}

      {:process, _} ->
        {nil, cache}

      {:remedy, _} ->
        case Map.get(call, :principal) do
          {:remedy, %{owner: owner}} -> {owner, cache}
          _ -> {nil, cache}
        end

      {:agent, identifier} ->
        session = agent_session(db, identifier)
        value = if session, do: session.owner_user_id, else: nil

        {value, cache}
    end
  end

  defp caller_session(db, call) do
    case {Map.get(call, :principal), parse_origin(call.origin)} do
      {{:session, session_key}, _origin} -> Org.get(db, session_key)
      {nil, {:agent, identifier}} -> agent_session(db, identifier)
      _ -> nil
    end
  end

  defp agent_session(db, identifier) do
    case Org.get(db, identifier) do
      nil ->
        case Roles.get(db, identifier) do
          %{bound_session_key: key} when is_binary(key) -> Org.get(db, key)
          _ -> nil
        end

      session ->
        session
    end
  end

  defp origin_part(origin, :class) do
    case parse_origin(origin) do
      {class, _} -> Atom.to_string(class)
      :malformed -> nil
    end
  end

  defp parse_origin(origin), do: Tightbeam.Origin.parse(origin)

  defp compare(left, "eq", right), do: left == right
  defp compare(left, "ne", right), do: left != right
  defp compare(left, "gt", right), do: left > right
  defp compare(left, "gte", right), do: left >= right
  defp compare(left, "lt", right), do: left < right
  defp compare(left, "lte", right), do: left <= right

  defp compare(left, "contains", right), do: Tightbeam.SubtreeRules.contains?(left, right)

  defp compare(left, "in", right) when is_list(left),
    do: not MapSet.disjoint?(MapSet.new(left), MapSet.new(right))

  defp compare(left, "not_in", right) when is_list(left),
    do: MapSet.disjoint?(MapSet.new(left), MapSet.new(right))

  defp compare(left, "in", right), do: left in right
  defp compare(left, "not_in", right), do: left not in right

  defp query(%DB.Txn{} = txn, sql, params), do: {:ok, DB.Txn.q(txn, sql, params)}
  defp query(db, sql, params), do: DB.query(db, sql, params)

  defp identity_manifest_sha(base_dir) do
    identity_dir = Path.join(base_dir, "identity")

    case System.cmd("git", ["-C", identity_dir, "rev-parse", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} ->
        String.trim(sha)

      {_output, status} ->
        log_rule_warning("rule identity revision lookup failed: Git exit status #{status}")
    end
  rescue
    error in ErlangError ->
      case error.original do
        reason when reason in [:enoent, :eacces, :enoexec] ->
          log_rule_warning("rule identity revision lookup failed: ErlangError #{reason}")

        _ ->
          log_rule_failure("rule identity revision lookup failed", error)
      end

    error ->
      log_rule_failure("rule identity revision lookup failed", error)
  end
end
