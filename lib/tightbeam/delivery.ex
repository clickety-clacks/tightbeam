defmodule Tightbeam.Delivery do
  @moduledoc "Resolves recipients and admits prompt delivery in the caller's transaction."

  alias Tightbeam.{DB, EventLog, Ledger, NoticeBatcher, NoticeTransition, WakeMessages, Wakes}
  require Logger

  @admission_adapter Application.compile_env!(:tightbeam, :delivery_admission_adapter)

  def delivery_target(_txn, session_key, nil), do: {session_key, nil, false}

  def delivery_target(txn, _session_key, %{target_role: role}) when is_binary(role) do
    case DB.Txn.q(txn, "SELECT boundSessionKey, ownerUserId FROM roles WHERE name = ?1", [role]) do
      [[bound, _owner]] when is_binary(bound) ->
        if active_session?(txn, bound), do: {bound, role, false}, else: nil

      [[nil, _owner]] ->
        nil

      [] ->
        nil
    end
  end

  def delivery_target(txn, session_key, _gate) do
    case DB.Txn.q(txn, "SELECT state FROM sessions WHERE sessionKey = ?1", [session_key]) do
      [["active"]] ->
        {session_key, nil, false}

      _ ->
        nil
    end
  end

  defp active_session?(_txn, nil), do: false

  defp active_session?(txn, session_key) do
    DB.Txn.q(txn, "SELECT state FROM sessions WHERE sessionKey = ?1", [session_key]) == [
      ["active"]
    ]
  end

  @doc "Delivery's DB-only core for callers already inside the DB owner transaction."
  @spec deliver_prompt_in_txn(DB.Txn.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:appended, String.t(), map(), keyword()}
          | {:staged, map()}
          | {:duplicate, map()}
          | {:conflict, map()}
          | :skipped
  def deliver_prompt_in_txn(%DB.Txn{} = txn, session_key, origin, prompt, opts \\ []) do
    case existing_wake_turn_in_txn(txn, opts[:wake_id]) do
      nil ->
        case NoticeBatcher.carrier_admission_in_txn(txn, opts[:wake_id]) do
          :ready -> deliver_resolved_prompt_in_txn(txn, session_key, origin, prompt, opts)
          :skipped -> :skipped
        end

      duplicate ->
        duplicate
    end
  end

  @doc false
  def deliver_waiting_human_post_in_txn(
        %DB.Txn{} = txn,
        session_key,
        origin,
        prompt,
        identity,
        opts \\ []
      )
      when is_map(identity) do
    opts =
      opts
      |> Keyword.put(:sender, origin)
      |> Keyword.put(:device_id, Map.fetch!(identity, "deviceId"))
      |> Keyword.put(:client_message_id, Map.fetch!(identity, "clientMessageId"))
      |> Keyword.put(:queued_human_post_delivery, true)

    deliver_prompt_in_txn(txn, session_key, origin, prompt, opts)
  end

  defp deliver_resolved_prompt_in_txn(txn, session_key, origin, prompt, opts) do
    deliver_prompt_once_in_txn(txn, session_key, origin, prompt, opts)
  end

  defp existing_wake_turn_in_txn(_txn, wake_id) when not is_binary(wake_id), do: nil

  defp existing_wake_turn_in_txn(txn, wake_id) do
    seq =
      case DB.Txn.q(txn, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [wake_id]) do
        [[seq]] when is_integer(seq) ->
          seq

        _ ->
          # Direct callers may use a transport dedupe token without scheduling
          # a wake. Its unique turn key remains the idempotency authority.
          case DB.Txn.q(txn, "SELECT seq FROM turns WHERE wakeId=?1", [wake_id]) do
            [[seq]] -> seq
            [] -> nil
          end
      end

    if is_integer(seq), do: {:duplicate, %{wake_id: wake_id, turn_seq: seq}}, else: nil
  end

  @doc false
  def decorate_delivery_prompt(prompt, sender) when is_binary(sender),
    do: "[from #{sender}]\n\n" <> prompt

  def decorate_delivery_prompt(prompt, _sender), do: prompt

  @doc false
  def decorate_human_prompt(prompt, nil), do: "[from You]\n\n" <> prompt

  def decorate_human_prompt(prompt, submitter) do
    name = submitter["displayName"] || "You"
    "[from #{name}]\n\n" <> prompt
  end

  defp deliver_prompt_once_in_txn(txn, session_key, origin, prompt, opts) do
    opts = delivery_attachments_in_txn(txn, opts)
    queued_human_post_delivery? = opts[:queued_human_post_delivery] == true

    stamped =
      if queued_human_post_delivery?,
        do: prompt,
        else:
          if(opts[:human_post],
            do: decorate_human_prompt(prompt, opts[:submitter]),
            else: decorate_delivery_prompt(prompt, opts[:sender])
          )

    case delivery_target(txn, session_key, opts[:target_gate]) do
      nil ->
        message_result =
          if queued_human_post_delivery? or not is_nil(opts[:target_gate]) do
            :new
          else
            prompt_identity_result(txn, session_key, stamped, prompt, opts)
          end

        case message_result do
          {:duplicate, _message} = duplicate ->
            duplicate

          {:conflict, _message} = conflict ->
            conflict

          :new ->
            record_undeliverable_in_txn(txn, session_key, origin, opts, "no_delivery_target")
            :skipped
        end

      {target, role_ref, role_fallback} when not is_nil(target) ->
        message_result =
          if queued_human_post_delivery? do
            # The staged source's own sidecar is the identity being materialized.
            # Its wake id and the message table's unique client identity guard
            # replay; querying the sidecar here would mistake the source itself
            # for an earlier post.
            :new
          else
            prompt_identity_result(txn, target, stamped, prompt, opts)
          end

        case message_result do
          {:duplicate, _message} = duplicate ->
            duplicate

          {:conflict, _message} = conflict ->
            conflict

          :new ->
            if Ledger.enqueueable_in_txn?(txn, target) do
              if not queued_human_post_delivery? and stage_for_queue?(txn, target, opts) do
                stage_prompt_in_txn(
                  txn,
                  target,
                  origin,
                  prompt,
                  opts,
                  role_ref || opts[:role_ref]
                )
              else
                append_and_enqueue_in_txn(
                  txn,
                  target,
                  role_ref,
                  role_fallback,
                  origin,
                  stamped,
                  prompt,
                  opts
                )
              end
            else
              # Ask before the echo: a message with no turn is history nobody can answer.
              refuse_undeliverable_turn(txn, target, origin, opts)
            end
        end
    end
  end

  defp prompt_identity_result(txn, target, stamped, prompt, opts) do
    @admission_adapter.prompt_message_result_in_txn(txn, %{
      session_key: target,
      role: "user",
      content: stamped,
      raw_content: prompt,
      device_id: opts[:device_id],
      client_message_id: opts[:client_message_id]
    })
  end

  defp stage_for_queue?(txn, target, opts) do
    not batch_carrier_wake?(txn, opts[:wake_id]) and
      NoticeBatcher.queued_sources_ready_for_delivery_in_txn?(
        txn,
        target,
        opts[:role_ref],
        opts[:wake_id]
      )
  end

  defp batch_carrier_wake?(_txn, wake_id) when not is_binary(wake_id), do: false

  defp batch_carrier_wake?(txn, wake_id) do
    DB.Txn.q(txn, "SELECT digest FROM wakes WHERE wakeId=?1", [wake_id]) == [[1]]
  end

  defp delivery_attachments_in_txn(txn, opts) do
    case opts[:wake_id] do
      wake_id when is_binary(wake_id) ->
        if batch_carrier_wake?(txn, wake_id) do
          Keyword.put(
            opts,
            :attachments,
            NoticeBatcher.delivery_attachments_in_txn(txn, wake_id)
          )
        else
          Keyword.put_new(
            opts,
            :attachments,
            NoticeBatcher.delivery_attachments_in_txn(txn, wake_id)
          )
        end

      _ ->
        opts
    end
  end

  defp stage_prompt_in_txn(txn, target, origin, prompt, opts, role_ref) do
    case existing_staged_source_in_txn(txn, target, prompt, opts[:wake_id]) do
      {:ok, wake} ->
        {:staged, wake}

      :none ->
        insert_staged_prompt_in_txn(txn, target, origin, prompt, opts, role_ref)
    end
  end

  defp existing_staged_source_in_txn(_txn, _target, _prompt, wake_id)
       when not is_binary(wake_id),
       do: :none

  defp existing_staged_source_in_txn(txn, target, prompt, wake_id) do
    case DB.Txn.q(
           txn,
           "SELECT wakeId,sessionKey,origin,#{WakeMessages.prompt_sql()},state,consumer,digest FROM wakes WHERE wakeId=?1",
           [wake_id]
         ) do
      [[^wake_id, ^target, _origin, raw_prompt, state, "prompt", 0]]
      when state in ["pending", "fired"] ->
        if prompt == raw_prompt or prompt == Wakes.delivery_prompt_in_txn(txn, wake_id) do
          case Wakes.prepare_prompt_source_for_batch_in_txn(txn, wake_id, target, prompt) do
            {:ok, wake} -> {:ok, wake}
            :not_found -> :none
          end
        else
          :none
        end

      _ ->
        :none
    end
  end

  defp staged_message_sha256(prompt) when is_binary(prompt),
    do: :crypto.hash(:sha256, prompt) |> Base.encode16(case: :lower)

  defp insert_staged_prompt_in_txn(txn, target, origin, prompt, opts, role_ref) do
    creator_session_key = opts[:creator_session_key] || staged_prompt_creator_in_txn(txn, origin)
    device_id = opts[:device_id]
    client_message_id = opts[:client_message_id]

    payload_sha256 =
      if is_binary(device_id) and device_id != "" and is_binary(client_message_id) and
           client_message_id != "",
         do: staged_message_sha256(prompt)

    wake_input = %{
      session_key: target,
      target_role: role_ref,
      origin: origin,
      creator_session_key: creator_session_key,
      prompt: prompt,
      due_at: System.system_time(:millisecond),
      class: opts[:class],
      assignment_id: opts[:assignment_id],
      work_item_id: opts[:job_ref],
      target_gate: staged_prompt_target_gate(opts[:target_gate]),
      replacement_assignment_id: opts[:replacement_assignment_id]
    }

    wake_input =
      case opts[:wake_id] do
        wake_id when is_binary(wake_id) -> Map.put(wake_input, :wake_id, wake_id)
        _ -> wake_input
      end

    wake = Wakes.schedule_in_txn(txn, wake_input)

    maybe_bounce_unresponsive_in_txn(txn, target, [wake.wake_id], origin, nil)

    NoticeBatcher.persist_source_attachments_in_txn(
      txn,
      wake.wake_id,
      Keyword.get(opts, :attachments, []) || []
    )

    if is_binary(origin) and String.starts_with?(origin, "user:") and is_binary(device_id) and
         device_id != "" and is_binary(client_message_id) and
         client_message_id != "" and is_binary(payload_sha256) do
      identity = %{
        "targetSessionKey" => target,
        "deviceId" => device_id,
        "clientMessageId" => client_message_id,
        "sourceWakeId" => wake.wake_id,
        "payloadSha256" => payload_sha256,
        "submitter" => opts[:submitter],
        "createdAt" => wake.created_at
      }

      NoticeBatcher.persist_source_client_in_txn(txn, wake.wake_id, identity)

      case @admission_adapter.append_in_txn(txn, %{
             session_key: target,
             role: "user",
             content: prompt,
             timestamp: wake.created_at,
             sender: origin,
             device_id: device_id,
             client_message_id: client_message_id,
             attachments: Keyword.get(opts, :attachments, []) || [],
             submitter: opts[:submitter]
           }) do
        {:appended, message} ->
          @admission_adapter.publish_message_in_txn(txn, target, message)

        {:duplicate, _message} ->
          :ok

        {:conflict, _message} ->
          raise DB.Error, message: "queued human post conflicts with an existing message"
      end
    end

    Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)
    {:staged, wake}
  end

  defp staged_prompt_creator_in_txn(_txn, "session:" <> session_key), do: session_key

  defp staged_prompt_creator_in_txn(txn, "agent:" <> role) do
    case Tightbeam.Origin.resolve_agent(txn, role) do
      {:ok, session_key, false} -> session_key
      _ -> nil
    end
  end

  defp staged_prompt_creator_in_txn(_txn, _origin), do: nil

  defp staged_prompt_target_gate(%{target_gate: target_gate}) when target_gate in [0, 1],
    do: target_gate

  defp staged_prompt_target_gate(_target_gate), do: 1

  defp append_and_enqueue_in_txn(
         txn,
         target,
         role_ref,
         role_fallback,
         origin,
         stamped,
         raw_prompt,
         opts
       ) do
    queued_human_post_delivery? = opts[:queued_human_post_delivery] == true

    human_source_messages =
      opts[:wake_id]
      |> case do
        wake_id when is_binary(wake_id) ->
          NoticeBatcher.carrier_human_posts_in_txn(txn, wake_id)

        _ ->
          []
      end
      |> Enum.map(fn source ->
        input = %{
          session_key: target,
          role: "user",
          content: source.content,
          timestamp: source.timestamp,
          sender: source.origin,
          device_id: source.device_id,
          client_message_id: source.client_message_id,
          attachments: source.attachments,
          submitter: source.submitter
        }

        case @admission_adapter.append_in_txn(txn, input) do
          {:appended, message} ->
            message

          {:duplicate, message} ->
            message

          {:conflict, message} ->
            raise DB.Error,
              message: "batched human post conflicts with existing message #{message.id}"
        end
      end)

    input = %{
      session_key: target,
      role: "user",
      content: if(opts[:human_post], do: raw_prompt, else: stamped),
      device_id: opts[:device_id],
      client_message_id: opts[:client_message_id],
      attachments: opts[:attachments] || [],
      sender: opts[:sender] || origin,
      submitter: opts[:submitter]
    }

    case @admission_adapter.append_in_txn(txn, input) do
      {:appended, message} ->
        enqueue_message_in_txn(
          txn,
          target,
          role_ref,
          role_fallback,
          origin,
          stamped,
          opts,
          message,
          human_source_messages
        )

      {:duplicate, message} when queued_human_post_delivery? ->
        enqueue_message_in_txn(
          txn,
          target,
          role_ref,
          role_fallback,
          origin,
          stamped,
          opts,
          message,
          human_source_messages
        )

      other ->
        other
    end
  end

  defp enqueue_message_in_txn(
         txn,
         target,
         role_ref,
         role_fallback,
         origin,
         stamped,
         opts,
         message,
         human_source_messages
       ) do
    {assignment_id, job_ref} = turn_attribution(txn, opts)

    turn_attrs = %{
      session_key: target,
      message_id: message.id,
      wake_id: opts[:wake_id],
      origin: origin,
      prompt: stamped,
      role_ref: role_ref || opts[:role_ref],
      role_fallback: role_fallback || opts[:role_fallback] || false,
      assignment_id: assignment_id,
      job_ref: job_ref,
      request_ref: opts[:request_ref]
    }

    turn_attrs =
      if is_binary(opts[:wake_id]) do
        case NoticeBatcher.carrier_turn_metadata_in_txn(txn, opts[:wake_id]) do
          %{
            chat_message_format: chat_message_format,
            member_count: count,
            human_member_count: human_count
          } ->
            turn_attrs
            |> Map.put(:trigger_source, "batch")
            |> Map.put(:batch_member_count, count)
            |> Map.put(
              :is_batch_carrier,
              chat_message_format == "member-rows-v1" and
                human_count == length(human_source_messages)
            )

          nil ->
            turn_attrs
        end
      else
        turn_attrs
      end

    turn_attrs = Map.put(turn_attrs, :direct_device_post, opts[:direct_device_post] == true)

    enqueued = Ledger.enqueue_in_txn(txn, turn_attrs)

    case enqueued do
      {:ok, seq} ->
        source_ids =
          case opts[:wake_id] do
            wake_id when is_binary(wake_id) ->
              case NoticeBatcher.carrier_source_ids_in_txn(txn, wake_id) do
                [] -> [wake_id]
                ids -> ids
              end

            _ ->
              []
          end

        maybe_bounce_unresponsive_in_txn(txn, target, source_ids, origin, message.id)

        if is_binary(opts[:wake_id]) do
          source_ids = NoticeBatcher.carrier_source_ids_in_txn(txn, opts[:wake_id])
          source_ids = if source_ids == [], do: [opts[:wake_id]], else: source_ids

          Enum.each(source_ids, fn source_id ->
            NoticeTransition.apply_in_txn(txn, :record_delivery, [source_id, seq])

            @admission_adapter.sync_attempt_turn_in_txn(txn, source_id)
          end)
        end

        fire_wake_in_txn(txn, opts)

        Enum.each(human_source_messages, fn source_message ->
          @admission_adapter.publish_message_in_txn(txn, target, source_message)
        end)

        @admission_adapter.publish_message_in_txn(txn, target, message)

        {:appended, target, message, opts}

      # The ledger is the single writer and refuses on its own authority, so
      # this stays reachable for any future caller even though the check
      # above already declined this one in the same transaction.
      {:error, :no_session} ->
        refuse_undeliverable_turn(txn, target, origin, opts)
    end
  end

  defp maybe_bounce_unresponsive_in_txn(txn, target, source_ids, origin, message_id) do
    case @admission_adapter.unresponsive_reason_in_txn(txn, target) do
      nil -> :ok
      reason -> bounce_unresponsive_in_txn(txn, target, source_ids, origin, message_id, reason)
    end
  end

  @doc false
  def bounce_unresponsive_in_txn(txn, target, source_ids, origin, message_id, reason) do
    keys = if source_ids == [], do: [message_id], else: source_ids

    Enum.each(keys, fn key ->
      {creator, source_origin} =
        case DB.Txn.q(txn, "SELECT creatorSessionKey,origin FROM wakes WHERE wakeId=?1", [key]) do
          [[creator, source_origin]] -> {creator, source_origin}
          _ -> {nil, origin}
        end

      sender = bounce_sender(creator, source_origin)
      bounce_id = "w_unresponsive_" <> (:crypto.hash(:sha256, key) |> Base.encode16(case: :lower))

      if is_binary(sender) and
           DB.Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1", [bounce_id]) == [] do
        Wakes.schedule_in_txn(txn, %{
          wake_id: bounce_id,
          session_key: sender,
          origin: "process:tightbeam",
          prompt:
            "Message #{key} to #{target} has not been read yet because #{reason}. " <>
              "The original message remains queued.",
          due_at: System.system_time(:millisecond),
          target_gate: 1
        })
      end
    end)

    :ok
  end

  defp bounce_sender(_creator, "process:" <> _), do: nil
  defp bounce_sender(creator, _origin) when is_binary(creator), do: creator
  defp bounce_sender(nil, "user:" <> user), do: @admission_adapter.personal_session_key(user)
  defp bounce_sender(nil, "session:" <> session), do: session
  defp bounce_sender(_, _), do: nil

  # The wake is still CONSUMED — leaving it pending would redeliver the same
  # undeliverable notice every tick — and the loss is named rather than left as
  # a queued row nobody can claim.
  defp refuse_undeliverable_turn(txn, target, origin, opts) do
    fire_wake_in_txn(txn, opts)

    Logger.error(
      "refusing a turn addressed to #{target}: no session row exists for that key " <>
        "(origin=#{origin} wake=#{opts[:wake_id] || "none"} sender=#{opts[:sender] || "none"})"
    )

    record_undeliverable_in_txn(txn, target, origin, opts, "no_session_row")
    :skipped
  end

  # `:skipped` is shared with deliberate non-delivery (a canceled controller, a
  # withdrawn remedy), so the failure's own cause is kept as a durable event.
  defp record_undeliverable_in_txn(txn, target, origin, opts, reason) do
    :ok =
      EventLog.lifecycle_in_txn(
        txn,
        "turn_undeliverable",
        opts[:wake_id] || target || "none",
        "reason=#{reason} target=#{target || "none"} origin=#{origin} " <>
          "sender=#{opts[:sender] || "none"}"
      )
  end

  defp fire_wake_in_txn(txn, opts) do
    if opts[:fire_wake_in_txn] == true and is_binary(opts[:wake_id]) do
      NoticeTransition.apply_in_txn(txn, :mark_fired, [
        opts[:wake_id],
        System.system_time(:millisecond)
      ])

      if DB.Txn.changes(txn) == 1,
        do: Wakes.publish_change_in_txn(txn, "wake.fired", opts[:wake_id])
    end
  end

  defp turn_attribution(txn, opts) do
    case {opts[:assignment_id], opts[:job_ref]} do
      {assignment_id, job_ref} when is_binary(assignment_id) ->
        {assignment_id, job_ref}

      {nil, nil} ->
        case opts[:wake_id] do
          wake_id when is_binary(wake_id) -> wake_attribution(txn, wake_id)
          nil -> {nil, nil}
        end

      attribution ->
        attribution
    end
  end

  # A wake-delivered turn inherits its wake's carriers — the same rule every
  # other carrier follows. This is what CLOSES v1's prod-turn exclusion ("no
  # durable carrier"): supervision now stamps wakes.assignmentId, so the prod
  # turn is attributable, and jobRef follows from the assignment. A bracket wake
  # has no assignment and keeps resolving its jobRef from the work item.
  defp wake_attribution(txn, wake_id) do
    assignment_id =
      case DB.Txn.q(txn, "SELECT assignmentId FROM wakes WHERE wakeId = ?1", [wake_id]) do
        [[assignment_id]] -> assignment_id
        [] -> nil
      end

    cond do
      is_binary(assignment_id) ->
        case DB.Txn.q(txn, "SELECT workItemId FROM assignments WHERE id = ?1", [assignment_id]) do
          [[job_ref]] -> {assignment_id, job_ref}
          [] -> {assignment_id, nil}
        end

      true ->
        case DB.Txn.q(txn, "SELECT id FROM work_items WHERE routingWakeId = ?1", [wake_id]) do
          [[job_ref]] -> {nil, job_ref}
          [] -> {nil, nil}
        end
    end
  end
end
