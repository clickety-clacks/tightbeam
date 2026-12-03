defmodule Tightbeam.Harness.Antigravity.Catalog do
  @moduledoc false

  alias Tightbeam.Acp.{Adapter, Conn}
  alias Tightbeam.Harness.Antigravity

  @timeout 5_000

  def fetch(target) do
    with {:ok, launch} <- Antigravity.prepare_launch(target, nil, []),
         workspace <- Path.join(launch[:antigravity_cli].home, "catalog-#{Tightbeam.Id.uuid4()}"),
         :ok <- File.mkdir(workspace) do
      try do
        with {:ok, conn} <- Conn.start_link(cmd: launch[:cmd], callback_policy: :refuse_unhandled) do
          try do
            probe(conn, workspace)
          after
            Conn.close(conn)
          end
        end
      after
        File.rm_rf(workspace)
      end
    end
  catch
    :exit, _reason -> {:error, :antigravity_catalog_unavailable}
  end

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
