defmodule Tightbeam.NoticeTransition do
  @moduledoc """
  Transactional writes for notice delivery. Callers own admission, attribution,
  publication and follow-through in their existing transactions. The write
  guards use stored evidence because partial records can share a progress state.
  """

  alias Tightbeam.DB.Txn
  alias Tightbeam.{NoticeProgress, WakeMessages, WakeTriggers}

  # Preserve authored/raw values and recognition, not the rendered envelope.
  # Client dedupe authority remains on the original row. Historical members,
  # controller charge and carrier history are never reset or moved.
  @source_columns ~w(sessionKey targetRole origin prompt consumer createdAt firedAt
    reresolve reresolveSeed reresolveRung conditionKind conditionScope conditionAfterId firedBy
    creatorSessionKey rumination work_item_id assignmentId targetGate class classElection
    deliveryRule digest summon ownerUserId obligationRef waitMode predicate resolverKind resolverId
    resolverHolder resolverAddressee necessity verificationAssignmentId verificationHolderKey
    selectedPolicyName verificationState verificationAttestId verificationNoticeWakeId
    originatingTurnSeq recognitionAt recognitionPath recognitionReason recognitionEvidence
    recognitionDisposition recognitionTransition sourceAttachments sourceVisibilityScope sourceAddress)
  @trigger_columns WakeTriggers.columns()

  @doc """
  Apply a delivery action using the caller's transaction. The caller can read
  `Txn.changes/1` immediately to inspect the write's existing compare-and-set.
  """
  def apply_in_txn(%Txn{} = txn, :acknowledge_existing_turn, [wake_id]) do
    case Txn.q(
           txn,
           "SELECT #{NoticeProgress.sql("wakes", :receipt_recipient)} FROM wakes WHERE wakeId=?1",
           [wake_id]
         ) do
      [[recipient]] when is_binary(recipient) ->
        Txn.q(txn, statement(:acknowledge_existing_turn), [
          wake_id,
          recipient,
          System.system_time(:millisecond)
        ])

        {:existing_turn, Txn.changes(txn) == 1}

      _ ->
        :no_turn
    end
  end

  def apply_in_txn(%Txn{} = txn, :release_unclaimed_batch, [batch_id, cause, at]) do
    case Txn.q(
           txn,
           """
           SELECT b.deliveryWakeId FROM notice_batches b
           WHERE b.batchId=?1 AND b.state IN ('open','sealed','delivery_pending')
             AND (b.deliveryWakeId IS NULL OR EXISTS (
               SELECT 1 FROM wakes w WHERE w.wakeId=b.deliveryWakeId AND w.state='pending' AND w.digest=1))
             AND NOT EXISTS (SELECT 1 FROM wakes w WHERE w.wakeId=b.deliveryWakeId AND #{NoticeProgress.sql("w", :has_receipt)})
           """,
           [batch_id]
         ) do
      [[wake_id]] ->
        Txn.q(txn, statement(:release_batch_members), [
          batch_id,
          at,
          "transport:" <> batch_id <> ":" <> cause
        ])

        unless is_binary(wake_id),
          do: Txn.q(txn, statement(:cancel_released_batch), [batch_id, cause])

        {:released, wake_id}

      [] ->
        :immutable
    end
  end

  @reschedulable "wakeId=?1 AND state='pending' AND deliveredTurnSeq IS NULL"
  @unfired "wakeId=?1 AND state='pending' AND firedAt IS NULL"

  def apply_in_txn(%Txn{} = txn, :advance_compact_cron, [wake_id, next, at]) do
    Txn.q(txn, "UPDATE cron_wake_jobs SET nextDueAt=?2 WHERE wakeId=?1", [wake_id, next])
    Txn.q(txn, "UPDATE wakes SET firedAt=?2 WHERE wakeId=?1", [wake_id, at])
  end

  def apply_in_txn(%Txn{} = txn, :reschedule_source, [wake_id, _, _, due_at] = params) do
    # A revised source writes its new prompt inline. Keep the linked payload
    # intact when the existing compare-and-set would refuse the revision.
    Txn.q(
      txn,
      """
      DELETE FROM wake_message_links
      WHERE wakeId=?1 AND EXISTS (SELECT 1 FROM wakes WHERE #{@reschedulable})
      """,
      [wake_id]
    )

    Txn.q(
      txn,
      """
      UPDATE wake_triggers SET dueAt=?2
      WHERE wakeId=?1 AND EXISTS (SELECT 1 FROM wakes WHERE #{@reschedulable})
      """,
      [wake_id, due_at]
    )

    Txn.q(txn, statement(:reschedule_source), params)
  end

  def apply_in_txn(
        %Txn{} = txn,
        {:recognize_condition, _} = action,
        [wake_id, _, _, evidence] = params
      ) do
    Txn.q(
      txn,
      """
      UPDATE wake_triggers SET recognitionEvidence=?2
      WHERE wakeId=?1 AND EXISTS (SELECT 1 FROM wakes WHERE #{@unfired})
      """,
      [wake_id, evidence]
    )

    Txn.q(txn, statement(action), params)
  end

  def apply_in_txn(%Txn{} = txn, :record_wait_recognition, [wake_id | _] = params) do
    if Txn.q(txn, "SELECT 1 FROM wake_triggers WHERE wakeId=?1", [wake_id]) == [[1]] do
      Txn.q(
        txn,
        """
        UPDATE wake_triggers
        SET recognitionAt=?2,recognitionPath=?3,recognitionReason=?4,
            recognitionEvidence=?5,recognitionDisposition=?6,recognitionTransition=?7
        WHERE wakeId=?1 AND recognitionAt IS NULL
          AND EXISTS (SELECT 1 FROM wakes WHERE wakeId=?1 AND state='pending')
        """,
        params
      )
    else
      Txn.q(
        txn,
        """
        UPDATE wakes
        SET recognitionAt=?2,recognitionPath=?3,recognitionReason=?4,
            recognitionEvidence=?5,recognitionDisposition=?6,recognitionTransition=?7
        WHERE wakeId=?1 AND state='pending' AND recognitionAt IS NULL
        """,
        params
      )
    end
  end

  def apply_in_txn(%Txn{} = txn, action, params)
      when action not in [
             :acknowledge_existing_turn,
             :release_batch_members,
             :reschedule_source,
             :cancel_released_batch
           ] do
    Txn.q(txn, statement(action), params)
  end

  # Direct admission can stamp the same source twice. Live admission also
  # overwrites existing evidence, while upgrade backfill fills missing receipts.
  defp statement(:record_delivery),
    do: "UPDATE wakes SET deliveredTurnSeq=?2 WHERE wakeId=?1"

  defp statement(:backfill_delivery) do
    """
    UPDATE wakes SET deliveredTurnSeq=COALESCE(
      (SELECT t.seq FROM turns t WHERE t.wakeId=wakes.wakeId ORDER BY t.seq LIMIT 1),
      (SELECT t.seq FROM notice_batch_members m
        JOIN notice_batches b ON b.batchId=m.batchId
        JOIN turns t ON t.wakeId=b.deliveryWakeId
        WHERE m.sourceWakeId=wakes.wakeId AND m.state='included' ORDER BY t.seq LIMIT 1))
    WHERE rowid=?1 AND deliveredTurnSeq IS NULL
    """
  end

  defp statement(:stage_for_batch),
    do:
      "UPDATE wakes SET state='pending',firedAt=COALESCE(firedAt,?2) WHERE wakeId=?1 AND state IN ('pending','fired')"

  defp statement(:stage_for_batch_with_assignment_item),
    do: statement(:stage_for_batch) <> assignment_item_returning()

  defp statement(:consume_internal),
    do:
      "UPDATE wakes SET state='fired',firedAt=?2 WHERE wakeId=?1 AND state='pending' AND consumer!='prompt'"

  defp statement(:cancel_source),
    do: "UPDATE wakes SET state='canceled', canceledAt=?2 WHERE wakeId=?1 AND state='pending'"

  defp statement(:create_source) do
    """
    INSERT INTO wakes
      (wakeId, sessionKey, targetRole, origin, prompt, consumer, dueAt, state, createdAt, firedAt,
       reresolve, reresolveSeed, reresolveRung, conditionKind, conditionScope,
       conditionAfterId, firedBy, creatorSessionKey, rumination, work_item_id, assignmentId,
       targetGate, class, classElection, deliveryRule, digest, summon,
       ownerUserId, obligationRef, waitMode, predicate, resolverKind, resolverId,
       resolverHolder, resolverAddressee, necessity, verificationAssignmentId,
       verificationHolderKey, selectedPolicyName, verificationState, verificationAttestId,
       verificationNoticeWakeId, originatingTurnSeq, recognitionAt, recognitionPath,
       recognitionReason, recognitionEvidence, recognitionDisposition, recognitionTransition)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 'pending', ?8, NULL, ?9, ?10, ?11,
            ?12, ?13, ?14, NULL, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24,
            ?25, ?26, ?27, ?28, ?29, ?30, ?31, ?32, ?33, ?34, ?35, ?36, ?37,
            ?38, ?39, ?40, ?41, ?42, ?43, ?44, ?45, ?46)
    """
  end

  defp statement(:create_source_with_assignment_item),
    do: statement(:create_source) <> assignment_item_returning()

  defp statement(:create_trigger) do
    columns = Enum.join(["wakeId" | @trigger_columns], ",")
    parameters = Enum.map_join(1..(length(@trigger_columns) + 1), ",", &"?#{&1}")

    "INSERT INTO wake_triggers(#{columns}) VALUES (#{parameters})"
  end

  defp statement(:create_cron_job),
    do: "INSERT INTO cron_wake_jobs(wakeId,schedule,nextDueAt) VALUES(?1,?2,?3)"

  defp statement(:create_retry) do
    """
    INSERT INTO wakes
      (wakeId, sessionKey, targetRole, origin, prompt, consumer, dueAt, state,
       createdAt, firedAt, reresolve, reresolveSeed, reresolveRung,
       conditionKind, conditionScope, conditionAfterId, firedBy,
       creatorSessionKey, rumination, work_item_id, assignmentId, canceledAt,
       targetGate, class, classElection, deliveryRule, digest, summon)
    VALUES (?1, ?2, ?3, ?4, ?5, 'prompt', ?6, 'pending', ?7, NULL,
            ?8, ?9, ?10, NULL, NULL, NULL, NULL, ?11, ?12, ?13, ?14, NULL,
            ?15, ?16, ?17, ?18, 0, ?19)
    """
  end

  defp statement(:create_retarget) do
    """
    INSERT INTO wakes
      (wakeId, sessionKey, targetRole, origin, prompt, consumer, dueAt, state,
       createdAt, firedAt, reresolve, reresolveSeed, reresolveRung,
       conditionKind, conditionScope, conditionAfterId, firedBy,
       creatorSessionKey, rumination, work_item_id, assignmentId,
       targetGate, class, classElection, deliveryRule, digest, summon)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 'pending', ?8, NULL, ?9, ?10, ?11,
            ?12, ?13, ?14, NULL, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24)
    """
  end

  defp statement(:mark_fired),
    do: "UPDATE wakes SET state = 'fired', firedAt = ?2 WHERE wakeId = ?1 AND state = 'pending'"

  defp statement(:advance_cron),
    do: "UPDATE wakes SET dueAt=?2, firedAt=?3 WHERE wakeId=?1"

  defp statement(:reschedule_source) do
    """
    UPDATE wakes
    SET sessionKey=?2,prompt=?3,firedAt=NULL,
        dueAt=CASE WHEN EXISTS (SELECT 1 FROM wake_triggers WHERE wakeId=?1) THEN dueAt ELSE ?4 END
    WHERE #{@reschedulable}
    """
  end

  defp statement(:release_readdressed_member) do
    """
    UPDATE notice_batch_members
    SET state='canceled',canceledAt=?3,cancellationRef=?4
    WHERE batchId=?1 AND sourceWakeId=?2 AND state IN ('active','included')
      AND EXISTS (SELECT 1 FROM notice_batches b WHERE b.batchId=?1
        AND b.state IN ('canceled','delivery_failed'))
    """
  end

  defp statement(:release_batch_members) do
    """
    UPDATE notice_batch_members SET state='canceled',canceledAt=?2,cancellationRef=?3
    WHERE batchId=?1 AND state IN ('active','included')
    """
  end

  defp statement(:cancel_released_batch) do
    """
    UPDATE notice_batches SET state='canceled',terminalCause=?2,
      terminalPrincipal='process:tightbeam:batcher' WHERE batchId=?1
    """
  end

  defp statement(:seal_batch) do
    """
    INSERT INTO notice_batches(batchId,recipientAddress,sessionKey,targetRole,
      visibilityScope,policyRevision,state,dueAt,openedAt,sealedAt,releaseCause,
      deliveryToken,envelope,envelopeSha256,deliveryWakeId,memberCount,
      chatMessageFormat,renderedBytes)
    VALUES(?1,?2,?3,NULL,?4,?5,'delivery_pending',?6,?7,?8,?9,?10,?11,?12,?13,?14,
      'member-rows-v1',?15)
    """
  end

  defp statement(:include_source) do
    """
    INSERT INTO notice_batch_members(memberId,batchId,sourceWakeId,policyRef,
      recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,
      cause,class,payload,renderedBytes,state,addedAt)
    VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,'fyi',?11,?12,'included',?13)
    """
  end

  defp statement(:acknowledge_existing_turn),
    do:
      "UPDATE wakes SET state='fired',firedAt=COALESCE(firedAt,?3) WHERE wakeId=?1 AND state='pending' AND sessionKey=?2"

  defp statement(:cancel_active_member) do
    """
    UPDATE notice_batch_members
    SET state='canceled', canceledAt=?2, cancellationRef=?3
    WHERE memberId=?1 AND state='active'
    """
  end

  defp statement(:cancel_empty_batch) do
    """
    UPDATE notice_batches
    SET state='canceled',terminalCause='no-active-members',terminalPrincipal='process:tightbeam:batcher'
    WHERE batchId=?1 AND state='open'
      AND NOT EXISTS (SELECT 1 FROM notice_batch_members WHERE batchId=?1 AND state='active')
    """
  end

  defp statement(:deliver_batch) do
    """
    UPDATE notice_batches
    SET state='delivered', deliveredAt=?2, terminalCause='wake-committed',
        terminalPrincipal='process:tightbeam:wake-scheduler'
    WHERE deliveryWakeId=?1 AND state='delivery_pending'
    """
  end

  defp statement(:finalize_source),
    do:
      "UPDATE wakes SET state='fired',firedAt=COALESCE(firedAt,?2) WHERE wakeId=?1 AND state='pending'"

  defp statement(:fail_carrier),
    do: "UPDATE wakes SET state='fired', firedAt=?2 WHERE wakeId=?1 AND state='pending'"

  defp statement(:fail_batch) do
    """
    UPDATE notice_batches
    SET state='delivery_failed', deliveredAt=?2, terminalCause=?3,
        terminalPrincipal='process:tightbeam:wake-scheduler'
    WHERE deliveryWakeId=?1 AND state='delivery_pending'
    """
  end

  defp statement({:recognize_wait, :staged}),
    do: "UPDATE wakes SET firedAt=?2 WHERE wakeId=?1 AND state='pending' AND firedAt IS NULL"

  defp statement({:recognize_wait, :fired}),
    do:
      "UPDATE wakes SET state='fired',firedAt=?2 WHERE wakeId=?1 AND state='pending' AND firedAt IS NULL"

  defp statement({:recognize_condition, state}) when state in [:staged, :fired] do
    fired_state = if state == :fired, do: "state='fired',", else: ""

    """
    UPDATE wakes
    SET #{fired_state} firedAt=?2, firedBy=?3,
        recognitionEvidence=CASE WHEN EXISTS (SELECT 1 FROM wake_triggers WHERE wakeId=?1)
          THEN recognitionEvidence ELSE ?4 END
    WHERE #{@unfired}
    """
  end

  defp statement(:restore_source) do
    columns = Enum.join(@source_columns, ",")

    source_values =
      Enum.map_join(@source_columns, ",", fn
        "prompt" ->
          WakeMessages.prompt_sql()

        column when column in @trigger_columns ->
          WakeTriggers.field_sql("wakes", "trigger_row", column)

        column ->
          column
      end)

    """
    INSERT INTO wakes(wakeId,state,dueAt,#{columns})
    SELECT ?2,'pending',?3,#{source_values}
    FROM wakes LEFT JOIN wake_triggers trigger_row USING(wakeId) WHERE wakeId=?1
    """
  end

  defp assignment_item_returning,
    do: " RETURNING (SELECT a.workItemId FROM assignments a WHERE a.id=wakes.assignmentId)"
end
