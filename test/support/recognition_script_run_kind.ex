defmodule Tightbeam.RecognitionScriptRunKind do
  @moduledoc false
  # A follow-up kind that carries its work out outside any transaction. Its
  # outcome is scripted through the same SQL table as RecognitionScriptKind.
  @behaviour Tightbeam.Recognition.Kind

  alias Tightbeam.DB

  @impl true
  def kind, do: "test-script-run"

  @impl true
  def version, do: 1

  @impl true
  def describe(%{mark: mark}, _transitions),
    do: {:owe, "test-run:#{inspect(mark)}", %{"mark" => mark}}

  def describe(_result, _transitions), do: :none

  @impl true
  def run(db, _id, 1, %{"mark" => mark}) do
    {:ok, [[outcome]]} = DB.query(db, "SELECT outcome FROM recognition_script")

    case outcome do
      "ok" -> :ok
      # Ends the handler's process without a reply or an exception.
      "exit-normal" -> Process.exit(self(), :normal)
      # An unexpected outcome that carries the row's facts.
      "unknown-facts" -> {:error, mark}
      # Never replies, so only the deadline ends it.
      "hang" -> receive(do: (:never -> :ok))
    end
  end
end
