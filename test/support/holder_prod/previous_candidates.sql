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
                       AND NOT (w.waitMode IS 'dependency' AND w.assignmentId IS NULL
                         AND w.work_item_id IS NOT NULL AND w.obligationRef IS w.work_item_id)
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
           AND NOT (w.waitMode IS 'dependency' AND w.assignmentId IS NULL
             AND w.work_item_id IS NOT NULL AND w.obligationRef IS w.work_item_id)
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
