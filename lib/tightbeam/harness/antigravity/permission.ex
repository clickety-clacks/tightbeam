defmodule Tightbeam.Harness.Antigravity.Permission do
  @moduledoc false

  # The caller's policy describes the entire approved tool input. It does
  # not permit dropping unfamiliar fields or rewriting shell syntax.
  def match(
        %{"toolCallId" => tool_id, "kind" => kind, "rawInput" => raw},
        options,
        grants
      )
      when is_binary(tool_id) and byte_size(tool_id) > 0 and kind in ["edit", "execute"] and
             is_map(raw) and is_list(options) and is_list(grants) do
    with [%{kind: ^kind, raw_input: ^raw} = grant] <-
           Enum.filter(grants, &Kernel.match?(%{kind: ^kind, raw_input: ^raw}, &1)),
         true <- Enum.all?(options, &valid_option?/1),
         ids = Enum.map(options, & &1["optionId"]),
         true <- Enum.uniq(ids) == ids,
         [%{"optionId" => id}] <- Enum.filter(options, &(&1["kind"] == "allow_once")) do
      {:ok, grant, id}
    else
      _ -> :refuse
    end
  end

  def match(_call, _options, _grants), do: :refuse

  defp valid_option?(%{"optionId" => id, "kind" => kind}),
    do: is_binary(id) and byte_size(id) > 0 and is_binary(kind)

  defp valid_option?(_), do: false
end
