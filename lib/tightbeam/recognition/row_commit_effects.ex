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

  @impl true
  def version, do: 1

  @impl true
  def describe(_result, []), do: :none

  def describe(_result, transitions) do
    source = Enum.map_join(transitions, ",", &"#{&1[:domain]}:#{&1[:row_id]}")
    {:owe, source, %{"transitions" => TransitionCodec.encode!(transitions)}}
  end

  @impl true
  def replay(txn, 1, %{"transitions" => transitions}) when is_list(transitions) do
    Tightbeam.Wakes.row_commit_in_txn(txn, TransitionCodec.decode!(transitions))
  end
end
