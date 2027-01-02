defmodule Tightbeam.Firehose.Publisher do
  @moduledoc "Post-commit translation from accepted dispatch verbs to live notices."

  require Logger
  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Firehose.{Hub, Registry}
  alias Tightbeam.{StateResources, Wakes}

  # Each publishing verb's class and serializer, derived from the state
  # resource declaration (priv/state_resources.json).
  @state_verbs Map.new(Tightbeam.StateResourceContract.state_verbs(), fn {verb, {class, name}} ->
                 {verb, {class, Function.capture(StateResources, name, 1)}}
               end)

  @transactional_verbs MapSet.new(
                         ~w(ask answer return work-item-create work-item-handoff work-item-update work-item-icebox work-item-reopen work-item-close work-item-fail assign dispatch attest revoke-assignment reopen-assignment wake condition artifact-record read-marker-set read-marker-clear critical role-create role-bind role-rm spawn retire operator-ask operator-rule operator-withdraw rule withdraw approve-device deny-device revoke-device add-user promote-user config host-env-set host-env-unset register-host identity-edit identity-relearn learn unlearn kungfu-scaffold)
                       )

  @spec accepted(map(), term()) :: :ok
  def accepted(call, result), do: Hub.accepted(hub(call), call, result)

  @doc """
  Publish the notices for an accepted verb whose canonical row is read from
  `db`. The read runs here, in the caller, so the hub never waits on the
  database. If the read fails, for example because the database refuses an
  overloaded caller, the state notice is left out and logged; the hub still
  receives the verb's observation notice.
  """
  @spec accepted(GenServer.server(), map(), term()) :: :ok
  def accepted(db, call, result) do
    notices =
      try do
        accepted_notices(db, call, result)
      rescue
        error -> state_notice_unavailable(call, inspect(error.__struct__))
      catch
        :exit, reason -> state_notice_unavailable(call, "exit:" <> exit_cause(reason))
      end

    Hub.publish_all(hub(call), notices)
  end

  # The OTP cause of an exit, without the call it interrupted: a GenServer
  # call's exit wraps its cause with the call tuple, which carries arguments.
  defp exit_cause({reason, {module, function, args}})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: exit_cause(reason)

  defp exit_cause({:shutdown, _detail}), do: "shutdown"

  # A callback that raised exits with its exception and stacktrace.
  defp exit_cause({%{__exception__: true} = exception, stacktrace}) when is_list(stacktrace),
    do: exception_name(exception)

  defp exit_cause(%{__exception__: true} = exception), do: exception_name(exception)

  # Only the standard OTP causes are named; an application's own atom is not.
  defp exit_cause(reason)
       when reason in [:noproc, :timeout, :normal, :shutdown, :killed, :nodedown],
       do: Atom.to_string(reason)

  defp exit_cause(_reason), do: "other"

  # Named only when the struct is a loaded exception module; a map can claim
  # any __struct__.
  defp exception_name(%{__struct__: module}) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :exception, 1),
      do: inspect(module),
      else: "other"
  end

  defp exception_name(_term), do: "other"

  defp state_notice_unavailable(call, failure) do
    Logger.warning(
      "firehose state notice not built verb=#{inspect(call[:verb])} failure=#{failure}"
    )

    [observation_notice("verb.accepted", call)]
  end

  @spec transactional_verb?(String.t()) :: boolean()
  def transactional_verb?(verb), do: MapSet.member?(@transactional_verbs, verb)

  @spec accepted_after_handler(GenServer.server(), map(), term()) :: :ok
  def accepted_after_handler(db, call, result) do
    if transactional_verb?(call.verb),
      do: :ok,
      else: accepted(db, call, result)
  end

  @doc "Queue accepted notices on the transaction that committed their state."
  @spec accepted_in_txn(Txn.t(), map(), term()) :: :ok
  def accepted_in_txn(%Txn{} = txn, call, result) do
    signal_current_state_from_acceptance(txn, call, result)

    call =
      with_source_work_item_ref(txn, call, result)

    Txn.handoff(
      txn,
      Hub.destination(hub(call)),
      {:accepted, call, canonical_in_txn(txn, call, result)}
    )
  end

  defp with_source_work_item_ref(db, %{verb: "wake"} = call, result) do
    case source_work_item_ref(db, result) do
      %{"workItemId" => id} -> Map.put(call, :firehose_assignment_item, id)
      _ -> call
    end
  end

  defp with_source_work_item_ref(db, %{verb: verb} = call, result)
       when verb in ~w(operator-ask operator-rule operator-withdraw) and is_map(result) do
    case source_work_item_ref(db, result) do
      %{"workItemId" => id} ->
        Map.update(call, :params, %{work_item_id: id}, &Map.put(&1, :work_item_id, id))

      _ ->
        call
    end
  end

  defp with_source_work_item_ref(_db, call, _result), do: call

  defp source_work_item_ref(db, payload) when is_map(payload) do
    payload = payload["item"] || payload
    context = payload[:context] || payload["context"]
    context = if is_map(context), do: context, else: %{}
    item = payload[:work_item_id] || payload["workItemId"] || context["workItemId"]
    assignment = payload[:assignment_id] || payload["assignmentId"]

    item =
      if is_nil(item) and is_binary(assignment) and context["sourceUnavailable"] != true do
        sql = "SELECT workItemId FROM assignments WHERE id=?1"

        rows =
          case db do
            %Txn{} ->
              Txn.q(db, sql, [assignment])

            nil ->
              []

            _ ->
              {:ok, rows} = DB.query(db, sql, [assignment])
              rows
          end

        case rows do
          [[id]] -> id
          [] -> nil
        end
      else
        item
      end

    if is_binary(item), do: %{"workItemId" => item}, else: %{}
  end

  defp source_work_item_ref(_db, _payload), do: %{}

  defp canonical_in_txn(txn, %{verb: verb} = call, result)
       when verb in ~w(work-item-create work-item-handoff work-item-update work-item-icebox work-item-reopen work-item-close work-item-fail) do
    id = result[:id] || result["id"] || call.params[:work_item_id]
    StateResources.query_work_item(txn, id, call) || result
  end

  defp canonical_in_txn(txn, %{verb: verb} = call, result)
       when verb in ~w(assign dispatch revoke-assignment reopen-assignment) do
    id = result[:id] || result["id"] || result[:assignment_id] || call.params[:assignment_id]
    StateResources.query_assignment(txn, id, call) || result
  end

  defp canonical_in_txn(txn, %{verb: verb} = call, result)
       when verb in ~w(operator-ask operator-rule operator-withdraw) do
    id = result[:id] || result["id"] || call.params[:request] || call.params[:request_id]
    StateResources.query_decision_request_in_txn(txn, id) || result
  end

  defp canonical_in_txn(_txn, _call, result), do: result

  @spec maybe_accepted_in_txn(Txn.t(), map(), term()) :: :ok
  def maybe_accepted_in_txn(%Txn{} = txn, %{firehose_in_txn: true} = call, result),
    do: accepted_in_txn(txn, call, result)

  def maybe_accepted_in_txn(%Txn{} = txn, call, result),
    do: signal_current_state_from_acceptance(txn, call, result)

  defp signal_current_state_from_acceptance(txn, %{verb: verb, params: params}, result)
       when verb in ~w(work-item-create work-item-handoff work-item-update work-item-icebox work-item-reopen work-item-close work-item-fail) and
              is_map(result) do
    Wakes.rails_work_item_changed_in_txn(txn, result[:id] || params[:work_item_id])
  end

  defp signal_current_state_from_acceptance(txn, %{verb: verb, params: params}, result)
       when verb in ~w(assign dispatch attest revoke-assignment reopen-assignment) and
              is_map(result) do
    row = result[:assignment] || result

    Wakes.rails_assignment_changed_in_txn(
      txn,
      row[:id] || params[:assignment_id],
      row[:workItemId]
    )
  end

  defp signal_current_state_from_acceptance(_txn, _call, _result), do: :ok

  @spec observed_accepted_in_txn(Txn.t(), map()) :: :ok
  def observed_accepted_in_txn(%Txn{} = txn, call) do
    Txn.handoff(
      txn,
      Hub.destination(hub(call)),
      {:publish, observation_notice("verb.accepted", call)}
    )
  end

  @spec maybe_observed_accepted_in_txn(Txn.t(), map()) :: :ok
  def maybe_observed_accepted_in_txn(
        %Txn{} = txn,
        %{firehose_in_txn: true} = call
      ),
      do: observed_accepted_in_txn(txn, call)

  def maybe_observed_accepted_in_txn(%Txn{}, _call), do: :ok

  @doc "Capture state needed to authorize and serialize a delete after it commits."
  @spec capture_before(GenServer.server(), map()) :: map()
  def capture_before(db, %{verb: "role-rm"} = call) do
    case StateResources.query_role(db, call.params[:name]) do
      nil ->
        Map.put(call, :firehose_before, nil)

      role ->
        delete_version = max(System.system_time(:millisecond), role.updated_at + 1)
        Map.put(call, :firehose_before, Map.put(role, :row_version, delete_version))
    end
  end

  def capture_before(_db, call), do: call

  @spec denied(map(), map()) :: :ok
  def denied(call, error), do: Hub.denied(hub(call), call, error)

  @spec denied_in_txn(Txn.t(), map(), map()) :: :ok
  def denied_in_txn(%Txn{} = txn, call, error) do
    Txn.handoff(txn, Hub.destination(hub(call)), {:denied, call, error})
  end

  @spec observed_accepted(map()) :: :ok
  def observed_accepted(call),
    do: Hub.publish(hub(call), observation_notice("verb.accepted", call))

  @spec accepted_notices(GenServer.server() | nil, map(), term()) :: [map()]
  def accepted_notices(db, call, result) do
    [observation_notice("verb.accepted", call)] ++ state_notices(db, call, result)
  end

  defp state_notices(db, call, result) do
    primary = List.wrap(state_notice(db, call, result))

    case {call.verb, result} do
      {"attest", %{assignment: %{state: "closed", outcome: outcome} = assignment}}
      when outcome in ~w(completed surrendered revoked) ->
        primary ++ [build("assignment.closed", call, assignment, &StateResources.assignment/1)]

      _ ->
        primary
    end
  end

  @spec denied_notices(map(), map()) :: [map()]
  def denied_notices(call, error) do
    verb = observation_notice("verb.denied", call, error)

    if is_binary(error[:rule] || error["rule"]) do
      [verb, observation_notice("rail.denied", call, error)]
    else
      [verb]
    end
  end

  @spec committed(String.t(), map(), map()) :: :ok
  def committed(class, payload, refs \\ %{}), do: Hub.committed(class, payload, refs)

  def assignment_opened_in_txn(txn, assignment) do
    committed_in_txn(txn, "assignment.opened", StateResources.assignment(assignment), %{
      "workItemId" => assignment.workItemId
    })
  end

  @doc "Queue one committed state notice on the transaction that produced it."
  @spec committed_in_txn(Txn.t(), String.t(), map(), map()) :: :ok
  @spec committed_in_txn(Txn.t(), String.t(), map(), map(), term()) :: :ok
  def committed_in_txn(%Txn{} = txn, class, payload, refs \\ %{}),
    do: committed_in_txn(txn, class, payload, refs, Hub)

  @doc false
  def committed_in_txn(%Txn{} = txn, class, payload, refs, hub) do
    # The publication owner queues lineage before the session's notice. Writers
    # supply their canonical row; they do not depend on the fanout implementation.
    if class in ~w(session.spawned session.updated session.harness_changed session.retired) and
         Map.has_key?(payload, :current_parent) do
      Txn.handoff(txn, hub, {:session_parent, payload.session_key, payload.current_parent})
    end

    Tightbeam.Firehose.SessionIndex.capture_in_txn(txn, class, payload, refs, hub)

    case class do
      "work_item.updated" ->
        Wakes.rails_work_item_changed_in_txn(txn, refs["workItemId"])

      assignment_class when assignment_class in ["assignment.opened", "assignment.reopened"] ->
        Wakes.rails_assignment_changed_in_txn(
          txn,
          payload[:id] || payload["id"],
          refs["workItemId"] || payload[:workItemId] || payload["workItemId"]
        )

      _ ->
        :ok
    end

    refs =
      if String.starts_with?(class, ["wake.", "decision_request."]),
        do: Map.merge(refs, source_work_item_ref(txn, payload)),
        else: refs

    if class == "kungfu.updated" do
      Txn.handoff(txn, Hub.destination(hub), {:publish, committed_notice(class, payload, refs)})
    else
      Txn.handoff(txn, Hub.destination(hub), {:committed, class, payload, refs})
    end
  end

  @doc false
  def assignment_participants_in_txn(txn, id) do
    Tightbeam.Firehose.SessionIndex.capture_in_txn(txn, "assignment.opened", %{id: id}, %{}, Hub)
  end

  @doc false
  def decision_participants_in_txn(txn, request, hub \\ Hub) do
    Txn.handoff(
      txn,
      hub,
      {:decision_participants, request.id,
       Tightbeam.Firehose.SessionIndex.decision_participants(request)}
    )
  end

  @doc "Capture one artifact lifecycle snapshot independently of dispatch flags."
  def artifact_in_txn(%Txn{} = txn, class, snapshot, call \\ %{}) do
    refs = %{
      "artifactId" => snapshot.artifact_id,
      "sessionKey" => snapshot.created_by_session,
      "workItemId" => snapshot.work_item_id
    }

    Txn.handoff(txn, Hub.destination(hub(call)), {:committed, class, snapshot, refs})
  end

  @doc "Queue one exact source-invalidation notice on its committing transaction."
  @spec source_invalidation_in_txn(
          Txn.t(),
          GenServer.server(),
          String.t(),
          pos_integer(),
          integer(),
          map()
        ) :: :ok
  def source_invalidation_in_txn(
        %Txn{} = txn,
        hub,
        class,
        source_version,
        occurred_at,
        refs
      ) do
    Txn.handoff(
      txn,
      Hub.destination(hub),
      {:publish, source_invalidation_notice(class, source_version, occurred_at, refs)}
    )
  end

  @doc false
  def decision_lifecycle_in_txn(%Txn{} = txn, hub, version, at, refs, kind, status, audience)
      when is_integer(version) and version > 0 do
    notice = %{
      "class" => "decision_request.changed",
      "op" => "observe",
      "occurredAt" => at,
      "refs" => refs,
      "payload" => %{"kind" => kind, "status" => status, "sourceVersion" => version}
    }

    Txn.handoff(txn, Hub.destination(hub), {:publish_scoped, notice, audience})
  end

  @doc false
  @spec source_invalidation_notice(String.t(), pos_integer(), integer(), map()) :: map()
  def source_invalidation_notice(class, source_version, occurred_at, refs)
      when is_binary(class) and is_integer(source_version) and source_version > 0 and
             is_integer(occurred_at) and is_map(refs) do
    row =
      case Registry.fetch_invalidation(class) do
        {:ok, row} -> row
        :error -> raise ArgumentError, "unregistered firehose source invalidation: #{class}"
      end

    actual_ref_set = refs |> Map.keys() |> Enum.sort()

    unless actual_ref_set in row.ref_sets and
             Enum.all?(refs, fn {_key, value} -> is_binary(value) and value != "" end) do
      raise ArgumentError,
            "firehose #{class} invalidation refs do not match the registry: " <>
              "got=#{inspect(actual_ref_set)} allowed=#{inspect(row.ref_sets)}"
    end

    %{
      "class" => class,
      "op" => row.op,
      "occurredAt" => occurred_at,
      "refs" => refs,
      "payload" => %{"sourceVersion" => source_version}
    }
  end

  def source_invalidation_notice(class, source_version, occurred_at, refs) do
    raise ArgumentError,
          "invalid firehose source invalidation: class=#{inspect(class)} " <>
            "sourceVersion=#{inspect(source_version)} occurredAt=#{inspect(occurred_at)} " <>
            "refs=#{inspect(refs)}"
  end

  @doc "Queue the canonical transcript-message or transition notice on its append transaction."
  @spec message_in_txn(Txn.t(), String.t(), map(), String.t() | nil) :: :ok
  def message_in_txn(%Txn{} = txn, session_key, message, owner_user_id \\ nil) do
    owner_user_id =
      owner_user_id ||
        case Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey = ?1", [session_key]) do
          [[owner]] -> owner
          [] -> nil
        end

    if is_binary(owner_user_id) do
      message_id = message[:id] || message["id"]

      canonical =
        StateResources.query_message_for_notice(txn, message_id) ||
          raise ArgumentError, "committed transcript message is missing from its transaction"

      class =
        if canonical[:message_type] == "marker",
          do: "transition.recorded",
          else: "message.created"

      committed_in_txn(txn, class, canonical, %{
        "messageId" => message_id,
        "sessionKey" => session_key,
        "ownerUserId" => owner_user_id
      })
    else
      :ok
    end
  end

  @doc "Queue the existing turn notice on the transaction that changed its state."
  @spec turn_in_txn(Txn.t(), String.t(), integer()) :: :ok
  def turn_in_txn(%Txn{} = txn, "turn.ended", seq), do: turns_ended_in_txn(txn, [seq])

  def turn_in_txn(%Txn{} = txn, "turn.started", seq) do
    if turn = queue_turn_in_txn(txn, "turn.started", seq) do
      Tightbeam.WaitLinks.publish_source_change_in_txn(txn, turn.job_ref, turn.assignment_id)
    end

    :ok
  end

  @doc false
  def turns_ended_in_txn(%Txn{} = txn, seqs) do
    turns = for seq <- seqs, turn = queue_turn_in_txn(txn, "turn.ended", seq), do: turn
    Tightbeam.WaitLinks.publish_turns_ended_in_txn(txn, turns)
  end

  defp queue_turn_in_txn(txn, class, seq) do
    case StateResources.query_firehose_turn_in_txn(txn, seq) do
      {turn, assignment_item} ->
        committed_in_txn(txn, class, turn, turn_refs(turn, assignment_item))
        breathing_changed_in_txn(txn, turn.assignment_id, assignment_item, turn.session_key)
        turn

      nil ->
        nil
    end
  end

  @doc false
  def turn_refs(turn, assignment_item) do
    %{
      "sessionKey" => turn.session_key,
      "assignmentId" => turn.assignment_id,
      "workItemId" => turn.job_ref || assignment_item
    }
  end

  @doc "Invalidate card membership after the retirement closure commits."
  def canonical_reopen(txn, assignment_id) do
    case StateResources.query_assignment(txn, assignment_id, %{principal: {:process, "tightbeam"}}) do
      nil -> nil
      assignment -> {assignment, StateResources.assignment(assignment)}
    end
  end

  def assignment_reopened_in_txn(txn, {canonical, _snapshot}, holder_key, call) do
    committed_in_txn(
      txn,
      "assignment.reopened",
      canonical,
      %{"sessionKey" => holder_key},
      Map.get(call, :firehose_hub, Hub)
    )
  end

  def assignment_changed_in_txn(txn, assignment_id, work_item_id, session_key) do
    Wakes.rails_assignment_changed_in_txn(txn, assignment_id, work_item_id)

    assignment_observation_in_txn(
      txn,
      "assignment.changed",
      assignment_id,
      work_item_id,
      session_key
    )
  end

  @doc "Invalidate an assignment's derived breathing state after the source transaction commits."
  def breathing_changed_in_txn(txn, assignment_id, work_item_id, session_key),
    do:
      assignment_observation_in_txn(
        txn,
        "breathing.changed",
        assignment_id,
        work_item_id,
        session_key
      )

  defp assignment_observation_in_txn(txn, class, assignment_id, work_item_id, session_key)
       when is_binary(assignment_id) and is_binary(work_item_id) and is_binary(session_key) do
    lifecycle_in_txn(txn, class, %{}, %{
      "assignmentId" => assignment_id,
      "workItemId" => work_item_id,
      "sessionKey" => session_key
    })
  end

  defp assignment_observation_in_txn(_txn, _class, _assignment_id, _work_item_id, _session_key),
    do: :ok

  @spec lifecycle(String.t(), map(), map()) :: :ok
  def lifecycle(class, payload, refs \\ %{}) do
    Hub.publish(%{
      "class" => class,
      "op" => "observe",
      "occurredAt" => System.system_time(:millisecond),
      "refs" => refs,
      "payload" => StateResources.observation(payload)
    })
  end

  @doc "Queue one lifecycle observation on the transaction that recorded it."
  @spec lifecycle_in_txn(Txn.t(), String.t(), map(), map()) :: :ok
  def lifecycle_in_txn(%Txn{} = txn, class, payload, refs \\ %{}) do
    notice = %{
      "class" => class,
      "op" => "observe",
      "occurredAt" => System.system_time(:millisecond),
      "refs" => refs,
      "payload" => StateResources.observation(payload)
    }

    Txn.handoff(txn, Hub.destination(Hub), {:publish, notice})
  end

  @doc "Queue one observational notice with the mutation's durable occurrence time."
  @spec observation_in_txn(Txn.t(), String.t(), map(), map(), integer()) :: :ok
  def observation_in_txn(%Txn{} = txn, class, payload, refs, occurred_at)
      when is_integer(occurred_at) do
    notice = %{
      "class" => class,
      "op" => "observe",
      "occurredAt" => occurred_at,
      "refs" => refs,
      "payload" => StateResources.observation(payload)
    }

    Txn.handoff(txn, Hub.destination(Hub), {:publish, notice})
  end

  @doc false
  def wire_notice(%{"class" => "kungfu.updated", "payload" => payload} = notice) do
    allowed = ~w(class resource op refs payload type schemaVersion subscriptionId seq)

    unless Enum.all?(Map.keys(notice), &(&1 in allowed)),
      do: raise(ArgumentError, "invalid kungfu wire notice")

    canonical = committed_notice("kungfu.updated", payload, notice["refs"] || %{})

    for field <- ~w(resource op), Map.has_key?(notice, field) do
      unless notice[field] == canonical[field],
        do: raise(ArgumentError, "invalid kungfu wire notice")
    end

    Map.merge(canonical, Map.take(notice, ~w(type schemaVersion subscriptionId seq)))
  end

  def wire_notice(%{"class" => class} = notice) do
    if class in Registry.classes(),
      do: notice,
      else: raise(ArgumentError, "unsupported state notice")
  end

  def wire_notice(_), do: raise(ArgumentError, "unsupported state notice")

  def encode_wire_notice(%{"class" => "kungfu.updated"} = notice),
    do: notice |> wire_notice() |> encode_wire_notice(%{})

  def encode_wire_notice(notice), do: encode_wire_notice(notice, Tightbeam.ModelCatalog.get())

  @doc false
  def encode_wire_notice(%{"class" => class, "payload" => payload} = notice, catalog) do
    case Registry.fetch(class) do
      {:ok, %{resource: resource}} when is_map(payload) ->
        cond do
          StateResources.admin_resource?(resource) ->
            bytes = StateResources.encode_admin_item(resource, payload)
            JSON.encode!(Map.put(notice, "payload", %StateResources.RawJSON{bytes: bytes}))

          StateResources.item_shape_complete?(resource, payload) ->
            bytes = StateResources.encode_item(resource, payload, catalog)
            JSON.encode!(Map.put(notice, "payload", %StateResources.RawJSON{bytes: bytes}))

          class == "message.created" ->
            raise ArgumentError,
                  "#{resource} Publisher payload has no permitted legacy partial shape"

          true ->
            JSON.encode!(notice)
        end

      _ ->
        JSON.encode!(notice)
    end
  end

  @spec committed_notice(String.t(), map(), map()) :: map()
  def committed_notice(
        "session_record_event.created" = class,
        %{"eventId" => event_id, "at" => at} = item,
        %{"sessionKey" => session_key}
      )
      when is_binary(event_id) and is_integer(at) and is_binary(session_key) do
    %{
      "class" => class,
      "resource" => "record events",
      "op" => "append",
      "occurredAt" => at,
      "refs" => %{"sessionKey" => session_key},
      "payload" => item
    }
  end

  def committed_notice("kungfu.updated" = class, payload, refs)
      when is_map(payload) and is_map(refs) do
    name = payload["name"] || payload[:name]

    if not is_binary(name) or name == "" or
         (Map.has_key?(refs, "name") and refs["name"] != name) or
         Enum.any?(Map.keys(refs), &(&1 != "name")) do
      raise ArgumentError, "invalid kungfu notice references"
    end

    {:ok, row} = Registry.fetch(class)
    item = StateResources.kungfu(payload)

    %{
      "class" => class,
      "resource" => row.resource,
      "op" => row.op,
      "refs" => %{"name" => name},
      "payload" => item
    }
  end

  def committed_notice(class, payload, refs) do
    {:ok, row} = Registry.fetch(class)

    projection =
      if row.serializer == :decision_request do
        revision = payload[:row_schema_revision] || payload["rowSchemaRevision"]
        StateResources.decision_request(%{"rowSchemaRevision" => revision, "item" => payload})
      else
        apply(StateResources, row.serializer, [payload])
      end

    resolved_refs =
      Enum.reduce(
        row.primary_refs,
        canonical_dialog_refs(class, projection, refs),
        fn primary_ref, resolved ->
          Map.put_new(
            resolved,
            primary_ref,
            projection_primary_ref(projection, primary_ref)
          )
        end
      )
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    require_primary_refs!(class, row.primary_refs, resolved_refs)

    notice = %{
      "class" => class,
      "resource" => row.resource,
      "op" => row.op,
      "occurredAt" => occurred_at(projection),
      "refs" => resolved_refs,
      "payload" => projection
    }

    if row.serializer == :decision_request, do: Map.put(notice, "schemaVersion", 2), else: notice
  end

  defp projection_primary_ref(projection, "turnSeq"),
    do: projection["turnSeq"] || projection["seq"]

  defp projection_primary_ref(projection, "role"), do: projection["name"]

  defp projection_primary_ref(projection, primary_ref),
    do: projection[primary_ref] || projection["id"]

  @spec state_notice(map(), term()) :: map() | nil
  def state_notice(call, result), do: state_notice(nil, call, result)

  def state_notice(db, %{verb: "wake", params: %{cancel_wake_id: wake_id}} = call, _result)
      when is_binary(wake_id) do
    build(
      "wake.canceled",
      call,
      (db && Tightbeam.Wakes.get(db, wake_id)) || %{wake_id: wake_id},
      &StateResources.wake/1
    )
  end

  def state_notice(_db, _call, %{changed: false}), do: nil
  def state_notice(_db, %{firehose_changed: false}, _result), do: nil

  def state_notice(db, %{verb: verb} = call, result) do
    case @state_verbs[verb] do
      {class, serializer} ->
        result = canonical_result(db, call, result)

        build(
          class,
          with_source_work_item_ref(db, call, result),
          result,
          serializer
        )

      nil ->
        nil
    end
  end

  defp canonical_result(nil, _call, result), do: result

  defp canonical_result(db, %{verb: verb} = call, result)
       when verb in ~w(work-item-create work-item-update work-item-icebox work-item-reopen work-item-close work-item-fail) do
    id = result[:id] || result["id"] || call.params[:work_item_id]
    StateResources.query_work_item(db, id, call) || result
  end

  defp canonical_result(db, %{verb: verb} = call, result)
       when verb in ~w(assign dispatch revoke-assignment reopen-assignment) do
    id = result[:id] || result["id"] || result[:assignment_id] || call.params[:assignment_id]
    StateResources.query_assignment(db, id, call) || result
  end

  defp canonical_result(db, %{verb: verb} = call, result)
       when verb in ~w(operator-ask operator-rule operator-withdraw) do
    id = result[:id] || result["id"] || call.params[:request] || call.params[:request_id]
    StateResources.query_decision_request(db, id) || result
  end

  defp canonical_result(db, %{verb: "wake"} = call, result) do
    id = result[:wake_id] || result["wakeId"] || call.params[:wake_id]
    StateResources.query_wake(db, id) || result
  end

  defp canonical_result(db, %{verb: "artifact-record"}, result) do
    id = result[:artifact_id] || result["artifactId"] || result[:id]
    StateResources.query_artifact(db, id) || result
  end

  defp canonical_result(db, %{verb: verb} = call, result)
       when verb in ~w(role-create role-bind) do
    StateResources.query_role(db, call.params[:name]) || result
  end

  defp canonical_result(_db, %{verb: "role-rm"} = call, result) do
    Map.get(call, :firehose_before) || result
  end

  defp canonical_result(db, %{verb: "spawn"}, result) do
    id = result[:session_key] || result["sessionKey"] || result[:key]
    StateResources.query_session(db, id) || result
  end

  defp canonical_result(db, %{verb: "retire"} = call, result) do
    StateResources.query_session(db, call.session_key) || result
  end

  defp canonical_result(db, %{verb: verb} = call, result)
       when verb in ~w(approve-device deny-device revoke-device) do
    StateResources.query_device(db, call.params[:device_id]) || result
  end

  defp canonical_result(db, %{verb: "add-user"} = call, result) do
    StateResources.query_user(db, call.params[:user_id]) || result
  end

  defp canonical_result(db, %{verb: verb} = call, result)
       when verb in ~w(read-marker-set read-marker-clear) do
    user_id = result[:user_id] || result["userId"]
    StateResources.query_read_marker(db, user_id, call.params[:scope_key]) || result
  end

  defp canonical_result(db, %{verb: "critical"} = call, result) do
    StateResources.query_critical_state(db, call.session_key) || result
  end

  defp canonical_result(_db, _call, result), do: result

  defp build(class, call, result, serializer) do
    {:ok, row} = Registry.fetch(class)
    payload = result |> unwrap(row.resource) |> serializer.()

    refs =
      call
      |> refs(payload, row.primary_refs)
      |> dialog_base_refs(class, call)
      |> then(&canonical_dialog_refs(class, payload, &1))

    require_primary_refs!(class, row.primary_refs, refs)

    %{
      "class" => class,
      "resource" => row.resource,
      "op" => row.op,
      "occurredAt" => occurred_at(payload),
      "refs" => refs,
      "payload" => payload
    }
  end

  @spec observation_notice(String.t(), map()) :: map()
  def observation_notice(class, call), do: observation_notice(class, call, %{})

  @spec observation_notice(String.t(), map(), map()) :: map()
  def observation_notice(class, call, details) do
    details = Map.merge(settlement_observation_details(call, class), details)

    %{
      "class" => class,
      "op" => "observe",
      "occurredAt" => System.system_time(:millisecond),
      "refs" => base_refs(call),
      "payload" =>
        details
        |> StateResources.observation()
        |> Map.put("verb", call.verb)
    }
  end

  defp settlement_observation_details(%{verb: "settle-turn"} = call, class) do
    params = Map.get(call, :params, %{})

    %{
      "sessionKey" => params[:session_key],
      "turnSeq" => params[:turn_seq],
      "outcome" => params[:outcome],
      "principal" => Map.get(call, :origin),
      "idempotencyKeyDigest" => digest(params[:idempotency_key]),
      "reasonDigest" => digest(params[:reason]),
      "code" => if(class == "verb.accepted", do: "settled", else: nil)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp settlement_observation_details(_call, _class), do: %{}

  defp digest(value) when is_binary(value),
    do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp digest(_value), do: nil

  defp unwrap(result, "work-items"), do: wrapped(result, [:work_item, "workItem"])
  defp unwrap(result, "assignments"), do: wrapped(result, [:assignment, "assignment"])
  defp unwrap(result, "attests"), do: wrapped(result, [:attest, "attest"])
  defp unwrap(result, "wakes"), do: wrapped(result, [:wake, "wake"])

  defp unwrap(result, resource) when resource in ["decision-requests", "decision requests"],
    do: wrapped(result, [:decision_request, "decisionRequest"])

  defp unwrap(result, "sessions"), do: wrapped(result, [:session, "session"])
  defp unwrap(result, "roles"), do: wrapped(result, [:role, "role"])
  defp unwrap(result, "users"), do: wrapped(result, [:user, "user"])
  defp unwrap(result, "artifacts"), do: wrapped(result, [:artifact, "artifact"])
  defp unwrap(result, "read-markers"), do: wrapped(result, [:read_marker, "readMarker"])
  defp unwrap(result, "messages"), do: wrapped(result, [:message, "message"])
  defp unwrap(result, "condition-facts"), do: wrapped(result, [:fact, "fact"])
  defp unwrap(result, "critical-state"), do: wrapped(result, [:critical_state, "criticalState"])

  defp unwrap(result, "devices"),
    do: wrapped(result, [:device, :approved, "device", "approved"])

  defp unwrap(result, _resource) when is_map(result), do: result

  defp unwrap(result, _resource), do: %{"value" => result}

  defp wrapped(result, keys) when is_map(result),
    do: Enum.find_value(keys, result, &Map.get(result, &1))

  defp wrapped(result, _keys), do: %{"value" => result}

  defp dialog_base_refs(refs, class, _call)
       when class in ~w(assignment.opened assignment.closed assignment.reopened),
       do: Map.delete(refs, "workItemId")

  defp dialog_base_refs(refs, class, call) when class in ~w(wake.scheduled wake.canceled) do
    refs = Map.drop(refs, ~w(assignmentId workItemId))

    case Map.get(call, :firehose_assignment_item) do
      id when class == "wake.scheduled" and is_binary(id) -> Map.put(refs, "workItemId", id)
      _ -> refs
    end
  end

  defp dialog_base_refs(refs, _class, _call), do: refs

  defp canonical_dialog_refs(class, payload, refs)
       when class in ~w(assignment.opened assignment.closed assignment.reopened) do
    case payload["workItemId"] do
      id when is_binary(id) and id != "" -> Map.put(refs, "workItemId", id)
      _ -> refs
    end
  end

  defp canonical_dialog_refs(class, payload, refs)
       when class in ~w(wake.scheduled wake.canceled wake.fired) do
    Enum.reduce(~w(assignmentId workItemId), refs, fn key, acc ->
      case payload[key] do
        id when is_binary(id) and id != "" -> Map.put(acc, key, id)
        _ -> acc
      end
    end)
  end

  defp canonical_dialog_refs(_class, _payload, refs), do: refs

  defp refs(call, payload, primary_refs) do
    Enum.reduce(primary_refs, base_refs(call), fn primary_ref, refs ->
      Map.put(refs, primary_ref, primary_value(payload, primary_ref, call))
    end)
    |> Map.reject(fn {_key, value} -> is_nil(value) or value == "" end)
  end

  defp base_refs(call) do
    params = Map.get(call, :params, %{})

    %{
      "sessionKey" => Map.get(call, :session_key) || params[:session_key],
      "workItemId" => params[:work_item_id],
      "assignmentId" => params[:assignment_id],
      "origin" => Map.get(call, :origin),
      "principal" => principal(Map.get(call, :principal))
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp primary_value(payload, key, call) do
    params = Map.get(call, :params, %{})
    atom_key = primary_param(key)

    if key == "role" do
      Map.get(payload, "name") || Map.get(payload, :name) || params[atom_key]
    else
      payload[key] || payload["id"] || params[atom_key] ||
        if(key == "sessionKey", do: Map.get(call, :session_key), else: nil)
    end
  end

  defp primary_param("workItemId"), do: :work_item_id
  defp primary_param("assignmentId"), do: :assignment_id
  defp primary_param("attestId"), do: :attest_id
  defp primary_param("wakeId"), do: :wake_id
  defp primary_param("decisionRequestId"), do: :request_id
  defp primary_param("sessionKey"), do: :session_key
  defp primary_param("artifactId"), do: :artifact_id
  defp primary_param("deviceId"), do: :device_id
  defp primary_param("role"), do: :name
  defp primary_param("key"), do: :key
  defp primary_param("host"), do: :host
  defp primary_param("harness"), do: :harness
  defp primary_param("name"), do: :name
  defp primary_param("userId"), do: :user_id
  defp primary_param(_key), do: :id

  defp occurred_at(payload) do
    payload["updatedAt"] || payload["createdAt"] || payload["openedAt"] || payload["endedAt"] ||
      payload["startedAt"] || payload["ts"] || System.system_time(:millisecond)
  end

  defp principal(nil), do: nil
  defp principal({kind, value}) when is_binary(value), do: "#{kind}:#{value}"
  defp principal(value) when is_binary(value), do: value
  defp principal(_value), do: nil

  defp hub(call), do: Map.get(call, :firehose_hub, Hub)

  defp require_primary_refs!(class, primary_refs, refs) do
    missing = Enum.reject(primary_refs, &(is_binary(refs[&1]) or is_integer(refs[&1])))

    if missing != [] do
      raise ArgumentError,
            "firehose #{class} projection is missing primary refs: #{Enum.join(missing, ", ")}"
    end

    :ok
  end
end
