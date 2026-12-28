defmodule Tightbeam.E2E do
  @moduledoc """
  Run-wide configuration for the end-to-end harness (`scripts/e2e.sh`).

  `e2e/run.exs` resolves the package, the selection and the harnesses BEFORE
  any test file is compiled, and stores the result here. Test modules read it
  at compile time to choose their harness parameters, and at run time to find
  the package, the credentials and the gateway environment.
  """

  @key {__MODULE__, :config}

  # The machine name every sandbox gateway runs under. Credentials are placed
  # in homes/<machine>/<harness>, and the boot readiness verdict names it.
  @machine "e2e"

  @doc "The sandbox gateways' machine name (TIGHTBEAM_LOCAL_HOST_NAME)."
  def machine, do: @machine

  @doc "Stores the run configuration."
  def put_config(config) when is_map(config), do: :persistent_term.put(@key, config)

  @doc "The run configuration stored by `e2e/run.exs`."
  def config, do: :persistent_term.get(@key)

  @doc """
  ExUnit `parameterize` value for a module: one run per leg of `source`
  (`"scripted"` or `"real"`) that this run executes, limited to `harnesses`
  when it names any.
  """
  def leg_parameters(source, harnesses \\ nil) do
    for leg <- config().legs,
        leg.source == source,
        leg.status == :run,
        is_nil(harnesses) or leg.harness in harnesses do
      %{harness: leg.harness, source: leg.source}
    end
  end

  @doc """
  ExUnit `parameterize` value for a real-provider module that runs only under
  its own `--select real:<name>` selection (never in `full`): the real legs of
  `harnesses` then, otherwise none.
  """
  def real_selection_parameters(name, harnesses) do
    if Map.get(config().selection, :real) == "real:" <> name,
      do: leg_parameters("real", harnesses),
      else: []
  end

  @doc "The resolved harness record for `name`."
  def harness!(name),
    do: Enum.find(config().harnesses, &(&1.name == name)) || raise("no harness #{name}")
end
