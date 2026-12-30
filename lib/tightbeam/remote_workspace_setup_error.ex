defmodule Tightbeam.RemoteWorkspaceSetupError do
  @moduledoc "Remote workspace setup failed before the prompt was sent."
  @enforce_keys [:host, :exit_status]
  defexception [:host, :exit_status]

  @impl true
  def message(%{host: host, exit_status: code}) do
    "Tightbeam couldn't prepare the remote workspace on #{host} (exit #{code}). The prompt wasn't sent."
  end
end
