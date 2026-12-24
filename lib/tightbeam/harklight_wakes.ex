defmodule Tightbeam.HarklightWakes do
  @moduledoc """
  Routes filtered Harklight changes to durable Tightbeam wakes. Tightbeam
  checkpoints its own capture independently of the Agent CLI's journal.
  """

  use GenServer
  require Logger

  alias Tightbeam.{
    DB,
    ErrorDiagnostic,
    HarklightAccounts,
    HarklightAgent,
    HarklightCompatibility,
    HarklightFailures,
    HarklightFeedPosition,
    HarklightHoldReason,
    HarklightItemIds,
    HarklightLifecycle,
    HarklightUserAccounts,
    Org,
    Placement,
    Supervision,
    Wakes
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.HarklightFeedCustody, as: FeedCustody
  alias Tightbeam.HarklightListenerOutage, as: Outage

  @feed_state_retry_delays [250, 500, 1_000, 2_000, 5_000, 10_000, 30_000]
  @feed_read_retry_delay 250
  # While the database owner refuses work as overloaded, listener writes that
  # are retried back off together, from the ordinary retry delay up to this.
  @overload_backoff_max 30_000
  # A focus event can reach every listener at once. Each listener spreads its
  # outage completion over this window, and retries an overloaded one with
  # the same bounded backoff, instead of all writing to the owner together.
  @outage_finish_spread 2_000
  @feed_manager_call_timeout 30_000
  @owner_restart_limit 3
  @retry_delays [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 64_000, 128_000, 300_000]

  # Recoveries of reported outages are gathered this long and told together.
  @recovery_gather_delay 60_000

  # A feed that stays up this long after catching up has recovered. Focus
  # records need a separate grant, so a quiet feed may never confirm itself.
  @feed_steady_delay 60_000

  # STOPGAP until the gateway follows one Harklight stream per account. A
  # conversation is listened to while something can still arrive in it. Once
  # every request in it has ended, that is only Chat, and Harklight Server
  # 0.2.45 and newer closes Chat ten minutes after a message ends. The rest of
  # this delay is grace for clock difference and a Chat sent at the last moment.
  # After it the conversation is complete: its listener stops and its position
  # is kept, and a new request in it starts listening again from there.
  @quiet_after 15 * 60_000

  # When a request ended, by Tightbeam's own records: its captured terminal, or
  # the committed retraction or replacement that ended it. 0 while it is open.
  @request_ended_sql """
  max(
    COALESCE((SELECT max(e.capturedAt) FROM harklight_wake_entries e
      WHERE e.handle=r.handle AND e.senderId=r.senderId AND e.messageId=r.messageId
        AND e.entryKind='terminal'),0),
    COALESCE((SELECT max(e.capturedAt) FROM harklight_wake_suppressed_entries e
      WHERE e.handle=r.handle AND e.senderId=r.senderId AND e.messageId=r.messageId
        AND e.entryKind='terminal'),0),
    COALESCE((SELECT max(o.updatedAt) FROM harklight_subscription_ends s
      JOIN harklight_send_operations o ON o.opId=s.opId
      WHERE s.senderId=r.senderId AND s.messageId=r.messageId AND s.handle=r.handle AND s.state='ended'),0))
  """

  # When the last request of conversation `h` ended. NULL while one is open, a
  # send to it has not settled, or it has no request.
  @conversation_ended_sql """
  (CASE WHEN h.handle IN (
     SELECT json_extract(s.payload,'$.request.session_handle')
     FROM harklight_send_operations s
     LEFT JOIN harklight_command_results c ON c.opId=s.opId
     WHERE s.state='pending' AND s.attemptedAt IS NOT NULL AND c.opId IS NULL
       AND json_extract(s.payload,'$.request.protocol')=2)
   THEN NULL
   ELSE (SELECT CASE WHEN min(#{@request_ended_sql})>0 THEN max(#{@request_ended_sql}) END
     FROM harklight_wake_requests r WHERE r.handle=h.handle) END)
  """

  # On the shared stream: when nothing more can arrive in conversation `h`. For
  # each message that is the time the Server closes Chat on it, which the
  # Server gives on the message's terminal row; this gateway has captured that
  # row, or the stream keeps it. A message that ended with no such time, from a
  # Server older than the one that gives it or by a retraction, takes the
  # stopgap delay ?Q after its end instead. NULL while a message is open, a send
  # to the conversation has not settled, or it has no request. NULL too while
  # the stream keeps a row for a conversation that still has someone to give it
  # to, or may get someone: only a conversation whose session is retired, with
  # no follower left, is finished with rows kept.
  @conversation_closes_sql """
  (CASE WHEN h.handle IN (
     SELECT json_extract(s.payload,'$.request.session_handle')
     FROM harklight_send_operations s
     LEFT JOIN harklight_command_results c ON c.opId=s.opId
     WHERE s.state='pending' AND s.attemptedAt IS NOT NULL AND c.opId IS NULL
       AND json_extract(s.payload,'$.request.protocol')=2)
   THEN NULL
   WHEN EXISTS(SELECT 1 FROM harklight_account_feed_kept k WHERE k.handle=h.handle)
     AND NOT (
       EXISTS(SELECT 1 FROM sessions s
         WHERE s.sessionKey=COALESCE(h.currentReceiverSessionKey,h.sessionKey)
           AND s.state='retired')
       AND NOT EXISTS(SELECT 1 FROM harklight_wake_follows f
         JOIN sessions s ON s.sessionKey=f.sessionKey
         WHERE f.handle=h.handle AND f.state='open' AND s.state='active'))
   THEN NULL
   ELSE (SELECT CASE WHEN count(*)=count(c.at) THEN max(c.at) END FROM (
     SELECT COALESCE(
       NULLIF(max(
         COALESCE((SELECT max(json_extract(e.rawLine,'$.data.chat.closes_at_ms'))
           FROM harklight_wake_entries e
           WHERE e.handle=r.handle AND e.senderId=r.senderId AND e.messageId=r.messageId
             AND e.entryKind='terminal'),0),
         COALESCE((SELECT max(json_extract(e.rawLine,'$.data.chat.closes_at_ms'))
           FROM harklight_wake_suppressed_entries e
           WHERE e.handle=r.handle AND e.senderId=r.senderId AND e.messageId=r.messageId
             AND e.entryKind='terminal'),0),
         COALESCE((SELECT max(json_extract(k.row,'$.data.chat.closes_at_ms'))
           FROM harklight_account_feed_kept k
           WHERE k.handle=r.handle AND k.kind='message'
             AND json_extract(k.row,'$.data.item_id')=r.messageId),0)),0),
       NULLIF(max(
         #{@request_ended_sql},
         COALESCE((SELECT max(json_extract(k.row,'$.data.terminal.at_ms'))
           FROM harklight_account_feed_kept k
           WHERE k.handle=r.handle AND k.kind='message'
             AND json_extract(k.row,'$.data.item_id')=r.messageId),0)),0)+?Q) AS at
     FROM harklight_wake_requests r WHERE r.handle=h.handle) c) END)
  """

  # A conversation an agent started with its own harklight-agent. That Agent's
  # reply service brings every entry, so Tightbeam does not listen to it.
  @direct_sql "EXISTS(SELECT 1 FROM harklight_direct_conversations d WHERE d.handle=h.handle)"

  # A conversation the stream may finish: one it follows, or would follow if
  # its session were there, and that nothing stopped or paused by choice. One
  # in an outage has not been read since the stream stopped, and is finished
  # after the stream is back.
  @closable_sql """
  h.state IN ('active','unavailable')
  AND NOT EXISTS(SELECT 1 FROM harklight_feed_stops s WHERE s.handle=h.handle)
  AND NOT EXISTS(SELECT 1 FROM harklight_feed_pauses p WHERE p.handle=h.handle)
  AND NOT EXISTS(SELECT 1 FROM harklight_listener_outages o WHERE o.handle=h.handle)
  AND NOT #{@direct_sql}
  """

  @max_diagnostic_lines 3
  @max_diagnostic_line_chars 240
  @max_diagnostic_chars 768

  @reported_agent_errors ~w(identity_revoked missing_journal configuration_error
    not_found forbidden operation_conflict invalid_field unsupported_version
    feed_gap feed_conflict invalid_notice invalid_response feed_refused internal_error
    feed_custody_uncertain)
  @reported_record_errors ~w(cli_missing event_identity_invalid event_identity_mismatch
    event_order_invalid invalid_listener_line unexpected_feed_record cursor_expired)
  @transport_failure_codes ~w(transport_error timeout)

  @ddl """
  CREATE TABLE IF NOT EXISTS harklight_send_operations (
    opId TEXT PRIMARY KEY,
    sessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    host TEXT NOT NULL,
    payload TEXT NOT NULL,
    result TEXT,
    handle TEXT,
    senderId TEXT,
    messageId TEXT,
    attemptedAt INTEGER,
    state TEXT NOT NULL CHECK(state IN ('pending','bound')),
    createdAt INTEGER NOT NULL,
    updatedAt INTEGER NOT NULL,
    CHECK ((state='pending' AND result IS NULL AND handle IS NULL AND senderId IS NULL AND messageId IS NULL)
       OR (state='bound' AND result IS NOT NULL AND handle IS NOT NULL AND senderId IS NOT NULL AND messageId IS NOT NULL))
  );
  CREATE INDEX IF NOT EXISTS harklight_send_operations_bound_handle
    ON harklight_send_operations(handle,createdAt) WHERE state='bound';
  CREATE TABLE IF NOT EXISTS harklight_pending_supersedes (
    opId TEXT NOT NULL REFERENCES harklight_send_operations(opId),
    senderId TEXT NOT NULL,
    messageId TEXT NOT NULL,
    PRIMARY KEY(opId,senderId,messageId)
  );
  CREATE INDEX IF NOT EXISTS harklight_pending_supersedes_target
    ON harklight_pending_supersedes(senderId,messageId,opId);
  CREATE TABLE IF NOT EXISTS harklight_wake_handles (
    handle TEXT PRIMARY KEY,
    sessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    host TEXT NOT NULL,
    vendorSessionId TEXT,
    state TEXT NOT NULL CHECK(state IN ('active','complete','unavailable')),
    lastCursor INTEGER NOT NULL DEFAULT 0,
    lastError TEXT,
    createdAt INTEGER NOT NULL,
    updatedAt INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS harklight_feed_checkpoints (
    handle TEXT PRIMARY KEY REFERENCES harklight_wake_handles(handle),
    rev INTEGER NOT NULL CHECK(rev >= 0)
  );
  CREATE TABLE IF NOT EXISTS harklight_feed_launches (
    handle TEXT PRIMARY KEY REFERENCES harklight_wake_handles(handle),
    owner TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS harklight_feed_stops (
    handle TEXT PRIMARY KEY REFERENCES harklight_wake_handles(handle)
  );
  CREATE TABLE IF NOT EXISTS harklight_feed_pauses (
    handle TEXT PRIMARY KEY REFERENCES harklight_wake_handles(handle),
    diagnostic TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS harklight_wake_requests (
    senderId TEXT NOT NULL,
    messageId TEXT NOT NULL,
    handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle),
    PRIMARY KEY(senderId,messageId)
  );
  CREATE TABLE IF NOT EXISTS harklight_wake_follows (
    followId TEXT PRIMARY KEY,
    sessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    kind TEXT NOT NULL CHECK(kind IN ('message','conversation')),
    handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle),
    senderId TEXT,
    messageId TEXT NOT NULL,
    state TEXT NOT NULL CHECK(state IN ('open','ended')),
    createdAt INTEGER NOT NULL,
    endedAt INTEGER,
    CHECK ((kind='conversation' AND senderId IS NULL AND messageId='') OR
           (kind='message' AND senderId IS NOT NULL AND messageId<>''))
  );
  CREATE UNIQUE INDEX IF NOT EXISTS harklight_wake_follows_open
    ON harklight_wake_follows(sessionKey,kind,handle,messageId) WHERE state='open';
  CREATE TABLE IF NOT EXISTS harklight_agent_captures (
    connectionId TEXT NOT NULL,
    eventId TEXT NOT NULL,
    opId TEXT NOT NULL REFERENCES harklight_send_operations(opId),
    envelope TEXT NOT NULL,
    PRIMARY KEY(connectionId,eventId)
  );
  CREATE TABLE IF NOT EXISTS harklight_direct_conversations (
    handle TEXT PRIMARY KEY REFERENCES harklight_wake_handles(handle),
    connectionId TEXT NOT NULL,
    account TEXT
  );
  CREATE TABLE IF NOT EXISTS harklight_wake_entries (
    handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle),
    eventId TEXT NOT NULL,
    feedCursor INTEGER NOT NULL,
    senderId TEXT NOT NULL,
    messageId TEXT NOT NULL,
    requestRevision INTEGER,
    entryKind TEXT NOT NULL,
    entryAuthor TEXT NOT NULL,
    rawLine TEXT NOT NULL,
    wakeId TEXT NOT NULL UNIQUE REFERENCES wakes(wakeId),
    capturedAt INTEGER NOT NULL,
    PRIMARY KEY(handle,eventId),
    UNIQUE(handle,feedCursor)
  );
  CREATE TABLE IF NOT EXISTS harklight_wake_deliveries (
    handle TEXT NOT NULL,
    eventId TEXT NOT NULL,
    sessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    wakeId TEXT NOT NULL UNIQUE REFERENCES wakes(wakeId),
    PRIMARY KEY(handle,eventId,sessionKey),
    FOREIGN KEY(handle,eventId) REFERENCES harklight_wake_entries(handle,eventId)
  );
  CREATE TABLE IF NOT EXISTS harklight_wake_suppressed_entries (
    handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle),
    eventId TEXT NOT NULL,
    feedCursor INTEGER NOT NULL,
    senderId TEXT NOT NULL,
    messageId TEXT NOT NULL,
    requestRevision INTEGER,
    entryKind TEXT NOT NULL,
    entryAuthor TEXT NOT NULL,
    rawLine TEXT NOT NULL,
    capturedAt INTEGER NOT NULL,
    PRIMARY KEY(handle,eventId),
    UNIQUE(handle,feedCursor)
  );
  CREATE INDEX IF NOT EXISTS harklight_wake_requests_handle
    ON harklight_wake_requests(handle);
  CREATE INDEX IF NOT EXISTS harklight_wake_follows_handle
    ON harklight_wake_follows(handle,state,kind,messageId);
  CREATE INDEX IF NOT EXISTS harklight_wake_deliveries_session
    ON harklight_wake_deliveries(sessionKey,handle,eventId);
  """

  @pending_open_ddl """
  CREATE TABLE IF NOT EXISTS harklight_pending_opens (
    handle TEXT PRIMARY KEY REFERENCES harklight_wake_handles(handle),
    rev INTEGER,
    token TEXT,
    resumed INTEGER NOT NULL DEFAULT 0,
    stopped INTEGER NOT NULL DEFAULT 0,
    expired INTEGER,
    CHECK ((rev IS NULL) = (token IS NULL))
  );
  """

  @earlier_unopened_sql HarklightFeedPosition.earlier_unopened_sql()

  # A migration rule, not a stop: such a conversation opens only by explicit
  # retry. Once chosen, its open continues by itself. Set this to "0" to drop
  # the rule.
  @pending_first_open_held_sql """
  (#{@earlier_unopened_sql}
   AND NOT EXISTS(SELECT 1 FROM harklight_pending_opens o WHERE o.handle=h.handle)
   AND NOT EXISTS(SELECT 1 FROM harklight_scoped_resumes p WHERE p.handle=h.handle))
  """

  @first_open_pending "harklight_first_open_pending"
  @pending_stopped "harklight_pending_open_stopped"

  # Why a conversation is not opened by itself. Other recorded stops and pauses
  # recover.
  @pending_choice_sql """
  CASE
    WHEN EXISTS(SELECT 1 FROM harklight_pending_opens o WHERE o.handle=h.handle AND o.stopped=1)
      THEN '#{@pending_stopped}'
    WHEN #{@pending_first_open_held_sql} THEN '#{@first_open_pending}'
  END
  """

  @scoped_resume_choice_sql """
  CASE
    WHEN EXISTS(SELECT 1 FROM harklight_scoped_resumes p WHERE p.handle=h.handle)
    THEN CASE WHEN h.lastError='pending_token_invalid' THEN '#{@pending_stopped}' END
    WHEN #{@earlier_unopened_sql} THEN '#{@first_open_pending}'
  END
  """

  defp pending_open_enabled?,
    do: Tightbeam.FeatureFlags.read(:harklight_pending_open_enabled)

  # A conversation that listens by itself: held and stopped ones keep their
  # record until their own recovery, and one in an outage has not been read
  # since the outage began.
  defp unheld_sql do
    """
    h.state='active' AND #{choice_sql()} IS NULL
    AND NOT EXISTS(SELECT 1 FROM harklight_feed_stops s WHERE s.handle=h.handle)
    AND NOT EXISTS(SELECT 1 FROM harklight_feed_pauses p WHERE p.handle=h.handle)
    AND NOT EXISTS(SELECT 1 FROM harklight_listener_outages o WHERE o.handle=h.handle)
    AND NOT #{@direct_sql}
    """
  end

  defp first_open_held_sql do
    "#{choice_sql()}='#{@first_open_pending}'"
  end

  defp choice_sql do
    if pending_open_enabled?() do
      @pending_choice_sql
    else
      @scoped_resume_choice_sql
    end
  end

  @uuid4 ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

  def ensure_schema(db \\ DB) do
    with :ok <- DB.execute(db, @ddl),
         :ok <- ensure_pending_open_schema(db),
         :ok <- HarklightItemIds.ensure_schema(db),
         :ok <- Outage.ensure_schema(db),
         :ok <- Tightbeam.HarklightFocus.ensure_schema(db),
         :ok <- HarklightFailures.ensure_schema(db),
         :ok <- HarklightLifecycle.ensure_schema(db),
         :ok <- Tightbeam.HarklightIdentity.ensure_schema(db),
         :ok <- Tightbeam.HarklightUserAccounts.ensure_schema(db),
         :ok <- Tightbeam.HarklightReceipts.ensure_schema(db),
         :ok <- Tightbeam.HarklightBriefings.ensure_schema(db),
         :ok <- Tightbeam.HarklightBounces.ensure_schema(db),
         :ok <- Tightbeam.HarklightHub.ensure_schema(db) do
      backfill_pending_supersedes(db)
    end
  end

  defp ensure_pending_open_schema(db) do
    pending? = pending_open_enabled?() or Tightbeam.HarklightHub.enabled?()

    DB.transaction(db, fn txn ->
      tables =
        Txn.q(txn, """
        SELECT name FROM sqlite_schema
        WHERE name IN ('harklight_account_feeds','harklight_scoped_resumes')
        """)

      had_shared_feed? = ["harklight_account_feeds"] in tables

      :ok =
        Txn.exec(txn, """
        CREATE TABLE IF NOT EXISTS harklight_scoped_resumes (
          handle TEXT PRIMARY KEY REFERENCES harklight_wake_handles(handle)
        )
        """)

      if pending? or had_shared_feed?, do: :ok = Txn.exec(txn, @pending_open_ddl)

      if had_shared_feed? and ["harklight_scoped_resumes"] not in tables do
        backfill_scoped_resumes(txn)
      end

      :ok
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  defp backfill_scoped_resumes(txn) do
    # Older shared-feed captures have a feed frame revision but no scoped
    # checkpoint. A scoped capture writes its checkpoint with the event.
    # Legacy entries and Agent-origin captures do not have that revision.
    Txn.q(
      txn,
      """
        INSERT OR IGNORE INTO harklight_scoped_resumes(handle)
        SELECT h.handle FROM harklight_wake_handles h
        WHERE h.state IN ('active','unavailable') AND h.lastCursor>0
          AND NOT EXISTS(SELECT 1 FROM harklight_feed_checkpoints c WHERE c.handle=h.handle)
          AND (
            EXISTS(SELECT 1 FROM harklight_wake_entries e WHERE e.handle=h.handle
              AND e.eventId GLOB 'v2_*' AND json_type(e.rawLine,'$.rev')='integer')
            OR EXISTS(SELECT 1 FROM harklight_wake_suppressed_entries e WHERE e.handle=h.handle
              AND e.eventId GLOB 'v2_*' AND json_type(e.rawLine,'$.rev')='integer')
            OR EXISTS(SELECT 1 FROM harklight_held_terminals e WHERE e.handle=h.handle
              AND e.eventId GLOB 'v2_*' AND json_type(e.rawLine,'$.rev')='integer')
          )
      """
    )
  end

  # Opt-in focus commands and their watcher (Tightbeam.HarklightFocus).
  defdelegate focus_read(call, opts), to: Tightbeam.HarklightFocus, as: :read
  defdelegate focus_subscribe(db, call), to: Tightbeam.HarklightFocus, as: :subscribe
  defdelegate focus_watcher(opts), to: Tightbeam.HarklightFocus, as: :watcher_child_spec

  # The decision-request relay (Tightbeam.DecisionRelay), off without a Harklight connection.
  defdelegate decision_relay(opts), to: Tightbeam.DecisionRelay, as: :child_spec

  def start_link(opts) do
    opts = Keyword.merge(Application.get_env(:tightbeam, :harklight_recovery_options, []), opts)
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc false
  def retirement_handoff_in_txn(%Txn{} = txn, session_key) do
    rows =
      Txn.q(
        txn,
        """
        SELECT handle,sessionKey,host,state
        FROM harklight_wake_handles
        WHERE sessionKey=?1 OR currentReceiverSessionKey=?1
        UNION
        SELECT h.handle,h.sessionKey,h.host,h.state
        FROM harklight_wake_handles h
        JOIN harklight_wake_follows f ON f.handle=h.handle
        WHERE f.sessionKey=?1 AND f.state='open'
        """,
        [session_key]
      )

    # Ended handles never acquire receivers from a later retirement.
    rows =
      Enum.reject(rows, fn [handle, _, _, state] ->
        state == "complete" or
          Txn.q(
            txn,
            "SELECT 1 FROM harklight_wake_handles WHERE handle=?1 AND state='unavailable' AND lastError='origin_unavailable'",
            [handle]
          ) != []
      end)

    Enum.each(rows, fn [handle, origin, host, _] ->
      follows_conversation =
        Txn.q(
          txn,
          "SELECT 1 FROM harklight_wake_follows WHERE handle=?1 AND sessionKey=?2 AND kind='conversation' AND state='open'",
          [handle, session_key]
        ) != []

      [[receiver]] =
        Txn.q(
          txn,
          "SELECT COALESCE(currentReceiverSessionKey,sessionKey) FROM harklight_wake_handles WHERE handle=?1",
          [handle]
        )

      if receiver == session_key or
           (follows_conversation and
              match?(%{state: "retired"}, Org.get_in_txn(txn, receiver)) and
              not actual_receiver_eligible_in_txn?(txn, handle, origin, host)) do
        hand_to_successor_in_txn(txn, handle, session_key, origin)
      end
    end)

    handles = Enum.map(rows, fn [handle, _origin_session_key, _host, _state] -> handle end)

    gone_handles =
      for [handle, origin_session_key, host, _state] <- rows,
          not actual_receiver_eligible_in_txn?(txn, handle, origin_session_key, host),
          do: handle

    {:origin_retired, session_key, handles, gone_handles}
  end

  defp hand_to_successor_in_txn(txn, handle, session_key, origin) do
    case successor_in_txn(txn, session_key) do
      %{session_key: successor} ->
        Txn.q(
          txn,
          "INSERT OR IGNORE INTO harklight_wake_follows(followId,sessionKey,kind,handle,senderId,messageId,state,createdAt) VALUES(?1,?2,'conversation',?3,NULL,'','open',?4)",
          [Tightbeam.Id.uuid4(), successor, handle, System.system_time(:millisecond)]
        )

        handoff_pending_in_txn(txn, handle, session_key, successor, origin)

      _ ->
        :ok
    end
  end

  @doc false
  def successor_in_txn(txn, session_key),
    do: successor_in_txn(txn, session_key, MapSet.new())

  defp successor_in_txn(txn, session_key, visited) do
    if MapSet.member?(visited, session_key) do
      nil
    else
      office =
        Txn.q(
          txn,
          """
          SELECT r.boundSessionKey FROM retirement_blockers b
          JOIN unfinished_retirements u ON u.id=b.retirementId
          JOIN roles r ON r.name=b.reference
          WHERE b.kind='role' AND b.sessionKey=?1 AND r.createdAt<u.createdAt
            AND r.boundSessionKey IS NOT NULL AND r.boundSessionKey<>?1
          ORDER BY r.name LIMIT 1
          """,
          [session_key]
        )

      candidate =
        case office do
          [[key]] ->
            key

          [] ->
            case Txn.q(
                   txn,
                   "SELECT newOwnerSessionKey FROM retirement_owner_transfers WHERE formerOwnerSessionKey=?1 ORDER BY id LIMIT 1",
                   [session_key]
                 ) do
              [[key]] -> key
              [] -> Supervision.ladder_target(txn, session_key, 1)
            end
        end

      case candidate && Org.get_in_txn(txn, candidate) do
        %{state: "active"} = session ->
          session

        %{state: "retired"} ->
          successor_in_txn(txn, candidate, MapSet.put(visited, session_key))

        _ ->
          nil
      end
    end
  end

  defp handoff_pending_in_txn(txn, handle, retiring, successor, origin) do
    entries =
      Txn.q(
        txn,
        """
        SELECT e.eventId,e.rawLine,e.senderId,e.messageId,e.entryKind,e.entryAuthor,d.wakeId
        FROM harklight_wake_deliveries d
        JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId
        JOIN wakes w ON w.wakeId=d.wakeId
        WHERE d.handle=?1 AND d.sessionKey=?2 AND w.state<>'canceled' AND
          (NOT EXISTS (
            SELECT 1 FROM turn_lifecycle_events dispatched
            WHERE dispatched.turnSeq=w.deliveredTurnSeq AND dispatched.kind='prompt_dispatched'
          ) OR (e.entryKind='discussion'
            AND NOT EXISTS (
              SELECT 1 FROM turns t WHERE t.seq=w.deliveredTurnSeq AND t.status='delivered'
            ) AND NOT EXISTS (
              SELECT 1 FROM wake_retry_attempts retry
              JOIN wakes receipt ON receipt.wakeId=retry.wakeId
              JOIN turns t ON t.seq=receipt.deliveredTurnSeq
              WHERE retry.rootWakeId=d.wakeId AND t.status='delivered'
            )))
        ORDER BY e.feedCursor
        """,
        [handle, retiring]
      )

    Enum.each(entries, fn [event, line, sender, message, kind, author, root] ->
      existing =
        Txn.q(
          txn,
          "SELECT wakeId FROM harklight_wake_deliveries WHERE handle=?1 AND eventId=?2 AND sessionKey=?3",
          [handle, event, successor]
        )

      # Retirement is a new handling context even when this recipient already
      # saw the event as a follower. Keep that authored payload in history and
      # make one contextual copy the delivery's new receipt/retry baseline.
      wake =
        Wakes.schedule_in_txn(txn, %{
          session_key: successor,
          origin: "process:tightbeam",
          prompt: entry_prompt(txn, origin, line, handle, event, sender, message, kind, author),
          due_at: System.system_time(:millisecond),
          creator_session_key: origin,
          class: "blocker"
        })

      replacement = wake.wake_id

      Txn.q(
        txn,
        """
        INSERT INTO harklight_wake_deliveries(handle,eventId,sessionKey,wakeId)
        VALUES(?1,?2,?3,?4)
        ON CONFLICT(handle,eventId,sessionKey) DO UPDATE SET wakeId=excluded.wakeId
        """,
        [handle, event, successor, replacement]
      )

      Wakes.publish_change_in_txn(txn, "wake.scheduled", replacement)

      # The retired target is the conversation's former responsible session;
      # its transition replaces even an active follower's old handling context.
      Enum.each(existing, fn [prior] ->
        cancel_handoff_attempts_in_txn(txn, prior, %{
          requester: %{kind: "process", id: "tightbeam:retirement"},
          reason_kind: "target_retired",
          causal_source: %{kind: "session_transition", id: retiring},
          outcome: %{kind: "replacement", replacement_wake_id: replacement}
        })
      end)

      cancel_handoff_attempts_in_txn(txn, root, %{
        requester: %{kind: "process", id: "tightbeam:retirement"},
        reason_kind: "target_retired",
        causal_source: %{kind: "session_transition", id: retiring},
        outcome: %{kind: "replacement", replacement_wake_id: replacement}
      })
    end)
  end

  defp cancel_handoff_attempts_in_txn(txn, root, command) do
    # Withdraw the old recipient's pending attempts, including a sealed source.
    Txn.q(
      txn,
      """
      SELECT wakeId FROM wakes WHERE wakeId=?1 AND state='pending'
      UNION
      SELECT w.wakeId FROM wake_retry_attempts retry
      JOIN wakes w ON w.wakeId=retry.wakeId
      WHERE retry.rootWakeId=?1 AND w.state='pending'
      """,
      [root]
    )
    |> Enum.each(fn [wake_id] ->
      result = Wakes.cancel_in_txn(txn, Map.put(command, :wake_id, wake_id))

      if result == false, do: raise("Harklight retirement cancellation refused for #{wake_id}")
    end)
  end

  # The caller of these functions is the runtime-owned send boundary. Its
  # external adapter must execute or recover only this persisted operation and
  # must pass the original confirmed result to bind_send/8. No wire command may
  # assert a result or binding on the adapter's behalf.
  # The saved host owns the Agent journal and listener. Session placement is
  # independent: replies enter the ordinary wake route for the receiving session.
  def prepare_send(db, call, op_id, payload) do
    session_key = call.session_key

    with true <- authenticated_origin?(call),
         true <- is_binary(op_id) and Regex.match?(@uuid4, op_id),
         true <- is_binary(payload) and payload != "",
         %{state: "active"} <- Org.get(db, session_key),
         host = Placement.local_host_name() do
      now = System.system_time(:millisecond)
      supersedes = pending_supersede_targets(payload)

      case DB.transaction(db, fn txn ->
             case Txn.q(
                    txn,
                    "SELECT sessionKey,host,payload,state FROM harklight_send_operations WHERE opId=?1",
                    [op_id]
                  ) do
               [] ->
                 Txn.q(
                   txn,
                   "INSERT INTO harklight_send_operations(opId,sessionKey,host,payload,state,createdAt,updatedAt) VALUES(?1,?2,?3,?4,'pending',?5,?5)",
                   [op_id, session_key, host, payload, now]
                 )

                 insert_pending_supersedes(txn, op_id, supersedes)

                 {:ok, "pending"}

               [[^session_key, ^host, ^payload, state]] ->
                 if state == "pending" and
                      Txn.q(
                        txn,
                        "SELECT 1 FROM harklight_command_results WHERE opId=?1",
                        [op_id]
                      ) == [] do
                   insert_pending_supersedes(txn, op_id, supersedes)
                 end

                 {:ok, state}

               _ ->
                 {:error, "harklight_send_mismatch"}
             end
           end) do
        {:ok, {:ok, state}} -> %{op_id: op_id, state: state}
        {:ok, {:error, reason}} -> %{code: reason}
        {:error, reason} -> %{code: "harklight_send_unavailable", message: inspect(reason)}
      end
    else
      _ -> %{code: "harklight_origin_unavailable"}
    end
  end

  # Revise/retract operations use the existing operation journal. Their tagged
  # payload keeps the exact argv (including the original operation ID) apart
  # from the send payload shape consumed by send recovery and registration.
  def prepare_change(db, call, op_id, message_id, command, request, context \\ %{}) do
    session_key = call.session_key

    with true <- authenticated_origin?(call),
         true <- is_binary(op_id) and Regex.match?(@uuid4, op_id),
         true <- is_binary(message_id) and message_id != "",
         true <- command in ["revise", "retract"],
         true <- is_list(request) and request != [] and Enum.all?(request, &is_binary/1),
         %{state: "active"} <- Org.get(db, session_key),
         host = Placement.local_host_name() do
      now = System.system_time(:millisecond)

      # The default connection keeps the payload exactly as before.
      payload =
        %{
          "operation_kind" => "change",
          "command" => command,
          "message_id" => message_id,
          "request" => request,
          "journal_id" => context[:journal_id],
          "item_id" => context[:item_id],
          "in_reply_to" => context[:in_reply_to],
          "handle" => context[:handle]
        }
        |> then(fn payload ->
          if context[:account], do: Map.put(payload, "account", context.account), else: payload
        end)
        |> JSON.encode!()

      case DB.transaction(db, fn txn ->
             case Txn.q(
                    txn,
                    "SELECT sessionKey,host,payload,state FROM harklight_send_operations WHERE opId=?1",
                    [op_id]
                  ) do
               [] ->
                 unresolved =
                   Txn.q(
                     txn,
                     """
                     SELECT s.opId
                     FROM harklight_send_operations s
                     LEFT JOIN harklight_command_results r ON r.opId=s.opId
                     WHERE json_extract(s.payload,'$.operation_kind')='change'
                       AND json_extract(s.payload,'$.message_id')=?1
                       AND COALESCE(json_extract(s.payload,'$.account'),'')=?2
                       AND s.state='pending' AND r.opId IS NULL
                     LIMIT 1
                     """,
                     [message_id, context[:account] || ""]
                   )

                 if unresolved == [] do
                   Txn.q(
                     txn,
                     "INSERT INTO harklight_send_operations(opId,sessionKey,host,payload,attemptedAt,state,createdAt,updatedAt) VALUES(?1,?2,?3,?4,?5,'pending',?5,?5)",
                     [op_id, session_key, host, payload, now]
                   )

                   {:ok, "pending"}
                 else
                   {:error, "harklight_operation_unresolved"}
                 end

               [[^session_key, ^host, ^payload, "pending"]] ->
                 case Txn.q(txn, "SELECT 1 FROM harklight_command_results WHERE opId=?1", [op_id]) do
                   [] -> {:ok, "pending"}
                   _ -> {:error, "harklight_change_already_settled"}
                 end

               _ ->
                 {:error, "harklight_change_mismatch"}
             end
           end) do
        {:ok, {:ok, state}} -> %{op_id: op_id, payload: payload, state: state}
        {:ok, {:error, reason}} -> %{code: reason}
        {:error, reason} -> %{code: "harklight_change_unavailable", message: inspect(reason)}
      end
    else
      _ -> %{code: "harklight_origin_unavailable"}
    end
  end

  def bind_send(db, call, op_id, payload, result, handle, sender_id, message_id) do
    session_key = call.session_key

    with true <- authenticated_origin?(call),
         true <- is_binary(op_id) and Regex.match?(@uuid4, op_id),
         true <- is_binary(payload) and payload != "" and is_binary(result) and result != "",
         true <- is_binary(handle) and Regex.match?(@uuid4, handle),
         true <-
           is_binary(sender_id) and sender_id != "" and is_binary(message_id) and message_id != "",
         %{state: "active"} <- Org.get(db, session_key),
         host = Placement.local_host_name() do
      now = System.system_time(:millisecond)
      pointer = Org.current_pointer(db, session_key)
      vendor_id = if pointer, do: pointer.harness_session_id, else: nil

      case DB.transaction(db, fn txn ->
             case Txn.q(
                    txn,
                    "SELECT sessionKey,host,payload,result,handle,senderId,messageId,state FROM harklight_send_operations WHERE opId=?1",
                    [op_id]
                  ) do
               [[^session_key, ^host, ^payload, nil, nil, nil, nil, "pending"]] ->
                 with :ok <-
                        Tightbeam.HarklightBriefings.validate_send_binding_in_txn(
                          txn,
                          op_id,
                          session_key,
                          payload,
                          handle,
                          sender_id,
                          message_id
                        ) do
                   Txn.q(
                     txn,
                     "UPDATE harklight_send_operations SET result=?2,handle=?3,senderId=?4,messageId=?5,state='bound',updatedAt=?6 WHERE opId=?1",
                     [op_id, result, handle, sender_id, message_id, now]
                   )

                   case register_in_txn(
                          txn,
                          handle,
                          session_key,
                          host,
                          sender_id,
                          message_id,
                          vendor_id,
                          now
                        ) do
                     {:ok, registration} ->
                       with :ok <-
                              Tightbeam.HarklightBriefings.bind_send_in_txn(
                                txn,
                                op_id,
                                session_key,
                                payload,
                                handle,
                                sender_id,
                                message_id
                              ) do
                         effects =
                           HarklightLifecycle.send_committed_in_txn(
                             txn,
                             session_key,
                             op_id,
                             payload,
                             result
                           )

                         {:ok, Map.merge(registration, effects)}
                       end

                     error ->
                       error
                   end
                 end

               [
                 [
                   ^session_key,
                   ^host,
                   ^payload,
                   ^result,
                   ^handle,
                   ^sender_id,
                   ^message_id,
                   "bound"
                 ]
               ] ->
                 with :ok <-
                        Tightbeam.HarklightBriefings.validate_send_binding_in_txn(
                          txn,
                          op_id,
                          session_key,
                          payload,
                          handle,
                          sender_id,
                          message_id
                        ) do
                   case register_in_txn(
                          txn,
                          handle,
                          session_key,
                          host,
                          sender_id,
                          message_id,
                          vendor_id,
                          now
                        ) do
                     {:ok, registration} ->
                       with :ok <-
                              Tightbeam.HarklightBriefings.bind_send_in_txn(
                                txn,
                                op_id,
                                session_key,
                                payload,
                                handle,
                                sender_id,
                                message_id
                              ) do
                         effects =
                           HarklightLifecycle.send_committed_in_txn(
                             txn,
                             session_key,
                             op_id,
                             payload,
                             result
                           )

                         {:ok, Map.merge(registration, effects)}
                       end

                     error ->
                       error
                   end
                 end

               _ ->
                 {:error, "harklight_send_mismatch"}
             end
           end) do
        {:ok, {:ok, registration}} ->
          activate(handle, registration.rearm)
          registration |> Map.delete(:rearm) |> Map.put(:op_id, op_id)

        {:ok, {:error, reason}} ->
          %{code: reason}

        {:error, reason} ->
          %{code: "harklight_send_unavailable", message: inspect(reason)}
      end
    else
      _ -> %{code: "harklight_origin_unavailable"}
    end
  end

  defp authenticated_origin?(call) do
    is_binary(call.session_key) and call.principal == {:session, call.session_key} and
      call.transport_session_key == call.session_key
  end

  def mark_send_attempt(db, call, op_id, payload) do
    with true <- authenticated_origin?(call),
         %{state: "active"} <- Org.get(db, call.session_key),
         host = Placement.local_host_name() do
      case DB.transaction(db, fn txn ->
             case Txn.q(
                    txn,
                    "SELECT sessionKey,host,payload,state FROM harklight_send_operations WHERE opId=?1",
                    [op_id]
                  ) do
               [[session, ^host, ^payload, "pending"]] when session == call.session_key ->
                 Txn.q(
                   txn,
                   "UPDATE harklight_send_operations SET attemptedAt=COALESCE(attemptedAt,?2),updatedAt=?2 WHERE opId=?1",
                   [op_id, System.system_time(:millisecond)]
                 )

                 :ok

               _ ->
                 {:error, "harklight_send_mismatch"}
             end
           end) do
        {:ok, :ok} ->
          :ok

        {:ok, {:error, reason}} ->
          {:error, reason}

        {:error, reason} ->
          HarklightFailures.log_db_failure("mark send attempt", reason)
          {:error, "harklight_send_unavailable"}
      end
    else
      _ -> {:error, "harklight_origin_unavailable"}
    end
  end

  def pending_send_attempts(db) do
    DB.query(
      db,
      """
      SELECT s.opId,s.sessionKey,s.payload FROM harklight_send_operations s
      WHERE s.state='pending' AND s.attemptedAt IS NOT NULL
        AND COALESCE(json_extract(s.payload,'$.operation_kind'),'send') NOT IN ('change','action')
        AND NOT EXISTS (SELECT 1 FROM harklight_command_results r WHERE r.opId=s.opId)
        AND NOT EXISTS (SELECT 1 FROM harklight_operation_pauses p WHERE p.opId=s.opId)
        AND NOT EXISTS (SELECT 1 FROM harklight_operation_guards g WHERE g.opId=s.opId)
      ORDER BY s.attemptedAt,s.opId
      """
    )
  end

  def register(db, call) do
    p = call.params
    session_key = call.session_key
    handle = p[:harklight_handle]
    sender_id = p[:harklight_sender_id]
    message_id = p[:harklight_message_id]
    supplied_vendor_id = p[:harklight_vendor_session_id]
    pointer = if is_binary(session_key), do: Org.current_pointer(db, session_key)
    vendor_id = if pointer, do: pointer.harness_session_id, else: supplied_vendor_id

    with true <- authenticated_origin?(call),
         true <- is_binary(handle) and Regex.match?(@uuid4, handle),
         true <-
           is_binary(sender_id) and sender_id != "" and is_binary(message_id) and
             message_id != "" and (is_nil(supplied_vendor_id) or is_binary(supplied_vendor_id)),
         true <- is_nil(supplied_vendor_id) or is_nil(pointer) or supplied_vendor_id == vendor_id,
         %{state: "active"} <- Org.get(db, session_key),
         host = Placement.local_host_name() do
      now = System.system_time(:millisecond)

      case DB.transaction(db, fn txn ->
             register_in_txn(
               txn,
               handle,
               session_key,
               host,
               sender_id,
               message_id,
               vendor_id,
               now
             )
           end) do
        {:ok, {:ok, result}} ->
          activate(handle, result.rearm)
          Map.delete(result, :rearm)

        {:ok, {:error, reason}} ->
          %{code: reason}

        {:error, reason} ->
          %{code: "harklight_registration_unavailable", message: inspect(reason)}
      end
    else
      _ ->
        %{
          code: "harklight_origin_unavailable",
          message: "registration requires the active originating session on this host"
        }
    end
  end

  defp register_in_txn(txn, handle, session_key, host, sender_id, message_id, vendor_id, now) do
    existing =
      Txn.q(
        txn,
        "SELECT sessionKey,host,state,vendorSessionId FROM harklight_wake_handles WHERE handle=?1",
        [handle]
      )

    request =
      Txn.q(
        txn,
        "SELECT handle FROM harklight_wake_requests WHERE senderId=?1 AND messageId=?2 AND handle=?3",
        [sender_id, message_id, handle]
      )

    provenance =
      Txn.q(
        txn,
        "SELECT COALESCE(currentReceiverSessionKey,sessionKey) FROM harklight_send_operations WHERE sessionKey=?1 AND host=?2 AND handle=?3 AND senderId=?4 AND messageId=?5 AND state='bound'",
        [session_key, host, handle, sender_id, message_id]
      )

    cond do
      provenance == [] ->
        {:error, "harklight_send_pending"}

      existing != [] and Enum.take(hd(existing), 2) != [session_key, host] ->
        {:error, "harklight_origin_mismatch"}

      request != [] and request != [[handle]] ->
        {:error, "harklight_request_mismatch"}

      true ->
        new_request = request == []
        completed = existing != [] and Enum.at(hd(existing), 2) == "complete"

        rearm =
          existing != [] and
            ((completed and new_request) or
               (not completed and Enum.at(hd(existing), 3) != vendor_id))

        if existing == [] do
          [[receiver]] = provenance

          Txn.q(
            txn,
            "INSERT INTO harklight_wake_handles(handle,sessionKey,host,vendorSessionId,state,createdAt,updatedAt,currentReceiverSessionKey) VALUES(?1,?2,?3,?4,'active',?5,?5,?6)",
            [
              handle,
              session_key,
              host,
              vendor_id,
              now,
              if(receiver == session_key, do: nil, else: receiver)
            ]
          )
        else
          [[_, _, state, previous_vendor]] = existing

          if (state == "complete" and new_request) or
               (state != "complete" and previous_vendor != vendor_id) do
            if crash_limit_held_in_txn?(txn, handle) do
              Txn.q(
                txn,
                "UPDATE harklight_wake_handles SET vendorSessionId=?2,updatedAt=?3 WHERE handle=?1",
                [handle, vendor_id, now]
              )
            else
              Txn.q(
                txn,
                "UPDATE harklight_wake_handles SET state='active',vendorSessionId=?2,lastError=NULL,updatedAt=?3 WHERE handle=?1",
                [handle, vendor_id, now]
              )
            end
          end
        end

        if request == [] do
          Txn.q(
            txn,
            "INSERT INTO harklight_wake_requests(senderId,messageId,handle) VALUES(?1,?2,?3)",
            [sender_id, message_id, handle]
          )
        end

        status = if completed and not new_request, do: "complete", else: "registered"

        if status == "registered" and Tightbeam.HarklightHub.enabled?(),
          do: remember_unopened_shared_registration(txn, handle)

        {:ok, %{handle: handle, session_key: session_key, state: status, rearm: rearm}}
    end
  end

  defp remember_unopened_shared_registration(txn, handle) do
    Txn.q(
      txn,
      """
      INSERT OR IGNORE INTO harklight_scoped_resumes(handle)
      SELECT h.handle FROM harklight_wake_handles h WHERE h.handle=?1
        AND NOT EXISTS(SELECT 1 FROM harklight_feed_checkpoints c WHERE c.handle=h.handle)
        AND NOT #{@earlier_unopened_sql}
      """,
      [handle]
    )
  end

  def activate(handle, force \\ false) do
    if pid = Process.whereis(__MODULE__), do: GenServer.cast(pid, {:activate, handle, force})
    :ok
  end

  def restore_listener(db, call, handle) do
    with true <- authenticated_origin?(call),
         true <- is_binary(handle) and Regex.match?(@uuid4, handle),
         %{state: "active"} <- Org.get(db, call.session_key),
         :ok <- HarklightUserAccounts.authorize_handle(db, call, handle),
         pid when is_pid(pid) <- Process.whereis(__MODULE__) do
      case GenServer.call(pid, {:restore_listener, call.session_key, handle}, :infinity) do
        {:ok, listener_state} ->
          %{
            command: "listener-restore",
            outcome: "requested",
            listener_state: listener_state,
            handle: handle,
            session_key: call.session_key
          }

        {:error, code} when code in [@first_open_pending, @pending_stopped] ->
          %{
            command: "listener-restore",
            code: code,
            outcome: "refused",
            handle: handle,
            reason: choice_reason(code, "active")
          }

        {:error, reason} ->
          %{command: "listener-restore", code: reason, outcome: "refused", handle: handle}
      end
    else
      {:error, code} ->
        %{command: "listener-restore", code: code, outcome: "refused", handle: handle}

      _ ->
        %{
          command: "listener-restore",
          code: "harklight_origin_unavailable",
          outcome: "refused",
          reason: "listener restoration requires its active originating session on this host"
        }
    end
  end

  def retry_command(db, call) do
    params = Map.get(call, :params, %{})

    with {:ok, selector} <- retry_selector(params),
         {:ok, targets} <- retry_targets(db, selector, params),
         {:ok, targets} <- authorize_retry_targets(db, call, targets, selector),
         {:ok, targets} <- retry_target_messages(db, targets, selector) do
      results =
        Enum.map(targets, fn target ->
          request =
            if selector == :all and target.state == "active",
              do: :retry_unlistened,
              else: :retry_handle

          # A direct conversation has no listener to start.
          outcome =
            if direct_conversation?(db, target.handle),
              do: {:not_failed, target.state},
              else: retry_handle(target.handle, request)

          retry_result(target, outcome)
        end)

      counts =
        Enum.reduce(results, retry_empty_counts(), fn result, counts ->
          Map.update!(counts, String.to_existing_atom(result.outcome), &(&1 + 1))
        end)

      %{selector: selector_name(selector), results: results, counts: counts}
    else
      {:error, code, message} -> %{code: code, message: message}
    end
  rescue
    error ->
      HarklightFailures.log_local_failure(
        "listener retry command",
        HarklightFailures.local_class(error)
      )

      %{
        code: "harklight_retry_state_unavailable",
        message: "Tightbeam could not read retry state"
      }
  end

  defp retry_selector(params) do
    all = Map.get(params, :all) == true
    message = Map.get(params, :message_id)
    handle = Map.get(params, :handle)

    selected =
      [all, is_binary(message) and message != "", is_binary(handle) and handle != ""]
      |> Enum.count(& &1)

    if selected != 1 do
      {:error, "invalid_harklight_retry_selector",
       "choose exactly one of --all, --message <id>, or --session <handle>"}
    else
      cond do
        all -> {:ok, :all}
        is_binary(message) and message != "" -> {:ok, {:message, message}}
        true -> {:ok, {:session, handle}}
      end
    end
  end

  # Besides failed handles, select active ones that have no listener: a listener
  # that ended before its state was recorded leaves its row looking healthy.
  # Conversations that wait for a choice are left out; that choice is made with a
  # handle or message.
  defp retry_targets(db, :all, _params) do
    case DB.query(
           db,
           """
           SELECT h.handle,h.sessionKey,h.state,COALESCE(p.diagnostic,h.lastError)
           FROM harklight_wake_handles h LEFT JOIN harklight_feed_pauses p ON p.handle=h.handle
           WHERE h.state IN ('active','unavailable') AND (#{choice_sql()}) IS NULL
             AND NOT #{@direct_sql}
           ORDER BY h.createdAt,h.handle
           """
         ) do
      {:ok, rows} ->
        active = for [handle, _, "active", _] <- rows, do: handle
        unlistened = unlistened_handles(active)

        {:ok,
         for [handle, session_key, state, last_error] <- rows,
             state == "unavailable" or MapSet.member?(unlistened, handle) do
           %{handle: handle, origin_session: session_key, state: state, last_error: last_error}
         end}

      _ ->
        {:error, "harklight_retry_state_unavailable", "could not select unavailable handles"}
    end
  end

  defp retry_targets(db, {:session, handle}, _params) do
    case retry_target_by_handle(db, handle) do
      {:ok, target} ->
        {:ok, [target]}

      :not_found ->
        {:error, "harklight_handle_unknown",
         "no Tightbeam Harklight handle record exists for #{handle}"}

      :error ->
        {:error, "harklight_retry_state_unavailable", "could not read the selected handle"}
    end
  end

  defp retry_targets(db, {:message, message_id}, params) do
    case HarklightLifecycle.lookup_selected(db, message_id, params) do
      nil ->
        {:error, "harklight_message_unknown",
         "no Tightbeam Harklight send record exists for message #{message_id}"}

      %{handle: handle} = message when is_binary(handle) and handle != "" ->
        case retry_target_by_handle(db, handle) do
          {:ok, target} ->
            {:ok,
             [
               Map.put(target, :selected_message, %{
                 sender_id: message.sender_id,
                 message_id: message.message_id || message_id
               })
             ]}

          :not_found ->
            {:error, "harklight_message_unresolved",
             "message #{message_id} has no recorded Harklight handle"}

          :error ->
            {:error, "harklight_retry_state_unavailable", "could not read the selected handle"}
        end

      _ ->
        {:error, "harklight_message_unresolved",
         "message #{message_id} has no recorded Harklight handle"}
    end
  rescue
    error ->
      HarklightFailures.log_db_failure("listener retry message lookup", error)

      {:error, "harklight_retry_state_unavailable", "could not resolve the selected message"}
  end

  defp retry_target_by_handle(db, handle) do
    case DB.query(
           db,
           """
           SELECT h.handle,h.sessionKey,h.state,COALESCE(p.diagnostic,h.lastError)
           FROM harklight_wake_handles h LEFT JOIN harklight_feed_pauses p ON p.handle=h.handle
           WHERE h.handle=?1
           """,
           [handle]
         ) do
      {:ok, [[handle, session_key, state, last_error]]} ->
        {:ok,
         %{handle: handle, origin_session: session_key, state: state, last_error: last_error}}

      {:ok, []} ->
        :not_found

      _ ->
        :error
    end
  end

  defp authorize_retry_targets(db, call, targets, selector) do
    targets
    |> Enum.reduce_while({:ok, []}, fn target, {:ok, allowed} ->
      case HarklightUserAccounts.authorize_handle(db, call, target.handle) do
        :ok ->
          {:cont, {:ok, [target | allowed]}}

        {:error, "harklight_account_owner_mismatch"} when selector == :all ->
          {:cont, {:ok, allowed}}

        {:error, code} ->
          {:halt, {:error, code, "Tightbeam could not use the selected Harklight connection."}}
      end
    end)
    |> case do
      {:ok, allowed} -> {:ok, Enum.reverse(allowed)}
      error -> error
    end
  end

  defp retry_target_messages(db, targets, _selector) do
    Enum.reduce_while(targets, {:ok, []}, fn target, {:ok, gathered} ->
      case retry_messages(db, target.handle, target.origin_session) do
        {:ok, messages} ->
          messages =
            case Map.get(target, :selected_message) do
              %{sender_id: sender_id, message_id: message_id} ->
                ensure_selected_message(messages, sender_id, message_id)

              _ ->
                messages
            end

          selected_message =
            case Map.get(target, :selected_message) do
              nil ->
                nil

              %{sender_id: sender_id, message_id: message_id} ->
                %{
                  message_id: message_id,
                  state: message_state(messages, sender_id, message_id)
                }
            end

          target =
            target
            |> Map.put(:messages, messages)
            |> Map.put(:selected_message_state, selected_message)

          {:cont, {:ok, [target | gathered]}}

        {:error, stage, reason} ->
          {:halt,
           {:error, "harklight_retry_state_unavailable",
            "could not read #{stage} for handle #{target.handle}: #{reason}"}}
      end
    end)
    |> case do
      {:ok, gathered} -> {:ok, Enum.reverse(gathered)}
      error -> error
    end
  end

  defp retry_messages(db, handle, origin_session) do
    with {:ok, requests} <-
           retry_message_rows(
             "saved requests",
             db,
             "SELECT senderId,messageId FROM harklight_wake_requests WHERE handle=?1 ORDER BY senderId,messageId",
             [handle]
           ),
         {:ok, bound_sends} <-
           retry_message_rows(
             "bound sends",
             db,
             "SELECT senderId,messageId FROM harklight_send_operations WHERE handle=?1 AND state='bound' ORDER BY senderId,messageId",
             [handle]
           ),
         {:ok, pending_sends} <-
           retry_message_rows(
             "pending sends",
             db,
             "SELECT payload FROM harklight_send_operations WHERE sessionKey=?1 AND state='pending' AND COALESCE(json_extract(payload,'$.operation_kind'),'send') NOT IN ('change','action') ORDER BY opId",
             [origin_session]
           ),
         {:ok, terminals} <-
           retry_message_rows(
             "terminal entries",
             db,
             "SELECT senderId,messageId,rawLine FROM harklight_wake_entries WHERE handle=?1 AND entryKind='terminal' ORDER BY feedCursor",
             [handle]
           ),
         {:ok, pending_messages} <- pending_retry_messages(pending_sends, handle) do
      known =
        (requests ++ bound_sends ++ pending_messages)
        |> Enum.uniq()
        |> Enum.sort()

      terminal_states =
        Enum.reduce(terminals, %{}, fn [sender_id, message_id, raw_line], states ->
          state = captured_terminal_state(raw_line)
          Map.put(states, {sender_id, message_id}, state)
        end)

      {:ok,
       Enum.map(known, fn [sender_id, message_id] ->
         %{
           sender_id: sender_id,
           message_id: message_id,
           state: Map.get(terminal_states, {sender_id, message_id}, "waiting")
         }
       end)}
    else
      {:error, stage, reason} -> {:error, stage, reason}
      :error -> {:error, "pending send payload", "invalid persisted send payload"}
    end
  rescue
    error -> {:error, "message-state conversion", Exception.message(error)}
  end

  defp retry_message_rows(stage, db, sql, params) do
    case DB.query(db, sql, params) do
      {:ok, rows} -> {:ok, rows}
      {:error, reason} -> {:error, stage, Exception.message(reason)}
    end
  rescue
    error -> {:error, stage, Exception.message(error)}
  end

  defp pending_retry_messages(rows, handle) do
    Enum.reduce_while(rows, {:ok, []}, fn [payload], {:ok, messages} ->
      case JSON.decode(payload) do
        {:ok, prepared} when is_map(prepared) ->
          request = prepared["request"] || prepared

          cond do
            not is_map(request) ->
              {:halt, :error}

            request["session_handle"] != handle ->
              {:cont, {:ok, messages}}

            is_map(request["message"]) and is_binary(request["message"]["sender_id"]) and
                is_binary(request["message"]["message_id"]) ->
              {:cont,
               {:ok,
                [
                  [request["message"]["sender_id"], request["message"]["message_id"]]
                  | messages
                ]}}

            true ->
              {:halt, :error}
          end

        _ ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, messages} -> {:ok, Enum.reverse(messages)}
      _ -> :error
    end
  end

  defp captured_terminal_state(raw_line) do
    case JSON.decode(raw_line) do
      {:ok, event} when is_map(event) ->
        case get_in(event, ["entry", "terminal_state"]) do
          state when is_binary(state) and state != "" -> state
          _ -> "terminal_state_unavailable"
        end

      _ ->
        "terminal_state_unavailable"
    end
  end

  defp ensure_selected_message(messages, sender_id, message_id) do
    if Enum.any?(messages, &(&1.sender_id == sender_id and &1.message_id == message_id)) do
      messages
    else
      Enum.sort_by(
        messages ++ [%{sender_id: sender_id, message_id: message_id, state: "waiting"}],
        fn message ->
          {message.sender_id, message.message_id}
        end
      )
    end
  end

  defp message_state(messages, sender_id, message_id) do
    case Enum.find(messages, &(&1.sender_id == sender_id and &1.message_id == message_id)) do
      %{state: state} -> state
      _ -> "waiting"
    end
  end

  defp retry_result(target, outcome) do
    result = %{
      handle: target.handle,
      origin_session: target.origin_session,
      messages: target.messages
    }

    result =
      case Map.get(target, :selected_message_state) do
        nil -> result
        selected -> Map.put(result, :selected_message, selected)
      end

    result =
      case outcome do
        :in_progress ->
          Map.put(result, :outcome, "in_progress")

        {:not_failed, state} ->
          Map.merge(result, %{outcome: "not_failed", state: state})

        :skipped_closed ->
          Map.merge(result, %{
            outcome: "skipped_closed",
            reason: "nothing on this handle awaits the person and nothing is undelivered"
          })

        {:listening, started_for} ->
          Map.merge(result, %{
            outcome: "listening",
            started_for: retry_started_for(target.messages, started_for)
          })

        {:failed, reason, started_for} ->
          Map.merge(result, %{
            outcome: "failed",
            reason: reason,
            started_for: retry_started_for(target.messages, started_for)
          })
      end

    result
  end

  defp retry_started_for(messages, reasons) do
    waiting =
      messages
      |> Enum.filter(&(&1.state == "waiting"))
      |> Enum.map(& &1.message_id)

    Map.put(reasons, :waiting_messages, waiting)
  end

  defp selector_name(:all), do: "all"
  defp selector_name({:message, _}), do: "message"
  defp selector_name({:session, _}), do: "session"

  defp retry_empty_counts do
    %{
      in_progress: 0,
      not_failed: 0,
      skipped_closed: 0,
      listening: 0,
      failed: 0
    }
  end

  defp retry_handle(handle, request) do
    GenServer.call(__MODULE__, {request, handle}, :infinity)
  catch
    :exit, reason ->
      log_retry_manager_exit("listener retry call", reason)
      {:failed, "listener manager unavailable", %{eligibility_undecidable: true}}
  end

  defp unlistened_handles([]), do: MapSet.new()

  defp unlistened_handles(handles) do
    GenServer.call(__MODULE__, {:unlistened_handles, handles}, :infinity)
  catch
    :exit, reason ->
      log_retry_manager_exit("unlistened handle lookup", reason)
      MapSet.new()
  end

  defp log_retry_manager_exit(_step, {reason, _call})
       when reason in [:noproc, :normal, :shutdown],
       do: :ok

  defp log_retry_manager_exit(_step, {{:shutdown, _}, _call}), do: :ok

  defp log_retry_manager_exit(step, reason), do: log_listener_exit(step, reason)

  defp log_listener_exit(step, {reason, {module, :call, args}})
       when module in [GenServer, :gen_server] and is_list(args),
       do: log_listener_exit(step, reason)

  defp log_listener_exit(step, {error, stacktrace})
       when is_exception(error) and is_list(stacktrace) do
    HarklightFailures.log_local_failure(
      step,
      "exit, #{HarklightFailures.local_class(error)}"
    )
  end

  defp log_listener_exit(step, {:shutdown, _}), do: log_listener_exit(step, :shutdown)

  defp log_listener_exit(step, reason)
       when reason in [:killed, :kill, :noconnection, :noproc, :timeout, :normal, :shutdown],
       do: HarklightFailures.log_local_failure(step, "exit, #{reason}")

  defp log_listener_exit(step, reason),
    do:
      HarklightFailures.log_local_failure(step, ErrorDiagnostic.safe_log_summary({:exit, reason}))

  def origin_ready(session_key) do
    if pid = Process.whereis(__MODULE__), do: GenServer.cast(pid, {:origin_ready, session_key})
    :ok
  end

  @impl true
  def init(opts) do
    DB.owed_work()

    Process.flag(:trap_exit, true)
    send(self(), :restore)

    state_delays =
      Keyword.get(opts, :feed_state_retry_delays, @feed_state_retry_delays)

    child_opts =
      Keyword.get(opts, :child_opts, Application.get_env(:tightbeam, :harklight_child_opts, []))

    custody_dir =
      Keyword.get_lazy(opts, :feed_custody_dir, fn ->
        child_opts
        |> Keyword.get_lazy(:base_dir, &Tightbeam.BaseDir.resolve/0)
        |> Path.join("harklight-feed-custody")
      end)

    {:ok,
     %{
       db: Keyword.get(opts, :db, DB),
       child_opts: child_opts,
       custody_dir: custody_dir,
       restore_task: nil,
       listener_commands: %{},
       launch_owners: %{},
       write_gates: %{},
       listener: Keyword.get(opts, :listener),
       state_delays: state_delays,
       workers: %{},
       ports: %{},
       refs: %{},
       failures: %{},
       pending_failures: %{},
       owner_crashes: %{},
       owner_holds: %{},
       retry_waiters: %{},
       starts_in_flight: MapSet.new(),
       deferred_starts: %{},
       manual_starts: MapSet.new(),
       retry_timers: %{},
       retry_actions: %{},
       recovery_checks: %{},
       recovery_owners: %{},
       outage_arms: %{},
       outage_notice_delay: Keyword.get(opts, :outage_notice_delay_ms, 600_000),
       wall_now: Keyword.get(opts, :wall_now, fn -> System.system_time(:millisecond) end),
       gone_tasks: %{},
       deferred: MapSet.new(),
       retry_delays: Keyword.get(opts, :retry_delays, @retry_delays),
       sustain_retries: Keyword.get(opts, :sustain_retries, true),
       retry_jitter: Keyword.get(opts, :retry_jitter, true),
       overload_level: 0,
       overload_until: nil,
       overload_backoff_max: Keyword.get(opts, :overload_backoff_max_ms, @overload_backoff_max),
       admission_queue: [],
       admission_timer: nil,
       admission_next: nil,
       admission_spacing: Keyword.get(opts, :feed_start_spacing_ms, 250),
       recovery_timer: nil,
       recovery_gather_delay: Keyword.get(opts, :recovery_gather_ms, @recovery_gather_delay),
       feed_steady_delay: Keyword.get(opts, :feed_steady_delay_ms, @feed_steady_delay),
       quiet_after: Keyword.get(opts, :quiet_after_ms, @quiet_after),
       quiet_timers: %{},
       caught_up: MapSet.new(),
       hubs: %{},
       hub_refs: %{},
       hub_restarts: %{},
       transport_failures: %{},
       cooldown_until: nil,
       cooldown_level: 0,
       cooldown_threshold: Keyword.get(opts, :feed_cooldown_threshold, 4),
       cooldown_window: Keyword.get(opts, :feed_cooldown_window_ms, 600_000),
       cooldown_base: Keyword.get(opts, :feed_cooldown_base_ms, 30_000),
       cooldown_max: Keyword.get(opts, :feed_cooldown_max_ms, 300_000),
       restart: MapSet.new(),
       stopping: MapSet.new()
     }}
  end

  @impl true
  def handle_info(:restore, %{db: db, restore_task: nil} = state) do
    task = Task.async(fn -> read_restore(db) end)
    {:noreply, %{state | restore_task: task.ref}}
  end

  def handle_info({ref, result}, %{restore_task: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    state = %{state | restore_task: nil}

    case result do
      {:ok, rows, outages} ->
        restore_conversations(state, rows, outages)

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener restore read", reason)
        retry_restore(state)
    end
  end

  def handle_info({ref, {:listener_command, result}}, state) when is_reference(ref) do
    case Map.pop(state.listener_commands, ref) do
      {nil, _} ->
        {:noreply, state}

      {{request, from}, commands} ->
        Process.demonitor(ref, [:flush])
        state = %{state | listener_commands: commands}
        {:noreply, finish_listener_command(state, request, from, result)}
    end
  end

  def handle_info({:recovery_checked, handle, ref, decision}, state) do
    case Map.get(state.recovery_checks, handle) do
      {^ref, _gate, :decide} ->
        state = %{state | recovery_checks: Map.delete(state.recovery_checks, handle)}
        {:noreply, apply_recovery_decision(state, handle, decision)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:failure_projected, handle, ref, result, cleared?}, state) do
    case Map.get(state.recovery_checks, handle) do
      {^ref, _gate, {:project, action}} ->
        state = %{state | recovery_checks: Map.delete(state.recovery_checks, handle)}
        state = note_failure_projection(state, handle, result, cleared?)

        if action != :manual_failure and Map.has_key?(state.pending_failures, handle) do
          {:noreply, schedule_listener_retry(state, handle, pending_retry_delay(state), action)}
        else
          {:noreply, resume_after_projection(state, handle, action)}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:exit_custody_checked, handle, ref, result}, state) do
    case Map.get(state.recovery_checks, handle) do
      {^ref, _gate, {:read_exit, fallback, action}} ->
        state = %{state | recovery_checks: Map.delete(state.recovery_checks, handle)}
        {:noreply, recover_exit_with_custody(state, handle, fallback, action, result)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry_failure_reason, handle, ref, reason}, state) do
    case Map.get(state.recovery_checks, handle) do
      {^ref, _gate, :failure_reason} ->
        state = %{state | recovery_checks: Map.delete(state.recovery_checks, handle)}

        state =
          complete_retry_waiter(
            state,
            handle,
            {:failed, reason, retry_waiter_started_for(state, handle)}
          )

        {:noreply, recover_worker(state, handle)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:held_custody_checked, handle, ref, result}, state) do
    case Map.get(state.recovery_checks, handle) do
      {^ref, _gate, :held} ->
        state = %{state | recovery_checks: Map.delete(state.recovery_checks, handle)}

        state =
          case result do
            :clear -> stop_recovery_owner(state, handle)
            {:ok, evidence} -> resume_deferred_start(state, handle, {:pending, :fenced, evidence})
            {:error, _} -> resume_deferred_start(state, handle, {:read_failed, :fenced})
          end

        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:outage_notice, handle, episode, token}, state) do
    case Map.get(state.outage_arms, handle) do
      {_, ^token} ->
        db = state.db
        now = state.wall_now.()
        delay = state.outage_notice_delay

        read_listener_command(state, {:outage_notice, handle, episode, token, now}, nil, fn ->
          Outage.notify(db, handle, episode, now, delay)
        end)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:admit_feed, token}, %{admission_timer: {_, token}} = state),
    do: {:noreply, admit_feed(%{state | admission_timer: nil})}

  def handle_info({:admit_feed, _stale}, state), do: {:noreply, state}

  def handle_info(:announce_recoveries, state) do
    state = %{state | recovery_timer: nil}

    case DB.refusable(fn -> Outage.announce_recoveries(state.db, state.wall_now.()) end) do
      {:ok, _} ->
        {:noreply, state}

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener recovery announcement", reason)
        {:noreply, arm_recoveries(state)}
    end
  end

  def handle_info({:feed_steady, handle, pid}, state) do
    if state.workers[handle] == pid and not Map.has_key?(state.failures, handle) and
         not MapSet.member?(state.stopping, handle) and not MapSet.member?(state.restart, handle) do
      case DB.refusable(fn -> Outage.finish(state.db, handle, true, state.wall_now.()) end) do
        {:ok, _} ->
          {:noreply, state |> confirm_feed_recovery(handle) |> arm_quiet(handle)}

        {:error, reason} ->
          HarklightFailures.log_db_failure("listener steady outage completion", reason)
          arm_feed_steady(state, handle, pid)
          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{restore_task: ref} = state) do
    log_listener_exit("listener restore task", reason)
    retry_restore(state)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.listener_commands, ref) do
    {{request, from}, commands} = Map.pop(state.listener_commands, ref)
    state = %{state | listener_commands: commands}

    case request do
      {:outage_notice, _, _, _, _} ->
        log_listener_exit("listener outage notice task", reason)

      _ ->
        :ok
    end

    {:noreply, finish_listener_command(state, request, from, {:error, :reader_exited})}
  end

  def handle_info({:follow_shared, handle, mode}, state),
    do: {:noreply, follow_shared(state, handle, mode)}

  def handle_info({:start_hub, account}, state) do
    if Map.has_key?(state.hubs, Tightbeam.HarklightHub.key(account)),
      do: {:noreply, state},
      else: {:noreply, start_hub(state, account)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.hub_refs, ref) do
    {{account, started}, hub_refs} = Map.pop(state.hub_refs, ref)
    key = Tightbeam.HarklightHub.key(account)
    log_listener_exit("shared feed", reason)

    # A stream that keeps exiting is started on its own retry schedule; one that
    # ran past that schedule starts it afresh.
    attempt =
      if System.monotonic_time(:millisecond) - started >
           Tightbeam.HarklightHub.retry_delay(:last),
         do: 0,
         else: Map.get(state.hub_restarts, key, 0)

    Process.send_after(self(), {:start_hub, account}, Tightbeam.HarklightHub.retry_delay(attempt))

    # A stream that died did not say it stopped. Its conversations are out as
    # when it says so, and the next one that stays up finishes their outages.
    state =
      if reason in [:normal, :shutdown] do
        state
      else
        details = {"listener_failed", nil, nil}
        now = state.wall_now.()

        case DB.refusable(fn ->
               Tightbeam.HarklightHub.start_outages(state.db, key, details, now)
             end) do
          {:ok, rows} ->
            Enum.reduce(rows, state, &arm_outage(&2, &1))

          {:error, failure} ->
            HarklightFailures.log_db_failure("shared feed outage start", failure)
            state
        end
      end

    {:noreply,
     %{
       state
       | hub_refs: hub_refs,
         hubs: Map.delete(state.hubs, key),
         hub_restarts: Map.put(state.hub_restarts, key, attempt + 1)
     }}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.gone_tasks, ref) do
      {handle, tasks} when is_binary(handle) ->
        state = %{state | gone_tasks: tasks}

        if MapSet.member?(state.deferred, handle) do
          mode =
            cond do
              MapSet.member?(state.deferred, {handle, :new_request}) -> :new_request
              MapSet.member?(state.deferred, {handle, :startup}) -> :startup
              MapSet.member?(state.deferred, {handle, :retry}) -> :retry
              true -> :existing
            end

          deferred =
            state.deferred
            |> MapSet.delete(handle)
            |> MapSet.delete({handle, :new_request})
            |> MapSet.delete({handle, :startup})
            |> MapSet.delete({handle, :retry})

          {:noreply, start_worker(%{state | deferred: deferred}, handle, mode)}
        else
          {:noreply, state}
        end

      {nil, _} ->
        case Enum.find(state.recovery_owners, fn {_handle, {_pid, monitor}} -> monitor == ref end) do
          {handle, _} ->
            {:noreply, recovery_owner_down(state, handle, reason)}

          nil ->
            {:noreply, state} = worker_down(state, ref, reason)
            {:noreply, admit_feed(state)}
        end
    end
  end

  def handle_info({:retry_listener, handle, token, action}, state) do
    case Map.get(state.retry_timers, handle) do
      {_, ^token} ->
        state = cancel_retry(state, handle)
        {:noreply, project_pending_failure(state, handle, action)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:persist_owner_hold, handle}, state),
    do: {:noreply, persist_owner_hold(state, handle)}

  def handle_info({:reconcile_origin, session_key}, state),
    do: {:noreply, reconcile_origin(state, session_key)}

  def handle_info({:reconcile_retirement, handles, gone_handles}, state),
    do: {:noreply, reconcile_retirement(state, handles, MapSet.new(gone_handles))}

  def handle_info({:feed_drain_timeout, handle, token}, state) do
    if state.launch_owners[handle] == token do
      if port = state.ports[handle], do: close_listener_port(port)
      Process.exit(state.workers[handle], :kill)
    end

    {:noreply, state}
  end

  def handle_info({:feed_stopped, pid, handle, token}, state) do
    if state.workers[handle] == pid and state.launch_owners[handle] == token do
      close_write_gate(state, handle)
      state = cancel_outage_timer(state, handle)
      {:noreply, %{state | stopping: MapSet.put(state.stopping, handle)}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:feed_ready_recorded, pid, handle, token}, state) do
    if state.workers[handle] == pid and state.launch_owners[handle] == token and
         not MapSet.member?(state.stopping, handle) and not MapSet.member?(state.restart, handle) do
      {:noreply, state |> note_feed_ready(handle) |> caught_up(handle) |> admit_feed()}
    else
      {:noreply, state}
    end
  end

  # The shared stream applied or kept a row of the conversation.
  def handle_info({:shared_conversation, handle}, state),
    do: {:noreply, arm_quiet(state, handle)}

  # The shared stream stopped. Its conversations' outages are timed and told
  # as a listener's own are.
  def handle_info({:shared_outages, rows}, state),
    do: {:noreply, Enum.reduce(rows, state, &arm_outage(&2, &1))}

  # The shared stream is back and has stayed up.
  def handle_info({:shared_recovered, handles}, state) do
    {:noreply,
     Enum.reduce(handles, state, fn handle, acc ->
       acc |> confirm_feed_recovery(handle) |> arm_quiet(handle)
     end)}
  end

  # The shared stream has read everything the Server had since it opened: each
  # conversation's close time is read now, and not with rows still unread.
  def handle_info(:shared_caught_up, state) do
    case DB.query(
           state.db,
           "SELECT h.handle FROM harklight_wake_handles h WHERE #{@closable_sql} ORDER BY h.createdAt,h.handle"
         ) do
      {:ok, rows} ->
        {:noreply, Enum.reduce(rows, state, fn [handle], acc -> arm_quiet(acc, handle) end)}

      {:error, reason} ->
        HarklightFailures.log_db_failure("shared feed close read", reason)
        {:noreply, state}
    end
  end

  def handle_info({:feed_captured, pid, handle}, state) do
    if state.workers[handle] == pid,
      do: {:noreply, arm_quiet(state, handle)},
      else: {:noreply, state}
  end

  def handle_info({:conversation_quiet, handle, token}, state) do
    case Map.get(state.quiet_timers, handle) do
      {_, ^token} ->
        now = state.wall_now.()

        completed =
          if Tightbeam.HarklightHub.enabled?(),
            do: complete_closed(state.db, handle, state.quiet_after, now),
            else: complete_quiet(state.db, handle, now - state.quiet_after, now)

        case completed do
          {:ok, [^handle]} ->
            state = %{state | quiet_timers: Map.delete(state.quiet_timers, handle)}
            {:noreply, stop_worker(state, handle)}

          {:ok, []} ->
            {:noreply, arm_quiet(state, handle)}

          {:error, reason} ->
            HarklightFailures.log_db_failure("listener quiet completion", reason)

            timer =
              Process.send_after(
                self(),
                {:conversation_quiet, handle, token},
                pending_retry_delay(state)
              )

            {:noreply,
             %{state | quiet_timers: Map.put(state.quiet_timers, handle, {timer, token})}}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:feed_recovered, pid, handle, token}, state) do
    if state.workers[handle] == pid and state.launch_owners[handle] == token and
         not MapSet.member?(state.stopping, handle) and not MapSet.member?(state.restart, handle) do
      {:noreply, state |> confirm_feed_recovery(handle) |> arm_quiet(handle)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:listener_start_failed, pid, handle, status, diagnosed?}, state) do
    if state.workers[handle] == pid and not MapSet.member?(state.stopping, handle) and
         not MapSet.member?(state.restart, handle) do
      {:noreply, apply_feed_result(state, handle, nil, {:unread_custody, status, true})}
    else
      unless diagnosed?, do: log_fenced_listener_failure(state, handle, status)
      {:noreply, state}
    end
  end

  def handle_info({:feed_result, pid, token, result}, state) do
    case Enum.find(state.workers, fn {_handle, worker} -> worker == pid end) do
      {handle, ^pid} when is_map_key(state.launch_owners, handle) ->
        if state.launch_owners[handle] == token,
          do:
            {:noreply, state |> not_reading(handle) |> apply_feed_result(handle, token, result)},
          else: {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  # DOWN owns worker bookkeeping. Linked exits also shut down the worker
  # when its manager crashes.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # A conversation that went quiet while the gateway was down is started like
  # the others: its feed is read to the end first, and catching up finishes it.
  defp read_restore(db) do
    with {:ok, rows} <-
           DB.query(
             db,
             """
             SELECT h.handle,#{choice_sql()},
               s.handle IS NOT NULL OR p.handle IS NOT NULL,h.lastError
             FROM harklight_wake_handles h
             LEFT JOIN harklight_feed_stops s ON s.handle=h.handle
             LEFT JOIN harklight_feed_pauses p ON p.handle=h.handle
             WHERE h.state IN ('active','unavailable')
             ORDER BY h.createdAt,h.handle
             """
           ),
         {:ok, outages} <- Outage.pending(db) do
      {:ok, rows, outages}
    end
  end

  defp restore_conversations(state, rows, outages) do
    # A recovery gathered before a restart is still told.
    state = arm_recoveries(state)

    # Nothing recovers a held conversation, so its outage is not announced.
    rows =
      Enum.map(rows, fn [handle, choice, recorded, last_error] ->
        {handle, HarklightHoldReason.from_record(choice, recorded, last_error), recorded}
      end)

    held = for {handle, hold, _} <- rows, hold != nil, into: MapSet.new(), do: handle

    state =
      outages
      |> Enum.reject(&MapSet.member?(held, hd(&1)))
      |> Enum.reduce(state, &arm_outage(&2, &1))

    state =
      rows
      |> Enum.sort_by(fn {_, hold, _} -> hold != nil end)
      |> Enum.reduce(state, fn {handle, hold, recorded}, acc ->
        # A first or stopped open requires an explicit choice. Checking its
        # custody separately leaves the caller's explicit open available.
        mode =
          if hold in [:first_open_pending, :pending_open_stopped] or (hold && recorded == 1),
            do: :fenced,
            else: :startup

        start_worker(acc, handle, mode)
      end)

    {:noreply, state}
  end

  defp caught_up(state, handle),
    do: arm_quiet(%{state | caught_up: MapSet.put(state.caught_up, handle)}, handle)

  defp not_reading(state, handle),
    do: cancel_quiet(%{state | caught_up: MapSet.delete(state.caught_up, handle)}, handle)

  # One timer per conversation whose requests have all ended, due when it goes
  # quiet. It runs only while the conversation's listener has caught up and is
  # reading, so a conversation is never finished with part of its feed unread:
  # a listener that stops takes the timer with it, and the next one sets it
  # when it has caught up. A capture, a committed end, a recovery or a fresh
  # start re-reads it.
  #
  # On the shared stream no conversation has a listener of its own, and the
  # timer is due when the Server closes Chat on the conversation's last
  # message; the delay is used only for a message the Server gave no time for.
  # The stream says when a conversation's rows changed and when it has first
  # caught up, and the timer is read again then.
  defp arm_quiet(state, handle) do
    state = cancel_quiet(state, handle)

    due =
      cond do
        Tightbeam.HarklightHub.enabled?() ->
          DB.query(
            state.db,
            "SELECT #{conversation_closes_sql("?2")} FROM harklight_wake_handles h WHERE h.handle=?1 AND #{@closable_sql}",
            [handle, state.quiet_after]
          )

        MapSet.member?(state.caught_up, handle) ->
          DB.query(
            state.db,
            "SELECT #{@conversation_ended_sql}+?2 FROM harklight_wake_handles h WHERE h.handle=?1 AND #{unheld_sql()}",
            [handle, state.quiet_after]
          )

        true ->
          false
      end

    case due do
      false ->
        state

      {:ok, [[due]]} when is_integer(due) ->
        token = make_ref()
        delay = max(due - state.wall_now.(), 0)
        timer = Process.send_after(self(), {:conversation_quiet, handle, token}, delay)
        %{state | quiet_timers: Map.put(state.quiet_timers, handle, {timer, token})}

      {:ok, _} ->
        state

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener quiet read", reason)
        state
    end
  end

  defp cancel_quiet(state, handle) do
    case Map.pop(state.quiet_timers, handle) do
      {{timer, _token}, timers} ->
        Process.cancel_timer(timer)
        %{state | quiet_timers: timers}

      {nil, _} ->
        state
    end
  end

  # Completes the conversation if its last request ended at or before `before`,
  # and returns it. Decided and written in one transaction, so a request
  # registered meanwhile keeps its conversation open.
  defp complete_quiet(db, handle, before, now) do
    DB.transaction(db, fn txn ->
      rows =
        Txn.q(
          txn,
          """
          SELECT h.handle FROM harklight_wake_handles h
          WHERE h.handle=?2 AND #{unheld_sql()} AND #{@conversation_ended_sql}<=?1
          """,
          [before, handle]
        )

      for [quiet] <- rows do
        :ok = mark_finished_in_txn(txn, quiet, :complete, now)
        quiet
      end
    end)
  end

  defp conversation_closes_sql(delay), do: String.replace(@conversation_closes_sql, "?Q", delay)

  # The shared stream's rule: completes the conversation if nothing more can
  # arrive in it, and returns it. Rows kept for it have no one left to go to and
  # are dropped with it. Its followers stay: a row that still arrives follows
  # the conversation again, and is theirs as much as the session's.
  defp complete_closed(db, handle, delay, now) do
    with {:ok, closed} <-
           DB.transaction(db, fn txn ->
             rows =
               Txn.q(
                 txn,
                 """
                 SELECT h.handle FROM harklight_wake_handles h
                 WHERE h.handle=?2 AND #{@closable_sql} AND #{conversation_closes_sql("?3")}<=?1
                 """,
                 [now, handle, delay]
               )

             for [finished] <- rows do
               kept =
                 Txn.q(
                   txn,
                   "DELETE FROM harklight_account_feed_kept WHERE handle=?1 RETURNING rev",
                   [finished]
                 )

               :ok = mark_finished_in_txn(txn, finished, :complete, now, :keep)
               {finished, Enum.map(kept, &hd/1)}
             end
           end) do
      for {finished, revs} <- closed, revs != [] do
        Logger.warning(
          "Harklight shared feed kept rows dropped (conversation finished with no session to give them to) " <>
            "handle=#{finished} rev=#{revs |> Enum.sort() |> Enum.join(",")}."
        )
      end

      {:ok, Enum.map(closed, &elem(&1, 0))}
    end
  end

  defp retry_restore(state) do
    Process.send_after(self(), :restore, @feed_read_retry_delay)
    {:noreply, %{state | restore_task: nil}}
  end

  defp worker_down(state, ref, reason) do
    case Map.pop(state.refs, ref) do
      {nil, _} ->
        {:noreply, state}

      {handle, refs} ->
        close_write_gate(state, handle)
        deferred_read = MapSet.member?(state.restart, {handle, :deferred_read})
        {deferred_start, deferred_starts} = Map.pop(state.deferred_starts, handle)
        launched? = Map.has_key?(state.launch_owners, handle)
        state = not_reading(state, handle)

        state = %{
          state
          | refs: refs,
            workers: Map.delete(state.workers, handle),
            starts_in_flight: MapSet.delete(state.starts_in_flight, handle),
            deferred_starts: deferred_starts,
            ports: Map.delete(state.ports, handle),
            launch_owners: Map.delete(state.launch_owners, handle),
            write_gates: Map.delete(state.write_gates, handle),
            restart:
              state.restart
              |> MapSet.delete({handle, :deciding})
              |> MapSet.delete({handle, :deferred_read})
        }

        cond do
          Map.has_key?(state.owner_holds, handle) ->
            state = %{state | stopping: MapSet.delete(state.stopping, handle)}
            {:noreply, persist_owner_hold(state, handle)}

          MapSet.member?(state.stopping, handle) ->
            state = %{
              state
              | stopping: MapSet.delete(state.stopping, handle),
                manual_starts: MapSet.delete(state.manual_starts, handle)
            }

            state =
              complete_retry_waiter(
                state,
                handle,
                {:failed, "listener start stopped before feed catch-up completed",
                 retry_waiter_started_for(state, handle)}
              )

            cond do
              unread_exit_custody?(state, handle) ->
                {:noreply, read_exit_custody(state, handle, :recover)}

              Map.has_key?(state.pending_failures, handle) ->
                {:noreply,
                 schedule_listener_retry(state, handle, pending_retry_delay(state), :recover)}

              true ->
                {:noreply, state |> cancel_outage_timer(handle) |> stop_recovery_owner(handle)}
            end

          MapSet.member?(state.restart, handle) ->
            mode =
              if MapSet.member?(state.restart, {handle, :new_request}),
                do: :new_request,
                else: :existing

            state = %{
              state
              | restart:
                  state.restart |> MapSet.delete(handle) |> MapSet.delete({handle, :new_request})
            }

            if unread_exit_custody?(state, handle) do
              {:noreply, read_exit_custody(state, handle, {:replace, mode})}
            else
              {:noreply, start_worker(state, handle, mode)}
            end

          deferred_start ->
            {:noreply, resume_deferred_start(state, handle, deferred_start)}

          deferred_read ->
            mode = if MapSet.member?(state.manual_starts, handle), do: :retry, else: :existing
            {:noreply, defer_listener_start(state, handle, mode)}

          true ->
            state = count_owner_exit(state, handle, reason)
            {:noreply, recover_after_worker_exit(state, handle, launched?)}
        end
    end
  end

  defp count_owner_exit(state, _handle, :normal), do: state

  defp count_owner_exit(state, handle, _reason) do
    %{state | owner_crashes: Map.update(state.owner_crashes, handle, 1, &(&1 + 1))}
  end

  defp recover_after_worker_exit(state, handle, launched?) do
    action =
      if MapSet.member?(state.manual_starts, handle) or Map.has_key?(state.retry_waiters, handle),
        do: :manual_failure,
        else: :recover

    state = %{state | manual_starts: MapSet.delete(state.manual_starts, handle)}

    cond do
      owner_restart_exhausted?(state, handle) ->
        exhaust_worker_restarts(state, handle)

      state.failures[handle] == :uncertain ->
        project_pending_failure(state, handle, {:read_exit, :uncertain, action})

      unread_exit_custody?(state, handle) ->
        read_exit_custody(state, handle, action)

      Map.has_key?(state.failures, handle) ->
        project_pending_failure(state, handle, action)

      true ->
        fallback = {"listener_terminated", state.wall_now.(), not launched?}
        project_pending_failure(state, handle, {:read_exit, fallback, action})
    end
  end

  defp unread_exit_custody?(state, handle),
    do: match?({:unread_custody, _, _}, state.failures[handle])

  defp read_exit_custody(state, handle, action) do
    {:unread_custody, status, ended?} = state.failures[handle]
    observed = {status, state.wall_now.(), ended?}
    project_pending_failure(state, handle, {:read_exit, observed, action})
  end

  defp recover_exit_with_custody(state, handle, fallback, action, {:error, _}) do
    schedule_listener_retry(
      state,
      handle,
      @feed_read_retry_delay,
      {:read_exit, fallback, action}
    )
  end

  defp recover_exit_with_custody(state, handle, :uncertain, action, :clear) do
    state = %{state | failures: Map.put(state.failures, handle, "listener_terminated")}
    project_pending_failure(state, handle, action)
  end

  defp recover_exit_with_custody(state, handle, :uncertain, action, {:ok, {_, at, _}} = result) do
    recover_exit_with_custody(state, handle, {"listener_terminated", at, false}, action, result)
  end

  defp recover_exit_with_custody(state, handle, fallback, action, result) do
    {status, at, ended?} = fallback

    evidence =
      case result do
        :clear ->
          fallback

        {:ok, evidence} when status == "listener_terminated" ->
          evidence

        {:ok, previous} ->
          failure_evidence(previous, status, ended?, fn -> at end)
      end

    if result != {:ok, evidence}, do: FeedCustody.remember(state.custody_dir, handle, evidence)

    {status, _, _} = evidence

    state = %{
      state
      | failures: Map.put(state.failures, handle, status),
        pending_failures: Map.put(state.pending_failures, handle, evidence)
    }

    project_pending_failure(state, handle, action)
  end

  defp owner_restart_exhausted?(state, handle),
    do: Map.get(state.owner_crashes, handle, 0) > @owner_restart_limit

  # Restart only after the preceding worker has exited and its failure is durable.
  defp recover_worker(state, handle), do: project_pending_failure(state, handle, :recover)

  defp project_pending_failure(state, handle, {:read_exit, _, _} = phase),
    do: check_recovery(state, handle, phase, :read_exit_custody)

  defp project_pending_failure(state, handle, action) do
    case Map.fetch(state.pending_failures, handle) do
      {:ok, _evidence} when action != :manual_failure and is_integer(state.overload_until) ->
        case overload_wait(state) do
          0 -> project_pending_failure(%{state | overload_until: nil}, handle, action)
          wait -> schedule_listener_retry(state, handle, wait, action)
        end

      {:ok, evidence} ->
        check_recovery(state, handle, {:project, action}, {:project_failure, evidence})

      :error ->
        resume_after_projection(state, handle, action)
    end
  end

  defp resume_after_projection(state, handle, :recover) do
    status = Map.get(state.failures, handle, "listener_terminated")

    if retryable_failure?(status),
      do: check_recovery(state, handle, :decide, {:check_retry, status}),
      else: state |> cancel_outage_timer(handle) |> stop_recovery_owner(handle)
  end

  defp resume_after_projection(state, handle, :manual_failure),
    do: check_recovery(state, handle, :failure_reason, :failure_reason)

  defp resume_after_projection(state, handle, {:replace, mode}) do
    cond do
      retryable_failure?(Map.fetch!(state.failures, handle)) ->
        start_worker(state, handle, mode)

      MapSet.member?(state.manual_starts, handle) ->
        state = %{state | manual_starts: MapSet.delete(state.manual_starts, handle)}
        resume_after_projection(state, handle, :manual_failure)

      true ->
        resume_after_projection(state, handle, :recover)
    end
  end

  defp resume_after_projection(state, handle, mode), do: start_worker(state, handle, mode)

  defp check_recovery(state, handle, phase, request) do
    if Map.has_key?(state.recovery_checks, handle) do
      state
    else
      {pid, state} = find_recovery_owner(state, handle)
      gate = :atomics.new(1, [])
      check = make_ref()

      send(pid, {request, check, gate})
      %{state | recovery_checks: Map.put(state.recovery_checks, handle, {check, gate, phase})}
    end
  end

  defp find_recovery_owner(state, handle) do
    case Map.fetch(state.recovery_owners, handle) do
      {:ok, {pid, _}} ->
        {pid, state}

      :error ->
        manager = self()

        settings =
          Map.take(state, [
            :db,
            :custody_dir,
            :sustain_retries,
            :retry_delays,
            :retry_jitter,
            :outage_notice_delay,
            :wall_now
          ])

        {:ok, pid} =
          Task.start_link(fn ->
            own_recovery(manager, settings, handle, %{attempt: 0, outage: nil})
          end)

        owners = Map.put(state.recovery_owners, handle, {pid, Process.monitor(pid)})
        {pid, %{state | recovery_owners: owners}}
    end
  end

  defp own_recovery(manager, settings, handle, recovery) do
    receive do
      {{:check_retry, status}, ref, gate} ->
        if :atomics.get(gate, 1) == 0 do
          decision = recovery_decision(settings, handle, status, recovery.attempt, gate)
          send(manager, {:recovery_checked, handle, ref, decision})
        end

        own_recovery(manager, settings, handle, recovery)

      {{:project_failure, evidence}, ref, gate} ->
        if :atomics.get(gate, 1) == 0 do
          FeedCustody.retry_write(settings.custody_dir, handle)
          result = project_feed_failure(settings.db, handle, evidence, nil, gate)
          cleared? = clear_projected_custody(settings.custody_dir, handle, result)
          send(manager, {:failure_projected, handle, ref, result, cleared?})
        end

        own_recovery(manager, settings, handle, recovery)

      {:read_exit_custody, ref, gate} ->
        if :atomics.get(gate, 1) == 0 do
          result = FeedCustody.pending(settings.custody_dir, handle)
          send(manager, {:exit_custody_checked, handle, ref, result})
        end

        own_recovery(manager, settings, handle, recovery)

      {:failure_reason, ref, gate} ->
        if :atomics.get(gate, 1) == 0 do
          reason = retry_failure_reason(settings.db, handle)
          send(manager, {:retry_failure_reason, handle, ref, reason})
        end

        own_recovery(manager, settings, handle, recovery)

      {:check_held, ref, gate} ->
        if :atomics.get(gate, 1) == 0 do
          result = FeedCustody.pending(settings.custody_dir, handle)
          send(manager, {:held_custody_checked, handle, ref, result})
        end

        own_recovery(manager, settings, handle, recovery)

      {:set_attempt, next} ->
        own_recovery(manager, settings, handle, %{recovery | attempt: next})

      {:retry_due, token, action} ->
        send(manager, {:retry_listener, handle, token, action})
        own_recovery(manager, settings, handle, recovery)

      {:arm_outage, episode, started, token} ->
        delay = max(0, started + settings.outage_notice_delay - settings.wall_now.())
        timer = Process.send_after(self(), {:outage_due, episode, token}, delay)
        own_recovery(manager, settings, handle, %{recovery | outage: {timer, token}})

      {:cancel_outage, token} ->
        outage =
          case recovery.outage do
            {timer, ^token} ->
              Process.cancel_timer(timer)
              nil

            other ->
              other
          end

        own_recovery(manager, settings, handle, %{recovery | outage: outage})

      {:outage_due, episode, token} ->
        recovery =
          case recovery.outage do
            {_, ^token} ->
              send(manager, {:outage_notice, handle, episode, token})
              %{recovery | outage: nil}

            _ ->
              recovery
          end

        own_recovery(manager, settings, handle, recovery)

      :stop ->
        :ok
    end
  end

  defp recovery_owner_down(state, handle, reason) do
    {check, checks} = Map.pop(state.recovery_checks, handle)
    {outage, arms} = Map.pop(state.outage_arms, handle)

    case check do
      {_ref, gate, _phase} -> :atomics.put(gate, 1, 1)
      nil -> :ok
    end

    state = %{
      state
      | recovery_checks: checks,
        recovery_owners: Map.delete(state.recovery_owners, handle),
        outage_arms: arms
    }

    state = count_owner_exit(state, handle, reason)

    if owner_restart_exhausted?(state, handle) do
      exhaust_worker_restarts(state, handle)
    else
      state = if outage, do: arm_outage(state, elem(outage, 0)), else: state
      resume_recovery_owner(state, handle, check)
    end
  end

  defp resume_recovery_owner(state, handle, check) do
    case check do
      nil ->
        case Map.fetch(state.retry_actions, handle) do
          {:ok, action} -> schedule_listener_retry(state, handle, @feed_read_retry_delay, action)
          :error -> state
        end

      {_ref, _gate, phase} ->
        action =
          case phase do
            :decide -> :recover
            :held -> :fenced
            :failure_reason -> :manual_failure
            {:project, existing_action} -> existing_action
            {:read_exit, _, _} = read -> read
          end

        schedule_listener_retry(state, handle, @feed_read_retry_delay, action)
    end
  end

  defp exhaust_worker_restarts(state, handle) do
    state =
      state
      |> cancel_outage_timer(handle)
      |> stop_recovery_owner(handle)

    state = %{
      state
      | owner_holds: Map.put_new_lazy(state.owner_holds, handle, state.wall_now),
        manual_starts: MapSet.delete(state.manual_starts, handle),
        admission_queue: List.keydelete(state.admission_queue, handle, 0),
        restart: state.restart |> MapSet.delete(handle) |> MapSet.delete({handle, :new_request})
    }

    case Map.fetch(state.workers, handle) do
      {:ok, worker} ->
        request_worker_close(state, handle, worker)
        %{state | stopping: MapSet.put(state.stopping, handle)}

      :error ->
        persist_owner_hold(state, handle)
    end
  end

  defp persist_owner_hold(state, handle) do
    case Map.fetch(state.owner_holds, handle) do
      {:ok, observed_at} ->
        %{db: db, custody_dir: dir} = state

        {:noreply, state} =
          read_listener_command(state, {:owner_hold, handle}, nil, fn ->
            write_owner_hold(db, dir, handle, observed_at)
          end)

        state

      :error ->
        state
    end
  end

  defp write_owner_hold(db, dir, handle, observed_at) do
    fallback = {"listener_owner_crash_limit", observed_at, false}

    {evidence, owns_intent?} =
      case FeedCustody.pending(dir, handle) do
        :clear ->
          FeedCustody.remember(dir, handle, fallback)
          FeedCustody.retry_write(dir, handle)
          {fallback, true}

        {:ok, {"listener_owner_crash_limit", _, _} = evidence} ->
          {evidence, true}

        _ ->
          {fallback, false}
      end

    result = project_feed_failure(db, handle, evidence)
    if owns_intent?, do: clear_projected_custody(dir, handle, result)
    result
  end

  defp stop_recovery_owner(state, handle) do
    state = cancel_retry(state, handle)

    case Map.pop(state.recovery_owners, handle) do
      {nil, _} ->
        state

      {{pid, monitor}, owners} ->
        Process.demonitor(monitor, [:flush])
        send(pid, :stop)
        %{state | recovery_owners: owners}
    end
  end

  defp recovery_decision(settings, handle, status, attempt, gate) do
    case DB.query(
           settings.db,
           "SELECT sessionKey,host,state FROM harklight_wake_handles WHERE handle=?1",
           [handle]
         ) do
      {:ok, [[_session_key, host, handle_state]]} when handle_state != "complete" ->
        fallback = if settings.sustain_retries, do: List.last(settings.retry_delays)

        delay =
          if refused_identity?(status) or no_pending_route?(status),
            do: List.last(settings.retry_delays),
            else: Enum.at(settings.retry_delays, attempt, fallback)

        case listener_eligibility(settings.db, handle, host) do
          {:ok, true} when is_integer(delay) ->
            next = min(attempt + 1, length(settings.retry_delays))
            {:retry, jitter(delay, settings.retry_jitter), next}

          {:ok, _} ->
            case finish_recovery(settings.db, handle, status, gate) do
              {:ok, _} ->
                :finished

              {:error, reason} ->
                log_feed_write_failure("listener recovery completion", reason)
                :defer
            end

          {:error, _} ->
            :defer
        end

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener recovery row lookup", reason)
        :defer

      _ ->
        :finished
    end
  end

  defp apply_recovery_decision(state, handle, {:retry, delay, attempt}) do
    {owner, _} = Map.fetch!(state.recovery_owners, handle)
    send(owner, {:set_attempt, attempt})
    schedule_listener_retry(state, handle, delay, :existing)
  end

  defp apply_recovery_decision(state, handle, :defer),
    do: schedule_listener_retry(state, handle, @feed_read_retry_delay, :recover)

  defp apply_recovery_decision(state, handle, :finished),
    do: state |> cancel_outage_timer(handle) |> stop_recovery_owner(handle)

  defp observe_feed_failure(state, handle, status, ended? \\ false) do
    state
    |> remember_feed_failure(handle, status, ended?)
    |> persist_feed_failure(handle)
  end

  defp remember_feed_failure(state, handle, status, ended?) do
    state = observe_transport_failure(state, handle, status)
    previous = Map.get(state.pending_failures, handle)
    evidence = failure_evidence(previous, status, ended?, state.wall_now)

    if evidence != previous, do: FeedCustody.remember(state.custody_dir, handle, evidence)

    %{
      state
      | failures: Map.put(state.failures, handle, status),
        pending_failures: Map.put(state.pending_failures, handle, evidence)
    }
  end

  defp failure_evidence(previous, status, ended?, wall_now) do
    case previous do
      {^status, at, ended_before?} ->
        {status, at, ended_before? or ended?}

      {earlier, at, ended_before?} ->
        if retryable_failure?(status) and not reported_failure?(status),
          do: {earlier, at, ended_before? or ended?},
          else: {status, wall_now.(), ended?}

      nil ->
        {status, wall_now.(), ended?}
    end
  end

  defp observe_transport_failure(state, handle, {:harklight_failure, {_error, code}, "listen", _})
       when code in @transport_failure_codes do
    now = System.monotonic_time(:millisecond)

    failures =
      state.transport_failures
      |> Map.filter(fn {_handle, at} -> now - at < state.cooldown_window end)
      |> Map.put(handle, now)

    state = %{state | transport_failures: failures}

    if state.cooldown_level > 0 or map_size(failures) >= state.cooldown_threshold do
      level = min(state.cooldown_level + 1, 10)
      ceiling = min(state.cooldown_base * Integer.pow(2, level - 1), state.cooldown_max)
      delay = jitter(ceiling, state.retry_jitter)

      %{
        state
        | cooldown_until: max(state.cooldown_until || now, now + delay),
          cooldown_level: level
      }
    else
      state
    end
  end

  defp observe_transport_failure(state, _handle, _status), do: state

  defp persist_feed_failure(state, handle) do
    case Map.fetch(state.pending_failures, handle) do
      # The pending evidence stays in custody; a scheduled retry writes it.
      {:ok, _evidence} when is_integer(state.overload_until) ->
        if overload_wait(state) > 0,
          do: state,
          else: persist_feed_failure(%{state | overload_until: nil}, handle)

      {:ok, evidence} ->
        FeedCustody.retry_write(state.custody_dir, handle)

        # Keep pending evidence when SQLite refuses admission.
        result = project_feed_failure(state.db, handle, evidence)
        accept_failure_projection(state, handle, result)

      :error ->
        state
    end
  end

  defp project_feed_failure(db, handle, {status, at, ended?}, token \\ nil, gate \\ nil) do
    DB.refusable(fn ->
      DB.transaction(db, fn txn ->
        if gate, do: verify_write_gate(gate)
        if token, do: FeedCustody.verify_launch_in_txn(txn, handle, token)

        projected =
          cond do
            not retryable_failure?(status) ->
              mark_finished_in_txn(txn, handle, status, at)

            first_open_held_in_txn?(txn, handle) ->
              unopened_in_txn(txn, handle, status, at)

            true ->
              if pending_open_enabled?() and cursor_expired?(status),
                do: HarklightFeedPosition.want_pending_open_in_txn(txn, handle)

              Outage.start_in_txn(txn, handle, failure_details(status), at)
          end

        if ended?, do: FeedCustody.release_launch_in_txn(txn, handle)
        projected
      end)
    end)
    |> case do
      {:error, reason} = failure ->
        # An overload refusal is reported once per backoff step by the manager.
        unless DB.overload_error?(reason),
          do: log_feed_write_failure("listener failure projection", reason)

        failure

      result ->
        result
    end
  end

  defp log_feed_write_failure(_step, %RuntimeError{message: "listener_fenced"}), do: :ok

  defp log_feed_write_failure(step, reason), do: HarklightFailures.log_db_failure(step, reason)

  defp accept_failure_projection(state, handle, result) do
    cleared? = clear_projected_custody(state.custody_dir, handle, result)
    note_failure_projection(state, handle, result, cleared?)
  end

  defp clear_projected_custody(dir, handle, {:ok, _}) do
    case FeedCustody.forget(dir, handle) do
      :ok ->
        true

      {:error, reason} ->
        HarklightFailures.log_local_failure("listener custody cleanup", Atom.to_string(reason))
        false
    end
  end

  defp clear_projected_custody(_dir, _handle, _error), do: false

  defp note_failure_projection(state, handle, result, cleared?) do
    state =
      if cleared?,
        do: %{state | pending_failures: Map.delete(state.pending_failures, handle)},
        else: state

    state = note_write_outcome(state, result, "listener failure projection")

    case result do
      {:ok, [outage_handle, episode, _, _] = row} ->
        HarklightCompatibility.incompatibility_seen(state.db, outage_handle, episode)
        arm_outage(state, row)

      {:ok, :ok} ->
        cancel_outage_timer(state, handle)

      _ ->
        state
    end
  end

  defp arm_feed_steady(state, handle, pid),
    do: Process.send_after(self(), {:feed_steady, handle, pid}, state.feed_steady_delay)

  defp arm_outage(state, [_handle, _episode, _started, notice]) when is_binary(notice), do: state

  defp arm_outage(state, [handle, episode, started, nil] = row) do
    if Map.has_key?(state.outage_arms, handle) do
      state
    else
      {owner, state} = find_recovery_owner(state, handle)
      token = make_ref()
      send(owner, {:arm_outage, episode, started, token})
      %{state | outage_arms: Map.put(state.outage_arms, handle, {row, token})}
    end
  end

  defp cancel_outage_timer(state, handle) do
    case Map.pop(state.outage_arms, handle) do
      {nil, _} ->
        state

      {{_row, token}, arms} ->
        {owner, _} = Map.fetch!(state.recovery_owners, handle)
        send(owner, {:cancel_outage, token})
        %{state | outage_arms: arms}
    end
  end

  # One backoff for every listener write the manager retries: an overloaded
  # owner is shared, so a refusal for one conversation delays all of them. The
  # step is logged once; the refusals inside it are not.
  defp note_write_outcome(state, {:ok, _}, _step),
    do: %{state | overload_level: 0, overload_until: nil}

  defp note_write_outcome(state, {:error, reason}, step) do
    if DB.overload_error?(reason) and overload_wait(state) == 0 do
      level = state.overload_level + 1

      ceiling =
        min(@feed_read_retry_delay * Integer.pow(2, min(level, 20)), state.overload_backoff_max)

      delay = jitter(ceiling, state.retry_jitter)

      Logger.warning(
        "Harklight #{step} deferred: database overloaded; listener writes retry in #{delay}ms"
      )

      %{
        state
        | overload_level: level,
          overload_until: System.monotonic_time(:millisecond) + delay
      }
    else
      state
    end
  end

  defp note_write_outcome(state, _result, _step), do: state

  defp overload_wait(%{overload_until: nil}), do: 0

  defp overload_wait(%{overload_until: until}),
    do: max(until - System.monotonic_time(:millisecond), 0)

  defp pending_retry_delay(state), do: max(overload_wait(state), @feed_read_retry_delay)

  defp jitter(delay, _) when delay <= 1, do: delay
  defp jitter(delay, false), do: delay
  defp jitter(delay, true), do: div(delay, 2) + :rand.uniform(delay - div(delay, 2))

  defp schedule_listener_retry(state, handle, delay, action) do
    state = cancel_retry(state, handle)
    {owner, state} = find_recovery_owner(state, handle)
    token = make_ref()
    timer = Process.send_after(owner, {:retry_due, token, action}, delay)

    %{
      state
      | retry_timers: Map.put(state.retry_timers, handle, {timer, token}),
        retry_actions: Map.put(state.retry_actions, handle, action)
    }
  end

  defp start_gone(state, handle) do
    if handle in Map.values(state.gone_tasks) do
      state
    else
      db = state.db
      {:ok, pid} = Task.start_link(fn -> send_origin_gone(db, handle) end)
      %{state | gone_tasks: Map.put(state.gone_tasks, Process.monitor(pid), handle)}
    end
  end

  # Only a definite permanent refusal, or a conversation with no receiver here,
  # ends listening. Every other failure retries from the saved checkpoint.
  defp retryable_failure?(:complete), do: false

  defp retryable_failure?(status),
    do:
      status not in ["origin_unavailable", "origin_host_mismatch", "listener_owner_crash_limit"] and
        not identity_revoked?(status)

  # These need an operator and are no proof the conversation is gone: keep the
  # position and ask again at the slowest pace.
  defp refused_identity?({:harklight_failure, {_, "feed_refused"}, _, diagnostic}),
    do: HarklightFailures.classify_agent_output({:refused_identity, diagnostic})

  defp refused_identity?(_), do: false

  defp no_pending_route?({:harklight_failure, {_, "no_pending_route"}, _, _}), do: true
  defp no_pending_route?(_), do: false

  defp cursor_expired?({:harklight_failure, "cursor_expired", _, _}), do: true
  defp cursor_expired?(_), do: false

  # A failure the Agent or the capture path identified, as opposed to a lost
  # connection or an unexplained exit. These outrank a closing child's silence.
  defp reported_failure?({:harklight_failure, {_error, code}, _, _}),
    do: code in @reported_agent_errors

  defp reported_failure?({:harklight_failure, error, _, _}), do: reported_failure?(error)

  defp reported_failure?(error), do: error in @reported_record_errors

  defp identity_revoked?({:harklight_failure, {_, "identity_revoked"}, _, _}), do: true
  defp identity_revoked?(_), do: false

  # A finished conversation cannot be opened, so retry is not offered for it.
  defp choice_reason(@first_open_pending, state) do
    open =
      if state == "complete",
        do: "",
        else: "It opens only with harklight-retry --session. "

    "This conversation has messages from before Harklight 0.2 and has not been opened since. " <>
      "Its first read can deliver earlier replies again. " <>
      open <> "To send, start a new conversation."
  end

  defp choice_reason(@pending_stopped, _state), do: pending_stopped_reason()

  defp pending_stopped_reason do
    "Harklight no longer accepts the saved position of this conversation's interrupted first read. " <>
      "Replies it had already served may be missing here; the conversation history has them. " <>
      "harklight-retry --session reads what is still waiting. To send, start a new conversation."
  end

  # A new send into a conversation that waits for a choice would not be heard.
  def first_open_pending(db, handle) do
    case DB.query(
           db,
           "SELECT h.state,#{choice_sql()} FROM harklight_wake_handles h WHERE h.handle=?1",
           [handle]
         ) do
      {:ok, [[state, code]]} when is_binary(code) ->
        {:error, code, choice_reason(code, state)}

      {:ok, _} ->
        :ok

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener first-open lookup", reason)
        {:error, "harklight_send_unavailable"}
    end
  end

  defp first_open_held_in_txn?(txn, handle),
    do:
      Txn.q(
        txn,
        "SELECT 1 FROM harklight_wake_handles h WHERE h.handle=?1 AND #{first_open_held_sql()}",
        [handle]
      ) != []

  @impl true
  def terminate(reason, state) do
    if state.admission_timer, do: Process.cancel_timer(elem(state.admission_timer, 0))
    Enum.each(state.retry_timers, fn {_, {timer, _}} -> Process.cancel_timer(timer) end)
    Enum.each(state.recovery_checks, fn {_, {_, gate, _}} -> :atomics.put(gate, 1, 1) end)
    Enum.each(state.recovery_owners, fn {_, {pid, _}} -> Process.exit(pid, :shutdown) end)

    Enum.each(state.pending_failures, fn {handle, _} ->
      FeedCustody.retry_write(state.custody_dir, handle)
    end)

    if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason) do
      deadline = Tightbeam.Application.shutdown_deadline(drain_deadline())

      workers =
        for {handle, _port} <- state.ports,
            pid = state.workers[handle],
            token = state.launch_owners[handle],
            into: %{} do
          close_write_gate(state, handle)
          send(pid, {:close_feed, self(), token, deadline})
          {pid, {handle, token}}
        end

      settle_draining_feeds(state, workers, deadline)
    end

    Enum.each(state.ports, fn {_handle, port} -> close_listener_port(port) end)
    Enum.each(state.workers, fn {_handle, worker} -> Process.exit(worker, :shutdown) end)
  end

  defp settle_draining_feeds(_state, workers, _deadline) when map_size(workers) == 0, do: :ok

  defp settle_draining_feeds(state, workers, deadline) do
    receive do
      {:feed_result, pid, token, result} when is_map_key(workers, pid) ->
        case workers[pid] do
          {handle, ^token} ->
            state = apply_feed_result(state, handle, token, result)
            settle_draining_feeds(state, Map.delete(workers, pid), deadline)

          _ ->
            settle_draining_feeds(state, workers, deadline)
        end
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> :ok
    end
  end

  defp drain_deadline, do: System.monotonic_time(:millisecond) + 1_000

  def handle_cast({:pointer_changed, session_key}, state) do
    {:ok, rows} =
      DB.query(
        state.db,
        "SELECT handle FROM harklight_wake_handles WHERE sessionKey=?1 AND state IN ('active','unavailable')",
        [session_key]
      )

    {:noreply, Enum.reduce(rows, state, fn [handle], acc -> force_worker(acc, handle) end)}
  end

  def handle_cast({:conversation_ended, handle}, state), do: {:noreply, arm_quiet(state, handle)}

  def handle_cast({:origin_changed, session_key}, state) do
    {:noreply, reconcile_origin(state, session_key)}
  end

  def handle_cast({:origin_retired, _session_key, handles, gone_handles}, state) do
    {:noreply, reconcile_retirement(state, handles, MapSet.new(gone_handles))}
  end

  @impl true
  def handle_cast({:activate, handle, true}, state) do
    {:noreply, force_worker(state, handle, :new_request)}
  end

  def handle_cast({:activate, handle, false}, state) do
    # Registration must interrupt an outstanding closure read, while an already
    # running listener continues normally.
    state =
      cond do
        MapSet.member?(state.restart, {handle, :deciding}) ->
          force_worker(state, handle, :new_request)

        true ->
          start_worker(state, handle, :new_request)
      end

    {:noreply, state}
  end

  def handle_cast({:origin_ready, session_key}, state) do
    {:ok, rows} =
      DB.query(
        state.db,
        "SELECT handle FROM harklight_wake_handles WHERE (sessionKey=?1 OR currentReceiverSessionKey=?1) AND state IN ('active','unavailable') ORDER BY createdAt,handle",
        [session_key]
      )

    {:noreply, Enum.reduce(rows, state, fn [handle], acc -> start_worker(acc, handle) end)}
  end

  defp reconcile_origin(state, session_key) do
    case DB.query(
           state.db,
           "SELECT handle,sessionKey,host,state FROM harklight_wake_handles WHERE sessionKey=?1 OR currentReceiverSessionKey=?1",
           [session_key]
         ) do
      {:ok, rows} ->
        reconcile_rows(state, rows, MapSet.new())

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener origin reconciliation read", reason)
        Process.send_after(self(), {:reconcile_origin, session_key}, @feed_read_retry_delay)
        state
    end
  end

  defp reconcile_retirement(state, handles, gone_handles) do
    Enum.reduce(handles, state, fn handle, acc ->
      case DB.query(
             acc.db,
             "SELECT handle,sessionKey,host,state FROM harklight_wake_handles WHERE handle=?1",
             [handle]
           ) do
        {:ok, rows} ->
          reconcile_rows(acc, rows, gone_handles)

        {:error, reason} ->
          HarklightFailures.log_db_failure("listener retirement reconciliation read", reason)
          defer_reconciliation(acc, handle, gone_handles)
      end
    end)
  end

  defp reconcile_rows(state, rows, gone_handles) do
    Enum.reduce(rows, state, fn [handle, origin_session_key, host, handle_state], acc ->
      case listener_eligibility(acc.db, handle, host) do
        {:ok, true} ->
          if handle_state == "complete", do: acc, else: start_worker(acc, handle)

        {:ok, false} ->
          # Persist invalidation before the worker's DOWN can reach observers.
          with {:ok, origin_active} <- session_active(acc.db, origin_session_key),
               :ok <- mark_finished(acc.db, handle, "origin_unavailable") do
            acc = stop_worker(acc, handle)
            notify_pending_origin_unavailable(acc.db, handle)

            cond do
              MapSet.member?(gone_handles, handle) ->
                mark_origin_gone_async(acc.db, handle)
                acc

              host == Placement.local_host_name() and origin_active ->
                start_gone(acc, handle)

              true ->
                acc
            end
          else
            {:error, _reason} -> defer_reconciliation(acc, handle, gone_handles)
          end

        {:error, _reason} ->
          defer_reconciliation(acc, handle, gone_handles)
      end
    end)
  end

  defp defer_reconciliation(state, handle, gone_handles) do
    gone = if MapSet.member?(gone_handles, handle), do: [handle], else: []
    Process.send_after(self(), {:reconcile_retirement, [handle], gone}, @feed_read_retry_delay)
    state
  end

  defp session_active(db, session_key) do
    with {:ok, rows} <-
           DB.query(db, "SELECT 1 FROM sessions WHERE sessionKey=?1 AND state='active'", [
             session_key
           ]) do
      {:ok, rows != []}
    else
      {:error, reason} = failure ->
        HarklightFailures.log_db_failure("listener origin eligibility read", reason)
        failure
    end
  end

  defp listener_eligibility(db, handle, host) do
    if host == Placement.local_host_name() do
      with {:ok, rows} <-
             DB.query(
               db,
               """
               SELECT 1
               FROM harklight_wake_handles h
               JOIN sessions s ON s.state='active'
               WHERE h.handle=?1 AND h.host=?2 AND (
                 s.sessionKey=COALESCE(h.currentReceiverSessionKey,h.sessionKey) OR EXISTS (
                   SELECT 1 FROM harklight_wake_follows f
                   WHERE f.handle=h.handle AND f.sessionKey=s.sessionKey AND f.state='open'
                 )
               )
               LIMIT 1
               """,
               [handle, host]
             ) do
        {:ok, rows != []}
      else
        {:error, reason} = failure ->
          HarklightFailures.log_db_failure("listener receiver eligibility read", reason)
          failure
      end
    else
      {:ok, false}
    end
  end

  defp actual_receiver_eligible_in_txn?(txn, handle, _session_key, _host) do
    [[receiver]] =
      Txn.q(
        txn,
        "SELECT COALESCE(currentReceiverSessionKey,sessionKey) FROM harklight_wake_handles WHERE handle=?1",
        [handle]
      )

    match?(%{state: "active"}, Org.get_in_txn(txn, receiver)) or
      Txn.q(
        txn,
        """
        SELECT 1
        FROM harklight_wake_follows f
        JOIN sessions s ON s.sessionKey=f.sessionKey
        WHERE f.handle=?1 AND f.state='open' AND s.state='active'
        LIMIT 1
        """,
        [handle]
      ) != []
  end

  defp mark_origin_gone_async(db, handle) do
    case Task.start(fn -> send_origin_gone(db, handle) end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Harklight origin #{handle} could not be marked gone: session-end task did not start (#{inspect(reason)})"
        )
    end
  end

  defp send_origin_gone(db, handle) do
    # The bundled Agent is not the one that holds a direct conversation.
    if direct_conversation?(db, handle), do: :ok, else: run_session_end(db, handle)
  end

  defp run_session_end(db, handle) do
    with executable when is_binary(executable) <- HarklightAgent.find_executable(),
         {:ok, env} <- feed_account_env(db, handle) do
      try do
        case HarklightAgent.run(executable, HarklightAgent.session_args(:end, handle), env) do
          {_output, 0} ->
            :ok

          {_output, status} ->
            Logger.warning(
              "Harklight origin #{handle} session-end gone command failed with exit status #{status}"
            )
        end
      rescue
        error ->
          Logger.warning(
            "Harklight origin #{handle} session-end gone command could not run (#{inspect(error.__struct__)})"
          )
      end
    else
      nil ->
        Logger.warning(
          "Harklight origin #{handle} could not be marked gone: #{HarklightAgent.missing_message()}"
        )

      {:error, code} ->
        Logger.warning("Harklight origin #{handle} could not be marked gone: #{code}")
    end
  end

  defp force_worker(state, handle, mode \\ :existing) do
    case Map.fetch(state.workers, handle) do
      {:ok, worker} ->
        request_worker_close(state, handle, worker)
        restart = MapSet.put(state.restart, handle)

        restart =
          if mode == :new_request, do: MapSet.put(restart, {handle, :new_request}), else: restart

        %{state | restart: restart, stopping: MapSet.delete(state.stopping, handle)}

      :error ->
        start_worker(state, handle, mode)
    end
  end

  defp stop_worker(state, handle) do
    exit_read = pending_exit_custody_read(state, handle)
    state = cancel_retry(state, handle)

    state =
      complete_retry_waiter(
        state,
        handle,
        {:failed, "listener receiver is no longer eligible",
         retry_waiter_started_for(state, handle)}
      )

    deferred =
      Enum.reduce(
        [handle, {handle, :retry}, {handle, :startup}, {handle, :new_request}],
        state.deferred,
        &MapSet.delete(&2, &1)
      )

    state = %{
      state
      | admission_queue: List.keydelete(state.admission_queue, handle, 0),
        manual_starts: MapSet.delete(state.manual_starts, handle),
        deferred: deferred
    }

    state =
      case exit_read do
        {:read_exit, observed, _} ->
          schedule_listener_retry(
            state,
            handle,
            @feed_read_retry_delay,
            {:read_exit, observed, :recover}
          )

        _ ->
          if Map.has_key?(state.pending_failures, handle),
            do: schedule_listener_retry(state, handle, @feed_read_retry_delay, :recover),
            else: state
      end

    case Map.fetch(state.workers, handle) do
      {:ok, worker} ->
        request_worker_close(state, handle, worker)

        %{
          state
          | stopping: MapSet.put(state.stopping, handle),
            restart:
              state.restart |> MapSet.delete(handle) |> MapSet.delete({handle, :new_request})
        }

      :error ->
        state
    end
  end

  defp request_worker_close(state, handle, worker) do
    close_write_gate(state, handle)

    case Map.fetch(state.launch_owners, handle) do
      {:ok, token} ->
        send(worker, {:close_feed, self(), token, drain_deadline()})
        Process.send_after(self(), {:feed_drain_timeout, handle, token}, 1_000)

      :error ->
        Process.exit(worker, :shutdown)
    end
  end

  defp close_write_gate(state, handle) do
    if gate = state.write_gates[handle], do: :atomics.put(gate, 1, 1)
  end

  defp valid_worker?(state, handle, {pid, _tag}) do
    Map.get(state.workers, handle) == pid and Process.alive?(pid) and
      not MapSet.member?(state.stopping, handle) and
      not MapSet.member?(state.restart, handle)
  end

  defp retry_waiter_started_for(state, handle) do
    case Map.get(state.retry_waiters, handle) do
      %{started_for: started_for} -> started_for
      _ -> %{eligibility_undecidable: true}
    end
  end

  defp complete_retry_waiter(state, handle, result) do
    case Map.pop(state.retry_waiters, handle) do
      {nil, _waiters} ->
        state

      {%{from: from}, waiters} ->
        GenServer.reply(from, result)
        %{state | retry_waiters: waiters}
    end
  end

  defp retry_failure_reason(db, handle) do
    case DB.query(
           db,
           """
           SELECT COALESCE(p.diagnostic,h.lastError)
           FROM harklight_wake_handles h LEFT JOIN harklight_feed_pauses p ON p.handle=h.handle
           WHERE h.handle=?1
           """,
           [handle]
         ) do
      {:ok, [[reason]]} when is_binary(reason) and reason != "" ->
        reason

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener retry failure lookup", reason)
        "listener start failed without a recorded reason"

      _ ->
        "listener start failed without a recorded reason"
    end
  end

  defp listener_start_in_flight?(state, handle) do
    List.keymember?(state.admission_queue, handle, 0) or
      MapSet.member?(state.starts_in_flight, handle) or
      Map.has_key?(state.retry_timers, handle) or
      Map.has_key?(state.recovery_checks, handle) or
      Map.has_key?(state.retry_waiters, handle) or
      MapSet.member?(state.restart, handle)
  end

  # A running or winding-down worker, or a pending gone request, accounts for
  # the handle; anything else on an active row means no one is listening.
  defp listener_present?(state, handle) do
    Map.has_key?(state.workers, handle) or handle in Map.values(state.gone_tasks) or
      MapSet.member?(state.deferred, handle)
  end

  defp listener_eligible_in_txn?(txn, handle, session_key, host) do
    host == Placement.local_host_name() and
      actual_receiver_eligible_in_txn?(txn, handle, session_key, host)
  end

  @impl true
  def handle_call({:launch_child, handle}, from, state) do
    if valid_worker?(state, handle, from) do
      case reserve_feed_token(state, handle) do
        {:ok, token, state} ->
          {:reply, {:ok, token, state.child_opts}, state}

        {:error, :feed_launch_unavailable} = error ->
          {:reply, error, %{state | restart: MapSet.put(state.restart, {handle, :deferred_read})}}
      end
    else
      {:reply, {:error, :listener_fenced}, state}
    end
  end

  def handle_call({:feed_registered, handle, token}, from, state) do
    if valid_worker?(state, handle, from) do
      {:reply, :ok, %{state | launch_owners: Map.put(state.launch_owners, handle, token)}}
    else
      {:reply, {:error, "listener_fenced"}, state}
    end
  end

  def handle_call({:launch_result, handle, token, result}, from, state) do
    if valid_worker?(state, handle, from) and state.launch_owners[handle] == token do
      case result do
        {:ok, port, initial} ->
          {:reply, {:ok, port, initial, token},
           %{state | ports: Map.put(state.ports, handle, port)}}

        {:error, reason} ->
          state = apply_feed_result(state, handle, token, failed_launch(reason))
          {:reply, {:error, :feed_open_accounted}, state}
      end
    else
      {:reply, {:error, :listener_fenced}, state}
    end
  end

  def handle_call({:unlistened_handles, handles}, _from, state) do
    {:reply,
     handles
     |> Enum.reject(&(listener_start_in_flight?(state, &1) or listener_present?(state, &1)))
     |> MapSet.new(), state}
  end

  def handle_call({kind, handle}, from, state) when kind in [:retry_handle, :retry_unlistened] do
    checking? =
      Enum.any?(state.listener_commands, fn
        {_, {{:retry, ^handle, _}, _}} -> true
        _ -> false
      end)

    cond do
      checking? ->
        {:reply, :in_progress, state}

      join_listener_start?(state, handle, kind) ->
        {:noreply, join_listener_start(state, handle, from)}

      retry_in_progress?(state, handle) ->
        {:reply, :in_progress, state}

      true ->
        db = state.db

        read_listener_command(state, {:retry, handle, kind}, from, fn ->
          DB.query(db, "SELECT state FROM harklight_wake_handles WHERE handle=?1", [handle])
        end)
    end
  end

  def handle_call({:restore_listener, session_key, handle}, from, state) do
    db = state.db

    read_listener_command(state, {:restore, handle}, from, fn ->
      restore_listener_eligibility(db, handle, session_key)
    end)
  end

  @impl true
  def handle_call({:feed_start, handle}, from, state) do
    result =
      if valid_worker?(state, handle, from) do
        with :ok <- ensure_feed_item_ids(state.db, handle) do
          case HarklightFeedPosition.start(state.db, handle, pending_open_enabled?()) do
            {:ok, start} -> {:ok, state.db, start}
            failure -> feed_start_unavailable(failure)
          end
        end
      else
        {:error, "listener_fenced"}
      end

    {:reply, result, state}
  end

  def handle_call({:pending_open, handle, step}, from, state) do
    if pending_open_enabled?() and valid_worker?(state, handle, from) do
      case DB.transaction(state.db, fn txn ->
             HarklightFeedPosition.pending_open_in_txn(txn, handle, step, &pending_open_stopped/4)
           end) do
        {:ok, :stopped} ->
          state = cancel_outage_timer(state, handle)
          {:reply, :stopped, %{state | stopping: MapSet.put(state.stopping, handle)}}

        {:ok, result} ->
          {:reply, result, state}

        {:error, reason} ->
          HarklightFailures.log_db_failure("listener pending-open projection", reason)
          {:reply, {:error, "capture_unavailable"}, state}
      end
    else
      {:reply, {:error, "listener_fenced"}, state}
    end
  end

  def handle_call({:feed_capture, handle, rev, frames, mode}, from, state) do
    if valid_worker?(state, handle, from) and
         (mode in [:baseline, :live] or pending_open_enabled?()) do
      manual? = MapSet.member?(state.manual_starts, handle)
      result = capture_feed_result(state.db, handle, rev, frames, mode, manual?)
      if match?({:ok, _}, result), do: Tightbeam.HarklightBounces.captured(frames)

      case result do
        {:ok, true} -> {:reply, :ok, confirm_feed_recovery(state, handle)}
        {:ok, false} -> {:reply, :ok, state}
        error -> {:reply, error, state}
      end
    else
      {:reply, {:error, "listener_fenced"}, state}
    end
  end

  def handle_call({:feed_prepared, handle, reply}, from, state) do
    if valid_worker?(state, handle, from) do
      state = %{state | restart: MapSet.delete(state.restart, {handle, :deciding})}

      {reply, state} =
        case reply do
          {:skip, gone?} ->
            state = %{state | stopping: MapSet.put(state.stopping, handle)}
            {:skip, if(gone?, do: start_gone(state, handle), else: state)}

          :defer ->
            state = remember_feed_failure(state, handle, "feed_preparation_unavailable", false)
            {:defer, %{state | restart: MapSet.put(state.restart, {handle, :deferred_read})}}

          {:custody, decision} ->
            deferred_starts = Map.put(state.deferred_starts, handle, decision)
            {:defer, %{state | deferred_starts: deferred_starts}}

          {:listen, _} ->
            {reply, %{state | failures: Map.delete(state.failures, handle)}}
        end

      {:reply, reply, state}
    else
      {:reply, :skip, state}
    end
  end

  def handle_call({:listener_port, handle, token, port}, from, state) do
    if valid_worker?(state, handle, from) and state.launch_owners[handle] == token do
      {:reply, :ok, %{state | ports: Map.put(state.ports, handle, port)}}
    else
      {:reply, {:error, "listener_fenced"}, state}
    end
  end

  def handle_call({:feed_ready, handle}, from, state) do
    valid? = valid_worker?(state, handle, from)
    state = if valid?, do: persist_feed_failure(state, handle), else: state

    result =
      if valid? and not Map.has_key?(state.pending_failures, handle) do
        # Injected listeners may report catch-up through the manager.
        case DB.refusable(fn ->
               with {:ok, _} <-
                      DB.query(
                        state.db,
                        "UPDATE harklight_wake_handles SET state='active',lastError=NULL,updatedAt=?2 WHERE handle=?1",
                        [handle, System.system_time(:millisecond)]
                      ) do
                 if MapSet.member?(state.manual_starts, handle) do
                   with {:ok, _} <-
                          DB.query(
                            state.db,
                            "DELETE FROM harklight_feed_pauses WHERE handle=?1",
                            [handle]
                          ) do
                     DB.query(state.db, "DELETE FROM harklight_feed_stops WHERE handle=?1", [
                       handle
                     ])
                   end
                 else
                   {:ok, []}
                 end
               end
             end) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            HarklightFailures.log_db_failure("listener feed-ready projection", reason)
            {:error, "feed_state_unavailable"}
        end
      else
        if valid?, do: {:error, "feed_state_unavailable"}, else: {:error, "listener_fenced"}
      end

    state =
      case result do
        :ok ->
          arm_feed_steady(state, handle, elem(from, 0))
          state |> note_feed_ready(handle) |> caught_up(handle)

        {:error, "feed_state_unavailable"} ->
          observe_feed_failure(state, handle, "feed_state_unavailable")

        _ ->
          state
      end

    {:reply, result, admit_feed(state)}
  end

  def handle_call({:finished, handle, status}, from, state) do
    if valid_worker?(state, handle, from) do
      state = observe_feed_failure(state, handle, status, true)
      if status != :complete, do: log_listener_failure(handle, status)

      state =
        complete_retry_waiter(
          state,
          handle,
          {:failed, retry_failure_reason(state.db, handle),
           retry_waiter_started_for(state, handle)}
        )

      {:reply, :ok, state}
    else
      log_fenced_listener_failure(state, handle, status)
      {:reply, :ok, state}
    end
  end

  defp log_fenced_listener_failure(_state, _handle, status)
       when status in [:complete, :fenced, "listener_fenced"],
       do: :ok

  defp log_fenced_listener_failure(state, handle, status) do
    case state.failures[handle] do
      ^status ->
        :ok

      {:unread_custody, ^status, _} ->
        :ok

      _ ->
        HarklightFailures.log_local_failure(
          "fenced listener finish",
          fenced_listener_failure_class(status)
        )
    end
  end

  defp fenced_listener_failure_class({:harklight_failure, {status, code}, _, _}) do
    if code in @reported_agent_errors or code in @transport_failure_codes or
         code == "no_pending_route",
       do: code,
       else: fenced_listener_failure_class(status)
  end

  defp fenced_listener_failure_class({:harklight_failure, status, _, _}),
    do: fenced_listener_failure_class(status)

  defp fenced_listener_failure_class(status)
       when status in @reported_record_errors or
              status in ~w(listener_stopped listener_failed capture_unavailable
                incomplete_line pending_token_invalid harklight_item_id_unmapped),
       do: status

  defp fenced_listener_failure_class(_status), do: "terminal_failure"

  defp reserve_feed_token(state, handle) do
    case Map.fetch(state.launch_owners, handle) do
      {:ok, token} ->
        {:ok, token, state}

      :error ->
        token = Tightbeam.Id.uuid4()

        with :ok <- FeedCustody.arm_launch(state.db, handle, token) do
          {:ok, token, %{state | launch_owners: Map.put(state.launch_owners, handle, token)}}
        end
    end
  end

  # Catch-up releases the manual wait. A live event or steady feed confirms recovery.
  defp note_feed_ready(state, handle) do
    state = %{
      state
      | manual_starts: MapSet.delete(state.manual_starts, handle),
        failures: Map.delete(state.failures, handle),
        starts_in_flight: MapSet.delete(state.starts_in_flight, handle)
    }

    case Map.get(state.retry_waiters, handle) do
      nil ->
        state

      %{started_for: started_for} ->
        complete_retry_waiter(state, handle, {:listening, started_for})
    end
  end

  defp pending_open_stopped(txn, handle, token, now) do
    Outage.finish_in_txn(txn, handle, false, now)

    [[session]] =
      Txn.q(txn, "SELECT sessionKey FROM harklight_wake_handles WHERE handle=?1", [handle])

    notify_owner_in_txn(
      txn,
      session,
      handle,
      "pending_open",
      "pending_token_invalid",
      "read",
      token,
      now
    )
  end

  defp apply_feed_result(state, handle, _token, {:projected, status, projection, cleared?}) do
    log_listener_failure(handle, status)
    state = observe_transport_failure(state, handle, status)
    state = %{state | failures: Map.put(state.failures, handle, status)}
    note_failure_projection(state, handle, projection, cleared?)
  end

  defp apply_feed_result(state, handle, _token, {:deferred_projection, status, evidence}) do
    log_listener_failure(handle, status)
    state = observe_transport_failure(state, handle, status)

    %{
      state
      | failures: Map.put(state.failures, handle, status),
        pending_failures: Map.put(state.pending_failures, handle, evidence)
    }
  end

  defp apply_feed_result(state, _handle, _token, :recorded_clean), do: state

  defp apply_feed_result(state, handle, _token, :fenced),
    do: %{state | stopping: MapSet.put(state.stopping, handle)}

  defp apply_feed_result(state, handle, token, :clean) do
    unless Map.has_key?(state.pending_failures, handle) do
      FeedCustody.release_launch(state.db, handle, token)
    end

    state
  end

  defp apply_feed_result(state, handle, _token, :uncertain) do
    # The next admission discovers the still-owned fence.
    %{state | failures: Map.put(state.failures, handle, :uncertain)}
  end

  defp apply_feed_result(state, handle, _token, {:unread_custody, status, ended?}) do
    log_listener_failure(handle, status)
    state = observe_transport_failure(state, handle, status)
    %{state | failures: Map.put(state.failures, handle, {:unread_custody, status, ended?})}
  end

  defp apply_feed_result(state, handle, _token, {:failed, status, ended?}) do
    log_listener_failure(handle, status)
    observe_feed_failure(state, handle, status, ended?)
  end

  defp arm_recoveries(%{recovery_timer: nil} = state) do
    timer = Process.send_after(self(), :announce_recoveries, state.recovery_gather_delay)
    %{state | recovery_timer: timer}
  end

  defp arm_recoveries(state), do: state

  defp confirm_feed_recovery(state, handle) do
    state =
      state
      |> cancel_outage_timer(handle)
      |> stop_recovery_owner(handle)
      |> arm_recoveries()

    if state.admission_timer, do: Process.cancel_timer(elem(state.admission_timer, 0))

    admit_feed(%{
      state
      | owner_crashes: Map.delete(state.owner_crashes, handle),
        transport_failures: Map.delete(state.transport_failures, handle),
        admission_timer: nil,
        cooldown_until: nil,
        cooldown_level: 0
    })
  end

  defp mark_finished(db, handle, status, now \\ System.system_time(:millisecond)) do
    case DB.transaction(db, fn txn -> mark_finished_in_txn(txn, handle, status, now) end) do
      {:ok, result} ->
        result

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener finish projection", reason)
        {:error, "listener_state_unavailable"}
    end
  end

  defp crash_limit_held_in_txn?(txn, handle) do
    case Txn.q(
           txn,
           """
           SELECT h.lastError FROM harklight_wake_handles h
           JOIN harklight_feed_stops s ON s.handle=h.handle
           WHERE h.handle=?1
           """,
           [handle]
         ) do
      [[error]] -> HarklightHoldReason.from_record(nil, 1, error) == :owner_crash_limit
      [] -> false
    end
  end

  defp mark_finished_in_txn(txn, handle, status, now, follows \\ :end) do
    case Txn.q(txn, "SELECT sessionKey,state FROM harklight_wake_handles WHERE handle=?1", [
           handle
         ]) do
      [[session_key, current_state]] when current_state in ["active", "unavailable"] ->
        completed = status == :complete
        next_state = if completed, do: "complete", else: "unavailable"

        {error, operation, diagnostic} =
          if completed, do: {nil, nil, nil}, else: failure_details(status)

        last_error =
          cond do
            error == "listener_owner_crash_limit" -> HarklightHoldReason.crash_limit_diagnostic()
            diagnostic -> error <> ": " <> diagnostic
            true -> error
          end

        if completed or not crash_limit_held_in_txn?(txn, handle) do
          Txn.q(
            txn,
            "UPDATE harklight_wake_handles SET state=?2,lastError=?3,updatedAt=?4 WHERE handle=?1",
            [handle, next_state, last_error, now]
          )
        end

        if completed, do: HarklightLifecycle.complete_in_txn(txn, handle, follows)

        Outage.finish_in_txn(txn, handle, false, now)

        if identity_revoked?(status) or status == "listener_owner_crash_limit" do
          Txn.q(txn, "INSERT OR IGNORE INTO harklight_feed_stops(handle) VALUES(?1)", [handle])
        end

        if not completed,
          do:
            notify_owner_in_txn(
              txn,
              session_key,
              handle,
              if(error == "origin_unavailable",
                do: "origin_unavailable",
                else: "listener_failure"
              ),
              error,
              operation,
              diagnostic,
              now
            )

        :ok

      _ ->
        :ok
    end
  end

  # An explicit first opening failed. It stays unopened, with no recovery to
  # report.
  defp unopened_in_txn(txn, handle, status, now) do
    {error, _operation, diagnostic} = failure_details(status)

    unless crash_limit_held_in_txn?(txn, handle) do
      Txn.q(
        txn,
        "UPDATE harklight_wake_handles SET state='unavailable',lastError=?2,updatedAt=?3 WHERE handle=?1 AND state<>'complete'",
        [handle, if(diagnostic, do: error <> ": " <> diagnostic, else: error), now]
      )
    end

    nil
  end

  defp finish_recovery(db, handle, status, gate) do
    {error, operation, diagnostic} = failure_details(status)
    now = System.system_time(:millisecond)

    DB.transaction(db, fn txn ->
      :ok = verify_write_gate(gate)

      case Txn.q(
             txn,
             """
             SELECT h.sessionKey,h.state,o.noticeWakeId
             FROM harklight_wake_handles h
             LEFT JOIN harklight_listener_outages o ON o.handle=h.handle
             WHERE h.handle=?1
             """,
             [handle]
           ) do
        [[session_key, state, nil]] when state in ["active", "unavailable"] ->
          notify_owner_in_txn(
            txn,
            session_key,
            handle,
            "listener_failure",
            error,
            operation,
            diagnostic,
            now
          )

        _ ->
          :ok
      end

      Outage.finish_in_txn(txn, handle, false, now)
    end)
  end

  defp notify_pending_origin_unavailable(db, handle) do
    DB.transaction(db, fn txn ->
      case Txn.q(
             txn,
             "SELECT h.sessionKey FROM harklight_wake_handles h JOIN harklight_wake_entries e ON e.handle=h.handle JOIN wakes w ON w.wakeId=e.wakeId WHERE h.handle=?1 AND w.state='pending' LIMIT 1",
             [handle]
           ) do
        [[session_key]] ->
          notify_owner_in_txn(
            txn,
            session_key,
            handle,
            "origin_unavailable",
            "origin_unavailable",
            nil,
            nil,
            System.system_time(:millisecond)
          )

        _ ->
          :ok
      end
    end)
  end

  defp notify_owner_in_txn(
         txn,
         session_key,
         handle,
         _notice_kind,
         error,
         operation,
         diagnostic,
         now
       ) do
    wake_id =
      case error do
        "pending_token_invalid" ->
          digest = :crypto.hash(:sha256, diagnostic) |> Base.url_encode64(padding: false)
          "w_harklight_notice_pending_" <> handle <> "_" <> digest

        "listener_owner_crash_limit" ->
          "w_harklight_notice_owner_crash_limit_" <> handle

        _ ->
          "w_harklight_notice_recovery_" <> handle
      end

    if Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1", [wake_id]) == [] do
      [[current_receiver]] =
        Txn.q(
          txn,
          "SELECT COALESCE(currentReceiverSessionKey,sessionKey) FROM harklight_wake_handles WHERE handle=?1",
          [handle]
        )

      recipient =
        case Org.get_in_txn(txn, current_receiver) do
          %{state: "active"} -> current_receiver
          _ -> Supervision.ladder_target(txn, current_receiver, 1)
        end

      if recipient do
        cli_output =
          case {error, operation, diagnostic} do
            {"pending_token_invalid", _, _} ->
              " " <> pending_stopped_reason()

            {"listener_owner_crash_limit", _, _} ->
              " The listener worker repeatedly exited. Use harklight-retry --session to resume from the saved position."

            {_, operation, diagnostic}
            when operation == "listen" and is_binary(diagnostic) ->
              " #{String.upcase(operation)} failure: #{diagnostic}."

            {"origin_unavailable", _, _} ->
              " The conversation has no active receiving session."

            {"origin_host_mismatch", _, _} ->
              " The conversation journal belongs to another Gateway host; this host cannot resume it."

            _ ->
              " Failure cause is unknown. No safe Agent CLI diagnostic was captured."
          end

        wake =
          Wakes.schedule_in_txn(txn, %{
            wake_id: wake_id,
            session_key: recipient,
            origin: "process:tightbeam",
            creator_session_key: session_key,
            prompt:
              "Harklight listening for session #{session_key} and handle #{handle} stopped (#{error}).#{cli_output} Replies on this thread will not reach the current receiver while it is unavailable. Pending entries remain recorded for recovery.",
            due_at: now,
            class: "blocker"
          })

        Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)
      end
    end
  end

  defp direct_conversation?(db, handle) do
    case DB.query(db, "SELECT 1 FROM harklight_direct_conversations WHERE handle=?1", [handle]) do
      {:ok, rows} ->
        rows != []

      {:error, reason} ->
        HarklightFailures.log_db_failure("direct conversation lookup", reason)
        false
    end
  end

  defp start_worker(state, handle, mode \\ :existing) do
    cond do
      direct_conversation?(state.db, handle) ->
        state

      # The conversation is followed on its account's one stream.
      Tightbeam.HarklightHub.enabled?() ->
        follow_shared(state, handle, mode)

      Map.has_key?(state.owner_holds, handle) or exit_custody_unresolved?(state, handle) or
          (mode != :retry and owner_restart_exhausted?(state, handle)) ->
        state

      true ->
        start_allowed_worker(state, handle, mode)
    end
  end

  defp follow_shared(state, handle, mode) do
    case Tightbeam.HarklightAccounts.for_handle(state.db, handle) do
      {:ok, account} ->
        key = Tightbeam.HarklightHub.key(account)

        case state.hubs[key] do
          hub when is_pid(hub) ->
            # A message that registered, or a session that came back, may have
            # rows the stream kept for the conversation. A gateway start applies
            # them when the stream opens.
            if mode in [:startup, :fenced] do
              state
            else
              Tightbeam.HarklightHub.registered(hub, handle)
              arm_quiet(state, handle)
            end

          nil ->
            start_hub(state, account)
        end

      # The lookup logged why; the conversation is followed once it answers.
      {:error, "harklight_account_unavailable"} ->
        Process.send_after(self(), {:follow_shared, handle, mode}, pending_retry_delay(state))
        state
    end
  end

  defp start_hub(state, account) do
    {:ok, hub} =
      Tightbeam.HarklightHub.start_link(
        db: state.db,
        account: account,
        child_opts: state.child_opts,
        owner: self(),
        steady_delay: state.feed_steady_delay,
        wall_now: state.wall_now
      )

    %{
      state
      | hubs: Map.put(state.hubs, Tightbeam.HarklightHub.key(account), hub),
        hub_refs:
          Map.put(
            state.hub_refs,
            Process.monitor(hub),
            {account, System.monotonic_time(:millisecond)}
          )
    }
  end

  defp exit_custody_unresolved?(state, handle),
    do: match?({:read_exit, _, _}, pending_exit_custody_read(state, handle))

  defp pending_exit_custody_read(state, handle) do
    case state.recovery_checks[handle] do
      {_, _, {:read_exit, _, _} = read} -> read
      _ -> state.retry_actions[handle]
    end
  end

  defp start_allowed_worker(state, handle, mode) do
    state = cancel_retry(state, handle)

    state =
      if mode == :retry do
        %{
          state
          | manual_starts: MapSet.put(state.manual_starts, handle),
            owner_crashes: Map.delete(state.owner_crashes, handle)
        }
      else
        state
      end

    cond do
      Map.has_key?(state.pending_failures, handle) ->
        schedule_listener_retry(state, handle, pending_retry_delay(state), mode)

      handle in Map.values(state.gone_tasks) ->
        deferred = MapSet.put(state.deferred, handle)
        deferred = if mode != :existing, do: MapSet.put(deferred, {handle, mode}), else: deferred
        %{state | deferred: deferred}

      # The receiver became eligible again before the closing worker ended.
      Map.has_key?(state.workers, handle) and MapSet.member?(state.stopping, handle) ->
        restart = MapSet.put(state.restart, handle)

        restart =
          if mode == :new_request, do: MapSet.put(restart, {handle, :new_request}), else: restart

        %{state | restart: restart, stopping: MapSet.delete(state.stopping, handle)}

      Map.has_key?(state.workers, handle) ->
        state

      mode != :retry and List.keymember?(state.admission_queue, handle, 0) ->
        state

      true ->
        enqueue_feed(state, handle, mode)
    end
  end

  defp prepare_feed_attempt(feed, mode) do
    case FeedCustody.pending(feed.custody_dir, feed.handle) do
      :clear ->
        # An earlier child may have left a launch row. The new attempt takes
        # it over, and the child lifetime lock prevents overlapping children.
        case FeedCustody.launch_owner(feed.db, feed.handle) do
          {:ok, _owner} ->
            prepare_listener(feed.db, feed.handle, feed.manual?, feed.gate)

          {:error, reason} ->
            HarklightFailures.log_db_failure("listener launch custody read", reason)
            {:custody, {:read_failed, mode}}
        end

      {:ok, evidence} ->
        {:custody, {:pending, mode, evidence}}

      {:error, _} ->
        {:custody, {:read_failed, mode}}
    end
  end

  defp resume_deferred_start(state, handle, {:pending, mode, {status, _, _} = evidence}) do
    state = %{
      state
      | failures: Map.put(state.failures, handle, status),
        pending_failures: Map.put(state.pending_failures, handle, evidence)
    }

    cond do
      mode in [:retry, :fenced] ->
        schedule_listener_retry(state, handle, 0, mode)

      Map.has_key?(state.retry_waiters, handle) ->
        project_pending_failure(state, handle, :manual_failure)

      true ->
        recover_worker(state, handle)
    end
  end

  defp resume_deferred_start(state, handle, {:read_failed, mode}),
    do: defer_listener_start(state, handle, mode)

  defp defer_listener_start(state, handle, mode) do
    state =
      if mode in [:retry, :fenced] do
        state
      else
        complete_retry_waiter(
          state,
          handle,
          {:failed, "listener start failed without a recorded reason",
           retry_waiter_started_for(state, handle)}
        )
      end

    schedule_listener_retry(state, handle, @feed_read_retry_delay, mode)
  end

  defp enqueue_feed(state, handle, :fenced),
    do: check_recovery(state, handle, :held, :check_held)

  defp enqueue_feed(state, handle, mode) do
    queue = List.keydelete(state.admission_queue, handle, 0)
    request = {handle, mode}
    queue = if mode == :retry, do: [request | queue], else: queue ++ [request]
    admit_feed(%{state | admission_queue: queue})
  end

  defp admit_feed(%{admission_queue: []} = state), do: state
  defp admit_feed(%{admission_timer: {_, _}} = state), do: state

  defp admit_feed(state) do
    now = System.monotonic_time(:millisecond)
    due = max(state.admission_next || now, state.cooldown_until || now)

    cond do
      due > now ->
        token = make_ref()
        timer = Process.send_after(self(), {:admit_feed, token}, due - now)
        %{state | admission_timer: {timer, token}}

      true ->
        [{handle, mode} | queue] = state.admission_queue
        state = %{state | admission_queue: queue, admission_next: now + state.admission_spacing}
        state |> spawn_feed_worker(handle, mode) |> admit_feed()
    end
  end

  defp spawn_feed_worker(state, handle, mode) do
    manager = self()
    gate = :atomics.new(1, [])
    manual? = MapSet.member?(state.manual_starts, handle)
    listener = state.listener

    feed =
      state
      |> Map.take([:db, :custody_dir, :wall_now, :state_delays, :child_opts, :feed_steady_delay])
      |> Map.merge(%{handle: handle, gate: gate, manual?: manual?})

    {:ok, pid} =
      Task.start_link(fn ->
        reply = prepare_feed_attempt(feed, mode)

        case call_feed_manager(manager, {:feed_prepared, handle, reply}) do
          {:listen, vendor_id} when is_function(listener) ->
            listener.(manager, handle, vendor_id)

          {:listen, _vendor_id} ->
            run_listener(manager, feed)

          stop when stop in [:skip, :defer] ->
            :ok
        end
      end)

    %{
      state
      | workers: Map.put(state.workers, handle, pid),
        write_gates: Map.put(state.write_gates, handle, gate),
        starts_in_flight: MapSet.put(state.starts_in_flight, handle),
        refs: Map.put(state.refs, Process.monitor(pid), handle),
        restart: MapSet.put(state.restart, {handle, :deciding})
    }
  end

  defp cancel_recovery_check(state, handle) do
    case Map.pop(state.recovery_checks, handle) do
      {nil, _} ->
        state

      {{_ref, gate, _phase}, checks} ->
        :atomics.put(gate, 1, 1)
        %{state | recovery_checks: checks}
    end
  end

  defp cancel_retry(state, handle) do
    state = cancel_recovery_check(state, handle)

    case Map.pop(state.retry_timers, handle) do
      {nil, _} ->
        state

      {{timer, _}, timers} ->
        Process.cancel_timer(timer)
        %{state | retry_timers: timers, retry_actions: Map.delete(state.retry_actions, handle)}
    end
  end

  defp read_listener_command(state, request, from, read) do
    task = Task.async(fn -> {:listener_command, read.()} end)
    commands = Map.put(state.listener_commands, task.ref, {request, from})
    {:noreply, %{state | listener_commands: commands}}
  end

  defp retry_in_progress?(state, handle) do
    Map.has_key?(state.owner_holds, handle) or
      exit_custody_unresolved?(state, handle) or
      Map.has_key?(state.retry_waiters, handle) or
      (listener_start_in_flight?(state, handle) and
         not Map.has_key?(state.retry_timers, handle) and
         not Map.has_key?(state.recovery_checks, handle) and
         not List.keymember?(state.admission_queue, handle, 0))
  end

  # A bulk retry selected this active row while it had no listener. If startup
  # has since admitted it, report that attempt instead of starting another.
  defp join_listener_start?(state, handle, :retry_unlistened) do
    Map.has_key?(state.workers, handle) and
      not Map.has_key?(state.retry_waiters, handle) and
      not Map.has_key?(state.failures, handle) and
      not Map.has_key?(state.owner_holds, handle) and
      not MapSet.member?(state.stopping, handle) and
      not MapSet.member?(state.restart, handle)
  end

  defp join_listener_start?(_state, _handle, :retry_handle), do: false

  defp join_listener_start(state, handle, from) do
    if MapSet.member?(state.starts_in_flight, handle) do
      waiter = %{from: from, started_for: %{}}
      %{state | retry_waiters: Map.put(state.retry_waiters, handle, waiter)}
    else
      GenServer.reply(from, {:listening, %{}})
      state
    end
  end

  defp finish_listener_command(state, {:outage_notice, handle, episode, token, now}, _from, reply) do
    case Map.get(state.outage_arms, handle) do
      {_, ^token} ->
        state = cancel_outage_timer(state, handle)

        case reply do
          {:ok, {:early, row}} ->
            arm_outage(state, row)

          {:ok, _} ->
            state

          {:error, reason} ->
            {state, retry_in} =
              if DB.overload_error?(reason) do
                state = note_write_outcome(state, {:error, reason}, "listener outage notice")
                {state, max(overload_wait(state), 1_000)}
              else
                if reason != :reader_exited,
                  do: HarklightFailures.log_db_failure("listener outage notice", reason)

                {state, 1_000}
              end

            arm_outage(state, [handle, episode, now - state.outage_notice_delay + retry_in, nil])
        end

      _ ->
        state
    end
  end

  defp finish_listener_command(state, {:owner_hold, handle}, _from, {:ok, _}) do
    state = %{
      state
      | owner_holds: Map.delete(state.owner_holds, handle),
        failures: Map.put(state.failures, handle, "listener_owner_crash_limit")
    }

    complete_retry_waiter(
      state,
      handle,
      {:failed, HarklightHoldReason.crash_limit_diagnostic(),
       retry_waiter_started_for(state, handle)}
    )
  end

  defp finish_listener_command(state, {:owner_hold, handle}, _from, {:error, _} = error) do
    state = note_write_outcome(state, error, "listener owner hold")
    Process.send_after(self(), {:persist_owner_hold, handle}, pending_retry_delay(state))
    state
  end

  defp finish_listener_command(state, {:retry, handle, kind}, from, result) do
    cond do
      result == {:ok, [["active"]]} and join_listener_start?(state, handle, kind) ->
        join_listener_start(state, handle, from)

      # The conversation is on its account's stream; the retry is that stream's.
      Tightbeam.HarklightHub.enabled?() and
          result in [{:ok, [["unavailable"]]}, {:ok, [["active"]]}] ->
        state = follow_shared(state, handle, :retry)

        reply =
          with {:ok, account} <- Tightbeam.HarklightAccounts.for_handle(state.db, handle),
               hub when is_pid(hub) <- state.hubs[Tightbeam.HarklightHub.key(account)] do
            Tightbeam.HarklightHub.retry(hub)
          else
            _ -> :in_progress
          end

        GenServer.reply(from, reply)
        state

      retry_in_progress?(state, handle) ->
        GenServer.reply(from, :in_progress)
        state

      result == {:ok, [["unavailable"]]} or
          (result == {:ok, [["active"]]} and not listener_present?(state, handle)) ->
        waiter = %{from: from, started_for: %{}}
        state = %{state | retry_waiters: Map.put(state.retry_waiters, handle, waiter)}
        start_worker(state, handle, :retry)

      true ->
        reply =
          case result do
            {:ok, [[status]]} when status in ["active", "complete"] ->
              {:not_failed, status}

            {:ok, []} ->
              {:failed, "handle no longer exists", %{eligibility_undecidable: true}}

            _ ->
              {:failed, "handle state unavailable", %{eligibility_undecidable: true}}
          end

        GenServer.reply(from, reply)
        state
    end
  end

  defp finish_listener_command(state, {:restore, handle}, from, :eligible) do
    already_running? =
      Map.has_key?(state.workers, handle) and not Map.has_key?(state.failures, handle)

    state =
      cond do
        already_running? -> state
        Map.has_key?(state.workers, handle) -> force_worker(state, handle, :existing)
        true -> start_worker(state, handle, :existing)
      end

    GenServer.reply(from, {:ok, if(already_running?, do: "active", else: "restoring")})
    state
  end

  defp finish_listener_command(state, {:restore, _handle}, from, {:error, :reader_exited}) do
    GenServer.reply(from, {:error, "harklight_listener_unavailable"})
    state
  end

  defp finish_listener_command(state, {:restore, _handle}, from, error) do
    GenServer.reply(from, error)
    state
  end

  defp restore_listener_eligibility(db, handle, session_key) do
    # The current receiver owns the conversation after a custody transfer.
    case DB.query(
           db,
           """
           SELECT COALESCE(h.currentReceiverSessionKey,h.sessionKey),h.host,h.state,
             #{choice_sql()},s.handle IS NOT NULL OR p.handle IS NOT NULL,h.lastError
           FROM harklight_wake_handles h
           LEFT JOIN harklight_feed_pauses p ON p.handle=h.handle
           LEFT JOIN harklight_feed_stops s ON s.handle=h.handle
           WHERE h.handle=?1
           """,
           [handle]
         ) do
      {:ok, [[^session_key, host, handle_state, choice, recorded, last_error]]}
      when handle_state in ["active", "unavailable"] ->
        case HarklightHoldReason.from_record(choice, recorded, last_error) do
          nil ->
            case listener_eligibility(db, handle, host) do
              {:ok, true} -> :eligible
              {:ok, false} -> {:error, "harklight_origin_unavailable"}
              {:error, _} -> {:error, "harklight_listener_unavailable"}
            end

          hold ->
            {:error, HarklightHoldReason.code(hold)}
        end

      {:ok, [[_, _, _, _, _, _]]} ->
        {:error, "harklight_origin_mismatch"}

      {:ok, []} ->
        {:error, "harklight_handle_unknown"}

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener restore handle lookup", reason)
        {:error, "harklight_listener_unavailable"}
    end
  end

  defp prepare_listener(db, handle, manual?, gate) do
    case DB.query(
           db,
           """
           SELECT sessionKey,host,vendorSessionId,state,#{choice_sql()},
             s.handle IS NOT NULL OR p.handle IS NOT NULL,h.lastError
           FROM harklight_wake_handles h LEFT JOIN harklight_feed_pauses p ON p.handle=h.handle
           LEFT JOIN harklight_feed_stops s ON s.handle=h.handle
           WHERE h.handle=?1
           """,
           [handle]
         ) do
      {:ok, [[session_key, host, saved_vendor_id, state_value, choice, recorded, last_error]]}
      when state_value in ["active", "unavailable"] ->
        hold = HarklightHoldReason.from_record(choice, recorded, last_error)

        if hold != nil and recorded == 1 and not manual? do
          {:skip, false}
        else
          case listener_eligibility(db, handle, host) do
            {:ok, true} when hold != nil and not manual? ->
              {:skip, false}

            {:ok, true} ->
              # A held handle keeps its record until an explicit retry catches up.
              if is_nil(hold) and recorded == 1 and
                   match?({:error, _}, clear_recorded_stop(db, handle, gate)) do
                :defer
              else
                prepare_eligible_listener(db, handle, session_key, host, saved_vendor_id, gate)
              end

            {:ok, false} ->
              prepare_ineligible_listener(db, handle, host, gate)

            {:error, _reason} ->
              :defer
          end
        end

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener preparation handle lookup", reason)
        :defer

      _ ->
        {:skip, false}
    end
  end

  defp clear_recorded_stop(db, handle, gate) do
    DB.transaction(db, fn txn ->
      :ok = verify_write_gate(gate)
      Txn.q(txn, "DELETE FROM harklight_feed_pauses WHERE handle=?1", [handle])
      Txn.q(txn, "DELETE FROM harklight_feed_stops WHERE handle=?1", [handle])
    end)
    |> case do
      {:error, reason} = failure ->
        log_feed_write_failure("listener stop cleanup", reason)
        failure

      result ->
        result
    end
  end

  defp prepare_eligible_listener(db, handle, session_key, _host, saved_vendor_id, gate) do
    vendor_identity =
      DB.read_transaction(db, fn txn ->
        case Org.get_in_txn(txn, session_key) do
          %{state: "active"} ->
            case Org.current_pointer_snapshot_in_txn(txn, session_key) do
              %{harness_session_id: id} -> id
              nil -> saved_vendor_id
            end

          _ ->
            saved_vendor_id
        end
      end)

    case vendor_identity do
      {:ok, vendor_id} ->
        case store_vendor_identity(db, handle, vendor_id, saved_vendor_id, gate) do
          :ok -> {:listen, vendor_id}
          {:error, _reason} -> :defer
        end

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener vendor session read", reason)
        :defer
    end
  end

  defp store_vendor_identity(_db, _handle, id, id, _gate), do: :ok

  defp store_vendor_identity(db, handle, vendor_id, _saved_vendor_id, gate) do
    with {:ok, _} <-
           DB.transaction(db, fn txn ->
             :ok = verify_write_gate(gate)

             Txn.q(
               txn,
               "UPDATE harklight_wake_handles SET vendorSessionId=?2,updatedAt=?3 WHERE handle=?1",
               [handle, vendor_id, System.system_time(:millisecond)]
             )
           end) do
      :ok
    else
      {:error, reason} = failure ->
        log_feed_write_failure("listener vendor session write", reason)
        failure
    end
  end

  defp prepare_ineligible_listener(db, handle, host, gate) do
    local = host == Placement.local_host_name()
    reason = if local, do: "origin_unavailable", else: "origin_host_mismatch"

    case DB.transaction(db, fn txn ->
           :ok = verify_write_gate(gate)
           mark_finished_in_txn(txn, handle, reason, System.system_time(:millisecond))
         end) do
      {:ok, :ok} ->
        {:skip, local}

      {:error, reason} ->
        log_feed_write_failure("listener finish projection", reason)
        :defer
    end
  end

  defp verify_write_gate(gate) do
    if :atomics.get(gate, 1) != 0, do: raise("listener_fenced")
    :ok
  end

  defp run_listener(manager, %{handle: handle} = feed) do
    Process.flag(:trap_exit, true)

    with executable when is_binary(executable) <- HarklightAgent.find_executable(),
         {:ok, env} <- feed_account_env(feed.db, handle),
         {:ok, token} <- arm_worker_launch(feed),
         :ok <- call_feed_manager(manager, {:feed_registered, handle, token}),
         :ok <- ensure_feed_item_ids(feed.db, handle),
         feed =
           Map.merge(feed, %{
             token: token,
             executable: executable,
             env: env,
             child_opts: Keyword.put(feed.child_opts, :env, env)
           }),
         {:ok, start} <- worker_feed_start(feed, handle) do
      case start do
        {:pending, open, older} -> open_pending(manager, feed, handle, open, older)
        start -> follow(manager, feed, handle, start)
      end
    else
      nil ->
        finish(manager, handle, "cli_missing")

      {:error, "listener_fenced"} ->
        :ok

      {:error, reason} when reason in ["capture_unavailable", "harklight_item_id_unavailable"] ->
        finish(manager, handle, reason, true)

      {:error, reason} ->
        finish(manager, handle, reason)
    end
  rescue
    error ->
      HarklightFailures.log_local_failure("listener run", HarklightFailures.local_class(error))
      finish(manager, handle, "listener_failed", true)
  end

  defp arm_worker_launch(feed) do
    token = Tightbeam.Id.uuid4()

    case DB.transaction(feed.db, fn txn ->
           :ok = verify_write_gate(feed.gate)
           FeedCustody.arm_launch_in_txn(txn, feed.handle, token)
         end) do
      {:ok, :ok} ->
        {:ok, token}

      {:error, %RuntimeError{message: "listener_fenced"}} ->
        {:error, "listener_fenced"}

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener launch custody write", reason)
        {:error, "capture_unavailable"}
    end
  end

  defp worker_feed_start(feed, handle) do
    case HarklightFeedPosition.start(feed.db, handle, pending_open_enabled?(), fn txn ->
           verify_feed_in_txn(txn, handle, feed)
         end) do
      {:ok, _} = result -> result
      {:error, %RuntimeError{message: "listener_fenced"}} -> {:error, "listener_fenced"}
      failure -> feed_start_unavailable(failure)
    end
  end

  defp feed_start_unavailable({:error, reason}) do
    HarklightFailures.log_db_failure("listener feed start projection", reason)
    {:error, "capture_unavailable"}
  end

  defp feed_start_unavailable(_result) do
    HarklightFailures.log_local_failure("listener feed start projection", "unexpected_result")
    {:error, "capture_unavailable"}
  end

  defp verify_feed_in_txn(txn, handle, %{gate: gate, token: token}) do
    :ok = verify_write_gate(gate)
    FeedCustody.verify_launch_in_txn(txn, handle, token)
  end

  # The listener runs on the Harklight account its conversation was sent on.
  defp feed_account_env(db, handle) do
    with {:ok, account} <- HarklightAccounts.for_handle(db, handle),
         do: HarklightAccounts.agent_env(account)
  end

  defp ensure_feed_item_ids(db, handle) do
    if HarklightItemIds.enabled?(), do: HarklightItemIds.ensure_handle(db, handle), else: :ok
  end

  defp record_feed_ready(manager, feed, [delay | rest] = delays) do
    case write_feed_ready(feed) do
      {:ok, :ok} ->
        send(manager, {:feed_ready_recorded, self(), feed.handle, feed.token})
        arm_worker_feed_steady(feed)
        :ok

      {:error, "listener_fenced"} = fenced ->
        fenced

      {:error, reason} ->
        HarklightFailures.log_db_failure(
          "listener feed-ready projection (retry in #{delay}ms)",
          reason
        )

        receive do
          {:EXIT, ^manager, exit_reason} -> exit(exit_reason)
          {:EXIT, _sender, :shutdown} -> exit(:shutdown)
        after
          delay -> record_feed_ready(manager, feed, if(rest == [], do: delays, else: rest))
        end
    end
  end

  defp write_feed_ready(%{manual?: true} = feed) do
    DB.refusable(fn ->
      DB.transaction(feed.db, fn txn ->
        :ok = verify_feed_in_txn(txn, feed.handle, feed)
        update_feed_ready(txn, feed.handle)
        Txn.q(txn, "DELETE FROM harklight_feed_pauses WHERE handle=?1", [feed.handle])
        Txn.q(txn, "DELETE FROM harklight_feed_stops WHERE handle=?1", [feed.handle])
        :ok
      end)
    end)
    |> case do
      {:error, %RuntimeError{message: "listener_fenced"}} -> {:error, "listener_fenced"}
      result -> result
    end
  end

  defp write_feed_ready(feed) do
    if :atomics.get(feed.gate, 1) == 0 do
      DB.refusable(fn ->
        DB.query(
          feed.db,
          """
          UPDATE harklight_wake_handles SET state='active',lastError=NULL,updatedAt=?2
          WHERE handle=?1 AND state != 'complete'
            AND EXISTS (SELECT 1 FROM harklight_feed_launches WHERE handle=?1 AND owner=?3)
          RETURNING handle
          """,
          [feed.handle, System.system_time(:millisecond), feed.token]
        )
      end)
      |> case do
        {:ok, [[_handle]]} -> {:ok, :ok}
        {:ok, []} -> {:error, "listener_fenced"}
        error -> error
      end
    else
      {:error, "listener_fenced"}
    end
  end

  defp update_feed_ready(txn, handle) do
    Txn.q(
      txn,
      "UPDATE harklight_wake_handles SET state='active',lastError=NULL,updatedAt=?2 WHERE handle=?1 AND state != 'complete'",
      [handle, System.system_time(:millisecond)]
    )
  end

  # Keep feed diagnostics separate from captured content and include the observed
  # exit status whenever the wrapper reports one.
  defp listen_attempt_diagnostics(attempt, exit_status, diagnostics) do
    status = exit_status_detail(exit_status)

    case diagnostics do
      [] ->
        ["#{attempt}; #{status}; no safe output captured"]

      [first | rest] ->
        [
          "#{attempt}; #{status}; sanitized output: #{first}"
          | Enum.map(rest, &"sanitized output: #{&1}")
        ]
    end
    |> Enum.take(@max_diagnostic_lines)
    |> Enum.map(&String.slice(&1, 0, @max_diagnostic_line_chars))
  end

  defp exit_status_detail(status) when is_integer(status), do: "exit status: #{status}"
  defp exit_status_detail(_), do: "exit status: unknown (not observed)"

  # Every first open, and an expired position, is a caller-owned open: nothing
  # listens until everything waiting at its fixed position is applied and that
  # position is committed with it. Killed anywhere, the same token serves the
  # same rows again and events keep their identity. One reader per conversation:
  # another reader of this identity can take rows that this open would then not
  # be served.
  defp open_pending(manager, feed, handle, {_, nil}, older) do
    with {:ok, output, status} <-
           run_agent(manager, feed, HarklightAgent.read_args(handle, :prepare)) do
      # Only an attempt that says it serves every answer is used; without that
      # mark nothing is stored, and the Server counts as having no route.
      case {status, pending_records(output)} do
        {0,
         [
           %{
             "kind" => "baseline_prepared",
             "session" => ^handle,
             "rev" => rev,
             "token" => token,
             "answers" => "all"
           }
         ]}
        when is_integer(rev) and rev >= 0 and is_binary(token) and token != "" ->
          with {:ok, rev, token} <- pending_step(manager, feed, handle, {:prepared, rev, token}),
               do: open_pending(manager, feed, handle, {rev, token}, nil)

        {_, records} ->
          failure = pending_failure(records, output, status)

          if older && no_pending_route?(failure),
            do: follow(manager, feed, handle, older),
            else: {:error, failure}
      end
    end
    |> finish_pending(manager, feed)
  end

  defp open_pending(manager, feed, handle, {rev, token}, _older) do
    with {:ok, resumed?} <- pending_step(manager, feed, handle, {:resuming, token}),
         args = HarklightAgent.read_args(handle, {:resume, token}),
         {:ok, output, status} <- run_agent(manager, feed, args) do
      records = pending_records(output)

      case {status, pending_rows(records, rev)} do
        {0, {:ok, frames}} ->
          with :ok <- submit_feed(manager, handle, rev, frames, {:pending, token}, feed),
               do: follow(manager, feed, handle, {:after, rev})

        _ ->
          if Enum.any?(records, &match?(%{"kind" => "token_invalid"}, &1)) do
            served? = resumed? or Enum.any?(records, &match?(%{"kind" => "baseline"}, &1))

            with :unserved <- pending_step(manager, feed, handle, {:rejected, token, served?}),
                 do: {:error, listener_failure("pending_token_invalid", status, [])}
          else
            {:error, pending_failure(records, output, status)}
          end
      end
    end
    |> finish_pending(manager, feed)
  end

  defp finish_pending({:error, "listener_fenced"}, _manager, _feed), do: :ok

  defp finish_pending({:error, {:internal_error, _, _} = error}, manager, feed),
    do: send_feed_result(manager, feed, {:failed, internal_error_status(error), true})

  defp finish_pending({:error, status}, manager, feed),
    do: send_feed_result(manager, feed, {:failed, status, true})

  defp finish_pending(result, _manager, _feed), do: result

  defp pending_step(manager, feed, handle, step) do
    result =
      DB.transaction(feed.db, fn txn ->
        :ok = verify_feed_in_txn(txn, handle, feed)
        HarklightFeedPosition.pending_open_in_txn(txn, handle, step, &pending_open_stopped/4)
      end)

    case result do
      {:ok, :stopped} ->
        send(manager, {:feed_stopped, self(), handle, feed.token})
        :stopped

      {:ok, value} ->
        value

      {:error, %RuntimeError{message: "listener_fenced"}} ->
        {:error, "listener_fenced"}

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener pending-open projection", reason)
        {:error, "capture_unavailable"}
    end
  end

  # Runs to its end as that feed's only child.
  defp run_agent(manager, feed, args) do
    case open_worker_feed(manager, feed, args) do
      {:ok, port, initial, _token} ->
        {output, status} = HarklightAgent.collect_feed(port, initial, :admitted)
        {:ok, output, status}

      {:error, reason} when reason in [:feed_launch_unavailable, :feed_open_accounted] ->
        :accounted

      {:error, :listener_fenced} ->
        {:error, "listener_fenced"}

      {:error, reason} ->
        {:error, failure_status("listener_failed", "listen", inspect(reason))}
    end
  end

  # Diagnostics share the output. A line with a brace that is not a whole record
  # may be a damaged row, so it stands as one and nothing is committed.
  defp pending_records(output) do
    for line <- String.split(output, "\n"),
        line =~ ~r/[{}]/ do
      case JSON.decode(line) do
        {:ok, %{"kind" => _} = record} -> record
        _ -> :damaged
      end
    end
  end

  # The markers must both name the stored position. A row is applied whatever
  # its pending marker says: that only describes receipts and updates.
  defp pending_rows([%{"kind" => "baseline", "rev" => rev} | rest], rev) do
    case List.pop_at(rest, -1) do
      {%{"kind" => "baseline_complete", "rev" => ^rev}, rows} ->
        if :damaged in rows, do: :error, else: {:ok, rows}

      _ ->
        :error
    end
  end

  defp pending_rows(_records, _rev), do: :error

  # An Agent without the flags refuses its command line; a Server without the
  # route is reported as unsupported.
  defp pending_failure(records, output, status) do
    lines =
      output
      |> String.split("\n")
      |> Enum.reject(&structured_output_line?/1)
      |> Enum.reduce([], &append_diagnostic(&2, &1))

    cond do
      Enum.any?(
        records,
        &match?(%{"kind" => kind} when kind in ["unsupported", "baseline_prepared"], &1)
      ) or
          HarklightFailures.classify_agent_output({:pending_options_refused, status, output}) ->
        failure_status(
          {"pending_unavailable", "no_pending_route"},
          "listen",
          "Opening this conversation needs a Harklight Agent and Server whose pending read serves every answer (Agent 0.2.5 or newer)"
        )

      true ->
        case HarklightFailures.read_error(Enum.join(lines, "\n"), status, "read") do
          nil ->
            reason = HarklightFailures.classify_agent_output({:listen_exit, status, lines})
            listener_failure(reason, status, lines)

          internal ->
            internal_error_status(internal)
        end
    end
  end

  # Only listening with --on-expired needs to know the Agent: older ones refuse
  # the flag. Asked once per installed Agent, as that feed's child, so one that
  # does not answer holds back nothing else. Only an answer makes it older.
  defp pending_agent?(manager, %{executable: executable} = feed) do
    key = {__MODULE__, :pending_agent, executable}
    identity = with {:ok, stat} <- File.stat(executable), do: {stat.inode, stat.mtime, stat.size}

    case :persistent_term.get(key, nil) do
      {^identity, answer} ->
        {:ok, answer}

      _ ->
        case run_agent(manager, feed, HarklightAgent.version_args()) do
          {:ok, output, 0} ->
            {:ok, remember_agent_answer(feed, key, identity, output)}

          {:ok, output, status} ->
            {:error, pending_failure([], output, status)}

          other ->
            other
        end
    end
  end

  # Every other start asks an Agent not yet asked its version too, so Main hears
  # of an untested Agent and reports can name it. The listener starts whatever
  # the answer: a failed or empty one is ignored and reported to nobody.
  defp note_agent_version(manager, %{executable: executable} = feed) do
    key = {__MODULE__, :pending_agent, executable}
    identity = with {:ok, stat} <- File.stat(executable), do: {stat.inode, stat.mtime, stat.size}

    opts =
      Keyword.put(feed.child_opts, :register_port, fn port ->
        call_feed_manager(manager, {:listener_port, feed.handle, feed.token, port})
      end)

    with false <- match?({^identity, _}, :persistent_term.get(key, nil)),
         0 <- :atomics.get(feed.gate, 1),
         {:ok, port, initial} <-
           HarklightAgent.open_feed(
             feed.handle,
             executable,
             HarklightAgent.version_args(),
             opts
           ),
         {output, 0} <- collect_version(port, initial) do
      remember_agent_answer(feed, key, identity, output)
    end

    :ok
  end

  # An Agent that never answers is stopped like any finished child, and the
  # listener starts without its version.
  defp collect_version(port, initial) do
    deadline = System.monotonic_time(:millisecond) + 30_000

    try do
      collect_version(port, [initial], deadline)
    after
      close_listener_port(port)
    end
  end

  defp collect_version(port, chunks, deadline) do
    receive do
      {^port, {:data, bytes}} ->
        collect_version(port, [bytes | chunks], deadline)

      {^port, {:exit_status, status}} ->
        {chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}

      {:EXIT, pid, reason} when is_pid(pid) ->
        exit(reason)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end

  defp remember_agent_answer(feed, key, identity, output) do
    answer =
      case Regex.run(~r/(\d+\.\d+\.\d+)/, output) do
        [_, version] ->
          HarklightCompatibility.remember_agent_version(feed.executable, identity, version)

          HarklightCompatibility.agent_version_seen(
            feed.db,
            feed.handle,
            feed.executable,
            version
          )

          Version.compare(version, "0.2.4") != :lt

        nil ->
          false
      end

    :persistent_term.put(key, {identity, answer})
    answer
  end

  defp follow(manager, feed, handle, {:after, _} = start) do
    case pending_agent?(manager, feed) do
      {:ok, stops?} -> follow(manager, feed, handle, start, stops?)
      other -> finish_pending(other, manager, feed)
    end
  end

  defp follow(manager, feed, handle, start) do
    note_agent_version(manager, feed)
    follow(manager, feed, handle, start, false)
  end

  defp follow(manager, feed, handle, start, stops_on_expiry?) do
    args = HarklightAgent.listen_args(handle, start, stops_on_expiry?)

    case open_worker_feed(manager, feed, args) do
      {:ok, port, initial, _token} ->
        try do
          feed =
            Map.merge(feed, %{
              baseline: nil,
              stops_on_expiry: stops_on_expiry?,
              diagnostic_evidence: :quiet,
              ready: false
            })

          receive_feed_bytes(manager, port, handle, initial, [], feed)
        after
          close_listener_port(port)
        end

      {:error, reason} when reason in [:listener_fenced, :feed_open_accounted] ->
        :ok
    end
  end

  defp open_worker_feed(manager, feed, args) do
    if :atomics.get(feed.gate, 1) == 0 do
      opts =
        Keyword.put(feed.child_opts, :register_port, fn port ->
          call_feed_manager(manager, {:listener_port, feed.handle, feed.token, port})
        end)

      case HarklightAgent.open_feed(feed.handle, feed.executable, args, opts) do
        {:ok, port, initial} ->
          {:ok, port, initial, feed.token}

        {:error, "listener_fenced"} ->
          {:error, :listener_fenced}

        {:error, reason} ->
          send_feed_result(manager, feed, failed_launch(reason))
          {:error, :feed_open_accounted}
      end
    else
      {:error, :listener_fenced}
    end
  end

  defp failed_launch(reason) do
    ended? =
      case reason do
        {:child_start_failed, exit_status} ->
          Tightbeam.HarklightChild.verified_exit?(exit_status)

        other ->
          other not in [:child_readiness_unknown, :child_readiness_invalid]
      end

    {:failed, failure_status("listener_failed", "listen", inspect(reason)), ended?}
  end

  # The wrapper observes input EOF, terminates and reaps its CLI child. Closing
  # this port requests cleanup.
  defp close_listener_port(port) do
    Tightbeam.HarklightChild.request_stop(port)
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp receive_lines(manager, port, handle, pending, diagnostics, feed) do
    receive do
      {:close_feed, ^manager, token, deadline} when token == feed.token ->
        stop_and_drain(manager, port, feed, pending, diagnostics, :closing, deadline)

      {:EXIT, ^manager, reason} ->
        exit(reason)

      {:EXIT, _sender, :shutdown} ->
        exit(:shutdown)

      {:feed_steady, token} when token == feed.token ->
        feed = finish_worker_outage_attempt(manager, feed)
        receive_lines(manager, port, handle, pending, diagnostics, feed)

      {:feed_outage_due, token, ref} when token == feed.token ->
        feed =
          if Map.get(feed, :outage_finish) == ref,
            do: finish_worker_outage_attempt(manager, Map.put(feed, :outage_finish, nil)),
            else: feed

        receive_lines(manager, port, handle, pending, diagnostics, feed)

      {^port, {:data, bytes}} ->
        receive_feed_bytes(manager, port, handle, pending <> bytes, diagnostics, feed)

      {^port, {:exit_status, status}} ->
        drain = %{drain_state(feed, diagnostics, :running) | pending: pending}
        send_feed_result(manager, feed, drained_result(status, drain))
    end
  end

  defp receive_feed_bytes(manager, port, handle, bytes, diagnostics, feed) do
    case consume_feed_lines(manager, handle, bytes, diagnostics, feed) do
      {:ok, remainder, diagnostics, feed} ->
        receive_lines(manager, port, handle, remainder, diagnostics, feed)

      {:error, reason, unread, diagnostics, feed} ->
        mode =
          if reason == "listener_fenced",
            do: :closing,
            else: {:failed, listener_failure(reason, nil, diagnostics)}

        stop_and_drain(manager, port, feed, unread, diagnostics, mode, drain_deadline())
    end
  end

  defp arm_worker_feed_steady(feed) do
    Process.send_after(self(), {:feed_steady, feed.token}, feed.feed_steady_delay)
  end

  # Outage completion is bookkeeping for a feed that is already delivering,
  # so a refused write is retried and never ends the feed.
  defp finish_worker_outage_attempt(manager, feed) do
    case finish_worker_feed_outage(manager, feed) do
      :ok ->
        Map.put(feed, :outage_retry, 0)

      {:error, :overloaded} ->
        feed
        |> Map.put(:outage_retry, min(Map.get(feed, :outage_retry, 0) + 1, 10))
        |> schedule_worker_outage_finish()

      {:error, "capture_unavailable"} ->
        arm_worker_feed_steady(feed)
        feed

      {:error, "listener_fenced"} ->
        # The manager closes a fenced feed.
        feed
    end
  end

  # Repeated focus frames share one pending attempt.
  defp schedule_worker_outage_finish(feed) do
    if Map.get(feed, :outage_finish) do
      feed
    else
      delay =
        case Map.get(feed, :outage_retry, 0) do
          0 ->
            :rand.uniform(@outage_finish_spread)

          level ->
            jitter(
              min(@feed_read_retry_delay * Integer.pow(2, level), @overload_backoff_max),
              true
            )
        end

      ref = make_ref()
      Process.send_after(self(), {:feed_outage_due, feed.token, ref}, delay)
      Map.put(feed, :outage_finish, ref)
    end
  end

  defp finish_worker_feed_outage(manager, feed) do
    result =
      DB.refusable(fn ->
        DB.transaction(feed.db, fn txn ->
          :ok = verify_feed_in_txn(txn, feed.handle, feed)

          if crash_limit_held_in_txn?(txn, feed.handle) do
            :held
          else
            Outage.finish_in_txn(txn, feed.handle, true, feed.wall_now.())
          end
        end)
      end)

    case result do
      {:ok, :held} ->
        :ok

      {:ok, _} ->
        send(manager, {:feed_recovered, self(), feed.handle, feed.token})
        :ok

      {:error, %RuntimeError{message: "listener_fenced"}} ->
        {:error, "listener_fenced"}

      {:error, reason} ->
        if DB.overload_error?(reason) do
          Logger.debug("Harklight listener feed outage completion deferred: database overloaded")
          {:error, :overloaded}
        else
          HarklightFailures.log_db_failure("listener feed outage completion", reason)
          {:error, "capture_unavailable"}
        end
    end
  end

  defp consume_feed_lines(manager, handle, data, diagnostics, feed) do
    case :binary.split(data, "\n") do
      [line, rest] ->
        case receive_listener_line(manager, handle, line, diagnostics, feed) do
          {:ok, diagnostics, feed} ->
            consume_feed_lines(manager, handle, rest, diagnostics, feed)

          {:error, reason, diagnostics} ->
            {:error, reason, data, diagnostics, feed}
        end

      [remainder] ->
        {:ok, remainder, diagnostics, feed}
    end
  end

  defp stop_and_drain(manager, port, feed, pending, diagnostics, mode, deadline) do
    Tightbeam.HarklightChild.request_stop(port)
    drain = drain_output(drain_state(feed, diagnostics, mode), pending)
    drain_port(manager, port, feed, drain, deadline)
  end

  defp drain_state(feed, diagnostics, mode) do
    %{
      pending: "",
      diagnostics: diagnostics,
      evidence: feed.diagnostic_evidence,
      baseline: if(feed.baseline, do: elem(feed.baseline, 0)),
      discarded: false,
      fallback: if(match?({:failed, _}, mode), do: elem(mode, 1)),
      mode: mode
    }
  end

  defp drain_port(manager, port, feed, drain, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0,
      do: send_feed_result(manager, feed, drained_result(nil, drain)),
      else: receive_drain(manager, port, feed, drain, deadline, remaining)
  end

  defp receive_drain(manager, port, %{token: token} = feed, drain, deadline, remaining) do
    receive do
      {^port, {:data, bytes}} ->
        drain_port(manager, port, feed, drain_output(drain, bytes), deadline)

      {^port, {:exit_status, status}} ->
        send_feed_result(manager, feed, drained_result(status, drain))

      {:close_feed, ^manager, ^token, final_deadline} ->
        drain = %{drain | mode: :closing}
        drain_port(manager, port, feed, drain, min(deadline, final_deadline))

      {:EXIT, ^manager, reason} ->
        exit(reason)
    after
      remaining -> send_feed_result(manager, feed, drained_result(nil, drain))
    end
  end

  defp drain_output(drain, bytes) do
    parts = :binary.split(drain.pending <> bytes, "\n", [:global])
    {pending, lines} = List.pop_at(parts, -1)
    Enum.reduce(lines, %{drain | pending: pending}, &drain_line/2)
  end

  defp drain_line(line, drain) do
    if structured_output_line?(line) do
      %{drain | discarded: true, baseline: drained_baseline(JSON.decode(line), drain.baseline)}
    else
      line = String.replace_invalid(line)

      %{
        drain
        | evidence: observe_feed_diagnostic(drain.evidence, line),
          diagnostics: append_diagnostic(drain.diagnostics, line)
      }
    end
  end

  defp drained_baseline({:ok, %{"kind" => "baseline", "rev" => rev}}, nil)
       when is_integer(rev) and rev >= 0,
       do: rev

  defp drained_baseline({:ok, %{"kind" => "baseline_complete", "rev" => rev}}, rev)
       when is_integer(rev),
       do: nil

  defp drained_baseline({:ok, %{"kind" => kind}}, baseline)
       when kind in ["caught_up", "focus", "message", "entry", "advisory"],
       do: baseline

  defp drained_baseline(_, _), do: :unverified

  # A following Agent retries a refused certificate or identity itself, so the
  # listener never stops. Main hears of it once until the Agent says live
  # updates resumed.
  defp observe_reconnect(feed, line) do
    case HarklightFailures.reconnect_incompatibility(line) do
      :resumed ->
        Map.delete(feed, :reconnect_episode)

      kind when is_binary(kind) and not is_map_key(feed, :reconnect_episode) ->
        episode = Tightbeam.Id.uuid4()
        diagnostic = sanitize_refusal_output(line)

        HarklightCompatibility.reconnect_incompatibility_seen(
          feed.db,
          feed.handle,
          episode,
          kind,
          diagnostic
        )

        Map.put(feed, :reconnect_episode, episode)

      _ ->
        feed
    end
  end

  # Keep outcome evidence independently of the bounded, redacted log buffer.
  # The wrapper can mask a natural exit, but cannot turn stderr into silence.
  defp observe_feed_diagnostic({:terminal, _} = evidence, _line), do: evidence

  defp observe_feed_diagnostic(evidence, line) do
    case HarklightFailures.classify_agent_output({:listen_line, line}) do
      :progress ->
        evidence

      nil ->
        if String.trim(line) == "", do: evidence, else: :ambiguous

      terminal ->
        {:terminal, terminal}
    end
  end

  defp drained_result(status, drain) do
    evidence = observe_feed_diagnostic(drain.evidence, String.replace_invalid(drain.pending))
    diagnostics = append_diagnostic(drain.diagnostics, drain.pending)
    ended? = Tightbeam.HarklightChild.verified_exit?(status)
    reason = HarklightFailures.classify_agent_output({:listen_exit, status, diagnostics})
    failure = listener_failure(reason, status, diagnostics)

    cond do
      cursor_expired?(drain.fallback) ->
        {:failed, drain.fallback, ended?}

      match?({:terminal, _}, evidence) ->
        {:failed, terminal_feed_failure(elem(evidence, 1), status, diagnostics), ended?}

      reported_failure?(failure) ->
        {:failed, failure, ended?}

      drain.fallback && reported_failure?(drain.fallback) ->
        {:failed, drain.fallback, ended?}

      drain.mode == :closing ->
        if status == 0 and quiet_drain?(drain, evidence), do: :clean, else: :uncertain

      drain.fallback ->
        complete? = is_nil(drain.baseline) and drain.pending == ""
        known_exit? = status != 0 or evidence == :quiet
        {:failed, drain.fallback, ended? and complete? and known_exit?}

      not ended? ->
        {:failed, failure, false}

      not is_nil(drain.baseline) or structured_output_line?(drain.pending) ->
        {:failed, listener_failure("incomplete_line", status, diagnostics), false}

      true ->
        {:failed, failure, true}
    end
  end

  defp quiet_drain?(drain, evidence),
    do:
      evidence == :quiet and not drain.discarded and is_nil(drain.baseline) and
        drain.pending == ""

  defp terminal_feed_failure({:internal_error, _, _} = pause, _status, _diagnostics),
    do: internal_error_status(pause)

  defp terminal_feed_failure(code, status, diagnostics),
    do: listener_failure({"listener_stopped", Atom.to_string(code)}, status, diagnostics)

  defp send_feed_result(manager, feed, result) do
    projection = record_worker_result(feed, result)
    send(manager, {:feed_result, self(), feed.token, projection})
    :ok
  end

  defp record_worker_result(feed, :clean) do
    case FeedCustody.pending(feed.custody_dir, feed.handle) do
      :clear ->
        FeedCustody.release_launch(feed.db, feed.handle, feed.token)
        :recorded_clean

      _ ->
        :uncertain
    end
  end

  defp record_worker_result(feed, {:failed, status, ended?}) do
    case FeedCustody.pending(feed.custody_dir, feed.handle) do
      {:error, reason} when reason != :enotdir ->
        {:unread_custody, status, ended?}

      pending ->
        previous =
          case pending do
            :clear -> nil
            # A non-directory path cannot contain an earlier intent. Keep the
            # fresh observation in runtime custody even if writing still fails.
            {:error, :enotdir} -> nil
            {:ok, evidence} -> evidence
          end

        evidence = failure_evidence(previous, status, ended?, feed.wall_now)
        FeedCustody.remember(feed.custody_dir, feed.handle, evidence)
        FeedCustody.retry_write(feed.custody_dir, feed.handle)

        case project_feed_failure(feed.db, feed.handle, evidence, feed.token) do
          {:ok, _} = projection ->
            if clear_projected_custody(feed.custody_dir, feed.handle, projection),
              do: {:projected, status, projection, true},
              else: {:deferred_projection, status, evidence}

          {:error, %RuntimeError{message: "listener_fenced"}} ->
            :fenced

          {:error, _} ->
            {:deferred_projection, status, evidence}
        end
    end
  end

  defp record_worker_result(_feed, :uncertain), do: :uncertain

  # The Agent emits JSON events on stdout and reconnect/refusal messages on
  # stderr. The port merges them; keep plain-text diagnostics without treating
  # them as events, and leave every JSON line on the existing capture path.
  defp receive_listener_line(manager, handle, line, diagnostics, feed) do
    decoded =
      try do
        JSON.decode(line)
      rescue
        error ->
          HarklightFailures.log_local_failure(
            "listener decode",
            HarklightFailures.local_class(error)
          )

          {:error, :invalid_listener_line}
      end

    case decoded do
      {:ok, event} ->
        case apply_listener_frame(manager, handle, event, feed) do
          {:ok, next_feed} -> {:ok, diagnostics, next_feed}
          {:error, reason} -> {:error, reason, diagnostics}
        end

      {:error, reason} ->
        diagnostic_line = String.replace_invalid(line)

        if structured_output_line?(diagnostic_line) do
          if reason != :invalid_listener_line do
            HarklightFailures.log_local_failure(
              "listener decode",
              HarklightFailures.local_class(reason)
            )
          end

          {:error, "invalid_listener_line", diagnostics}
        else
          evidence = observe_feed_diagnostic(feed.diagnostic_evidence, diagnostic_line)
          feed = observe_reconnect(feed, diagnostic_line)

          {:ok, append_diagnostic(diagnostics, diagnostic_line),
           %{feed | diagnostic_evidence: evidence}}
        end
    end
  end

  # With opt-in focus, focus reaches agents only through their own
  # subscription, so a conversation's copy of it is ignored. Recovery is then
  # confirmed by the steady timer armed when the feed caught up.
  defp apply_listener_frame(
         _manager,
         _handle,
         %{"kind" => "focus", "data" => %{"focus" => focus}},
         %{baseline: nil} = feed
       )
       when is_map(focus) do
    {:ok, feed}
  end

  defp apply_listener_frame(_manager, _handle, %{"kind" => "focus"}, feed), do: {:ok, feed}

  # The position expired. A feed told to exit then must not print a snapshot,
  # which skips chat on closed items, so one is not applied.
  defp apply_listener_frame(_manager, _handle, %{"kind" => "cursor_expired"}, %{
         stops_on_expiry: true
       }),
       do: {:error, "cursor_expired"}

  defp apply_listener_frame(_manager, _handle, %{"kind" => "baseline"}, %{
         stops_on_expiry: true
       }),
       do: {:error, "cursor_expired"}

  defp apply_listener_frame(
         _manager,
         _handle,
         %{"kind" => "baseline", "rev" => rev},
         %{baseline: nil} = feed
       )
       when is_integer(rev) and rev >= 0,
       do: {:ok, %{feed | baseline: {rev, []}}}

  defp apply_listener_frame(
         manager,
         handle,
         %{"kind" => "baseline_complete", "rev" => rev},
         %{baseline: {rev, frames}} = feed
       ) do
    with :ok <- submit_feed(manager, handle, rev, Enum.reverse(frames), :baseline, feed) do
      {:ok, %{feed | baseline: nil}}
    end
  end

  defp apply_listener_frame(
         manager,
         handle,
         %{"kind" => "caught_up", "rev" => rev},
         %{baseline: nil} = feed
       )
       when is_integer(rev) and rev >= 0 do
    with :ok <- submit_feed(manager, handle, rev, [], :live, feed) do
      mark_feed_ready(manager, handle, feed)
    end
  end

  defp apply_listener_frame(
         manager,
         handle,
         %{"kind" => kind, "rev" => rev, "data" => data} = frame,
         feed
       )
       when kind in ["message", "entry", "advisory"] and is_integer(rev) and rev > 0 and
              is_map(data) do
    case feed.baseline do
      {position, frames} ->
        {:ok, %{feed | baseline: {position, [frame | frames]}}}

      nil ->
        with :ok <- submit_feed(manager, handle, rev, [frame], :live, feed) do
          {:ok, feed}
        end
    end
  end

  defp apply_listener_frame(_manager, _handle, _frame, _feed),
    do: {:error, "unexpected_feed_record"}

  defp mark_feed_ready(_manager, _handle, %{ready: true} = feed), do: {:ok, feed}

  defp mark_feed_ready(manager, _handle, feed) do
    with :ok <- record_feed_ready(manager, feed, feed.state_delays),
         do: {:ok, %{feed | ready: true}}
  end

  defp submit_feed(manager, handle, rev, frames, mode, feed) do
    with {:ok, frames} <- feed_entry_items(feed, handle, frames),
         {:ok, recovered?} <-
           capture_feed_result(feed.db, handle, rev, frames, mode, feed.manual?, fn txn ->
             verify_feed_in_txn(txn, handle, feed)
           end) do
      Tightbeam.HarklightBounces.captured(frames)

      if recovered?, do: send(manager, {:feed_recovered, self(), handle, feed.token})
      if frames != [], do: send(manager, {:feed_captured, self(), handle})
      :ok
    end
  end

  defp feed_entry_items(feed, handle, frames) do
    messages =
      Map.new(
        for %{"kind" => "message", "data" => %{"item_id" => id} = data} <- frames, do: {id, data}
      )

    Enum.reduce_while(frames, {:ok, []}, fn frame, {:ok, acc} ->
      case feed_entry_item(feed, handle, frame, messages) do
        {:ok, enriched} -> {:cont, {:ok, [enriched | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, frames} -> {:ok, Enum.reverse(frames)}
      error -> error
    end
  end

  defp feed_entry_item(
         feed,
         handle,
         %{
           "kind" => "entry",
           "data" => %{"kind" => "reply", "author" => "person", "item_id" => id}
         } = frame,
         messages
       )
       when is_binary(id) do
    case DB.query(
           feed.db,
           "SELECT 1 FROM harklight_wake_requests WHERE handle=?1 AND messageId=?2",
           [handle, id]
         ) do
      {:ok, [[1]]} ->
        {:ok, frame}

      {:ok, []} ->
        with {:ok, item} <- feed_message(feed, messages, id) do
          {:ok, Map.put(frame, "item", item)}
        end

      _ ->
        {:error, "capture_unavailable"}
    end
  end

  defp feed_entry_item(_feed, _handle, frame, _messages), do: {:ok, frame}

  defp feed_message(feed, messages, id) do
    case Map.fetch(messages, id) do
      {:ok, item} ->
        {:ok, item}

      :error ->
        with {output, 0} <-
               HarklightAgent.run(
                 feed.executable,
                 HarklightAgent.message_get_args(id),
                 Map.get(feed, :env, [])
               ),
             {:ok, %{"message" => %{"item_id" => ^id} = item}} <- JSON.decode(output) do
          {:ok, item}
        else
          {output, status} when is_integer(status) ->
            {:error,
             HarklightFailures.read_error(output, status, "message-get") ||
               "harklight_message_lookup_failed"}

          _ ->
            {:error, "harklight_message_lookup_failed"}
        end
    end
  rescue
    error ->
      HarklightFailures.log_local_failure(
        "listener message lookup",
        HarklightFailures.local_class(error)
      )

      {:error, "harklight_message_lookup_failed"}
  end

  defp listener_failure({:internal_error, _, _} = error, _exit_status, _diagnostics),
    do: internal_error_status(error)

  defp listener_failure(reason, exit_status, diagnostics) do
    failure_status(
      reason,
      "listen",
      listen_attempt_diagnostics("LISTEN attempt", exit_status, diagnostics)
    )
  end

  defp internal_error_status({:internal_error, operation, request_id}) do
    failure_status(
      {"listener_stopped", "internal_error"},
      operation,
      HarklightFailures.details(operation, request_id)
    )
  end

  defp failure_status(error, operation, diagnostic),
    do: {:harklight_failure, error, operation, diagnostic}

  defp failure_details({:harklight_failure, {error, code}, operation, diagnostics}),
    do:
      {error, operation,
       format_failure_diagnostics(["reason_code=" <> code | List.wrap(diagnostics)])}

  defp failure_details({:harklight_failure, error, operation, diagnostics}),
    do: {to_string(error), operation, format_failure_diagnostics(diagnostics)}

  defp failure_details(error), do: {to_string(error), nil, nil}

  defp log_listener_failure(handle, status) do
    {error, operation, diagnostic} = failure_details(status)
    handle = sanitize_diagnostic_text(handle) || "unknown"
    error = sanitize_diagnostic_text(error) || "unknown"

    operation =
      if is_binary(operation),
        do: sanitize_diagnostic_text(operation) || "unknown",
        else: "unknown"

    diagnostic =
      diagnostic ||
        "stage/attempt: unknown; exit status: unknown (not observed); no safe output captured"

    level =
      if match?({:harklight_failure, {_, "internal_error"}, _, _}, status),
        do: :error,
        else: :warning

    Logger.log(
      level,
      "Harklight listener failure handle=#{handle} error=#{error} operation=#{operation}; #{diagnostic}"
    )
  end

  defp format_failure_diagnostics(nil), do: nil

  defp format_failure_diagnostics(diagnostics) when is_binary(diagnostics),
    do: format_failure_diagnostics([diagnostics])

  defp format_failure_diagnostics(diagnostics) when is_list(diagnostics) do
    diagnostics
    |> Enum.map(&sanitize_diagnostic_text/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.reject(&(not is_binary(&1) or &1 == ""))
    |> Enum.uniq()
    |> Enum.take(@max_diagnostic_lines)
    |> Enum.join(" | ")
    |> String.slice(0, @max_diagnostic_chars)
    |> blank_to_nil()
  end

  @doc false
  def sanitize_refusal_output(output) when is_binary(output) do
    output
    |> String.replace_invalid()
    |> String.split(~r/[\r\n]+/, trim: true)
    |> Enum.flat_map(&refusal_detail_lines/1)
    |> Enum.map(&sanitize_diagnostic_text/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.take(@max_diagnostic_lines)
    |> Enum.join(" | ")
    |> String.slice(0, @max_diagnostic_chars)
    |> blank_to_nil()
  end

  def sanitize_refusal_output(_), do: nil

  defp refusal_detail_lines(line) do
    case JSON.decode(String.trim(line)) do
      {:ok, %{"kind" => kind, "reason" => reason}}
      when kind in ["error", "unsupported", "refused", "outcome_unknown", "connection_error"] and
             is_binary(reason) ->
        [reason]

      {:ok, %{"type" => "error", "reason" => reason}} when is_binary(reason) ->
        [reason]

      {:ok, _structured_output} ->
        []

      {:error, _} ->
        if structured_output_line?(line), do: [], else: [line]
    end
  end

  defp sanitize_diagnostic_text(text) do
    text =
      text
      |> String.replace_invalid()
      |> String.trim()
      |> String.replace(~r/\{.*\}|\[(?!REDACTED:)[^\]]*\]/u, "[REDACTED:structured output]")
      |> String.replace(~r/https?:\/\/[^\s]+/i, "[REDACTED:url]")
      |> String.replace(
        ~r/\b(payload|body|content|title|message)\s*[:=].*$/i,
        "\\1=[REDACTED:content]"
      )
      |> ErrorDiagnostic.redact_text()
      |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    if text == "" do
      nil
    else
      String.slice(text, 0, @max_diagnostic_line_chars)
    end
  end

  defp structured_output_line?(line) do
    String.starts_with?(String.trim_leading(line), ["{", "["])
  end

  defp append_diagnostic(diagnostics, output) do
    case HarklightFailures.classify_agent_output({:listen_line, output}) != :progress &&
           sanitize_refusal_output(output) do
      false -> diagnostics
      nil -> diagnostics
      diagnostic -> Enum.take(diagnostics ++ [diagnostic], -@max_diagnostic_lines)
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp call_feed_manager(manager, request),
    do: GenServer.call(manager, request, @feed_manager_call_timeout)

  defp finish(manager, handle, status, diagnosed? \\ false) do
    send(manager, {:listener_start_failed, self(), handle, status, diagnosed?})
    :ok
  end

  @doc false
  def capture_feed(db, handle, rev, frames, mode) do
    case capture_feed_result(db, handle, rev, frames, mode) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc false
  # Rows the account's shared stream routed to this conversation.
  #
  # The stream carries every conversation of its account, so only the database
  # being unavailable is reported as such: a row that fails any other way is
  # that row's, and the caller goes on past it.
  def capture_shared(db, handle, rev, frames, mode) do
    case capture_feed_transaction(db, handle, rev, frames, mode, false, fn _txn -> :ok end) do
      {:ok, _} ->
        Tightbeam.HarklightBounces.captured(frames)
        :ok

      {:error, %RuntimeError{message: reason}} ->
        {:error, reason}

      {:error, reason} ->
        items =
          for %{"data" => %{"item_id" => item}} <- frames, is_binary(item), uniq: true, do: item

        HarklightFailures.log_db_failure(
          "shared feed capture handle=#{handle} rev=#{rev} item=#{Enum.join(items, ",")}",
          reason
        )

        if database_unavailable?(reason),
          do: {:error, "capture_unavailable"},
          else: {:error, "capture_failed"}
    end
  end

  # A failure of the database itself (full, unreadable, read-only, locked,
  # overloaded, out of time) is never a row's: skipping the row would lose an
  # answer or Chat. Only a constraint the row itself breaks is.
  # The database reports some failures (a commit, a statement it cannot
  # prepare) as its own message inside a failed match.
  defp database_unavailable?(%kind{term: {:error, error}} = wrapped)
       when kind in [MatchError, CaseClauseError] do
    cond do
      DB.transient_error?(wrapped) -> true
      is_binary(error) -> not constraint_failure?(error)
      true -> is_exception(error) and database_unavailable?(error)
    end
  end

  defp database_unavailable?(%DB.Error{message: message}), do: not constraint_failure?(message)

  defp database_unavailable?(%DB.Overloaded{}), do: true
  defp database_unavailable?(%DB.Timeout{}), do: true
  defp database_unavailable?(%DB.DeadlineExceeded{}), do: true
  defp database_unavailable?(error), do: not is_exception(error) or DB.transient_error?(error)

  defp constraint_failure?(message),
    do: is_binary(message) and message =~ "constraint failed"

  @doc false
  # The Server no longer knows this conversation's pending read.
  def drop_pending_open(db, handle, token) do
    case DB.query(db, "DELETE FROM harklight_pending_opens WHERE handle=?1 AND token=?2", [
           handle,
           token
         ]) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        HarklightFailures.log_db_failure("shared feed pending-open write", reason)
        {:error, "capture_unavailable"}
    end
  end

  defp capture_feed_result(
         db,
         handle,
         rev,
         frames,
         mode,
         manual? \\ false,
         check \\ fn _txn -> :ok end
       ) do
    case capture_feed_transaction(db, handle, rev, frames, mode, manual?, check) do
      {:ok, recovered} ->
        {:ok, recovered}

      {:error, %RuntimeError{message: reason}} ->
        {:error, reason}

      {:error, reason} ->
        HarklightFailures.log_db_failure("listener feed capture", reason)
        {:error, "capture_unavailable"}
    end
  end

  defp capture_feed_transaction(db, handle, rev, frames, mode, manual?, check)
       when is_integer(rev) and rev >= 0 and
              (mode in [:baseline, :live, :account] or
                 (is_tuple(mode) and elem(mode, 0) == :pending)) do
    DB.transaction(db, fn txn ->
      :ok = check.(txn)

      [[session, host, handle_state, event_position]] =
        Txn.q(
          txn,
          "SELECT sessionKey,host,state,lastCursor FROM harklight_wake_handles WHERE handle=?1",
          [handle]
        )

      unless handle_state in ["active", "unavailable"] and
               listener_eligible_in_txn?(txn, handle, session, host) do
        raise "harklight_origin_unavailable"
      end

      crash_limit_held? =
        handle_state == "unavailable" and crash_limit_held_in_txn?(txn, handle)

      if crash_limit_held? and not manual?, do: raise("listener_fenced")

      if handle_state == "unavailable" and not crash_limit_held? do
        Txn.q(
          txn,
          "UPDATE harklight_wake_handles SET state='active',lastError=NULL WHERE handle=?1",
          [handle]
        )
      end

      previous =
        case Txn.q(txn, "SELECT rev FROM harklight_feed_checkpoints WHERE handle=?1", [
               handle
             ]) do
          [[position]] -> position
          [] -> -1
        end

      # A feed that answers ends an open that was only wanted: its position
      # is good, or the Agent recovered it.
      if pending_open_enabled?() and mode in [:baseline, :live],
        do:
          Txn.q(
            txn,
            "DELETE FROM harklight_pending_opens WHERE handle=?1 AND token IS NULL",
            [handle]
          )

      if mode != :live or rev > previous do
        # A pending open keeps the Server's order: chat before its answer.
        ordered = if mode == :baseline, do: Enum.sort_by(frames, & &1["rev"]), else: frames

        :ok = Tightbeam.HarklightBounces.capture_frames_in_txn(txn, handle, ordered)

        Enum.each(ordered, fn frame ->
          case capture_change_in_txn(txn, handle, frame, crash_limit_held?) do
            :ok -> :ok
            {:error, reason} -> raise reason
          end
        end)

        if mode == :account do
          HarklightFeedPosition.want_scoped_resume_in_txn(txn, handle)
        else
          Txn.q(
            txn,
            """
            INSERT INTO harklight_feed_checkpoints(handle,rev) VALUES(?1,?2)
            ON CONFLICT(handle) DO UPDATE SET rev=excluded.rev
            """,
            [handle, rev]
          )
        end

        with {:pending, token} <- mode do
          case Txn.q(
                 txn,
                 "DELETE FROM harklight_pending_opens WHERE handle=?1 AND token=?2 RETURNING handle",
                 [handle, token]
               ) do
            [[^handle]] ->
              Txn.q(txn, "DELETE FROM harklight_scoped_resumes WHERE handle=?1", [handle])

            [] ->
              raise "pending_open_changed"
          end
        end

        if mode == :live and frames != [] and not crash_limit_held? do
          case Txn.q(txn, "SELECT lastCursor FROM harklight_wake_handles WHERE handle=?1", [
                 handle
               ]) do
            [[position]] when position > event_position ->
              Outage.captured_in_txn(txn, handle, rev, System.system_time(:millisecond))

            _ ->
              false
          end
        else
          false
        end
      else
        false
      end
    end)
  end

  defp capture_change_in_txn(
         txn,
         handle,
         %{
           "kind" => "entry",
           "data" =>
             %{
               "author" => "person",
               "kind" => "reply",
               "entry_id" => entry_id,
               "item_id" => item_id,
               "request_revision" => request_revision
             } = entry
         } = frame,
         held_catch_up?
       )
       when is_binary(item_id) and is_binary(entry_id) and is_integer(request_revision) and
              request_revision > 0 do
    capture_consumer_event(
      txn,
      handle,
      item_id,
      frame["item"],
      frame,
      ["entry", entry_id],
      request_revision,
      Map.put(entry, "kind", "discussion"),
      held_catch_up?
    )
  end

  defp capture_change_in_txn(
         txn,
         handle,
         %{
           "kind" => "message",
           "data" =>
             %{
               "session" => handle,
               "item_id" => item_id,
               "revision" => revision,
               "terminal" => %{"state" => state, "at_ms" => timestamp} = terminal
             } = item
         } = frame,
         held_catch_up?
       )
       when is_binary(item_id) and is_integer(revision) and revision > 0 and is_integer(timestamp) and
              state in ["answered", "cleared", "expired", "superseded"] do
    author = if state == "answered", do: "person", else: "server"

    entry =
      Map.merge(terminal, %{
        "kind" => "terminal",
        "terminal_state" => state,
        "author" => author
      })

    capture_consumer_event(
      txn,
      handle,
      item_id,
      item,
      frame,
      ["terminal", item_id, state, timestamp],
      revision,
      entry,
      held_catch_up?
    )
  end

  defp capture_change_in_txn(
         _txn,
         _handle,
         %{"kind" => "entry", "data" => %{"kind" => "reply", "author" => "person"}},
         _held_catch_up?
       ),
       do: {:error, "event_identity_invalid"}

  defp capture_change_in_txn(_txn, _handle, %{"kind" => kind, "data" => data}, _held_catch_up?)
       when kind in ["entry", "message", "advisory"] and is_map(data), do: :ok

  defp capture_change_in_txn(_txn, _handle, _frame, _held_catch_up?),
    do: {:error, "unexpected_feed_record"}

  @doc false
  def receive_agent_event(db, %{params: %{origin_session: session, envelope: envelope}} = call)
      when is_binary(session) do
    case {call.principal, call.transport_session_key} do
      {{:session, ^session}, ^session} -> receive_bound(db, session, envelope)
      {{:process, "harklight-capture"}, nil} -> receive_bound(db, session, envelope)
      _ -> %{code: "forbidden"}
    end
  end

  def receive_agent_event(_db, _call), do: %{code: "invalid_harklight_capture"}

  defp receive_bound(db, session, envelope) do
    case capture_agent_event(db, session, envelope) do
      :ok ->
        %{accepted: true, connection_id: envelope["connectionId"], event_id: envelope["eventId"]}

      {:error, code} ->
        %{code: code}
    end
  end

  defp capture_agent_event(db, session, envelope) do
    with {:ok, frame_kind, data, entry} <- Tightbeam.HarklightCapture.decode(envelope) do
      case DB.transaction(db, fn txn ->
             capture_agent_in_txn(txn, session, envelope, frame_kind, data, entry)
           end) do
        {:ok, outcome} -> outcome
        {:error, _} -> {:error, "harklight_capture_unavailable"}
      end
    end
  end

  defp capture_agent_in_txn(txn, session, envelope, kind, data, entry) do
    %{
      "connectionId" => connection,
      "account" => account,
      "sessionHandle" => handle,
      "opId" => op,
      "senderId" => sender,
      "itemId" => item,
      "eventId" => event
    } = envelope

    register_direct_in_txn(txn, session, envelope)

    # The committed Server message identifies its originating enrolled device.
    # A friendly account name and a journal instance UUID cannot prove this.
    bound =
      Txn.q(
        txn,
        """
        SELECT h.lastCursor,h.state,COALESCE(h.currentReceiverSessionKey,h.sessionKey)
        FROM harklight_send_operations s
        JOIN harklight_wake_handles h ON h.handle=s.handle AND h.sessionKey=s.sessionKey AND h.host=s.host
        LEFT JOIN harklight_direct_conversations d ON d.handle=s.handle
        WHERE s.opId=?1 AND s.state='bound' AND s.sessionKey=?2 AND s.handle=?3
          AND s.senderId=?4 AND s.messageId=?5 AND s.host=?6
          AND CASE WHEN d.handle IS NULL THEN json_extract(s.payload,'$.account') ELSE d.account END IS ?7
          AND json_extract(s.result,'$.message.via.kind')='device'
          AND json_extract(s.result,'$.message.via.id')=?8
        """,
        [op, session, handle, sender, item, Placement.local_host_name(), account, connection]
      )

    with [[last_cursor, state, receiver]] <- bound do
      case Txn.q(
             txn,
             "SELECT envelope FROM harklight_agent_captures WHERE connectionId=?1 AND eventId=?2",
             [connection, event]
           ) do
        [[saved]] ->
          if JSON.decode!(saved) === envelope,
            do: :ok,
            else: {:error, "harklight_capture_conflict"}

        [] ->
          cursor = last_cursor + 1

          line =
            JSON.encode!(%{
              "kind" => kind,
              "data" => data,
              "capture" => envelope,
              "item_id" => item,
              "session_handle" => handle,
              "event_id" => event,
              "feed_cursor" => cursor,
              "request_revision" => envelope["requestRevision"],
              "request" => %{"sender_id" => sender, "message_id" => item},
              "entry" => entry
            })

          # A late observation can outlive this exact item's subscription. Use the
          # existing recipient policy even on a completed handle when its closure
          # is proven. An unavailable handle must retry.
          closed_item? =
            state in ["active", "complete"] and
              closed_agent_item?(txn, handle, sender, item, receiver, entry)

          outcome =
            if closed_item? do
              capture_for_active_origin(
                txn,
                handle,
                session,
                last_cursor,
                line,
                event,
                cursor,
                sender,
                item,
                envelope["requestRevision"],
                entry["kind"],
                entry["author"]
              )
            else
              capture_event_in_txn(
                txn,
                handle,
                line,
                event,
                cursor,
                sender,
                item,
                envelope["requestRevision"],
                entry["kind"],
                entry["author"]
              )
            end

          with :ok <- outcome do
            case Txn.q(
                   txn,
                   """
                   SELECT 1 FROM harklight_wake_deliveries WHERE handle=?1 AND eventId=?2
                   UNION ALL SELECT 1 FROM harklight_held_terminals WHERE handle=?1 AND eventId=?2
                   UNION ALL SELECT 1 FROM harklight_wake_suppressed_entries
                     WHERE ?3=1 AND handle=?1 AND eventId=?2 AND rawLine=?4
                   LIMIT 1
                   """,
                   [handle, event, if(closed_item?, do: 1, else: 0), line]
                 ) do
              [[1]] ->
                Txn.q(
                  txn,
                  """
                  INSERT INTO harklight_agent_captures(connectionId,eventId,opId,envelope)
                  VALUES(?1,?2,?3,?4)
                  """,
                  [connection, event, op, JSON.encode!(envelope)]
                )

                :ok

              [] ->
                # Abort the transaction, including its cursor and suppression row.
                raise "harklight capture has no wake recipient or pending obligation"
            end
          end
      end
    else
      [] -> {:error, "harklight_capture_binding_mismatch"}
    end
  end

  # The first reply to a message an agent sent with its own harklight-agent:
  # Tightbeam has no record of the send, so the envelope supplies it. A handle
  # Tightbeam already knows must be the same direct conversation.
  defp register_direct_in_txn(txn, session, envelope) do
    %{
      "connectionId" => connection,
      "account" => account,
      "sessionHandle" => handle,
      "opId" => op,
      "senderId" => sender,
      "itemId" => item
    } = envelope

    known =
      Txn.q(
        txn,
        """
        SELECT h.sessionKey,d.connectionId,d.account
        FROM harklight_wake_handles h
        LEFT JOIN harklight_direct_conversations d ON d.handle=h.handle
        WHERE h.handle=?1
        """,
        [handle]
      )

    if Txn.q(txn, "SELECT 1 FROM harklight_send_operations WHERE opId=?1", [op]) == [] and
         known in [[], [[session, connection, account]]] and
         Org.get_in_txn(txn, session) != nil do
      now = System.system_time(:millisecond)
      host = Placement.local_host_name()

      # The agent's connection is not one of Tightbeam's, even when the names
      # match, so its sends are recorded under a name of their own.
      payload = %{
        "account" => "harklight-agent:" <> connection,
        "request" => %{
          "protocol" => 2,
          "session_handle" => handle,
          "message" => %{"sender_id" => sender}
        }
      }

      result = %{"message" => %{"via" => %{"kind" => "device", "id" => connection}}}

      Txn.q(
        txn,
        """
        INSERT INTO harklight_send_operations(opId,sessionKey,host,payload,result,handle,senderId,
          messageId,attemptedAt,state,createdAt,updatedAt)
        VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,'bound',?9,?9)
        """,
        [
          op,
          session,
          host,
          JSON.encode!(payload),
          JSON.encode!(result),
          handle,
          sender,
          item,
          now
        ]
      )

      {:ok, _} = register_in_txn(txn, handle, session, host, sender, item, nil, now)

      Txn.q(
        txn,
        "INSERT OR IGNORE INTO harklight_direct_conversations(handle,connectionId,account) VALUES(?1,?2,?3)",
        [handle, connection, account]
      )

      # A retirement that came first had no conversation to hand over.
      unless actual_receiver_eligible_in_txn?(txn, handle, session, host),
        do: hand_to_successor_in_txn(txn, handle, session, session)
    end
  end

  defp closed_agent_item?(txn, handle, sender, item, receiver, entry) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM harklight_subscription_ends
      WHERE handle=?1 AND senderId=?2 AND messageId=?3 AND state='ended'
      """,
      [handle, sender, item]
    ) != [] or
      (match?(%{"kind" => "terminal", "terminal_state" => "superseded"}, entry) and
         HarklightLifecycle.supersede_caller_in_txn(txn, sender, item, handle) == receiver)
  end

  defp capture_consumer_event(
         txn,
         handle,
         item_id,
         item,
         frame,
         identity,
         revision,
         entry,
         held_catch_up?
       ) do
    case registered_item(txn, handle, item_id, item) do
      {:ok, sender, local_id} ->
        event_id =
          "v2_" <> (:crypto.hash(:sha256, JSON.encode!(identity)) |> Base.encode16(case: :lower))

        case Txn.q(
               txn,
               """
               SELECT 1 FROM harklight_wake_entries WHERE handle=?1 AND eventId=?2
               UNION ALL SELECT 1 FROM harklight_wake_suppressed_entries WHERE handle=?1 AND eventId=?2
               UNION ALL SELECT 1 FROM harklight_held_terminals WHERE handle=?1 AND eventId=?2
               """,
               [handle, event_id]
             ) do
          [] ->
            [[previous]] =
              Txn.q(txn, "SELECT lastCursor FROM harklight_wake_handles WHERE handle=?1", [handle])

            cursor = previous + 1

            line =
              JSON.encode!(%{
                "kind" => frame["kind"],
                "rev" => frame["rev"],
                "data" => frame["data"],
                "item_id" => item_id,
                "session_handle" => handle,
                "event_id" => event_id,
                "feed_cursor" => cursor,
                "request_revision" => revision,
                "request" => %{"sender_id" => sender, "message_id" => local_id},
                "entry" => entry
              })

            capture_event_in_txn(
              txn,
              handle,
              line,
              event_id,
              cursor,
              sender,
              local_id,
              revision,
              entry["kind"],
              entry["author"],
              held_catch_up?
            )

          _ ->
            :ok
        end

      :unregistered ->
        case Txn.q(
               txn,
               """
               SELECT 1 FROM harklight_send_operations s
               LEFT JOIN harklight_command_results r ON r.opId=s.opId
               WHERE s.state='pending' AND s.attemptedAt IS NOT NULL AND r.opId IS NULL
                 AND json_extract(s.payload,'$.request.session_handle')=?1
                 AND json_extract(s.payload,'$.request.protocol')=2 LIMIT 1
               """,
               [handle]
             ) do
          [] -> :ok
          _ -> {:error, "harklight_send_pending"}
        end
    end
  end

  defp registered_item(txn, handle, item_id, item) do
    case Txn.q(
           txn,
           "SELECT senderId FROM harklight_wake_requests WHERE handle=?1 AND messageId=?2",
           [handle, item_id]
         ) do
      [[sender]] ->
        {:ok, sender, item_id}

      [] ->
        if HarklightItemIds.enabled?() do
          case HarklightItemIds.migrated_in_txn(txn, item_id, handle) do
            {:ok, ^handle, sender, local_id} -> {:ok, sender, local_id}
            _ -> :unregistered
          end
        else
          registered_migrated_item(txn, handle, item_id, item)
        end
    end
  end

  defp registered_migrated_item(txn, handle, item_id, %{
         "item_id" => item_id,
         "legacy_message_id" => legacy,
         "sender" => sender,
         "session" => handle
       })
       when is_binary(legacy) and is_binary(sender) do
    case Txn.q(
           txn,
           "SELECT 1 FROM harklight_wake_requests WHERE handle=?1 AND senderId=?2 AND messageId=?3",
           [handle, sender, legacy]
         ) do
      [[1]] -> {:ok, sender, legacy}
      [] -> :unregistered
    end
  end

  defp registered_migrated_item(_txn, _handle, _item_id, _item), do: :unregistered

  # Replays a previously stored event without translating its durable identity.
  # Only capture_feed/5 accepts records from a running Agent.
  def capture_line(db, handle, line) do
    with {:ok, event} <- JSON.decode(line),
         true <- is_map(event) do
      case event do
        %{"kind" => "event"} ->
          capture_event(db, handle, line, event)

        %{"kind" => "message", "item_id" => item_id} when is_binary(item_id) ->
          capture_event(db, handle, line, event)

        _ ->
          {:error, "unexpected_feed_record"}
      end
    else
      {:error, reason} ->
        HarklightFailures.log_local_failure(
          "stored feed decode",
          HarklightFailures.local_class(reason)
        )

        {:error, "invalid_listener_line"}

      false ->
        HarklightFailures.log_local_failure("stored feed decode", "invalid_record_type")
        {:error, "invalid_listener_line"}
    end
  end

  defp capture_event(db, handle, line, event) do
    request = event["request"] || %{}
    entry = event["entry"] || %{}
    event_id = event["event_id"]
    cursor = event["feed_cursor"]
    sender_id = request["sender_id"]
    message_id = request["message_id"]
    revision = event["request_revision"]
    kind = entry["kind"]
    author = entry["author"]

    if event["session_handle"] != handle or not is_binary(event_id) or
         not is_integer(cursor) or cursor < 1 or
         (event["kind"] == "event" and event_id != Integer.to_string(cursor)) or
         not is_binary(sender_id) or not is_binary(message_id) or
         not (is_nil(revision) or is_integer(revision)) or
         kind not in ["discussion", "terminal"] or
         not valid_entry_author?(kind, author, entry) do
      {:error, "event_identity_invalid"}
    else
      case DB.transaction(db, fn txn ->
             capture_event_in_txn(
               txn,
               handle,
               line,
               event_id,
               cursor,
               sender_id,
               message_id,
               revision,
               kind,
               author
             )
           end) do
        {:ok, result} ->
          result

        {:error, reason} ->
          HarklightFailures.log_db_failure("listener event capture", reason)
          {:error, "capture_unavailable"}
      end
    end
  end

  defp valid_entry_author?("discussion", author, _entry), do: author in ["person", "agent"]

  defp valid_entry_author?("terminal", "server", entry),
    do: entry["terminal_state"] in ["cleared", "expired", "superseded"]

  defp valid_entry_author?("terminal", author, _entry), do: author in ["person", "agent"]

  defp capture_event_in_txn(
         txn,
         handle,
         line,
         event_id,
         cursor,
         sender_id,
         message_id,
         revision,
         kind,
         author,
         held_catch_up? \\ false
       ) do
    handle_state =
      Txn.q(
        txn,
        "SELECT sessionKey,host,lastCursor,state FROM harklight_wake_handles WHERE handle=?1",
        [handle]
      )

    case handle_state do
      [[session_key, host, prior_cursor, state]]
      when state == "active" or (state == "unavailable" and held_catch_up?) ->
        if listener_eligible_in_txn?(txn, handle, session_key, host) do
          capture_for_active_origin(
            txn,
            handle,
            session_key,
            prior_cursor,
            line,
            event_id,
            cursor,
            sender_id,
            message_id,
            revision,
            kind,
            author
          )
        else
          {:error, "harklight_origin_unavailable"}
        end

      _ ->
        {:error, "harklight_origin_unavailable"}
    end
  end

  defp capture_for_active_origin(
         txn,
         handle,
         session_key,
         prior_cursor,
         line,
         event_id,
         cursor,
         sender_id,
         message_id,
         revision,
         kind,
         author
       ) do
    existing =
      Txn.q(
        txn,
        "SELECT feedCursor,senderId,messageId,requestRevision,entryKind,entryAuthor FROM harklight_wake_entries WHERE handle=?1 AND eventId=?2",
        [
          handle,
          event_id
        ]
      )

    suppressed =
      Txn.q(
        txn,
        "SELECT feedCursor,senderId,messageId,requestRevision,entryKind,entryAuthor FROM harklight_wake_suppressed_entries WHERE handle=?1 AND eventId=?2",
        [handle, event_id]
      )

    cond do
      existing != [] ->
        if existing == [[cursor, sender_id, message_id, revision, kind, author]],
          do: :ok,
          else: {:error, "event_identity_mismatch"}

      suppressed != [] ->
        if suppressed == [[cursor, sender_id, message_id, revision, kind, author]],
          do: :ok,
          else: {:error, "event_identity_mismatch"}

      HarklightLifecycle.hold_terminal_in_txn?(txn, handle, sender_id, message_id, event_id, line) ->
        Txn.q(
          txn,
          "UPDATE harklight_wake_handles SET lastCursor=MAX(lastCursor,?2) WHERE handle=?1",
          [handle, cursor]
        )

        :ok

      true ->
        held = HarklightLifecycle.held_in_txn?(txn, handle, event_id)
        prior_cursor = if held, do: cursor - 1, else: prior_cursor

        request =
          Txn.q(
            txn,
            "SELECT handle FROM harklight_wake_requests WHERE senderId=?1 AND messageId=?2 AND handle=?3",
            [sender_id, message_id, handle]
          )

        if request == [[handle]] do
          capture_new_entry(
            txn,
            handle,
            session_key,
            prior_cursor,
            line,
            event_id,
            cursor,
            sender_id,
            message_id,
            revision,
            kind,
            author
          )
        else
          {:error, "harklight_send_pending"}
        end
    end
  end

  defp capture_new_entry(
         txn,
         handle,
         session_key,
         prior_cursor,
         line,
         event_id,
         cursor,
         sender_id,
         message_id,
         revision,
         kind,
         author
       ) do
    if cursor <= prior_cursor do
      {:error, "event_order_invalid"}
    else
      wake_id = "w_harklight_" <> handle <> "_" <> String.pad_leading(event_id, 20, "0")

      prompt =
        entry_prompt(
          txn,
          session_key,
          line,
          handle,
          event_id,
          sender_id,
          message_id,
          kind,
          author
        )

      now = System.system_time(:millisecond)

      recipients =
        delivery_recipients_in_txn(txn, handle, session_key, sender_id, message_id, kind, line)

      if recipients == [] do
        Txn.q(
          txn,
          "INSERT INTO harklight_wake_suppressed_entries(handle,eventId,feedCursor,senderId,messageId,requestRevision,entryKind,entryAuthor,rawLine,capturedAt) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
          [handle, event_id, cursor, sender_id, message_id, revision, kind, author, line, now]
        )

        if superseded_terminal?(kind, line),
          do:
            HarklightLifecycle.end_message_follows_in_txn(
              txn,
              sender_id,
              message_id,
              handle,
              event_id
            )

        Txn.q(
          txn,
          "UPDATE harklight_wake_handles SET lastCursor=MAX(lastCursor,?2),updatedAt=?3 WHERE handle=?1",
          [handle, cursor, now]
        )

        :ok
      else
        [[current_receiver]] =
          Txn.q(
            txn,
            "SELECT COALESCE(currentReceiverSessionKey,sessionKey) FROM harklight_wake_handles WHERE handle=?1",
            [handle]
          )

        primary = if current_receiver in recipients, do: current_receiver, else: hd(recipients)

        wakes =
          Enum.map(recipients, fn recipient ->
            recipient_wake_id =
              if recipient == primary do
                wake_id
              else
                wake_id <> "_" <> recipient_suffix(recipient)
              end

            wake =
              Wakes.schedule_in_txn(txn, %{
                wake_id: recipient_wake_id,
                session_key: recipient,
                origin: "process:tightbeam",
                prompt: prompt,
                due_at: now,
                creator_session_key: session_key,
                class: "blocker"
              })

            {recipient, wake.wake_id}
          end)

        {^primary, primary_wake_id} =
          Enum.find(wakes, fn {recipient, _} -> recipient == primary end)

        Txn.q(
          txn,
          "INSERT INTO harklight_wake_entries(handle,eventId,feedCursor,senderId,messageId,requestRevision,entryKind,entryAuthor,rawLine,wakeId,capturedAt) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)",
          [
            handle,
            event_id,
            cursor,
            sender_id,
            message_id,
            revision,
            kind,
            author,
            line,
            primary_wake_id,
            now
          ]
        )

        Enum.each(wakes, fn {recipient, recipient_wake_id} ->
          Txn.q(
            txn,
            "INSERT INTO harklight_wake_deliveries(handle,eventId,sessionKey,wakeId) VALUES(?1,?2,?3,?4)",
            [handle, event_id, recipient, recipient_wake_id]
          )

          Wakes.publish_change_in_txn(txn, "wake.scheduled", recipient_wake_id)
        end)

        if superseded_terminal?(kind, line),
          do:
            HarklightLifecycle.end_message_follows_in_txn(
              txn,
              sender_id,
              message_id,
              handle,
              event_id
            )

        Txn.q(
          txn,
          "UPDATE harklight_wake_handles SET lastCursor=MAX(lastCursor,?2),updatedAt=?3 WHERE handle=?1",
          [handle, cursor, now]
        )

        :ok
      end
    end
  end

  defp delivery_recipients_in_txn(txn, handle, _owner_session, sender_id, message_id, kind, line) do
    terminal = superseded_terminal?(kind, line)

    superseding_session =
      if terminal,
        do: HarklightLifecycle.supersede_caller_in_txn(txn, sender_id, message_id, handle),
        else: nil

    follow_end =
      HarklightLifecycle.message_follow_end_kind_in_txn(txn, sender_id, message_id, handle)

    owner_open =
      Txn.q(
        txn,
        "SELECT 1 FROM harklight_subscription_ends WHERE senderId=?1 AND messageId=?2 AND handle=?3",
        [sender_id, message_id, handle]
      ) == []

    [[current_receiver]] =
      Txn.q(
        txn,
        "SELECT COALESCE(currentReceiverSessionKey,sessionKey) FROM harklight_wake_handles WHERE handle=?1",
        [handle]
      )

    own_recipients = if owner_open, do: [current_receiver], else: []

    conversation_recipients =
      Txn.q(
        txn,
        "SELECT sessionKey FROM harklight_wake_follows WHERE handle=?1 AND kind='conversation' AND state='open'",
        [handle]
      )
      |> List.flatten()

    message_recipients =
      if follow_end == "superseded" and not terminal do
        []
      else
        Txn.q(
          txn,
          "SELECT sessionKey FROM harklight_wake_follows WHERE senderId=?1 AND messageId=?2 AND kind='message' AND state='open' AND handle=?3",
          [sender_id, message_id, handle]
        )
        |> List.flatten()
      end

    (own_recipients ++ conversation_recipients ++ message_recipients)
    |> Enum.filter(fn recipient ->
      case Org.get_in_txn(txn, recipient) do
        %{state: "active"} ->
          true

        _ ->
          false
      end
    end)
    |> Enum.reject(&(terminal and &1 == superseding_session))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp superseded_terminal?("terminal", line) do
    entry = JSON.decode!(line)["entry"]
    entry["terminal_state"] == "superseded"
  end

  defp superseded_terminal?(_, _), do: false

  defp recipient_suffix(session_key) do
    :crypto.hash(:sha256, session_key)
    |> Base.encode16(case: :lower)
  end

  defp entry_prompt(txn, origin, line, handle, event, sender, message, _kind, _author) do
    instruction =
      case Txn.q(
             txn,
             "SELECT account FROM harklight_direct_conversations WHERE handle=?1",
             [handle]
           ) do
        [[account]] ->
          direct_instruction(JSON.decode!(line), handle, event, message, account)

        [] ->
          agent =
            HarklightAccounts.shell_env_prefix(HarklightAccounts.for_handle_in_txn(txn, handle))

          handling_instruction(JSON.decode!(line), handle, event, message, agent)
      end

    instruction =
      case Org.get_in_txn(txn, origin) do
        %{state: "retired", display_name: name} ->
          String.replace(
            instruction,
            "Handle this Harklight entry from your originating session.",
            "This Harklight entry was addressed to #{name} (#{origin}), who has retired. Handle it as the conversation's agent in their place.",
            global: false
          )

        _ ->
          instruction
      end

    Tightbeam.HarklightMessageView.delivered_line(line) <>
      "\n\n" <>
      instruction <>
      Tightbeam.HarklightBriefings.chat_prompt_context_in_txn(txn, handle, sender, message)
  end

  # A direct conversation is answered with the Agent that sent it.
  defp direct_instruction(
         %{"kind" => "entry", "item_id" => item, "data" => %{"entry_id" => entry}},
         handle,
         _event,
         _message,
         account
       ) do
    direct_action_instruction(handle) <>
      "Reply with `#{direct_agent(account)} reply --item-id #{item} --in-reply-to #{entry} --body <reply>`."
  end

  defp direct_instruction(
         %{
           "kind" => "message",
           "item_id" => item,
           "data" => %{"terminal" => %{"state" => "answered"}}
         },
         handle,
         _event,
         _message,
         account
       ) do
    direct_action_instruction(handle) <>
      "Reconcile any earlier effect before applying the answer once. " <>
      "Report its disposition with `#{direct_agent(account)} result --item-id #{item} --status applied|refused|received`."
  end

  defp direct_instruction(line, handle, event, message, _account),
    do: handling_instruction(line, handle, event, message, "")

  defp direct_action_instruction(handle) do
    "Handle this Harklight entry from your originating session. " <>
      "Read it with `tightbeam harklight-read --handle #{handle}`. " <>
      "The Harklight reply service confirms its handoff; no ack is needed. "
  end

  defp direct_agent(nil), do: "harklight-agent"
  defp direct_agent(account), do: "harklight-agent --account #{account}"

  # `agent` runs the Agent on the conversation's Harklight account.
  defp handling_instruction(
         %{"kind" => "entry", "item_id" => item, "data" => %{"entry_id" => entry}},
         handle,
         event,
         message,
         agent
       ) do
    action_instruction(handle, event) <>
      "Reply with `tightbeam harklight-reply --handle #{handle} --request #{message} --in-reply-to #{event} --body <reply> [--op-id <uuid>]`. If the outcome is uncertain, retry the same command with unchanged inputs and the operation ID returned in the response. " <>
      "Report actual attachment transfer or use with #{agent}tightbeam harklight-agent file-use --item-id #{item} --entry-id #{entry} --file-id <file> and the applicable outcome."
  end

  defp handling_instruction(
         %{"kind" => "message", "data" => %{"terminal" => %{"state" => "answered"}}},
         handle,
         event,
         message,
         _agent
       ) do
    action_instruction(handle, event) <>
      "Reconcile any earlier effect before applying the answer once. " <>
      "Report its disposition with `tightbeam harklight-result --handle #{handle} --request #{message} --in-reply-to #{event} --status applied|refused|received [--op-id <uuid>]`. If the outcome is uncertain, retry the same command with unchanged inputs and the operation ID returned in the response."
  end

  defp handling_instruction(
         %{"kind" => "acknowledged", "capture" => _},
         handle,
         _event,
         _message,
         _agent
       ) do
    "A person acknowledged this Harklight item. Read the conversation with " <>
      "`tightbeam harklight-read --handle #{handle}`."
  end

  defp handling_instruction(_, _handle, _event, _message, _agent) do
    "Handle this Harklight entry from your originating session. " <>
      "Cleared, expired or superseded requests are closed. Check the recorded outcome before acting."
  end

  defp action_instruction(handle, event) do
    "Handle this Harklight entry from your originating session. " <>
      "Read it with `tightbeam harklight-read --handle #{handle}`. For this delivered chat or answer, confirm handoff with `tightbeam harklight-ack --handle #{handle} --event #{event}` before acting. "
  end

  defp pending_supersede_targets(payload) do
    prepared = JSON.decode!(payload)
    request = prepared["request"] || %{}
    message = request["message"] || %{}
    sender = message["sender_id"]
    targets = message["supersedes"] || []

    if is_binary(sender) and is_list(targets) do
      targets
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.map(&{sender, &1})
    else
      []
    end
  end

  defp insert_pending_supersedes(txn, op_id, targets) do
    Enum.each(targets, fn {sender, message} ->
      Txn.q(
        txn,
        "INSERT OR IGNORE INTO harklight_pending_supersedes(opId,senderId,messageId) VALUES(?1,?2,?3)",
        [op_id, sender, message]
      )
    end)
  end

  # Keep this one-time pending-payload walk in schema migration, never in
  # terminal capture. The marker commits with the backfill so interruption retries it.
  defp backfill_pending_supersedes(db) do
    case DB.migration_transaction(db, :harklight_pending_supersedes_backfill, [], [], fn txn ->
           :ok =
             Txn.exec(txn, """
             CREATE TABLE IF NOT EXISTS harklight_pending_supersedes_migration (
               id INTEGER PRIMARY KEY CHECK(id=0),
               appliedAt INTEGER NOT NULL CHECK(appliedAt >= 0)
             )
             """)

           case Txn.q(txn, "SELECT id,appliedAt FROM harklight_pending_supersedes_migration") do
             [] ->
               Txn.q(
                 txn,
                 """
                 INSERT OR IGNORE INTO harklight_pending_supersedes(opId,senderId,messageId)
                 SELECT s.opId,json_extract(s.payload,'$.request.message.sender_id'),target.value
                 FROM harklight_send_operations s
                 JOIN json_each(s.payload,'$.request.message.supersedes') target
                 LEFT JOIN harklight_command_results r ON r.opId=s.opId
                 WHERE s.state='pending' AND r.opId IS NULL
                   AND json_type(s.payload,'$.request.message.sender_id')='text'
                   AND target.type='text' AND target.value<>''
                 """
               )

               Txn.q(
                 txn,
                 "INSERT INTO harklight_pending_supersedes_migration(id,appliedAt) VALUES(0,?1)",
                 [System.system_time(:millisecond)]
               )

               :ok

             [[0, applied_at]] when is_integer(applied_at) and applied_at >= 0 ->
               :ok

             rows ->
               raise Tightbeam.Schema.ShapeError,
                 message: "incompatible_harklight_pending_supersedes_migration: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
