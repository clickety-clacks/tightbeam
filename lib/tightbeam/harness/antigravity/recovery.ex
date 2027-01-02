defmodule Tightbeam.Harness.Antigravity.Recovery do
  @moduledoc false

  # Antigravity's recovery check: one small request to the held model with the
  # held login. It runs from a private home made the way a sandboxed session's
  # is (`Sandbox.reset_home/4`: the login's sign-in and settings copied in,
  # nothing copied back), so the check's conversation never reaches the login's
  # conversation store and a token agy refreshes during the check cannot be
  # saved over a newer sign-in. The home is removed afterwards. The check uses
  # the same `agy acp` launch as the model-list read, refuses every permission
  # request so no tool runs, and closes its conversation.

  alias Tightbeam.Acp.Conn
  alias Tightbeam.{ErrorDiagnostic, Sandbox}
  alias Tightbeam.Harness.Antigravity
  alias Tightbeam.Harness.Antigravity.Catalog

  @prompt ~s(Reply with exactly {"ok":true}.)
  @step_timeout 15_000
  @close_timeout 5_000

  @doc false
  def check(target, home, model, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    owner = "recovery-check:" <> Tightbeam.Id.uuid4()

    try do
      case private_home(target, home, owner) do
        {:ok, private} -> launch(target, private, model, deadline)
        {:error, reason} -> {:inconclusive, reason}
      end
    after
      Sandbox.discard(target, owner)
    end
  catch
    :exit, reason ->
      {:inconclusive, "the Antigravity adapter exited (#{reason_class(reason)})"}
  end

  defp private_home(target, home, owner) do
    {:ok, Sandbox.reset_home(target, Antigravity, home, owner)}
  rescue
    error in RuntimeError ->
      {:error, "the private recovery home could not be made: #{Exception.message(error)}"}
  end

  defp launch(target, home, model, deadline) do
    case Antigravity.prepare_launch(target, home, []) do
      {:ok, launch} ->
        config = launch[:antigravity_cli]
        workspace = Path.join(config.home, "catalog-recovery-#{Tightbeam.Id.uuid4()}")

        case Catalog.workspace(config, workspace, "catalog_create") do
          :ok -> converse(launch[:cmd], workspace, model, deadline)
          _error -> {:inconclusive, "the recovery workspace could not be created"}
        end

      {:error, %{message: message}} ->
        {:uncheckable, message}

      {:error, reason} ->
        {:uncheckable, inspect(reason)}
    end
  end

  # Started unlinked, so a connection that dies ends only this check, as a
  # result. It is stopped when the check ends.
  defp converse(cmd, workspace, model, deadline) do
    case GenServer.start(Conn, cmd: cmd, callback_policy: :refuse_unhandled, subscriber: self()) do
      {:ok, conn} ->
        try do
          probe(conn, workspace, model, deadline)
        after
          stop(conn)
        end

      {:error, reason} ->
        {:inconclusive, "the Antigravity adapter did not start (#{reason_class(reason)})"}
    end
  end

  defp stop(conn) do
    Conn.close(conn)
    GenServer.stop(conn, :normal, @close_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc false
  # `conn` must deliver its notifications to the calling process.
  def probe(conn, cwd, model, deadline) do
    with {:initialize, {:ok, initialized}} <-
           {:initialize, Conn.initialize(conn, timeout: step(deadline))},
         {:test_provider_sign_in, :ok} <-
           {:test_provider_sign_in,
            Antigravity.test_provider_sign_in(conn, timeout: step(deadline))},
         {:close_capability, {:ok, %{close: true}}} <-
           {:close_capability, Antigravity.capabilities(initialized)},
         {:session_new, {:ok, %{"sessionId" => sid} = session}} when is_binary(sid) <-
           {:session_new,
            Conn.request(conn, "session/new", %{cwd: cwd, mcpServers: []},
              timeout: step(deadline)
            )} do
      try do
        with :ok <- select_model(conn, sid, session, model, deadline) do
          prompt(conn, sid, model, deadline)
        end
      after
        Conn.request(conn, "session/close", %{sessionId: sid}, timeout: @close_timeout)
      end
    else
      {:close_capability, _} ->
        {:uncheckable, "this Antigravity CLI cannot close a conversation"}

      # ACP reserves -32000 for authentication required; agy also uses it for
      # an exhausted quota.
      {:session_new, {:error, %{"code" => -32_000} = error}} ->
        if quota?(error),
          do: {:failed, describe(error)},
          else: {:failed, "the Antigravity sign-in needs renewal"}

      {step, {:error, reason}} ->
        {:inconclusive, "#{step} failed: #{describe(reason)}"}

      {step, _other} ->
        {:inconclusive, "#{step} failed"}
    end
  end

  # The held model, exactly as a session applies it. A model the login does
  # not offer cannot be checked.
  defp select_model(conn, sid, session, model, deadline) do
    options = model_option(session)

    cond do
      options && options["currentValue"] == model ->
        :ok

      options && model in offered(options) ->
        case Conn.request(
               conn,
               "session/set_config_option",
               %{sessionId: sid, configId: "model", value: model},
               timeout: step(deadline)
             ) do
          {:ok, result} -> confirm_model(sid, result, model)
          {:error, %{"code" => -32_602}} -> {:uncheckable, not_offered(model)}
          {:error, reason} -> {:inconclusive, "model selection failed: #{describe(reason)}"}
        end

      true ->
        {:uncheckable, not_offered(model)}
    end
  end

  # The selection counts only when Antigravity reads back the held model as the
  # current one: in the reply's configOptions, as a session reads it, or, since
  # ACP leaves those optional in the reply, in the config_option_update the
  # agent sent before it. No readback leaves the hold; another model cannot be
  # checked.
  defp confirm_model(sid, result, model) do
    case current_model(model_option(result)) || reported_model(sid) do
      ^model ->
        :ok

      nil ->
        {:inconclusive, "Antigravity did not confirm #{model} as the selected model"}

      other ->
        {:uncheckable, "Antigravity selected #{other}, not #{model}"}
    end
  end

  defp current_model(%{"currentValue" => value}) when is_binary(value), do: value
  defp current_model(_option), do: nil

  # The latest model a config_option_update already delivered here reports.
  defp reported_model(sid, reported \\ nil) do
    receive do
      {:acp_notification, "session/update",
       %{
         "sessionId" => ^sid,
         "update" => %{"sessionUpdate" => "config_option_update"} = update
       }} ->
        reported_model(sid, current_model(model_option(update)) || reported)
    after
      0 -> reported
    end
  end

  defp not_offered(model), do: "the held login does not offer #{model}"

  defp model_option(%{"configOptions" => options}) when is_list(options),
    do: Enum.find(options, &((&1["id"] || &1["configId"]) == "model"))

  defp model_option(_session), do: nil

  defp offered(%{"options" => values}) when is_list(values) do
    for value <- values,
        id = if(is_map(value), do: value["value"], else: value),
        is_binary(id),
        do: id
  end

  defp offered(_option), do: []

  defp prompt(conn, sid, model, deadline) do
    case remaining(deadline) do
      timeout when timeout > 0 ->
        # Judge only what the request itself brings: updates from before it,
        # such as the conversation announcing its settings, are discarded.
        _earlier = updates(sid)

        result =
          Conn.request(
            conn,
            "session/prompt",
            %{sessionId: sid, prompt: [%{type: "text", text: @prompt}]},
            timeout: timeout
          )

        updates = updates(sid)

        # A model change reported during the request means the answer may not
        # have come from the held model.
        case model_changes(updates) -- [model] do
          [] -> outcome(result, updates)
          [other | _] -> {:inconclusive, "Antigravity switched to #{other} during the request"}
        end

      _ ->
        {:inconclusive, "recovery check timed out before the route request"}
    end
  end

  defp model_changes(updates) do
    for %{"sessionUpdate" => "config_option_update"} = update <- updates,
        value = current_model(model_option(update)),
        is_binary(value),
        uniq: true,
        do: value
  end

  # The updates the adapter sent this process before its reply.
  defp updates(sid, acc \\ []) do
    receive do
      {:acp_notification, "session/update", %{"sessionId" => ^sid, "update" => update}}
      when is_map(update) ->
        updates(sid, [update | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @doc false
  # Only an ordinary reply to the request counts as room. Antigravity reports an
  # exhausted quota as an ordinary reply, so any quota notice in it is a failure.
  def outcome({:ok, %{"stopReason" => "end_turn"}}, updates) do
    {messages, non_text_work?} = messages(updates)
    text = messages |> Enum.map_join("\n", & &1.text) |> String.trim()

    reply = %{stop_reason: "end_turn", messages: messages, non_text_work?: non_text_work?}

    cond do
      quota?(text) ->
        {:failed, text}

      match?({:error, _}, Antigravity.prompt_result_error(reply)) ->
        {:failed, text}

      non_text_work? ->
        {:inconclusive, "the recovery reply did more than answer"}

      ok_reply?(text) ->
        {:succeeded, nil}

      true ->
        {:inconclusive, "the recovery reply was not the requested answer"}
    end
  end

  def outcome({:ok, %{"stopReason" => reason}}, _updates),
    do: {:inconclusive, "the recovery request stopped (#{inspect(reason)})"}

  def outcome({:ok, _reply}, _updates),
    do: {:inconclusive, "the recovery request gave no stop reason"}

  def outcome({:error, %{"message" => message} = error}, _updates) when is_binary(message),
    do: {:failed, if(quota?(error), do: message, else: describe(error))}

  def outcome({:error, reason}, _updates) when reason in [:timeout, :closed],
    do:
      {:inconclusive,
       "the recovery request #{if reason == :timeout, do: "timed out", else: "was cut off"}"}

  def outcome({:error, reason}, _updates), do: {:inconclusive, describe(reason)}

  defp quota?(evidence) do
    match?(
      %{class: "rate-limit-dead"},
      Antigravity.failure_evidence(evidence, %{observed_at: System.system_time(:millisecond)})
    )
  end

  # Assistant text grouped by ACP messageId, as a session groups it.
  defp messages(updates) do
    {groups, non_text?} =
      Enum.reduce(updates, {[], false}, fn
        %{"sessionUpdate" => "agent_message_chunk", "content" => %{"type" => "text", "text" => t}} =
            update,
        {groups, non_text?}
        when is_binary(t) ->
          {add_chunk(groups, update["messageId"], t), non_text?}

        %{"sessionUpdate" => "agent_message_chunk"}, {groups, _non_text?} ->
          {groups, true}

        %{"sessionUpdate" => kind}, {groups, _non_text?}
        when kind in ["tool_call", "tool_call_update"] ->
          {groups, true}

        _update, acc ->
          acc
      end)

    messages =
      case groups do
        [] ->
          [%{text: ""}]

        groups ->
          groups
          |> Enum.reverse()
          |> Enum.map(&%{text: &1.chunks |> Enum.reverse() |> Enum.join()})
      end

    {messages, non_text?}
  end

  defp add_chunk(groups, id, text) when is_binary(id) and id != "" do
    case Enum.find_index(groups, &(&1.id == id)) do
      nil -> [%{id: id, chunks: [text]} | groups]
      index -> List.update_at(groups, index, &%{&1 | chunks: [text | &1.chunks]})
    end
  end

  defp add_chunk([%{id: nil} = group | rest], _id, text),
    do: [%{group | chunks: [text | group.chunks]} | rest]

  defp add_chunk(groups, _id, text), do: [%{id: nil, chunks: [text]} | groups]

  defp ok_reply?(text) do
    text =
      text
      |> String.replace(~r/\A```(?:json)?\s*/, "")
      |> String.replace(~r/\s*```\z/, "")

    JSON.decode(text) == {:ok, %{"ok" => true}}
  end

  defp step(deadline), do: max(min(remaining(deadline), @step_timeout), 1)

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp describe(%{"message" => message}) when is_binary(message), do: message
  defp describe(reason), do: reason |> inspect() |> ErrorDiagnostic.redact_text()

  defp reason_class(reason) when is_atom(reason), do: reason
  defp reason_class({tag, _detail}) when is_atom(tag), do: tag
  defp reason_class(_reason), do: :unclassified
end
