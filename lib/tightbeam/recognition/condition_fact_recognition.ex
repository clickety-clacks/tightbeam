defmodule Tightbeam.Recognition.ConditionFactRecognition do
  @moduledoc """
  Follow-up kind `condition-fact-recognition`: run the row-commit reactions for
  the transitions a commit recorded, recognize the condition facts it filed,
  and deliver what that recognition owes outside the transaction.

  Facts, version 1: `%{"transitions" => [encoded transition], "factIds" =>
  [integer]}`. The fact ids are the ones the committing site recognizes; they
  cannot be derived from the transitions, because a site may recognize a fact
  it did not file in this commit, or file one it does not recognize. The
  source is the transitions' `domain:row_id` pairs and each recognized fact.

  The fired wakes, their turns and receipts commit with the replay, once.
  Delivery (publishing the message, nudging the lane) follows that commit and
  is best effort: inline the caller makes it, on retry `deliver/2` does. If
  the process stops in between it runs zero times, and a replay recognizes
  nothing again, because recognition is idempotent.
  """

  @behaviour Tightbeam.Recognition.Kind

  alias Tightbeam.Recognition.{Owed, TransitionCodec}

  @impl true
  def kind, do: "condition-fact-recognition"

  @impl true
  def version, do: 1

  @impl true
  def describe(%Owed{fact_ids: fact_ids}, transitions) when is_list(fact_ids) do
    if transitions == [] and fact_ids == [] do
      :none
    else
      source =
        Enum.map(transitions, &"#{&1[:domain]}:#{&1[:row_id]}") ++
          Enum.map(fact_ids, &"condition_fact:#{&1}")

      {:owe, Enum.join(source, ","),
       %{"transitions" => TransitionCodec.encode!(transitions), "factIds" => fact_ids}}
    end
  end

  # A follow-up whose transitions could not be built when its change committed
  # fails at every replay with its stored cause.
  @impl true
  def replay(_txn, 1, %{"unbuildable" => cause}),
    do: raise(Tightbeam.Recognition.Failure.unbuildable(cause))

  def replay(txn, 1, %{"transitions" => transitions, "factIds" => fact_ids})
      when is_list(transitions) and is_list(fact_ids) do
    Tightbeam.Wakes.row_commit_in_txn(txn, TransitionCodec.decode!(transitions))
    {:deliver, Enum.flat_map(fact_ids, &Tightbeam.ConditionFacts.recognize_in_txn(txn, &1))}
  end

  @impl true
  def deliver(db, deliveries), do: Tightbeam.ConditionFacts.complete_deliveries(db, deliveries)
end
