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
        CREATE INDEX IF NOT EXISTS holder_prod_turn_end
          ON turns(sessionKey, endedAt DESC) WHERE endedAt IS NOT NULL;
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
        """)
      end)

    :ok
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
            SELECT wakeId FROM wakes
            WHERE assignmentId=?1 AND state='pending' AND deliveredTurnSeq IS NULL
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
    with %{mode: "sending"} = settings <- HolderProdConfig.scheduler_settings(txn),
         [%{holder: holder, episode: episode, wake: id, since: since, possible: true}] <-
           candidates(txn, wake.assignment_id, at, false),
         true <- holder == wake.session_key and episode == wake.obligation_ref and id == wake.wake_id,
         true <- delivered_in_hour(txn, at) < settings.cap do
      last_sent =
        case Txn.q(txn, """
             SELECT w.firedAt FROM assignment_holder_prod_attempts n
             JOIN wakes w ON w.wakeId=n.wakeId
             WHERE n.episodeId=?1 AND w.deliveredTurnSeq IS NOT NULL
             ORDER BY n.id DESC LIMIT 1
             """, [episode]) do
          [[sent_at]] -> sent_at
          [] -> nil
        end

      quiet_until(since, last_sent, settings) <= at
    else
      _ -> false
    end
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
  @candidates """
  WITH own_starts AS MATERIALIZED (
    SELECT a.id, a.holderKey, a.workItemId, s.ownerUserId, s.harness, s.host,
           MAX(a.openedAt, COALESCE(c.changedAt, 0)) AS custodySince,
           MAX(a.openedAt, COALESCE(c.changedAt, 0),
             COALESCE((SELECT MAX(r.ts) FROM assignment_reopenings r WHERE r.assignmentId=a.id), 0),
             COALESCE((SELECT MAX(p.ts) FROM attests p
                       WHERE p.assignmentId=a.id AND p.bySession=a.holderKey), 0),
             COALESCE((SELECT MAX(p.createdAt) FROM artifacts p
                       WHERE p.producedByAssignmentId=a.id AND p.createdBySession=a.holderKey), 0),
             COALESCE((SELECT MAX(p.raisedAt) FROM decision_requests p
                       WHERE p.assignmentId=a.id AND p.raiserSessionKey=a.holderKey), 0),
             COALESCE((SELECT MAX(w.createdAt) FROM wakes w
                       WHERE w.assignmentId=a.id AND w.creatorSessionKey=a.holderKey
                         AND NOT EXISTS(SELECT 1 FROM wake_activity_exclusions x WHERE x.wakeId=w.wakeId)), 0)
           ) AS ownSince
    FROM assignments a
    JOIN sessions s ON s.sessionKey=a.holderKey AND s.state='active'
    LEFT JOIN assignment_holder_prod_custody c ON c.assignmentId=a.id
    WHERE a.state='open' /* assignment_filter */
  ), quiet_starts AS MATERIALIZED (
    SELECT a.*,
           MAX(a.ownSince,
             COALESCE((SELECT MAX(cp.settledAt) FROM assignment_cannot_proceed cp
                       JOIN attests p ON p.id=cp.attestId
                       WHERE cp.assignmentId=a.id AND p.bySession=a.holderKey), 0),
             COALESCE((SELECT t.endedAt FROM turns t
                       WHERE t.sessionKey=a.holderKey AND t.endedAt IS NOT NULL
                         AND (t.startedAt IS NOT NULL OR t.assignmentId=a.id)
                         AND (
                           NOT EXISTS (
                             SELECT 1 FROM wakes p WHERE p.deliveredTurnSeq=t.seq AND p.digest=0
                               AND p.origin='process:tightbeam' AND substr(p.obligationRef,1,length(?2))=?2
                           ) OR EXISTS (
                             SELECT 1 FROM wakes w WHERE w.deliveredTurnSeq=t.seq AND w.digest=0
                               AND NOT (w.origin='process:tightbeam'
                                 AND COALESCE(substr(w.obligationRef,1,length(?2))=?2,0))
                           )
                         )
                       ORDER BY t.endedAt DESC LIMIT 1), 0),
             COALESCE((SELECT MAX(MAX(w.createdAt, COALESCE(w.firedAt,0), COALESCE(w.canceledAt,0)))
                       FROM wakes w WHERE w.sessionKey=a.holderKey
                         AND w.state IN ('fired','canceled')
                         AND w.consumer='prompt' AND w.digest=0
                         AND NOT (w.origin='process:tightbeam'
                           AND COALESCE(substr(w.obligationRef,1,length(?2))=?2,0))
                         AND (
                           (w.creatorSessionKey=a.holderKey AND (w.assignmentId=a.id OR w.assignmentId IS NULL))
                           OR
                           (w.assignmentId=a.id AND (
                             w.deliveredTurnSeq IS NOT NULL OR w.firedAt IS NOT NULL OR
                             (w.canceledAt>=w.dueAt AND w.waitMode IS NULL AND w.conditionKind IS NULL)
                           ))
                         )), 0)
           ) AS quietSince
    FROM own_starts a
  ), episodes AS (
    SELECT quiet_starts.*, ?2 || id || ':' || holderKey || ':' || quietSince AS episodeId
    FROM quiet_starts
  )
  SELECT e.id, e.holderKey, e.workItemId, e.ownerUserId, e.quietSince, e.episodeId,
         p.wakeId, p.state, last.repeatNumber,
         CASE WHEN last.wakeId IS NULL THEN last.admittedAt
              WHEN p.deliveredTurnSeq IS NOT NULL THEN p.firedAt END AS lastSentAt,
         NOT EXISTS (
           SELECT 1 FROM turns t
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
         AND NOT EXISTS (
           SELECT 1 FROM wakes w
           WHERE w.sessionKey=e.holderKey AND w.state='pending' AND w.consumer='prompt' AND w.digest=0
             AND (w.assignmentId=e.id OR w.assignmentId IS NULL)
             AND (w.creatorSessionKey=e.holderKey OR
               (w.assignmentId=e.id
                 AND (w.firedAt IS NOT NULL OR w.recognitionAt IS NOT NULL OR
                      (w.waitMode IS NULL AND w.conditionKind IS NULL AND w.dueAt<=?3))))
             AND (p.wakeId IS NULL OR w.wakeId<>p.wakeId)
         )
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
  LEFT JOIN assignment_holder_prod_attempts last ON last.id=(
    SELECT n.id FROM assignment_holder_prod_attempts n
    LEFT JOIN wakes w ON w.wakeId=n.wakeId
    WHERE n.episodeId=e.episodeId AND (
      (?4=1 AND n.wakeId IS NULL) OR
      (?4=0 AND (w.state='pending' OR w.deliveredTurnSeq IS NOT NULL))
    )
    ORDER BY n.id DESC LIMIT 1
  )
  LEFT JOIN wakes p ON p.wakeId=last.wakeId
  """

  @doc false
  def sweep(db, at) do
    with {:ok, {settings, selected}} <- DB.read_transaction(db, &plan(&1, at)) do
      case selected do
        [] -> {:ok, {settings.mode, 0}}
        _ -> DB.transaction(db, &commit(&1, at, settings, selected))
      end
    end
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
        |> Enum.uniq_by(& &1.holder)
        |> Enum.take(slots)
      else
        []
      end

    {settings, selected}
  end

  defp commit(txn, at, planned_settings, selected) do
    settings = HolderProdConfig.scheduler_settings(txn)
    report_only = settings.mode == "report-only"

    count =
      if settings == planned_settings do
        selected
        |> Enum.take(slots(txn, at, settings))
        |> Enum.count(fn %{id: id, holder: holder, episode: episode} ->
          with [%{holder: ^holder, episode: ^episode} = candidate] <-
                 candidates(txn, id, at, report_only),
               true <- due?(candidate, settings, at),
               true <- report_only or not pending_holder?(txn, holder) do
            admit_in_txn(txn, candidate, at, settings)
            true
          else
            _ -> false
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
    SELECT t.sessionKey FROM turns t
    JOIN wakes w ON w.deliveredTurnSeq=t.seq
    WHERE t.status='queued' AND #{@joined_prod_wake}
    """)
    |> MapSet.new(&hd/1)
  end

  defp pending_holder?(txn, holder) do
    Txn.q(txn, """
    SELECT 1 FROM wakes INDEXED BY holder_prod_pending
    WHERE sessionKey=?1 AND #{@pending_prod}
    UNION ALL
    SELECT 1 FROM turns t JOIN wakes w ON w.deliveredTurnSeq=t.seq
    WHERE t.status='queued' AND t.sessionKey=?1 AND #{@joined_prod_wake}
    LIMIT 1
    """, [holder]) != []
  end

  defp slots(_txn, _at, %{mode: "off"}), do: 0

  defp slots(txn, at, settings) do
    used =
      if settings.mode == "report-only" do
        [[n]] =
          Txn.q(txn, """
          SELECT COUNT(*) FROM assignment_holder_prod_attempts
          WHERE wakeId IS NULL AND admittedAt>?1
          """, [at - @hour_ms])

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
      Txn.q(txn, """
      SELECT COUNT(*) FROM wakes INDEXED BY holder_prod_wake_delivery
      WHERE firedAt>?1 AND deliveredTurnSeq IS NOT NULL AND #{@prod_wake}
      """, [at - @hour_ms])

    count
  end

  defp admit_in_txn(txn, candidate, at, settings) do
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
            prompt:
              "Your assignment #{candidate.id} has been quiet for at least #{settings.quiet_minutes} minutes. " <>
                "Continue the work. " <>
                "If you are waiting, record a fact, predicate, or timed fallback wait with a short reason. " <>
                "If the work is impossible, attest cannot-proceed. If it is done, attest completion."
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
           FROM assignment_holder_prod_attempts n JOIN wakes w ON w.wakeId=n.wakeId
           WHERE n.episodeId=?1
           ORDER BY (w.state='pending') DESC, n.id DESC LIMIT 1
           """,
           [episode]
         ) do
      [[wake_id, repeat, state]] -> {wake_id, repeat, state}
      [] -> {nil, nil, "scheduled"}
    end
  end

  @single_candidate String.replace(@candidates, "/* assignment_filter */", "AND a.id=?1")

  defp candidates(txn, assignment_id, at, report_only) do
    query = if is_nil(assignment_id), do: @candidates, else: @single_candidate

    txn
    |> Txn.q(query, [assignment_id, @marker, at, if(report_only, do: 1, else: 0)])
    |> Enum.map(fn [
                     id,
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
