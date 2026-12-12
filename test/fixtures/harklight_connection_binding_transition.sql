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
