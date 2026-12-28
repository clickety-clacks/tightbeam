defmodule Tightbeam.E2E.ModelSource do
  @moduledoc """
  Where a leg's model replies come from, and the seam to the scripted model
  component.

  - `scripted` (the default for every area): the real harness CLIs and the
    real ACP adapters run, but each sandbox gateway runs in a loopback-only
    network sandbox with a local scripted model server, from a template base
    with seeded credentials and catalog. No test credential is needed.
  - `real`: the harness uses its test credential (`TB_E2E_KEYS`) against the
    provider. `full` runs routine real legs; explicit `real:` selections run
    their focused live journeys.
    Its turn traffic may pass through the scripted component's recorder,
    which reports drift between real and scripted replies.

  The scripted component lives in `e2e/sandbox/` and `e2e/fake_model/` and
  provides `Tightbeam.E2E.Scripted` with:

  - `prepare(opts) :: {:ok, run} | {:not_run, reason} | {:error, reason}` —
    once per run. `{:not_run, reason}` means this platform cannot host
    scripted legs; `{:error, reason}` is a failure to prepare, and fails the
    run;
  - `start(run, opts) :: {:ok, handle, %{env: [{k, v}], wrap: [argv], logs: [path]}} | {:error, reason}`
    — per scripted sandbox, before the gateway boots;
  - `stop(handle)`;
  - `script!(handle, script)` — replaces the sandbox's reply script (a map in
    the format of `e2e/fake_model/fake_model.py`); the journeys set their own
    replies with it;
  - optionally `real_leg_env(run, %{dir, harness, test}) :: {:ok, [{k, v}]}` and
    `drift(run) :: map` for real legs.

  Until that module is part of the checkout, scripted legs are `not_run`.
  """

  @component Tightbeam.E2E.Scripted

  @doc "Prepares the scripted source for the run, or explains why it cannot run."
  def prepare(opts) do
    if Code.ensure_loaded?(@component) do
      try do
        @component.prepare(opts)
      rescue
        error -> {:error, Exception.message(error)}
      end
    else
      {:not_run,
       "the scripted model server (e2e/sandbox, e2e/fake_model) is not part of this checkout yet"}
    end
  end

  @doc "Starts the scripted source for one sandbox."
  def start(run, opts), do: @component.start(run, opts)

  @doc "Stops one sandbox's scripted source."
  def stop(nil), do: :ok
  def stop(handle), do: @component.stop(handle)

  @doc "Replaces a scripted sandbox's reply script. A real leg has no script."
  def script!(nil, _script), do: :ok
  def script!(handle, script), do: @component.script!(handle, script)

  @doc "Extra environment for a real leg (the recording proxy), when provided."
  def real_leg_env(nil, _opts), do: []

  def real_leg_env(run, opts) do
    if function_exported?(@component, :real_leg_env, 2) do
      case @component.real_leg_env(run, opts) do
        {:ok, env} -> env
        _ -> []
      end
    else
      []
    end
  end

  @doc """
  Every outside connection attempt the run's scripted sandboxes made (all
  blocked; reported, never a failure), when provided.
  """
  def egress(nil), do: nil

  def egress(run) do
    if function_exported?(@component, :egress, 1), do: @component.egress(run), else: nil
  end

  @doc "Drift between real and scripted replies, when provided."
  def drift(nil), do: nil

  def drift(run) do
    if function_exported?(@component, :drift, 1), do: @component.drift(run), else: nil
  end
end
