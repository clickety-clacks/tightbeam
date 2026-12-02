defmodule Tightbeam.Harness.Antigravity.Rails do
  @moduledoc false

  alias Tightbeam.Harness.Support

  def allow?(call, cwd, home, cli_bin) do
    case Tightbeam.Rails.antigravity_gate_entries() do
      [] -> true
      entries -> allowed_by_rails?(entries, call, cwd, home, cli_bin)
    end
  end

  defp allowed_by_rails?(entries, call, cwd, home, cli_bin) do
    with {:ok, tool, input} <- rail_input(call, cwd),
         true <- is_binary(cli_bin) and Path.type(cli_bin) == :absolute,
         true <- is_binary(home) and Path.type(home) == :absolute do
      request = JSON.encode!(%{"tool_name" => tool, "tool_input" => input, "cwd" => cwd})

      Enum.all?(entries, fn %{"matcher" => matcher, "hooks" => [%{"command" => command}]} ->
        case Regex.compile(matcher) do
          {:ok, pattern} ->
            not Regex.match?(pattern, tool) or run_gate(command, request, cwd, home, cli_bin)

          {:error, _} ->
            false
        end
      end)
    else
      _ -> false
    end
  end

  defp rail_input(
         %{"kind" => "execute", "rawInput" => %{"CommandLine" => command} = raw} = call,
         cwd
       )
       when is_binary(command) and is_binary(cwd) do
    if Map.get(call, "name", "run_command") == "run_command" and
         Map.get(raw, "Cwd", cwd) == cwd and
         Map.drop(raw, ["Cwd", "WaitMsBeforeAsync", "toolSummary"]) == %{"CommandLine" => command} do
      {:ok, "Bash", %{"command" => command}}
    end
  end

  defp rail_input(
         %{"kind" => "edit", "rawInput" => %{"Path" => path, "Content" => content} = raw} = call,
         _cwd
       )
       when map_size(raw) == 2 and is_binary(path) and is_binary(content) do
    if Map.get(call, "name", "write_file") == "write_file",
      do: {:ok, "Write", %{"file_path" => path, "content" => content}}
  end

  defp rail_input(_call, _cwd), do: :error

  defp run_gate(command, request, cwd, home, cli_bin) do
    path = Path.join(home, ".rail-request-#{System.unique_integer([:positive])}")

    case File.write(path, request, [:exclusive]) do
      :ok ->
        try do
          argv = [
            "/usr/bin/env",
            "-i",
            "PATH=#{cli_bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME=#{home}",
            "/bin/sh",
            "-c",
            command <> ~s( < "$1"),
            "tightbeam-rail",
            path
          ]

          run = fn [binary | args] ->
            System.cmd(binary, args, cd: cwd, stderr_to_stdout: true)
          end

          match?({:ok, {_output, 0}}, Support.bounded_run(run, argv, 3_000))
        after
          File.rm(path)
        end

      {:error, _} ->
        false
    end
  end
end
