defmodule Tightbeam.Harness.AcpRecovery do
  @moduledoc false

  alias Tightbeam.{ErrorDiagnostic, HarnessProcess, Model, Placement}
  alias Tightbeam.Acp.Adapter
  alias Tightbeam.Harness.Support

  @prompt ~s(Reply with exactly {"ok":true}.)

  # Use the adapter's ordinary home projection, preflight, launch and canonical
  # model selection. The conversation and workspace belong only to this check.
  def check(module, %{recovery_context: context} = target, _home, model, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    route = context.route
    workspace = Path.join(target.host_config.base_dir, "work/recovery-#{Tightbeam.Id.uuid4()}")
    key = {module.id(), route["sharedAccount"], route["host"]}
    process_key = HarnessProcess.recovery_key(key)

    result =
      try do
        bounded(timeout_ms, fn ->
          config = %{
            base_dir: context.base_dir,
            db: context.db,
            cwd: workspace,
            cli_bin: target.cli_bin,
            default_model: Model.parse_ref(model),
            provider_accounts_enabled: target.accounts[:provider_accounts_enabled] || false
          }

          with {:ok, opts} <- Placement.adapter_opts(config, key) do
            Placement.ensure_workdir(target.host_config, workspace, "",
              base_dir: context.base_dir,
              sh: target.sh
            )

            if module == Tightbeam.Harness.Cursor,
              do: Tightbeam.Harness.Cursor.prepare_recovery_workspace!(workspace)

            # The recovery conversation refuses permission callbacks. Its result
            # goes through the recovery scheduler, not ordinary admission hooks.
            opts =
              opts
              |> Keyword.drop([:probe_cwd, :probe_model, :on_auth_event, :on_subagent_event])
              |> Keyword.put(:session_policy, :native)
              |> Keyword.put(:stderr_path, "/dev/null")
              |> Keyword.put(:db, context.db)
              |> HarnessProcess.prepare_recovery_launch(context.db, process_key, route, deadline)

            converse(opts, workspace, Model.parse_ref(model), deadline)
          else
            {:error, reason} -> {:uncheckable, describe(reason)}
          end
        end)
      rescue
        error -> {:inconclusive, setup_error(error)}
      end

    cleanup = HarnessProcess.reconcile_key(context.db, process_key)
    script = "rm -rf -- " <> Support.shell_quote(workspace)

    removed =
      Support.bounded_run(
        target.sh,
        Support.catalog_probe_argv(target.host_config.ssh, script),
        5_000
      )

    if cleanup in [:ok, :already_resolved] and match?({:ok, {_, 0}}, removed),
      do: result,
      else: {:inconclusive, "the recovery process or workspace cleanup was not confirmed"}
  end

  # Placement, adapter boot and protocol work share one budget. Monitoring
  # rather than linking lets a failed adapter retain the hold. Killing the
  # worker also tears down its linked adapter and connection on timeout.
  defp bounded(timeout_ms, fun) do
    caller = self()
    token = make_ref()

    {worker, monitor} =
      spawn_monitor(fn ->
        result =
          try do
            fun.()
          rescue
            error -> {:inconclusive, setup_error(error)}
          catch
            :exit, _reason -> {:inconclusive, "the recovery adapter exited"}
          end

        send(caller, {token, result})
      end)

    receive do
      {^token, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:inconclusive, "the recovery adapter exited"}
    after
      timeout_ms ->
        Process.exit(worker, :kill)
        Process.demonitor(monitor, [:flush])
        {:inconclusive, "the recovery check timed out"}
    end
  end

  defp converse(opts, workspace, model, deadline) do
    case Adapter.start_link(opts) do
      {:ok, adapter} ->
        try do
          with {:ok, sid} <-
                 Adapter.new_compactor_session(adapter, model, workspace, "", deadline) do
            try do
              case remaining(deadline) do
                0 ->
                  {:inconclusive, "recovery check timed out before the route request"}

                timeout ->
                  outcome(
                    Adapter.prompt(adapter, sid, @prompt, timeout: timeout, cancel_grace: 0)
                  )
              end
            after
              Adapter.close_session(adapter, sid, request_timeout: max(remaining(deadline), 1))
            end
          else
            {:error, reason} -> {:inconclusive, describe(reason)}
          end
        after
          Adapter.request_close(adapter)
        end

      {:error, reason} ->
        {:inconclusive, describe(reason)}
    end
  end

  @doc false
  def outcome({:ok, %{stop_reason: "end_turn", text: text}}) when is_binary(text) do
    if JSON.decode(String.trim(text)) == {:ok, %{"ok" => true}},
      do: {:succeeded, nil},
      else: {:inconclusive, "the recovery reply was not the requested answer"}
  end

  def outcome({:ok, _reply}),
    do: {:inconclusive, "the recovery request did not complete normally"}

  def outcome({:error, reason}) when reason in [:timeout, :closed, :transport_closed],
    do: {:inconclusive, describe(reason)}

  def outcome({:error, reason}), do: {:failed, describe(reason)}

  defp setup_error(%KeyError{key: key}) when is_atom(key),
    do: "recovery setup failed: missing #{key}"

  defp setup_error(error), do: "recovery setup failed: #{inspect(error.__struct__)}"

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp describe(reason),
    do: reason |> inspect() |> ErrorDiagnostic.redact_text() |> String.slice(0, 512)
end
