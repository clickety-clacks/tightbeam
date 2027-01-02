defmodule Tightbeam.Harness.Antigravity.Recovery do
  @moduledoc false

  # DRAFT (one-shot route). Antigravity's recovery check: one headless
  # `agy -p` request to the held model (`--model`) with the held login, run by
  # the pinned runtime helper from a private home made the way a sandboxed
  # session's is (`Sandbox.reset_home/4`: sign-in and settings copied in,
  # nothing copied back) and removed afterwards. It is judged only by what
  # agy 1.5.22 documents for print mode: the exit code, the printed response
  # and the structured `AGY_ERROR` line it writes to stderr on a model or agent
  # API failure (exit 3).

  alias Tightbeam.{ErrorDiagnostic, Sandbox}
  alias Tightbeam.Harness.Antigravity

  @prompt ~s(Reply with exactly {"ok":true}.)
  @model_refused ~r/\b(?:unknown model|invalid model|no model named|unknown model id)\b/i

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
  catch
    :exit, reason ->
      {:inconclusive, "the Antigravity adapter exited (#{reason_class(reason)})"}
  end

  defp private_home(target, home, owner) do
    {:ok, Sandbox.reset_home(target, Antigravity, home, owner)}
  rescue
    error in RuntimeError ->
      {:error, "the private recovery home could not be made: #{Exception.message(error)}"}
  end

  defp launch(target, home, model, deadline) do
    # A refused placement (the feature off, an unverified runtime or profile)
    # is reported before anything runs; this starts no process.
    case Antigravity.prepare_launch(target, home, []) do
      {:ok, _launch} ->
        case remaining(deadline) do
          timeout when timeout > 5_000 ->
            target
            |> Antigravity.recovery_prompt(home, model, @prompt, timeout)
            |> result()

          _ ->
            {:inconclusive, "recovery check timed out before the route request"}
        end

      {:error, %{message: message}} ->
        {:uncheckable, message}

      {:error, reason} ->
        {:uncheckable, inspect(reason)}
    end
  end

  defp result({:ok, %{"timeout" => true}}),
    do: {:inconclusive, "the recovery request timed out"}

  defp result({:ok, %{"exit" => status, "output" => output, "error" => error}})
       when is_integer(status) and is_binary(output) and is_binary(error),
       do: outcome(status, output, error)

  defp result({:ok, _other}), do: {:inconclusive, "the recovery helper gave no result"}
  defp result({:error, {_code, detail}}), do: {:inconclusive, describe(detail)}
  defp result({:error, reason}), do: {:inconclusive, describe(reason)}

  @doc false
  # Only an ordinary answer counts as room. Antigravity can report an exhausted
  # quota as an ordinary reply, so any quota notice, in the reply or in
  # `AGY_ERROR`, fails the check.
  def outcome(status, output, error) do
    text = String.trim(output)

    cond do
      quota?(output) or quota?(error) ->
        {:failed, excerpt(text, error)}

      Regex.match?(@model_refused, error) or Regex.match?(@model_refused, text) ->
        {:uncheckable, excerpt(text, error)}

      status == 0 and not String.contains?(error, "AGY_ERROR") and ok_reply?(text) ->
        {:succeeded, nil}

      status == 0 ->
        {:inconclusive, "the recovery reply was not the requested answer"}

      # A model or agent API failure: the structured AGY_ERROR line.
      status == 3 ->
        {:failed, excerpt(text, error)}

      true ->
        {:inconclusive, "agy exited with status #{status}: #{excerpt(text, error)}"}
    end
  end

  defp excerpt(text, error) do
    line =
      error
      |> String.split("\n")
      |> Enum.find(&String.starts_with?(&1, "AGY_ERROR"))

    line || if(text != "", do: text, else: String.trim(error))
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
      |> String.replace(~r/\A```(?:json)?\s*/, "")
      |> String.replace(~r/\s*```\z/, "")

    JSON.decode(text) == {:ok, %{"ok" => true}}
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp describe(reason) when is_binary(reason), do: ErrorDiagnostic.redact_text(reason)
  defp describe(reason), do: reason |> inspect() |> ErrorDiagnostic.redact_text()

  defp reason_class(reason) when is_atom(reason), do: reason
  defp reason_class({tag, _detail}) when is_atom(tag), do: tag
  defp reason_class(_reason), do: :unclassified
end
