defmodule Tightbeam.RecognitionScriptKind do
  @moduledoc false
  # A follow-up kind whose replay outcome the test scripts through SQL. It
  # records one mark per replay that reached its transaction's commit.
  @behaviour Tightbeam.Recognition.Kind

  alias Tightbeam.DB.Txn

  def schema,
    do: """
    CREATE TABLE recognition_script(outcome TEXT NOT NULL, deferUntil INTEGER);
    CREATE TABLE recognized_marks(mark TEXT NOT NULL);
    INSERT INTO recognition_script(outcome) VALUES('ok');
    """

  @impl true
  def kind, do: "test-script"

  @impl true
  def version, do: 1

  @impl true
  def describe(:nothing_owed, _transitions), do: :none

  def describe(%{mark: mark}, _transitions),
    do: {:owe, "test:#{inspect(mark)}", %{"mark" => mark}}

  @impl true
  def replay(txn, 1, %{"mark" => mark}) do
    [[outcome, defer_until]] = Txn.q(txn, "SELECT outcome,deferUntil FROM recognition_script")
    Txn.q(txn, "INSERT INTO recognized_marks(mark) VALUES(?1)", [mark])

    case outcome do
      "ok" -> :ok
      "await" -> {:await_fact, "test-fact", mark}
      "defer" -> {:defer_until, defer_until}
      "raise" -> raise "scripted replay failure"
      # Failures that carry the row's own facts in their message or reason.
      "raise-facts" -> raise "scripted replay failure for #{mark}"
      "exit-facts" -> exit({:shutdown, mark})
      "unknown" -> :not_an_outcome
    end
  end
end
