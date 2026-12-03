defmodule Tightbeam.Recognition.RowCommitEffects do
  @moduledoc """
  Follow-up kind `row-commit-effects`: run the row-commit reactions (rule
  notices, filing remedies and dependency-wait recognition) for the transitions
  a commit recorded.

  Facts, version 1: `%{"transitions" => [encoded transition]}`. The source is
  the committed rows the transitions describe, as `domain:row_id` pairs.
  """

  @behaviour Tightbeam.Recognition.Kind

  alias Tightbeam.Recognition.TransitionCodec

  @impl true
  def kind, do: "row-commit-effects"

  # Version 1: the commit's transitions, replayed as recorded.
  # Version 2 (only rows an older build must keep rather than carry out):
  #   * transitions whose owner is deferred to replay, because the commit could
  #     not resolve it, for example an assignment whose holder record is gone;
  #   * a follow-up whose transitions could not be built at all, with the
  #     sanitised cause, which fails at every replay.
  @impl true
  def version, do: 2

  @impl true
  def describe(_result, []), do: :none

  def describe(_result, transitions) do
    source = Enum.map_join(transitions, ",", &"#{&1[:domain]}:#{&1[:row_id]}")
    version = if Enum.any?(transitions, &deferred_owner?/1), do: 2, else: 1
    {:owe, source, %{"transitions" => TransitionCodec.encode!(transitions)}, version}
  end

  @impl true
  def replay(txn, 1, %{"transitions" => transitions}) when is_list(transitions) do
    Tightbeam.Wakes.row_commit_in_txn(txn, TransitionCodec.decode!(transitions))
  end

  def replay(txn, 2, %{"transitions" => transitions}) when is_list(transitions) do
    resolved =
      transitions
      |> TransitionCodec.decode!()
      |> Enum.map(&resolve_owner(txn, &1))

    Tightbeam.Wakes.row_commit_in_txn(txn, resolved)
  end

  def replay(_txn, 2, %{"unbuildable" => cause}),
    do: raise(unbuildable_failure(cause))

  # The owner is looked up at replay exactly as the closure looked it up after
  # the commit: while the holder is missing it fails, and the row retries.
  defp resolve_owner(
         txn,
         %{owner_user_id: %{deferred: "assignment-holder-owner", assignment_id: id}} = transition
       )
       when is_binary(id),
       do: %{transition | owner_user_id: Tightbeam.Assignments.holder_owner_in_txn(txn, id)}

  defp resolve_owner(_txn, transition), do: transition

  defp deferred_owner?(%{owner_user_id: %{deferred: _}}), do: true
  defp deferred_owner?(_transition), do: false

  # Stored fields are checked before they reach a log or a failure record.
  defp unbuildable_failure(cause) do
    class = safe(cause, "class", ~r/\A[A-Za-z][A-Za-z0-9_.]{0,79}\z/) || "unknown"
    code = safe(cause, "code", ~r/\A[a-z0-9][a-z0-9:._-]{0,79}\z/)

    %Tightbeam.Recognition.Failure{
      code: "unbuildable:" <> class,
      cause: code,
      message: "the follow-up could not be built when its change committed"
    }
  end

  defp safe(%{} = cause, key, pattern) do
    case Map.get(cause, key) do
      value when is_binary(value) -> if value =~ pattern, do: value
      _ -> nil
    end
  end

  defp safe(_cause, _key, _pattern), do: nil
end
