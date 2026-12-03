defmodule Tightbeam.Harness.Antigravity.Permission do
  @moduledoc false

  # Shell approval is scoped to the ACP session's verified cwd and exact
  # command text. The peer's two advisory fields are not part of the grant.
  def match(
        %{"toolCallId" => tool_id, "kind" => kind, "rawInput" => raw} = call,
        options,
        grants,
        cwd
      )
      when is_binary(tool_id) and byte_size(tool_id) > 0 and kind in ["edit", "execute"] and
             is_map(raw) and is_list(options) and is_list(grants) and is_binary(cwd) do
    with :absolute <- Path.type(cwd),
         true <- recognized_tool?(kind, call),
         [grant] <- Enum.filter(grants, &matches?(&1, kind, raw, cwd)),
         true <- Enum.all?(options, &valid_option?/1),
         ids = Enum.map(options, & &1["optionId"]),
         true <- Enum.uniq(ids) == ids,
         [%{"optionId" => id}] <- Enum.filter(options, &(&1["kind"] == "allow_once")) do
      {:ok, grant, id}
    else
      _ -> :refuse
    end
  end

  def match(_call, _options, _grants, _cwd), do: :refuse

  defp recognized_tool?("execute", call),
    do: Map.get(call, "name", "run_command") == "run_command"

  defp recognized_tool?("edit", call), do: Map.get(call, "name", "write_file") == "write_file"

  defp matches?(
         %{kind: "execute", command_line: command, cwd: cwd},
         "execute",
         raw,
         cwd
       )
       when is_binary(command) and byte_size(command) > 0 do
    Map.get(raw, "Cwd", cwd) == cwd and
      Map.drop(raw, ["Cwd", "WaitMsBeforeAsync", "toolSummary"]) == %{"CommandLine" => command}
  end

  defp matches?(
         %{kind: "edit", raw_input: %{"Path" => path, "Content" => content} = raw, cwd: cwd},
         "edit",
         raw,
         cwd
       )
       when map_size(raw) == 2 and is_binary(path) and is_binary(content) do
    path != "/" and Path.type(path) == :absolute
  end

  defp matches?(_grant, _kind, _raw, _cwd), do: false

  defp valid_option?(%{"optionId" => id, "kind" => kind}),
    do: is_binary(id) and byte_size(id) > 0 and is_binary(kind)

  defp valid_option?(_), do: false
end
