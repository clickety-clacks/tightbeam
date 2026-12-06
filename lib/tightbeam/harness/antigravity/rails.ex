defmodule Tightbeam.Harness.Antigravity.Rails do
  @moduledoc false

  require Logger

  alias Tightbeam.Harness.Antigravity.Target
  alias Tightbeam.Harness.Support

  def allow?(call, cwd, home, cli_bin, destination \\ nil) do
    tools = rail_tools(call)

    entries =
      Enum.flat_map(Tightbeam.Rails.antigravity_gate_entries(), fn %{"matcher" => matcher} = entry ->
        case Regex.compile(matcher) do
          {:ok, pattern} ->
            if tools == [] or Enum.any?(tools, &Regex.match?(pattern, &1)),
              do: [{true, entry}],
              else: []

          {:error, {description, offset}} ->
            Logger.warning(
              "Antigravity rail matcher is invalid at byte #{offset} (#{matcher_error_class(description)})"
            )

            [{false, entry}]
        end
      end)

    entries == [] or allowed_by_rails?(entries, call, cwd, home, cli_bin, destination)
  end

  defp matcher_error_class(~c"missing closing parenthesis"), do: :unclosed_group

  defp matcher_error_class(~c"missing terminating ] for character class"),
    do: :unclosed_character_class

  defp matcher_error_class(~c"unmatched closing parenthesis"), do: :unexpected_group_end

  defp matcher_error_class(~c"quantifier does not follow a repeatable item"),
    do: :unexpected_quantifier

  defp matcher_error_class(_description), do: :invalid_pattern

  defp rail_tools(call) do
    [
      rail_tool(call["kind"], :kind),
      rail_tool(call["name"], :name)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp rail_tool("execute", :kind), do: "Bash"
  defp rail_tool("edit", :kind), do: "Write"
  defp rail_tool("read", :kind), do: "Read"
  defp rail_tool("search", :kind), do: "Grep"
  defp rail_tool("run_command", :name), do: "Bash"
  defp rail_tool("write_file", :name), do: "Write"
  defp rail_tool("read_file", :name), do: "Read"
  defp rail_tool("grep_search", :name), do: "Grep"
  defp rail_tool(_value, _field), do: nil

  defp allowed_by_rails?(entries, call, cwd, home, cli_bin, destination) do
    with {:ok, tool, input} <- rail_input(call, cwd),
         true <- Enum.all?(rail_tools(call), &(&1 == tool)),
         true <- is_binary(cli_bin) and Path.type(cli_bin) == :absolute,
         true <- is_binary(home) and Path.type(home) == :absolute do
      request = JSON.encode!(%{"tool_name" => tool, "tool_input" => input, "cwd" => cwd})

      Enum.all?(entries, fn {valid?, %{"hooks" => [%{"command" => command}]}} ->
        valid? and run_gate(command, request, cwd, home, cli_bin, destination)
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

  defp rail_input(%{"kind" => "read", "rawInput" => %{"Path" => path} = raw} = call, _cwd)
       when is_binary(path) and byte_size(path) > 0 do
    if Map.get(call, "name", "read_file") == "read_file" do
      normalize_fields("Read", raw, %{
        "Path" => "file_path",
        "StartLine" => "start_line",
        "EndLine" => "end_line",
        "ByteOffset" => "byte_offset"
      })
    end
  end

  defp rail_input(
         %{"kind" => "search", "rawInput" => %{"SearchPath" => path, "Query" => query} = raw} =
           call,
         _cwd
       )
       when is_binary(path) and byte_size(path) > 0 and is_binary(query) and byte_size(query) > 0 do
    if Map.get(call, "name", "grep_search") == "grep_search" do
      normalize_fields("Grep", raw, %{
        "SearchPath" => "path",
        "Query" => "pattern",
        "Includes" => "glob",
        "IsRegex" => "is_regex",
        "CaseInsensitive" => "case_insensitive",
        "MatchPerLine" => "match_per_line"
      })
    end
  end

  defp rail_input(_call, _cwd), do: :error

  defp normalize_fields(tool, raw, fields) do
    if Enum.all?(Map.keys(raw), &Map.has_key?(fields, &1)) do
      {:ok, tool, Map.new(raw, fn {field, value} -> {Map.fetch!(fields, field), value} end)}
    end
  end

  defp run_gate(command, request, cwd, home, cli_bin, destination)
       when is_binary(destination) do
    request = %{
      command: command,
      input: request,
      cwd: cwd,
      home: home,
      environment: %{"PATH" => "#{cli_bin}:/usr/bin:/bin:/usr/sbin:/sbin", "HOME" => home}
    }

    match?({:ok, %{"allowed" => true}}, Target.stream(destination, "rail", request))
  end

  defp run_gate(command, request, cwd, home, cli_bin, nil) do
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
          case File.rm(path) do
            {:error, reason} when reason != :enoent ->
              Logger.warning("Antigravity rail request cleanup failed (#{reason})")

            _ ->
              :ok
          end
        end

      {:error, reason} ->
        Logger.warning("Antigravity rail request write failed (#{reason})")
        false
    end
  end
end
