defmodule Tightbeam.Boot do
  @moduledoc """
  Prepare the store and law each time the root supervisor starts a database
  owner. Recover the prior gateway run and open its boot epoch once per root
  lifetime. The epoch is used for the clean-shutdown stamp at prep_stop.

  The transient child returns :ignore after preparation, so it does not
  linger as a process.
  """

  alias Tightbeam.{DB, Escalation, EventLog, Gateway, Ledger, StartupPhase}

  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(config) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [config, :supervised]},
      type: :worker,
      restart: :transient
    }
  end

  @doc "Run the boot sequence; returns :ignore so no process lingers."
  @spec start_link(map()) :: :ignore
  def start_link(config), do: DB.startup_wait(fn -> boot(config, true) end)

  @doc false
  def start_link(config, :supervised) do
    # OTP runs this start MFA in the root supervisor. Its process dictionary
    # has the root's lifetime and survives replacement of the database owner.
    key = {__MODULE__, :booted}
    :ignore = DB.startup_wait(fn -> boot(config, not Process.get(key, false)) end)
    Process.put(key, true)
    :ignore
  end

  defp boot(config, cold_start?) do
    :ok = Gateway.prepare_store_and_law!(config)
    :ok = Gateway.enable_row_wait_recognition(DB)

    if cold_start? do
      StartupPhase.run(:recover_prior_run, &recover_prior_run/0)

      StartupPhase.run(:publish_harness_catalog, fn ->
        write_harnesses!(config.base_dir, Tightbeam.Harness.cli_registry())
      end)
    else
      StartupPhase.skip(:recover_prior_run, "root already started")
      StartupPhase.skip(:publish_harness_catalog, "root already started")
    end

    :ignore
  end

  defp recover_prior_run do
    epoch = EventLog.boot()
    Application.put_env(:tightbeam, :boot_epoch, epoch)
    # Boot recovery: any 'running' turn from a prior life is UNKNOWN-terminal.
    _ = Ledger.recover_running()
    :ok = Escalation.recover_retired()
  end

  @doc false
  def write_harnesses!(base_dir, projections) do
    path = Path.join(base_dir, "harnesses.json")
    temporary = path <> ".tmp-#{System.unique_integer([:positive])}"
    File.write!(temporary, projections)
    File.rename!(temporary, path)
  end
end

# docs-rail test
