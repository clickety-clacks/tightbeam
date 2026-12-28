defmodule Tightbeam.WorkItemPlans do
  @moduledoc "Optional, ordered work plans and independently resolved confirmation sources."
  alias Tightbeam.{DB, WorkItems}
  alias Tightbeam.DB.Txn

  @ddl """
  CREATE TABLE work_item_plans (
    workItemId TEXT PRIMARY KEY REFERENCES work_items(id),
    document TEXT NOT NULL CHECK(json_valid(document))
  )
  """

  def ensure_schema(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(
                  txn,
                  "SELECT sql FROM sqlite_master WHERE type='table' AND name='work_item_plans'"
                ) do
             [] ->
               Txn.q(txn, @ddl)

             [[sql]] ->
               if normalize(sql) != normalize(@ddl),
                 do:
                   raise(Tightbeam.Schema.ShapeError,
                     message: "incompatible work_item_plans schema"
                   )
           end

           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp normalize(sql), do: sql |> String.replace(~r/\s+/, " ") |> String.trim()

  def editing?(params), do: Map.has_key?(params, :plan) or Map.has_key?(params, :plan_patch)

  def update_in_txn(txn, item, params) do
    with :ok <- isolated_edit(params),
         {:ok, document} <- edit(txn, item.id, load(txn, item.id), params) do
      previous = load(txn, item.id)

      if document == previous do
        {:updated, item, false}
      else
        Txn.q(
          txn,
          "INSERT INTO work_item_plans(workItemId,document) VALUES (?1,?2) ON CONFLICT(workItemId) DO UPDATE SET document=excluded.document",
          [item.id, JSON.encode!(document)]
        )

        WorkItems.touch_version_in_txn(txn, item.id)
        {:plan_updated, true}
      end
    end
  end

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
    with :ok <- keys(patch, ~w(currentStepId stepId title status failureReason confirmations)),
         true <- Map.has_key?(patch, "currentStepId") or Map.has_key?(patch, "stepId"),
         true <- Map.has_key?(patch, "stepId") or Map.keys(patch) == ["currentStepId"],
         true <-
           not Map.has_key?(patch, "stepId") or
             Enum.any?(old["steps"], &(&1["id"] == patch["stepId"])) do
      steps =
        Enum.map(old["steps"], fn step ->
          input = Map.take(step, ~w(id title status failureReason))

          if step["id"] == patch["stepId"] do
            input = Map.merge(input, Map.drop(patch, ~w(currentStepId stepId)))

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
          "currentStepId" => Map.get(patch, "currentStepId", old["currentStepId"])
        },
        principal
      )
    else
      _ -> invalid("planPatch requires an existing plan and stepId, or currentStepId")
    end
  end

  defp edit(_, _, _, _), do: invalid("invalid plan or planPatch")

  defp replace(_txn, _id, _old, nil, _principal), do: {:ok, nil}

  defp replace(txn, id, old, plan, principal) when is_map(plan) do
    with :ok <- keys(plan, ~w(steps currentStepId)),
         steps when is_list(steps) <- plan["steps"],
         true <- Enum.all?(steps, &is_map/1),
         ids = Enum.map(steps, & &1["id"]),
         true <- Enum.all?(ids, &text?/1) and length(Enum.uniq(ids)) == length(ids),
         current = plan["currentStepId"],
         true <- is_nil(current) or current in ids do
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
          candidate = %{"steps" => steps, "currentStepId" => current}

          if old && Map.take(old, ~w(steps currentStepId)) == candidate,
            do: {:ok, old},
            else: {:ok, Map.merge(candidate, attribution(principal))}

        error ->
          error
      end
    else
      _ ->
        invalid(
          "plan requires steps with unique nonblank ids and a currentStepId belonging to the plan (or null)"
        )
    end
  end

  defp replace(_, _, _, _, _), do: invalid("plan must be an object or null")

  defp step(txn, item_id, old, input, principal) do
    status = Map.get(input, "status", "pending")
    reason = input["failureReason"]

    with :ok <- keys(input, ~w(id title status failureReason confirmations)),
         true <- text?(input["title"]) and status in ~w(pending done failed),
         true <- is_nil(reason) or (status == "failed" and is_binary(reason)) do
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

      inherited = (retained && retained["confirmations"]) || []

      inherited =
        Enum.filter(inherited, fn ref ->
          source = resolve(txn, item_id, ref)
          source && source_actor(source) not in actors && source["confirmedAt"] >= since
        end)

      refs = Map.get(input, "confirmations", inherited)

      with true <- is_list(refs),
           {:ok, refs} <- references(txn, item_id, refs, actors, since) do
        candidate =
          Map.merge(Map.take(input, ~w(id title)), %{
            "status" => status,
            "failureReason" => reason,
            "confirmations" => refs,
            "claimActors" => actors,
            "claimSince" => since
          })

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
          "step requires id, title, pending/done/failed status and an optional failureReason on failed steps"
        )
    end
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
  def scope_notice(db, %{"resource" => "work items", "payload" => payload} = notice, principal) do
    if Map.has_key?(payload, "plan") do
      readable =
        principal.is_admin or principal.kind == "session" or
          (principal.kind == "user" and is_binary(principal.id) and
             payload["ownerUserId"] == principal.id)

      payload =
        if readable,
          do: Map.update!(payload, "plan", &scope_plan(db, &1, principal)),
          else: Map.delete(payload, "plan")

      Map.put(notice, "payload", payload)
    else
      notice
    end
  end

  def scope_notice(_db, notice, _principal), do: notice

  def scope_rows(db, rows, principal), do: Enum.map(rows, &scope_item(db, &1, principal))
  def scope_item(_db, item, nil), do: item

  def scope_item(db, item, principal) do
    key = if Map.has_key?(item, :plan), do: :plan, else: "plan"
    owner = item[:ownerUserId] || item[:owner_user_id] || item["ownerUserId"]

    cond do
      not Map.has_key?(item, key) ->
        item

      principal.is_admin or principal.kind == "session" or
          (principal.kind == "user" and is_binary(principal.id) and owner == principal.id) ->
        Map.update!(item, key, &scope_plan(db, &1, principal))

      true ->
        Map.delete(item, key)
    end
  end

  def reader(db, {:user, id}) do
    user = Tightbeam.Devices.user(db, id)
    %{kind: "user", id: id, is_admin: not is_nil(user) and user.is_admin}
  end

  def reader(_db, {kind, id}),
    do: %{kind: Atom.to_string(kind), id: id, is_admin: kind == :process}

  defp scope_plan(_db, nil, _principal), do: nil

  defp scope_plan(db, plan, principal) do
    Map.update!(plan, "steps", fn steps ->
      Enum.map(steps, fn step ->
        Map.update!(step, "confirmations", fn confirmations ->
          Enum.map(confirmations, fn confirmation ->
            if source_visible?(db, confirmation, principal) do
              confirmation
            else
              Map.merge(confirmation, %{
                "confirmedBySession" => nil,
                "confirmedByUser" => nil,
                "confirmedByProcess" => nil,
                "summary" => nil
              })
            end
          end)
        end)
      end)
    end)
  end

  defp source_visible?(nil, _ref, _principal), do: false

  defp source_visible?(db, ref, principal) do
    {resource, row} =
      case ref["sourceType"] do
        "attest" ->
          {"attests", Tightbeam.StateResources.query_attest(db, ref["sourceId"])}

        "conditionFact" ->
          {"condition facts", Tightbeam.StateResources.query_condition_fact(db, ref["sourceId"])}

        "decisionRequest" ->
          {"decision requests", Tightbeam.Escalation.raw_by_id(db, ref["sourceId"])}
      end

    Tightbeam.StateVisibility.core_detail_visible?(db, resource, row, principal)
  end

  defp project(_, _, nil), do: nil

  defp project(db, id, plan) do
    Map.update!(plan, "steps", fn steps ->
      Enum.map(steps, fn step ->
        confirmations =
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

        step |> Map.drop(~w(claimActors claimSince)) |> Map.put("confirmations", confirmations)
      end)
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
               SELECT 1 FROM attests newer JOIN assignments newer_assignment ON newer_assignment.id=newer.assignmentId
               WHERE newer.kind='verdict' AND
                 (newer.assignmentId=v.assignmentId OR
                  (v.verdictKind='reviewed-clean' AND a.reviewsAssignmentId IS NOT NULL
                   AND newer_assignment.reviewsAssignmentId=a.reviewsAssignmentId))
                 AND (newer.ts>v.ts OR (newer.ts=v.ts AND newer.rowid>v.rowid))
                 AND ((v.verdictKind='reviewed-clean' AND newer.verdictKind IN ('reviewed-clean','changes-requested'))
                   OR (v.verdictKind='verified' AND newer.verdictKind IN ('verified','verification-failed'))
                   OR (v.verdictKind IN ('merged','release-approved')))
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
      [[doc]] -> JSON.decode!(doc)
      [] -> nil
    end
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
