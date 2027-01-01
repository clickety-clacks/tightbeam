defmodule Tightbeam.ConditionFacts do
  @moduledoc """
  The append-only stream matched by condition wakes, and the WORKING MEMORY of
  the production machine (spec production-machine-v1). Facts are literal
  `{kind, scope}` occurrences; STANDING state is derived from the stream —
  latest of an assert/retract pair — never stored as a mutable flag, so the
  provenance of every assertion and retraction survives by construction.

  The kind rule runs in both directions, enforced here rather than at the
  verb seam because the substrate does not file facts through a verb:
  reserved substrate kinds can only be filed by `process:tightbeam`, and
  agent-only kinds can be filed by anyone EXCEPT `process:tightbeam` — the
  substrate is forbidden to assert an agent's judgment.
  """

  alias Tightbeam.{DB, EventLog, Gateway, Idempotency, SentinelSubscriptions, Updates, Wakes}
  alias Tightbeam.DB.Txn

  @reserved_kinds ~w(
    quota-recovered escalation-ruled operator-ruling-late-routed decision-request-filed decision-request-lifecycle
    assignment-successor-created assignment-landed assignment-reviewed assignment-blocked
    user-alerted user-alert-cleared credential-present
    harness-auth-dead harness-auth-restored
    harness-rate-limit-dead harness-rate-limit-restored
    harness-adapter-unavailable harness-adapter-restored
    harness-model-unavailable harness-model-restored
    harness-version-seen
    harness-task-crash harness-task-restored
    harness-interrupted-outcome-unknown harness-interrupted-outcome-reconciled
    harness-other-unavailable harness-other-restored
    catalog-terminal-credential-failure catalog-terminal-credential-restored
    cli-incompatible cli-compatible
  )
  @agent_only_kinds ~w(work-blocked work-unblocked)

  def substrate_defined_kind?(kind) when is_binary(kind),
    do:
      kind in @reserved_kinds or kind in @agent_only_kinds or
        String.starts_with?(kind, "subagent_")

  @standing_pairs %{
    "work-blocked" => "work-unblocked",
    "user-alerted" => "user-alert-cleared",
    "harness-auth-dead" => "harness-auth-restored",
    "harness-rate-limit-dead" => "harness-rate-limit-restored",
    "harness-adapter-unavailable" => "harness-adapter-restored",
    "harness-model-unavailable" => "harness-model-restored",
    "harness-task-crash" => "harness-task-restored",
    "harness-interrupted-outcome-unknown" => "harness-interrupted-outcome-reconciled",
    "harness-other-unavailable" => "harness-other-restored",
    "catalog-terminal-credential-failure" => "catalog-terminal-credential-restored",
    "cli-incompatible" => "cli-compatible"
  }

  @harness_health_kinds %{
    {"auth-dead", :assert} => "harness-auth-dead",
    {"auth-dead", :retract} => "harness-auth-restored",
    {"rate-limit-dead", :assert} => "harness-rate-limit-dead",
    {"rate-limit-dead", :retract} => "harness-rate-limit-restored",
    {"adapter_unavailable", :assert} => "harness-adapter-unavailable",
    {"adapter_unavailable", :retract} => "harness-adapter-restored",
    {"model_unavailable", :assert} => "harness-model-unavailable",
    {"model_unavailable", :retract} => "harness-model-restored",
    {"task_crash", :assert} => "harness-task-crash",
    {"task_crash", :retract} => "harness-task-restored",
    {"interrupted-outcome-unknown", :assert} => "harness-interrupted-outcome-unknown",
    {"interrupted-outcome-unknown", :retract} => "harness-interrupted-outcome-reconciled",
    {"other", :assert} => "harness-other-unavailable",
    {"other", :retract} => "harness-other-restored"
  }
  @harness_failure_classes ~w(
    auth-dead rate-limit-dead adapter_unavailable model_unavailable task_crash
    interrupted-outcome-unknown other
  )

  @ddl """
  CREATE TABLE IF NOT EXISTS condition_facts (
    id     INTEGER PRIMARY KEY AUTOINCREMENT,
    ts     INTEGER NOT NULL,
    kind   TEXT    NOT NULL,
    scope  TEXT,
    origin TEXT    NOT NULL,
    ownerUserId TEXT NULL
  );
  CREATE INDEX IF NOT EXISTS condition_facts_match
    ON condition_facts (kind, scope, id);
  CREATE INDEX IF NOT EXISTS condition_facts_owner_match
    ON condition_facts (ownerUserId, kind, scope, id);
  """

  @provenance_ddl """
  CREATE TABLE condition_fact_provenance (
    factId INTEGER PRIMARY KEY REFERENCES condition_facts(id) ON DELETE CASCADE,
    actorKind TEXT NOT NULL CHECK(actorKind IN ('session','user','process','substrate')),
    actorId TEXT NOT NULL
  )
  """

  @filing_index """
  CREATE UNIQUE INDEX IF NOT EXISTS condition_facts_decision_request_filed
    ON condition_facts (scope) WHERE kind = 'decision-request-filed'
  """

  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ DB) do
    with :ok <- DB.execute(db, @ddl) do
      case DB.transaction(db, fn txn ->
             case Txn.q(
                    txn,
                    "SELECT sql FROM sqlite_master WHERE type='table' AND name='condition_fact_provenance'"
                  ) do
               [] ->
                 Txn.q(txn, @provenance_ddl)

               [[sql]] ->
                 normalize = fn text -> text |> String.replace(~r/\s+/, " ") |> String.trim() end

                 if normalize.(sql) != normalize.(@provenance_ddl),
                   do: raise(DB.Error, message: "incompatible condition_fact_provenance schema")
             end

             :ok
           end) do
        {:ok, :ok} -> :ok
        {:error, error} -> raise error
      end
    end
  end

  @doc false
  def ensure_filing_index(db), do: DB.execute(db, @filing_index)

  @doc false
  def ensure_landing_indexes(db) do
    DB.execute(db, """
    CREATE INDEX IF NOT EXISTS condition_facts_landing_commit
      ON condition_facts(json_extract(payload,'$.commit'),ts,id)
      WHERE kind='landing.observed-merge';
    CREATE INDEX IF NOT EXISTS condition_facts_landing_head
      ON condition_facts(json_extract(payload,'$.headCommit'),ts,id)
      WHERE kind='landing.observed-merge';
    """)
  end

  @doc false
  def recorded_message(%{fact_id: fact_id, kind: kind, scope: scope}) do
    scope_text = if is_binary(scope), do: ", scope #{scope}", else: ""

    "recorded fact #{fact_id} (kind #{kind}#{scope_text}); " <>
      "waiters on this kind/scope will wake"
  end

  @doc false
  def wake_hint(kind, scope) when is_binary(kind) do
    scope_arg = if is_binary(scope), do: " --when-scope #{shell_quote(scope)}", else: ""

    %{
      kind: kind,
      scope: scope,
      fallback_after: "2h",
      message:
        "Wait for this fact with --when-fact #{kind}#{scope_arg} --fallback-after 2h and a short --wait-reason.",
      example:
        "tightbeam wake --session <session> --when-fact #{kind}#{scope_arg} --fallback-after 2h --wait-reason \"Waiting for this fact\" --prompt \"re-read the fact\""
    }
  end

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  @spec file(DB.server(), GenServer.server(), map()) :: map() | {:error, map()}
  def file(db, scheduler, input) do
    case DB.transaction_then(
           db,
           &file_in_txn(&1, input),
           fn txn, result ->
             Tightbeam.Wakes.row_commit_in_txn(txn, [])
             recognize_after_commit(txn, result)
           end,
           fallback: fn result -> {result, []} end,
           retry_deliveries: true,
           data_kind: "condition-fact-recognition",
           data_transitions: fn _txn, result ->
             {{result, []}, [], recognized_fact_ids(result)}
           end
         ) do
      {:ok, {result, deliveries}} ->
        complete_deliveries(db, scheduler, deliveries)
        notify_scheduler(scheduler, result)
        result

      {:error, error} ->
        raise error
    end
  end

  @spec file_in_txn(Txn.t(), map()) :: map() | {:error, map()}
  def file_in_txn(%Txn{} = txn, input) do
    kind = Map.fetch!(input, :kind)
    origin = Map.fetch!(input, :origin)

    case kind_authority(kind, origin) do
      :ok ->
        with :ok <- sentinel_event_admission(input),
             :ok <- consequence_admission(txn, input),
             :ok <- Updates.admission(txn, input) do
          with {:ok, input} <- sentinel_binding_in_txn(txn, input) do
            case consequence_replay(txn, input) do
              :new ->
                file_admitted_in_txn(txn, kind, origin, input)

              result ->
                result
            end
          end
        end

      {:error, _} = error ->
        error
    end
  end

  defp sentinel_event_admission(%{kind: kind} = input) do
    event = input[:sentinel_event]

    cond do
      is_map(event) ->
        details = event[:details]
        declaration = event[:declaration]

        declared_names =
          if is_map(declaration), do: Enum.map(declaration.details, & &1.name), else: []

        valid =
          is_map(declaration) and is_binary(event[:qualified]) and
            kind == SentinelSubscriptions.event_kind(event.qualified) and
            event.qualified == declaration.qualified and is_map(details) and
            input[:payload] == details and
            (is_nil(input[:scope]) or details["scope"] == input[:scope]) and
            Enum.sort(Map.keys(details)) == Enum.sort(declared_names) and
            Enum.all?(details, fn {name, value} -> is_binary(name) and is_binary(value) end) and
            match?({:process, _}, event[:principal])

        if valid,
          do: :ok,
          else: {:error, %{code: "invalid", message: "invalid declared sentinel event"}}

      is_nil(event) ->
        :ok

      true ->
        {:error, %{code: "invalid", message: "sentinel event metadata requires an event kind"}}
    end
  end

  defp sentinel_event_admission(_input),
    do: {:error, %{code: "invalid", message: "condition fact requires a kind"}}

  # Only a credential the supervisor issued to the posting child binds a launch,
  # and only a bound post of a witness event is typed evidence. An identical
  # retry of a recorded occurrence returns its original fact.
  defp sentinel_binding_in_txn(txn, %{sentinel_event: %{} = event} = input) do
    launch_id =
      case Map.get(input, :sentinel_launch) do
        credential when is_binary(credential) ->
          Tightbeam.SentinelLaunches.resolve_in_txn(
            txn,
            credential,
            event.principal,
            event.qualified
          )

        _none ->
          nil
      end

    case {launch_id, event.declaration} do
      {nil, _declaration} ->
        {:ok, input}

      {launch_id, %{witness: _type} = declaration} ->
        case Tightbeam.SentinelEvidence.prepare_in_txn(txn, declaration, event.details) do
          {:ok, observation} ->
            {:ok, Map.put(input, :sentinel_binding, {launch_id, observation})}

          {:replay, fact_id} ->
            fact_in_txn(txn, fact_id)

          {:error, _denial} = error ->
            error
        end

      {launch_id, _declaration} ->
        {:ok, Map.put(input, :sentinel_binding, {launch_id, nil})}
    end
  end

  defp sentinel_binding_in_txn(_txn, input), do: {:ok, input}

  # A launch-bound reread of a recorded typed occurrence under its original key
  # differs from the stored payload only in its read time; it is the same fact.
  defp typed_key_replay?(txn, %{sentinel_event: %{}} = input, %{fact_id: fact_id}),
    do: match?(%{fact_id: ^fact_id}, sentinel_binding_in_txn(txn, input))

  defp typed_key_replay?(_txn, _input, _fact), do: false

  defp consequence_admission(txn, %{kind: "obligation-consequence-changed"} = input) do
    payload = input[:payload]
    scope = input[:scope]

    fields =
      ~w(assignmentId consequenceKey revision attentionRequestId evidenceAttestId explicitAttention)

    shape = is_map(payload) and Enum.sort(Map.keys(payload)) == Enum.sort(fields)

    valid =
      shape and payload["assignmentId"] == scope and
        Enum.all?(fields -- ["explicitAttention"], fn key ->
          is_binary(payload[key]) and byte_size(payload[key]) > 0
        end) and is_boolean(payload["explicitAttention"])

    if valid do
      rows =
        Txn.q(
          txn,
          "SELECT holderKey, COALESCE(currentOpenerSessionKey,openedBySession), openedByUser FROM assignments WHERE id=?1 AND state='open'",
          [scope]
        )

      authorized =
        case {rows, input[:principal]} do
          {[[holder, opener, owner]], {:session, actor}} ->
            actor == holder or actor == opener or
              Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [actor]) == [
                [owner]
              ]

          {[[_, _, _]], {:process, _}} ->
            true

          {[[_, _, owner]], {:user, actor}} ->
            actor == owner

          _ ->
            false
        end

      evidence =
        Txn.q(txn, "SELECT 1 FROM attests WHERE id=?1 AND assignmentId=?2", [
          payload["evidenceAttestId"],
          scope
        ])

      if authorized and evidence != [],
        do: :ok,
        else:
          {:error,
           %{
             code: "not_authorized",
             message: "consequence requires assignment authority and exact-assignment evidence"
           }}
    else
      {:error, %{code: "invalid", message: "invalid consequence payload or assignment scope"}}
    end
  end

  defp consequence_admission(_txn, %{kind: "landing.observed-merge"} = input) do
    case input[:payload] do
      payload when is_map(payload) ->
        fields = ~w(branch commit headCommit)

        valid =
          Enum.sort(Map.keys(payload)) == Enum.sort(fields) and
            valid_landing_scope?(input[:scope]) and
            is_binary(payload["branch"]) and payload["branch"] != "" and
            valid_commit_oid?(payload["commit"]) and valid_commit_oid?(payload["headCommit"])

        if valid,
          do: :ok,
          else: {:error, %{code: "invalid", message: "invalid observed merge payload or scope"}}

      _ ->
        {:error, %{code: "invalid", message: "invalid observed merge payload or scope"}}
    end
  end

  defp consequence_admission(txn, %{kind: "decision-request-filed"} = input) do
    payload = input[:payload]

    case Txn.q(
           txn,
           "SELECT kind, raiserId, ownerUserId, assignmentId, raisedAt, expecterSessionKey, expecterUserId FROM decision_requests WHERE id=?1",
           [input[:scope]]
         ) do
      [[kind, raiser, owner, assignment, raised_at, asked_session, asked_user]]
      when is_map(payload) ->
        addressed =
          cond do
            kind == "agent" and is_binary(asked_session) -> "session:" <> asked_session
            kind == "agent" and is_binary(asked_user) -> "user:" <> asked_user
            true -> "user:" <> owner
          end

        if input[:origin] == "process:tightbeam" and input[:owner_user_id] == owner and
             payload == %{
               "requestId" => input[:scope],
               "kind" => kind,
               "cause" => input[:cause],
               "creatingPrincipal" => input[:creating_principal],
               "raiserPrincipal" => raiser,
               "assignmentId" => assignment,
               "addressedPrincipal" => addressed,
               "raisedAt" => raised_at
             } and is_binary(input[:creating_principal]) and
             is_binary(input[:cause]) do
          :ok
        else
          {:error, %{code: "invalid", message: "filing fact must match its request"}}
        end

      _ ->
        {:error, %{code: "invalid", message: "filing fact requires a committed request"}}
    end
  end

  defp consequence_admission(_txn, %{kind: "decision-request-lifecycle"}), do: :ok

  defp consequence_admission(_txn, %{kind: _kind} = input) do
    if is_map(input[:sentinel_event]) do
      if is_map(input[:payload]),
        do: :ok,
        else: {:error, %{code: "invalid", message: "sentinel event requires detail values"}}
    else
      consequence_payload_admission(input)
    end
  end

  defp consequence_payload_admission(input) do
    if is_nil(input[:payload]),
      do: :ok,
      else: {:error, %{code: "invalid", message: "payload requires consequence kind"}}
  end

  defp consequence_replay(
         txn,
         %{kind: "obligation-consequence-changed", payload: payload} = input
       ) do
    rows =
      Txn.q(
        txn,
        "SELECT id, payload FROM condition_facts WHERE kind=?1 AND scope=?2 AND payload IS NOT NULL ORDER BY id",
        [input.kind, input.scope]
      )

    case Enum.find(rows, fn [_id, encoded] ->
           stored = JSON.decode!(encoded)
           stored["attentionRequestId"] == payload["attentionRequestId"]
         end) do
      [id, encoded] ->
        if JSON.decode!(encoded) == payload,
          do: fact_in_txn(txn, id),
          else:
            {:error,
             %{
               code: "conflict",
               message: "attention request already has different immutable content"
             }}

      nil ->
        same =
          Enum.find(Enum.reverse(rows), fn [_id, encoded] ->
            stored = JSON.decode!(encoded)

            stored["consequenceKey"] == payload["consequenceKey"] and
              stored["revision"] == payload["revision"]
          end)

        case {same, payload["explicitAttention"]} do
          {[id, _], false} -> fact_in_txn(txn, id)
          _ -> :new
        end
    end
  end

  defp consequence_replay(txn, %{kind: "landing.observed-merge", payload: payload} = input)
       when is_map(payload) do
    rows =
      Txn.q(
        txn,
        "SELECT id, payload FROM condition_facts WHERE kind=?1 AND scope=?2 AND payload IS NOT NULL ORDER BY id",
        [input.kind, input.scope]
      )

    case Enum.find(rows, fn [_id, encoded] ->
           JSON.decode!(encoded)["commit"] == payload["commit"]
         end) do
      [id, encoded] ->
        if JSON.decode!(encoded) == payload,
          do: fact_in_txn(txn, id),
          else:
            {:error,
             %{
               code: "conflict",
               message: "observed merge already has different immutable content"
             }}

      nil ->
        :new
    end
  end

  defp consequence_replay(_txn, _input), do: :new

  defp file_admitted_in_txn(txn, kind, origin, input) do
    ts = System.system_time(:millisecond)
    scope = Map.get(input, :scope)
    owner_user_id = Map.get(input, :owner_user_id) || owner_for_origin_in_txn(txn, origin)

    if kind == "user-alerted" and is_binary(scope) do
      :ok =
        Tightbeam.Assignments.transfer_retired_cannot_proceed_disposers_to_user_in_txn(
          txn,
          scope
        )
    end

    if payload = input[:payload] do
      Txn.q(
        txn,
        "INSERT INTO condition_facts (ts, kind, scope, origin, ownerUserId, payload) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        [ts, kind, scope, origin, owner_user_id, JSON.encode!(payload)]
      )
    else
      Txn.q(
        txn,
        "INSERT INTO condition_facts (ts, kind, scope, origin, ownerUserId) VALUES (?1, ?2, ?3, ?4, ?5)",
        [ts, kind, scope, origin, owner_user_id]
      )
    end

    [[fact_id]] = Txn.q(txn, "SELECT last_insert_rowid()")

    actor =
      case input[:principal] do
        {kind, id} when kind in [:session, :user, :process] and is_binary(id) ->
          {Atom.to_string(kind), id}

        nil when origin == "process:tightbeam" ->
          {"substrate", "tightbeam"}

        _ ->
          nil
      end

    if actor do
      {kind, id} = actor

      Txn.q(
        txn,
        "INSERT INTO condition_fact_provenance(factId,actorKind,actorId) VALUES (?1,?2,?3)",
        [fact_id, kind, id]
      )
    end

    case input[:sentinel_binding] do
      {launch_id, observation} ->
        :ok = Tightbeam.SentinelLaunches.bind_in_txn(txn, fact_id, launch_id)

        # Only a newly indexed observation reaches a plan. A replay never gets here.
        if observation do
          obs = Tightbeam.SentinelEvidence.record_in_txn(txn, fact_id, launch_id, observation)

          :ok =
            Tightbeam.WorkItemSummary.source_changed_in_txn(
              txn,
              {:sentinel, obs},
              input[:source_call]
            )
        end

      nil ->
        :ok
    end

    if kind == "obligation-consequence-changed" and not is_nil(input[:payload]) do
      payload = input[:payload]
      [[encoded]] = Txn.q(txn, "SELECT reminderState FROM assignments WHERE id=?1", [scope])

      state =
        if is_nil(encoded), do: %{"version" => 1, "claimEpoch" => 0}, else: JSON.decode!(encoded)

      state = Map.put(state, "currentConsequence", payload)

      Txn.q(txn, "UPDATE assignments SET reminderState=?1 WHERE id=?2", [
        JSON.encode!(state),
        scope
      ])
    end

    fact = %{
      fact_id: fact_id,
      ts: ts,
      kind: kind,
      scope: scope,
      origin: origin,
      payload: input[:payload]
    }

    :ok = SentinelSubscriptions.fulfill_fact_in_txn(txn, fact)
    :ok = Updates.wake_in_txn(txn, fact)
    :ok = Tightbeam.Assignments.release_cannot_proceed_in_txn(txn, fact)

    if kind == "escalation-ruled",
      do: Tightbeam.Recognition.fulfill_fact_in_txn(txn, kind, scope)

    EventLog.lifecycle_in_txn(
      txn,
      "condition_fact_filed",
      to_string(fact_id),
      "kind=#{kind} scope=#{scope || "nil"} by=#{origin}"
    )

    DB.record_row_commit(txn, condition_transition(fact, owner_user_id))
    fact
  end

  @spec file_idempotent(DB.server(), GenServer.server(), map()) :: map() | {:error, map()}
  def file_idempotent(db, scheduler, input) do
    {result, _filed?} = file_idempotent_with_effect(db, scheduler, input)
    result
  end

  @doc false
  def file_idempotent_with_effect(db, scheduler, input, firehose_call \\ nil) do
    input = Map.put(input, :source_call, firehose_call)

    case DB.transaction_then(
           db,
           fn txn ->
             key = Map.get(input, :idempotency_key)
             origin = Map.fetch!(input, :origin)

             prior = if is_binary(key), do: Idempotency.get_in_txn(txn, origin, "condition", key)

             outcome =
               if prior do
                 result =
                   with :ok <- sentinel_event_admission(input),
                        :ok <- consequence_admission(txn, input) do
                     fact = fact_in_txn(txn, prior.session_key)

                     if input[:payload] &&
                          (is_nil(fact) || fact.kind != input.kind || fact.scope != input[:scope] ||
                             (fact.payload != input[:payload] and
                                not typed_key_replay?(txn, input, fact))) do
                       {:error,
                        %{
                          code: "conflict",
                          message: "condition key already has different immutable content"
                        }}
                     else
                       fact
                     end
                   end

                 {result, false}
               else
                 # Typed semantic replay can return an existing fact without a wire key.
                 [[before_id]] = Txn.q(txn, "SELECT COALESCE(MAX(id), 0) FROM condition_facts")

                 case file_in_txn(txn, input) do
                   %{fact_id: fact_id} = fact ->
                     if is_binary(key) do
                       Idempotency.put_in_txn(txn, %{
                         owner_user_id: origin,
                         operation: "condition",
                         idempotency_key: key,
                         session_key: to_string(fact_id)
                       })
                     end

                     {fact, fact_id > before_id}

                   error ->
                     {error, false}
                 end
               end

             case {outcome, firehose_call} do
               {{%{fact_id: _} = fact, true}, %{} = call} ->
                 if fact.kind == "landing.observed-merge" do
                   # Keep rowVersion changes and complete work-item notices atomic with the
                   # observer fact. Replays take the `false` branch and do not republish.
                   Tightbeam.WorkItemSummary.publish_observed_merge_in_txn(txn, fact, call)
                 end

                 Tightbeam.Firehose.Publisher.maybe_accepted_in_txn(txn, call, fact)

               {{%{fact_id: _}, false}, %{} = call} ->
                 Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

               _ ->
                 :ok
             end

             outcome
           end,
           fn txn, {result, filed?} ->
             Tightbeam.Wakes.row_commit_in_txn(txn, [])

             if filed? do
               {result, deliveries} = recognize_after_commit(txn, result)
               {result, deliveries, true}
             else
               {result, [], false}
             end
           end,
           fallback: fn {result, filed?} -> {result, [], filed?} end,
           retry_deliveries: true,
           data_kind: "condition-fact-recognition",
           data_transitions: fn _txn, {result, filed?} ->
             {{result, [], filed?}, [], if(filed?, do: recognized_fact_ids(result), else: [])}
           end
         ) do
      {:ok, {result, deliveries, filed?}} ->
        complete_deliveries(db, scheduler, deliveries)
        if filed?, do: notify_scheduler(scheduler, result)
        {result, filed?}

      {:error, error} ->
        raise error
    end
  end

  defp recognize_after_commit(txn, %{fact_id: fact_id} = fact) do
    {fact, Wakes.recognize_condition_fact_in_txn(txn, fact_id)}
  end

  defp recognize_after_commit(_txn, result), do: {result, []}

  # The fact recognize_after_commit/2 recognizes for a filing's result.
  defp recognized_fact_ids(%{fact_id: fact_id}) when is_integer(fact_id), do: [fact_id]
  defp recognized_fact_ids(_result), do: []

  @doc false
  @spec recognize_in_txn(Txn.t(), pos_integer()) :: [term()]
  def recognize_in_txn(%Txn{} = txn, fact_id) do
    case fact_in_txn(txn, fact_id) do
      %{fact_id: ^fact_id} = fact ->
        {_fact, deliveries} = recognize_after_commit(txn, fact)
        deliveries

      _ ->
        []
    end
  end

  defp owner_for_origin_in_txn(txn, "user:" <> owner_user_id) do
    case Txn.q(txn, "SELECT userId FROM users WHERE userId=?1", [owner_user_id]) do
      [[^owner_user_id]] -> owner_user_id
      _ -> nil
    end
  end

  defp owner_for_origin_in_txn(txn, "session:" <> session_key) do
    case Txn.q(
           txn,
           "SELECT s.ownerUserId FROM sessions s JOIN users u ON u.userId=s.ownerUserId WHERE s.sessionKey=?1",
           [session_key]
         ) do
      [[owner_user_id]] -> owner_user_id
      _ -> nil
    end
  end

  defp owner_for_origin_in_txn(txn, "agent:" <> role) do
    with {:ok, key, false} <- Tightbeam.Origin.resolve_agent(txn, role),
         %{owner_user_id: owner} <- Tightbeam.Org.get(txn, key) do
      owner
    else
      _ -> nil
    end
  end

  defp owner_for_origin_in_txn(_txn, _origin), do: nil

  @doc false
  def complete_deliveries(db, deliveries),
    do: complete_deliveries(db, Tightbeam.WakeScheduler, deliveries)

  @doc false
  def complete_deliveries(db, _scheduler, deliveries) do
    {_batch_ready, direct} =
      Enum.split_with(deliveries, &match?({:condition_batch_ready, _}, &1))

    Enum.each(direct, fn delivery ->
      try do
        Gateway.complete_delivery(db, delivery)
      catch
        :exit, {:noproc, _call} -> :ok
      end
    end)

    # The caller nudges the scheduler after this post-commit step. It owns the
    # batch-ready delivery turn; do not call :fire_due on a nudge-only test or
    # adapter scheduler here.
    :ok
  end

  defp notify_scheduler(scheduler, %{fact_id: fact_id}),
    do: Wakes.nudge_matching(scheduler, fact_id)

  defp notify_scheduler(_scheduler, _result), do: :ok

  @doc false
  def filing_transition_in_txn(txn, owner_user_id, request_id) do
    case Txn.q(
           txn,
           """
           SELECT id,payload FROM condition_facts
           WHERE kind='decision-request-filed' AND ownerUserId=?1 AND scope=?2
           """,
           [owner_user_id, request_id]
         ) do
      [[id, payload]] ->
        condition_transition(
          %{
            kind: "decision-request-filed",
            scope: request_id,
            fact_id: id,
            payload: JSON.decode!(payload)
          },
          owner_user_id
        )

      [] ->
        nil
    end
  end

  defp condition_transition(fact, owner_user_id) do
    bindings = %{
      conditionKind: fact.kind,
      conditionScope: fact.scope,
      conditionAfterId: fact.fact_id - 1,
      conditionFactId: fact.fact_id
    }

    bindings =
      case fact.kind do
        "decision-request-filed" ->
          Map.merge(bindings, %{
            decisionRequestId: fact.scope,
            assignmentId: fact.payload["assignmentId"]
          })

        "decision-request-lifecycle" ->
          Map.merge(bindings, %{
            decisionRequestId: fact.scope,
            decisionRequestTransition: fact.payload["transition"],
            decisionRequestStatus: fact.payload["status"],
            decisionRequestResolverPrincipal: fact.payload["resolverPrincipal"],
            decisionRequestResolverSession: fact.payload["resolverSessionKey"]
          })

        _ ->
          bindings
      end

    principal =
      case fact.kind do
        "decision-request-filed" -> fact.payload["creatingPrincipal"]
        "decision-request-lifecycle" -> fact.payload["resolverPrincipal"]
        _ -> fact.origin
      end

    %{
      verb: "condition",
      domain: "condition_fact",
      row_id: fact.fact_id,
      owner_user_id: owner_user_id,
      principal: principal,
      cause: if(fact.kind == "decision-request-filed", do: fact.payload["cause"]),
      bindings: bindings,
      field: %{name: "id", old: nil, new: fact.fact_id}
    }
  end

  @spec latest(DB.server(), String.t(), String.t() | nil) :: map() | nil
  def latest(db, kind, scope \\ nil) do
    {sql, params} =
      if is_nil(scope) do
        {"SELECT id, ts, kind, scope, origin, payload FROM condition_facts WHERE kind = ?1 ORDER BY id DESC LIMIT 1",
         [kind]}
      else
        {"SELECT id, ts, kind, scope, origin, payload FROM condition_facts INDEXED BY condition_facts_match WHERE kind = ?1 AND scope = ?2 ORDER BY id DESC LIMIT 1",
         [kind, scope]}
      end

    case DB.query(db, sql, params) do
      {:ok, [[id, ts, fact_kind, fact_scope, origin, payload]]} ->
        %{
          id: id,
          ts: ts,
          kind: fact_kind,
          scope: fact_scope,
          origin: origin,
          payload: payload && JSON.decode!(payload)
        }

      {:ok, []} ->
        nil
    end
  end

  @doc "Read one stored condition fact by its existing identifier."
  @spec by_id(DB.server(), pos_integer()) :: map() | nil
  def by_id(db, fact_id) when is_integer(fact_id) and fact_id > 0 do
    case DB.query(
           db,
           "SELECT id, ts, kind, scope, origin FROM condition_facts WHERE id = ?1",
           [fact_id]
         ) do
      {:ok, [[id, ts, kind, scope, origin]]} ->
        %{id: id, ts: ts, kind: kind, scope: scope, origin: origin}

      {:ok, []} ->
        nil
    end
  end

  @doc """
  Whether the assert kind of a standing pair currently STANDS for `scope`:
  the latest fact of either kind in the pair is the assert. Derived, never
  stored — the stream keeps every assertion and retraction, and this is the
  one honest way to ask "is it true right now" (spec production-machine-v1).

  Raises on a kind with no declared retract pair: standing-ness is only
  defined for kinds designed as pairs, and asking it of an occurrence kind
  is a category error, not an empty answer.
  """
  @spec standing?(DB.server(), String.t(), String.t()) :: boolean()
  def standing?(db, assert_kind, scope) do
    retract_kind = Map.fetch!(@standing_pairs, assert_kind)

    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT kind FROM condition_facts INDEXED BY condition_facts_match
        WHERE kind IN (?1, ?2) AND scope = ?3
        ORDER BY id DESC LIMIT 1
        """,
        [assert_kind, retract_kind, scope]
      )

    match?([[^assert_kind]], rows)
  end

  @doc "standing?/3 inside the caller's transaction — for act-time recognition."
  @spec standing_in_txn?(Txn.t(), String.t(), String.t()) :: boolean()
  def standing_in_txn?(%Txn{} = txn, assert_kind, scope) do
    retract_kind = Map.fetch!(@standing_pairs, assert_kind)

    rows =
      Txn.q(
        txn,
        """
        SELECT kind FROM condition_facts
        WHERE kind IN (?1, ?2) AND scope = ?3
        ORDER BY id DESC LIMIT 1
        """,
        [assert_kind, retract_kind, scope]
      )

    match?([[^assert_kind]], rows)
  end

  @doc "Record one authenticated CLI-version observation without fabricating an agent judgment."
  @spec observe_cli_compatibility(
          DB.server(),
          String.t(),
          :compatible | :incompatible,
          String.t(),
          String.t(),
          String.t()
        ) ::
          :recorded | :cleared | :unchanged | {:error, term()}
  def observe_cli_compatibility(db, session_key, state, offered, required, path)
      when state in [:compatible, :incompatible] and is_binary(session_key) and is_binary(offered) and
             is_binary(required) and is_binary(path) do
    kind = if state == :compatible, do: "cli-compatible", else: "cli-incompatible"

    # Every authenticated CLI call observes its version, and nearly always nothing
    # changed. Ask that on a reader first, so an unchanged observation never
    # takes the database writer; the transaction below re-checks before filing.
    case cli_compatibility_unchanged?(db, kind, session_key) do
      {:ok, true} -> :unchanged
      {:ok, false} -> record_cli_compatibility(db, kind, session_key, offered, required, path)
      {:error, reason} -> {:error, reason}
    end
  end

  defp cli_compatibility_unchanged?(db, kind, session_key) do
    case DB.query(
           db,
           """
           SELECT kind FROM condition_facts INDEXED BY condition_facts_match
           WHERE kind IN ('cli-incompatible', 'cli-compatible') AND scope = ?1
           ORDER BY id DESC LIMIT 1
           """,
           [session_key]
         ) do
      {:ok, rows} -> {:ok, cli_compatibility_standing(rows) == kind}
      {:error, reason} -> {:error, reason}
    end
  end

  defp cli_compatibility_standing([["cli-incompatible"]]), do: "cli-incompatible"
  defp cli_compatibility_standing(_rows), do: "cli-compatible"

  defp record_cli_compatibility(db, kind, session_key, offered, required, path) do
    case DB.transaction(db, fn txn ->
           incompatible? = standing_in_txn?(txn, "cli-incompatible", session_key)

           if (kind == "cli-incompatible" and incompatible?) or
                (kind == "cli-compatible" and not incompatible?) do
             :unchanged
           else
             fact =
               file_in_txn(txn, %{
                 kind: kind,
                 scope: session_key,
                 origin: "process:tightbeam"
               })

             EventLog.lifecycle_in_txn(
               txn,
               "cli_compatibility_observed",
               to_string(fact.fact_id),
               "session=#{session_key} offered=#{offered} required=#{required} path=#{path}"
             )

             if kind == "cli-incompatible", do: :recorded, else: :cleared
           end
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The literal condition scope for one shared harness process."
  @spec harness_scope(String.t(), String.t()) :: String.t()
  def harness_scope(harness, host)
      when is_binary(harness) and harness != "" and is_binary(host) and host != "" do
    JSON.encode!([harness, host])
  end

  @doc "Whether one failure class currently stands for a shared harness process."
  @spec harness_failure_standing?(DB.server(), String.t(), String.t(), String.t()) :: boolean()
  def harness_failure_standing?(db, harness, host, failure_class) do
    standing?(
      db,
      Map.fetch!(@harness_health_kinds, {failure_class, :assert}),
      harness_scope(harness, host)
    )
  end

  @doc "Whether either distinct harness failure class currently stands."
  @spec harness_unavailable?(DB.server(), String.t(), String.t()) :: boolean()
  def harness_unavailable?(db, harness, host) do
    Enum.any?(
      @harness_failure_classes,
      fn failure_class ->
        harness_failure_standing?(db, harness, host, failure_class)
      end
    )
  end

  @doc "The transaction-owned form of the all-class harness availability gate."
  @spec harness_unavailable_in_txn?(Txn.t(), String.t(), String.t()) :: boolean()
  def harness_unavailable_in_txn?(%Txn{} = txn, harness, host) do
    scope = harness_scope(harness, host)

    Enum.any?(@harness_failure_classes, fn failure_class ->
      assert_kind = Map.fetch!(@harness_health_kinds, {failure_class, :assert})
      standing_in_txn?(txn, assert_kind, scope)
    end)
  end

  @doc "File one harness-health assertion or retraction inside its incident transaction."
  @spec file_harness_health_in_txn(
          Txn.t(),
          String.t(),
          String.t(),
          String.t(),
          :assert | :retract
        ) :: map()
  def file_harness_health_in_txn(%Txn{} = txn, harness, host, failure_class, transition)
      when transition in [:assert, :retract] do
    file_in_txn(txn, %{
      kind: Map.fetch!(@harness_health_kinds, {failure_class, transition}),
      scope: harness_scope(harness, host),
      origin: "process:tightbeam"
    })
  end

  @doc """
  Whether ANY fact of `kind` has ever been filed. The cheap existence guard
  in front of per-row standing checks on hot paths (every delivered turn asks
  about `user-alerted`; almost every database has never filed one).
  """
  @spec any?(DB.server(), String.t()) :: boolean()
  def any?(db, kind) do
    {:ok, rows} = DB.query(db, "SELECT 1 FROM condition_facts WHERE kind = ?1 LIMIT 1", [kind])
    rows != []
  end

  @doc "Read observed successful merges associated with any of the supplied commit ids."
  @spec landings_for_commits(DB.server() | Txn.t(), [String.t()]) :: [map()]
  def landings_for_commits(source, commits) when is_list(commits) do
    commits = commits |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

    if commits == [] do
      []
    else
      rows =
        query_landing_rows(
          source,
          """
          SELECT id, ts, scope, payload
          FROM condition_facts INDEXED BY condition_facts_landing_commit
          WHERE kind = 'landing.observed-merge' AND payload IS NOT NULL
            AND json_extract(payload, '$.commit') IN (SELECT value FROM json_each(?1))
          UNION
          SELECT id, ts, scope, payload
          FROM condition_facts INDEXED BY condition_facts_landing_head
          WHERE kind = 'landing.observed-merge' AND payload IS NOT NULL
            AND json_extract(payload, '$.headCommit') IN (SELECT value FROM json_each(?1))
          ORDER BY ts, id
          """,
          [JSON.encode!(commits)]
        )

      rows
      |> Enum.map(&landing_record!/1)
      |> Enum.sort_by(fn {record, id} ->
        {record["observedAt"], record["pullRequest"], id}
      end)
      |> Enum.map(&elem(&1, 0))
    end
  end

  defp query_landing_rows(%Txn{} = txn, sql, params), do: Txn.q(txn, sql, params)

  defp query_landing_rows(db, sql, params) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end

  defp landing_record!([id, ts, scope, encoded_payload]) do
    payload = JSON.decode!(encoded_payload)

    unless is_integer(id) and is_integer(ts) and is_map(payload) and
             is_binary(payload["branch"]) and payload["branch"] != "" and
             valid_commit_oid?(payload["commit"]) and valid_commit_oid?(payload["headCommit"]) do
      raise ArgumentError, "invalid stored observed merge record"
    end

    {repository, pull_request} = landing_scope_identity!(scope)

    {
      %{
        "repository" => repository,
        "branch" => payload["branch"],
        "commit" => payload["commit"],
        "headCommit" => payload["headCommit"],
        "pullRequest" => pull_request,
        "observedAt" => ts
      },
      id
    }
  end

  defp landing_scope_identity!(scope) when is_binary(scope) do
    if valid_landing_scope?(scope) do
      [repository, number] = String.split(scope, "#", parts: 2)
      {pull_request, ""} = Integer.parse(number)
      {repository, pull_request}
    else
      raise ArgumentError, "invalid stored observed merge scope"
    end
  end

  defp landing_scope_identity!(_scope),
    do: raise(ArgumentError, "invalid stored observed merge scope")

  defp valid_landing_scope?(scope) when is_binary(scope) do
    Regex.match?(
      ~r/\A[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9_])?\/[A-Za-z0-9._-]+#[1-9][0-9]*\z/,
      scope
    )
  end

  defp valid_landing_scope?(_scope), do: false

  defp valid_commit_oid?(value) when is_binary(value),
    do: Regex.match?(~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/, value)

  defp valid_commit_oid?(_value), do: false

  defp fact_in_txn(txn, fact_id) do
    case Txn.q(
           txn,
           "SELECT id, ts, kind, scope, origin, payload FROM condition_facts WHERE id = ?1",
           [
             fact_id
           ]
         ) do
      [[id, ts, kind, scope, origin, payload]] ->
        %{
          fact_id: id,
          ts: ts,
          kind: kind,
          scope: scope,
          origin: origin,
          payload: if(is_nil(payload), do: nil, else: JSON.decode!(payload))
        }

      [] ->
        nil
    end
  end

  # Both directions of the kind rule (spec production-machine-v1 §Standing
  # facts). Reserved kinds are the substrate's own observations; agent-only
  # kinds are an agent's judgment, which the substrate is forbidden to assert
  # — a substrate that files `work-blocked` has decided something.
  defp kind_authority(kind, origin) do
    reserved? = kind in @reserved_kinds or String.starts_with?(kind, "subagent_")

    cond do
      reserved? and origin != "process:tightbeam" ->
        {:error, %{code: "reserved_kind", message: "condition kind is reserved: #{kind}"}}

      kind in @agent_only_kinds and origin == "process:tightbeam" ->
        {:error,
         %{
           code: "agent_only_kind",
           message: "condition kind is an agent judgment the substrate may not assert: #{kind}"
         }}

      true ->
        :ok
    end
  end
end
