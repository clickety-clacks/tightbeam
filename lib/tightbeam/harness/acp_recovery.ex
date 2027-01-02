defmodule Tightbeam.Harness.AcpRecovery do
  @moduledoc false

  alias Tightbeam.{ErrorDiagnostic, Model, Placement}
  alias Tightbeam.Acp.Adapter
  alias Tightbeam.Harness.Support

  @prompt ~s(Reply with exactly {"ok":true}.)

  # Use the adapter's ordinary home projection, preflight, launch and canonical
  # model selection. The conversation and workspace belong only to this check.
  def check(module, %{recovery_context: context} = target, _home, model, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    route = context.route
    workspace = Path.join(target.host_config.base_dir, "work/recovery-#{Tightbeam.Id.uuid4()}")
    config = %{
      base_dir: context.base_dir,
      db: context.db,
      cwd: workspace,
      cli_bin: target.cli_bin,
      default_model: Model.parse_ref(model),
      provider_accounts_enabled: Tightbeam.ProviderAccounts.enabled?()
    }

    key = {module.id(), route["sharedAccount"], route["host"]}

    with {:ok, opts} <- Placement.adapter_opts(config, key) do
      Placement.ensure_workdir(target.host_config, workspace, "", base_dir: context.base_dir, sh: target.sh)

      try do
        # No wiring-check turn, credentials event handler or ordinary admission
        # side effects: this check's result goes through the recovery scheduler.
        opts =
          opts
          |> Keyword.drop([:probe_cwd, :probe_model, :on_auth_event, :on_subagent_event])
          |> Keyword.put(:session_policy, :native)
          |> Keyword.put(:stderr_path, "/dev/null")

        converse(opts, workspace, Model.parse_ref(model), deadline)
      after
        script = "rm -rf -- " <> Support.shell_quote(workspace)
        target.sh.(Support.catalog_probe_argv(target.host_config.ssh, script))
      end
    else
      {:error, reason} -> {:uncheckable, describe(reason)}
    end
  catch
    :exit, _reason -> {:inconclusive, "the recovery adapter exited or timed out"}
  end

  defp converse(opts, workspace, model, deadline) do
    case Adapter.start_link(opts) do
      {:ok, adapter} ->
        try do
          with {:ok, sid} <- Adapter.new_compactor_session(adapter, model, workspace, "", deadline) do
            try do
              case remaining(deadline) do
                0 -> {:inconclusive, "recovery check timed out before the route request"}
                timeout -> outcome(Adapter.prompt(adapter, sid, @prompt, timeout: timeout, cancel_grace: 0))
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

      {:error, reason} -> {:inconclusive, describe(reason)}
    end
  end

  @doc false
  def outcome({:ok, %{stop_reason: "end_turn", text: text}}) when is_binary(text) do
    if JSON.decode(String.trim(text)) == {:ok, %{"ok" => true}},
      do: {:succeeded, nil},
      else: {:inconclusive, "the recovery reply was not the requested answer"}
  end

  def outcome({:ok, _reply}), do: {:inconclusive, "the recovery request did not complete normally"}
  def outcome({:error, reason}) when reason in [:timeout, :closed, :transport_closed],
    do: {:inconclusive, describe(reason)}

  def outcome({:error, reason}), do: {:failed, describe(reason)}

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
  defp describe(reason), do: reason |> inspect() |> ErrorDiagnostic.redact_text() |> String.slice(0, 512)
end
