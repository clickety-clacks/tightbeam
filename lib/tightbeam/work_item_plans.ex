defmodule Tightbeam.WorkItemPlans do
  @moduledoc "Optional, ordered work plans and independently resolved confirmation sources."
  alias Tightbeam.{DB, WorkItems}
  alias Tightbeam.DB.Txn
  alias Tightbeam.WorkItemPlans.{ArtifactDigest, DecisionChoice, FixedReview, History, Witness}
  alias Tightbeam.WorkItemPlans.Sources

  @ddl """
  CREATE TABLE work_item_plans (
    workItemId TEXT PRIMARY KEY REFERENCES work_items(id),
    document TEXT NOT NULL CHECK(json_valid(document))
  )
  """

  def ensure_schema(db), do: install(db, &ensure_table(&1, "work_item_plans", @ddl))

  @doc false
  def ensure_history_schema(db) do
    install(db, fn txn ->
      ensure_table(txn, "work_item_plan_history", History.ddl())

      Txn.q(txn, """
      CREATE UNIQUE INDEX IF NOT EXISTS work_item_plan_current
      ON work_item_plan_history(workItemId,stepId,expectationId)
      WHERE supersededAtVersion IS NULL
      """)

      Txn.q(txn, """
      CREATE INDEX IF NOT EXISTS work_item_plan_source
      ON work_item_plan_history(json_extract(document,'$.sourceKey'),workItemId)
      WHERE supersededAtVersion IS NULL AND json_extract(document,'$.sourceKey') IS NOT NULL
      """)
    end)
  end

  defp install(db, fun) do
    case DB.transaction(db, fun) do
      {:ok, _} -> :ok
      {:error, error} -> raise error
    end
  end

  defp ensure_table(txn, name, ddl) do
    sql = "SELECT sql FROM sqlite_master WHERE type='table' AND name=?1"

    case Txn.q(txn, sql, [name]) do
      [] ->
        Txn.q(txn, ddl)

      [[stored]] ->
        if normalize(stored) != normalize(ddl),
          do: raise(Tightbeam.Schema.ShapeError, message: "incompatible #{name} schema")
    end
  end

  defp normalize(sql), do: sql |> String.replace(~r/\s+/, " ") |> String.trim()

  def editing?(params), do: Map.has_key?(params, :plan) or Map.has_key?(params, :plan_patch)

  def update_in_txn(txn, item, params) do
    with :ok <- isolated_edit(params),
         previous = load(txn, item.id),
         {:ok, document} <- edit(txn, item.id, previous, params) do
      if document == previous do
        {:updated, item, false}
      else
        WorkItems.touch_version_in_txn(txn, item.id)
        save_in_txn(txn, item.id, previous, document)
        {:plan_updated, true}
      end
    end
  end

  defp save_in_txn(txn, id, previous, document) do
    Txn.q(
      txn,
      "INSERT INTO work_item_plans(workItemId,document) VALUES (?1,?2) ON CONFLICT(workItemId) DO UPDATE SET document=excluded.document",
      [id, JSON.encode!(document)]
    )

    History.record_in_txn(txn, id, previous, document)
  end

  # Resolve only declarations using the changed source and preserve all edit metadata.
  def refresh_in_txn(txn, id, source, version) do
    previous = load(txn, id)

    if previous do
      document =
        Map.update!(previous, "steps", fn steps ->
          Enum.map(steps, &refresh_step(txn, id, &1, source))
        end)

      if document != previous do
        if version == :advance, do: WorkItems.touch_version_in_txn(txn, id)
        save_in_txn(txn, id, previous, document)
        true
      end
    end
  end

  defp refresh_step(txn, id, %{"witness" => witness} = step, source) do
    results = Map.new(witness["results"], &{&1["id"], &1})

    refreshed =
      Witness.reconcile(witness, entries(witness), fn entry ->
        previous = results[entry["id"]]

        case {entry["kind"], source} do
          {"decision.choice", {:decisions, requests}} ->
            if entry["subject"]["decisionRequestId"] in requests,
              do: DecisionChoice.resolve_in_txn(txn, id, entry),
              else: previous

          {"artifact.digest", {:artifacts, readings}} ->
            ArtifactDigest.resolve(entry, previous, readings[entry["subject"]["artifactId"]])

          {"review.verdict", producers} when is_list(producers) ->
            if entry["subject"]["producerAssignment"] in producers,
              do: resolve_review(txn, id, entry, step["claimActors"]),
              else: previous

          {"review.pull", producers} when is_list(producers) ->
            if entry["subject"]["producerAssignment"] in producers,
              do: Sources.resolve(txn, id, entry, previous, step["claimActors"]),
              else: previous

          {_, {:selected, keys}} ->
            if MapSet.member?(keys, Sources.key(entry)),
              do: Sources.resolve(txn, id, entry, previous, step["claimActors"]),
              else: previous

          _ ->
            previous
        end
      end)

    Map.put(step, "witness", refreshed)
  end

  defp refresh_step(_, _, step, _), do: step

  defp resolve_review(txn, id, entry, actors) do
    case FixedReview.resolve_in_txn(txn, id, entry, actors) do
      :unrelated_producer ->
        %{"state" => "unknown", "reason" => "unavailable", "asOf" => nil, "attestId" => nil}

      result ->
        result
    end
  end

  defp entries(nil), do: []
  defp entries(witness), do: Enum.map(witness["results"], & &1["declaration"])

  defp isolated_edit(params) do
    if (Map.has_key?(params, :plan) and Map.has_key?(params, :plan_patch)) or
         Enum.any?(
           ~w(title body clear_body is_bug priority spec_ref_name spec_ref_sha256 delivery_owner_session_key)a,
           &Map.has_key?(params, &1)
         ),
       do:
         invalid("plan edits must be separate from metadata/body edits; supply plan or planPatch"),
       else: :ok
  end

  defp edit(txn, id, old, %{plan: plan, principal: principal}) do
    replace(txn, id, old, plan, principal)
  end

  defp edit(txn, id, old, %{plan_patch: patch, principal: principal})
       when is_map(patch) and not is_nil(old) do
    with :ok <-
           keys(
             patch,
             ~w(currentStepId currentStepIds stepId title status failureReason confirmations sessionKeys assignmentIds expects)
           ),
         true <- Enum.any?(~w(currentStepId currentStepIds stepId), &Map.has_key?(patch, &1)),
         true <-
           Map.has_key?(patch, "stepId") or
             Enum.all?(Map.keys(patch), &(&1 in ~w(currentStepId currentStepIds))),
         true <-
           not Map.has_key?(patch, "stepId") or
             Enum.any?(old["steps"], &(&1["id"] == patch["stepId"])) do
      steps =
        Enum.map(old["steps"], fn step ->
          input = Map.take(step, ~w(id title status failureReason sessionKeys assignmentIds))

          if step["id"] == patch["stepId"] do
            input = Map.merge(input, Map.drop(patch, ~w(currentStepId currentStepIds stepId)))

            input =
              if patch["confirmations"] == [],
                do: Map.put(input, :clear_manual, true),
                else: input

            if Map.has_key?(patch, "status") and patch["status"] != "failed" and
                 not Map.has_key?(patch, "failureReason"),
               do: Map.put(input, "failureReason", nil),
               else: input
          else
            input
          end
        end)

      replace(
        txn,
        id,
        old,
        %{
          "steps" => steps,
          "currentStepIds" =>
            if(Enum.any?(~w(currentStepIds currentStepId), &Map.has_key?(patch, &1)),
              do: active_ids(patch),
              else: old["currentStepIds"]
            )
        },
        principal
      )
    else
      _ ->
        invalid("planPatch requires an existing plan and stepId, or currentStepIds/currentStepId")
    end
  end

  defp edit(_, _, _, _), do: invalid("invalid plan or planPatch")

  defp replace(_txn, _id, _old, nil, _principal), do: {:ok, nil}

  defp replace(txn, id, old, plan, principal) when is_map(plan) do
    with :ok <- keys(plan, ~w(steps currentStepId currentStepIds)),
         steps when is_list(steps) <- plan["steps"],
         true <- Enum.all?(steps, &is_map/1),
         ids = Enum.map(steps, & &1["id"]),
         true <- Enum.all?(ids, &text?/1) and length(Enum.uniq(ids)) == length(ids),
         current = active_ids(plan),
         true <- is_list(current) and Enum.all?(current, &(&1 in ids)) do
      previous = Map.new((old && old["steps"]) || [], &{&1["id"], &1})

      result =
        Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, acc} ->
          case step(txn, id, previous[step["id"]], step, principal) do
            {:ok, value} -> {:cont, {:ok, acc ++ [value]}}
            error -> {:halt, error}
          end
        end)

      case result do
        {:ok, steps} ->
          candidate = %{
            "steps" => steps,
            "currentStepIds" => current,
            "currentStepId" => List.first(current)
          }

          if old && Map.take(old, ~w(steps currentStepId currentStepIds)) == candidate,
            do: {:ok, old},
            else: {:ok, Map.merge(candidate, attribution(principal))}

        error ->
          error
      end
    else
      _ ->
        invalid(
          "plan requires steps with unique nonblank ids and currentStepIds belonging to the plan (or legacy currentStepId/null)"
        )
    end
  end

  defp replace(_, _, _, _, _), do: invalid("plan must be an object or null")

  defp step(txn, item_id, old, input, principal) do
    status = Map.get(input, "status", "pending")
    reason = input["failureReason"]

    with :ok <-
           keys(input, [
             :clear_manual
             | ~w(id title status failureReason confirmations sessionKeys assignmentIds expects)
           ]),
         true <- text?(input["title"]) and status in ~w(pending done failed),
         true <- is_nil(reason) or (status == "failed" and is_binary(reason)),
         true <- Enum.all?(~w(sessionKeys assignmentIds), &valid_links?(input, &1)) do
      same_claim = old && normalize(old["title"]) == normalize(input["title"])
      retained = if same_claim, do: old, else: nil

      report_changed =
        is_nil(retained) or retained["status"] != status or retained["failureReason"] != reason

      actors =
        if report_changed,
          do: Enum.uniq(((retained && retained["claimActors"]) || []) ++ [actor(principal)]),
          else: retained["claimActors"]

      since =
        if retained,
          do: retained["claimSince"],
          else: if(old, do: System.system_time(:millisecond), else: 0)

      with {:ok, declarations} <- declarations(txn, item_id, old, input),
           {:ok, refs} <- manual_refs(txn, item_id, retained, input, actors, since, declarations) do
        prior = Map.new(old["witness"]["results"] || [], &{&1["id"], &1})

        witness =
          Witness.reconcile(old["witness"], declarations, fn
            %{"kind" => "adapter.tool"} = entry ->
              Sources.resolve(txn, item_id, entry, prior[entry["id"]], actors)

            %{"kind" => "decision.choice"} = entry ->
              DecisionChoice.resolve_in_txn(txn, item_id, entry)

            %{"kind" => "artifact.digest"} = entry ->
              ArtifactDigest.resolve(entry, prior[entry["id"]], nil)

            %{"kind" => "review.pull"} = entry ->
              previous = prior[entry["id"]]
              subject = entry["subject"]

              active =
                case previous do
                  %{"declaration" => ^entry} -> previous
                  %{"declaration" => %{"subject" => ^subject}} -> Map.delete(previous, "matched")
                  _ -> nil
                end

              Sources.resolve(txn, item_id, entry, active, actors)

            entry ->
              resolve_review(txn, item_id, entry, actors)
          end)

        candidate =
          Map.merge(Map.take(input, ~w(id title sessionKeys assignmentIds)), %{
            "status" => status,
            "failureReason" => reason,
            "confirmations" => refs,
            "claimActors" => actors,
            "claimSince" => since
          })
          |> report(old, report_changed, principal)
          |> then(fn step -> if witness, do: Map.put(step, "witness", witness), else: step end)

        if old && Map.drop(old, ~w(updatedAt updatedBySession updatedByUser)) == candidate,
          do: {:ok, old},
          else: {:ok, Map.merge(candidate, attribution(principal))}
      else
        %{code: _} = error -> error
        _ -> invalid(confirmation_help())
      end
    else
      _ ->
        invalid(
          "step requires id, title, pending/done/failed status and an optional failureReason on failed steps; sessionKeys/assignmentIds are lists of nonblank strings"
        )
    end
  end

  defp declarations(txn, id, _old, %{"expects" => values}) do
    with {:ok, entries} <- Witness.normalize(values),
         true <- Enum.all?(entries, &linked_entry?(txn, id, &1)) do
      {:ok, entries}
    else
      _ ->
        invalid(
          "expects requires review.verdict, review.pull, artifact.digest, decision.choice or adapter.tool entries on this work item"
        )
    end
  end

  defp declarations(_, _, old, _), do: {:ok, entries(old["witness"])}

  defp linked_entry?(txn, id, %{"kind" => "adapter.tool"} = entry),
    do: Sources.tool_linked?(txn, id, entry)

  defp linked_entry?(txn, id, %{"kind" => "decision.choice"} = entry),
    do: DecisionChoice.linked?(txn, id, entry)

  defp linked_entry?(txn, id, entry) do
    producer = entry["subject"]["producerAssignment"]

    Tightbeam.Assignments.resolved_work_item_id_in_txn(txn, producer) == id and
      (entry["kind"] != "artifact.digest" or ArtifactDigest.linked?(txn, id, entry))
  end

  # A legacy full replacement echoes [] from a declared step. Only an
  # explicit confirmations patch clears the hidden manual references.
  defp manual_refs(txn, id, retained, input, actors, since, declarations) do
    inherited = retained["confirmations"] || []
    supplied = input["confirmations"]

    cond do
      input[:clear_manual] ->
        {:ok, []}

      retained["witness"] && (supplied == [] or not Map.has_key?(input, "confirmations")) ->
        {:ok, inherited}

      Map.has_key?(input, "confirmations") and is_list(supplied) ->
        references(txn, id, supplied, actors, since)

      Map.has_key?(input, "confirmations") ->
        invalid(confirmation_help())

      declarations != [] ->
        {:ok, inherited}

      true ->
        refs =
          Enum.filter(inherited, fn ref ->
            source = resolve(txn, id, ref)
            source && source_actor(source) not in actors && source["confirmedAt"] >= since
          end)

        {:ok, refs}
    end
  end

  defp report(step, old, false, _principal), do: Map.merge(step, Map.take(old, ["report"]))

  defp report(step, _old, true, {kind, _}) do
    author = %{session: "agent", user: "human", process: "process"}[kind]
    by = if author, do: %{"kind" => author, "relation" => nil}
    Map.put(step, "report", %{"at" => System.system_time(:millisecond), "by" => by})
  end

  defp references(txn, item_id, refs, actors, since) do
    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, acc} ->
      with true <- is_map(ref),
           :ok <- keys(ref, ~w(sourceType sourceId)),
           true <- text?(ref["sourceId"]),
           source when is_map(source) <- resolve(txn, item_id, ref),
           false <- source_actor(source) in actors,
           true <- source["confirmedAt"] >= since do
        {:cont, {:ok, Enum.uniq(acc ++ [ref])}}
      else
        _ -> {:halt, invalid(confirmation_help())}
      end
    end)
  end

  defp confirmation_help do
    "confirmations require sourceType/sourceId references to independent positive evidence on this work item: " <>
      "attest verdict reviewed-clean, verified, merged or release-approved; a trusted positive process check/merge/release fact; " <>
      "or a decisionRequest with a human approve/allow/yes/accept/confirmed choice or answer (including a recorded relay), " <>
      "or a human statute allow ruling, even after consumption. Link decisions by assignment or context.workItemId. " <>
      "Notes, files, self-confirmation, negative outcomes, authored proof fields and free-text rationale do not qualify."
  end

  def attach_many(db, rows) do
    ids = JSON.encode!(Enum.map(rows, & &1.id))

    documents =
      query(
        db,
        "SELECT workItemId,document FROM work_item_plans WHERE workItemId IN (SELECT value FROM json_each(?1))",
        [ids]
      )
      |> Map.new(fn [id, doc] -> {id, JSON.decode!(doc)} end)

    Enum.map(rows, fn row -> Map.put(row, :plan, project(db, row.id, documents[row.id])) end)
  end

  @doc "Limit the additive plan projection to the existing work-item and source readers."
  def scope_notice(_db, %{"resource" => "work items", "payload" => payload} = notice, principal) do
    if Map.has_key?(payload, "plan") do
      readable =
        principal.is_admin or principal.kind == "session" or
          (principal.kind == "user" and is_binary(principal.id) and
             payload["ownerUserId"] == principal.id)

      payload =
        if readable,
          do: Map.update!(payload, "plan", &redact_plan_descriptions/1),
          else: Map.delete(payload, "plan")

      Map.put(notice, "payload", payload)
    else
      notice
    end
  end

  def scope_notice(_db, notice, _principal), do: notice

  defp redact_plan_descriptions(nil), do: nil

  defp redact_plan_descriptions(plan) do
    Map.update!(plan, "steps", fn steps ->
      Enum.map(steps, fn step ->
        Map.update!(step, "confirmations", fn confirmations ->
          Enum.map(confirmations, fn confirmation ->
            Map.merge(confirmation, %{
              "confirmedBySession" => nil,
              "confirmedByUser" => nil,
              "confirmedByProcess" => nil,
              "summary" => nil
            })
          end)
        end)
      end)
    end)
  end

  defp project(_, _, nil), do: nil

  defp project(db, id, plan) do
    Map.update!(normalize_active(plan), "steps", fn steps ->
      Enum.map(steps, fn step ->
        public = Map.drop(step, ~w(claimActors claimSince report witness))

        if witness = step["witness"] do
          report = step["report"]

          public
          |> Map.put("confirmations", [])
          |> Map.put("witness", Witness.summary(witness, report["at"], report["by"]))
        else
          Map.put(public, "confirmations", project_confirmations(db, id, step))
        end
      end)
    end)
  end

  defp project_confirmations(db, id, step) do
    Enum.flat_map(step["confirmations"], fn ref ->
      case resolve(db, id, ref) do
        nil ->
          []

        source ->
          if source_actor(source) in step["claimActors"] or
               source["confirmedAt"] < step["claimSince"],
             do: [],
             else: [Map.merge(ref, source)]
      end
    end)
  end

  defp resolve(db, id, %{"sourceType" => "attest", "sourceId" => source_id}) do
    case query(
           db,
           """
           SELECT v.ts,v.bySession,v.byUser,NULL,v.verdictKind
           FROM attests v JOIN assignments a ON a.id=v.assignmentId
           WHERE v.id=?1 AND a.workItemId=?2 AND v.kind='verdict'
             AND (v.bySession IS NOT NULL OR v.byUser IS NOT NULL)
             AND v.verdictKind IN ('reviewed-clean','verified','merged','release-approved')
             AND NOT EXISTS (
               SELECT 1 FROM attests newer
               WHERE newer.assignmentId=v.assignmentId AND newer.kind='verdict'
                 AND (newer.ts>v.ts OR (newer.ts=v.ts AND newer.rowid>v.rowid))
                 AND ((v.verdictKind='reviewed-clean' AND newer.verdictKind IN ('reviewed-clean','changes-requested'))
                   OR (v.verdictKind='verified' AND newer.verdictKind IN ('verified','verification-failed'))
                   OR (v.verdictKind IN ('merged','release-approved')))
             )
             AND NOT EXISTS (
               SELECT 1 FROM assignments newer_assignment JOIN attests newer ON newer.assignmentId=newer_assignment.id
               WHERE v.verdictKind='reviewed-clean' AND a.reviewsAssignmentId IS NOT NULL
                 AND newer_assignment.reviewsAssignmentId=a.reviewsAssignmentId
                 AND newer.kind='verdict' AND newer.verdictKind IN ('reviewed-clean','changes-requested')
                 AND (newer.ts>v.ts OR (newer.ts=v.ts AND newer.rowid>v.rowid))
             )
           """,
           [source_id, id]
         ) do
      [[at, session, user, process, summary]] -> confirmation(at, session, user, process, summary)
      _ -> nil
    end
  end

  defp resolve(db, id, %{"sourceType" => "decisionRequest", "sourceId" => source_id}) do
    case query(
           db,
           """
           SELECT d.kind,d.status,d.decision,d.ruledAt,d.ruledBy,d.answer,d.answeredAt,d.answeredBy,d.ownerUserId,d.expecterUserId
           FROM decision_requests d
           LEFT JOIN assignments a ON a.id=d.assignmentId
           WHERE d.id=?1 AND (a.workItemId=?2 OR json_extract(d.context,'$.workItemId')=?2)
             AND (a.workItemId IS NULL OR a.workItemId=?2)
             AND (json_extract(d.context,'$.workItemId') IS NULL OR json_extract(d.context,'$.workItemId')=?2)
           """,
           [source_id, id]
         ) do
      [[kind, status, decision, at, "user:" <> user, _, _, _, owner, _]]
      when kind == "operator" and status in ["ruled", "consumed"] and user == owner ->
        if positive_human_value?(decision),
          do: confirmation(at, nil, user, nil, decision),
          else: nil

      [["statute", status, "allow", at, "user:" <> user, _, _, _, _, _]]
      when status in ["ruled", "consumed"] ->
        confirmation(at, nil, user, nil, "allow")

      [["agent", "answered", _, _, _, answer, at, "user:" <> user, _, user]] ->
        if positive_human_value?(answer), do: confirmation(at, nil, user, nil, answer), else: nil

      _ ->
        nil
    end
  end

  defp positive_human_value?(value) when is_binary(value),
    do: String.downcase(String.trim(value)) in ~w(approve allow yes accept confirmed)

  defp positive_human_value?(_value), do: false

  defp resolve(db, id, %{"sourceType" => "conditionFact", "sourceId" => source_id}) do
    case query(
           db,
           "SELECT f.ts,f.kind,f.scope,p.actorId,f.payload FROM condition_facts f JOIN condition_fact_provenance p ON p.factId=f.id WHERE f.id=?1 AND p.actorKind IN ('process','substrate')",
           [source_id]
         ) do
      [[at, kind, scope, process, encoded]] when is_binary(encoded) ->
        payload = JSON.decode!(encoded)
        positive = positive_fact?(kind, payload)

        related =
          scope == id or payload["workItemId"] == id or linked_assignment?(db, id, scope) or
            if(kind == "landing.observed-merge",
              do: linked_merge?(db, id, kind, payload),
              else: linked_observation?(db, id, scope, payload)
            )

        if positive and related, do: confirmation(at, nil, nil, process, kind), else: nil

      _ ->
        nil
    end
  end

  defp resolve(_, _, _), do: nil

  defp positive_fact?("landing.observed-merge", _), do: true

  defp positive_fact?(_kind, payload) do
    observation =
      case payload["observation"] do
        encoded when is_binary(encoded) ->
          case JSON.decode(encoded) do
            {:ok, value} when is_map(value) -> value
            _ -> %{}
          end

        _ ->
          payload
      end

    checks = observation["checks"] || observation["attempts"]
    requirements = observation["requirements"]

    negative =
      Enum.any?(~w(state conclusion result), fn field ->
        observation[field] in ~w(failed failure error cancelled canceled rejected denied closed-unmerged)
      end)

    positive =
      observation["state"] in ~w(merged published) or
        observation["conclusion"] in ~w(success passed) or
        observation["result"] in ~w(success passed) or
        (is_list(checks) and checks != [] and
           Enum.all?(checks, fn check ->
             is_map(check) and check["conclusion"] in ~w(success SUCCESS passed)
           end)) or
        (is_list(requirements) and requirements != [] and
           Enum.all?(requirements, fn
             [_context, _app, attempts] when is_list(attempts) and attempts != [] ->
               Enum.all?(attempts, fn
                 [_source, _id, _app, conclusion] -> conclusion in ~w(success SUCCESS passed)
                 _ -> false
               end)

             _ ->
               false
           end))

    not negative and positive
  end

  defp linked_observation?(db, id, scope, payload) do
    refs = Tightbeam.WorkItemSummary.fields(db, id).effective_commit_refs
    revision = payload["revision"]
    matches_revision = is_binary(revision) and Enum.any?(refs, &(&1["commit"] == revision))

    linked_scope =
      query(
        db,
        """
        SELECT 1 FROM memento_current m, json_each(m.valueJson) link
        WHERE link.type='text' AND link.value=?2
          AND ((m.recordKind='work_item' AND m.recordId=?1) OR
            (m.recordKind='assignment' AND EXISTS(SELECT 1 FROM assignments a WHERE a.id=m.recordId AND a.workItemId=?1)))
        """,
        [id, scope]
      ) != []

    matches_revision and linked_scope
  end

  defp linked_assignment?(db, id, scope),
    do: query(db, "SELECT 1 FROM assignments WHERE id=?1 AND workItemId=?2", [scope, id]) != []

  defp linked_merge?(db, id, "landing.observed-merge", payload) do
    fields = Tightbeam.WorkItemSummary.fields(db, id)

    Enum.any?(
      fields.landings,
      &(&1["commit"] == payload["commit"] and &1["headCommit"] == payload["headCommit"])
    )
  end

  defp linked_merge?(_, _, _, _), do: false

  defp confirmation(at, session, user, process, summary),
    do: %{
      "confirmedAt" => at,
      "confirmedBySession" => session,
      "confirmedByUser" => user,
      "confirmedByProcess" => process,
      "summary" => summary
    }

  defp source_actor(source) do
    cond do
      source["confirmedBySession"] -> "session:" <> source["confirmedBySession"]
      source["confirmedByUser"] -> "user:" <> source["confirmedByUser"]
      true -> "process:" <> source["confirmedByProcess"]
    end
  end

  defp attribution({kind, id}),
    do: %{
      "updatedAt" => System.system_time(:millisecond),
      "updatedBySession" => if(kind == :session, do: id),
      "updatedByUser" => if(kind == :user, do: id)
    }

  defp actor({kind, id}), do: "#{kind}:#{id}"

  defp load(txn, id) do
    case Txn.q(txn, "SELECT document FROM work_item_plans WHERE workItemId=?1", [id]) do
      [[doc]] -> normalize_active(JSON.decode!(doc))
      [] -> nil
    end
  end

  # Read legacy documents without rewriting them. The explicit list, including [],
  # wins over the singular spelling on writes and readback.
  defp active_ids(plan) do
    if Map.has_key?(plan, "currentStepIds"),
      do: plan["currentStepIds"],
      else: if(is_nil(plan["currentStepId"]), do: [], else: [plan["currentStepId"]])
  end

  defp normalize_active(nil), do: nil

  defp normalize_active(plan) do
    ids = active_ids(plan)
    Map.merge(plan, %{"currentStepIds" => ids, "currentStepId" => List.first(ids)})
  end

  defp valid_links?(input, field) do
    not Map.has_key?(input, field) or
      (is_list(input[field]) and Enum.all?(input[field], &text?/1))
  end

  defp keys(map, allowed),
    do:
      if(Enum.all?(Map.keys(map), &(&1 in allowed)),
        do: :ok,
        else: invalid("unknown plan fields")
      )

  defp text?(value), do: is_binary(value) and String.trim(value) != ""
  defp invalid(message), do: %{code: "invalid_plan", message: message}
  defp query(%Txn{} = txn, sql, params), do: Txn.q(txn, sql, params)

  defp query(db, sql, params) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end
end
