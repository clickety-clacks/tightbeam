defmodule Tightbeam.HolderProd.Report do
  @moduledoc false

  alias Tightbeam.{DB, HolderProdConfig}
  alias Tightbeam.DB.Txn
  alias Tightbeam.HolderProd.TurnFinishMetrics

  @hour_ms 3_600_000
  @day_ms 24 * @hour_ms
  @recent_ms 30 * 60_000
  @marker "assignment-holder-prod-v1:"

  def read(db, since, until, now) do
    until = if is_nil(until), do: now, else: until

    if is_integer(until) and until <= 253_402_300_799_000 do
      since = if is_nil(since), do: until - @day_ms, else: since

      if is_integer(since) and since >= 0 and until > since and until - since <= 7 * @day_ms do
        result = DB.read_transaction!(db, &snapshot(&1, since, until))
        put_in(result, [:cost, :turnFinish], TurnFinishMetrics.report(db, since, until))
      else
        invalid_window()
      end
    else
      invalid_window()
    end
  end

  defp invalid_window do
    %{
      code: "invalid",
      message:
        "report needs an increasing since/until window of at most 7 days (Unix milliseconds)"
    }
  end

  # Use delivered sources because reservations, canceled sources, and simulated
  # admissions never reached a holder. One response belongs to the latest
  # delivered prod for that assignment and holder, even across quiet episodes.
  @prods """
  WITH delivered AS MATERIALIZED (
    SELECT n.id, n.assignmentId, n.holderKey, n.repeatNumber, n.episodeId,
           w.wakeId, w.firedAt, w.deliveredTurnSeq, a.workItemId AS work_item_id,
           LEAD(w.firedAt) OVER (
             PARTITION BY n.assignmentId,n.holderKey ORDER BY w.firedAt,n.id
           ) AS nextProdAt
    FROM wakes w JOIN holder_prod_attempt_history n ON n.wakeId=w.wakeId
    JOIN assignments a ON a.id=n.assignmentId
    WHERE w.firedAt>=?1 AND w.firedAt<?2 AND w.deliveredTurnSeq IS NOT NULL
      AND w.origin='process:tightbeam'
      AND substr(w.obligationRef,1,#{byte_size(@marker)})='#{@marker}'
  ), responses AS (
    SELECT p.id, a.ts AS at, a.kind AS kind
    FROM delivered p JOIN attests a ON a.assignmentId=p.assignmentId AND a.bySession=p.holderKey
    WHERE a.kind IN ('progress','cannot-proceed','completion')
      AND a.ts>p.firedAt AND a.ts<COALESCE(p.nextProdAt,?2)
    UNION ALL
    SELECT p.id, a.createdAt, 'progress'
    FROM delivered p JOIN artifacts a ON a.producedByAssignmentId=p.assignmentId
      AND a.createdBySession=p.holderKey
    WHERE a.createdAt>p.firedAt AND a.createdAt<COALESCE(p.nextProdAt,?2)
    UNION ALL
    SELECT p.id, w.createdAt, 'wait'
    FROM delivered p JOIN wakes w ON w.creatorSessionKey=p.holderKey AND w.sessionKey=p.holderKey
    JOIN wake_wait_reasons r ON r.wakeId=w.wakeId
    WHERE (w.assignmentId=p.assignmentId OR
           (w.assignmentId IS NULL AND (w.work_item_id IS NULL OR w.work_item_id=p.work_item_id)))
      AND w.createdAt>p.firedAt AND w.createdAt<COALESCE(p.nextProdAt,?2)
  ), first_response AS (
    SELECT id,at,kind, ROW_NUMBER() OVER (
      PARTITION BY id ORDER BY at,
        CASE kind WHEN 'completion' THEN 1 WHEN 'cannot-proceed' THEN 2
                  WHEN 'wait' THEN 3 ELSE 4 END
    ) AS position
    FROM responses
  )
  SELECT p.wakeId,p.assignmentId,p.holderKey,p.episodeId,p.repeatNumber,p.firedAt,
         p.nextProdAt,r.kind,r.at,
         EXISTS (
           SELECT 1 FROM turns t WHERE t.sessionKey=p.holderKey AND t.seq<>p.deliveredTurnSeq
             AND t.startedAt<=p.firedAt AND (t.endedAt>p.firedAt OR t.status='running')
         ),
         EXISTS (
           SELECT 1 FROM attests a WHERE a.bySession=p.holderKey AND a.kind='progress'
             AND a.ts<=p.firedAt AND a.ts>p.firedAt-?3
         )
  FROM delivered p LEFT JOIN first_response r ON r.id=p.id AND r.position=1
  ORDER BY p.firedAt,p.id
  """

  defp snapshot(txn, since, until) do
    prods = Txn.q(txn, @prods, [since, until, @recent_ms]) |> Enum.map(&outcome/1)

    scans =
      Txn.q(
        txn,
        """
        SELECT scannedAt,mode,readerUs,writerUs,planned,admitted
        FROM holder_prod_scan_metrics WHERE scannedAt>=?1 AND scannedAt<?2
        ORDER BY scannedAt,id
        """,
        [since, until]
      )
      |> Enum.map(fn [at, mode, reader, writer, planned, admitted] ->
        %{
          at: at,
          mode: mode,
          readerRoundTripUs: reader,
          writerAdmissionUs: writer,
          selected: planned,
          admitted: admitted
        }
      end)

    [[would_send]] =
      Txn.q(
        txn,
        """
        SELECT COUNT(*) FROM assignment_holder_prod_attempts
        WHERE wakeId IS NULL AND admittedAt>=?1 AND admittedAt<?2
        """,
        [since, until]
      )

    by_assignment = Enum.frequencies_by(prods, & &1.assignmentId)
    deliveries = Enum.uniq_by(prods, & &1.wakeId)

    %{
      since: since,
      until: until,
      settings: HolderProdConfig.effective(txn),
      prods: prods,
      noise: %{
        delivered: length(deliveries),
        wouldSend: would_send,
        perHour:
          Enum.frequencies_by(
            deliveries,
            &Integer.to_string(div(&1.deliveredAt, @hour_ms) * @hour_ms)
          ),
        perHolder: Enum.frequencies_by(deliveries, & &1.holderSessionKey),
        repeatedAssignments: Map.filter(by_assignment, fn {_id, count} -> count > 1 end),
        repeatProdsInWindow: length(prods) - map_size(by_assignment),
        holderActiveAtDelivery: Enum.count(deliveries, & &1.activeTurnAtDelivery),
        holderWithRecentProgress: Enum.count(deliveries, & &1.recentProgressAtDelivery),
        recentProgressWindowMs: @recent_ms
      },
      cost: %{scans: scans}
    }
  end

  defp outcome([wake, assignment, holder, episode, repeat, sent, next, kind, at, active, recent]) do
    outcome = kind || if(next, do: "re-prodded", else: "no-response")

    %{
      wakeId: wake,
      assignmentId: assignment,
      holderSessionKey: holder,
      episodeId: episode,
      repeatNumber: repeat,
      deliveredAt: sent,
      outcome: outcome,
      responseAt: at,
      responseMs: if(at, do: at - sent),
      nextProdAt: next,
      activeTurnAtDelivery: active == 1,
      recentProgressAtDelivery: recent == 1
    }
  end
end
