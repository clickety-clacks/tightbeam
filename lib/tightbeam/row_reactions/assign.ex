defmodule Tightbeam.RowReactions.Assign do
  @moduledoc """
  Carries an elected assignment action through the ordinary command after
  its source transaction commits. The RowReactions action remains the source
  of its plan, attempts, and accepted assignment ID; Recognition holds only a
  versioned work pointer.

  The registered `row-reaction-assign` kind has facts version 1:
  `actionId`, `org`, and `eventId`. The pointer is keyed by the existing
  reaction action ID. A reader without this registered kind retains an
  unknown version-2 pointer; the older version-1 closure reader flags an
  unsupported row. New pointers are written only when the assignment writer
  is enabled and an explicitly installed reaction elects an `assign` effect.

  Reader-first rollout requires a build that loads the assign rule, preserves
  its pending action during recovery, and registers this pointer handler. That
  build may run with the writer off and still finish earlier elected actions.
  Once assign definitions or actions exist, a pre-assign build is outside the
  supported rollback window.
  """

  @behaviour Tightbeam.Recognition.Kind

  alias Tightbeam.{
    DB,
    Dispatch,
    ErrorDiagnostic,
    Gateway,
    Idempotency,
    RailRemedy,
    Recognition,
    RowReactions
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.RowReactions.Store

  @impl true
  def kind, do: "row-reaction-assign"

  @impl true
  def version, do: 1

  @impl true
  def describe(%{"id" => id, "plan" => plan}, _transitions) do
    [org, _family, event_id, _slot] = plan["identity"]
    {:owe, id, %{"actionId" => id, "org" => org, "eventId" => event_id}}
  end

  @doc false
  def record_pointer_in_txn(
        txn,
        %{"status" => "pending", "plan" => %{"kind" => "assign"}} = action
      ) do
    Recognition.record(txn, __MODULE__, action, [], id: action["id"], next_at: now())
    :ok
  end

  def record_pointer_in_txn(_txn, _action), do: :ok

  @doc false
  def rearm_selected_in_txn(txn, eligible) do
    for %{"id" => id, "status" => "pending", "plan" => %{"kind" => "assign"}} = action <-
          eligible do
      [org, _family, event_id, _slot] = action["plan"]["identity"]
      owed = Map.merge(action, %{"org" => org, "event_id" => event_id})

      if rearmable_failure?(action["error"]) and
           RowReactions.claim_assignment_in_txn(txn, owed) == :ok,
         do: Recognition.rearm_flagged_in_txn(txn, id, kind())
    end

    :ok
  end

  @impl true
  def run(db, id, 1, %{"actionId" => id, "org" => org, "eventId" => event_id}) do
    case current_action(db, id, org, event_id) do
      nil ->
        :ok

      {:accepted, assignment_id} ->
        accept(db, id, assignment_id)

      action ->
        case assign_call(db, action, org) do
          {:ok, call} ->
            call =
              Map.put(call, :on_work_item_interlock, fn txn ->
                case RowReactions.claim_assignment_in_txn(txn, action) do
                  :ok ->
                    :ok

                  {:error, reason} ->
                    throw(
                      {:delivery_owner_error,
                       %{code: Atom.to_string(reason), message: inspect(reason)}}
                    )
                end
              end)

            outcome =
              try do
                Dispatch.dispatch(db, Gateway.handlers(%{db: db}), call)
              rescue
                error -> {:error, ErrorDiagnostic.safe_log_summary(error)}
              catch
                kind, reason -> {:error, ErrorDiagnostic.safe_log_summary({kind, reason})}
              end

            case outcome do
              {:ok, %{id: assignment_id}} when is_binary(assignment_id) ->
                accept(db, id, assignment_id)

              {:ok, %{assignment: %{id: assignment_id}}} when is_binary(assignment_id) ->
                accept(db, id, assignment_id)

              outcome ->
                fail(db, id, inspect(outcome))
            end

          {:error, reason} ->
            fail(db, id, inspect(reason))
        end
    end
  end

  defp current_action(db, id, org, event_id) do
    case DB.transaction(db, fn txn ->
           case Store.action(txn, id) do
             %{"org" => ^org, "event_id" => ^event_id} = action ->
               case accepted_assignment_in_txn(txn, org, id, action) do
                 nil ->
                   if action["status"] == "pending", do: action

                 assignment_id ->
                   {:accepted, assignment_id}
               end

             _ ->
               nil
           end
         end) do
      {:ok, action} -> action
      {:error, error} -> raise error
    end
  end

  defp accepted_assignment_in_txn(txn, org, id, action) do
    case Idempotency.get_in_txn(txn, "user:" <> org, "assign", id) do
      %{session_key: assignment_id} ->
        work_item_id = get_in(action, ["plan", "value", "work_item_id"])

        case Txn.q(txn, "SELECT id FROM assignments WHERE id=?1 AND workItemId=?2", [
               assignment_id,
               work_item_id
             ]) do
          [[^assignment_id]] -> assignment_id
          _ -> raise "accepted reaction assignment is missing from its work item"
        end

      nil ->
        nil
    end
  end

  @doc false
  def settle_accepted_in_txn(
        txn,
        %{"id" => id, "status" => status, "plan" => %{"kind" => "assign"}} = action
      )
      when status in ["pending", "canceled", "held"] do
    org = action["org"] || hd(action["plan"]["identity"])

    if assignment_id = accepted_assignment_in_txn(txn, org, id, action) do
      Store.record(
        txn,
        action,
        "accepted",
        %{"assignment_id" => assignment_id},
        now(),
        action["error"]
      )
    end

    :ok
  end

  def settle_accepted_in_txn(_txn, _action), do: :ok

  defp rearmable_failure?(error) when is_binary(error),
    do:
      String.contains?(error, "target_unavailable") or
        String.contains?(error, "reaction_action_stale")

  defp rearmable_failure?(_), do: false

  defp assign_call(db, %{"id" => id, "plan" => plan}, owner) do
    value = plan["value"]

    with %{
           "target_role" => role,
           "session_key" => session,
           "work_item_id" => work_item_id,
           "subject" => subject
         } <- value,
         true <- Enum.all?([role, session, work_item_id, subject], &is_binary/1),
         {:ok, call} <-
           RailRemedy.assign_action_call(
             db,
             plan["rule"],
             owner,
             role,
             %{subject: subject, work_item: work_item_id},
             id
           ),
         true <- call.session_key == session do
      {:ok, call}
    else
      _ -> {:error, :reaction_assignment_target_unavailable}
    end
  end

  defp accept(db, id, assignment_id) do
    settle(db, id, "accepted", %{"assignment_id" => assignment_id}, nil)
    :ok
  end

  defp fail(db, id, message) do
    settle(db, id, "pending", nil, message)
    raise "reaction assignment action failed: #{message}"
  end

  defp settle(db, id, status, result, error) do
    case DB.transaction(db, fn txn ->
           case Store.action(txn, id) do
             %{"status" => "pending"} = action ->
               retained_error = if status == "accepted", do: action["error"], else: error

               Store.record(
                 txn,
                 action,
                 status,
                 result || action["result"],
                 now(),
                 retained_error
               )

             %{"status" => state} = action when state in ["canceled", "held"] ->
               if result && Map.has_key?(result, "assignment_id"),
                 do: settle_accepted_in_txn(txn, action),
                 else: :ok

             _ ->
               :ok
           end
         end) do
      {:ok, _} -> :ok
      {:error, error} -> raise error
    end
  end

  defp now, do: System.system_time(:millisecond)
end
