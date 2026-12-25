defmodule Tightbeam.ClientE2E.Substrate do
  @moduledoc """
  The SUBSTRATE column of the journey oracles: what the gateway recorded,
  read the way SMOKE.md reads it — `sqlite3 <base_dir>/state.db`.

  The driver reads the database as an OUTSIDE observer, through the same
  command the runbook names, rather than through `Tightbeam.DB`. That is the
  point: an in-process read would be the gateway telling the driver what the
  gateway believes, and the duality contract (client-e2e-v1 §Substrate
  oracles) asks for an independent second witness. The gateway keeps the file
  in WAL mode, so a concurrent reader sees committed state without blocking
  the writer.

  Correlation note that shapes nearly every query here: the wire's
  `clientMessageId` is NOT `turns.messageId`. The client id lands on
  `messages.clientMessageId`; the turn row points at the SERVER message id.
  Every turn lookup therefore joins through `messages` — a driver that
  compared the client id against `turns.messageId` directly would find no row
  and report a phantom failure.
  """

  @type base_dir :: String.t()

  @doc """
  Runs one read-only SQL statement and returns rows as maps with string keys.

  Uses sqlite3's JSON output so values keep their types and embedded
  separators cannot corrupt the parse.
  """
  @spec query(base_dir(), String.t()) :: [map()]
  def query(base_dir, sql) do
    path = Path.join(base_dir, "state.db")

    # A clean gateway stop removes the write-ahead log and its index. The
    # sqlite3 that ships with macOS cannot open such a database read-only.
    mode = if File.exists?(path <> "-shm"), do: ["-readonly"], else: []

    case System.cmd("sqlite3", ["-json"] ++ mode ++ [path, sql], stderr_to_stdout: true) do
      {"", 0} ->
        []

      {output, 0} ->
        case JSON.decode(output) do
          {:ok, rows} when is_list(rows) -> rows
          _ -> raise "sqlite3 returned unparseable JSON for #{sql}: #{output}"
        end

      {output, code} ->
        raise "sqlite3 failed (#{code}) for #{sql}: #{output}"
    end
  end

  @doc "The turn row for a posted clientMessageId, or nil when no turn was enqueued."
  @spec turn_for_client_message(base_dir(), String.t()) :: map() | nil
  def turn_for_client_message(base_dir, client_message_id) do
    base_dir
    |> query("""
    SELECT t.seq, t.sessionKey, t.status, t.origin, t.error, t.createdAt, t.startedAt, t.endedAt,
           t.harness
    FROM turns t JOIN messages m ON m.id = t.messageId
    WHERE m.clientMessageId = #{quote_string(client_message_id)}
    """)
    |> List.first()
  end

  @doc """
  The turn that delivered one human post: its own turn when it was delivered
  directly, or, when it was queued behind a running turn and delivered in a
  notice batch, the carrier turn its source wake records as its delivery
  (`deliveredTurnSeq`). The row's `messageId` is the message that turn
  delivered, which a carrier's reply names in `replyToMessageId`, and its
  `enqueuedAt` is when the post was accepted (a carrier turn is created later,
  at release).
  """
  @spec delivery_turn_for_client_message(base_dir(), String.t(), String.t()) :: map() | nil
  def delivery_turn_for_client_message(base_dir, session_key, client_message_id) do
    direct =
      base_dir
      |> query("""
      SELECT t.seq, t.sessionKey, t.status, t.origin, t.error, t.createdAt, t.startedAt,
             t.endedAt, t.messageId, t.createdAt AS enqueuedAt
      FROM turns t JOIN messages m ON m.id = t.messageId
      WHERE m.clientMessageId = #{quote_string(client_message_id)}
      """)
      |> List.first()

    direct ||
      base_dir
      |> query("""
      SELECT t.seq, t.sessionKey, t.status, t.origin, t.error, t.createdAt, t.startedAt,
             t.endedAt, t.messageId, w.createdAt AS enqueuedAt
      FROM wakes w JOIN turns t ON t.seq = w.deliveredTurnSeq
      WHERE w.sourceClientIdentity IS NOT NULL
        AND json_extract(w.sourceClientIdentity, '$.targetSessionKey') = #{quote_string(session_key)}
        AND json_extract(w.sourceClientIdentity, '$.clientMessageId') = #{quote_string(client_message_id)}
      """)
      |> List.first()
  end

  @doc """
  The source wake of a human post that was queued behind a running turn. It
  exists from the moment the post is accepted; the notice batch and its
  membership are created only when the batch is released, in the same
  transaction as the carrier turn.
  """
  @spec queued_post_sources(base_dir(), String.t(), String.t()) :: [map()]
  def queued_post_sources(base_dir, session_key, client_message_id) do
    query(base_dir, """
    SELECT wakeId, state, deliveredTurnSeq, createdAt,
           json_extract(sourceClientIdentity, '$.deviceId') AS deviceId
    FROM wakes
    WHERE sourceClientIdentity IS NOT NULL
      AND json_extract(sourceClientIdentity, '$.targetSessionKey') = #{quote_string(session_key)}
      AND json_extract(sourceClientIdentity, '$.clientMessageId') = #{quote_string(client_message_id)}
    ORDER BY createdAt
    """)
  end

  @doc "The identified user history rows for one post, in stream order."
  @spec human_post_rows(base_dir(), String.t(), String.t()) :: [map()]
  def human_post_rows(base_dir, session_key, client_message_id) do
    query(base_dir, """
    SELECT seq, id, deviceId, clientMessageId, timestamp
    FROM messages
    WHERE sessionKey = #{quote_string(session_key)}
      AND role = 'user'
      AND clientMessageId = #{quote_string(client_message_id)}
    ORDER BY seq
    """)
  end

  @doc """
  Persisted batch paths for one staged human post, including its source identity,
  membership, delivery wake and carrier turn. The source identity is retained on
  its wake; direct posts have no batch membership and are not returned here.
  """
  @spec staged_post_members(base_dir(), String.t(), String.t()) :: [map()]
  def staged_post_members(base_dir, session_key, client_message_id) do
    query(base_dir, """
    SELECT source.wakeId AS sourceWakeId,
           json_extract(source.sourceClientIdentity, '$.deviceId') AS deviceId,
           json_extract(source.sourceClientIdentity, '$.clientMessageId') AS clientMessageId,
           json_extract(source.sourceClientIdentity, '$.createdAt') AS stagedAt,
           member.memberId, member.batchId, member.state AS memberState,
           member.publicationSeq,
           batch.state AS batchState, batch.deliveryWakeId,
           carrier.deliveredTurnSeq AS carrierTurnSeq,
           carrier_turn.seq AS carrierSeq, carrier_turn.status AS carrierStatus,
           carrier_turn.createdAt AS carrierCreatedAt,
           carrier_turn.startedAt AS carrierStartedAt,
           carrier_turn.endedAt AS carrierEndedAt,
           carrier_turn.isBatchCarrier AS carrierIsBatchCarrier,
           history.seq AS historySeq, history.id AS historyMessageId,
           history.deviceId AS historyDeviceId,
           history.clientMessageId AS historyClientMessageId,
           history.timestamp AS historyTimestamp
    FROM messages AS history
    JOIN wakes AS source INDEXED BY notice_source_client_identity
      ON json_extract(source.sourceClientIdentity, '$.targetSessionKey') = history.sessionKey
     AND json_extract(source.sourceClientIdentity, '$.deviceId') = history.deviceId
     AND json_extract(source.sourceClientIdentity, '$.clientMessageId') = history.clientMessageId
    JOIN notice_batch_members AS member ON member.sourceWakeId = source.wakeId
    LEFT JOIN notice_batches AS batch ON batch.batchId = member.batchId
    LEFT JOIN wakes AS carrier ON carrier.wakeId = batch.deliveryWakeId
    LEFT JOIN turns AS carrier_turn ON carrier_turn.seq = carrier.deliveredTurnSeq
    WHERE source.sourceClientIdentity IS NOT NULL
      AND history.sessionKey = #{quote_string(session_key)}
      AND history.clientMessageId = #{quote_string(client_message_id)}
      AND history.role = 'user'
    ORDER BY member.addedAt, member.memberId
    """)
  end

  @doc """
  Waits until the turn for `client_message_id` reaches a terminal status.

  Terminal is the wire's own set (delivered | canceled | failed |
  failed_unknown); returns the row, or `{:error, :timeout, last_row}` so a
  failure report can say what the turn was doing when time ran out instead of
  just "timed out".
  """
  @spec await_turn_terminal(base_dir(), String.t(), timeout()) ::
          {:ok, map()} | {:error, :timeout, map() | nil}
  def await_turn_terminal(base_dir, client_message_id, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_turn_terminal(base_dir, client_message_id, deadline, nil)
  end

  defp await_turn_terminal(base_dir, client_message_id, deadline, last) do
    row = turn_for_client_message(base_dir, client_message_id)

    cond do
      is_map(row) and row["status"] in ~w(delivered canceled failed failed_unknown) ->
        {:ok, row}

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :timeout, row || last}

      true ->
        Process.sleep(200)
        await_turn_terminal(base_dir, client_message_id, deadline, row || last)
    end
  end

  @doc "Turn rows for a session in enqueue order."
  @spec turns_for_session(base_dir(), String.t()) :: [map()]
  def turns_for_session(base_dir, session_key) do
    query(base_dir, """
    SELECT t.seq, t.status, t.prompt, t.createdAt, t.endedAt,
           m.clientMessageId AS clientMessageId
    FROM turns t LEFT JOIN messages m ON m.id = t.messageId
    WHERE t.sessionKey = #{quote_string(session_key)}
    ORDER BY t.seq
    """)
  end

  @doc "How many turns are `running` right now, per session key."
  @spec running_by_session(base_dir()) :: %{String.t() => non_neg_integer()}
  def running_by_session(base_dir) do
    base_dir
    |> query(
      "SELECT sessionKey, COUNT(*) AS n FROM turns WHERE status = 'running' GROUP BY sessionKey"
    )
    |> Map.new(&{&1["sessionKey"], &1["n"]})
  end

  @doc "The sessions row, or nil."
  @spec session(base_dir(), String.t()) :: map() | nil
  def session(base_dir, session_key) do
    base_dir
    |> query("""
    SELECT sessionKey, displayName, kind, ownerUserId, origin, state, harness, model,
           thinkingLevel, modelContext, host
    FROM sessions WHERE sessionKey = #{quote_string(session_key)}
    """)
    |> List.first()
  end

  @doc """
  Messages for a session in stream order (the transcript the client replays).

  `timestamp` is taken as the row is inserted, inside the append transaction —
  so it dates the write, a hair before the commit that follows it. It is the
  only clock in the store that a stalled PUBLICATION cannot move: the lane
  writes `turns.endedAt` after the runner returns, and the runner publishes
  before it returns, so `endedAt` travels with any delay it might have measured.
  """
  @spec messages(base_dir(), String.t()) :: [map()]
  def messages(base_dir, session_key) do
    base_dir
    |> query("""
    SELECT seq, id, role, content, sender, submitter, deviceId, clientMessageId,
           replyToMessageId, replyToClientMessageId, timestamp
    FROM messages WHERE sessionKey = #{quote_string(session_key)} ORDER BY seq
    """)
    |> Enum.map(&Map.update!(&1, "submitter", fn json -> json && JSON.decode!(json) end))
  end

  @doc "The attachment references stored on the post with this clientMessageId."
  @spec attachments(base_dir(), String.t()) :: [map()]
  def attachments(base_dir, client_message_id) do
    [%{"attachments" => json}] =
      query(
        base_dir,
        "SELECT attachments FROM messages WHERE clientMessageId = #{quote_string(client_message_id)}"
      )

    JSON.decode!(json)
  end

  @doc "The latest delivery outcome of each file on that post, by asset id."
  @spec attachment_outcomes(base_dir(), String.t()) :: %{String.t() => String.t()}
  def attachment_outcomes(base_dir, client_message_id) do
    base_dir
    |> query("""
    SELECT assetId, outcome FROM message_attachment_delivery_results
    WHERE clientMessageId = #{quote_string(client_message_id)} ORDER BY seq
    """)
    |> Map.new(&{&1["assetId"], &1["outcome"]})
  end

  @doc "The assignment row, or nil."
  @spec assignment(base_dir(), String.t()) :: map() | nil
  def assignment(base_dir, id) do
    base_dir
    |> query("SELECT id, state, holderKey FROM assignments WHERE id = #{quote_string(id)}")
    |> List.first()
  end

  @doc "The identified human source and its persisted batch/carrier provenance."
  @spec human_post_delivery_rows(base_dir(), String.t(), String.t()) :: [map()]
  def human_post_delivery_rows(base_dir, session_key, client_message_id) do
    query(base_dir, """
    SELECT m.id AS messageId, m.seq AS messageSeq, m.deviceId AS deviceId,
           m.clientMessageId AS clientMessageId, m.timestamp AS timestamp,
           source.wakeId AS sourceWakeId,
           source.deliveredTurnSeq AS sourceTurnSeq,
           member.memberId AS memberId,
           member.publicationSeq AS publicationSeq,
           member.state AS memberState,
           batch.deliveryWakeId AS deliveryWakeId,
           batch.state AS batchState,
           carrier.wakeId AS carrierWakeId,
           turn.seq AS carrierTurnSeq,
           turn.status AS carrierStatus,
           carrier_message.id AS carrierMessageId
    FROM messages m
    LEFT JOIN wakes source
      ON source.sessionKey=m.sessionKey AND source.consumer='prompt' AND source.digest=0
     AND json_extract(source.sourceClientIdentity,'$.deviceId')=m.deviceId
     AND json_extract(source.sourceClientIdentity,'$.clientMessageId')=m.clientMessageId
    LEFT JOIN notice_batch_members member ON member.sourceWakeId=source.wakeId
    LEFT JOIN notice_batches batch ON batch.batchId=member.batchId
    LEFT JOIN wakes carrier ON carrier.wakeId=batch.deliveryWakeId
    LEFT JOIN turns turn ON turn.wakeId=batch.deliveryWakeId
    LEFT JOIN messages carrier_message ON carrier_message.id=turn.messageId
    WHERE m.sessionKey=#{quote_string(session_key)}
      AND m.clientMessageId=#{quote_string(client_message_id)}
      AND m.role='user'
    ORDER BY member.publicationSeq, turn.seq
    """)
  end

  @doc "Device rows — J0's `allowlisted` device check."
  @spec devices(base_dir()) :: [map()]
  def devices(base_dir) do
    query(base_dir, "SELECT deviceId, userId, status, claimedName FROM devices ORDER BY rowid")
  end

  @doc "User rows — J0's admin-bootstrap check."
  @spec users(base_dir()) :: [map()]
  def users(base_dir) do
    query(base_dir, "SELECT userId, isAdmin FROM users ORDER BY rowid")
  end

  @doc "The session's latest harness pointer — J7 reads its `reason` (loaded vs fallback)."
  @spec harness_pointer(base_dir(), String.t()) :: map() | nil
  def harness_pointer(base_dir, session_key) do
    base_dir
    |> query("""
    SELECT reason, harnessSessionId, harness, machine
    FROM harness_pointers WHERE sessionKey = #{quote_string(session_key)}
    ORDER BY id DESC LIMIT 1
    """)
    |> List.first()
  end

  @doc "The turn row a wake-delivered message produced, by that message's id."
  @spec turn_for_wake(base_dir(), String.t()) :: map() | nil
  def turn_for_wake(base_dir, message_id) do
    base_dir
    |> query("""
    SELECT seq, status, wakeId, origin, error
    FROM turns WHERE messageId = #{quote_string(message_id)}
    """)
    |> List.first()
  end

  @doc """
  The turn row a specific wake produced, by wakeId — the only correlation that
  cannot stitch one wake's delivery to another's evidence.
  """
  @spec turn_by_wake_id(base_dir(), String.t()) :: map() | nil
  def turn_by_wake_id(base_dir, wake_id) do
    direct =
      base_dir
      |> query("""
      SELECT seq, status, wakeId, messageId, origin, error
      FROM turns WHERE wakeId = #{quote_string(wake_id)}
      """)
      |> List.first()

    direct || carrier_turn(base_dir, wake_id)
  end

  # Under notice batching a wake can be delivered inside a batch whose turn
  # carries the batch's own wakeId. The wake's row records the turn that
  # delivered it (`deliveredTurnSeq`); that turn is returned with
  # `deliveredWakeId` set to the dispatched id. Gateways older than that
  # column never batch, so they have no carrier turn to find.
  defp carrier_turn(base_dir, wake_id) do
    recorded? =
      query(
        base_dir,
        "SELECT 1 AS present FROM pragma_table_info('wakes') WHERE name = 'deliveredTurnSeq'"
      ) != []

    if recorded? do
      base_dir
      |> query("""
      SELECT t.seq, t.status, t.wakeId, t.messageId, t.origin, t.error, w.wakeId AS deliveredWakeId
      FROM wakes w JOIN turns t ON t.seq = w.deliveredTurnSeq
      WHERE w.wakeId = #{quote_string(wake_id)}
      """)
      |> List.first()
    end
  end

  @doc """
  Waits for a wake's turn row to appear and reach a terminal status, returning
  the row (or the last seen shape) so a failure can name what it was doing.
  """
  @spec await_wake_turn(base_dir(), String.t(), timeout()) :: map() | nil
  def await_wake_turn(base_dir, wake_id, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_wake_turn(base_dir, wake_id, deadline, nil)
  end

  defp poll_wake_turn(base_dir, wake_id, deadline, last) do
    row = turn_by_wake_id(base_dir, wake_id)

    cond do
      is_map(row) and row["status"] in ~w(delivered canceled failed failed_unknown) ->
        row

      System.monotonic_time(:millisecond) >= deadline ->
        row || last

      true ->
        Process.sleep(200)
        poll_wake_turn(base_dir, wake_id, deadline, row || last)
    end
  end

  @doc "Wake rows still pending — J8 asserts a scheduled wake is visible before it fires."
  @spec pending_wakes(base_dir()) :: [map()]
  def pending_wakes(base_dir) do
    query(
      base_dir,
      "SELECT wakeId, sessionKey, state, dueAt, prompt FROM wakes WHERE state = 'pending' ORDER BY dueAt"
    )
  end

  @doc """
  The org's CLI bearer token from `<base_dir>/gateway.json` — the credential
  `tb` itself uses, so the driver's wake goes through the same facade an
  operator would.
  """
  @spec cli_token(base_dir()) :: {:ok, String.t()} | {:error, term()}
  def cli_token(base_dir) do
    path = Path.join(base_dir, "gateway.json")

    with {:ok, bytes} <- File.read(path),
         {:ok, %{"cliToken" => token}} when is_binary(token) <- JSON.decode(bytes) do
      {:ok, token}
    else
      {:error, reason} -> {:error, {:no_cli_token, path, reason}}
      other -> {:error, {:no_cli_token, path, other}}
    end
  end

  @doc """
  Samples the running set on an interval while `task` runs, returning
  `{task_result, samples}` where each sample is a map of session key => number
  of turns running for it AT THAT INSTANT.

  Per-sample observations, not per-session maxima. A maximum per session, merged
  across different samples, cannot distinguish "both lanes ran at once" from
  "one ran, finished, then the other ran" — it would report sequential execution
  as concurrency, the one thing J5 exists to disprove. Counts rather than sets
  because J4 asks a different question of the same samples: never more than one
  turn running for ONE session.
  """
  @spec sample_while(base_dir(), non_neg_integer(), (-> result)) ::
          {result, [%{String.t() => non_neg_integer()}]}
        when result: term()
  def sample_while(base_dir, interval_ms, task) do
    owner = self()
    ref = make_ref()

    sampler =
      spawn_link(fn ->
        send(owner, {ref, sample_loop(base_dir, interval_ms, [], owner)})
      end)

    result =
      try do
        task.()
      after
        send(sampler, {:stop, self()})
      end

    samples =
      receive do
        {^ref, samples} -> samples
      after
        interval_ms * 4 + 1_000 -> []
      end

    {result, samples}
  end

  @doc """
  True when SOME SINGLE sample caught every one of `session_keys` running at
  the same instant — the simultaneous-lane witness J5 asserts.
  """
  @spec simultaneous?([%{String.t() => non_neg_integer()}], [String.t()]) :: boolean()
  def simultaneous?(samples, session_keys) do
    Enum.any?(samples, fn sample ->
      Enum.all?(session_keys, &(Map.get(sample, &1, 0) > 0))
    end)
  end

  @doc "The largest number of DISTINCT sessions seen running in any one sample."
  @spec widest_sample([%{String.t() => non_neg_integer()}]) :: non_neg_integer()
  def widest_sample(samples), do: samples |> Enum.map(&map_size/1) |> Enum.max(fn -> 0 end)

  @doc """
  The most turns seen running for ONE session in any single sample — J4's
  strict-order witness ("never more than one `running` for the session").
  """
  @spec busiest_lane([%{String.t() => non_neg_integer()}], String.t()) :: non_neg_integer()
  def busiest_lane(samples, session_key) do
    samples |> Enum.map(&Map.get(&1, session_key, 0)) |> Enum.max(fn -> 0 end)
  end

  @doc """
  Whether two turn rows overlapped in wall-clock time, from their own
  `startedAt`/`endedAt` — deterministic simultaneous evidence that does not
  depend on catching them with a sampler.

  Two corrections a probe caught in the first version:

  - Boundaries are STRICT. One turn ending on the same millisecond another
    begins is a hand-off, not an overlap, and millisecond resolution makes that
    a real outcome rather than a curiosity.
  - A row with no `endedAt` is STILL RUNNING, so its interval extends to now,
    not to its own start. Collapsing it to a point meant an in-flight turn
    could never be seen overlapping anything.
  """
  @spec turns_overlapped?(map() | nil, map() | nil) :: boolean()
  def turns_overlapped?(a, b) do
    with {:ok, a_start, a_end} <- interval(a),
         {:ok, b_start, b_end} <- interval(b) do
      a_start < b_end and b_start < a_end
    else
      _ -> false
    end
  end

  defp interval(%{"startedAt" => start} = row) when is_integer(start) do
    case row["endedAt"] do
      finish when is_integer(finish) -> {:ok, start, finish}
      _ -> {:ok, start, System.system_time(:millisecond)}
    end
  end

  defp interval(_), do: :error

  defp sample_loop(base_dir, interval_ms, samples, owner) do
    sample = running_by_session(base_dir)

    receive do
      {:stop, ^owner} -> Enum.reverse([running_by_session(base_dir), sample | samples])
    after
      interval_ms -> sample_loop(base_dir, interval_ms, [sample | samples], owner)
    end
  end

  defp quote_string(value), do: "'" <> String.replace(value, "'", "''") <> "'"
end
