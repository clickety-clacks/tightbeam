defmodule Tightbeam.BaseDir do
  @moduledoc """
  Resolve the organisation directory at each server entry point. Standalone
  tasks and CLI discovery honor TIGHTBEAM_HOME as a fallback. Gateway runtime
  configuration deliberately retains its narrower TIGHTBEAM_BASE_DIR override.
  """

  @base_env "TIGHTBEAM_BASE_DIR"

  @doc "Resolve a task directory from its explicit flag, environment, or default."
  @spec resolve(String.t() | nil) :: String.t()
  def resolve(explicit \\ nil) do
    explicit || runtime_override() || System.get_env("TIGHTBEAM_HOME") || default()
  end

  @doc "Read the environment override applied to the gateway's app configuration."
  @spec runtime_override() :: String.t() | nil
  def runtime_override, do: System.get_env(@base_env)

  @doc "Read the required explicit environment setting for rule preflight."
  @spec required_override!() :: String.t()
  def required_override!, do: System.fetch_env!(@base_env)

  @doc "Read the gateway's configured directory, falling back to the user home."
  @spec configured() :: String.t()
  def configured, do: Application.get_env(:tightbeam, :base_dir, default())

  @doc "The directory under the user home used when no setting applies."
  @spec default() :: String.t()
  def default, do: Path.join(System.user_home!(), ".tightbeam")
end
