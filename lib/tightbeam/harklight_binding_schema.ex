defmodule Tightbeam.HarklightBindingSchema do
  @moduledoc false
  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  # The payload already records the connection. Missing and JSON null both
  # mean the default connection; no sentinel can collide with a named account.
  # Keep the historical bootstrap DDL in the component owners. This exact,
  # marker-selected transition copies all rows and commits the new keys at once.
  def ensure_schema(db) do
    case DB.migration_transaction(db, :harklight_connection_binding, [], [], fn txn ->
           :ok =
             Txn.exec(txn, """
             CREATE TABLE IF NOT EXISTS harklight_connection_binding_migration (
               id INTEGER PRIMARY KEY CHECK(id=0),
               appliedAt INTEGER NOT NULL CHECK(appliedAt >= 0)
             )
             """)

           case Txn.q(txn, "SELECT id,appliedAt FROM harklight_connection_binding_migration") do
             [] ->
               :ok =
                 Txn.exec(txn, """
                 DROP INDEX IF EXISTS harklight_send_bound_request;
                 CREATE UNIQUE INDEX harklight_send_bound_request
                   ON harklight_send_operations(senderId,messageId)
                   WHERE state='bound' AND (CASE WHEN json_valid(payload) THEN json_extract(payload,'$.account') END) IS NULL;
                 CREATE UNIQUE INDEX harklight_send_bound_account_request
                   ON harklight_send_operations((CASE WHEN json_valid(payload) THEN json_extract(payload,'$.account') END),senderId,messageId)
                   WHERE state='bound' AND (CASE WHEN json_valid(payload) THEN json_extract(payload,'$.account') END) IS NOT NULL;
                 CREATE TABLE harklight_wake_requests_connection (
                   senderId TEXT NOT NULL,
                   messageId TEXT NOT NULL,
                   handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle),
                   PRIMARY KEY(handle,senderId,messageId)
                 );
                 INSERT INTO harklight_wake_requests_connection SELECT * FROM harklight_wake_requests;
                 DROP TABLE harklight_wake_requests;
                 ALTER TABLE harklight_wake_requests_connection RENAME TO harklight_wake_requests;
                 CREATE INDEX harklight_wake_requests_handle ON harklight_wake_requests(handle);
                 CREATE TABLE harklight_subscription_ends_connection (
                   senderId TEXT NOT NULL,
                   messageId TEXT NOT NULL,
                   handle TEXT NOT NULL,
                   opId TEXT NOT NULL,
                   replacementId TEXT,
                   state TEXT NOT NULL CHECK(state IN ('ended','open')),
                   acknowledgment TEXT NOT NULL CHECK(acknowledgment IN ('not_needed','pending','acknowledged','failed')),
                   ackEventId TEXT,
                   reason TEXT,
                   PRIMARY KEY(handle,senderId,messageId)
                 );
                 INSERT INTO harklight_subscription_ends_connection SELECT * FROM harklight_subscription_ends;
                 DROP TABLE harklight_subscription_ends;
                 ALTER TABLE harklight_subscription_ends_connection RENAME TO harklight_subscription_ends;
                 CREATE TABLE harklight_follow_message_ends_connection (
                   senderId TEXT NOT NULL,
                   messageId TEXT NOT NULL,
                   handle TEXT NOT NULL,
                   opId TEXT NOT NULL,
                   replacementId TEXT,
                   endedBySessionKey TEXT,
                   endKind TEXT NOT NULL CHECK(endKind IN ('retracted','superseded','terminal')),
                   PRIMARY KEY(handle,senderId,messageId)
                 );
                 INSERT INTO harklight_follow_message_ends_connection SELECT * FROM harklight_follow_message_ends;
                 DROP TABLE harklight_follow_message_ends;
                 ALTER TABLE harklight_follow_message_ends_connection RENAME TO harklight_follow_message_ends;
                 """)

               Txn.q(txn, "INSERT INTO harklight_connection_binding_migration VALUES(0,?1)", [
                 System.system_time(:millisecond)
               ])

               :ok

             [[0, applied_at]] when is_integer(applied_at) and applied_at >= 0 ->
               :ok

             rows ->
               raise Tightbeam.Schema.ShapeError,
                 message: "incompatible_harklight_connection_binding_migration: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def ensure_item_schema(db) do
    case DB.migration_transaction(db, :harklight_connection_item_ids, [], [], fn txn ->
           :ok =
             Txn.exec(txn, """
             CREATE TABLE IF NOT EXISTS harklight_connection_item_ids_migration (
               id INTEGER PRIMARY KEY CHECK(id=0), appliedAt INTEGER NOT NULL CHECK(appliedAt >= 0)
             )
             """)

           case Txn.q(txn, "SELECT id,appliedAt FROM harklight_connection_item_ids_migration") do
             [] ->
               :ok =
                 Txn.exec(txn, """
                 CREATE TABLE harklight_item_ids_connection (
                   handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle),
                   senderId TEXT NOT NULL, messageId TEXT NOT NULL, itemId TEXT NOT NULL,
                   PRIMARY KEY(handle,senderId,messageId)
                 );
                 INSERT INTO harklight_item_ids_connection SELECT * FROM harklight_item_ids;
                 DROP TABLE harklight_item_ids;
                 ALTER TABLE harklight_item_ids_connection RENAME TO harklight_item_ids;
                 """)

               Txn.q(txn, "INSERT INTO harklight_connection_item_ids_migration VALUES(0,?1)", [
                 System.system_time(:millisecond)
               ])

               :ok

             [[0, at]] when is_integer(at) and at >= 0 ->
               :ok

             rows ->
               raise Tightbeam.Schema.ShapeError,
                 message: "incompatible_harklight_connection_item_ids: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end
end
