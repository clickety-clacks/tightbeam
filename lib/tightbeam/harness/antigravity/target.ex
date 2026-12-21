defmodule Tightbeam.Harness.Antigravity.Target do
  @moduledoc false

  alias Tightbeam.Harness.Support

  @external_resource Path.expand("../../../../priv/antigravity/target_runtime.py", __DIR__)
  @script File.read!(@external_resource)

  def launch(destination, request) do
    ["ssh" | Support.ssh_opts()] ++ [destination, "exec" | command("launch", request)]
  end

  def run(destination, action, request, run \\ &Support.system_cmd_out/1, timeout \\ 8_000) do
    checked_run(run_argv(destination, action, request), run, timeout)
  end

  defp run_argv(nil, action, request), do: argv(action, request)

  defp run_argv(destination, action, request),
    do: ["ssh" | Support.ssh_opts()] ++ [destination, "exec" | command(action, request)]

  def provision(nil, request) do
    checked_run(argv("provision", request), &Support.system_cmd_out/1, 120_000)
  end

  def provision(destination, request) do
    argv = ["ssh" | Support.ssh_opts()] ++ [destination, "exec" | command("provision", request)]
    checked_run(argv, &Support.system_cmd_out/1, 120_000)
  end

  defp checked_run(argv, run, timeout) do
    case Support.bounded_run(run, argv, timeout) do
      {:ok, {output, 0}} ->
        case JSON.decode(output) do
          {:ok, result} when is_map(result) ->
            {:ok, result}

          {:ok, other} ->
            {:error,
             {:unverified_antigravity_target,
              "target helper returned non-object JSON (#{inspect(other)})"}}

          {:error, reason} ->
            {:error,
             {:unverified_antigravity_target,
              "target helper returned invalid JSON (#{inspect(reason)})"}}
        end

      {:ok, {output, status}} ->
        detail = extract_target_error(output) || "target helper exited with status #{status}"
        {:error, {:unverified_antigravity_target, detail}}

      {:error, {:timeout, ms}} ->
        {:error, {:unverified_antigravity_target, "target helper timed out after #{ms}ms"}}

      {:error, reason} ->
        {:error, {:unverified_antigravity_target, "target helper failed: #{inspect(reason)}"}}
    end
  end

  defp extract_target_error(output) when is_binary(output) do
    trimmed = String.trim(output)

    if trimmed == "" do
      nil
    else
      case JSON.decode(trimmed) do
        {:ok, %{"error" => detail}} when is_binary(detail) and detail != "" -> detail
        _ -> trimmed
      end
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

          checked_run(argv, run, 8_000)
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

  defp command(action, request) do
    Enum.map(argv(action, request), &Support.shell_quote/1)
  end

  defp argv(action, request),
    do: ["/usr/bin/python3", "-I", "-c", @script, action, JSON.encode!(request)]
end
