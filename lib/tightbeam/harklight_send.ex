defmodule Tightbeam.HarklightSend do
  @moduledoc false

  alias Tightbeam.{
    DB,
    HarklightAccounts,
    HarklightAgent,
    HarklightFailures,
    HarklightItemIds,
    HarklightLifecycle,
    HarklightMessageView,
    HarklightReceipts,
    HarklightUserAccounts,
    HarklightWakes,
    Id,
    Org,
    Placement
  }

  @granted_senders "Granted sender IDs for this connection: "
  @uuid4 ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
  @decision_request_id ~r/\Adr_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

  def send_request(db, call, opts \\ []) do
    account = send_account(db, call.params)

    result =
      with {:ok, origin} <- origin_session(db, call),
           {:ok, input} <- inputs(call.params),
           {:ok, account} <- account,
           :ok <- HarklightUserAccounts.authorize(db, call, account),
           :ok <- HarklightWakes.first_open_pending(db, input.session),
           {:ok, input, unresolved} <- split_unresolved(db, Map.put(input, :account, account)),
           {:ok, runner} <- runner(HarklightAccounts.put(opts, account)) do
        input =
          Map.merge(input, %{
            display_name: input.display_name || session_display_name(origin),
            unresolved: unresolved,
            account: account
          })

        send_with_association(db, call, input, runner, opts)
        |> put_message_type(input.message_type)
      else
        {:unresolved, id} ->
          unresolved_result("send", id)

        {:error, code, reason}
        when code in ["harklight_first_open_pending", "harklight_pending_open_stopped"] ->
          failure("send", code, reason, "refused")

        {:error, code, reason} ->
          failure("send", code, reason, "failed")

        {:error, {:refused, code}} ->
          failure("send", code, early_reason(code), "refused")

        {:error, reason} ->
          failure("send", reason, early_reason(reason), "failed")
      end

    result =
      if is_binary(call.params[:sender_id]),
        do: Map.put_new(result, :sender_id, call.params.sender_id),
        else: result

    result
    |> explain_forbidden_sender(db, account)
    |> unchanged_targets(call.params[:supersedes])
  end

  defp send_account(db, %{harklight_session: handle} = params)
       when is_binary(handle) and handle != "new" do
    requested = params[:account]

    with {:ok, saved} <- HarklightAccounts.for_handle(db, handle, requested) do
      if is_nil(requested) or requested == saved,
        do: {:ok, saved},
        else: {:error, {:refused, "harklight_route_mismatch"}}
    end
  end

  defp send_account(_db, params), do: {:ok, HarklightAccounts.selected(params)}

  # When neither the refusal nor the Agent names the connection's granted
  # senders, the sender IDs this connection has had accepted are the best
  # guide Tightbeam has to what it can send as.
  defp explain_forbidden_sender(
         %{outcome: "refused", code: "forbidden", sender_id: sender, reason: reason} = result,
         db,
         account
       )
       when is_binary(sender) do
    cond do
      String.contains?(reason, @granted_senders) and
          String.contains?(reason, "Sender ID used: ") ->
        result

      String.contains?(reason, @granted_senders) ->
        %{
          result
          | reason: "Harklight refused this send as forbidden for sender ID #{sender}. " <> reason
        }

      true ->
        accepted =
          case DB.query(
                 db,
                 """
                 SELECT DISTINCT senderId FROM harklight_send_operations
                 WHERE state='bound' AND host=?1 AND senderId IS NOT NULL AND senderId<>?2
                   AND json_extract(payload,'$.account') IS ?3
                 ORDER BY senderId
                 """,
                 [Placement.local_host_name(), sender, explained_account(account)]
               ) do
            {:ok, rows} -> Enum.map(rows, &hd/1)
            _ -> []
          end

        known =
          case accepted do
            [] ->
              "No send from this connection has been accepted yet, so Tightbeam cannot " <>
                "list the sender IDs it may use."

            ids ->
              "Sender IDs this connection has sent as successfully: " <>
                Enum.join(ids, ", ") <> "."
          end

        %{
          result
          | reason:
              "Harklight refused this send as forbidden for sender ID #{sender}. " <>
                known <> " " <> reason
        }
    end
  end

  defp explain_forbidden_sender(result, _db, _account), do: result

  defp explained_account({:ok, account}), do: account
  defp explained_account(_lookup), do: nil

  # A superseded target whose own send is unresolved (outcome unknown) cannot be
  # acted on yet. It is dropped from the request and reported per target, like
  # the invalid, unknown and closed targets Harklight warns about. A send whose
  # only supersede targets are unresolved is still refused as a whole.
  defp split_unresolved(db, input) do
    {pending, usable} =
      Enum.split_with(
        input.supersedes,
        &match?(%{state: "pending"}, HarklightLifecycle.lookup(db, &1, {:account, input.account}))
      )

    cond do
      pending == [] -> {:ok, input, []}
      usable == [] -> {:unresolved, hd(pending)}
      true -> {:ok, %{input | supersedes: usable}, Enum.uniq(pending)}
    end
  end

  defp send_with_association(db, call, %{decision_request_id: nil} = input, runner, opts) do
    send_with_operation(db, call, input, Id.uuid4(), runner, opts)
    |> explain_linked_refusal(db, nil)
  end

  defp send_with_association(db, call, input, runner, opts) do
    request_id = input.decision_request_id

    case Tightbeam.HarklightBriefings.reserve_send(db, call, request_id) do
      {:ok, %{action: :start, op_id: op_id}} ->
        send_with_operation(db, call, input, op_id, runner, opts)

      {:ok, %{action: :recover, message_id: message_id}} ->
        recover_one(db, message_id, opts)
        |> Map.put(:reconciled, true)

      {:ok, %{action: :existing} = existing} ->
        %{
          command: "send",
          outcome: "committed",
          state: "registered",
          reused: true,
          op_id: existing.op_id,
          handle: existing.handle,
          sender_id: existing.sender_id,
          message_id: existing.message_id,
          session_key: existing.session_key,
          wake_effect: "none"
        }

      {:error, code, reason} ->
        failure(
          "send",
          code,
          "The message was not sent. " <> reason,
          "refused",
          %{
            decision_request_id: request_id
          }
        )
    end
    |> explain_linked_refusal(db, request_id)
  end

  defp explain_linked_refusal({:agent_refusal, result}, _db, _request_id), do: result

  defp explain_linked_refusal(%{outcome: "refused", reason: reason} = result, db, request_id)
       when is_binary(request_id) do
    case DB.query(db, "SELECT status FROM decision_requests WHERE id=?1", [request_id]) do
      {:ok, [["open"]]} ->
        %{
          result
          | reason:
              reason <>
                " The decision request itself already stands as a proper ask. This refusal does not block it."
        }

      _ ->
        result
    end
  end

  defp explain_linked_refusal(result, _db, _request_id), do: result

  defp send_with_operation(db, call, input, op_id, runner, opts) do
    with {:ok, targets} <- resolve_supersedes(db, runner, input),
         {:ok, journal_id} <- journal_id(runner),
         agent_type = agent_message_type(input, runner),
         {:ok, prepared} <-
           with_choice_groups_file(input, op_id, fn input ->
             invoke(
               runner,
               HarklightAgent.send_args(
                 {:prepare, input, server_supersedes(targets), op_id, agent_type}
               ),
               "prepared",
               op_id
             )
           end) do
      prepare_and_execute(db, call, input, targets, prepared, op_id, journal_id, runner, opts)
    else
      {:internal_error, operation, request_id} ->
        failure(
          "send",
          "internal_error",
          HarklightFailures.log_error(operation, request_id),
          "failed"
        )

      {:error, code, reason, "refused"} when input.progress_passthrough ->
        {:agent_refusal, failure("send", code, reason, "refused", %{op_id: op_id})}

      {:error, code, reason, outcome} ->
        failure("send", code, "The message was not sent. " <> reason, outcome, %{op_id: op_id})

      {:error, {:unmapped_item_id, id}} ->
        unmapped_item("send", id)

      {:error, {:refused, code}} ->
        failure("send", code, early_reason(code), "refused", %{op_id: op_id})

      {:error, code} ->
        failure("send", code, early_reason(code), "failed", %{op_id: op_id})
    end
  end

  # The Agent reads grouped questions from a file. Prepare copies them into its
  # journal, so the file is needed only while prepare runs.
  defp with_choice_groups_file(%{choice_groups: nil} = input, _op_id, fun),
    do: fun.(Map.put(input, :choice_groups_path, nil))

  defp with_choice_groups_file(input, op_id, fun) do
    path = Path.join(System.tmp_dir!(), "tightbeam-choice-groups-#{op_id}.json")
    File.write!(path, JSON.encode!(input.choice_groups))

    try do
      fun.(Map.put(input, :choice_groups_path, path))
    after
      File.rm(path)
    end
  end

  defp prepare_and_execute(db, call, input, targets, prepared, op_id, journal_id, runner, opts) do
    identity = %{op_id: op_id, handle: prepared["session_handle"], sender_id: input.sender}

    with {:ok, request, files} <- prepared_request(prepared, input, targets, op_id, journal_id),
         :ok <- handle_available(db, call, input.session, request["session_handle"]),
         payload =
           send_payload(
             request,
             files,
             input.decision_request_id,
             input.unresolved,
             input.account
           ),
         %{state: "pending"} <- HarklightWakes.prepare_send(db, call, op_id, payload) do
      :global.trans({{__MODULE__, db, op_id}, self()}, fn ->
        with :ok <- HarklightWakes.mark_send_attempt(db, call, op_id, payload),
             {:ok, response} <- execute_prepared(db, runner, op_id, prepared) do
          finish_send(db, call, op_id, payload, request, response, "send", opts)
        else
          {:error, reason} -> failure("send", reason, early_reason(reason), "failed", identity)
        end
      end)
    else
      %{code: code} -> failure("send", code, early_reason(code), "failed", identity)
      {:error, code} -> failure("send", code, early_reason(code), "failed", identity)
    end
  end

  defp execute_prepared(_db, _runner, _op_id, %{"kind" => "committed"} = result),
    do: {:ok, {:ok, result}}

  defp execute_prepared(db, runner, op_id, _prepared) do
    HarklightFailures.guarded_attempt(db, op_id, :automatic, fn ->
      invoke(runner, HarklightAgent.send_args({:execute, op_id}), "committed", op_id,
        change: true
      )
    end)
  end

  defp send_payload(request, files, decision_request_id, unresolved, account) do
    %{"request" => request, "files" => files}
    |> put_unless_nil("decision_request_id", decision_request_id)
    |> put_unless_nil("unresolved_supersedes", if(unresolved != [], do: unresolved))
    |> put_unless_nil("account", account)
    |> JSON.encode!()
  end

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)

  defp finish_send(db, call, op_id, payload, request, response, command, opts) do
    identity = %{
      op_id: op_id,
      handle: request["session_handle"],
      sender_id: request["message"]["sender_id"]
    }

    result =
      case response do
        {:ok, committed} ->
          with {:ok, item_id, result} <- confirmed_result(committed, request, op_id),
               %{state: "registered"} = registration <-
                 bind(db, call, op_id, payload, result, request, item_id) do
            if on_recovered = opts[:on_recovered], do: on_recovered.(op_id)
            HarklightLifecycle.process_terminals(db)

            registration
            |> Map.merge(identity)
            |> Map.merge(%{
              command: command,
              outcome: "committed",
              result: HarklightMessageView.send_result(committed),
              message_id: item_id
            })
            |> put_assigned_thread(committed)
            |> maybe_put_possible_contradictions(committed)
            |> put_message_type(request_type(request))
            |> progress_chat_notice(request)
            |> HarklightLifecycle.refresh_acknowledgments_result(db)
          else
            error ->
              failure(
                command,
                "harklight_result_unconfirmed",
                unknown_reason(op_id) <>
                  " Binding was not confirmed: #{inspect(error)}",
                "outcome_unknown",
                identity
              )
          end

        {:error, code, reason, outcome} when outcome in ["refused", "failed"] ->
          HarklightLifecycle.record_refused(db, op_id)
          HarklightLifecycle.process_terminals(db)
          failure(command, code, reason, outcome, identity)

        {:internal_error, operation, request_id} ->
          {_pause, reason} = HarklightFailures.hold_operation(db, operation, op_id, request_id)

          failure(
            command,
            "internal_error",
            "#{unknown_reason(op_id)} #{reason}",
            "outcome_unknown",
            identity
          )

        {:error, code, reason, _outcome} ->
          failure(
            command,
            code,
            unknown_reason(op_id) <> " " <> reason,
            "outcome_unknown",
            identity
          )
      end

    unchanged_targets(result, request["message"]["supersedes"])
  end

  # The Agent reports these only when the Server assigned the thread.
  defp put_assigned_thread(result, committed),
    do: Map.merge(result, Map.take(committed, ["thread", "thread_reminder"]))

  defp progress_chat_notice(result, %{"progress_chat_requested" => true}) do
    Map.put(
      result,
      :progress_chat_notice,
      "Sent as Progress. Chat is available where Harklight exposes the session's reply route."
    )
  end

  defp progress_chat_notice(result, _request), do: result

  defp unchanged_targets(%{outcome: "committed"} = result, _ids), do: result

  defp unchanged_targets(result, ids) when is_list(ids) and ids != [] do
    Map.put(
      result,
      :supersedes,
      Enum.map(Enum.uniq(ids), &%{message_id: &1, effect: "unchanged"})
    )
  end

  defp unchanged_targets(result, _ids), do: result

  # Both entry points use the original operation and the immutable prepared
  # bytes. Recovery never prepares a second send or changes its inputs.
  def recover_pending(db, opts \\ []) do
    with {:ok, _summary} <- recover_pending_scan(db, opts), do: :ok
  end

  @doc false
  def recover_pending_scan(db, opts) do
    with {:ok, rows} <- HarklightWakes.pending_send_attempts(db) do
      Enum.reduce_while(rows, {:ok, %{pending: length(rows), recovered: 0}}, fn
        [op_id, _session, payload], {:ok, summary} ->
          result =
            with %{"protocol" => 2, "message" => %{"message_id" => message}} <-
                   JSON.decode!(payload)["request"] do
              recover_one(db, message, opts)
            end

          case result do
            %{outcome: "committed", op_id: ^op_id} ->
              {:cont, {:ok, %{summary | recovered: summary.recovered + 1}}}

            %{code: code}
            when code in [
                   "harklight_recovery_state_unavailable",
                   "harklight_recovery_guard_unavailable"
                 ] ->
              {:halt, {:error, {code, op_id}}}

            _ ->
              {:cont, {:ok, summary}}
          end
      end)
    end
  end

  def settle(db, call, opts \\ []) do
    op_id = call.params[:op_id]
    message = call.params[:message_id]

    with :ok <- origin!(db, call),
         :ok <- generic_settlement_allowed(db, op_id) do
      case saved_settlement(db, op_id, message) do
        nil ->
          settle_by_item(db, call, opts, message, op_id)

        {kind, operation} ->
          case HarklightUserAccounts.authorize(db, call, operation.account) do
            :ok -> settle_saved(db, opts, kind, operation, message)
            {:error, code} -> failure("settle", code, early_reason(code), "refused")
          end
      end
    else
      {:error, "harklight_native_action"} ->
        failure(
          "settle",
          "harklight_native_action",
          "Retry the original native harklight-reply or harklight-result command with unchanged inputs and the same operation ID.",
          "refused",
          %{op_id: op_id}
        )

      {:error, code} ->
        failure("settle", code, early_reason(code), "failed")
    end
  end

  defp saved_settlement(_db, nil, _message), do: nil

  defp saved_settlement(db, op_id, message) do
    id = String.downcase(op_id)

    case HarklightLifecycle.lookup(db, id, :operation) do
      nil when is_binary(message) ->
        case HarklightLifecycle.lookup_change_by_operation(db, id) do
          nil -> nil
          change -> {:change, change}
        end

      nil ->
        nil

      send_record ->
        {:send, send_record}
    end
  end

  defp settle_saved(db, opts, :send, operation, message) do
    original_id = get_in(operation.request, ["message", "message_id"])

    cond do
      not is_nil(message) and message not in [operation.message_id, original_id, operation.op_id] ->
        settlement_mismatch(operation, message)

      operation.state == "pending" ->
        recover_send(db, operation.op_id, opts, operation, :explicit)

      true ->
        already_settled(operation, message)
    end
  end

  defp settle_saved(db, opts, :change, change, message) do
    scope = {:handle, change.handle}
    send_record = HarklightLifecycle.lookup(db, change.message_id, scope)
    original_id = send_record && get_in(send_record.request, ["message", "message_id"])

    cond do
      message not in [
        change.message_id,
        change.item_id,
        change.op_id,
        send_record && send_record.op_id,
        original_id
      ] ->
        settlement_mismatch(change, message)

      change.state == "pending" ->
        recover_change(db, change.message_id, opts, send_record, change, :explicit)

      true ->
        already_settled_change(send_record, change)
    end
  end

  defp settle_by_item(db, call, opts, nil, op_id) do
    with {:ok, account} <- HarklightAccounts.for_receipt(db, op_id),
         :ok <- HarklightUserAccounts.authorize(db, call, account) do
      settle_receipt(db, call.session_key, op_id, opts)
    else
      {:error, code} -> failure("settle", code, early_reason(code), "refused")
    end
  end

  defp settle_by_item(db, call, opts, message, op_id) do
    account = HarklightAccounts.selected(call.params)
    send_record = HarklightLifecycle.lookup_selected(db, message, call.params)
    change = HarklightLifecycle.lookup_change(db, message, send_record, account)

    route = (send_record || change || %{account: account}).account

    with :ok <- HarklightUserAccounts.authorize(db, call, route),
         :ok <- HarklightUserAccounts.authorize(db, call, change && change.account) do
      cond do
        is_nil(send_record) and is_nil(change) ->
          settle_unrecorded(call, message, op_id, HarklightAccounts.put(opts, account))

        not is_nil(op_id) ->
          settlement_mismatch(send_record || change, message)

        match?(%{state: "pending"}, send_record) ->
          recover_send(db, send_record.op_id, opts, send_record, :explicit)

        match?(%{state: "pending"}, change) ->
          recover_change(db, message, opts, send_record, change, :explicit)

        change ->
          already_settled_change(send_record, change)

        true ->
          already_settled(send_record, message)
      end
    else
      {:error, code} -> failure("settle", code, early_reason(code), "refused")
    end
  end

  defp settlement_mismatch(record, message) do
    failure(
      "settle",
      "harklight_op_id_mismatch",
      early_reason("harklight_op_id_mismatch"),
      "refused",
      identity(record) |> Map.put_new(:message_id, message)
    )
  end

  defp generic_settlement_allowed(_db, nil), do: :ok

  defp generic_settlement_allowed(db, op_id) when is_binary(op_id) do
    case DB.query(
           db,
           """
           SELECT 1 FROM harklight_send_operations
           WHERE opId=?1 AND json_extract(payload,'$.operation_kind')='action'
           """,
           [String.downcase(op_id)]
         ) do
      {:ok, []} ->
        :ok

      {:ok, [[1]]} ->
        {:error, "harklight_native_action"}

      {:error, reason} ->
        HarklightFailures.log_db_failure("native action settlement lookup", reason)
        {:error, "harklight_operation_lookup_unavailable"}
    end
  end

  defp generic_settlement_allowed(_db, _op_id), do: {:error, "harklight_op_id_invalid"}

  defp settle_receipt(db, session_key, op_id, opts) do
    case HarklightReceipts.settle_paused(db, session_key, op_id, opts) do
      :ok ->
        %{command: "settle", outcome: "committed", settled_command: "receipt", op_id: op_id}

      {:refused, reason} ->
        failure("settle", "harklight_receipt_refused", reason, "refused", %{op_id: op_id})

      {:error, reason} ->
        failure("settle", "harklight_receipt_unresolved", reason, "outcome_unknown", %{
          op_id: op_id
        })

      :unknown ->
        failure(
          "settle",
          "harklight_operation_unknown",
          "Tightbeam has no send or paused handoff receipt for this operation ID.",
          "refused",
          %{op_id: op_id}
        )
    end
  end

  # Tightbeam has no record of this message, so it cannot find the operation to
  # retry. The caller names it; Harklight alone decides what that retry does.
  # No wake or subscription bookkeeping is created or changed.
  defp settle_unrecorded(_call, message, nil, _opts) do
    failure(
      "settle",
      "harklight_op_id_required",
      early_reason("harklight_op_id_required"),
      "refused",
      %{message_id: message}
    )
  end

  defp settle_unrecorded(_call, message, op_id, opts) do
    with {:uuid, true} <- {:uuid, is_binary(op_id) and Regex.match?(@uuid4, op_id)},
         {:ok, runner} <- runner(opts) do
      case invoke(runner, HarklightAgent.retry_args(op_id), "committed", op_id,
             change: true,
             operations: ["send", "revise", "retract", "progress"]
           ) do
        {:ok, committed} ->
          Map.merge(%{message_id: message, op_id: op_id}, no_subscription_effect())
          |> Map.merge(%{command: "settle", outcome: "committed"})
          |> put_assigned_thread(committed)

        {:internal_error, operation, request_id} ->
          reason = HarklightFailures.log_error(operation, request_id, op_id)

          failure("settle", "internal_error", reason, "outcome_unknown", %{
            message_id: message,
            op_id: op_id
          })

        {:error, code, reason, outcome} ->
          failure("settle", code, reason, outcome, %{message_id: message, op_id: op_id})
      end
    else
      {:uuid, false} ->
        failure(
          "settle",
          "harklight_op_id_invalid",
          early_reason("harklight_op_id_invalid"),
          "refused",
          %{message_id: message}
        )

      {:error, code} ->
        failure("settle", code, early_reason(code), "failed", %{message_id: message})
    end
  end

  defp no_subscription_effect,
    do: %{
      wake_effect: "none",
      subscription_effect: "none",
      note: HarklightLifecycle.no_subscription_effect_note()
    }

  defp recover_one(db, message, opts, mode \\ :automatic) do
    send_record = HarklightLifecycle.lookup(db, message)
    change_record = HarklightLifecycle.lookup_change(db, message, send_record)

    cond do
      match?(%{state: "pending"}, send_record) ->
        recover_send(db, message, opts, send_record, mode)

      match?(%{state: "pending"}, change_record) ->
        recover_change(db, message, opts, send_record, change_record, mode)

      not is_nil(change_record) ->
        already_settled_change(send_record, change_record)

      true ->
        already_settled(send_record, message)
    end
  end

  defp recover_send(db, message, opts, %{op_id: op_id}, mode) do
    :global.trans({{__MODULE__, db, op_id}, self()}, fn ->
      case HarklightLifecycle.lookup(db, message) do
        %{state: "pending"} = record ->
          call = %{
            session_key: record.session_key,
            principal: {:session, record.session_key},
            transport_session_key: record.session_key
          }

          with :ok <- allow_send_recovery(db, op_id, mode),
               :ok <- origin!(db, call),
               {:ok, runner} <- runner(HarklightAccounts.put(opts, record.account)),
               %{"protocol" => 2, "journal_id" => journal_id} when is_binary(journal_id) <-
                 record.request,
               {:ok, response} <-
                 HarklightFailures.guarded_attempt(db, op_id, mode, fn ->
                   invoke(
                     runner,
                     HarklightAgent.retry_args(op_id, journal_id),
                     "committed",
                     op_id,
                     operations: ["send"],
                     journal_id: journal_id,
                     change: true
                   )
                 end) do
            finish_send(
              db,
              call,
              op_id,
              record.payload,
              record.request,
              response,
              "settle",
              opts
            )
          else
            {:held, diagnostic} ->
              failure(
                "settle",
                "internal_error",
                "#{unknown_reason(op_id)} #{diagnostic}",
                "outcome_unknown",
                identity(record) |> Map.put(:op_id, op_id)
              )

            {:error, code} ->
              failure(
                "settle",
                code,
                early_reason(code) <> " " <> unknown_reason(op_id),
                "failed",
                identity(record)
              )
              |> unchanged_targets(record.request["message"]["supersedes"])

            _ ->
              failure(
                "settle",
                "harklight_journal_unavailable",
                "The saved send has no Agent 0.2 journal identity.",
                "outcome_unknown",
                %{op_id: op_id}
              )
          end

        record ->
          already_settled(record, message)
      end
    end)
  end

  defp allow_send_recovery(_db, _op_id, :explicit), do: :ok

  defp allow_send_recovery(db, op_id, :automatic) do
    case HarklightFailures.operation_pause(db, op_id) do
      {:ok, nil} ->
        :ok

      {:ok, diagnostic} ->
        {:held, diagnostic}

      {:error, reason} ->
        HarklightFailures.log_db_failure("recovery pause lookup", reason)
        {:error, "harklight_recovery_state_unavailable"}
    end
  end

  defp recover_change(db, message, opts, send_record, %{op_id: op_id} = pending, mode) do
    target = change_target_for_settle(send_record, pending)

    :global.trans({{__MODULE__, db, "change", message}, self()}, fn ->
      case HarklightLifecycle.lookup_change_by_operation(db, op_id) do
        %{state: "pending"} = change ->
          call = %{
            session_key: change.session_key,
            principal: {:session, change.session_key},
            transport_session_key: change.session_key
          }

          with :ok <- allow_send_recovery(db, op_id, mode),
               :ok <- origin!(db, call),
               {:ok, runner} <- runner(HarklightAccounts.put(opts, change.account)),
               {:ok, response} <-
                 HarklightFailures.guarded_attempt(db, op_id, mode, fn ->
                   retry_change(runner, change)
                 end) do
            finish_change(db, target, op_id, change.command, response, "settle")
            |> put_message_type(if(match?(["progress" | _], change.request), do: "progress"))
          else
            {:held, diagnostic} ->
              failure("settle", "internal_error", diagnostic, "outcome_unknown", %{
                op_id: op_id,
                message_id: message
              })

            {:error, code} ->
              failure(
                "settle",
                code,
                early_reason(code) <>
                  " The saved #{change.command} request remains unresolved; retry settlement when the originating session is available.",
                "failed",
                identity(target) |> Map.put(:op_id, op_id)
              )
          end

        change ->
          already_settled_change(send_record, change)
      end
    end)
  end

  # With no send record, the saved change request is the only source of the
  # session handle; the change was made without any subscription bookkeeping.
  defp change_target_for_settle(nil, change),
    do: %{handle: change.handle, message_id: change.message_id, unrecorded: true}

  defp change_target_for_settle(send_record, _change), do: send_record

  defp already_settled_change(send_record, nil), do: already_settled(send_record, nil)

  defp already_settled_change(send_record, change) do
    identity = identity(send_record) |> Map.put(:op_id, change.op_id)

    failure(
      "settle",
      "harklight_already_settled",
      "The #{change.command} operation for message #{change.message_id} is already settled as #{change.state}; no operation was run.",
      "refused",
      identity
    )
  end

  defp already_settled(nil, message), do: unknown_message("settle", message)

  defp already_settled(record, _message),
    do:
      failure(
        "settle",
        "harklight_already_settled",
        "The send is already settled as #{record.state}; no operation was run.",
        "refused",
        identity(record)
      )

  def change_request(db, call, command, opts \\ []) do
    message = call.params[:message_id]

    with :ok <- origin!(db, call) do
      :global.trans({{__MODULE__, db, "change", message}, self()}, fn ->
        handle = call.params[:handle]

        with record when not is_tuple(record) <- change_record(db, message, handle, call.params),
             :ok <- authorize_change(db, call, record, handle) do
          change_scope = record || if(handle, do: %{handle: handle, message_id: message})

          case HarklightLifecycle.unresolved_change(
                 db,
                 message,
                 change_scope,
                 HarklightAccounts.selected(call.params)
               ) do
            nil ->
              change_request_locked(db, call, command, opts)

            change ->
              case HarklightUserAccounts.authorize(db, call, change.account) do
                :ok -> unresolved_change_result(command, message, record, change)
                {:error, code} -> failure(command, code, early_reason(code), "refused")
              end
          end
        else
          {:error, code} ->
            failure(command, code, early_reason(code), "failed", %{message_id: message})
        end
      end)
    else
      {:error, code} ->
        failure(command, code, early_reason(code), "failed", %{message_id: message})
    end
    |> put_message_type(if(command == "progress", do: "progress"))
  end

  defp authorize_change(db, call, nil, handle) when is_binary(handle),
    do: HarklightUserAccounts.authorize_handle(db, call, handle)

  defp authorize_change(db, call, record, _handle),
    do: HarklightUserAccounts.authorize(db, call, record && record.account)

  @doc "Read the current item on the account and session saved by the original send."
  def read_item(db, call, opts \\ []) do
    op_id = call.params[:message_id]

    with :ok <- origin!(db, call),
         {:ok, record} <- originating_send(db, call.session_key, op_id),
         :ok <- HarklightUserAccounts.authorize(db, call, record.account),
         {:ok, runner} <- runner(HarklightAccounts.put(opts, record.account)),
         {:ok, item_id} <- change_item_id(db, runner, record),
         {:ok, item} <- read_change_item(runner, HarklightAgent.message_get_args(item_id), true),
         true <-
           item["item_id"] == item_id and item["sender"] == record.sender_id and
             item["session"] in [nil, record.handle] do
      %{item: item, send_op_id: op_id}
    else
      false -> read_item_refusal(op_id, "harklight_result_mismatch")
      {:error, {:refused, code}} -> read_item_refusal(op_id, code)
      {:error, {:unmapped_item_id, id}} -> unmapped_item("read", id)
      {:error, code} -> read_item_refusal(op_id, code)
    end
  end

  defp originating_send(db, session_key, op_id) when is_binary(op_id) do
    case HarklightLifecycle.lookup(db, op_id, :operation) do
      %{session_key: ^session_key, state: "committed"} = record -> {:ok, record}
      %{session_key: ^session_key, state: "pending"} -> {:error, "harklight_send_unresolved"}
      _ -> {:error, "harklight_send_not_found"}
    end
  end

  defp originating_send(_db, _session_key, _op_id), do: {:error, "harklight_send_not_found"}

  defp read_item_refusal(op_id, code) do
    reason =
      case code do
        "harklight_send_unresolved" ->
          "Settle the original send before reading its item."

        "harklight_send_not_found" ->
          "Use the operation ID of a committed send from this session."

        _ ->
          early_reason(code)
      end

    failure("read", code, reason, "refused", %{op_id: op_id})
  end

  # Asks the person's Harklight app to open an item, or its chat, on the
  # connection the item was sent on. An ID with no send record goes to the
  # default connection as given. Nothing is saved; Harklight decides the rest.
  def show(db, call, opts \\ []) do
    message = call.params[:message_id]
    op_id = Id.uuid4()

    with :ok <- origin!(db, call),
         record = HarklightLifecycle.lookup_selected(db, message, call.params),
         account = if(record, do: record.account, else: HarklightAccounts.selected(call.params)),
         :ok <- HarklightUserAccounts.authorize(db, call, account),
         {:ok, runner} <- runner(HarklightAccounts.put(opts, account)),
         {:ok, item_id} <- show_item_id(db, runner, record, message),
         args = HarklightAgent.show_args(item_id, call.params[:chat] == true),
         {:ok, frame} <-
           invoke(runner, HarklightAgent.operation_args(args, op_id), "committed", op_id,
             change: true
           ) do
      %{
        command: "show",
        outcome: "committed",
        message_id: message,
        op_id: op_id,
        result: frame["response"]
      }
    else
      {:internal_error, operation, request_id} ->
        failure(
          "show",
          "internal_error",
          HarklightFailures.log_error(operation, request_id),
          "outcome_unknown",
          %{message_id: message}
        )

      {:error, code, reason, outcome} ->
        failure("show", code, reason, outcome, %{message_id: message, op_id: op_id})

      {:error, {:refused, code}} ->
        failure("show", code, early_reason(code), "refused", %{message_id: message})

      {:error, {:unmapped_item_id, id}} ->
        unmapped_item("show", id)

      {:error, code} ->
        failure("show", code, early_reason(code), "failed", %{message_id: message})
    end
  end

  defp show_item_id(_db, _runner, nil, message), do: {:ok, message}
  defp show_item_id(db, runner, record, _message), do: change_item_id(db, runner, record)

  defp change_request_locked(db, call, command, opts) do
    message = call.params[:message_id]

    with {:ok, record} <- change_target(db, message, call.params[:handle], call.params),
         :ok <- resolved(record),
         account = record[:account],
         :ok <- HarklightUserAccounts.authorize(db, call, account),
         {:ok, runner} <- runner(HarklightAccounts.put(opts, account)),
         {:ok, item_id} <- change_item_id(db, runner, record),
         {:ok, args} <- change_args(command, call.params, Map.put(record, :item_id, item_id)),
         {:ok, journal_id} <- journal_id(runner) do
      op_id = Id.uuid4()
      request = HarklightAgent.operation_args(args, op_id)
      stored_command = if command == "progress", do: "revise", else: command
      in_reply_to = call.params[:in_reply_to]

      context = %{
        journal_id: journal_id,
        item_id: item_id,
        handle: record.handle,
        in_reply_to: in_reply_to,
        account: account
      }

      case HarklightWakes.prepare_change(
             db,
             call,
             op_id,
             message,
             stored_command,
             request,
             context
           ) do
        %{state: "pending"} ->
          case HarklightFailures.guarded_attempt(db, op_id, :automatic, fn ->
                 invoke_change(runner, request, op_id, item_id, command, in_reply_to)
               end) do
            {:ok, response} ->
              finish_change(db, record, op_id, stored_command, response, command)

            {:error, code} ->
              failure(
                command,
                code,
                early_reason(code),
                "failed",
                Map.put(identity(record), :op_id, op_id)
              )
          end

        %{code: code} ->
          failure(command, code, early_reason(code), "failed", identity(record))
      end
    else
      {:internal_error, operation, request_id} ->
        failure(
          command,
          "internal_error",
          HarklightFailures.log_error(operation, request_id),
          "failed",
          %{message_id: message}
        )

      {:error, {:refused, code}} ->
        failure(command, code, early_reason(code), "refused", %{message_id: message})

      {:error, {:unmapped_item_id, id}} ->
        unmapped_item(command, id)

      {:error, {:unresolved, id}} ->
        unresolved_result(command, id)

      {:error, code} ->
        failure(command, code, early_reason(code), "failed", %{message_id: message})
    end
  end

  defp unmapped_item(command, id) do
    failure(
      command,
      "harklight_item_id_unmapped",
      "No opaque Harklight item ID was captured for message #{id}. The command did not run.",
      "refused",
      %{message_id: id}
    )
  end

  defp unresolved_change_result(command, message, send_record, change) do
    failure(
      command,
      "harklight_operation_unresolved",
      "The #{change.command} operation #{change.op_id} is unresolved. Run tightbeam harklight-settle --message #{message} to resend its exact saved request with the same operation ID.",
      "refused",
      identity(send_record) |> Map.put(:op_id, change.op_id)
    )
  end

  defp finish_change(db, record, op_id, original_command, response, result_command) do
    identity = identity(record) |> Map.put(:op_id, op_id)

    case response do
      {:ok, frame} ->
        case HarklightLifecycle.record_change_result(
               db,
               record,
               op_id,
               original_command,
               "committed"
             ) do
          {:ok, effects} ->
            result =
              Map.merge(identity, effects)
              |> Map.merge(%{command: result_command, outcome: "committed"})

            result =
              if result_command == "settle",
                do: Map.put(result, :settled_command, original_command),
                else: result

            if original_command == "revise",
              do: Map.put(result, :revision, get_in(frame, ["response", "message", "revision"])),
              else: result

          {:error, reason} ->
            failure(
              result_command,
              "harklight_change_unavailable",
              "The external #{original_command} may have committed, but Tightbeam could not save its result: #{inspect(reason)}. The saved request remains available through harklight-settle.",
              "outcome_unknown",
              identity
            )
        end

      {:internal_error, operation, request_id} ->
        {_pause, reason} = HarklightFailures.hold_operation(db, operation, op_id, request_id)

        failure(
          result_command,
          "internal_error",
          "The #{original_command} may have applied. Tightbeam saved the exact request and operation ID. Run tightbeam harklight-settle --message #{record.message_id} to settle that operation. " <>
            reason,
          "outcome_unknown",
          identity
        )

      {:error, code, reason, outcome} ->
        if outcome == "outcome_unknown" do
          failure(
            result_command,
            code,
            "The #{original_command} may or may not have applied. Tightbeam saved the exact request and operation ID; run tightbeam harklight-settle --message #{record.message_id} to retry that same operation. " <>
              reason,
            "outcome_unknown",
            identity
          )
        else
          case HarklightLifecycle.record_change_result(
                 db,
                 record,
                 op_id,
                 original_command,
                 outcome
               ) do
            {:ok, _effects} ->
              failure(result_command, code, reason, outcome, identity)

            {:error, persist_reason} ->
              failure(
                result_command,
                "harklight_change_unavailable",
                "The external result was #{outcome}, but Tightbeam could not record it: #{inspect(persist_reason)}. The saved operation remains available through harklight-settle.",
                "outcome_unknown",
                identity
              )
          end
        end
    end
  end

  # With a send record, its handle is used and a contradicting --session is
  # refused. Without one, the caller's --session handle is passed through to
  # Harklight, which alone decides whether the change is allowed; the change then
  # touches no wake or subscription state.
  defp change_record(db, message, nil, params),
    do: HarklightLifecycle.lookup_selected(db, message, params)

  defp change_record(db, message, handle, _params) do
    # An original operation is qualified already; the existing handle check
    # can reject a contradiction. Short item IDs stay within the handle's
    # saved account even when that account's item is unrecorded locally.
    case HarklightLifecycle.lookup(db, message, :operation) do
      nil ->
        with {:ok, account} <- HarklightAccounts.for_handle(db, handle) do
          HarklightLifecycle.lookup(db, message, {:handle, handle}) ||
            HarklightLifecycle.lookup(db, message, {:account, account})
        end

      operation ->
        operation
    end
  end

  defp change_target(db, message, handle, params) do
    case change_record(db, message, handle, params) do
      {:error, _} = error ->
        error

      nil when is_nil(handle) ->
        {:error, {:refused, "harklight_session_required"}}

      nil ->
        if is_binary(handle) and Regex.match?(@uuid4, handle) do
          # A conversation Tightbeam knows keeps its account.
          with {:ok, account} <- HarklightAccounts.for_handle(db, handle) do
            {:ok, %{handle: handle, message_id: message, unrecorded: true, account: account}}
          end
        else
          {:error, {:refused, "harklight_session_invalid"}}
        end

      %{handle: recorded} when is_binary(handle) and handle != recorded ->
        {:error, {:refused, "harklight_session_mismatch"}}

      record ->
        {:ok, record}
    end
  end

  defp resolved(%{state: "pending", message_id: id}), do: {:error, {:unresolved, id}}
  defp resolved(_), do: :ok

  defp valid_progress?(percent, stage, note) do
    is_integer(percent) and percent >= 0 and percent <= 100 and
      is_binary(stage) and String.trim(stage) != "" and (is_nil(note) or is_binary(note))
  end

  # The due time is passed to the Agent as given; the Agent parses it.
  defp text_or_nil?(value), do: is_nil(value) or is_binary(value)

  defp valid_mementos?(params) do
    (not Map.has_key?(params, :mementos) or
       (is_list(params[:mementos]) and Enum.all?(params.mementos, &is_binary/1))) and
      (not Map.has_key?(params, :clear_mementos) or is_boolean(params[:clear_mementos]))
  end

  defp mementos_supplied?(params),
    do: Map.has_key?(params, :mementos) or params[:clear_mementos] == true

  defp metadata_only_progress?(params) do
    mementos_supplied?(params) and
      Enum.all?(
        [:percent, :stage, :note, :progress_plan_json, :blocked, :next_update_due],
        &(not Map.has_key?(params, &1))
      )
  end

  defp metadata_only_revise?(params, choices) do
    mementos_supplied?(params) and not Map.has_key?(params, :title) and
      is_nil(params[:body]) and choices == [] and params[:clear_choices] in [nil, false]
  end

  defp valid_progress_plan?(params) do
    not Map.has_key?(params, :progress_plan_json) or is_binary(params[:progress_plan_json])
  end

  defp valid_blocked_reason?(params) do
    not Map.has_key?(params, :blocked) or is_binary(params[:blocked])
  end

  defp change_args("progress", p, record) do
    if Enum.all?(
         Map.keys(p),
         &(&1 in ~w(message_id account percent stage note progress_plan_json blocked next_update_due mementos clear_mementos)a)
       ) and
         (valid_progress?(p[:percent], p[:stage], p[:note]) or metadata_only_progress?(p) or
            (is_binary(p[:progress_plan_json]) and
               Enum.all?([:percent, :stage, :note], &is_nil(p[&1])))) and
         valid_mementos?(p) and valid_progress_plan?(p) and valid_blocked_reason?(p) and
         text_or_nil?(p[:next_update_due]) do
      {:ok,
       HarklightAgent.progress_args(
         record.handle,
         record.item_id,
         p[:percent],
         p[:stage],
         p[:note],
         p[:next_update_due],
         p[:progress_plan_json],
         p[:blocked]
       )
       |> HarklightAgent.memento_update_args(p)}
    else
      {:error, "invalid_harklight_progress"}
    end
  end

  defp change_args("retract", params, record) do
    if Enum.all?(Map.keys(params), &(&1 in [:message_id, :handle, :in_reply_to, :account])) and
         valid_reply_target?(params[:in_reply_to]),
       do: {:ok, HarklightAgent.retract_args(record.item_id, params[:in_reply_to])},
       else: {:error, "invalid_harklight_retract"}
  end

  defp change_args("revise", p, record) do
    choices = p[:choices] || []

    if Enum.all?(
         Map.keys(p),
         &(&1 in ~w(message_id account base_revision title body choices clear_choices handle in_reply_to mementos clear_mementos)a)
       ) and
         valid_mementos?(p) and is_integer(p[:base_revision]) and p.base_revision > 0 and
         ((is_binary(p[:title]) and p.title != "") or metadata_only_revise?(p, choices)) and
         (is_nil(p[:body]) or is_binary(p.body)) and is_list(choices) and
         Enum.all?(choices, &is_binary/1) and
         p[:clear_choices] in [nil, false, true] and
         not (p[:clear_choices] == true and choices != []) and
         valid_reply_target?(p[:in_reply_to]) do
      {:ok, HarklightAgent.revise_args(record.item_id, p, choices)}
    else
      {:error, "invalid_harklight_revise"}
    end
  end

  defp valid_reply_target?(nil), do: true
  defp valid_reply_target?(entry), do: is_binary(entry) and String.trim(entry) != ""

  defp change_item_id(_db, _runner, %{request: %{"protocol" => 2}, message_id: id}), do: {:ok, id}

  defp change_item_id(db, runner, %{request: %{"message" => %{"message_id" => _}}} = record) do
    if HarklightItemIds.enabled?() do
      with {:ok, item_id} <- HarklightItemIds.resolve(db, record),
           {:ok, message} <- read_change_item(runner, HarklightAgent.message_get_args(item_id)) do
        if message["item_id"] == item_id and message["sender"] == record.sender_id and
             message["session"] in [nil, record.handle],
           do: {:ok, item_id},
           else: {:error, {:refused, "harklight_result_mismatch"}}
      end
    else
      legacy_change_item_id(runner, record)
    end
  end

  defp change_item_id(_db, runner, %{unrecorded: true} = record) do
    with {:ok, message} <-
           read_change_item(runner, HarklightAgent.message_get_args(record.message_id)) do
      if message["item_id"] == record.message_id and message["session"] == record.handle,
        do: {:ok, message["item_id"]},
        else: {:error, {:refused, "harklight_session_mismatch"}}
    end
  end

  defp change_item_id(_db, _runner, record), do: {:ok, record.message_id}

  defp legacy_change_item_id(
         runner,
         %{request: %{"message" => %{"message_id" => legacy_id}}} = record
       ) do
    with {:ok, found} <-
           read_change_item(
             runner,
             HarklightAgent.message_get_args(record.sender_id, legacy_id),
             true
           ),
         {:ok, message} <- read_sent_item(runner, found) do
      if message["session"] == record.handle and message["sender"] == record.sender_id,
        do: {:ok, message["item_id"]},
        else: {:error, "harklight_result_mismatch"}
    end
  end

  # Agent 0.2.7 and later answer a sender-qualified lookup with the account view,
  # which names the item. Read that item for the sent message and its session.
  defp read_sent_item(runner, %{"view" => "account", "item_id" => item_id}),
    do: read_change_item(runner, HarklightAgent.message_get_args(item_id))

  defp read_sent_item(_runner, message), do: {:ok, message}

  defp read_change_item(runner, args, account_view? \\ HarklightItemIds.enabled?()) do
    case runner.(args) do
      {output, 0} ->
        case JSON.decode(output) do
          {:ok, %{"message" => %{"item_id" => item} = message}}
          when is_binary(item) and item != "" ->
            {:ok, message}

          {:ok, %{"view" => "account", "item" => %{"item_id" => item} = message}}
          when is_binary(item) and item != "" ->
            if account_view?,
              do: {:ok, Map.put(message, "view", "account")},
              else: {:error, "harklight_result_mismatch"}

          _ ->
            {:error, "harklight_result_mismatch"}
        end

      {output, status} when status in [2, 5] ->
        case result_frames(output) do
          [%{"kind" => "refused", "operation" => "message-get", "error" => token}]
          when is_binary(token) ->
            {:error, {:refused, token}}

          _ ->
            HarklightFailures.log_local_failure(
              "message lookup refusal decoding",
              "missing or mismatched refusal frame, exit status #{status}"
            )

            {:error, "harklight_message_lookup_failed"}
        end

      {output, status} ->
        HarklightFailures.read_error(output, status, "message-get") ||
          {:error, "harklight_message_lookup_failed"}
    end
  rescue
    error ->
      HarklightFailures.log_local_failure(
        "message lookup runner",
        HarklightFailures.local_class(error)
      )

      {:error, "harklight_message_lookup_failed"}
  end

  @doc false
  def journal_id(runner) do
    case runner.(HarklightAgent.journal_id_args()) do
      {output, 0} ->
        decode_journal_id(output)

      {_output, status} when is_integer(status) ->
        HarklightFailures.log_local_failure("journal ID command", "exit status #{status}")
        {:error, "harklight_journal_unavailable"}

      _ ->
        HarklightFailures.log_local_failure("journal ID command", "unexpected command result")
        {:error, "harklight_journal_unavailable"}
    end
  rescue
    error ->
      HarklightFailures.log_local_failure(
        "journal ID runner",
        HarklightFailures.local_class(error)
      )

      {:error, "harklight_journal_unavailable"}
  end

  defp decode_journal_id(output) do
    case JSON.decode(output) do
      {:ok, %{"kind" => "journal", "journal_id" => id}} when is_binary(id) and id != "" ->
        {:ok, id}

      {:error, reason} ->
        HarklightFailures.log_local_failure(
          "journal ID decoding",
          HarklightFailures.local_class(reason)
        )

        {:error, "harklight_journal_unavailable"}

      _ ->
        HarklightFailures.log_local_failure(
          "journal ID validation",
          "unexpected journal response"
        )

        {:error, "harklight_journal_unavailable"}
    end
  end

  defp retry_change(runner, %{
         journal_id: id,
         op_id: key,
         item_id: item,
         in_reply_to: in_reply_to,
         request: [command | _]
       })
       when is_binary(id) and is_binary(item) do
    invoke_change(
      runner,
      HarklightAgent.retry_args(key, id),
      key,
      item,
      command,
      in_reply_to
    )
  end

  defp retry_change(_runner, _change) do
    {:error, "harklight_journal_unavailable",
     "The saved change has no Agent 0.2 journal identity.", "outcome_unknown"}
  end

  defp invoke_change(runner, args, op_id, item_id, command, in_reply_to) do
    case invoke(runner, args, "committed", op_id,
           operations: [command],
           change: true,
           journal_id: HarklightAgent.retry_journal_id(args)
         ) do
      {:ok,
       %{"response" => %{"message" => %{"item_id" => ^item_id, "revision" => revision}}} =
           frame}
      when is_integer(revision) and revision > 0 ->
        if acted_entry?(frame["response"]["entry"], item_id, in_reply_to),
          do: {:ok, frame},
          else:
            {:error, "harklight_result_mismatch",
             "The expected acted chat entry was not returned.", "outcome_unknown"}

      {:ok, _frame} ->
        {:error, "harklight_result_mismatch", "The returned message did not match.",
         "outcome_unknown"}

      error ->
        error
    end
  end

  defp acted_entry?(_entry, _item_id, nil), do: true

  defp acted_entry?(
         %{
           "item_id" => item_id,
           "entry_id" => entry_id,
           "author" => "person",
           "kind" => "reply",
           "delivery" => %{"acted" => true}
         },
         item_id,
         entry_id
       ),
       do: true

  defp acted_entry?(_entry, _item_id, _entry_id), do: false

  defp identity(nil), do: %{}
  defp identity(record), do: Map.take(record, [:op_id, :handle, :sender_id, :message_id])

  defp failure(command, code, reason, outcome, fields \\ %{}),
    do:
      Map.merge(fields, %{
        command: command,
        code: code,
        reason: reason,
        outcome: outcome,
        wake_effect: "none"
      })

  defp unknown_message(command, message),
    do:
      failure(
        command,
        "harklight_message_unknown",
        "Tightbeam has no send record and does not know this message's Harklight session. Use `tightbeam harklight-agent`.",
        "refused",
        %{message_id: message}
      )

  defp unresolved_result(command, id),
    do:
      failure(
        command,
        "harklight_send_unresolved",
        "Send #{id} is unresolved. Run tightbeam harklight-settle --op-id #{id} to recover the original send.",
        "refused",
        if(command == "send", do: %{}, else: %{message_id: id})
      )

  defp unknown_reason(id),
    do:
      "The send is unresolved and no subscription is open yet. Run tightbeam harklight-settle --op-id #{id} to recover the original send."

  defp early_reason("harklight_cli_missing"),
    do:
      "Harklight Agent could not be run, so nothing was sent. #{HarklightAgent.missing_message()}"

  defp early_reason("harklight_type_required"),
    do:
      "--type is required: use --type fyi for a message the person can acknowledge or --type request for choices or a reply"

  defp early_reason("harklight_type_invalid"),
    do: "--type must be fyi, request, or progress"

  defp early_reason("harklight_fyi_has_answer_controls"),
    do:
      "--type fyi offers only the Acknowledged checkmark; remove --choices-json and --reply, or send as --type request"

  defp early_reason("harklight_request_needs_answer_controls"),
    do:
      "--type request needs at least one choice or a reply: add --choices-json, --choice-groups-json or --reply, or send as --type fyi"

  defp early_reason("harklight_kind_invalid"),
    do: "--kind must be blocker or success, or left out"

  defp early_reason("harklight_importance_invalid"),
    do: "--importance must be one of low, normal, high, now"

  defp early_reason("harklight_stake_invalid"),
    do: "--stake must be non-empty text; remove it or provide non-empty text"

  defp early_reason("harklight_by_when_invalid"),
    do: "--by-when must be a valid RFC 3339 timestamp"

  defp early_reason("harklight_reply_invalid"),
    do: "--reply is a flag; omit it or include it without a value"

  defp early_reason("harklight_session_required"),
    do:
      "Tightbeam has no send record for this message, so it does not know its Harklight session. Run the command again with --session <handle>, the session the message was sent in, to pass it to Harklight anyway."

  defp early_reason("harklight_session_invalid"),
    do: "--session must be a Harklight session handle (a UUID)."

  defp early_reason("harklight_route_mismatch"),
    do:
      "This conversation uses a different Harklight account. Leave out --account to use its saved route."

  defp early_reason("harklight_session_mismatch"),
    do:
      "--session does not match the Harklight session Tightbeam recorded for this message; no operation was run. Remove --session or use the recorded one."

  defp early_reason("harklight_op_id_required"),
    do:
      "Tightbeam has no record of this message, so it does not know which Harklight operation to retry. Run the command again with --op-id <key>, the operation key of the unresolved Harklight operation."

  defp early_reason("harklight_operation_lookup_unavailable"),
    do: "Tightbeam could not check the saved operation ID. No operation was run."

  defp early_reason("harklight_op_id_invalid"),
    do: "--op-id must be a Harklight operation key (a UUID)."

  defp early_reason("harklight_op_id_mismatch"),
    do:
      "--op-id does not match any operation Tightbeam recorded for this message; no operation was run. Remove --op-id or use the recorded one."

  defp early_reason("harklight_account_owner_mismatch"),
    do: "This Harklight connection belongs to a different Tightbeam user."

  defp early_reason("harklight_account_unknown"),
    do:
      "That Harklight account is missing from TIGHTBEAM_HARKLIGHT_ACCOUNTS. Choose a configured name with --account or check TIGHTBEAM_HARKLIGHT_DEFAULT_ACCOUNT."

  defp early_reason("harklight_account_unavailable"),
    do:
      "Tightbeam could not read which Harklight account this conversation uses, so nothing was run."

  defp early_reason(code), do: "The command did not run: #{code}."

  defp origin!(db, call) do
    with {:ok, _session} <- origin_session(db, call), do: :ok
  end

  defp origin_session(db, call) do
    if is_binary(call[:session_key]) and call[:principal] == {:session, call.session_key} and
         call[:transport_session_key] == call.session_key do
      case Org.get(db, call.session_key) do
        %{state: "active"} = session -> {:ok, session}
        _ -> {:error, "harklight_origin_unavailable"}
      end
    else
      {:error, "harklight_origin_unavailable"}
    end
  end

  defp session_display_name(%{display_name: name}) when is_binary(name) do
    if String.trim(name) != "", do: name
  end

  defp session_display_name(_session), do: nil

  defp inputs(params) do
    allowed =
      ~w(
        harklight_session sender_id display_name title message_type message_kind importance ask stake by_when thread reply
        body choices choice_groups files answer_ui vendor_session_id supersedes decision_request_id filing_wake_id progress progress_stage progress_note
        progress_plan_json blocked next_update_due account mementos
      )a

    session = params[:harklight_session]
    sender = params[:sender_id]
    title = params[:title]
    progress = params[:progress]
    stage = params[:progress_stage]
    note = params[:progress_note]

    message_kind = params[:message_kind]
    importance = params[:importance]
    stake = params[:stake]
    by_when = params[:by_when]
    reply = params[:reply]
    body = params[:body]
    choices = params[:choices] || []
    choice_groups = params[:choice_groups]
    files = params[:files] || []
    answer_ui = params[:answer_ui]
    vendor = params[:vendor_session_id]
    supersedes = params[:supersedes] || []
    decision_request_id = params[:decision_request_id]

    supplied_type = params[:message_type]
    progress? = not is_nil(progress)

    # Ordinary Progress retains its legacy carrier and Chat route. New
    # combinations reach prepare with the caller's message fields.
    progress_passthrough =
      progress? and
        (choices != [] or not is_nil(choice_groups) or not is_nil(answer_ui) or
           supplied_type not in [nil, "fyi", "progress"] or
           message_kind not in [nil, "blocker", "success"])

    message_type =
      if progress? and supplied_type in [nil, "fyi"], do: "progress", else: supplied_type

    cond do
      not Enum.all?(Map.keys(params), &(&1 in allowed)) ->
        {:error, "invalid_harklight_send"}

      not (session == "new" or (is_binary(session) and Regex.match?(@uuid4, session))) ->
        {:error, "invalid_harklight_send"}

      not (is_binary(sender) and sender != "" and is_binary(title) and title != "") ->
        {:error, "invalid_harklight_send"}

      not (is_nil(body) or is_binary(body)) or not (is_nil(vendor) or is_binary(vendor)) ->
        {:error, "invalid_harklight_send"}

      not (is_list(choices) and Enum.all?(choices, &(is_binary(&1) and &1 != ""))) ->
        {:error, "invalid_harklight_send"}

      not (is_list(files) and Enum.all?(files, &(is_binary(&1) and &1 != ""))) ->
        {:error, "invalid_harklight_send"}

      not (is_nil(choice_groups) or is_list(choice_groups)) ->
        {:error, "invalid_harklight_send"}

      not (is_nil(answer_ui) or (is_binary(answer_ui) and answer_ui != "")) ->
        {:error, "harklight_answer_ui_invalid",
         "--answer-ui requires a non-empty path; provide a path or remove --answer-ui"}

      not (is_list(supersedes) and Enum.all?(supersedes, &is_binary/1)) ->
        {:error, "invalid_harklight_send"}

      not valid_mementos?(params) or not valid_progress_plan?(params) or
        not valid_blocked_reason?(params) or
        not text_or_nil?(params[:next_update_due]) or not text_or_nil?(params[:thread]) or
        not text_or_nil?(params[:display_name]) or not text_or_nil?(params[:ask]) ->
        {:error, "invalid_harklight_send"}

      not is_nil(params[:filing_wake_id]) and
          (is_nil(decision_request_id) or not is_binary(params[:filing_wake_id]) or
             not String.starts_with?(params[:filing_wake_id], "w_")) ->
        {:error, "harklight_filing_wake_invalid",
         "a filing wake requires a linked decision request"}

      not (is_nil(decision_request_id) or
               (is_binary(decision_request_id) and
                  Regex.match?(@decision_request_id, decision_request_id))) ->
        {:error, "invalid_harklight_send"}

      progress? and not valid_progress?(progress, stage, note) ->
        {:error, "invalid_harklight_progress"}

      is_nil(progress) and
          (message_type == "progress" or not is_nil(stage) or not is_nil(note) or
             not is_nil(params[:progress_plan_json]) or not is_nil(params[:blocked])) ->
        {:error, "invalid_harklight_progress"}

      is_nil(message_type) ->
        {:error, "harklight_type_required"}

      not (is_binary(message_type) and
               (progress? or message_type in ["fyi", "request", "progress"])) ->
        {:error, "harklight_type_invalid",
         "--type must be fyi, request, or progress; got #{inspect(message_type)}"}

      not progress? and not is_nil(answer_ui) and message_type != "request" ->
        {:error, "harklight_answer_ui_requires_request",
         "--answer-ui requires --type request; add --type request or remove --answer-ui"}

      not is_nil(answer_ui) and choices != [] and reply == true ->
        {:error, "harklight_answer_ui_has_answer_controls",
         "--answer-ui carries its own inputs: remove --choices-json and --reply, or drop --answer-ui and use --choices-json/--reply"}

      not is_nil(answer_ui) and choices != [] ->
        {:error, "harklight_answer_ui_has_answer_controls",
         "--answer-ui carries its own inputs: remove --choices-json, or drop --answer-ui and use --choices-json/--reply"}

      not is_nil(answer_ui) and reply == true ->
        {:error, "harklight_answer_ui_has_answer_controls",
         "--answer-ui carries its own inputs: remove --reply, or drop --answer-ui and use --choices-json/--reply"}

      not (is_nil(message_kind) or
               (is_binary(message_kind) and (progress? or message_kind in ["blocker", "success"]))) ->
        {:error, "harklight_kind_invalid",
         "--kind must be blocker or success, or left out; got #{inspect(message_kind)}"}

      not (is_nil(importance) or importance in ["low", "normal", "high", "now"]) ->
        {:error, "harklight_importance_invalid",
         "--importance must be one of low, normal, high, now; got #{inspect(importance)}"}

      not (is_nil(stake) or (is_binary(stake) and String.trim(stake) != "")) ->
        {:error, "harklight_stake_invalid",
         "--stake must be non-empty text; remove it or provide non-empty text"}

      not (is_nil(by_when) or valid_rfc3339?(by_when)) ->
        {:error, "harklight_by_when_invalid",
         "--by-when must be a valid RFC 3339 timestamp; got #{inspect(by_when)}"}

      not (is_nil(reply) or is_boolean(reply)) ->
        {:error, "harklight_reply_invalid"}

      message_type == "fyi" and (choices != [] or reply == true) ->
        {:error, "harklight_fyi_has_answer_controls"}

      not progress? and message_type == "request" and is_nil(answer_ui) and choices == [] and
        is_nil(choice_groups) and reply != true ->
        {:error, "harklight_request_needs_answer_controls"}

      true ->
        {:ok,
         %{
           session: session,
           sender: sender,
           display_name: params[:display_name],
           title: title,
           message_type: message_type,
           message_kind: message_kind,
           importance: importance,
           ask: params[:ask],
           stake: stake,
           by_when: by_when,
           thread: params[:thread],
           supplied_type: supplied_type,
           progress_passthrough: progress_passthrough,
           reply: (not progress? or progress_passthrough) and reply == true,
           progress_chat_requested: progress? and not progress_passthrough and reply == true,
           body: body,
           choices: choices,
           choice_groups: choice_groups,
           files: files,
           answer_ui: answer_ui,
           vendor: vendor,
           mementos: params[:mementos],
           supersedes: supersedes,
           progress: progress,
           progress_stage: stage,
           progress_note: note,
           progress_plan_json: params[:progress_plan_json],
           blocked: params[:blocked],
           next_update_due: params[:next_update_due],
           decision_request_id: decision_request_id
         }}
    end
  end

  defp valid_rfc3339?(value) when is_binary(value) do
    match?({:ok, _datetime, _offset}, DateTime.from_iso8601(value))
  end

  defp valid_rfc3339?(_value), do: false

  defp put_message_type(result, nil), do: result

  defp put_message_type(result, type) do
    Map.merge(result, %{message_type: type, message_type_label: type_label(type)})
  end

  defp request_type(%{"message" => %{"message_type" => "progress"}}), do: "progress"
  defp request_type(%{"message" => %{"message_type" => "fyi", "progress" => %{}}}), do: "progress"

  defp request_type(_), do: nil

  defp type_label("progress"), do: "Progress"
  defp type_label("fyi"), do: "FYI"
  defp type_label("request"), do: "Request"
  defp type_label(type), do: type

  # Choose the syntax before preparing the operation. An older Agent can
  # still deliver Progress using the established carrier.
  defp agent_message_type(%{progress_passthrough: true, supplied_type: type}, _runner), do: type

  defp agent_message_type(%{message_type: "progress"}, runner) do
    case runner.(HarklightAgent.capabilities_args()) do
      {output, 0} ->
        case JSON.decode(output) do
          {:ok, %{"cli_features" => %{"progress_kind" => true}}} ->
            "progress"

          {:ok, %{"cli_features" => %{"progress_kind" => false}}} ->
            "fyi"

          {:ok, %{"cli_features" => %{} = features}}
          when not is_map_key(features, "progress_kind") ->
            "fyi"

          {:ok, %{} = capabilities} when not is_map_key(capabilities, "cli_features") ->
            "fyi"

          {:ok, _} ->
            HarklightFailures.log_local_failure(
              "Agent capabilities probe",
              "unexpected response shape"
            )

            "fyi"

          {:error, error} ->
            HarklightFailures.log_local_failure(
              "Agent capabilities decoding",
              HarklightFailures.local_class(error)
            )

            "fyi"
        end

      {output, status} when is_binary(output) and is_integer(status) ->
        unless status == 2 and unsupported_local_capabilities?(output) do
          HarklightFailures.log_local_failure("Agent capabilities probe", "exit status #{status}")
        end

        "fyi"

      _ ->
        HarklightFailures.log_local_failure(
          "Agent capabilities probe",
          "unexpected command result"
        )

        "fyi"
    end
  rescue
    error ->
      HarklightFailures.log_local_failure(
        "Agent capabilities probe",
        HarklightFailures.local_class(error)
      )

      "fyi"
  end

  defp agent_message_type(%{message_type: type}, _runner), do: type

  defp unsupported_local_capabilities?(output) do
    case output |> String.trim_leading() |> String.split("\n", parts: 2) |> hd() do
      "unknown option --local" -> true
      "error: unexpected argument '--local' found" -> true
      "error: unrecognized subcommand 'capabilities'" -> true
      _ -> false
    end
  end

  defp resolve_supersedes(db, runner, input) do
    input.supersedes
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn id, {:ok, targets} ->
      record = HarklightLifecycle.lookup(db, id, {:account, input.account})

      case if(match?(%{sender_id: sender} when sender == input.sender, record),
             do: change_item_id(db, runner, record),
             else: {:ok, id}
           ) do
        {:ok, item_id} -> {:cont, {:ok, [[id, item_id] | targets]}}
        {:error, {:refused, "not_found"}} -> {:cont, {:ok, [[id, nil] | targets]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, targets} -> {:ok, Enum.reverse(targets)}
      error -> error
    end
  end

  defp server_supersedes(targets), do: for([_reference, id] <- targets, is_binary(id), do: id)

  defp prepared_request(
         %{
           "request_id" => op_id,
           "session_handle" => handle,
           "prepared" =>
             %{"sender" => sender, "session" => handle, "message" => message, "files" => files} =
               prepared
         },
         input,
         targets,
         op_id,
         journal_id
       )
       when is_map(message) and is_list(files) do
    if is_binary(handle) and Regex.match?(@uuid4, handle) and
         (input.session == "new" or handle == input.session) and sender == input.sender and
         (prepared["supersedes"] || []) == server_supersedes(targets) and
         (prepared["supersedes_local"] || []) == [] and
         Enum.map(files, & &1["name"]) == Enum.map(input.files, &Path.basename/1) and
         message["title"] == input.title and message["body"] == input.body and
         HarklightMessageView.message(message)["message_type"] == input.message_type and
         prepared_progress?(message, input) do
      request = %{
        "protocol" => 2,
        "op_id" => op_id,
        "journal_id" => journal_id,
        "session_handle" => handle,
        "vendor_session_id" => input.vendor,
        "prepared" => prepared,
        "supersedes_targets" => targets,
        "message" =>
          Map.merge(HarklightMessageView.message(message), %{
            "sender_id" => sender,
            "message_id" => op_id,
            "supersedes" => Enum.map(targets, &hd/1)
          })
      }

      request =
        put_unless_nil(
          request,
          "progress_chat_requested",
          if(input.progress_chat_requested, do: true)
        )

      # A retry executes the Agent's prepared send, which carries the due time;
      # the value as given is kept with the saved request.
      request =
        request
        |> put_unless_nil("progress_plan_json", input.progress_plan_json)
        |> put_unless_nil("blocked", input.blocked)
        |> put_unless_nil("next_update_due", input.next_update_due)

      {:ok, request, files}
    else
      {:error, "harklight_prepared_mismatch"}
    end
  end

  defp prepared_request(_, _, _, _, _), do: {:error, "harklight_prepared_mismatch"}

  defp prepared_progress?(message, %{progress: nil}), do: is_nil(message["progress"])

  defp prepared_progress?(message, input) do
    case message["progress"] do
      %{"percent" => percent, "stage" => stage} = progress ->
        percent == input.progress and stage == input.progress_stage and
          progress["note"] == input.progress_note

      _ ->
        false
    end
  end

  defp handle_available(db, call, session_arg, handle) do
    case DB.query(db, "SELECT sessionKey,host FROM harklight_wake_handles WHERE handle=?1", [
           handle
         ]) do
      {:ok, []} when session_arg == "new" ->
        :ok

      {:ok, [[session, host]]} when session_arg != "new" ->
        if session == call.session_key and host == Placement.local_host_name(),
          do: :ok,
          else: {:error, "harklight_origin_mismatch"}

      _ ->
        {:error, "harklight_origin_mismatch"}
    end
  end

  defp confirmed_result(
         %{
           "request_id" => op_id,
           "item_id" => item,
           "prepared" => metadata,
           "response" =>
             %{"message" => %{"item_id" => item, "session" => handle, "sender" => sender}} =
               response
         },
         request,
         op_id
       )
       when is_binary(item) and item != "" do
    if handle == request["session_handle"] and sender == request["message"]["sender_id"] and
         metadata == request["prepared"] do
      {:ok, item, JSON.encode!(response)}
    else
      {:error, "harklight_result_mismatch"}
    end
  end

  defp confirmed_result(_, _, _), do: {:error, "harklight_result_mismatch"}

  defp maybe_put_possible_contradictions(result, committed) do
    advisories = get_in(committed, ["response", "message", "advisories"]) || []

    case Enum.find(advisories, &(&1["advisory_type"] == "possible_contradictions")) do
      nil -> result
      advisory -> Map.put(result, :possible_contradictions, possible_contradictions(advisory))
    end
  end

  defp possible_contradictions(value) when is_map(value) do
    value
    |> Map.take(~w(status reason unchecked warning messages))
    |> Map.new(fn
      {"messages", messages} when is_list(messages) ->
        {"messages", Enum.map(messages, &possible_contradiction_message/1)}

      pair ->
        pair
    end)
  end

  defp possible_contradictions(value), do: value

  defp possible_contradiction_message(message) when is_map(message) do
    Map.new(message, fn
      {"sender_id", value} -> {"senderId", value}
      {"sender_name", value} -> {"senderName", value}
      {"message_id", value} -> {"messageId", value}
      pair -> pair
    end)
  end

  defp possible_contradiction_message(message), do: message

  defp bind(db, call, op_id, payload, result, request, item_id) do
    HarklightWakes.bind_send(
      db,
      call,
      op_id,
      payload,
      result,
      request["session_handle"],
      request["message"]["sender_id"],
      item_id
    )
  end

  @doc false
  def runner(opts), do: HarklightAgent.runner(opts, "harklight_cli_missing")

  @doc false
  def recover_action(runner, [command | _] = args, op_id, journal, target) do
    opts = [operations: [command], journal_id: journal, change: true, exact_refusal: true]
    retry = HarklightAgent.retry_args(op_id, journal)

    response =
      case invoke(runner, retry, "committed", op_id, opts) do
        {:error, "harklight_operation_absent", _, _} ->
          invoke(runner, args, "committed", op_id, opts)

        result ->
          result
      end

    case response do
      {:ok, %{"response" => response} = frame} ->
        if action_matches?(response, target, op_id),
          do: {:ok, frame},
          else:
            {:error, "harklight_result_mismatch", "Agent returned a different Harklight action.",
             "outcome_unknown"}

      {:ok, _frame} ->
        {:error, "harklight_result_mismatch", "Agent returned no confirmed Harklight action.",
         "outcome_unknown"}

      error ->
        error
    end
  end

  defp action_matches?(
         %{
           "entry" => %{
             "item_id" => item,
             "kind" => "reply",
             "author" => "origin",
             "in_reply_to" => entry,
             "text" => body
           }
         },
         {:reply, item, entry, body},
         _op_id
       ),
       do: true

  defp action_matches?(
         %{
           "message" => %{
             "item_id" => item,
             "terminal" => %{"state" => "answered", "at_ms" => at}
           },
           "entry" => %{
             "item_id" => item,
             "kind" => "result",
             "author" => "origin",
             "result" => %{"status" => status, "result_ref" => op_id}
           }
         },
         {:result, item, at, status},
         op_id
       ),
       do: true

  defp action_matches?(_response, _target, _op_id), do: false

  defp invoke(runner, args, expected, op_id, opts \\ []) do
    {output, status} = runner.(args)

    invoke_response(
      output,
      status,
      expected,
      op_id,
      Keyword.get(opts, :operations, operation_names(args)),
      opts[:journal_id],
      opts[:exact_refusal]
    )
  rescue
    error ->
      change? = Keyword.get(opts, :change, List.first(args) in ["revise", "retract"])

      reason =
        cond do
          expected == "prepared" ->
            "Harklight Agent could not complete during local preparation: #{Exception.message(error)}; the message was not sent."

          change? ->
            "Harklight Agent could not confirm the change: #{Exception.message(error)}"

          true ->
            "Harklight Agent could not complete: #{Exception.message(error)}"
        end

      {:error, "harklight_cli_failed", reason, if(change?, do: "outcome_unknown", else: "failed")}
  end

  defp result_frames(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case JSON.decode(line) do
        {:ok, %{"kind" => _} = frame} -> [frame]
        _ -> []
      end
    end)
  end

  defp invoke_response(output, status, expected, op_id, operations, journal_id, exact_refusal) do
    frames = result_frames(output)

    write_error =
      if expected == "committed",
        do: HarklightFailures.write_error(frames, status, op_id, operations)

    write_error ||
      interpret_response(
        frames,
        output,
        status,
        expected,
        op_id,
        operations,
        journal_id,
        exact_refusal
      )
  end

  defp interpret_response(
         frames,
         output,
         status,
         expected,
         op_id,
         operations,
         journal_id,
         exact_refusal
       ) do
    case frames do
      [%{"kind" => "committed", "operation" => operation, "op_id" => ^op_id} = frame]
      when expected == "committed" and status == 0 ->
        if operation in operations,
          do: {:ok, frame},
          else:
            {:error, "harklight_result_unconfirmed", "The returned operation did not match.",
             "outcome_unknown"}

      [%{"kind" => kind, "operation" => "send", "op_id" => ^op_id} = frame]
      when expected == "prepared" and kind in ["prepared", "committed"] and status == 0 ->
        {:ok, frame}

      [%{"kind" => "outcome_unknown", "op_id" => ^op_id} = frame] ->
        {:error, "harklight_outcome_unknown",
         frame_reason(frame, "Harklight did not confirm the outcome."), "outcome_unknown"}

      [%{"kind" => "operation_absent", "op_id" => ^op_id, "journal_id" => ^journal_id}]
      when status == 1 and is_binary(journal_id) ->
        {:error, "harklight_operation_absent",
         "The matching Agent journal confirms that the operation never started.", "failed"}

      [%{"kind" => "refused"} = frame] when status in [2, 5] ->
        operation_matches = frame["operation"] in operations

        key_matches =
          frame["op_id"] == op_id or (exact_refusal != true and is_nil(frame["op_id"]))

        if operation_matches and key_matches,
          do:
            {:error, frame["error"] || "harklight_refused", refused_reason(frame, output),
             "refused"},
          else:
            {:error, "harklight_result_unconfirmed", "The returned operation did not match.",
             "outcome_unknown"}

      [] when status in [2, 5] and exact_refusal != true ->
        {:error, "harklight_refused", String.trim(output), "refused"}

      _ ->
        {:error, "harklight_result_unconfirmed",
         "Harklight did not return a confirmed result: " <> String.trim(output),
         if(expected == "prepared", do: "failed", else: "outcome_unknown")}
    end
  end

  defp frame_reason(frame, fallback) do
    reason = frame["reason"] || fallback

    case frame["request_id"] do
      id when is_binary(id) and id != "" -> "#{reason} Harklight request ID: #{id}."
      _ -> reason
    end
  end

  # Current Agent builds describe a refusal in structured fields: the Server's
  # message, its reason code, the refused sender and the connection's granted
  # senders. Agent 0.2.13 prints the granted senders on a separate line instead.
  # Name everything that is present, so the sending agent sees what failed.
  defp refused_reason(%{"status" => status} = frame, output) when is_integer(status) do
    message = present(frame["message"]) || "Harklight refused the operation."

    detail =
      [
        {"HTTP", status},
        {"error", frame["error"]},
        {"reason", frame["reason"]},
        {"field", frame["field"]}
      ]
      |> Enum.filter(fn {_label, value} -> is_integer(value) or present(value) end)
      |> Enum.map_join(", ", fn {label, value} -> "#{label} #{value}" end)

    text = String.trim_trailing(message, ".") <> " (#{detail})." <> sender_detail(frame, output)

    case frame["request_id"] do
      id when is_binary(id) and id != "" -> "#{text} Harklight request ID: #{id}."
      _ -> text
    end
  end

  defp refused_reason(frame, _output), do: frame_reason(frame, "Harklight refused the operation.")

  defp sender_detail(frame, output) do
    sender = present(frame["sender_id"])

    granted =
      case frame["granted_senders"] do
        list when is_list(list) -> Enum.filter(list, &is_binary/1)
        _ -> granted_from_output(output)
      end

    used = if sender, do: " Sender ID used: #{sender}.", else: ""

    case granted do
      nil -> used
      [] -> used <> " " <> @granted_senders <> "(none)."
      ids -> used <> " " <> @granted_senders <> Enum.join(ids, ", ") <> "."
    end
  end

  defp granted_from_output(output) do
    case Regex.run(~r/Granted sender IDs: ([^\n]+)/, output) do
      [_, "(none)"] -> []
      [_, "(unavailable" <> _] -> nil
      [_, ids] -> ids |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
      nil -> nil
    end
  end

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  defp operation_names(args) do
    case hd(args) do
      "retry" -> ["send", "retry"]
      operation -> [operation]
    end
  end
end
