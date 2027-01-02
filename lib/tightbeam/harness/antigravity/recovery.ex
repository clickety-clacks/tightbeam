defmodule Tightbeam.Harness.Antigravity.Recovery do
  @moduledoc false

  # Antigravity's recovery check: one small headless request (`agy -p`) to the
  # held model with the held login, as the Claude and Codex checks send theirs.
  # It runs from a private home made the way a sandboxed session's is
  # (`Sandbox.reset_home/4`: the login's sign-in and settings copied in, nothing
  # copied back), so the request's conversation never reaches the login's
  # conversation store and a token agy refreshes during the check cannot be
  # saved over a newer sign-in. The home is removed afterwards.
  #
  # The pinned runtime helper runs agy on the launch's host with the launch's
  # environment and verified settings (strict tool permission), no input, and
  # the check's own deadline. `agy --help` must first list the options the
  # request uses, as the Claude and Codex checks read their help first. The
  # pinned agy's help comes from Go's standard flag package (its `Usage of %s:`
  # and `  -%s` formats are in the binary), which writes help to stderr and
  # lists each option with one dash (`-model`) while accepting one or two. The
  # scan reads both streams and compares option names however they are dashed.

  alias Tightbeam.{ErrorDiagnostic, Sandbox}
  alias Tightbeam.Harness.Antigravity

  @prompt ~s(Reply with exactly {"ok":true}.)
  @required_options ["p", "model", "output-format"]
  @option ~r/(?<![A-Za-z0-9_-])--?([A-Za-z0-9][A-Za-z0-9-]*)/
  # agy's refusals of a model it does not know. It fails rather than running
  # another model.
  @model_refused ~r/\b(?:unknown model|invalid model|no model named|unknown model id|unrecognized model string|not recognized as a known model)\b/i

  @doc false
  def check(target, home, model, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    owner = "recovery-check:" <> Tightbeam.Id.uuid4()

    try do
      case private_home(target, home, owner) do
        {:ok, private} -> launch(target, private, model, deadline)
        {:error, reason} -> {:inconclusive, reason}
      end
    after
      Sandbox.discard(target, owner)
    end
  end

  defp private_home(target, home, owner) do
    {:ok, Sandbox.reset_home(target, Antigravity, home, owner)}
  rescue
    error in RuntimeError ->
      {:error, "the private recovery home could not be made: #{Exception.message(error)}"}
  end

  # The launch's own refusals (pins, runtime, profile) stand for the check too.
  defp launch(target, home, model, deadline) do
    case Antigravity.prepare_launch(target, home, []) do
      {:ok, launch} ->
        config = launch[:antigravity_cli]

        with :ok <- options(target, config, deadline) do
          request(target, config, model, deadline)
        end

      {:error, %{message: message}} ->
        {:uncheckable, message}

      {:error, reason} ->
        {:uncheckable, describe(reason)}
    end
  end

  defp options(target, config, deadline) do
    case run(target, config, "recovery_help", %{}, deadline) do
      {:ok, %{"exit" => 0, "output" => output} = help} when is_binary(output) ->
        if options_present?(output <> "\n" <> Map.get(help, "error", "")),
          do: :ok,
          else: {:uncheckable, "required harness options are unavailable"}

      {:ok, %{"exit" => status}} when is_integer(status) ->
        {:uncheckable, "agy --help exited with status #{status}"}

      other ->
        helper_result(other)
    end
  end

  defp options_present?(help) do
    listed =
      @option
      |> Regex.scan(help, capture: :all_but_first)
      |> List.flatten()
      |> MapSet.new()

    Enum.all?(@required_options, &MapSet.member?(listed, &1))
  end

  defp request(target, config, model, deadline) do
    case run(target, config, "recovery_prompt", %{model: model, prompt: @prompt}, deadline) do
      {:ok, %{"exit" => status, "output" => output, "error" => error}}
      when is_integer(status) and is_binary(output) and is_binary(error) ->
        outcome(status, output, error, model)

      other ->
        helper_result(other)
    end
  end

  defp run(target, config, operation, fields, deadline) do
    case remaining(deadline) do
      timeout when timeout > 0 ->
        Antigravity.recovery_run(target, config, operation, fields, timeout)

      _ ->
        :deadline_passed
    end
  end

  defp helper_result({:ok, %{"timeout" => true}}),
    do: {:inconclusive, "the recovery request timed out"}

  defp helper_result(:deadline_passed), do: {:inconclusive, "the recovery check timed out"}
  defp helper_result({:ok, _other}), do: {:inconclusive, "the recovery helper gave no result"}
  defp helper_result({:error, {_code, detail}}), do: {:inconclusive, describe(detail)}
  defp helper_result({:error, reason}), do: {:inconclusive, describe(reason)}

  @doc false
  # `agy -p --output-format stream-json` prints one JSON event per line: an
  # `init` event whose `init.model` names the model in use when the run is
  # given `--model`, `step_update` events, and a closing `result` event with
  # `status`, `response` and, on failure, `error`. An unknown `--model` ends
  # the run with an `ERROR` result and no fallback. A model or agent failure
  # exits 3 with an `AGY_ERROR: {...}` line on stderr.
  #
  # Only the requested answer counts as room, from a run that reported exactly
  # one start naming the held model, ran no tool, and ended with one
  # `SUCCESS` result. Antigravity can report an exhausted quota as an ordinary
  # reply, and a soft-denied tool still exits 0, so neither exit 0 nor
  # `SUCCESS` is enough, and any quota notice, in the output or on stderr,
  # fails the check.
  def outcome(status, output, error, model) do
    events = events(output)
    inits = for %{"event" => "init", "init" => %{} = init} <- events, do: init
    results = for %{"event" => "result", "result" => %{} = result} <- events, do: result
    agy_error = agy_error(error)
    excerpt = fn -> excerpt(List.last(results), agy_error, output, error) end

    cond do
      quota?(output) or quota?(error) ->
        {:failed, excerpt.()}

      Regex.match?(@model_refused, error) or Regex.match?(@model_refused, output) ->
        {:uncheckable, excerpt.()}

      other = other_model(inits, model) ->
        {:uncheckable, "Antigravity ran #{other}, not #{model}"}

      status == 0 and is_nil(agy_error) ->
        case unanswered(inits, results, events, model) do
          nil -> {:succeeded, nil}
          reason -> {:inconclusive, reason}
        end

      status == 3 ->
        {:failed, excerpt.()}

      true ->
        {:inconclusive, "agy exited with status #{status}: #{excerpt.()}"}
    end
  end

  defp other_model(inits, model) do
    Enum.find_value(inits, fn
      %{"model" => other} when is_binary(other) and other != model -> other
      _init -> nil
    end)
  end

  # Why a run that exited 0 does not show room, or nil when it does.
  defp unanswered(inits, results, events, model) do
    cond do
      length(inits) != 1 -> "Antigravity did not report exactly one start"
      hd(inits)["model"] != model -> "Antigravity did not report #{model} as the model in use"
      Enum.any?(events, &tool_step?/1) -> "the recovery request ran or asked for a tool"
      length(results) != 1 -> "Antigravity did not report exactly one result"
      not answered?(hd(results)) -> "the recovery reply was not the requested answer"
      true -> nil
    end
  end

  defp tool_step?(%{"event" => "step_update", "step_update" => %{"step_type" => "tool"}}),
    do: true

  defp tool_step?(_event), do: false

  defp answered?(%{"status" => "SUCCESS", "response" => response} = result)
       when is_binary(response) do
    not Map.has_key?(result, "error") and not Map.has_key?(result, "finished_reason") and
      Map.get(result, "denied_actions") in [nil, []] and ok_reply?(response)
  end

  defp answered?(_result), do: false

  defp events(output) do
    output
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case JSON.decode(String.trim(line)) do
        {:ok, %{} = event} -> [event]
        _ -> []
      end
    end)
  end

  defp agy_error(error) do
    error
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find(&String.starts_with?(&1, "AGY_ERROR"))
  end

  defp excerpt(result, agy_error, output, error) do
    reply = if is_map(result), do: result["error"] || result["response"]

    text =
      cond do
        is_binary(agy_error) -> agy_error
        is_binary(reply) and String.trim(reply) != "" -> String.trim(reply)
        String.trim(error) != "" -> String.trim(error)
        true -> String.trim(output)
      end

    describe(text)
  end

  defp quota?(evidence) do
    match?(
      %{class: "rate-limit-dead"},
      Antigravity.failure_evidence(evidence, %{observed_at: System.system_time(:millisecond)})
    )
  end

  defp ok_reply?(text) do
    text =
      text
      |> String.trim()
      |> String.replace(~r/\A```(?:json)?\s*/, "")
      |> String.replace(~r/\s*```\z/, "")

    JSON.decode(text) == {:ok, %{"ok" => true}}
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp describe(reason) when is_binary(reason), do: ErrorDiagnostic.redact_text(reason)
  defp describe(reason), do: reason |> inspect() |> ErrorDiagnostic.redact_text()
end
