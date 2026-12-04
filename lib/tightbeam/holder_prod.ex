defmodule Tightbeam.HolderProd do
  @moduledoc false

  alias Tightbeam.{DB, HolderProdConfig, Wakes}
  alias Tightbeam.DB.Txn

  @hour_ms 60 * 60 * 1_000
  @sweep_limit 16
  @marker "assignment-holder-prod-v1:"
  @prod_wake "origin='process:tightbeam' AND substr(obligationRef,1,#{byte_size(@marker)})='#{@marker}'"
  @joined_prod_wake "w.origin='process:tightbeam' AND substr(w.obligationRef,1,#{byte_size(@marker)})='#{@marker}'"
  @pending_prod "state='pending' AND deliveredTurnSeq IS NULL AND #{@prod_wake}"

  @wake_time "MAX(createdAt, COALESCE(firedAt,0), COALESCE(canceledAt,0))"
  @work_item_only_wait """
  (waitMode IS 'dependency' AND assignmentId IS NULL
    AND work_item_id IS NOT NULL AND obligationRef IS work_item_id)
  """
  @pending_prompt "state='pending' AND consumer='prompt' AND digest=0"
  @quiet_wake """
  state IN ('fired','canceled') AND consumer='prompt' AND digest=0
    AND NOT #{@work_item_only_wait}
    AND NOT (origin='process:tightbeam'
      AND COALESCE(substr(obligationRef,1,#{byte_size(@marker)})='#{@marker}',0))
    AND (creatorSessionKey=sessionKey OR (assignmentId IS NOT NULL AND (
      deliveredTurnSeq IS NOT NULL OR firedAt IS NOT NULL OR
      (canceledAt>=dueAt AND waitMode IS NULL AND conditionKind IS NULL)
    )))
  """

  @ordinary_turn """
  (NOT EXISTS (
    SELECT 1 FROM wakes p WHERE p.deliveredTurnSeq=t.seq AND p.digest=0
      AND p.origin='process:tightbeam' AND substr(p.obligationRef,1,length(?2))=?2
  ) OR EXISTS (
    SELECT 1 FROM wakes w WHERE w.deliveredTurnSeq=t.seq AND w.digest=0
      AND NOT (w.origin='process:tightbeam'
        AND COALESCE(substr(w.obligationRef,1,length(?2))=?2,0))
  ))
  """

  # Custody is distinct from assignment creation and reopening. Remember the
  # current term even if custody later returns to a previous holder.
  def ensure_schema(db) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        Txn.exec(txn, """
        CREATE TABLE IF NOT EXISTS assignment_holder_prod_custody (
          assignmentId TEXT PRIMARY KEY REFERENCES assignments(id),
          changedAt INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS holder_prod_open_assignments
          ON assignments(state) WHERE state='open';
        CREATE INDEX IF NOT EXISTS holder_prod_settled_block
          ON assignment_cannot_proceed(assignmentId, settledAt DESC) WHERE settledAt IS NOT NULL;
        CREATE INDEX IF NOT EXISTS holder_prod_turn_end
          ON turns(sessionKey, endedAt DESC) WHERE endedAt IS NOT NULL;
        CREATE INDEX IF NOT EXISTS holder_prod_legacy_turn_end
          ON turns(assignmentId, sessionKey, endedAt DESC)
          WHERE startedAt IS NULL AND endedAt IS NOT NULL;
        CREATE TABLE IF NOT EXISTS assignment_holder_prod_attempts (
          id INTEGER PRIMARY KEY,
          episodeId TEXT NOT NULL,
          assignmentId TEXT NOT NULL,
          holderKey TEXT NOT NULL,
          repeatNumber INTEGER NOT NULL,
          admittedAt INTEGER NOT NULL,
          wakeId TEXT UNIQUE
        );
        CREATE INDEX IF NOT EXISTS holder_prod_attempt_episode
          ON assignment_holder_prod_attempts(episodeId, id DESC);
        CREATE INDEX IF NOT EXISTS holder_prod_attempt_report_recency
          ON assignment_holder_prod_attempts(admittedAt) WHERE wakeId IS NULL;
        CREATE INDEX IF NOT EXISTS holder_prod_wake_delivery
          ON wakes(firedAt) WHERE deliveredTurnSeq IS NOT NULL
            AND #{@prod_wake};
        CREATE INDEX IF NOT EXISTS holder_prod_pending
          ON wakes(sessionKey) WHERE #{@pending_prod};
        CREATE INDEX IF NOT EXISTS holder_prod_own_wake
          ON wakes(assignmentId, creatorSessionKey, createdAt DESC, wakeId)
          WHERE assignmentId IS NOT NULL AND creatorSessionKey IS NOT NULL;
        CREATE INDEX IF NOT EXISTS holder_prod_quiet_wake
          ON wakes(sessionKey, assignmentId, #{@wake_time} DESC) WHERE #{@quiet_wake};
        CREATE INDEX IF NOT EXISTS holder_prod_pending_wake
          ON wakes(sessionKey, assignmentId) WHERE #{@pending_prompt};
        CREATE TABLE IF NOT EXISTS holder_prod_scan_metrics (
          id INTEGER PRIMARY KEY,
          scannedAt INTEGER NOT NULL,
          mode TEXT NOT NULL,
          readerUs INTEGER NOT NULL,
          writerUs INTEGER NOT NULL,
          planned INTEGER NOT NULL,
          admitted INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS holder_prod_scan_time ON holder_prod_scan_metrics(scannedAt);
        """)
      end)

    :ok
  end

  @bundle_migration "holder-prod-bundle/v1"
  @bundle_statements [
    """
    CREATE TABLE holder_prod_bundle_members (
      id INTEGER PRIMARY KEY,
      attemptId INTEGER NOT NULL REFERENCES assignment_holder_prod_attempts(id),
      episodeId TEXT NOT NULL,
      assignmentId TEXT NOT NULL,
      repeatNumber INTEGER NOT NULL
    )
    """,
    "CREATE INDEX holder_prod_bundle_attempt ON holder_prod_bundle_members(attemptId)",
    "CREATE INDEX holder_prod_bundle_episode ON holder_prod_bundle_members(episodeId, id DESC)",
    """
    CREATE VIEW holder_prod_attempt_history AS
      SELECT id,episodeId,assignmentId,holderKey,repeatNumber,admittedAt,wakeId
      FROM assignment_holder_prod_attempts
      UNION ALL
      SELECT -m.id,m.episodeId,m.assignmentId,a.holderKey,m.repeatNumber,a.admittedAt,a.wakeId
      FROM holder_prod_bundle_members m
      JOIN assignment_holder_prod_attempts a ON a.id=m.attemptId
    """
  ]

  @doc false
  def bundle_storage_statements, do: @bundle_statements

  @doc false
  def install_bundle_storage_v1(db) do
    case DB.transaction(db, fn txn ->
           if Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                @bundle_migration
              ]) == [] do
             Enum.each(@bundle_statements, &Txn.exec(txn, &1))

             Txn.q(
               txn,
               """
               INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal)
               VALUES(?1,?2,0,'release_upgrade','process:tightbeam')
               """,
               [@bundle_migration, System.system_time(:millisecond)]
             )
           end

           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  def custody_changed_in_txn(txn, assignment_ids, at) do
    Enum.each(assignment_ids, fn id ->
      Txn.q(
        txn,
        """
        INSERT INTO assignment_holder_prod_custody(assignmentId, changedAt) VALUES (?1, ?2)
        ON CONFLICT(assignmentId) DO UPDATE SET changedAt=excluded.changedAt
        """,
        [id, at]
      )

      cancel_pending_in_txn(txn, id)
    end)

    :ok
  end

  def own_notice?(%{origin: "process:tightbeam", obligation_ref: @marker <> _}), do: true
  def own_notice?(_wake), do: false

  def cancel_pending_in_txn(txn, assignment_id) do
    for [id] <-
          Txn.q(
            txn,
            """
            SELECT w.wakeId FROM wakes w JOIN holder_prod_attempt_history n ON n.wakeId=w.wakeId
            WHERE n.assignmentId=?1 AND state='pending' AND deliveredTurnSeq IS NULL
              AND origin='process:tightbeam' AND substr(obligationRef,1,length(?2))=?2
            """,
            [assignment_id, @marker]
          ) do
      cancel_in_txn(txn, id)
    end

    :ok
  end

  def prepare_in_txn(txn, wake, at) do
    if own_notice?(wake) do
      if current_source?(txn, wake, at) do
        true
      else
        cancel_in_txn(txn, wake.wake_id)
        false
      end
    else
      true
    end
  end

  defp current_source?(txn, wake, at) do
    settings = HolderProdConfig.scheduler_settings(txn)

    members =
      Txn.q(
        txn,
        "SELECT assignmentId,episodeId FROM holder_prod_attempt_history WHERE wakeId=?1",
        [
          wake.wake_id
        ]
      )

    settings.mode == "sending" and delivered_in_hour(txn, at) < settings.cap and
      members != [] and
      Enum.all?(members, fn [assignment_id, expected_episode] ->
        case candidates(txn, assignment_id, at, false) do
          [%{holder: holder, episode: ^expected_episode, wake: id, possible: true} = candidate]
          when holder == wake.session_key and id == wake.wake_id ->
            [[last_sent]] =
              Txn.q(
                txn,
                """
                SELECT MAX(w.firedAt) FROM holder_prod_attempt_history n
                JOIN wakes w ON w.wakeId=n.wakeId
                WHERE n.episodeId=?1 AND w.deliveredTurnSeq IS NOT NULL
                """,
                [expected_episode]
              )

            quiet_until(candidate.since, last_sent, settings) <= at

          _ ->
            false
        end
      end)
  end

  defp cancel_in_txn(txn, wake_id) do
    unless Wakes.cancel_in_txn(txn, %{
             wake_id: wake_id,
             requester: %{kind: "process", id: "tightbeam:rail-remedy"},
             reason_kind: "superseded",
             causal_source: %{kind: "wake", id: wake_id},
             outcome: %{kind: "no_replacement"}
           }) do
      raise DB.Error, message: "holder prod supersession did not commit: #{wake_id}"
    end
  end

  # Ordinary holder activity and the end of a real path start the quiet
  # interval. A turn carrying only holder prods cannot rearm any quiet
  # assignment. Mixed batches still count as ordinary holder activity.
  # An ordered seek gives the exact latest timestamp even for an old custody
  # term. Unassigned wakes and ordinary started turns belong to the holder.
  # Linked wakes and legacy turns without a start affect only their assignment.
  # Pending wake summaries can ignore the current prod while still detecting
  # any other qualifying wake.
  @candidates """
  WITH assignment_starts AS MATERIALIZED (
    SELECT a.id, a.subject, a.holderKey, a.workItemId, s.ownerUserId, s.harness, s.host,
           MAX(a.openedAt, COALESCE(c.changedAt, 0)) AS custodySince,
           MAX(a.openedAt, COALESCE(c.changedAt, 0),
             COALESCE(iw.releasedAt, 0),
             COALESCE((SELECT MAX(r.ts) FROM assignment_reopenings r WHERE r.assignmentId=a.id), 0),
             COALESCE((SELECT MAX(p.ts) FROM attests p
                       WHERE p.assignmentId=a.id AND p.bySession=a.holderKey), 0),
             COALESCE((SELECT MAX(p.createdAt) FROM artifacts p
                       WHERE p.producedByAssignmentId=a.id AND p.createdBySession=a.holderKey), 0),
             COALESCE((SELECT MAX(p.raisedAt) FROM decision_requests p
                       WHERE p.assignmentId=a.id AND p.raiserSessionKey=a.holderKey), 0)
           ) AS activitySince
    FROM assignments a
    JOIN sessions s ON s.sessionKey=a.holderKey AND s.state='active'
    LEFT JOIN assignment_holder_prod_custody c ON c.assignmentId=a.id
    LEFT JOIN work_item_wait_handoff_cards hc ON hc.assignmentId=a.id AND ?5=1
    LEFT JOIN work_item_waits iw ON iw.workItemId=hc.workItemId
    WHERE a.state='open' AND (iw.wakeId IS NULL OR iw.releasedAt IS NOT NULL)
      /* assignment_filter */
  ), own_starts AS MATERIALIZED (
    SELECT a.*,
           COALESCE((SELECT w.createdAt FROM wakes w INDEXED BY holder_prod_own_wake
                     WHERE w.assignmentId=a.id AND w.creatorSessionKey=a.holderKey
                       AND w.createdAt>a.activitySince
                       AND NOT EXISTS(SELECT 1 FROM wake_activity_exclusions x WHERE x.wakeId=w.wakeId)
                     ORDER BY w.createdAt DESC LIMIT 1), a.activitySince) AS ownSince
    FROM assignment_starts a
  ), holders AS MATERIALIZED (
    SELECT holderKey, MIN(ownSince) AS activitySince FROM own_starts GROUP BY holderKey
  ), holder_wakes AS MATERIALIZED (
    SELECT h.holderKey,
           (SELECT #{@wake_time} FROM wakes INDEXED BY holder_prod_quiet_wake
            WHERE sessionKey=h.holderKey AND assignmentId IS NULL AND #{@quiet_wake}
              AND #{@wake_time}>h.activitySince
            ORDER BY #{@wake_time} DESC LIMIT 1) AS wakeSince,
           (SELECT t.endedAt FROM turns t
            WHERE t.sessionKey=h.holderKey AND t.startedAt IS NOT NULL
              AND t.endedAt>h.activitySince AND #{@ordinary_turn}
            ORDER BY t.endedAt DESC LIMIT 1) AS turnSince
    FROM holders h
  ), pending_wakes AS MATERIALIZED (
    SELECT w.sessionKey, w.assignmentId, COUNT(*) AS count, MIN(w.wakeId) AS wakeId
    FROM holders h CROSS JOIN wakes w INDEXED BY holder_prod_pending_wake
    WHERE w.sessionKey=h.holderKey AND #{@pending_prompt} /* pending_assignment_filter */
      AND (w.assignmentId IS NOT NULL OR w.work_item_id IS NULL)
      AND (w.creatorSessionKey=h.holderKey OR
           (w.assignmentId IS NOT NULL AND
             (w.firedAt IS NOT NULL OR w.recognitionAt IS NOT NULL OR
              (w.waitMode IS NULL AND w.conditionKind IS NULL AND w.dueAt<=?3))))
    GROUP BY w.sessionKey, w.assignmentId
  ), quiet_starts AS MATERIALIZED (
    SELECT a.*,
           MAX(a.ownSince,
             COALESCE((SELECT MAX(cp.settledAt) FROM assignment_cannot_proceed cp
                       JOIN attests p ON p.id=cp.attestId
                       WHERE cp.assignmentId=a.id AND cp.settledAt IS NOT NULL
                         AND p.bySession=a.holderKey), 0),
             COALESCE(h.turnSince, 0),
             COALESCE((SELECT t.endedAt FROM turns t
                       WHERE t.assignmentId=a.id AND t.sessionKey=a.holderKey
                         AND t.startedAt IS NULL AND t.endedAt>a.ownSince AND #{@ordinary_turn}
                       ORDER BY t.endedAt DESC LIMIT 1), 0),
             COALESCE(h.wakeSince, 0),
             COALESCE((SELECT #{@wake_time} FROM wakes INDEXED BY holder_prod_quiet_wake
                       WHERE sessionKey=a.holderKey AND assignmentId=a.id AND #{@quiet_wake}
                         AND #{@wake_time}>a.ownSince
                       ORDER BY #{@wake_time} DESC LIMIT 1), 0)
           ) AS quietSince
    FROM own_starts a
    JOIN holder_wakes h ON h.holderKey=a.holderKey
  ), episodes AS (
    SELECT quiet_starts.*, ?2 || id || ':' || holderKey || ':' || quietSince AS episodeId
    FROM quiet_starts
  )
  SELECT e.id, e.subject, e.holderKey, e.workItemId, e.ownerUserId, e.quietSince, e.episodeId,
         p.wakeId, p.state, last.repeatNumber,
         CASE WHEN last.wakeId IS NULL THEN last.admittedAt
              WHEN p.deliveredTurnSeq IS NOT NULL THEN p.firedAt END AS lastSentAt,
         NOT EXISTS (
           SELECT 1 FROM turns t INDEXED BY turns_pending
           WHERE t.sessionKey=e.holderKey
             AND t.status IN ('queued','running')
             AND (t.status='running' OR (t.status='queued' AND (
               (t.assignmentId=e.id AND t.seq IS NOT p.deliveredTurnSeq) OR EXISTS (
               SELECT 1 FROM wakes w WHERE w.deliveredTurnSeq=t.seq AND w.assignmentId=e.id
                 AND w.digest=0
                 AND w.wakeId IS NOT p.wakeId
             ))))
         )
         AND NOT EXISTS (
           SELECT 1 FROM assignment_cannot_proceed cp JOIN attests p ON p.id=cp.attestId
           WHERE cp.assignmentId=e.id AND cp.state='standing' AND p.bySession=e.holderKey
         )
         AND COALESCE(holder_pending.count, 0)=0
         AND NOT EXISTS (
           SELECT 1 FROM wakes w
           WHERE w.sessionKey=e.holderKey AND w.creatorSessionKey=e.holderKey
             AND w.assignmentId IS NULL AND w.work_item_id=e.workItemId
             AND #{@pending_prompt}
         )
         AND (assignment_pending.count IS NULL OR
           (assignment_pending.count=1 AND assignment_pending.wakeId IS p.wakeId))
         AND NOT EXISTS (
           SELECT 1 FROM decision_requests d WHERE d.assignmentId=e.id AND d.status='open'
         )
         AND NOT EXISTS (
           SELECT 1 FROM harness_park_fences f WHERE f.adapterKey=e.harness || ':shared@' || e.host
         )
         AND NOT EXISTS (
           SELECT 1 FROM harness_processes hp
           WHERE hp.adapterKey=e.harness || ':shared@' || e.host AND hp.resolvedAt IS NULL
             AND hp.state IN ('park_requested','kill_failed')
         )
         AND COALESCE((
           SELECT t.status IN ('failed','failed_unknown') AND t.endedAt>=e.ownSince
           FROM turns t
           WHERE t.sessionKey=e.holderKey AND t.endedAt>=e.custodySince
             AND (t.assignmentId=e.id OR EXISTS (
               SELECT 1 FROM wakes w WHERE w.deliveredTurnSeq=t.seq AND w.assignmentId=e.id AND w.digest=0
             ))
           ORDER BY t.endedAt DESC,t.seq DESC LIMIT 1
         ),0)=0 AS possible
  FROM episodes e
  LEFT JOIN pending_wakes holder_pending
    ON holder_pending.sessionKey=e.holderKey AND holder_pending.assignmentId IS NULL

  LEFT JOIN pending_wakes assignment_pending
    ON assignment_pending.sessionKey=e.holderKey AND assignment_pending.assignmentId=e.id
  LEFT JOIN holder_prod_attempt_history last ON last.id=(
    SELECT n.id FROM holder_prod_attempt_history n
    LEFT JOIN wakes w ON w.wakeId=n.wakeId
    WHERE n.episodeId=e.episodeId AND (
      (?4=1 AND n.wakeId IS NULL) OR
      (?4=0 AND (w.state='pending' OR w.deliveredTurnSeq IS NOT NULL))
    )
    ORDER BY n.admittedAt DESC, ABS(n.id) DESC LIMIT 1
  )
  LEFT JOIN wakes p ON p.wakeId=last.wakeId
  """

  @doc false
  def sweep(db, at) do
    {reader_us, result} = :timer.tc(fn -> DB.read_transaction(db, &plan(&1, at)) end)

    case result do
      {:ok, {%{mode: "off"}, []}} ->
        {:ok, {"off", 0}}

      {:ok, {settings, selected}} ->
        DB.transaction(db, fn txn ->
          {writer_us, {mode, count}} =
            :timer.tc(fn -> commit(txn, at, settings, selected) end)

          record_scan(txn, at, mode, reader_us, writer_us, length(selected), count)
          {mode, count}
        end)

      {:error, _error} = error ->
        error
    end
  end

  defp record_scan(txn, at, mode, reader_us, writer_us, planned, admitted) do
    Txn.q(
      txn,
      """
      INSERT INTO holder_prod_scan_metrics(scannedAt, mode, readerUs, writerUs, planned, admitted)
      VALUES (?1,?2,?3,?4,?5,?6)
      """,
      [at, mode, reader_us, writer_us, planned, admitted]
    )

    Txn.q(txn, "DELETE FROM holder_prod_scan_metrics WHERE scannedAt < ?1", [
      at - 7 * 24 * @hour_ms
    ])
  end

  # The global candidate scan runs on a read snapshot. Only the selected
  # assignments are rechecked on the writer, with the live settings and
  # remaining budget from the same transaction as the admissions.
  defp plan(txn, at) do
    settings = HolderProdConfig.scheduler_settings(txn)
    slots = slots(txn, at, settings)

    selected =
      if slots > 0 do
        report_only = settings.mode == "report-only"
        pending = if report_only, do: MapSet.new(), else: pending_holders(txn)

        txn
        |> candidates(nil, at, report_only)
        |> Enum.filter(fn candidate ->
          due?(candidate, settings, at) and not MapSet.member?(pending, candidate.holder)
        end)
        |> Enum.sort_by(&{&1.repeat || -1, &1.since, &1.id})
        |> Enum.group_by(& &1.holder)
        |> Map.values()
        |> Enum.sort_by(fn [first | _] -> {first.repeat || -1, first.since, first.id} end)
        |> Enum.take(slots)
      else
        []
      end

    {settings, selected}
  end

  defp commit(_txn, _at, settings, []), do: {settings.mode, 0}

  defp commit(txn, at, planned_settings, selected) do
    settings = HolderProdConfig.scheduler_settings(txn)
    report_only = settings.mode == "report-only"

    count =
      if settings == planned_settings do
        selected
        |> Enum.take(slots(txn, at, settings))
        |> Enum.count(fn group ->
          eligible =
            Enum.flat_map(group, fn %{id: id, holder: holder, episode: episode} ->
              case candidates(txn, id, at, report_only) do
                [%{holder: ^holder, episode: ^episode} = candidate] ->
                  if due?(candidate, settings, at), do: [candidate], else: []

                _ ->
                  []
              end
            end)

          case eligible do
            [first | _] ->
              if report_only or not pending_holder?(txn, first.holder) do
                admit_in_txn(txn, eligible, at, settings)
                true
              else
                false
              end

            [] ->
              false
          end
        end)
      else
        0
      end

    # Keep the timer decision with the read pass. A concurrently committed
    # settings change independently queues another pass after commit.
    {settings.mode, count}
  end

  defp due?(candidate, settings, at) do
    candidate.possible and candidate.state != "pending" and
      quiet_until(candidate.since, candidate.sent_at, settings) <= at
  end

  defp quiet_until(since, last_sent, settings),
    do: max(since, last_sent || 0) + settings.quiet_minutes * 60_000

  defp pending_holders(txn) do
    txn
    |> Txn.q("""
    SELECT sessionKey FROM wakes INDEXED BY holder_prod_pending WHERE #{@pending_prod}
    UNION
    SELECT t.sessionKey FROM turns t INDEXED BY turns_pending
    CROSS JOIN wakes w INDEXED BY wakes_delivered_turn ON w.deliveredTurnSeq=t.seq
    WHERE t.status='queued' AND t.status IN ('queued','running') AND #{@joined_prod_wake}
    """)
    |> MapSet.new(&hd/1)
  end

  defp pending_holder?(txn, holder) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM wakes INDEXED BY holder_prod_pending
      WHERE sessionKey=?1 AND #{@pending_prod}
      UNION ALL
      SELECT 1 FROM turns t INDEXED BY turns_pending
      CROSS JOIN wakes w INDEXED BY wakes_delivered_turn ON w.deliveredTurnSeq=t.seq
      WHERE t.status='queued' AND t.status IN ('queued','running')
        AND t.sessionKey=?1 AND #{@joined_prod_wake}
      LIMIT 1
      """,
      [holder]
    ) != []
  end

  defp slots(_txn, _at, %{mode: "off"}), do: 0

  defp slots(txn, at, settings) do
    used =
      if settings.mode == "report-only" do
        [[n]] =
          Txn.q(
            txn,
            """
            SELECT COUNT(*) FROM assignment_holder_prod_attempts
            WHERE wakeId IS NULL AND admittedAt>?1
            """,
            [at - @hour_ms]
          )

        n
      else
        [[reserved]] =
          Txn.q(txn, """
          SELECT COUNT(*) FROM wakes INDEXED BY holder_prod_pending WHERE #{@pending_prod}
          """)

        reserved + delivered_in_hour(txn, at)
      end

    max(0, min(settings.cap - used, @sweep_limit))
  end

  # The rolling hour uses actual delivery time, so delayed reservations
  # cannot burst past the cap. Report-only uses a separate simulated budget.
  defp delivered_in_hour(txn, at) do
    [[count]] =
      Txn.q(
        txn,
        """
        SELECT COUNT(*) FROM wakes INDEXED BY holder_prod_wake_delivery
        WHERE firedAt>?1 AND deliveredTurnSeq IS NOT NULL AND #{@prod_wake}
        """,
        [at - @hour_ms]
      )

    count
  end

  defp admit_in_txn(txn, [candidate | members] = group, at, settings) do
    repeat = (candidate.repeat || -1) + 1

    wake_id =
      if settings.mode == "report-only" do
        Tightbeam.EventLog.lifecycle_in_txn(
          txn,
          "holder_prod_would_send",
          candidate.id,
          JSON.encode!(%{
            episodeId: candidate.episode,
            repeatNumber: repeat,
            at: at
          })
        )

        nil
      else
        wake =
          Wakes.schedule_in_txn(txn, %{
            session_key: candidate.holder,
            origin: "process:tightbeam",
            owner_user_id: candidate.owner,
            assignment_id: candidate.id,
            work_item_id: candidate.item,
            activity_assignment_id: nil,
            due_at: at,
            class: "fyi",
            obligation_ref: candidate.episode,
            prompt: prod_prompt(group, settings)
          })

        wake.wake_id
      end

    Txn.q(
      txn,
      """
      INSERT INTO assignment_holder_prod_attempts(episodeId, assignmentId, holderKey, repeatNumber, admittedAt, wakeId)
      VALUES (?1,?2,?3,?4,?5,?6)
      """,
      [candidate.episode, candidate.id, candidate.holder, repeat, at, wake_id]
    )

    [[attempt_id]] = Txn.q(txn, "SELECT last_insert_rowid()")

    for member <- members do
      Txn.q(
        txn,
        """
        INSERT INTO holder_prod_bundle_members(attemptId,episodeId,assignmentId,repeatNumber)
        VALUES (?1,?2,?3,?4)
        """,
        [attempt_id, member.episode, member.id, (member.repeat || -1) + 1]
      )
    end
  end

  defp prod_prompt(group, settings) do
    header = """
    Your assignments below have been quiet for at least #{settings.quiet_minutes} minutes.
    For each listed assignment, take the next step, record a wait naming that assignment, or raise a block with your opener.
    A wait that already fired must be re-armed if you are still waiting. Saying you are waiting without recording a wait does not count; you will be prodded again.
    Choose the matching command for each assignment and replace the placeholders:
    """

    header <>
      Enum.map_join(group, "\n", &assignment_prompt/1) <>
      """
      If all your assignments are waiting on the same thing, one holder-level wait can cover them all.
      Use a fact or timed command above without its --assignment option, for example:
      tightbeam wake --session '#{hd(group).holder}' --when-fact <kind> --when-scope <scope> --fallback-after 3h --wait-reason "All assignments waiting for <event>" --prompt "Read the event and continue the assignments"
      """
  end

  defp assignment_prompt(candidate) do
    """
    Assignment #{candidate.id}: #{candidate.title}
    Fact:
    tightbeam wake --session '#{candidate.holder}' --assignment #{candidate.id} --when-fact <kind> --when-scope <scope> --fallback-after 3h --wait-reason "Waiting for <event>" --prompt "Read the event and continue the assignment"
    Record (example: another assignment closing):
    tightbeam wake --session '#{candidate.holder}' --assignment #{candidate.id} --predicate '{"conditions":[{"fact":"assignment.state","op":"eq","value":"closed"}],"bindings":{"assignmentId":"<resolver-assignment-id>"},"resolverRef":{"kind":"assignment","id":"<resolver-assignment-id>"}}' --fallback-after 3h --wait-reason "Waiting for <resolver>" --prompt "Read the resolver result and continue the assignment"
    External event with no record to notify you:
    tightbeam wake --session '#{candidate.holder}' --assignment #{candidate.id} --after 3h --wait-reason "Waiting for <external event>" --prompt "Check the external event and continue the assignment"
    If you are stuck, raise it with your opener or run:
    tightbeam attest #{candidate.id} --kind cannot-proceed --note "<what is blocking you>"
    If you have a next step, take it. If it is done, attest completion.
    """
  end

  def evidence(db, assignment_id, holder) do
    {:ok, result} =
      DB.read_transaction(db, fn txn ->
        case candidates(txn, assignment_id, System.system_time(:millisecond), false) do
          [%{holder: ^holder, possible: true} = p] ->
            {wake_id, repeat, state} = evidence_attempt(txn, p.episode)

            %{
              holderSessionKey: holder,
              quietSince: p.since,
              episodeId: p.episode,
              wakeId: wake_id,
              repeatNumber: repeat,
              state: state
            }

          _ ->
            nil
        end
      end)

    result
  end

  # Failed or canceled attempts remain observable. Admission ignores them when
  # calculating spacing, since they never delivered a nudge.
  defp evidence_attempt(txn, episode) do
    case Txn.q(
           txn,
           """
           SELECT w.wakeId, n.repeatNumber,
                  CASE WHEN w.deliveredTurnSeq IS NOT NULL THEN 'delivered'
                       WHEN w.state='fired' THEN 'undelivered' ELSE w.state END
           FROM holder_prod_attempt_history n JOIN wakes w ON w.wakeId=n.wakeId
           WHERE n.episodeId=?1
           ORDER BY (w.state='pending') DESC, n.admittedAt DESC, ABS(n.id) DESC LIMIT 1
           """,
           [episode]
         ) do
      [[wake_id, repeat, state]] -> {wake_id, repeat, state}
      [] -> {nil, nil, "scheduled"}
    end
  end

  @single_candidate @candidates
                    |> String.replace("/* assignment_filter */", "AND a.id=?1")
                    |> String.replace(
                      "/* pending_assignment_filter */",
                      "AND (w.assignmentId=?1 OR w.assignmentId IS NULL)"
                    )

  defp candidates(txn, assignment_id, at, report_only) do
    query = if is_nil(assignment_id), do: @candidates, else: @single_candidate

    txn
    |> Txn.q(query, [
      assignment_id,
      @marker,
      at,
      if(report_only, do: 1, else: 0),
      if(Tightbeam.WorkItemWaits.enabled?(), do: 1, else: 0)
    ])
    |> Enum.map(fn [
                     id,
                     title,
                     holder,
                     item,
                     owner,
                     since,
                     episode,
                     wake,
                     state,
                     repeat,
                     sent_at,
                     possible
                   ] ->
      %{
        id: id,
        title: title,
        holder: holder,
        item: item,
        owner: owner,
        since: since,
        episode: episode,
        wake: wake,
        state: state,
        repeat: repeat,
        sent_at: sent_at,
        possible: possible == 1
      }
    end)
  end
end
