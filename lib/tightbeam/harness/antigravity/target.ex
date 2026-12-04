defmodule Tightbeam.Harness.Antigravity.Target do
  @moduledoc false

  alias Tightbeam.Harness.{Antigravity, Support}

  @external_resource Path.expand("../../../../priv/antigravity/target_runtime.py", __DIR__)
  @script File.read!(@external_resource)

  def launch(destination, request) do
    ["ssh" | Support.ssh_opts()] ++ [destination, "exec" | command("launch", request)]
  end

  def run(destination, action, request, run \\ &Support.system_cmd_out/1) do
    argv = ["ssh" | Support.ssh_opts()] ++ [destination, "exec" | command(action, request)]
    checked_run(argv, run, 8_000)
  end

  def provision(nil, request) do
    checked_run(argv("provision", request), &Support.system_cmd_out/1, 120_000)
  end

  def provision(destination, request) do
    argv = ["ssh" | Support.ssh_opts()] ++ [destination, "exec" | command("provision", request)]
    checked_run(argv, &Support.system_cmd_out/1, 120_000)
  end

  defp checked_run(argv, run, timeout) do
    with {:ok, {output, 0}} <- Support.bounded_run(run, argv, timeout),
         {:ok, result} when is_map(result) <- JSON.decode(output) do
      {:ok, result}
    else
      _ -> {:error, :unverified_antigravity_target}
    end
  end

  def stream(destination, action, request) do
    directory = Path.join(System.tmp_dir!(), "tb-antigravity-#{Tightbeam.Id.uuid4()}")

    with :ok <- File.mkdir(directory) do
      try do
        path = Path.join(directory, "request")

        with :ok <- File.chmod(directory, 0o700),
             :ok <- File.write(path, JSON.encode!(request), [:exclusive]) do
          argv = stream_command(destination, action)

          run = fn command ->
            System.cmd("/bin/sh", [
              "-c",
              ~s(input=$1; shift; exec "$@" < "$input"),
              "sh",
              path | command
            ])
          end

          with {:ok, {output, 0}} <- Support.bounded_run(run, argv, 8_000),
               {:ok, result} when is_map(result) <- JSON.decode(output) do
            {:ok, result}
          else
            _ -> {:error, :unverified_antigravity_target}
          end
        end
      after
        File.rm(Path.join(directory, "request"))
        File.rmdir(directory)
      end
    end
  end

  defp stream_command(nil, action), do: ["/usr/bin/python3", "-I", "-c", @script, action]

  defp stream_command(destination, action) do
    ["ssh" | Support.ssh_opts()] ++
      [destination, "exec" | Enum.map(stream_command(nil, action), &Support.shell_quote/1)]
  end

  def identity(destination, home, action, cwd, digest, guidance \\ nil) do
    request = %{
      home: home,
      cwd: cwd,
      digest: digest,
      guidance: guidance,
      hook: Antigravity.identity_hook_source()
    }

    case stream(destination, action, request) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :antigravity_identity_hook_unverified}
    end
  end

  defp command(action, request) do
    Enum.map(argv(action, request), &Support.shell_quote/1)
  end

  defp argv(action, request),
    do: ["/usr/bin/python3", "-I", "-c", @script, action, JSON.encode!(request)]
end
