defmodule Tightbeam.RecognitionRestartProbe do
  @moduledoc false
  # A follow-up whose only effect is one durable row, for restart tests that
  # replay it in a replacement database owner.
  alias Tightbeam.DB.Txn

  def ensure_table!(db) do
    :ok =
      Tightbeam.DB.execute(
        db,
        "CREATE TABLE IF NOT EXISTS recognition_restart_probe(id INTEGER PRIMARY KEY)"
      )
  end

  def recognize(txn, id) do
    Txn.q(txn, "INSERT INTO recognition_restart_probe(id) VALUES(?1)", [id])
    id
  end
end
