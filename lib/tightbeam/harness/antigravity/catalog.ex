defmodule Tightbeam.Harness.Antigravity.Catalog do
  @moduledoc false

  alias Tightbeam.Acp.{Adapter, Conn}
  alias Tightbeam.Harness.Antigravity
  alias Tightbeam.Harness.Antigravity.Target

  @timeout 5_000

  def fetch(target) do
    with {:ok, launch} <- Antigravity.prepare_launch(target, nil, []),
         config <- launch[:antigravity_cli],
         workspace <- Path.join(config.home, "catalog-#{Tightbeam.Id.uuid4()}"),
         :ok <- catalog_workspace(config, workspace, "catalog_create") do
      try do
        with {:ok, conn} <- Conn.start_link(cmd: launch[:cmd], callback_policy: :refuse_unhandled) do
          try do
            probe(conn, workspace)
          after
            Conn.close(conn)
          end
        end
      after
        catalog_workspace(config, workspace, "catalog_remove")
      end
    end
  catch
    :exit, _reason -> {:error, :antigravity_catalog_unavailable}
  end

  defp catalog_workspace(%{destination: destination, home: home}, workspace, operation)
       when is_binary(destination) do
    with {:ok, _} <- Target.run(destination, operation, %{home: home, workspace: workspace}),
         do: :ok
  end

  defp catalog_workspace(_config, workspace, "catalog_create"), do: File.mkdir(workspace)
  defp catalog_workspace(_config, workspace, "catalog_remove"), do: File.rm_rf(workspace)

  defp probe(conn, cwd) do
    with {:ok, initialized} <- Conn.initialize(conn, timeout: @timeout),
         {:ok, %{close: true}} <- Antigravity.capabilities(initialized),
         {:ok, %{"sessionId" => sid} = result} when is_binary(sid) <-
           Conn.request(conn, "session/new", %{cwd: cwd, mcpServers: []}, timeout: @timeout) do
      with {:ok, _} <- Conn.request(conn, "session/close", %{sessionId: sid}, timeout: @timeout),
           [_ | _] = entries <- Adapter.antigravity_catalog_entries(result) do
        {:ok, entries}
      else
        _ -> {:error, :antigravity_catalog_unavailable}
      end
    else
      _ -> {:error, :antigravity_catalog_unavailable}
    end
  end
end
