defmodule Tightbeam.Harness.Antigravity.Catalog do
  @moduledoc false

  require Logger

  alias Tightbeam.Acp.{Adapter, Conn}
  alias Tightbeam.Harness.Antigravity
  alias Tightbeam.Harness.Antigravity.Target
  alias Tightbeam.Harness.Support

  @timeout 5_000

  def fetch(target) do
    with {:ok, launch} <- Antigravity.prepare_launch(target, sign_in_home(target), []),
         config <- launch[:antigravity_cli],
         workspace <- Path.join(config.home, "catalog-#{Tightbeam.Id.uuid4()}"),
         :ok <- catalog_workspace(config, workspace, "catalog_create") do
      try do
        case Conn.start_link(cmd: launch[:cmd], callback_policy: :refuse_unhandled) do
          {:ok, conn} ->
            try do
              probe(conn, workspace)
            after
              Conn.close(conn)
            end

          {:error, reason} ->
            Logger.warning("Antigravity catalog adapter did not start (#{reason_class(reason)})")
            unavailable(:adapter_start_failed)
        end
      after
        catalog_workspace(config, workspace, "catalog_remove")
      end
    else
      {:error, %{code: _}} = refusal -> refusal
      _ -> unavailable(:catalog_workspace_failed)
    end
  catch
    :exit, reason ->
      Logger.warning("Antigravity catalog adapter exited (#{reason_class(reason)})")
      unavailable(:adapter_exited)
  end

  # The added account the check names, else the shared login. Either can live in
  # a login home; a shared login without one launches from the native home.
  defp sign_in_home(target) do
    target
    |> Map.put_new(:sign_in, %{"slot" => "shared"})
    |> Support.sign_in_home(Antigravity.id())
  end

  # Only the reason's class: an atom, or the tag of a tagged tuple. Never
  # adapter output, frames or paths.
  defp reason_class(reason) when is_atom(reason), do: reason
  defp reason_class({tag, _detail}) when is_atom(tag), do: tag
  defp reason_class(_reason), do: :unclassified

  defp unavailable(detail), do: {:error, {:antigravity_catalog_unavailable, detail}}

  defp catalog_workspace(%{destination: destination, home: home}, workspace, operation)
       when is_binary(destination) do
    with {:ok, _} <- Target.run(destination, operation, %{home: home, workspace: workspace}),
         do: :ok
  end

  defp catalog_workspace(_config, workspace, "catalog_create"), do: File.mkdir(workspace)
  defp catalog_workspace(_config, workspace, "catalog_remove"), do: File.rm_rf(workspace)

  @doc false
  def probe(conn, cwd) do
    with {:initialize, {:ok, initialized}} <-
           {:initialize, Conn.initialize(conn, timeout: @timeout)},
         {:test_provider_sign_in, :ok} <-
           {:test_provider_sign_in, Antigravity.test_provider_sign_in(conn, timeout: @timeout)},
         {:close_capability, {:ok, %{close: true}}} <-
           {:close_capability, Antigravity.capabilities(initialized)},
         {:session_new, {:ok, %{"sessionId" => sid} = result}} when is_binary(sid) <-
           {:session_new,
            Conn.request(conn, "session/new", %{cwd: cwd, mcpServers: []},
              timeout: @timeout,
              diagnostic: true
            )},
         {:session_close, {:ok, _}} <-
           {:session_close,
            Conn.request(conn, "session/close", %{sessionId: sid}, timeout: @timeout)},
         {:entries, [_ | _] = entries} <- {:entries, Adapter.antigravity_catalog_entries(result)} do
      {:ok, entries}
    else
      # ACP reserves -32000 for authentication required: the native sign-in
      # has not finished, so retry on the credential interval.
      {:session_new, {:error, %{"code" => -32000}}} ->
        {:error, {:needs_onboarding, :antigravity_sign_in_required}}

      {:session_new, {:error, %{"code" => code}}} when is_integer(code) ->
        unavailable({:session_new_failed, code})

      {step, _result} ->
        unavailable(step_failure(step))
    end
  end

  defp step_failure(:initialize), do: :initialize_failed
  defp step_failure(:test_provider_sign_in), do: :test_provider_sign_in_failed
  defp step_failure(:close_capability), do: :session_close_unsupported
  defp step_failure(:session_new), do: :session_new_failed
  defp step_failure(:session_close), do: :session_close_failed
  defp step_failure(:entries), do: :no_listed_models
end
