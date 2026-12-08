defmodule Tightbeam.E2E.ModelSource do
  @moduledoc """
  Where a leg's model replies come from.

  - `scripted` (the default for every area): the real harness CLIs and the
    real ACP adapters run, but their model requests go to a local scripted
    model server, and the model catalog is seeded in each sandbox. No test
    credential is needed.
  - `real`: the harness uses its test credential (`TB_E2E_KEYS`) against the
    provider. Only `full` runs real legs: one real signed-in turn per harness.

  The scripted server is its own component. The harness starts it once per
  run through `e2e/model_server/start --out <dir>` and stops it with
  `e2e/model_server/start --stop --out <dir>`. `start` returns once the
  server is ready and has written `<dir>/model-source.json`:

      {
        "env": {"NAME": "value"},
        "credentials": {"claude": {"kind": "api_key", "file": "/abs/path"}},
        "base_files": [{"from": "/abs/path", "to": "path/relative/to/base"}]
      }

  - `env` is added to every scripted sandbox gateway's environment (for
    example the provider base URLs the harness processes should use);
  - `credentials` names, per harness, the placeholder credential to place in
    the sandbox's harness home, with its kind;
  - `base_files` are copied into each sandbox base before boot (for example
    the seeded model catalog).

  Until that component exists, scripted legs are reported `not_run` with the
  reason.
  """

  @start "e2e/model_server/start"

  @doc "Starts the scripted model server for the run, or explains why it cannot."
  def start_scripted(repo_root, run_root) do
    start = Path.join(repo_root, @start)
    out = Path.join(run_root, "model-source")

    if File.regular?(start) do
      File.mkdir_p!(out)

      case System.cmd(start, ["--out", out], cd: repo_root, stderr_to_stdout: true) do
        {_, 0} ->
          with {:ok, bytes} <- File.read(Path.join(out, "model-source.json")),
               {:ok, %{} = descriptor} <- JSON.decode(bytes) do
            {:ok,
             %{
               out: out,
               start: start,
               env: Map.get(descriptor, "env", %{}),
               credentials: Map.get(descriptor, "credentials", %{}),
               base_files: Map.get(descriptor, "base_files", [])
             }}
          else
            _ -> {:error, "#{@start} wrote no readable model-source.json"}
          end

        {output, code} ->
          {:error, "#{@start} failed (exit #{code}): #{String.slice(output, -600, 600)}"}
      end
    else
      {:error, "the scripted model server (#{@start}) is not part of this checkout yet"}
    end
  end

  @doc "Stops the scripted model server."
  def stop_scripted(%{start: start, out: out}) do
    System.cmd(start, ["--stop", "--out", out], stderr_to_stdout: true)
    :ok
  end

  def stop_scripted(_), do: :ok
end
