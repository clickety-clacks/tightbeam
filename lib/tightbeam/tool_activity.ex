defmodule Tightbeam.ToolActivity do
  @moduledoc """
  The versioned activity block a tool turn event carries: what the harness's
  ACP adapter reported about one tool call, read only from structured fields
  mapped for that adapter's pinned version.

  The block is the adapter's report, not a measurement of the process. Session,
  turn and call come from the gateway's own routing (the turn event's columns),
  never from the adapter. A harness, adapter version or field without a mapping
  yields no block, so the activity stays unwitnessed rather than guessed.
  Titles, command text, output text and other prose are never read.

  Mapped sources, from the adapters' published code at these versions:

    * `codex-acp` 2.18.0. ACP `status` for every tool. For a tool the adapter
      reports with `kind: "execute"`, the terminal update's
      `_meta.terminal_exit.exit_code` when it is an integer. The adapter always
      sends `signal: null`, so no signal is mapped.
    * `claude-agent-acp` 0.120.1. ACP `status` for every tool, which the adapter
      derives from the SDK result's `is_error`. It reports no exit code.
  """

  @version 1
  @statuses ~w(pending in_progress completed failed)

  @mappings %{
    {:codex, "2.18.0"} => "codex-acp@2.18.0",
    {:claude, "0.120.1"} => "claude-agent-acp@0.120.1"
  }

  @doc "The block version this module writes."
  def version, do: @version

  @doc """
  The mapping for a harness and its pinned adapter version, or `nil` when the
  pair has none. An adapter upgrade needs its fields checked again before it
  gets one.
  """
  @spec mapping(atom(), String.t() | nil) :: String.t() | nil
  def mapping(harness, adapter_version), do: Map.get(@mappings, {harness, adapter_version})

  @doc """
  The structured fields of one raw ACP `tool_call` or `tool_call_update`
  notification that a mapping may read. Everything else in the notification is
  dropped here.
  """
  @spec input(String.t(), map()) :: map()
  def input(mapping, update) when is_binary(mapping) and is_map(update) do
    exit_code =
      case update["_meta"] do
        %{"terminal_exit" => %{"exit_code" => code}} -> code
        _ -> nil
      end

    %{mapping: mapping, status: update["status"], exit_code: exit_code}
  end

  @doc """
  Build the block for a turn event from the input of the notification that
  produced it. `kind` is the tool kind on the committed tool-call row and
  `observed_at` the gateway's receive time on that row. Returns `nil` without
  an input.
  """
  @spec build(map() | nil, String.t(), String.t(), integer()) :: map() | nil
  def build(nil, _phase, _kind, _observed_at), do: nil

  def build(%{mapping: mapping} = input, phase, kind, observed_at)
      when phase in ["started", "ended"] and is_binary(kind) and is_integer(observed_at) do
    execute? =
      phase == "ended" and kind == "execute" and String.starts_with?(mapping, "codex-acp@")

    covers = if execute?, do: ["reportedStatus", "termination"], else: ["reportedStatus"]

    status = if input.status in @statuses, do: input.status

    termination =
      if execute? and is_integer(input.exit_code),
        do: %{"kind" => "exit", "exitCode" => input.exit_code}

    omitted =
      Enum.filter(covers, fn
        "reportedStatus" -> is_nil(status)
        "termination" -> is_nil(termination)
      end)

    %{
      "v" => @version,
      "mapping" => if(execute?, do: mapping <> "/execute", else: mapping <> "/tool"),
      "phase" => phase,
      "reportedStatus" => status,
      "termination" => termination,
      "covers" => covers,
      "omitted" => omitted,
      "observedAt" => observed_at
    }
  end
end
