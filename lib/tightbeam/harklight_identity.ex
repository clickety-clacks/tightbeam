defmodule Tightbeam.HarklightIdentity do
  @moduledoc false
  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  # Keep the predecessor's global keys so its lifecycle writes still work after
  # a binary rollback. Scoped indexes support this build's conflict targets
  # without permitting duplicate sender/message bindings across accounts.
  def ensure_schema(db) do
    case DB.migration_transaction(db, :harklight_account_identity, [], [], fn txn ->
           :ok =
             Txn.exec(txn, """
             CREATE TABLE IF NOT EXISTS harklight_identity_migration (
               id INTEGER PRIMARY KEY CHECK(id=0)
             );
             """)

           case Txn.q(txn, "SELECT id FROM harklight_identity_migration") do
             [] ->
               :ok =
                 Txn.exec(txn, """
                 CREATE UNIQUE INDEX IF NOT EXISTS harklight_follow_message_ends_scoped
                   ON harklight_follow_message_ends(handle,senderId,messageId);
                 INSERT INTO harklight_identity_migration(id) VALUES(0);
                 """)

             [[0]] ->
               :ok
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
