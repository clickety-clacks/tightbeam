defmodule Tightbeam.HarklightIdentity do
  @moduledoc false
  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  # The account is already saved on every send. Conversations retain that
  # account, so dependent message keys can use their existing handle.
  # The bridge and the first widening shared a marker. Use a distinct marker
  # and inspect their distinguishing key once so widened tables are not rebuilt.
  def ensure_schema(db) do
    case DB.migration_transaction(db, :harklight_account_identity, [], [], fn txn ->
           :ok =
             Txn.exec(txn, """
             CREATE TABLE IF NOT EXISTS harklight_account_keys_v2 (
               id INTEGER PRIMARY KEY CHECK(id=0)
             );
             """)

           case Txn.q(txn, "SELECT id FROM harklight_account_keys_v2") do
             [] ->
               if Txn.q(
                    txn,
                    "SELECT name FROM pragma_table_info('harklight_wake_requests') WHERE pk > 0 ORDER BY pk"
                  ) !=
                    [["handle"], ["senderId"], ["messageId"]] do
                 :ok =
                   Txn.exec(txn, """
                   DROP INDEX IF EXISTS harklight_send_bound_request;
                   CREATE UNIQUE INDEX harklight_send_bound_request
                     ON harklight_send_operations(
                       CASE WHEN json_valid(payload) THEN COALESCE(json_extract(payload,'$.account'),'') END,
                       senderId,messageId);

                   CREATE TABLE harklight_wake_requests_scoped (
                     senderId TEXT NOT NULL,
                     messageId TEXT NOT NULL,
                     handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle),
                     PRIMARY KEY(handle,senderId,messageId)
                   );
                   INSERT INTO harklight_wake_requests_scoped SELECT * FROM harklight_wake_requests;
                   DROP TABLE harklight_wake_requests;
                   ALTER TABLE harklight_wake_requests_scoped RENAME TO harklight_wake_requests;
                   CREATE INDEX harklight_wake_requests_handle ON harklight_wake_requests(handle);

                   CREATE TABLE harklight_subscription_ends_scoped (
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
                   INSERT INTO harklight_subscription_ends_scoped SELECT * FROM harklight_subscription_ends;
                   DROP TABLE harklight_subscription_ends;
                   ALTER TABLE harklight_subscription_ends_scoped RENAME TO harklight_subscription_ends;

                   DROP INDEX IF EXISTS harklight_follow_message_ends_scoped;
                   CREATE TABLE harklight_follow_message_ends_scoped (
                     senderId TEXT NOT NULL,
                     messageId TEXT NOT NULL,
                     handle TEXT NOT NULL,
                     opId TEXT NOT NULL,
                     replacementId TEXT,
                     endedBySessionKey TEXT,
                     endKind TEXT NOT NULL CHECK(endKind IN ('retracted','superseded','terminal')),
                     PRIMARY KEY(handle,senderId,messageId)
                   );
                   INSERT INTO harklight_follow_message_ends_scoped SELECT * FROM harklight_follow_message_ends;
                   DROP TABLE harklight_follow_message_ends;
                   ALTER TABLE harklight_follow_message_ends_scoped RENAME TO harklight_follow_message_ends;
                   """)
               end

               Txn.exec(txn, "INSERT INTO harklight_account_keys_v2(id) VALUES(0);")

             [[0]] ->
               :ok
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
