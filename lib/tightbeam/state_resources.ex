defmodule Tightbeam.StateResources do
  @moduledoc """
  Canonical public item serializers shared by state reads and the firehose.

  Every resource enters the public wire through one named function here.
  Storage-secret field names are impossible to emit from this seam.
  """

  @fields ~w(name purpose phrases rootArchetype installedRevision status documents rowVersion)
  @aliases %{
    root_archetype: "rootArchetype",
    installed_revision: "installedRevision",
    row_version: "rowVersion"
  }

  @secret_keys MapSet.new(["cliToken", "token", "identityToken", "rowSchemaRevision"])
  @active_turn_seq_limit 32
  @running_turn_scan_limit 4_096
  @max_wire_turn_seq 9_007_199_254_740_991

  defp session_select(source) do
    {columns, joins} =
      if account_projection_storage?(source) do
        {"latest_claim.accountId, latest_account.label",
         """
          LEFT JOIN turns AS latest_claim ON latest_claim.seq = (
            SELECT recent.seq FROM turns AS recent
            WHERE recent.sessionKey = sessions.sessionKey AND recent.startedAt IS NOT NULL
            ORDER BY recent.seq DESC LIMIT 1
          )
          LEFT JOIN provider_accounts AS latest_account ON latest_account.id = latest_claim.accountId
         """}
      else
        {"NULL, NULL", ""}
      end

    """
    SELECT sessions.sessionKey, sessions.displayName, sessions.kind, sessions.orderIndex,
           sessions.isBuiltIn, sessions.adopted, sessions.ownerUserId, sessions.origin,
           sessions.spawnedBy, sessions.handle, sessions.archetype, sessions.overrides,
           sessions.identityName, sessions.identityRevision, sessions.harness,
           sessions.provider, sessions.model, sessions.thinkingLevel, sessions.modelContext,
           sessions.host, sessions.clearedThroughSeq, sessions.state, sessions.createdAt,
           sessions.updatedAt, sessions.mechanicalStatus, sessions.updatedAt,
           sessions.runningModelId, sessions.runningModelLabel, sessions.runningModelHarness,
           #{Tightbeam.Org.topology_parent_sql("sessions")},
           (SELECT fyi FROM record_fyis
            WHERE recordKind = 'session' AND recordId = sessions.sessionKey),
           #{columns}
    FROM sessions
    #{joins}
    """
  end

  defp turn_select(source) do
    """
    SELECT t.seq, t.sessionKey, t.messageId, t.wakeId, t.origin, t.prompt,
           t.roleRef, t.roleFallback, t.assignmentId, t.jobRef, t.model, t.thinkingLevel,
           t.modelContext, t.harness, t.replyAttention, t.status, t.owner,
           t.adapterGen, t.requestRef, t.error, t.createdAt, t.startedAt,
           t.endedAt, t.publishedAt,
           CASE
             WHEN t.triggerSource IN ('batch','human','agent','process','other') THEN t.triggerSource
             WHEN t.triggerSource IS NOT NULL AND t.origin LIKE 'user:%' THEN 'human'
             WHEN t.triggerSource IS NOT NULL THEN t.triggerSource
             WHEN EXISTS (
               SELECT 1 FROM wakes AS carrier
               WHERE carrier.wakeId=t.wakeId AND carrier.digest=1
             ) THEN NULL
             WHEN t.origin LIKE 'user:%' THEN 'human'
             WHEN t.origin LIKE 'agent:%' THEN 'agent'
             WHEN t.origin LIKE 'process:%' THEN 'process'
             WHEN t.origin IS NULL THEN NULL
             ELSE 'other'
           END,
           t.batchMemberCount, #{turn_account_columns(source)},
           #{Tightbeam.HarnessHealth.Hold.turn_columns_sql()}
    FROM turns AS t
    #{Tightbeam.HarnessHealth.Hold.turn_join_sql()}
    """
  end

  @assignment_select """
  SELECT a.id, a.subject, a.holderKey, a.holderRole, a.holderFallback,
         a.openedByUser, a.openedBySession, a.openedAt, a.state, a.outcome,
         a.closedAt, a.closedByUser, a.closedBySession, a.closedByProcess, a.closingAttestId,
         (SELECT r.reason FROM assignment_revocation_generations g
          JOIN assignment_revocations r ON r.id = g.revocationId
          WHERE g.assignmentId = a.id AND g.reopeningId IS
            (SELECT reopening.id FROM assignment_reopenings reopening
             WHERE reopening.assignmentId = a.id ORDER BY reopening.id DESC LIMIT 1)),
         a.workItemId, a.reviewsAssignmentId, a.parentAssignmentId, a.holderHarness, a.holderProvider,
         COALESCE(
           (SELECT json_group_array(path) FROM (
             SELECT path FROM assignment_files
             WHERE assignmentId = a.id ORDER BY path
           )),
           '[]'
         ),
         COALESCE(
           (SELECT effectKind FROM assignment_effects WHERE assignmentId = a.id),
           CASE WHEN a.reviewsAssignmentId IS NULL THEN 'code' ELSE 'review' END
         ),
         CASE
           WHEN a.state = 'closed' AND a.outcome IN ('surrendered','revoked') THEN 'abandoned'
           WHEN a.state = 'closed' AND a.outcome = 'completed' AND EXISTS (
             SELECT 1 FROM attests AS verdict
             WHERE verdict.assignmentId = a.id AND verdict.kind = 'verdict'
               AND verdict.verdictKind = 'verified'
           ) THEN 'verified'
           WHEN a.state = 'closed' AND a.outcome = 'completed' THEN 'claims-done'
           WHEN a.state = 'open' AND (
             SELECT state FROM sessions WHERE sessionKey = a.holderKey
           ) = 'retired' THEN 'stranded'
           WHEN a.state = 'open' AND NOT EXISTS (
             SELECT 1 FROM attests AS filed WHERE filed.assignmentId = a.id
           ) THEN 'open'
           ELSE 'active'
         END,
         (SELECT fyi FROM record_fyis WHERE recordKind = 'assignment' AND recordId = a.id)
  FROM assignments AS a
  LEFT JOIN work_items AS wi ON wi.id = a.workItemId
  """

  @assignment_probe_from """
  assignments AS a
  LEFT JOIN work_items AS wi ON wi.id = a.workItemId
  """

  defp message_select(source) do
    """
    SELECT m.seq, m.id, m.sessionKey, m.role, m.messageType, m.content,
           m.markerKind, m.markerFrom, m.markerTo,
           m.timestamp,
           CASE WHEN NULLIF(m.sender, '') IS NULL AND m.role='user' THEN COALESCE(
             NULLIF(CASE WHEN t.messageId=m.id THEN t.origin END, ''),
             NULLIF((
               SELECT source.origin
               FROM wakes AS source INDEXED BY notice_source_client_identity
               WHERE m.deviceId IS NOT NULL AND m.clientMessageId IS NOT NULL
                 AND source.sourceClientIdentity IS NOT NULL
                 AND json_extract(source.sourceClientIdentity,'$.targetSessionKey')=+m.sessionKey
                 AND json_extract(source.sourceClientIdentity,'$.deviceId')=+m.deviceId
                 AND json_extract(source.sourceClientIdentity,'$.clientMessageId')=+m.clientMessageId
             ), ''),
             'user:' || session_owner.ownerUserId
           ) ELSE m.sender END,
           m.submitter, m.deviceId, m.clientMessageId,
           m.replyToMessageId, m.replyToClientMessageId, m.llmVisibleMessageId,
           m.attachments, m.attentionTier,
           t.seq, t.assignmentId, t.jobRef, t.harness, t.model,
           t.thinkingLevel, t.modelContext, #{turn_account_columns(source)},
           CASE WHEN m.id=t.messageId AND t.isBatchCarrier=1 THEN 1 ELSE 0 END,
           CASE
             WHEN t.seq IS NULL THEN NULL
             WHEN EXISTS (
               SELECT 1 FROM messages AS human
               WHERE human.id=t.messageId AND human.sessionKey=t.sessionKey
                 AND human.role='user'
                 AND COALESCE(NULLIF(human.sender, ''), NULLIF(t.origin, ''))='user:' || session_owner.ownerUserId
             ) OR EXISTS (
               SELECT 1
               FROM wakes AS batch_source INDEXED BY wakes_delivered_turn
               JOIN messages AS human INDEXED BY messages_client_dedupe
                 ON human.sessionKey=json_extract(batch_source.sourceClientIdentity,'$.targetSessionKey')
                AND human.deviceId=json_extract(batch_source.sourceClientIdentity,'$.deviceId')
                AND human.clientMessageId=json_extract(batch_source.sourceClientIdentity,'$.clientMessageId')
               WHERE batch_source.deliveredTurnSeq=t.seq
                 AND batch_source.sourceClientIdentity IS NOT NULL
                 AND human.sessionKey=t.sessionKey
                 AND human.deviceId IS NOT NULL
                 AND human.clientMessageId IS NOT NULL
                 AND human.role='user'
                 AND COALESCE(NULLIF(human.sender, ''), NULLIF(batch_source.origin, ''))='user:' || session_owner.ownerUserId
             ) THEN 1
             WHEN t.triggerSource='batch' AND t.batchMemberCount = (
               SELECT COUNT(*) FROM wakes AS batch_source INDEXED BY wakes_delivered_turn
               WHERE batch_source.deliveredTurnSeq=t.seq AND batch_source.wakeId IS NOT t.wakeId
             ) AND NOT EXISTS (
               SELECT 1 FROM wakes AS batch_source INDEXED BY wakes_delivered_turn
               WHERE batch_source.deliveredTurnSeq=t.seq
                 AND batch_source.wakeId IS NOT t.wakeId
                 AND batch_source.origin='user:' || session_owner.ownerUserId
             ) THEN 0
             WHEN t.triggerSource='batch' THEN NULL
             WHEN EXISTS (
               SELECT 1 FROM messages AS trigger_message
               WHERE trigger_message.id=t.messageId AND trigger_message.sessionKey=t.sessionKey
                 AND trigger_message.role='user'
                 AND COALESCE(NULLIF(trigger_message.sender, ''), NULLIF(t.origin, '')) LIKE 'user:%'
             ) THEN 0
             WHEN EXISTS (
               SELECT 1 FROM wakes AS carrier
               WHERE carrier.wakeId=t.wakeId AND carrier.digest=1
             ) THEN NULL
             WHEN t.origin LIKE 'agent:%' OR t.origin LIKE 'process:%' THEN 0
             ELSE NULL
           END,
           COALESCE((
             SELECT json_group_array(json_object(
               'assetId', latest.assetId,
               'outcome', latest.outcome,
               'reason', json(latest.reason)
             ))
             FROM message_attachment_delivery_results AS latest
             WHERE latest.messageId=m.id
               AND latest.seq=(
                 SELECT MAX(previous.seq)
                 FROM message_attachment_delivery_results AS previous
                 WHERE previous.messageId=latest.messageId
                   AND previous.assetId=latest.assetId
               )
           ), '[]'),
           (SELECT COUNT(*) FROM message_attachment_delivery_results AS delivery_count
             WHERE delivery_count.messageId=m.id),
           COALESCE((
             SELECT json_group_array(event_id)
             FROM (
               SELECT DISTINCT event_id
               FROM (
                 SELECT direct_id.value AS event_id
                 FROM json_each(COALESCE(m.recordEventIds, '[]')) AS direct_id
                 UNION ALL
                 SELECT wake_id.value AS event_id
                 FROM wakes AS notice_wake
                 CROSS JOIN json_each(COALESCE(notice_wake.recordEventIds, '[]')) AS wake_id
                 WHERE notice_wake.wakeId = t.wakeId
               )
               ORDER BY event_id
             )
           ), '[]') AS recordEventIds
    FROM messages AS m
    LEFT JOIN turns AS t
      ON t.seq IN (
        -- Keep original direct owners. Repairs copy the same message ID and the
        -- final anti-join removes their exact attempt links.
        SELECT direct.seq
        FROM turns AS direct
        WHERE direct.messageId = CASE m.role WHEN 'user' THEN m.id ELSE m.replyToMessageId END
          AND NOT EXISTS (
            SELECT 1
            FROM health_redelivery_attempts AS health
            JOIN turns AS original ON original.seq = health.sourceTurnSeq
              AND original.sessionKey = health.sessionKey
              AND original.messageId = health.sourceMessageId
            WHERE health.sessionKey = m.sessionKey
              AND health.sourceMessageId = direct.messageId
              AND direct.sessionKey = health.sessionKey
              AND direct.seq > health.sourceTurnSeq
              AND (
                direct.seq IN (health.redeliveryTurnSeq, health.cycleReleaseTurnSeq)
                OR (
                  -- Re-arming clears the direct pointer after an adapter refusal.
                  -- Require the copied enqueue fields and that turn's refusal.
                  direct.status = 'failed'
                  AND direct.createdAt >= health.createdAt
                  AND (
                    direct.seq < COALESCE(health.cycleReleaseTurnSeq, health.redeliveryTurnSeq)
                    OR (health.cycleReleaseTurnSeq IS NULL AND health.redeliveryTurnSeq IS NULL)
                  )
                  AND direct.wakeId IS NULL
                  AND direct.origin = health.origin
                  AND direct.prompt = health.prompt
                  AND direct.roleRef IS health.roleRef
                  AND direct.roleFallback = health.roleFallback
                  AND direct.assignmentId IS health.assignmentId
                  AND direct.jobRef IS health.jobRef
                  AND direct.requestRef IS health.requestRef
                  AND EXISTS (
                    SELECT 1 FROM harness_health_observations AS refusal
                    WHERE refusal.correlationId = 'harness-turn:' || direct.seq || ':adapter_unavailable'
                      AND refusal.sessionKey = direct.sessionKey
                      AND refusal.evidenceKind = 'terminal-failure'
                  )
                )
              )
          )
        UNION
        SELECT source.deliveredTurnSeq
        FROM wakes AS source INDEXED BY notice_source_client_identity
        WHERE m.role='user' AND m.deviceId IS NOT NULL AND m.clientMessageId IS NOT NULL
          AND source.sourceClientIdentity IS NOT NULL
          AND json_extract(source.sourceClientIdentity,'$.targetSessionKey')=+m.sessionKey
          AND json_extract(source.sourceClientIdentity,'$.deviceId')=+m.deviceId
          AND json_extract(source.sourceClientIdentity,'$.clientMessageId')=+m.clientMessageId
          AND source.deliveredTurnSeq IS NOT NULL
      )
     AND NOT EXISTS (
       SELECT 1 FROM turn_repair_attempts AS r WHERE r.attemptSeq = t.seq
     )
    LEFT JOIN sessions AS session_owner ON session_owner.sessionKey=m.sessionKey
    """
  end


  @read_marker_select """
  SELECT userId, scopeKey, marker, updatedAt
  FROM read_markers
  """

  alias Tightbeam.{
    AdminProjection,
    Artifacts,
    Assignments,
    DB,
    Devices,
    Identity,
    Harness,
    Org,
    ReadMarkers,
    StateVisibility,
    Wakes,
    WorkItems,
    WorkItemSummary
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.Keyset

  @admin_field_order %{
    "config" => ~w(key value updatedAt rowVersion),
    "host environment" => ~w(host harness name value valuePresent updatedAt rowVersion),
    "hosts" => ~w(host rowVersion),
    "users" => ~w(userId isAdmin createdAt rowVersion),
    "identity" => ~w(name liveRevision state sessionRevisions staleness conflicts rowVersion),
    "kungfu" =>
      ~w(name purpose phrases rootArchetype installedRevision status documents rowVersion)
  }

  @item_field_order %{
    "provider accounts" =>
      ~w(id host provider harness label kind slot loginState loginReason identityKey identityReason enabled signedInAt updatedAt rowVersion),
    "account serving" => ~w(harness host accountId revision reason sinceAt previousAccountId),
    "account limits" =>
      ~w(id accountId identityKey scope observedAt lastObservedAt resetAt resetSource standingId evidenceKind evidenceTurnSeq clearedAt clearCause),
    "work items" =>
      ~w(id title specRefName specRefSha256 isBug ownerUserId state failReason closeReason routingWakeId slateWakeId createdByUser createdBySession createdInTurnSeq createdContextKnown createdAt priority holders started attestCounts verdictCounts effectiveCommitRefs landings waiting running rowVersion),
    "assignments" =>
      ~w(id subject holderKey holderRole holderFallback openedByUser openedBySession openedAt state outcome closedAt closedByUser closedBySession closedByProcess closingAttestId revocationReason workItemId reviewsAssignmentId parentAssignmentId holderHarness holderProvider files effectKind derivedStatus fyi rowVersion),
    "attests" =>
      ~w(id assignmentId kind verdictKind note bySession byUser producer producerCommand byHarness byProvider commitRefs fyi ts rowVersion),
    "wakes" =>
      ~w(wakeId sessionKey targetRole origin prompt consumer dueAt state createdAt firedAt reresolve reresolveSeed reresolveRung conditionKind conditionScope conditionAfterId firedBy creatorSessionKey rumination workItemId assignmentId canceledAt targetGate class classElection deliveryRule digest summon deliveryStatus rowVersion),
    "turns" =>
      ~w(seq sessionKey messageId wakeId origin prompt roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness replyAttention status owner adapterGen requestRef error createdAt startedAt endedAt publishedAt triggerSource batchMemberCount accountId accountLabel holdSince holdIncidentId holdFailureClass holdRelease rowVersion),
    "decision requests" =>
      ~w(id kind raiserId raiserSessionKey ownerUserId assignmentId expecterSessionKey expecterUserId lineageRung effortGeneration deadlineWakeId raisedAt deadlineAt statuteName question options context status decision rationale ruledBy ruledAt consumedAt withdrawnBy withdrawnReason withdrawnAt askedOfRole answer answeredBy answeredAt rowVersion),
    "sessions" =>
      ~w(sessionKey displayName kind orderIndex isBuiltIn adopted ownerUserId origin spawnedBy topologyParent handle archetype overrides identityName identityRevision harness provider model thinkingLevel modelContext host clearedThroughSeq state createdAt updatedAt mechanicalStatus runningModel capabilities fyi accountId accountLabel rowVersion),
    "roles" => ~w(name boundSessionKey ownerUserId createdAt updatedAt rowVersion),
    "users" => ~w(userId isAdmin createdAt rowVersion),
    "devices" => ~w(deviceId userId claimedName status platform model createdAt rowVersion),
    "harness processes" => ~w(id host harness pid state createdAt resolvedAt),
    "artifacts" =>
      ~w(artifactId kind title description createdBySession createdByProcess workItemId parentSession originPath contentSha256 recordedMessageId recordedTurnEvidence state home createdAt updatedAt rowVersion),
    "read markers" => ~w(userId scopeKey marker updatedAt rowVersion),
    "transcript messages" =>
      ~w(id seq sessionKey role messageType marker content at sender submitter deviceId clientMessageId replyToMessageId replyToClientMessageId llmVisibleMessageId attachments recordEventIds attentionTier turnSeq turnIncludesHuman isBatchCarrier assignmentId jobRef harness provider model effort context accountId accountLabel rowVersion),
    "tool calls" =>
      ~w(id seq sessionKey turnSeq afterMessageSeq harnessToolCallId title kind toolName status rawInput rawOutput content truncated startedAt endedAt rowVersion),
    "turn events" =>
      ~w(id sessionKey turnSeq turnEventSeq kind messageId toolCallId content toolCall accountId accountLabel rowVersion),
    "condition facts" => ~w(id ts kind scope origin rowVersion),
    "critical state" =>
      ~w(sessionKey reason startedAt expiresAt hardDeadline updatedAt rowVersion),
    "config" => ~w(key value updatedAt rowVersion),
    "host environment" => ~w(host harness name value valuePresent updatedAt rowVersion),
    "hosts" => ~w(host rowVersion),
    "identity" => ~w(name liveRevision state sessionRevisions staleness conflicts rowVersion),
    "kungfu" =>
      ~w(name purpose phrases rootArchetype installedRevision status documents rowVersion)
  }

  # Derived from the state resource declaration (priv/state_resources.json).
  @item_resource_aliases Tightbeam.StateResourceContract.item_resource_aliases()

  case Tightbeam.StateResourceContract.check_item_names(Map.keys(@item_field_order)) do
    :ok -> :ok
    {:error, reason} -> raise CompileError, description: "priv/state_resources.json: #{reason}"
  end

  # The normative R7/R7a value schema. Field order remains owned by
  # @item_field_order; these categories own JSON type and nullability.
  @item_wire_categories %{
    "provider accounts" => %{
      strings:
        ~w(id host provider harness label kind slot loginState loginReason identityKey identityReason),
      integers: ~w(signedInAt updatedAt rowVersion),
      booleans: ~w(enabled),
      nullable: ~w(identityKey identityReason signedInAt)
    },
    "account serving" => %{
      strings: ~w(harness host accountId reason previousAccountId),
      integers: ~w(revision sinceAt),
      booleans: [],
      nullable: ~w(accountId previousAccountId)
    },
    "account limits" => %{
      strings: ~w(id accountId identityKey scope resetSource standingId evidenceKind clearCause),
      integers: ~w(observedAt lastObservedAt resetAt evidenceTurnSeq clearedAt),
      booleans: [],
      nullable: ~w(identityKey resetAt evidenceTurnSeq clearedAt clearCause)
    },
    "work items" => %{
      strings:
        ~w(id title specRefName specRefSha256 ownerUserId state failReason closeReason routingWakeId slateWakeId createdByUser createdBySession),
      integers: ~w(createdInTurnSeq createdAt priority rowVersion),
      booleans: ~w(isBug createdContextKnown started running),
      nullable:
        ~w(specRefName specRefSha256 ownerUserId failReason closeReason routingWakeId slateWakeId createdByUser createdBySession createdInTurnSeq)
    },
    "assignments" => %{
      strings:
        ~w(id subject holderKey holderRole openedByUser openedBySession state outcome closedByUser closedBySession closedByProcess closingAttestId revocationReason workItemId reviewsAssignmentId parentAssignmentId holderHarness holderProvider effectKind derivedStatus),
      integers: ~w(openedAt closedAt rowVersion),
      booleans: ~w(holderFallback),
      nullable:
        ~w(holderRole openedByUser openedBySession outcome closedAt closedByUser closedBySession closedByProcess closingAttestId revocationReason workItemId reviewsAssignmentId parentAssignmentId holderHarness holderProvider)
    },
    "attests" => %{
      strings:
        ~w(id assignmentId kind verdictKind note bySession byUser producer producerCommand byHarness byProvider),
      integers: ~w(ts rowVersion),
      booleans: [],
      nullable:
        ~w(verdictKind note bySession byUser producer producerCommand byHarness byProvider commitRefs)
    },
    "wakes" => %{
      strings:
        ~w(wakeId sessionKey targetRole origin prompt consumer state reresolve reresolveSeed conditionKind conditionScope firedBy creatorSessionKey workItemId assignmentId class classElection deliveryRule deliveryStatus waitReason),
      integers:
        ~w(dueAt createdAt firedAt reresolveRung conditionAfterId canceledAt targetGate rowVersion),
      booleans: ~w(rumination digest summon),
      nullable:
        ~w(targetRole prompt firedAt reresolve reresolveSeed reresolveRung conditionKind conditionScope conditionAfterId firedBy creatorSessionKey workItemId assignmentId canceledAt class classElection deliveryRule deliveryStatus)
    },
    "turns" => %{
      strings:
        ~w(sessionKey messageId wakeId origin prompt roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness status owner requestRef error triggerSource accountId accountLabel holdIncidentId holdFailureClass holdRelease),
      integers:
        ~w(seq replyAttention adapterGen createdAt startedAt endedAt publishedAt batchMemberCount holdSince rowVersion),
      booleans: [],
      nullable:
        ~w(messageId wakeId roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness owner adapterGen requestRef error startedAt endedAt publishedAt triggerSource batchMemberCount holdIncidentId holdFailureClass)
    },
    "decision requests" => %{
      strings:
        ~w(id kind raiserId raiserSessionKey ownerUserId assignmentId expecterSessionKey expecterUserId deadlineWakeId statuteName question status decision rationale ruledBy withdrawnBy withdrawnReason askedOfRole answer answeredBy returnedBy returnReason),
      integers:
        ~w(lineageRung effortGeneration raisedAt deadlineAt ruledAt consumedAt withdrawnAt answeredAt returnedAt rowVersion),
      booleans: [],
      nullable:
        ~w(raiserId raiserSessionKey ownerUserId assignmentId expecterSessionKey expecterUserId deadlineWakeId statuteName decision rationale ruledBy ruledAt consumedAt withdrawnBy withdrawnReason withdrawnAt askedOfRole answer answeredBy answeredAt returnedBy returnReason returnedAt deadlineAt context)
    },
    "sessions" => %{
      strings:
        ~w(sessionKey displayName kind ownerUserId origin spawnedBy topologyParent handle archetype identityName identityRevision harness provider model thinkingLevel modelContext host state mechanicalStatus accountId accountLabel),
      integers: ~w(orderIndex clearedThroughSeq createdAt updatedAt rowVersion),
      booleans: ~w(isBuiltIn adopted),
      nullable:
        ~w(ownerUserId spawnedBy topologyParent handle identityName identityRevision provider model thinkingLevel modelContext host clearedThroughSeq overrides runningModel)
    },
    "roles" => %{
      strings: ~w(name boundSessionKey ownerUserId),
      integers: ~w(createdAt updatedAt rowVersion),
      booleans: [],
      nullable: ~w(boundSessionKey ownerUserId)
    },
    "users" => %{
      strings: ~w(userId),
      integers: ~w(createdAt rowVersion),
      booleans: ~w(isAdmin),
      nullable: []
    },
    "devices" => %{
      strings: ~w(deviceId userId claimedName status platform model),
      integers: ~w(createdAt rowVersion),
      booleans: [],
      nullable: ~w(claimedName platform model)
    },
    "harness processes" => %{
      strings: ~w(id host harness),
      integers: ~w(pid createdAt resolvedAt),
      booleans: [],
      nullable: ~w(pid resolvedAt)
    },
    "artifacts" => %{
      strings:
        ~w(artifactId kind title description createdBySession createdByProcess workItemId parentSession originPath contentSha256 recordedMessageId recordedTurnEvidence state home),
      integers: ~w(createdAt updatedAt rowVersion),
      booleans: [],
      nullable:
        ~w(description createdBySession createdByProcess parentSession contentSha256 recordedMessageId home)
    },
    "read markers" => %{
      strings: ~w(userId scopeKey),
      integers: ~w(updatedAt rowVersion),
      booleans: [],
      nullable: ~w(marker)
    },
    "transcript messages" => %{
      strings:
        ~w(id sessionKey role messageType content sender deviceId clientMessageId replyToMessageId replyToClientMessageId llmVisibleMessageId assignmentId jobRef harness provider model effort accountId accountLabel),
      integers: ~w(seq at attentionTier turnSeq rowVersion),
      booleans: ~w(turnIncludesHuman isBatchCarrier),
      nullable:
        ~w(sender deviceId clientMessageId replyToMessageId replyToClientMessageId assignmentId jobRef harness provider model effort turnSeq context)
    },
    "tool calls" => %{
      strings: ~w(id sessionKey harnessToolCallId title kind toolName status),
      integers: ~w(seq turnSeq afterMessageSeq startedAt endedAt rowVersion),
      booleans: [],
      nullable: ~w(toolName rawInput rawOutput content endedAt)
    },
    "turn events" => %{
      strings: ~w(id sessionKey kind messageId toolCallId accountId accountLabel),
      integers: ~w(turnSeq turnEventSeq rowVersion),
      booleans: [],
      nullable: ~w(messageId toolCallId content toolCall)
    },
    "condition facts" => %{
      strings: ~w(kind scope origin),
      integers: ~w(id ts rowVersion),
      booleans: [],
      nullable: ~w(scope)
    },
    "critical state" => %{
      strings: ~w(sessionKey reason),
      integers: ~w(startedAt expiresAt hardDeadline updatedAt rowVersion),
      booleans: [],
      nullable: []
    },
    "config" => %{
      strings: ~w(key value),
      integers: ~w(updatedAt rowVersion),
      booleans: [],
      nullable: ~w(value)
    },
    "host environment" => %{
      strings: ~w(host harness name value),
      integers: ~w(updatedAt rowVersion),
      booleans: ~w(valuePresent),
      nullable: ~w(value)
    },
    "hosts" => %{
      strings: ~w(host),
      integers: ~w(rowVersion),
      booleans: [],
      nullable: []
    },
    "identity" => %{
      strings: ~w(name liveRevision state),
      integers: ~w(rowVersion),
      booleans: [],
      nullable: []
    },
    "kungfu" => %{
      strings: ~w(name purpose rootArchetype installedRevision status),
      integers: ~w(rowVersion),
      booleans: [],
      nullable: ~w(installedRevision)
    }
  }

  @item_complex_types %{
    {"wakes", "waitOn"} => :json,
    {"work items", "waiting"} => :json,
    {"work items", "activeTurnSeqs"} => {:array, :positive_integer, :preserve},
    {"work items", "holders"} => {:array, :string, :sort},
    {"work items", "attestCounts"} => :json,
    {"work items", "verdictCounts"} => :json,
    {"work items", "effectiveCommitRefs"} => {:array, :commit_ref, :preserve},
    {"work items", "landings"} => {:array, :landing, :preserve},
    {"assignments", "files"} => {:array, :string, :preserve},
    {"attests", "commitRefs"} => {:array, :commit_ref, :preserve},
    {"attests", "fyi"} => {:array, :string, :preserve},
    {"assignments", "fyi"} => {:array, :string, :preserve},
    {"sessions", "fyi"} => {:array, :string, :preserve},
    {"decision requests", "options"} => {:array, :decision_option, :preserve},
    {"decision requests", "context"} => :json,
    {"sessions", "overrides"} => :session_overrides,
    {"sessions", "capabilities"} => :session_capabilities,
    {"sessions", "runningModel"} => :session_running_model,
    {"read markers", "marker"} => :read_marker,
    {"transcript messages", "attachments"} => {:array, :attachment, :preserve},
    {"transcript messages", "recordEventIds"} => {:array, :string, :sort},
    {"transcript messages", "marker"} => :transition_marker,
    {"transcript messages", "submitter"} => :submitter,
    {"transcript messages", "context"} => :json,
    {"tool calls", "rawInput"} => :json,
    {"tool calls", "rawOutput"} => :json,
    {"tool calls", "content"} => :json,
    {"tool calls", "truncated"} => {:array, :tool_call_truncation, :preserve},
    {"turn events", "content"} => :json,
    {"turn events", "toolCall"} => :json,
    {"identity", "sessionRevisions"} => :string_map,
    {"identity", "staleness"} => {:array, :string, :sort},
    {"identity", "conflicts"} => {:array, :string, :sort},
    {"kungfu", "phrases"} => {:array, :string, :sort},
    {"kungfu", "documents"} => {:array, :document, :sort_by_path}
  }

  @item_catalog_fields %{
    {"assignments", "holderHarness"} => :harness,
    {"assignments", "holderProvider"} => :provider,
    {"attests", "byHarness"} => :harness,
    {"attests", "byProvider"} => :provider,
    {"turns", "harness"} => :harness,
    {"turns", "model"} => :model,
    {"turns", "thinkingLevel"} => :effort,
    {"turns", "modelContext"} => :context,
    {"sessions", "harness"} => :harness,
    {"sessions", "provider"} => :provider,
    {"sessions", "model"} => :model,
    {"sessions", "thinkingLevel"} => :effort,
    {"sessions", "modelContext"} => :context,
    {"transcript messages", "harness"} => :harness,
    {"transcript messages", "provider"} => :provider,
    {"transcript messages", "model"} => :model,
    {"transcript messages", "effort"} => :effort,
    {"transcript messages", "context"} => :context,
    {"host environment", "harness"} => :harness
  }

  @item_enums %{
    {"work items", "state"} => ~w(open iceboxed closed failed),
    {"assignments", "state"} => ~w(open closed),
    {"assignments", "outcome"} => ~w(completed surrendered revoked),
    {"attests", "kind"} => ~w(progress completion surrender cannot-proceed verdict),
    {"wakes", "state"} => ~w(pending fired canceled),
    {"wakes", "deliveryStatus"} => ~w(queued running delivered canceled failed failed_unknown),
    {"wakes", "reresolve"} => ~w(lineage),
    {"wakes", "firedBy"} => ~w(condition fallback),
    {"wakes", "classElection"} => ~w(sender classifier batcher),
    {"turns", "status"} => ~w(queued running delivered canceled failed failed_unknown),
    {"decision requests", "kind"} => ~w(statute effort agent),
    {"decision requests", "status"} =>
      ~w(open answered returned ruled consumed withdrawn superseded),
    {"sessions", "kind"} => ~w(main dm custom),
    {"sessions", "state"} => ~w(active retired),
    {"sessions", "mechanicalStatus"} => ~w(idle running),
    {"devices", "status"} => ~w(allowlisted pending denied),
    {"harness processes", "state"} =>
      ~w(launching running park_requested closed_gracefully killed kill_failed exited),
    {"artifacts", "kind"} => ~w(spec report doc data other),
    {"artifacts", "recordedTurnEvidence"} => ~w(tool-call-observed session-concurrent none),
    {"artifacts", "state"} => ~w(in-workspace archived released),
    {"transcript messages", "role"} => ~w(user assistant),
    {"transcript messages", "attentionTier"} => [-1, 0, 1],
    {"tool calls", "status"} => ~w(pending in_progress completed failed),
    {"turn events", "kind"} => ~w(assistant.segment tool.started tool.ended),
    {"identity", "state"} => ~w(ready relearn_conflicted),
    {"kungfu", "status"} => ~w(available installed)
  }

  def query_work_item(db, selection, call) do
    {id, filters} = if is_map(selection), do: {nil, selection}, else: {selection, %{}}
    id_filter = if is_binary(id), do: "wi.id = ?1", else: "(?1 IS NULL OR wi.id = ?1)"
    {principal_kind, principal_id, is_admin} = detail_principal(call)
    principal = Map.get(call, :rest_principal)
    trace_core_detail(principal, {:au4_visibility, "work items"})
    id_filter = if is_map(selection), do: "?1 IS NULL", else: "wi.id = ?1"

    rows =
      with_read_transaction(db, fn txn ->
        observed_query(
          txn,
          principal,
          """
          SELECT wi.id, wi.title, wi.specRefName, wi.specRefSha256, wi.isBug,
                 wi.ownerUserId, wi.state, wi.failReason, wi.routingWakeId,
                 wi.slateWakeId, wi.createdByUser, wi.createdBySession,
                 wi.createdInTurnSeq, wi.createdContextKnown, wi.createdAt,
                 CASE WHEN p.workItemId IS NULL THEN
                   CAST(COALESCE((SELECT value FROM org_settings WHERE key='default-priority'),'4') AS INTEGER)
                 ELSE p.priority END,
                 COALESCE(v.rowVersion, wi.createdAt), wi.closeReason
          FROM work_items AS wi
          LEFT JOIN work_item_versions AS v ON v.workItemId = wi.id
          LEFT JOIN work_item_priorities AS p ON p.workItemId = wi.id
          WHERE #{id_filter} AND (
            ?2 = 1 OR
            (?3 = 'user' AND wi.ownerUserId = ?4) OR
            ?3 = 'session'
          )
          AND (?5 IS NULL OR wi.state = ?5)
          AND (?6 IS NULL OR wi.ownerUserId = ?6)
          AND (?7 IS NULL OR wi.createdBySession = ?7)
          AND (?8 IS NULL OR wi.createdByUser = ?8)
          AND (?9 IS NULL OR wi.isBug = ?9)
          AND (?10 IS NULL OR wi.specRefName = ?10)
          AND (?11 IS NULL OR EXISTS (
            SELECT 1 FROM assignments AS selected_holder
            WHERE selected_holder.workItemId = wi.id AND selected_holder.holderKey = ?11
          ))
          ORDER BY wi.createdAt, wi.id
          """,
          [
            id,
            bool_int(is_admin),
            principal_kind,
            principal_id,
            filters["state"],
            filters["ownerUserId"],
            filters["createdBySession"],
            filters["createdByUser"],
            filters["isBug"],
            filters["specRefName"],
            filters["holderKey"]
          ]
        )
        |> Enum.map(&work_item_query_row/1)
        |> then(&attach_work_item_summaries(txn, &1, selection, call))
        |> attach_active_turns(
          fn sql, params -> observed_query(txn, principal, sql, params) end,
          Map.get(call, :include_active_turn, false)
        )
      end)

    if is_map(selection), do: rows, else: List.first(rows)
  end

  @doc "Return one bounded, principal-visible work-item page in creation order."
  def query_work_item_page(db, filters, call, boundary, limit) do
    {principal_kind, principal_id, is_admin} = detail_principal(call)
    principal = Map.get(call, :rest_principal)
    trace_core_detail(principal, {:au4_visibility, "work items"})

    {visibility, visibility_params} =
      cond do
        is_admin ->
          {"1 = 1", []}

        principal_kind == "user" ->
          {"wi.ownerUserId = ?", [principal_id]}

        principal_kind == "session" ->
          {"1 = 1", []}
      end

    {where, params} =
      append_work_item_filters(
        visibility,
        visibility_params,
        filters
      )

    {source, params} =
      case filters["ids"] do
        nil ->
          {"work_items AS wi", params}

        ids ->
          {"json_each(?) AS selected_ids CROSS JOIN work_items AS wi ON wi.id = selected_ids.value",
           [JSON.encode!(ids) | params]}
      end

    select_from = """
    SELECT wi.id, wi.title, wi.specRefName, wi.specRefSha256, wi.isBug,
           wi.ownerUserId, wi.state, wi.failReason, wi.routingWakeId,
           wi.slateWakeId, wi.createdByUser, wi.createdBySession,
           wi.createdInTurnSeq, wi.createdContextKnown, wi.createdAt,
           CASE WHEN p.workItemId IS NULL THEN
             CAST(COALESCE((SELECT value FROM org_settings WHERE key='default-priority'),'4') AS INTEGER)
           ELSE p.priority END,
           COALESCE(v.rowVersion, wi.createdAt), wi.closeReason
    FROM #{source}
    LEFT JOIN work_item_versions AS v ON v.workItemId = wi.id
    LEFT JOIN work_item_priorities AS p ON p.workItemId = wi.id
    """

    probe_from =
      source <>
        " LEFT JOIN work_item_versions AS v ON v.workItemId = wi.id " <>
        "LEFT JOIN work_item_priorities AS p ON p.workItemId = wi.id"

    case DB.read_transaction(db, fn txn ->
           query = fn sql, query_params -> observed_query(txn, principal, sql, query_params) end

           page =
             Keyset.page(
               query,
               select_from,
               probe_from,
               where,
               params,
               ["wi.createdAt", "wi.id"],
               boundary,
               limit,
               fn row -> [Enum.at(row, 14), hd(row)] end
             )

           rows =
             page.rows
             |> Enum.map(&work_item_query_row/1)
             |> then(&WorkItemSummary.attach_many(txn, &1))
             |> attach_active_turns(query, Map.get(call, :include_active_turn, false))

           %{page | rows: rows}
         end) do
      {:ok, page} ->
        %{
          rows: page.rows,
          has_more_before: page.has_more_before,
          has_more_after: page.has_more_after
        }

      {:error, error} ->
        raise error
    end
  end

  defp attach_active_turns(rows, _query, false), do: rows
  defp attach_active_turns([], _query, true), do: []

  defp attach_active_turns(rows, query, true) do
    ids = rows |> Enum.map(& &1.id) |> JSON.encode!()

    matches =
      query.(
        """
        WITH running AS MATERIALIZED (
          SELECT t.seq, t.assignmentId, t.jobRef
          FROM turns AS t INDEXED BY turns_pending
          WHERE t.status IN ('queued', 'running') AND t.status = 'running'
          LIMIT ?3
        ), budget AS (
          SELECT COUNT(*) < ?3 AS within_limit FROM running
        )
        SELECT workItemId, seq
        FROM (
          SELECT r.jobRef AS workItemId, r.seq,
                 ROW_NUMBER() OVER (PARTITION BY r.jobRef ORDER BY r.seq) AS position
          FROM budget
          CROSS JOIN running AS r
          CROSS JOIN assignments AS a
          WHERE budget.within_limit
            AND r.jobRef IN (SELECT value FROM json_each(?1))
            AND a.id = r.assignmentId
            AND a.workItemId = r.jobRef
            AND a.state = 'open'
        )
        WHERE position <= ?2
        UNION ALL
        SELECT NULL, NULL FROM budget WHERE NOT within_limit
        """,
        [ids, @active_turn_seq_limit + 1, @running_turn_scan_limit + 1]
      )

    case matches do
      [[nil, nil]] ->
        rows

      matches ->
        active = Enum.group_by(matches, fn [id, _seq] -> id end, fn [_id, seq] -> seq end)

        Enum.map(rows, fn row ->
          seqs = Map.get(active, row.id, [])

          # An incomplete set could let an end event clear the pill too soon.
          if length(seqs) <= @active_turn_seq_limit and
               Enum.all?(seqs, &(&1 > 0 and &1 <= @max_wire_turn_seq)) do
            Map.put(row, :active_turn_seqs, Enum.sort(seqs))
          else
            row
          end
        end)
    end
  end

  defp attach_work_item_summaries(txn, rows, selection, call) do
    case Map.get(call, :work_item_summary_fields_by_id) do
      fields_by_id when is_map(fields_by_id) ->
        Enum.map(rows, fn row ->
          WorkItemSummary.attach_fields(row, Map.fetch!(fields_by_id, row.id))
        end)

      _ ->
        if Map.get(call, :include_work_item_summary, not is_map(selection)) do
          WorkItemSummary.attach_many(txn, rows)
        else
          rows
        end
    end
  end

  def query_assignment(db, id, call) do
    {principal_kind, principal_id, is_admin} = detail_principal(call)
    principal = Map.get(call, :rest_principal)
    trace_core_detail(principal, {:au4_visibility, "assignments"})

    {visibility, visibility_params} =
      assignment_collection_scope(%{
        kind: principal_kind,
        id: principal_id,
        is_admin: is_admin
      })

    case observed_query(
           db,
           principal,
           @assignment_select <> " WHERE a.id = ? AND (" <> visibility <> ")",
           [id | visibility_params]
         ) do
      [row] -> assignment_query_row(row)
      [] -> nil
    end
  end

  @doc "Basic state of the named work items a REST principal can read; no counts."
  def query_work_item_states(txn, ids, principal) do
    {kind, id, is_admin} = detail_principal(%{rest_principal: principal})

    observed_query(
      txn,
      principal,
      """
      SELECT wi.id, wi.title, wi.state, COALESCE(v.rowVersion, wi.createdAt),
        EXISTS(SELECT 1 FROM assignments a WHERE a.workItemId = wi.id),
        (SELECT json_group_array(holderKey) FROM (
          SELECT DISTINCT a.holderKey FROM assignments a
          WHERE a.workItemId = wi.id AND a.state = 'open' ORDER BY a.holderKey
        ))
      FROM json_each(?1) AS named
      CROSS JOIN work_items AS wi ON wi.id = named.value
      LEFT JOIN work_item_versions AS v ON v.workItemId = wi.id
      WHERE ?2 = 1 OR (?3 = 'user' AND wi.ownerUserId = ?4) OR ?3 = 'session'
      """,
      [JSON.encode!(ids), bool_int(is_admin), kind, id]
    )
    |> Map.new(fn [id, title, state, version, started, holders] ->
      holders = JSON.decode!(holders)

      {id,
       %{
         id: id,
         title: title,
         state: state,
         rowVersion: version,
         started: started == 1,
         held: holders != [],
         holders: holders
       }}
    end)
  end

  @doc "The named assignments a REST principal can read, with the item each belongs to."
  def query_assignment_items(_txn, [], _principal), do: %{}

  def query_assignment_items(txn, ids, principal) do
    {kind, id, is_admin} = detail_principal(%{rest_principal: principal})

    {visibility, params} =
      assignment_collection_scope(%{kind: kind, id: id, is_admin: is_admin})

    observed_query(
      txn,
      principal,
      "SELECT a.id, a.workItemId, a.state FROM json_each(?) AS named " <>
        "CROSS JOIN assignments a ON a.id = named.value " <>
        "LEFT JOIN work_items wi ON wi.id = a.workItemId WHERE " <> visibility,
      [JSON.encode!(ids) | params]
    )
    |> Map.new(fn [id, work_item_id, state] ->
      {id, %{id: id, workItemId: work_item_id, state: state}}
    end)
  end

  @doc "Return one bounded page of assignments visible to a REST principal."
  def query_assignments_page(db, principal, boundary, limit) do
    trace_core_detail(principal, {:au4_visibility, "assignments"})
    {where, params} = assignment_collection_scope(principal)

    with_read_transaction(db, fn txn ->
      query = fn sql, query_params -> observed_query(txn, principal, sql, query_params) end

      Keyset.page(
        query,
        @assignment_select,
        @assignment_probe_from,
        where,
        params,
        ["a.openedAt", "a.id"],
        boundary,
        limit,
        fn row -> [Enum.at(row, 7), hd(row)] end
      )
    end)
    |> then(fn page -> %{rows: Enum.map(page.rows, &assignment_query_row/1), flags: page} end)
  end

  def query_wake(db, %{key: id, principal: principal}) do
    detail_selection(db, "wakes", principal, &wake_projection_in_txn(&1, id))
    |> then(fn row ->
      with_read_transaction(db, &Tightbeam.WaitLinks.project_wake(&1, row, principal))
    end)
  end

  def query_wake(db, id) do
    case DB.read_transaction(db, &wake_projection_in_txn(&1, id)) do
      {:ok, wake} -> wake
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  @doc "Return one bounded page of wakes visible to a REST principal."
  def query_wakes_page(db, principal, boundary, limit) do
    trace_core_detail(principal, {:au4_visibility, "wakes"})
    {where, params} = wake_collection_scope(principal)

    with_read_transaction(db, fn txn ->
      query = fn sql, query_params -> observed_query(txn, principal, sql, query_params) end

      page =
        Keyset.page(
          query,
          "SELECT createdAt, wakeId FROM wakes",
          "wakes",
          where,
          params,
          ["createdAt", "wakeId"],
          boundary,
          limit,
          fn [created_at, wake_id] -> [created_at, wake_id] end
        )

      %{
        page
        | rows:
            Enum.map(page.rows, fn [_created_at, wake_id] ->
              Tightbeam.WaitLinks.project_wake(
                txn,
                Wakes.delivery_projection_in_txn(txn, wake_id),
                principal
              )
            end)
      }
    end)
    |> then(fn page -> %{rows: page.rows, flags: page} end)
  end

  defp wake_projection_in_txn(txn, id),
    do: Wakes.delivery_projection_in_txn(txn, id)

  def query_session(
        db,
        %{key: id, principal: %{kind: kind, id: principal_id, is_admin: is_admin} = principal}
      )
      when is_binary(id) and kind in ["user", "session"] and is_binary(principal_id) and
             is_boolean(is_admin) do
    trace_core_detail(principal, {:au4_visibility, "sessions"})

    case observed_query(
           db,
           principal,
           session_select(db) <>
             """
              WHERE sessions.sessionKey = ?1 AND (
                ?2 = 1 OR
                ?3 = 'session' OR
                (?3 = 'user' AND sessions.ownerUserId = ?4)
              )
             """,
           [id, if(is_admin, do: 1, else: 0), kind, principal_id]
         ) do
      [row] -> session_query_row(row)
      [] -> nil
    end
  end

  @doc "Return the session rows visible to a REST principal, in creation order."
  def query_sessions(
        db,
        %{kind: kind, id: principal_id, is_admin: is_admin} = principal
      )
      when kind in ["user", "session"] and is_binary(principal_id) and is_boolean(is_admin) do
    trace_core_detail(principal, {:au4_visibility, "sessions"})

    observed_query(
      db,
      principal,
      session_select(db) <>
        """
         WHERE (
           ?1 = 1 OR
           ?2 = 'session' OR
           (?2 = 'user' AND sessions.ownerUserId = ?3)
         )
         ORDER BY sessions.createdAt ASC, sessions.sessionKey ASC
        """,
      [if(is_admin, do: 1, else: 0), kind, principal_id]
    )
    |> Enum.map(&session_query_row/1)
  end

  @doc "Return all visible session message high-water marks using indexed latest-row seeks."
  def query_session_message_sequences(db, principal) do
    {where, params} =
      cond do
        principal.kind == "observer" -> {"1", []}
        principal.is_admin -> {"1", []}
        principal.kind == "session" -> {"1", []}
        true -> {"sessions.ownerUserId = ?", [principal.id]}
      end

    observed_query(
      db,
      principal,
      """
      SELECT sessions.sessionKey,
             COALESCE((SELECT m.seq FROM messages AS m
                       WHERE m.sessionKey = sessions.sessionKey
                       ORDER BY m.seq DESC LIMIT 1), 0)
      FROM sessions
      WHERE #{where}
      ORDER BY sessions.sessionKey ASC
      """,
      params
    )
    |> Enum.map(fn [key, seq] -> %{"sessionKey" => key, "latestMessageSeq" => seq} end)
  end

  @doc "Return a bounded page of sessions visible to one REST principal."
  def query_sessions_page(db, principal, boundary, limit, archetypes \\ nil) do
    trace_core_detail(principal, {:au4_visibility, "sessions"})

    {visibility_where, visibility_params} =
      cond do
        principal.kind == "observer" -> {nil, []}
        principal.is_admin -> {nil, []}
        principal.kind == "session" -> {nil, []}
        true -> {"sessions.ownerUserId = ?", [principal.id]}
      end

    {where, params} = sessions_page_filter(visibility_where, visibility_params, archetypes)

    case DB.read_transaction(db, fn txn ->
           query = fn sql, query_params -> observed_query(txn, principal, sql, query_params) end

           Keyset.page(
             query,
             session_select(txn),
             "sessions",
             where,
             params,
             ["sessions.createdAt", "sessions.sessionKey"],
             boundary,
             limit,
             fn row -> [Enum.at(row, 22), hd(row)] end
           )
         end) do
      {:ok, page} -> %{rows: Enum.map(page.rows, &session_query_row/1), flags: page}
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  defp sessions_page_filter(where, params, archetypes)
       when is_list(archetypes) and archetypes != [] do
    archetype_where =
      archetypes
      |> Enum.map_join(" OR ", fn _ -> "sessions.archetype = ?" end)
      |> then(&("(" <> &1 <> ")"))

    where =
      if is_binary(where),
        do: "(" <> where <> ") AND " <> archetype_where,
        else: archetype_where

    {where, params ++ archetypes}
  end

  defp sessions_page_filter(where, params, _archetypes), do: {where, params}

  def query_session(db, id) when is_binary(id) do
    case query(db, session_select(db) <> " WHERE sessions.sessionKey = ?1", [id]) do
      [row] -> session_query_row(row)
      [] -> nil
    end
  end

  @doc "Return the complete transcript projection for one session."
  def query_messages_for_session(source, session_key) do
    with_read_transaction(source, fn txn ->
      txn
      |> query(message_select(txn) <> " WHERE m.sessionKey = ?1 ORDER BY m.seq ASC", [session_key])
      |> Enum.map(&message_row/1)
      |> with_replaced_wake_record_events(txn)
    end)
  end

  @doc "Return one bounded page of the retained transcript for a session."
  def query_messages_for_session_page(source, session_key, boundary, limit) do
    with_read_transaction(source, fn txn ->
      query = fn sql, params -> query(txn, sql, params) end

      Keyset.page(
        query,
        message_select(txn),
        "messages AS m",
        "m.sessionKey = ?",
        [session_key],
        ["m.seq"],
        boundary,
        limit,
        fn [seq | _] -> [seq] end
      )
      |> then(fn page ->
        rows =
          page.rows
          |> Enum.map(&message_row/1)
          |> with_replaced_wake_record_events(txn)

        %{rows: rows, flags: page}
      end)
    end)
  end

  # A batch digest's turn also carries the record events of the wakes it
  # replaced. They are read for all of a page's turns in one pass over
  # wake_cancellations: that table has no index on replacementWakeId, so the
  # per-message lookup this replaces scanned the whole table once per message.
  # The merged list is the same distinct, sorted list the per-message lookup
  # produced.
  defp with_replaced_wake_record_events(rows, txn) do
    seqs = rows |> Enum.map(& &1.turn_seq) |> Enum.filter(&is_integer/1) |> Enum.uniq()

    wake_by_seq =
      if seqs == [],
        do: %{},
        else:
          txn
          |> query(
            "SELECT seq, wakeId FROM turns " <>
              "WHERE seq IN (SELECT value FROM json_each(?1)) AND wakeId IS NOT NULL",
            [JSON.encode!(seqs)]
          )
          |> Map.new(fn [seq, wake_id] -> {seq, wake_id} end)

    members =
      if wake_by_seq == %{},
        do: %{},
        else:
          txn
          |> query(
            """
            SELECT cancellation.replacementWakeId, member_id.value
            FROM wake_cancellations AS cancellation
            JOIN wakes AS member_wake ON member_wake.wakeId = cancellation.wakeId
            CROSS JOIN json_each(COALESCE(member_wake.recordEventIds, '[]')) AS member_id
            WHERE cancellation.replacementWakeId IN (SELECT value FROM json_each(?1))
            """,
            [JSON.encode!(Map.values(wake_by_seq))]
          )
          |> Enum.group_by(&hd/1, &List.last/1)

    Enum.map(rows, fn row ->
      case Map.get(members, Map.get(wake_by_seq, row.turn_seq)) do
        nil ->
          row

        extra ->
          %{row | record_event_ids: Enum.sort(Enum.uniq(row.record_event_ids ++ extra))}
      end
    end)
  end

  @doc "Return one bounded page of active record events tied to a session."
  def query_record_events_for_session_page(source, session_key, boundary, limit),
    do: Tightbeam.RecordEvents.query_for_session_page(source, session_key, boundary, limit)

  @doc false
  def record_event(item) when is_map(item), do: item

  @doc "Return one bounded page of visible tool-call records for a session."
  def query_tool_calls_for_session_page(
        source,
        session_key,
        boundary,
        limit,
        after_message_seq_from,
        after_message_seq_to
      ) do
    page =
      Tightbeam.ToolCalls.page_for_session(
        source,
        session_key,
        boundary,
        limit,
        after_message_seq_from,
        after_message_seq_to
      )

    %{rows: page.rows, flags: page.flags}
  end

  @doc "Return one bounded page of a session's ordered turn events."
  def query_turn_events_for_session_page(source, session_key, boundary, limit, turn_seq_filter) do
    page =
      Tightbeam.TurnEvents.page_for_session(
        source,
        session_key,
        boundary,
        limit,
        turn_seq_filter
      )

    %{rows: page.rows, flags: page.flags}
  end

  @doc "Return one tool-call record under the transcript-message AU4 detail grant."
  def query_tool_call(source, %{key: {session_key, id}, principal: principal}) do
    detail_selection(source, "transcript messages", principal, fn txn ->
      case Tightbeam.ToolCalls.query_by_id_in_txn(txn, session_key, id) do
        %{session_key: ^session_key} = row -> row
        _ -> nil
      end
    end)
  end

  def query_tool_call(source, id) when is_binary(id),
    do: Tightbeam.ToolCalls.query_by_id(source, id)

  @doc false
  def query_tool_call_for_rebuild(source, id),
    do: Tightbeam.ToolCalls.query_for_rebuild(source, id)

  @doc "Return one turn event under the transcript-message AU4 detail grant."
  def query_turn_event(source, %{key: {session_key, id}, principal: principal}) do
    detail_selection(source, "transcript messages", principal, fn txn ->
      case Tightbeam.TurnEvents.query_by_id_in_txn(txn, session_key, id) do
        %{session_key: ^session_key} = row -> row
        _ -> nil
      end
    end)
  end

  def query_turn_event(source, id) when is_binary(id),
    do: Tightbeam.TurnEvents.query_by_id(source, id)

  @doc false
  def query_turn_event_for_rebuild(source, id),
    do: Tightbeam.TurnEvents.query_for_rebuild(source, id)

  @doc "Return the complete wake projection for one session."
  def query_wakes_for_session(db, session_key),
    do: Wakes.list_for_session(db, session_key)

  def query_wakes_for_session_page(db, session_key, boundary, limit),
    do: Wakes.list_for_session_page(db, session_key, boundary, limit)

  @doc "Return the complete turn projection for one session."
  def query_turns_for_session(source, session_key) do
    source
    |> query(turn_select(source) <> " WHERE t.sessionKey = ?1 ORDER BY t.seq ASC", [session_key])
    |> Enum.map(&turn_row/1)
  end

  @doc "Return the queued and running turns for one session."
  def query_active_turns_for_session(source, session_key) do
    source
    |> query(
      turn_select(source) <>
        " WHERE t.sessionKey = ?1 AND t.status IN ('queued','running') ORDER BY t.seq ASC",
      [session_key]
    )
    |> Enum.map(&turn_row/1)
  end

  @doc "Return one bounded page of a session's turn history."
  def query_turns_for_session_page(source, session_key, boundary, limit) do
    with_read_transaction(source, fn txn ->
      query = fn sql, params -> query(txn, sql, params) end

      Keyset.page(
        query,
        turn_select(txn),
        "turns AS t",
        "t.sessionKey = ?",
        [session_key],
        ["t.seq"],
        boundary,
        limit,
        fn [seq | _] -> [seq] end
      )
    end)
    |> then(fn page -> %{rows: Enum.map(page.rows, &turn_row/1), flags: page} end)
  end

  @doc "Return one bounded page of turns visible to a REST principal."
  def query_turns_page(db, principal, boundary, limit) do
    trace_core_detail(principal, {:au4_visibility, "turns"})

    {where, params} =
      cond do
        principal.is_admin ->
          {nil, []}

        principal.kind == "session" ->
          {nil, []}

        true ->
          {
            "EXISTS (SELECT 1 FROM sessions AS s " <>
              "WHERE s.sessionKey = t.sessionKey AND s.ownerUserId = ?)",
            [principal.id]
          }
      end

    with_read_transaction(db, fn txn ->
      query = fn sql, query_params -> observed_query(txn, principal, sql, query_params) end

      page =
        Keyset.page(
          query,
          turn_select(txn),
          "turns AS t",
          where,
          params,
          ["t.seq"],
          boundary,
          limit,
          fn [seq | _] -> [seq] end
        )

      %{page | rows: Enum.map(page.rows, &turn_row/1)}
    end)
    |> then(fn page -> %{rows: page.rows, flags: page} end)
  end

  defp session_query_row([
         session_key,
         display_name,
         kind,
         order_index,
         is_built_in,
         adopted,
         owner_user_id,
         origin,
         spawned_by,
         handle,
         archetype,
         overrides,
         identity_name,
         identity_revision,
         harness,
         provider,
         model,
         thinking_level,
         model_context,
         host,
         cleared_through_seq,
         state,
         created_at,
         updated_at,
         mechanical_status,
         row_version,
         running_model_id,
         running_model_label,
         running_model_harness,
         topology_parent,
         fyi,
         account_id,
         account_label
       ]) do
    %{
      session_key: session_key,
      display_name: display_name,
      kind: kind,
      order_index: order_index,
      is_built_in: is_built_in == 1,
      adopted: adopted == 1,
      owner_user_id: owner_user_id,
      origin: origin,
      spawned_by: spawned_by,
      topology_parent: topology_parent,
      handle: handle,
      archetype: archetype,
      overrides: if(is_binary(overrides), do: JSON.decode!(overrides), else: overrides),
      identity_name: identity_name,
      identity_revision: identity_revision,
      harness: harness,
      provider: provider,
      model: model,
      thinking_level: thinking_level,
      model_context: model_context,
      host: host,
      cleared_through_seq: cleared_through_seq,
      state: state,
      created_at: created_at,
      updated_at: updated_at,
      mechanical_status: mechanical_status,
      row_version: row_version,
      running_model:
        running_model_id &&
          %{id: running_model_id, label: running_model_label, harness: running_model_harness},
      fyi: record_fyi(fyi)
    }
    |> put_turn_account(account_id, account_label)
  end

  def query_role(db, %{key: id, principal: principal}) do
    detail_selection(db, "roles", principal, fn txn -> role_query(txn, id) end)
  end

  def query_role(db, id) when is_binary(id), do: role_query(db, id)

  defp role_query(db, id) do
    case query(
           db,
           "SELECT name, boundSessionKey, ownerUserId, createdAt, updatedAt FROM roles WHERE name = ?1",
           [id]
         ) do
      [[name, bound_session_key, owner_user_id, created_at, updated_at]] ->
        %{
          name: name,
          bound_session_key: bound_session_key,
          owner_user_id: owner_user_id,
          created_at: created_at,
          updated_at: updated_at
        }

      [] ->
        nil
    end
  end

  def query_artifact(db, %{collection: request}) do
    principal = request.principal
    visibility = StateVisibility.artifact_collection_scope(principal)

    case DB.read_transaction(db, fn txn ->
           txn = Txn.observe_queries(txn, Map.get(principal, :core_detail_trace))

           page =
             Artifacts.collection_page_in_txn(
               txn,
               request.filters,
               visibility,
               request.boundary,
               request.limit
             )

           unless Enum.all?(page.rows, fn row ->
                    StateVisibility.core_detail_visible?(txn, "artifacts", row, principal)
                  end) do
             raise ArgumentError, "artifact collection visibility selection drift"
           end

           %{
             rows: page.rows,
             has_more_before: page.has_more_before,
             has_more_after: page.has_more_after
           }
         end) do
      {:ok, page} -> page
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  def query_artifact(db, %{key: id, principal: principal}) do
    detail_selection(db, "artifacts", principal, &Artifacts.canonical_in_txn(&1, id))
  end

  def query_artifact(%Txn{} = txn, id), do: Artifacts.canonical_in_txn(txn, id)

  def query_artifact(db, id) do
    case DB.read_transaction(db, &Artifacts.canonical_in_txn(&1, id)) do
      {:ok, row} -> row
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  def query_attest(db, %{collection: request}) do
    principal = request.principal

    case DB.read_transaction(db, fn txn ->
           txn = Txn.observe_queries(txn, Map.get(principal, :core_detail_trace))

           case query_assignment(txn, request.parent_id, %{rest_principal: principal}) do
             nil ->
               :not_found

             _assignment ->
               page =
                 Assignments.list_attests(txn, %{
                   assignment_id: request.parent_id,
                   filters: request.filters,
                   boundary: request.boundary,
                   limit: request.limit
                 })

               if Enum.all?(page.rows, fn row ->
                    StateVisibility.core_detail_visible?(txn, "attests", row, principal)
                  end) do
                 {:ok,
                  %{
                    rows: page.rows,
                    has_more_before: page.has_more_before,
                    has_more_after: page.has_more_after
                  }}
               else
                 :not_found
               end
           end
         end) do
      {:ok, result} -> result
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  def query_attests(db, %{collection: request}) do
    principal = request.principal

    case DB.read_transaction(db, fn txn ->
           txn = Txn.observe_queries(txn, Map.get(principal, :core_detail_trace))

           Assignments.list_attests(txn, %{
             filters: request.filters,
             principal: principal,
             boundary: request.boundary,
             limit: request.limit
           })
         end) do
      {:ok, page} -> page
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  def query_attest(db, %{key: id, principal: principal}) do
    detail_selection(db, "attests", principal, fn txn -> query_attest(txn, id) end)
  end

  def query_attest(db, id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT id, assignmentId, kind, verdictKind, note, bySession, byUser,
               producer, producerCommand, byHarness, byProvider, commitRefs, ts
        FROM attests WHERE id = ?1
        """,
        [id]
      )

    case rows do
      [
        [
          id,
          assignment_id,
          kind,
          verdict_kind,
          note,
          by_session,
          by_user,
          producer,
          producer_command,
          by_harness,
          by_provider,
          commit_refs,
          ts
        ]
      ] ->
        %{
          id: id,
          assignment_id: assignment_id,
          kind: kind,
          verdict_kind: verdict_kind,
          note: note,
          by_session: by_session,
          by_user: by_user,
          producer: producer,
          producer_command: producer_command,
          by_harness: by_harness,
          by_provider: by_provider,
          commit_refs: if(is_binary(commit_refs), do: JSON.decode!(commit_refs), else: nil),
          fyi: Map.get(Tightbeam.RecordFyis.list_many(db, "attest", [id]), id, []),
          ts: ts
        }

      [] ->
        nil
    end
  end

  def query_condition_fact(db, %{key: id, principal: principal}) do
    detail_selection(db, "condition facts", principal, fn txn ->
      query_condition_fact(txn, id)
    end)
  end

  def query_condition_fact(db, id) do
    {:ok, rows} =
      DB.query(db, "SELECT id, ts, kind, scope, origin FROM condition_facts WHERE id = ?1", [id])

    case rows do
      [[id, ts, kind, scope, origin]] ->
        %{id: id, ts: ts, kind: kind, scope: scope, origin: origin}

      [] ->
        nil
    end
  end

  # The user message owns its original turn and an assistant reply points
  # back to it. Health redelivery retains the source even after re-arming.
  # Assignment repair lineage leads from that source to the original turn.
  # Distinct direct and wake/client associations still require one owner.
  def query_message(source, %{key: {session_key, id}, principal: principal}) do
    detail_selection(source, "transcript messages", principal, fn txn ->
      case query_message(txn, id) do
        %{session_key: ^session_key} = row -> row
        _ -> nil
      end
    end)
  end

  def query_message(source, id) do
    with_read_transaction(source, fn txn ->
      case query(txn, message_select(txn) <> " WHERE m.id = ?1", [id]) do
        [row] -> [message_row(row)] |> with_replaced_wake_record_events(txn) |> hd()
        [] -> nil
        _rows -> raise ArgumentError, "transcript message resolves to more than one turn"
      end
    end)
  end

  @doc false
  def message_query_plan(source, id) do
    query(source, "EXPLAIN QUERY PLAN " <> message_select(source) <> " WHERE m.id = ?1", [id])
  end

  def query_device(db, %{key: id, principal: principal}) do
    detail_selection(db, "devices", principal, &Devices.detail_in_txn(&1, id))
  end

  def query_device(db, id) do
    case Devices.by_id(db, id) do
      nil -> nil
      device -> Map.put(device, :row_version, Devices.version(db, id) || device.created_at)
    end
  end

  @doc "Canonical config detail query; accepts the DB owner or its live transaction."
  def query_config(source, key) do
    case query(
           source,
           """
           SELECT s.key, s.value, s.updatedAt, v.rowVersion
           FROM org_settings AS s
           JOIN admin_projection_versions AS v
             ON v.resource = 'config' AND v.primaryKey = s.key
           WHERE s.key = ?1
             AND s.key NOT GLOB 'record-event-feed-activation:*'
           """,
           [key]
         ) do
      [[row_key, value, updated_at, row_version]] ->
        %{
          key: row_key,
          value:
            if(row_key in ~w(default-archetype account-switching:claude account-switching:codex),
              do: value,
              else: nil
            ),
          updated_at: updated_at,
          row_version: row_version
        }

      [] ->
        nil
    end
  end

  @doc "Canonical host-environment detail query. It never selects the secret value table."
  def query_host_environment(source, %{key: {host, harness, name}}) do
    query_host_environment(source, host, harness, name)
  end

  def query_host_environment(source, filters) when is_map(filters) do
    host = filters[:host] || filters["host"]
    harness = filters[:harness] || filters["harness"]
    name = filters[:name] || filters["name"]

    {where, params} =
      [
        {"host", host},
        {"harness", harness},
        {"name", name}
      ]
      |> Enum.reject(fn {_field, value} -> is_nil(value) end)
      |> Enum.with_index(1)
      |> Enum.map_reduce([], fn {{field, value}, index}, params ->
        {"#{field} = ?#{index}", params ++ [value]}
      end)
      |> then(fn {clauses, params} ->
        suffix = if clauses == [], do: "", else: " WHERE " <> Enum.join(clauses, " AND ")
        {suffix, params}
      end)

    query(
      source,
      """
      SELECT host, harness, name, valuePresent, updatedAt, rowVersion
      FROM host_environment_projection#{where}
      ORDER BY host, harness, name
      """,
      params
    )
    |> Enum.map(fn [row_host, row_harness, row_name, value_present, updated_at, row_version] ->
      %{
        host: row_host,
        harness: row_harness,
        name: row_name,
        value: nil,
        value_present: value_present == 1,
        updated_at: updated_at,
        row_version: row_version
      }
    end)
  end

  def query_host_environment(source, host, harness, name) do
    case query(
           source,
           """
           SELECT host, harness, name, valuePresent, updatedAt, rowVersion
           FROM host_environment_projection
           WHERE host = ?1 AND harness = ?2 AND name = ?3
           """,
           [host, harness, name]
         ) do
      [[row_host, row_harness, row_name, value_present, updated_at, row_version]] ->
        %{
          host: row_host,
          harness: row_harness,
          name: row_name,
          value: nil,
          value_present: value_present == 1,
          updated_at: updated_at,
          row_version: row_version
        }

      [] ->
        nil
    end
  end

  @doc "Canonical host detail query. No connection or filesystem field is selected."
  def query_host(source, host) do
    case query(
           source,
           """
           SELECT h.name, v.rowVersion
           FROM hosts AS h
           JOIN admin_projection_versions AS v
             ON v.resource = 'hosts' AND v.primaryKey = h.name
           WHERE h.name = ?1
           """,
           [host]
         ) do
      [[name, row_version]] -> %{host: name, row_version: row_version}
      [] -> nil
    end
  end

  @doc "Canonical user detail query shared by user.added and user.promoted."
  def query_user(source, id) do
    case query(
           source,
           """
           SELECT u.userId, u.isAdmin, u.createdAt, v.rowVersion
           FROM users AS u
           JOIN admin_projection_versions AS v
             ON v.resource = 'users' AND v.primaryKey = u.userId
           WHERE u.userId = ?1
           """,
           [id]
         ) do
      [[user_id, is_admin, created_at, row_version]] ->
        %{
          user_id: user_id,
          is_admin: is_admin == 1,
          created_at: created_at,
          row_version: row_version
        }

      [] ->
        nil
    end
  end

  @doc "Canonical served-identity detail query. Only a committed stamp is readable."
  def query_identity(source, "served"),
    do: AdminProjection.stamped_item(source, "identity", "served")

  def query_identity(_source, _name), do: nil

  @doc "Canonical kungfu detail query. Only a committed stamp is readable."
  def query_kungfu(source, name), do: AdminProjection.stamped_item(source, "kungfu", name)

  @doc false
  def identity_snapshot(db, base_dir) do
    status = Identity.status(base_dir)
    live = status.live_revision

    {:ok, rows} =
      DB.query(
        db,
        "SELECT sessionKey, identityRevision FROM sessions WHERE state='active' AND identityRevision IS NOT NULL"
      )

    session_revisions = Map.new(rows, fn [key, revision] -> {key, revision} end)

    %{
      "name" => "served",
      "liveRevision" => live,
      "state" => state_name(status.state),
      "sessionRevisions" => session_revisions,
      "staleness" =>
        session_revisions
        |> Enum.flat_map(fn {session_key, revision} ->
          if revision == live, do: [], else: [session_key]
        end)
        |> Enum.sort(),
      "conflicts" => Enum.sort(status.conflicting_paths)
    }
  end

  @doc false
  def kungfu_snapshot(base_dir, name), do: Identity.public_kungfu(base_dir, name)

  @doc false
  def kungfu_names(base_dir), do: Identity.public_kungfu_names(base_dir)

  def query_read_marker(db, %{key: scope_key, principal: principal}, _opts) do
    user_id = if principal.kind == "user", do: principal.id, else: nil

    detail_selection(db, "read markers", principal, fn txn ->
      ReadMarkers.get_in_txn(txn, user_id, scope_key)
    end)
  end

  @doc "Return one bounded page of read markers for the selected user or all markers for an observer."
  def query_read_markers_page(db, principal, boundary, limit),
    do: query_read_markers_page(db, principal, nil, boundary, limit)

  def query_read_markers_page(db, %{kind: "observer"} = principal, scope_key, boundary, limit) do
    {where, params} = marker_scope_filter(scope_key)
    query_read_markers_page(db, principal, where, params, boundary, limit)
  end

  def query_read_markers_page(
        db,
        %{kind: "user", id: user_id} = principal,
        scope_key,
        boundary,
        limit
      )
      when is_binary(user_id) and user_id != "" do
    {where, params} = marker_user_scope_filter(user_id, scope_key)
    query_read_markers_page(db, principal, where, params, boundary, limit)
  end

  defp marker_scope_filter(nil), do: {"1 = 1", []}

  defp marker_scope_filter(scope_key) when is_binary(scope_key),
    do: {"read_markers.scopeKey = ?", [scope_key]}

  defp marker_user_scope_filter(user_id, nil),
    do: {"read_markers.userId = ?", [user_id]}

  defp marker_user_scope_filter(user_id, scope_key) when is_binary(scope_key),
    do: {"read_markers.userId = ? AND read_markers.scopeKey = ?", [user_id, scope_key]}

  defp query_read_markers_page(db, principal, where, params, boundary, limit) do
    trace_core_detail(principal, {:au4_visibility, "read markers"})

    case DB.read_transaction(db, fn txn ->
           query = fn sql, params -> observed_query(txn, principal, sql, params) end

           Keyset.page(
             query,
             @read_marker_select,
             "read_markers",
             where,
             params,
             ["read_markers.userId", "read_markers.scopeKey"],
             boundary,
             limit,
             fn [row_user_id, scope_key, _marker, _updated_at] -> [row_user_id, scope_key] end
           )
         end) do
      {:ok, page} ->
        %{
          rows:
            Enum.map(page.rows, fn [row_user_id, scope_key, marker, updated_at] ->
              %{
                user_id: row_user_id,
                scope_key: scope_key,
                marker: marker,
                updated_at: updated_at
              }
            end),
          flags: page
        }

      {:error, error} ->
        DB.raise_read_error!(error)
    end
  end

  def query_read_marker(db, user_id, scope_key), do: ReadMarkers.get(db, user_id, scope_key)

  def query_critical_state(db, %{key: session_key, principal: principal}) do
    detail_selection(db, "critical state", principal, fn txn ->
      query_critical_state(txn, session_key)
    end)
  end

  def query_critical_state(db, session_key), do: Tightbeam.CriticalLeases.get(db, session_key)

  def query_production(db, seq) do
    {:ok, rows} =
      Tightbeam.DB.query(
        db,
        """
        SELECT seq, at, jobRef, assignmentId, sessionKey, kind, detail
        FROM causal_events WHERE seq = ?1 AND kind = 'prod_fired'
        """,
        [seq]
      )

    case rows do
      [[event_seq, at, job_ref, assignment_id, session_key, kind, detail]] ->
        %{
          seq: event_seq,
          at: at,
          job_ref: job_ref,
          assignment_id: assignment_id,
          session_key: session_key,
          kind: kind,
          detail: JSON.decode!(detail)
        }

      [] ->
        nil
    end
  end

  def query_turn(db, session_key, message_id) do
    {:ok, rows} =
      Tightbeam.DB.query(
        db,
        turn_select(db) <>
          """
          LEFT JOIN messages AS m ON m.id = t.messageId
          WHERE t.sessionKey = ?1 AND (t.messageId = ?2 OR m.clientMessageId = ?2)
          ORDER BY t.seq DESC LIMIT 1
          """,
        [session_key, message_id]
      )

    case rows do
      [row] -> turn_row(row)
      [] -> nil
    end
  end

  def query_turn_in_txn(txn, seq) do
    case Tightbeam.DB.Txn.q(txn, turn_select(txn) <> " WHERE t.seq = ?1", [seq]) do
      [row] -> turn_row(row)
      [] -> nil
    end
  end

  def query_turn_by_seq(db, %{key: seq, principal: principal}) do
    detail_selection(db, "turns", principal, &query_turn_in_txn(&1, seq))
  end

  def query_turn_by_seq(db, seq) do
    case DB.read_transaction(db, &query_turn_in_txn(&1, seq)) do
      {:ok, row} -> row
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  def query_decision_request(db, %{key: id, principal: principal}) do
    db
    |> detail_selection(
      "decision requests",
      principal,
      &Tightbeam.Escalation.raw_by_id_in_txn(&1, id)
    )
    |> decision_request_query_row()
  end

  def query_decision_request(db, id) do
    db |> Tightbeam.Escalation.raw_by_id(id) |> decision_request_query_row()
  end

  def query_decision_request_in_txn(txn, id) do
    txn |> Tightbeam.Escalation.raw_by_id_in_txn(id) |> decision_request_query_row()
  end

  defp decision_request_query_row(nil), do: nil

  defp decision_request_query_row(row) do
    revision = value(row, :row_schema_revision)

    row =
      Map.drop(row, [
        :action_key,
        :ruled_via_session_key,
        :ruled_via_principal,
        :ruled_via_session_state,
        :ruling_fact_id,
        :park_wake_id,
        :row_schema_revision
      ])

    row =
      if value(row, :kind) == "agent",
        do: row,
        else: Map.drop(row, [:returned_by, :return_reason, :returned_at])

    %{"rowSchemaRevision" => revision, "item" => row}
  end

  defp detail_principal(%{rest_principal: %{kind: "session", id: id}}),
    do: {"user", id, true}

  defp detail_principal(%{rest_principal: %{kind: kind, id: id, is_admin: is_admin}}),
    do: {kind, id, is_admin}

  defp detail_principal(%{principal: {:process, id}}), do: {"user", id, true}

  defp detail_principal(%{principal: {:user, id}}), do: {"user", id, false}
  defp detail_principal(%{principal: {:session, id}}), do: {"user", id, true}
  defp detail_principal(%{principal: {:remedy, %{owner: id}}}), do: {"user", id, false}

  defp assignment_collection_scope(%{kind: "user", is_admin: true}), do: {"1 = 1", []}

  defp assignment_collection_scope(%{kind: "user", id: user_id}) do
    {"(wi.ownerUserId = ? OR a.openedByUser = ?)", [user_id, user_id]}
  end

  defp assignment_collection_scope(%{kind: "session"}), do: {"1 = 1", []}

  defp assignment_collection_scope(_principal), do: {"0 = 1", []}

  defp wake_collection_scope(%{kind: "user", is_admin: true}), do: {"1 = 1", []}

  defp wake_collection_scope(%{kind: "user", id: user_id}) do
    {
      "(EXISTS (SELECT 1 FROM sessions AS target " <>
        "WHERE target.sessionKey = wakes.sessionKey AND target.ownerUserId = ?) OR " <>
        "EXISTS (SELECT 1 FROM sessions AS creator " <>
        "WHERE creator.sessionKey = wakes.creatorSessionKey AND creator.ownerUserId = ?))",
      [user_id, user_id]
    }
  end

  defp wake_collection_scope(%{kind: "session"}), do: {"1 = 1", []}

  defp wake_collection_scope(_principal), do: {"0 = 1", []}

  defp append_work_item_filters(where, params, filters) do
    {where, params} =
      Enum.reduce(
        [
          {"state", "wi.state"},
          {"ownerUserId", "wi.ownerUserId"},
          {"createdBySession", "wi.createdBySession"},
          {"createdByUser", "wi.createdByUser"},
          {"specRefName", "wi.specRefName"}
        ],
        {where, params},
        fn {field, column}, {where, params} ->
          append_in_filter(where, params, column, Map.get(filters, field, []))
        end
      )

    {where, params} =
      Map.get(filters, "isBug", [])
      |> Enum.map(fn
        "true" -> 1
        "false" -> 0
      end)
      |> then(&append_in_filter(where, params, "wi.isBug", &1))

    holder_keys = Map.get(filters, "holderKey", [])

    if holder_keys == [] do
      {where, params}
    else
      placeholders = Enum.map_join(holder_keys, ", ", fn _ -> "?" end)

      {
        where <>
          " AND EXISTS (SELECT 1 FROM assignments AS selected_holder " <>
          "WHERE selected_holder.workItemId = wi.id " <>
          "AND selected_holder.holderKey IN (#{placeholders}))",
        params ++ holder_keys
      }
    end
  end

  defp append_in_filter(where, params, _column, []), do: {where, params}

  defp append_in_filter(where, params, column, values) do
    placeholders = Enum.map_join(values, ", ", fn _ -> "?" end)
    {where <> " AND #{column} IN (#{placeholders})", params ++ values}
  end

  defp work_item_query_row([
         id,
         title,
         spec_ref_name,
         spec_ref_sha256,
         is_bug,
         owner_user_id,
         state,
         fail_reason,
         routing_wake_id,
         slate_wake_id,
         created_by_user,
         created_by_session,
         created_in_turn_seq,
         created_context_known,
         created_at,
         priority,
         row_version,
         close_reason
       ]) do
    %{
      id: id,
      title: title,
      spec_ref_name: spec_ref_name,
      spec_ref_sha256: spec_ref_sha256,
      is_bug: is_bug == 1,
      owner_user_id: owner_user_id,
      state: state,
      fail_reason: fail_reason,
      close_reason: close_reason,
      routing_wake_id: routing_wake_id,
      slate_wake_id: slate_wake_id,
      created_by_user: created_by_user,
      created_by_session: created_by_session,
      created_in_turn_seq: created_in_turn_seq,
      created_context_known: created_context_known == 1,
      created_at: created_at,
      priority: priority,
      row_version: row_version
    }
  end

  defp assignment_query_row([
         id,
         subject,
         holder_key,
         holder_role,
         holder_fallback,
         opened_by_user,
         opened_by_session,
         opened_at,
         state,
         outcome,
         closed_at,
         closed_by_user,
         closed_by_session,
         closed_by_process,
         closing_attest_id,
         revocation_reason,
         work_item_id,
         reviews_assignment_id,
         parent_assignment_id,
         holder_harness,
         holder_provider,
         files,
         effect_kind,
         derived_status,
         fyi
       ]) do
    %{
      id: id,
      subject: subject,
      holder_key: holder_key,
      holder_role: holder_role,
      holder_fallback: holder_fallback == 1,
      opened_by_user: opened_by_user,
      opened_by_session: opened_by_session,
      opened_at: opened_at,
      state: state,
      outcome: outcome,
      closed_at: closed_at,
      closed_by_user: closed_by_user,
      closed_by_session: closed_by_session,
      closed_by_process: closed_by_process,
      closing_attest_id: closing_attest_id,
      revocation_reason: revocation_reason,
      work_item_id: work_item_id,
      reviews_assignment_id: reviews_assignment_id,
      parent_assignment_id: parent_assignment_id,
      holder_harness: holder_harness,
      holder_provider: holder_provider,
      files: JSON.decode!(files),
      effect_kind: effect_kind,
      derived_status: derived_status,
      fyi: record_fyi(fyi)
    }
  end

  # FYI lines recorded with the write that created a record, or [].
  defp record_fyi(nil), do: []
  defp record_fyi(fyi) when is_binary(fyi), do: JSON.decode!(fyi)

  defp bool_int(true), do: 1
  defp bool_int(false), do: 0

  defp trace_core_detail(%{core_detail_trace: nil}, _event), do: :ok

  defp trace_core_detail(%{core_detail_trace: pid}, event) when is_pid(pid) do
    send(pid, {:core_detail_trace, event})
    :ok
  end

  defp trace_core_detail(%{core_detail_trace: trace}, event) when is_function(trace, 1) do
    trace.(event)
    :ok
  end

  defp trace_core_detail(_principal, _event), do: :ok

  defp observed_query(%Txn{} = txn, principal, sql, params) do
    txn
    |> Txn.observe_queries(principal_trace(principal))
    |> query(sql, params)
  end

  # A read: it runs on a read connection, never in the database writer.
  defp observed_query(db, principal, sql, params) do
    DB.read_transaction!(db, fn txn ->
      txn
      |> Txn.observe_queries(principal_trace(principal))
      |> query(sql, params)
    end)
  end

  defp principal_trace(principal) when is_map(principal),
    do: Map.get(principal, :core_detail_trace)

  defp principal_trace(_principal), do: nil

  defp detail_selection(db, resource, principal, lookup) do
    case DB.read_transaction(db, fn txn ->
           txn = Txn.observe_queries(txn, Map.get(principal, :core_detail_trace))
           row = lookup.(txn)

           if StateVisibility.core_detail_visible?(txn, resource, row, principal),
             do: row,
             else: nil
         end) do
      {:ok, row} -> row
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  def work_item(row), do: public(row)
  def assignment(nil), do: nil
  def assignment(row), do: row |> public() |> Map.put_new("fyi", [])

  def attest(row) do
    reject_public_shape_drift!(row, "attests")
    row |> public() |> Map.put_new("fyi", []) |> closed_projection("attests")
  end

  def wake(nil), do: nil

  def wake(row) do
    reject_public_shape_drift!(row, "wakes")

    row =
      if Enum.any?(Map.keys(row), &is_atom/1),
        do: Map.put_new(row, :delivery_status, nil),
        else: row

    row
    |> public()
    |> then(fn item ->
      if Tightbeam.WaitLinks.enabled?(),
        do:
          Map.put(item, "waitOn", Map.get(row, "waitOn") || Tightbeam.WaitLinks.wake_targets(row)),
        else: item
    end)
    |> closed_projection("wakes")
  end

  def production(row), do: row |> public() |> correlate("eventId", "seq")

  def provider_account(row), do: row |> public() |> closed_projection("provider accounts")
  def account_serving(row), do: row |> public() |> closed_projection("account serving")
  def account_limit(row), do: row |> public() |> closed_projection("account limits")

  def turn(row) do
    case value(row, :prompt) do
      prompt when is_binary(prompt) ->
        row = public(row)

        role_fallback =
          case row["roleFallback"] do
            0 -> nil
            1 -> "owner"
            _invalid -> raise ArgumentError, "roleFallback is projection_invalid"
          end

        row |> Map.put("roleFallback", role_fallback) |> closed_projection("turns")

      _other ->
        raise ArgumentError, "prompt must be a string"
    end
  end

  def decision_request(%{"rowSchemaRevision" => revision, "item" => %{kind: "operator"} = row}) do
    validate_decision_revision!(revision, value(row, :status))
    public(row) |> Map.drop(["rowSchemaRevision"])
  end

  def decision_request(%{"rowSchemaRevision" => revision, "item" => row}) when is_map(row),
    do: decision_request_projection(row, revision)

  def decision_request(%{kind: "operator"} = row) do
    revision = value(row, :row_schema_revision)
    validate_decision_revision!(revision, value(row, :status))
    public(row) |> Map.drop(["rowSchemaRevision"])
  end

  def decision_request(row),
    do: decision_request_projection(row, value(row, :row_schema_revision))

  def session(row) do
    reject_public_shape_drift!(row, "sessions")

    row =
      row |> session_wire_overrides() |> session_model_selection() |> session_wire_running_model()

    harness_registry = registered_harness_names()
    set_harness = set_harness_capability(row, harness_registry)

    item = %{
      "sessionKey" => session_wire_value!(row, :session_key, "sessionKey"),
      "displayName" => session_wire_value!(row, :display_name, "displayName"),
      "kind" => session_wire_value!(row, :kind, "kind"),
      "orderIndex" => session_wire_value!(row, :order_index, "orderIndex"),
      "isBuiltIn" => session_wire_value!(row, :is_built_in, "isBuiltIn"),
      "adopted" => session_wire_value!(row, :adopted, "adopted"),
      "ownerUserId" => session_wire_value!(row, :owner_user_id, "ownerUserId"),
      "origin" => session_wire_value!(row, :origin, "origin"),
      "spawnedBy" => session_wire_value!(row, :spawned_by, "spawnedBy"),
      "topologyParent" => session_wire_value!(row, :topology_parent, "topologyParent"),
      "handle" => session_wire_value!(row, :handle, "handle"),
      "archetype" => session_wire_value!(row, :archetype, "archetype"),
      "overrides" => session_wire_value!(row, :overrides, "overrides"),
      "identityName" => session_wire_value!(row, :identity_name, "identityName"),
      "identityRevision" => session_wire_value!(row, :identity_revision, "identityRevision"),
      "harness" => session_wire_value!(row, :harness, "harness"),
      "provider" => session_wire_value!(row, :provider, "provider"),
      "model" => session_wire_value!(row, :model, "model"),
      "thinkingLevel" => session_wire_value!(row, :thinking_level, "thinkingLevel"),
      "modelContext" => session_wire_value!(row, :model_context, "modelContext"),
      "host" => session_wire_value!(row, :host, "host"),
      "clearedThroughSeq" => session_wire_value!(row, :cleared_through_seq, "clearedThroughSeq"),
      "state" => session_wire_value!(row, :state, "state"),
      "createdAt" => session_wire_value!(row, :created_at, "createdAt"),
      "updatedAt" => session_wire_value!(row, :updated_at, "updatedAt"),
      "mechanicalStatus" => session_wire_value!(row, :mechanical_status, "mechanicalStatus"),
      "runningModel" => session_wire_value!(row, :running_model, "runningModel"),
      "capabilities" => %{"setHarness" => set_harness},
      # Rows read from the sessions table carry their stored FYI lines.
      "fyi" => value(row, :fyi) || [],
      "rowVersion" => session_wire_value!(row, :row_version, "rowVersion")
    }

    exact!("sessions", put_wire_account(item, row))
  end

  @doc false
  def set_harness_capability(row, registry \\ registered_harness_names())
      when is_map(row) do
    registry = validate_harness_registry!(registry)
    harness = row |> value(:harness) |> normalize_session_wire_value()
    state = row |> value(:state) |> normalize_session_wire_value()

    unless is_binary(harness) and harness != "" do
      raise ArgumentError, "sessions.harness must be a non-empty string"
    end

    cond do
      state != "active" ->
        %{"supported" => false, "reason" => "session is not active"}

      harness not in registry ->
        %{"supported" => false, "reason" => "resident harness is not enabled"}

      true ->
        options =
          Enum.map(registry, fn name ->
            %{"title" => name, "value" => name, "enabled" => name != harness}
          end)

        if Enum.any?(options, & &1["enabled"]) do
          %{"supported" => true, "options" => options}
        else
          %{"supported" => false, "reason" => "no alternate harness is registered"}
        end
    end
  end

  defp registered_harness_names do
    Harness.all()
    |> Enum.map(& &1.wire_name())
    |> validate_harness_registry!()
  end

  defp validate_harness_registry!(registry) when is_list(registry) do
    unless registry != [] and Enum.all?(registry, &(is_binary(&1) and &1 != "")) and
             length(registry) == length(Enum.uniq(registry)) do
      raise ArgumentError, "harness registry has an empty or duplicate wire name"
    end

    registry
  end

  defp validate_harness_registry!(_registry),
    do: raise(ArgumentError, "harness registry must be an ordered list")

  def role(row), do: row |> public() |> closed_projection("roles")

  def artifact(row) do
    {custody, row} = Map.pop(row, :custody)
    reject_public_shape_drift!(row, "artifacts")
    version = value(row, :row_version)

    unless is_integer(version) and version > 0,
      do: raise(ArgumentError, "artifact rowVersion is projection_invalid")

    projection = row |> public() |> closed_projection("artifacts")
    if custody, do: Map.put(projection, "custody", custody), else: projection
  end

  def message(row) do
    stored_type = value(row, :message_type)
    message_type = nullable_string!(stored_type, "messageType")

    item = %{
      "id" => required_string!(row, :id),
      "seq" => required_integer!(row, :seq),
      "sessionKey" => required_string!(row, :session_key),
      "role" => required_string!(row, :role),
      "messageType" => message_type,
      "content" => required_wire_string!(value(row, :content), "content"),
      "at" => message_at!(row),
      "sender" => message_sender!(row, stored_type),
      "submitter" => value(row, :submitter),
      "deviceId" => nullable_string!(value(row, :device_id), "deviceId"),
      "clientMessageId" => nullable_string!(value(row, :client_message_id), "clientMessageId"),
      "replyToMessageId" =>
        nullable_string!(value(row, :reply_to_message_id), "replyToMessageId"),
      "replyToClientMessageId" =>
        nullable_string!(value(row, :reply_to_client_message_id), "replyToClientMessageId"),
      "llmVisibleMessageId" => required_string!(row, :llm_visible_message_id),
      "attachments" => required_list!(value(row, :attachments), "attachments"),
      "recordEventIds" => message_record_event_ids!(row),
      "attentionTier" => required_integer!(row, :attention_tier),
      "turnSeq" => nullable_integer!(value(row, :turn_seq), "turnSeq"),
      "assignmentId" => nullable_string!(value(row, :assignment_id), "assignmentId"),
      "jobRef" => nullable_string!(value(row, :job_ref), "jobRef"),
      "harness" => nullable_string!(value(row, :harness), "harness"),
      "provider" => message_provider(row),
      "model" => nullable_string!(value(row, :model), "model"),
      "effort" => message_effort(row),
      "context" => message_context(row),
      "rowVersion" => message_row_version!(row)
    }

    item =
      case message_marker(row) do
        nil -> item
        marker -> Map.put(item, "marker", marker)
      end

    item = if is_nil(message_type), do: Map.delete(item, "messageType"), else: item
    item = if is_nil(item["submitter"]), do: Map.delete(item, "submitter"), else: item

    item =
      if value(row, :is_batch_carrier) == true,
        do: Map.put(item, "isBatchCarrier", true),
        else: item

    item =
      if is_nil(value(row, :turn_includes_human)),
        do: item,
        else: Map.put(item, "turnIncludesHuman", required_boolean!(row, :turn_includes_human))

    exact!("transcript messages", put_wire_account(item, row))
  end

  defp message_record_event_ids!(row) do
    ids =
      case value(row, :record_event_ids) do
        ids when is_list(ids) -> ids
        encoded when is_binary(encoded) -> JSON.decode!(encoded)
        nil -> []
        _ -> raise ArgumentError, "recordEventIds must be an array"
      end

    if is_list(ids) and Enum.all?(ids, &(is_binary(&1) and &1 != "")),
      do: ids |> Enum.uniq() |> Enum.sort(),
      else: raise(ArgumentError, "recordEventIds must contain non-empty strings")
  end

  def tool_call(row) do
    item = %{
      "id" => required_string!(row, :id),
      "seq" => required_integer!(row, :seq),
      "sessionKey" => required_string!(row, :session_key),
      "turnSeq" => required_integer!(row, :turn_seq),
      "afterMessageSeq" => required_integer!(row, :after_message_seq),
      "harnessToolCallId" => required_string!(row, :harness_tool_call_id),
      "title" => required_wire_string!(value(row, :title), "title"),
      "kind" => required_wire_string!(value(row, :kind), "kind"),
      "toolName" => nullable_string!(value(row, :tool_name), "toolName"),
      "status" => required_wire_string!(value(row, :status), "status"),
      "rawInput" => value(row, :raw_input),
      "rawOutput" => value(row, :raw_output),
      "content" => value(row, :content),
      "truncated" => required_list!(value(row, :truncated), "truncated"),
      "startedAt" => required_integer!(row, :started_at),
      "endedAt" => nullable_integer!(value(row, :ended_at), "endedAt"),
      "rowVersion" => required_integer!(row, :row_version)
    }

    exact!("tool calls", item)
  end

  def turn_event(row) do
    item = %{
      "id" => required_string!(row, :id),
      "sessionKey" => required_string!(row, :session_key),
      "turnSeq" => required_integer!(row, :turn_seq),
      "turnEventSeq" => required_integer!(row, :turn_event_seq),
      "kind" => required_wire_string!(value(row, :kind), "kind"),
      "messageId" => nullable_string!(value(row, :message_id), "messageId"),
      "toolCallId" => nullable_string!(value(row, :tool_call_id), "toolCallId"),
      "content" => value(row, :content),
      "toolCall" => value(row, :tool_call),
      "rowVersion" => required_integer!(row, :row_version)
    }

    item =
      case value(row, :account_id) do
        nil ->
          item

        id ->
          Map.merge(item, %{
            "accountId" => required_wire_string!(id, "accountId"),
            "accountLabel" => required_wire_string!(value(row, :account_label), "accountLabel")
          })
      end

    exact!("turn events", item)
  end

  def condition_fact(row) do
    fields = ~w(id ts kind scope origin rowVersion)

    if Enum.all?(Map.keys(row), &is_binary/1) do
      exact_item_keys!("condition-facts notice", row, fields)
    end

    id = value(row, :id) || value(row, :fact_id)

    unless is_integer(id), do: raise(ArgumentError, "id must be an integer")

    item =
      row
      |> public()
      |> Map.delete("factId")
      |> Map.put("id", id)
      |> Map.put("rowVersion", id)
      |> Map.take(fields)

    exact_item_keys!("condition-facts notice", item, fields)
    item
  end

  def critical_state(row), do: public(row)

  def harness_process(%{
        launch_id: id,
        host: host,
        harness: harness,
        pid: pid,
        state: state,
        created_at: created_at,
        resolved_at: resolved_at
      }) do
    %{
      "id" => id,
      "host" => host,
      "harness" => harness,
      "pid" => pid,
      "state" => state,
      "createdAt" => created_at,
      "resolvedAt" => resolved_at
    }
    |> closed_projection("harness processes")
  end

  def device(row) do
    row = row |> public() |> Map.delete("isAdmin")
    device_id = row["deviceId"] || row["id"]
    row |> Map.put("deviceId", device_id) |> Map.delete("id")
  end

  @doc "Closed config serializer."
  def config(row) do
    reject_public_shape_drift!(row, "config")

    exact!(
      "config",
      %{
        "key" => required_string!(row, :key),
        "value" => nullable_string!(value(row, :value), "value"),
        "updatedAt" => required_integer!(row, :updated_at),
        "rowVersion" => required_version!(row)
      }
    )
  end

  @doc "Closed, value-free host-environment serializer."
  def host_environment(row) do
    reject_public_shape_drift!(row, "host environment")

    exact!(
      "host environment",
      %{
        "host" => required_string!(row, :host),
        "harness" => required_string!(row, :harness),
        "name" => required_string!(row, :name),
        "value" => nil,
        "valuePresent" => required_boolean!(row, :value_present),
        "updatedAt" => required_integer!(row, :updated_at),
        "rowVersion" => required_version!(row)
      }
    )
  end

  @doc "Closed host serializer."
  def host(row) do
    reject_public_shape_drift!(row, "hosts")

    exact!(
      "hosts",
      %{"host" => required_string!(row, :host), "rowVersion" => required_version!(row)}
    )
  end

  @doc "Closed user serializer shared by user.added and user.promoted."
  def user(row) do
    reject_public_shape_drift!(row, "users")

    exact!(
      "users",
      %{
        "userId" => required_string!(row, :user_id),
        "isAdmin" => required_boolean!(row, :is_admin),
        "createdAt" => required_integer!(row, :created_at),
        "rowVersion" => required_version!(row)
      }
    )
  end

  @doc "Closed served-identity serializer."
  def identity(row) do
    reject_public_shape_drift!(row, "identity")
    state = required_string!(row, :state)

    unless state in ~w(ready relearn_conflicted) do
      raise ArgumentError, "identity state must be ready or relearn_conflicted"
    end

    exact!(
      "identity",
      %{
        "name" => required_string!(row, :name),
        "liveRevision" => required_string!(row, :live_revision),
        "state" => state,
        "sessionRevisions" => sorted_string_map!(value(row, :session_revisions)),
        "staleness" => sorted_strings!(value(row, :staleness), "staleness"),
        "conflicts" => sorted_strings!(value(row, :conflicts), "conflicts"),
        "rowVersion" => required_version!(row)
      }
    )
  end

  @doc "Closed raw-byte kungfu serializer with exact served-content hashes."
  def kungfu(row) when is_map(row) do
    row = normalize(row)

    valid =
      Enum.sort(Map.keys(row)) == Enum.sort(@fields) and
        Enum.all?(~w(name purpose rootArchetype), &nonempty?(row[&1])) and
        row["status"] in ~w(available installed) and
        (is_nil(row["installedRevision"]) or nonempty?(row["installedRevision"])) and
        is_integer(row["rowVersion"]) and row["rowVersion"] > 0 and
        is_list(row["phrases"]) and Enum.all?(row["phrases"], &nonempty?/1) and
        is_list(row["documents"]) and Enum.all?(row["documents"], &document?/1)

    unless valid, do: raise(ArgumentError, "invalid kungfu projection shape")
    documents = Enum.map(row["documents"], &normalize/1)

    unless Enum.uniq_by(documents, & &1["path"]) == documents,
      do: raise(ArgumentError, "invalid kungfu projection shape")

    Map.put(row, "documents", documents)
  end

  def kungfu(_), do: raise(ArgumentError, "invalid kungfu projection shape")

  defp normalize(row) do
    Enum.reduce(row, %{}, fn {key, value}, acc ->
      key = Map.get(@aliases, key, if(is_atom(key), do: Atom.to_string(key), else: key))
      if Map.has_key?(acc, key), do: raise(ArgumentError, "invalid kungfu projection shape")
      Map.put(acc, key, value)
    end)
  end

  defp document?(document) when is_map(document) do
    document = normalize(document)

    Enum.sort(Map.keys(document)) == ~w(content path sha256) and
      document["path"] in ~w(README.md capabilities.md preferred-models.md) and
      is_binary(document["content"]) and
      document["sha256"] ==
        :crypto.hash(:sha256, document["content"]) |> Base.encode16(case: :lower)
  end

  defp document?(_), do: false
  defp nonempty?(value), do: is_binary(value) and byte_size(value) > 0

  @doc "Encode one rebuildable R7/R7a item in its ruled order with compact UTF-8 JSON."
  def encode_item(resource, item) when is_binary(resource) and is_map(item) do
    encode_item(resource, item, %{})
  end

  @doc "Encode one opaque JSON value with the canonical wire-schema J rules."
  def encode_json_value(value), do: encode_j!(value)

  @doc """
  Encode one item. A projection serializes a stored record as recorded: its
  harness, provider, model, effort, and context are history, so they are not
  checked against the live model catalog. Selections are validated against the
  catalog where they are made (spawn, tune, set_harness). The catalog argument
  is accepted for existing callers and not consulted.
  """
  def encode_item(resource, item, catalog)
      when is_binary(resource) and is_map(item) and is_map(catalog) do
    resource = Map.get(@item_resource_aliases, resource, resource)
    item = normalize_item_projection(resource, item)
    fields = item_fields(resource)
    fields = conditional_fields!(resource, fields, item)
    exact_item_keys!(resource, item, fields)
    validate_item_values!(resource, item, fields)

    encoded =
      Enum.map_join(fields, ",", fn field ->
        JSON.encode!(field) <>
          ":" <> encode_item_field(resource, field, Map.fetch!(item, field))
      end)

    "{" <> encoded <> "}"
  end

  defp normalize_item_projection("work items", item),
    do: project_commit_refs(item, "effectiveCommitRefs")

  defp normalize_item_projection("attests", item),
    do: project_commit_refs(item, "commitRefs")

  defp normalize_item_projection(_resource, item), do: item

  defp project_commit_refs(item, field) do
    case Map.fetch(item, field) do
      {:ok, refs} when is_list(refs) ->
        # The wire reference consumes only repo/commit. Provenance remains stored.
        projected =
          Enum.map(refs, fn
            ref when is_map(ref) -> Map.take(ref, ["repo", "commit"])
            ref -> ref
          end)

        Map.put(item, field, projected)

      _ ->
        item
    end
  end

  @doc false
  def item_shape_complete?(resource, item) when is_binary(resource) and is_map(item) do
    resource = Map.get(@item_resource_aliases, resource, resource)

    case Map.fetch(@item_field_order, resource) do
      {:ok, _fields} ->
        fields = conditional_fields!(resource, item_fields(resource), item)
        Enum.sort(Map.keys(item)) == Enum.sort(fields)

      :error ->
        false
    end
  end

  @doc false
  def item_has_secret_fields?(item) when is_map(item) do
    Enum.any?(item, fn {key, value} ->
      MapSet.member?(@secret_keys, key) or item_has_secret_fields?(value)
    end)
  end

  def item_has_secret_fields?(items) when is_list(items),
    do: Enum.any?(items, &item_has_secret_fields?/1)

  def item_has_secret_fields?(_value), do: false

  defp item_fields(resource) do
    fields = Map.fetch!(@item_field_order, resource)

    if resource == "work items" and not Tightbeam.WaitLinks.enabled?(),
      do: fields -- ["waiting", "running"],
      else: fields
  end

  defp conditional_fields!("decision requests", fields, %{"kind" => "agent"}) do
    List.insert_at(fields, Enum.find_index(fields, &(&1 == "rowVersion")), "returnedBy")
    |> then(
      &List.insert_at(
        &1,
        Enum.find_index(&1, fn field -> field == "rowVersion" end),
        "returnReason"
      )
    )
    |> then(
      &List.insert_at(
        &1,
        Enum.find_index(&1, fn field -> field == "rowVersion" end),
        "returnedAt"
      )
    )
  end

  defp conditional_fields!("turns", fields, item) do
    fields =
      if Map.has_key?(item, "triggerSource"),
        do: fields,
        else: List.delete(fields, "triggerSource")

    fields =
      if Map.has_key?(item, "batchMemberCount"),
        do: fields,
        else: List.delete(fields, "batchMemberCount")

    fields =
      if Map.has_key?(item, "accountId"),
        do: fields,
        else: fields -- ~w(accountId accountLabel)

    # Present only on a queued turn read behind a standing park fence.
    if Map.has_key?(item, "holdSince"),
      do: fields,
      else: fields -- ~w(holdSince holdIncidentId holdFailureClass holdRelease)
  end

  defp conditional_fields!("turn events", fields, item) do
    if Map.has_key?(item, "accountId"), do: fields, else: fields -- ~w(accountId accountLabel)
  end

  defp conditional_fields!("sessions", fields, item), do: account_fields(fields, item)

  defp conditional_fields!("transcript messages", fields, item) do
    fields = account_fields(fields, item)

    fields =
      if Map.has_key?(item, "turnIncludesHuman"),
        do: fields,
        else: List.delete(fields, "turnIncludesHuman")

    fields =
      if Map.has_key?(item, "isBatchCarrier"),
        do: fields,
        else: List.delete(fields, "isBatchCarrier")

    fields = if Map.has_key?(item, "marker"), do: fields, else: List.delete(fields, "marker")

    fields =
      if Map.has_key?(item, "submitter"), do: fields, else: List.delete(fields, "submitter")

    case Map.fetch(item, "messageType") do
      {:ok, value} when is_binary(value) ->
        fields

      {:ok, _value} ->
        raise ArgumentError, "messageType must be a string when present"

      :error ->
        List.delete(fields, "messageType")
    end
  end

  defp conditional_fields!("wakes", fields, %{"waitReason" => reason}) when is_binary(reason),
    do: fields ++ ["waitReason"] ++ if(Tightbeam.WaitLinks.enabled?(), do: ["waitOn"], else: [])

  defp conditional_fields!("wakes", fields, _item),
    do: fields ++ if(Tightbeam.WaitLinks.enabled?(), do: ["waitOn"], else: [])

  defp conditional_fields!("work items", fields, %{"activeTurnSeqs" => _}),
    do: fields ++ ["activeTurnSeqs"]

  defp conditional_fields!(_resource, fields, _item), do: fields

  defp account_fields(fields, item) do
    if Map.has_key?(item, "accountId"), do: fields, else: fields -- ~w(accountId accountLabel)
  end

  defp put_wire_account(item, row) do
    case value(row, :account_id) do
      nil ->
        item

      id ->
        Map.merge(item, %{
          "accountId" => required_wire_string!(id, "accountId"),
          "accountLabel" => required_wire_string!(value(row, :account_label), "accountLabel")
        })
    end
  end

  defp exact_item_keys!(resource, item, fields) do
    unless Enum.sort(Map.keys(item)) == Enum.sort(fields) do
      raise ArgumentError, "#{resource} item has an extra or missing field"
    end
  end

  defp validate_item_values!(resource, item, fields) do
    Enum.each(fields, fn field ->
      validate_wire_value!(
        Map.fetch!(item, field),
        item_field_type!(resource, field),
        "#{resource}.#{field}"
      )
    end)

    validate_item_invariants!(resource, item)
  end

  defp item_field_type!(resource, field) do
    category = Map.fetch!(@item_wire_categories, resource)

    type =
      cond do
        field == "rowVersion" ->
          :positive_integer

        resource == "condition facts" and field == "id" ->
          :positive_integer

        type = Map.get(@item_complex_types, {resource, field}) ->
          type

        catalog_field = Map.get(@item_catalog_fields, {resource, field}) ->
          {:catalog, catalog_field}

        values = Map.get(@item_enums, {resource, field}) ->
          {:enum, values}

        field in category.strings ->
          :string

        field in category.integers ->
          :integer

        field in category.booleans ->
          :boolean

        true ->
          raise ArgumentError, "#{resource}.#{field} has no normative wire type"
      end

    if field in category.nullable, do: {:nullable, type}, else: type
  end

  defp validate_wire_value!(nil, {:nullable, _type}, _label), do: :ok

  defp validate_wire_value!(value, {:nullable, type}, label),
    do: validate_wire_value!(value, type, label)

  defp validate_wire_value!(value, :string, _label) when is_binary(value), do: :ok
  defp validate_wire_value!(value, :integer, _label) when is_integer(value), do: :ok

  defp validate_wire_value!(value, :positive_integer, _label)
       when is_integer(value) and value > 0,
       do: :ok

  defp validate_wire_value!(value, :read_marker, _label)
       when is_integer(value) and value >= 0,
       do: :ok

  defp validate_wire_value!(value, :read_marker, _label) when is_binary(value) and value != "",
    do: :ok

  defp validate_wire_value!(_value, :read_marker, label),
    do: raise(ArgumentError, "#{label} must be a nonempty string or a nonnegative integer")

  defp validate_wire_value!(value, :boolean, _label) when is_boolean(value), do: :ok
  defp validate_wire_value!(value, {:catalog, _field}, _label) when is_binary(value), do: :ok

  defp validate_wire_value!(value, {:enum, values}, label) do
    if value in values,
      do: :ok,
      else: raise(ArgumentError, "#{label} is outside its normative enum domain")
  end

  defp validate_wire_value!(value, {:array, type, _order}, label) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.each(fn {item, index} ->
      validate_wire_value!(item, type, "#{label}[#{index}]")
    end)
  end

  defp validate_wire_value!(value, :session_overrides, label) do
    validate_closed_wire_object!(
      value,
      %{
        "skillsAdd" => {:array, :string, :sort},
        "guidanceExtra" => {:nullable, :string}
      },
      label
    )
  end

  defp validate_wire_value!(value, :session_running_model, label) do
    validate_closed_wire_object!(
      value,
      %{"id" => :string, "label" => {:nullable, :string}, "harness" => :string},
      label
    )
  end

  defp validate_wire_value!(value, :session_capabilities, label) do
    validate_closed_wire_object!(value, %{"setHarness" => :harness_capability}, label)
  end

  defp validate_wire_value!(%{"supported" => false} = value, :harness_capability, label) do
    validate_closed_wire_object!(value, %{"supported" => :boolean, "reason" => :string}, label)
  end

  defp validate_wire_value!(%{"supported" => true} = value, :harness_capability, label) do
    validate_closed_wire_object!(
      value,
      %{"supported" => :boolean, "options" => {:array, :harness_option, :preserve}},
      label
    )
  end

  defp validate_wire_value!(_value, :harness_capability, label),
    do: raise(ArgumentError, "#{label} has an invalid supported form")

  defp validate_wire_value!(value, :harness_option, label) do
    validate_closed_wire_object!(
      value,
      %{"title" => :string, "value" => :string, "enabled" => :boolean},
      label
    )
  end

  defp validate_wire_value!(value, :attachment, label) when is_map(value) do
    base_types = %{
      "assetId" => :string,
      "mimeType" => :string,
      "filename" => :string,
      "size" => :integer
    }

    fields = Enum.sort(Map.keys(value))
    base_fields = Enum.sort(Map.keys(base_types))
    delivery_fields = Enum.sort(Map.keys(base_types) ++ ["delivery"])

    cond do
      fields == base_fields ->
        validate_closed_wire_object!(value, base_types, label)

      fields == delivery_fields ->
        validate_closed_wire_object!(value, Map.put(base_types, "delivery", :json), label)
        :ok = encode_delivery!(Map.fetch!(value, "delivery"))

      true ->
        raise ArgumentError, "#{label} has an extra or missing field"
    end
  end

  defp validate_wire_value!(_value, :attachment, label),
    do: raise(ArgumentError, "#{label} must be an object")

  defp validate_wire_value!(value, :transition_marker, label) do
    validate_closed_wire_object!(
      value,
      %{
        "kind" => :string,
        "from" => :string,
        "to" => :string
      },
      label
    )
  end

  defp validate_wire_value!(value, :tool_call_truncation, label) do
    validate_closed_wire_object!(
      value,
      %{"field" => {:enum, ~w(rawInput rawOutput content)}, "originalBytes" => :positive_integer},
      label
    )

    if value["originalBytes"] <= 65_536 do
      raise ArgumentError, "#{label}.originalBytes must exceed the field bound"
    end
  end

  defp validate_wire_value!(value, :commit_ref, label) do
    validate_closed_wire_object!(value, %{"repo" => :string, "commit" => :string}, label)
  end

  defp validate_wire_value!(value, :landing, label) do
    validate_closed_wire_object!(
      value,
      %{
        "repository" => :string,
        "branch" => :string,
        "commit" => :string,
        "headCommit" => :string,
        "pullRequest" => :positive_integer,
        "observedAt" => :integer
      },
      label
    )
  end

  defp validate_wire_value!(value, :submitter, label) do
    validate_closed_wire_object!(
      value,
      %{"identity" => {:nullable, :string}, "displayName" => {:nullable, :string}},
      label
    )
  end

  defp validate_wire_value!(value, :decision_option, label) do
    validate_closed_wire_object!(value, %{"label" => :string}, label)
  end

  defp validate_wire_value!(value, :document, label) do
    validate_closed_wire_object!(
      value,
      %{"path" => :string, "content" => :string, "sha256" => :string},
      label
    )
  end

  defp validate_wire_value!(value, :string_map, label) when is_map(value) do
    unless Enum.all?(value, fn {key, item} -> is_binary(key) and is_binary(item) end) do
      raise ArgumentError, "#{label} must be a string-to-string map"
    end

    :ok
  end

  defp validate_wire_value!(value, :json, label), do: validate_json_value!(value, label)

  defp validate_wire_value!(_value, _type, label),
    do: raise(ArgumentError, "#{label} does not match its normative wire type")

  defp validate_closed_wire_object!(value, types, label) when is_map(value) do
    unless Enum.sort(Map.keys(value)) == Enum.sort(Map.keys(types)) do
      raise ArgumentError, "#{label} has an extra or missing field"
    end

    Enum.each(types, fn {field, type} ->
      validate_wire_value!(Map.fetch!(value, field), type, "#{label}.#{field}")
    end)
  end

  defp validate_closed_wire_object!(_value, _types, label),
    do: raise(ArgumentError, "#{label} must be an object")

  defp validate_json_value!(value, _label)
       when is_nil(value) or is_boolean(value) or is_binary(value) or is_integer(value) or
              is_float(value),
       do: :ok

  defp validate_json_value!(value, label) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.each(fn {item, index} -> validate_json_value!(item, "#{label}[#{index}]") end)
  end

  defp validate_json_value!(value, label) when is_map(value) do
    unless Enum.all?(Map.keys(value), &is_binary/1) do
      raise ArgumentError, "#{label} JSON object keys must be strings"
    end

    Enum.each(value, fn {key, item} -> validate_json_value!(item, "#{label}.#{key}") end)
  end

  defp validate_json_value!(_value, label),
    do: raise(ArgumentError, "#{label} must be a JSON value")

  defp validate_item_invariants!("work items", item) do
    unless is_integer(item["priority"]) and item["priority"] in 0..8 do
      raise ArgumentError, "work items priority must be an integer from 0 through 8"
    end
  end

  defp validate_item_invariants!("condition facts", item) do
    unless item["id"] == item["rowVersion"] do
      raise ArgumentError, "condition facts id must equal rowVersion"
    end
  end

  defp validate_item_invariants!("tool calls", item) do
    truncated_order = %{"rawInput" => 0, "rawOutput" => 1, "content" => 2}
    truncated_fields = Enum.map(item["truncated"], & &1["field"])
    expected_order = Enum.sort_by(truncated_fields, &Map.fetch!(truncated_order, &1))

    unless String.starts_with?(item["id"], "tc_") and
             Regex.match?(
               ~r/\Atc_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/,
               item["id"]
             ) do
      raise ArgumentError, "tool calls id is not a tc_ UUIDv4"
    end

    unless truncated_fields == expected_order and
             length(truncated_fields) == length(Enum.uniq(truncated_fields)) do
      raise ArgumentError, "tool calls truncated fields are not unique and ordered"
    end

    Enum.each(
      [
        {"rawInput", item["rawInput"]},
        {"rawOutput", item["rawOutput"]},
        {"content", item["content"]}
      ],
      fn {field, value} ->
        if field in truncated_fields do
          unless is_binary(value) and byte_size(value) <= 65_536 do
            raise ArgumentError, "tool calls truncated #{field} is not a bounded prefix string"
          end
        else
          unless is_nil(value) or byte_size(encode_j!(value)) <= 65_536 do
            raise ArgumentError, "tool calls #{field} exceeds the field bound without metadata"
          end
        end
      end
    )

    terminal? = item["status"] in ~w(completed failed)

    unless terminal? == is_integer(item["endedAt"]) do
      raise ArgumentError, "tool calls endedAt does not match terminal status"
    end
  end

  defp validate_item_invariants!("turn events", item) do
    unless Regex.match?(
             ~r/\Ate_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/,
             item["id"]
           ) do
      raise ArgumentError, "turn events id is not a te_ UUIDv4"
    end

    unless item["turnSeq"] > 0 and item["turnEventSeq"] > 0 and item["rowVersion"] == 1 do
      raise ArgumentError, "turn-event sequence and row version are invalid"
    end

    case item["kind"] do
      "assistant.segment" ->
        unless is_binary(item["messageId"]) and item["messageId"] != "" and
                 is_map(item["content"]) and is_nil(item["toolCallId"]) and
                 is_nil(item["toolCall"]) do
          raise ArgumentError, "assistant turn event has an invalid projection"
        end

      kind when kind in ["tool.started", "tool.ended"] ->
        tool_call = item["toolCall"]

        unless is_binary(item["toolCallId"]) and is_map(tool_call) and
                 tool_call["id"] == item["toolCallId"] and
                 tool_call["sessionKey"] == item["sessionKey"] and
                 tool_call["turnSeq"] == item["turnSeq"] and is_nil(item["messageId"]) and
                 is_nil(item["content"]) do
          raise ArgumentError, "tool turn event has an invalid snapshot"
        end
    end
  end

  defp validate_item_invariants!(
         "attests",
         %{
           "kind" => "verdict",
           "verdictKind" => verdict_kind
         }
       )
       when is_binary(verdict_kind),
       do: :ok

  defp validate_item_invariants!(
         "attests",
         %{"kind" => kind, "verdictKind" => nil}
       )
       when kind != "verdict",
       do: :ok

  defp validate_item_invariants!("attests", _item),
    do: raise(ArgumentError, "attests verdictKind does not match kind")

  defp validate_item_invariants!(
         "decision requests",
         %{"kind" => "agent", "status" => "returned"} = item
       ) do
    unless is_binary(item["returnedBy"]) and is_binary(item["returnReason"]) and
             String.trim(item["returnedBy"]) != "" and String.trim(item["returnReason"]) != "" and
             is_integer(item["returnedAt"]) and item["returnedAt"] > 0 do
      raise ArgumentError, "returned agent request requires its stored return triplet"
    end
  end

  defp validate_item_invariants!("decision requests", %{"status" => "returned"}),
    do: raise(ArgumentError, "returned is valid only for agent requests")

  defp validate_item_invariants!("decision requests", %{"kind" => "agent"} = item) do
    unless Enum.all?(~w(returnedBy returnReason returnedAt), &is_nil(item[&1])) do
      raise ArgumentError, "non-returned agent request requires a null return triplet"
    end
  end

  defp validate_item_invariants!(_resource, _item), do: :ok

  defp encode_item_field("sessions", "overrides", nil), do: "null"
  defp encode_item_field("sessions", "runningModel", nil), do: "null"

  defp encode_item_field("sessions", "runningModel", value),
    do: encode_closed_object!(value, ~w(id label harness), "sessions.runningModel")

  defp encode_item_field("sessions", "capabilities", value) do
    capability = Map.fetch!(value, "setHarness")

    encoded_capability =
      case capability do
        %{"supported" => false} ->
          encode_closed_object!(
            capability,
            ~w(supported reason),
            "sessions.capabilities.setHarness"
          )

        %{"supported" => true, "options" => options} ->
          "{\"supported\":true,\"options\":" <>
            encode_closed_list!(
              options,
              ~w(title value enabled),
              "sessions.capabilities.setHarness.options"
            ) <>
            "}"

        _ ->
          raise ArgumentError, "sessions.capabilities.setHarness has an invalid supported form"
      end

    "{\"setHarness\":" <> encoded_capability <> "}"
  end

  defp encode_item_field("sessions", "overrides", value) do
    "{" <>
      JSON.encode!("skillsAdd") <>
      ":" <>
      JSON.encode!(Enum.sort(Map.fetch!(value, "skillsAdd"))) <>
      "," <>
      JSON.encode!("guidanceExtra") <>
      ":" <> JSON.encode!(Map.fetch!(value, "guidanceExtra")) <> "}"
  end

  defp encode_item_field("transcript messages", "attachments", value) do
    unless is_list(value),
      do: raise(ArgumentError, "transcript messages.attachments must be an array")

    encoded = Enum.map_join(value, ",", &encode_message_attachment!/1)
    "[" <> encoded <> "]"
  end

  defp encode_item_field("transcript messages", "marker", value),
    do: encode_closed_object!(value, ~w(kind from to), "transcript messages.marker")

  defp encode_item_field("transcript messages", "submitter", value),
    do: encode_closed_object!(value, ~w(identity displayName), "transcript messages.submitter")

  defp encode_item_field("transcript messages", "context", value), do: encode_j!(value)

  defp encode_item_field("tool calls", field, value) when field in ~w(rawInput rawOutput content),
    do: encode_j!(value)

  defp encode_item_field("turn events", field, value) when field in ~w(content toolCall),
    do: encode_j!(value)

  defp encode_item_field("tool calls", "truncated", value) do
    encode_closed_list!(value, ~w(field originalBytes), "tool calls.truncated")
  end

  defp encode_item_field("attests", "commitRefs", nil), do: "null"

  defp encode_item_field("attests", "commitRefs", value) do
    encode_closed_list!(value, ~w(repo commit), "attests.commitRefs")
  end

  defp encode_item_field("work items", "holders", value),
    do: value |> Enum.sort() |> JSON.encode!()

  defp encode_item_field("work items", field, value)
       when field in ~w(attestCounts verdictCounts),
       do: encode_j!(value)

  defp encode_item_field("work items", "effectiveCommitRefs", value) do
    encode_closed_list!(value, ~w(repo commit), "work items.effectiveCommitRefs")
  end

  defp encode_item_field("work items", "landings", value) do
    encode_closed_list!(
      value,
      ~w(repository branch commit headCommit pullRequest observedAt),
      "work items.landings"
    )
  end

  defp encode_item_field("decision requests", "options", value) do
    encode_closed_list!(value, ~w(label), "decision requests.options")
  end

  defp encode_item_field("decision requests", "context", value), do: encode_j!(value)

  defp encode_item_field("identity", "sessionRevisions", value) do
    encoded =
      value
      |> sorted_string_pairs!()
      |> Enum.map_join(",", fn {key, item} ->
        JSON.encode!(key) <> ":" <> JSON.encode!(item)
      end)

    "{" <> encoded <> "}"
  end

  defp encode_item_field("identity", field, value) when field in ~w(staleness conflicts),
    do: value |> Enum.sort() |> JSON.encode!()

  defp encode_item_field("kungfu", "phrases", value),
    do: value |> Enum.sort() |> JSON.encode!()

  defp encode_item_field("kungfu", "documents", value) do
    value
    |> Enum.sort_by(&Map.fetch!(&1, "path"))
    |> encode_closed_list!(~w(path content sha256), "kungfu.documents")
  end

  defp encode_item_field(_resource, _field, value), do: JSON.encode!(value)

  defp encode_closed_list!(value, fields, label) when is_list(value) do
    encoded = Enum.map_join(value, ",", &encode_closed_object!(&1, fields, label))
    "[" <> encoded <> "]"
  end

  defp encode_closed_list!(_value, _fields, label),
    do: raise(ArgumentError, "#{label} must be an array")

  defp encode_closed_object!(value, fields, label) when is_map(value) do
    unless Enum.sort(Map.keys(value)) == Enum.sort(fields) do
      raise ArgumentError, "#{label} has an extra or missing field"
    end

    encoded =
      Enum.map_join(fields, ",", fn field ->
        JSON.encode!(field) <> ":" <> JSON.encode!(Map.fetch!(value, field))
      end)

    "{" <> encoded <> "}"
  end

  defp encode_closed_object!(_value, _fields, label),
    do: raise(ArgumentError, "#{label} must be an object")

  defp encode_message_attachment!(attachment) when is_map(attachment) do
    base_fields = ~w(assetId mimeType filename size)

    fields = Enum.sort(Map.keys(attachment))

    cond do
      fields == Enum.sort(base_fields) ->
        encode_closed_object!(attachment, base_fields, "transcript messages.attachments")

      fields == Enum.sort(base_fields ++ ["delivery"]) ->
        :ok = encode_delivery!(Map.fetch!(attachment, "delivery"))

        encode_closed_object!(
          attachment,
          base_fields ++ ["delivery"],
          "transcript messages.attachments"
        )

      true ->
        raise ArgumentError, "transcript messages.attachments has an extra or missing field"
    end
  end

  defp encode_message_attachment!(_attachment),
    do: raise(ArgumentError, "transcript messages.attachments must contain objects")

  defp encode_delivery!(%{"outcome" => outcome, "reason" => reason} = delivery)
       when outcome in ["pending", "delivered", "not-delivered", "unknown"] do
    encode_closed_object!(
      delivery,
      ~w(outcome reason),
      "transcript messages.attachments.delivery"
    )

    case {outcome, reason} do
      {outcome, nil} when outcome in ["pending", "delivered"] ->
        :ok

      {outcome, %{"code" => code, "message" => message} = value}
      when outcome in ["not-delivered", "unknown"] and is_binary(code) and code != "" and
             is_binary(message) and message != "" ->
        encode_closed_object!(
          value,
          ~w(code message),
          "transcript messages.attachments.delivery.reason"
        )

        :ok

      _ ->
        raise ArgumentError,
              "transcript messages.attachments.delivery has an invalid outcome or reason"
    end
  end

  defp encode_delivery!(_delivery),
    do: raise(ArgumentError, "transcript messages.attachments.delivery must be an object")

  defp encode_j!(value) when is_map(value) do
    unless Enum.all?(Map.keys(value), &is_binary/1) do
      raise ArgumentError, "opaque JSON object keys must be strings"
    end

    encoded =
      value
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {key, item} ->
        JSON.encode!(key) <> ":" <> encode_j!(item)
      end)

    "{" <> encoded <> "}"
  end

  defp encode_j!(value) when is_list(value) do
    "[" <> Enum.map_join(value, ",", &encode_j!/1) <> "]"
  end

  defp encode_j!(value), do: JSON.encode!(value)

  @doc "Encode one admin item in its ruled field order with compact UTF-8 JSON."
  def encode_admin_item(resource, item) do
    item = if resource == "kungfu", do: kungfu(item), else: item
    fields = Map.fetch!(@admin_field_order, resource)

    encoded =
      Enum.map_join(fields, ",", fn field ->
        JSON.encode!(field) <>
          ":" <> encode_admin_field(resource, field, Map.fetch!(item, field))
      end)

    "{" <> encoded <> "}"
  end

  @doc false
  def admin_resource?(resource), do: Map.has_key?(@admin_field_order, resource)
  def read_marker(row), do: public(row)
  def observation(row), do: public(row)

  defp turn_row([
         seq,
         session_key,
         message_id,
         wake_id,
         origin,
         prompt,
         role_ref,
         role_fallback,
         assignment_id,
         job_ref,
         model,
         thinking_level,
         model_context,
         harness,
         reply_attention,
         status,
         owner,
         adapter_gen,
         request_ref,
         error,
         created_at,
         started_at,
         ended_at,
         published_at,
         trigger_source,
         batch_member_count,
         account_id,
         account_label,
         hold_since,
         hold_incident_id,
         hold_failure_class
       ]) do
    %{
      seq: seq,
      session_key: session_key,
      message_id: message_id,
      wake_id: wake_id,
      origin: origin,
      prompt: prompt,
      role_ref: role_ref,
      role_fallback: role_fallback,
      assignment_id: assignment_id,
      job_ref: job_ref,
      model: model,
      thinking_level: thinking_level,
      model_context: model_context,
      harness: harness,
      reply_attention: reply_attention,
      status: status,
      owner: owner,
      adapter_gen: adapter_gen,
      request_ref: request_ref,
      error: error,
      created_at: created_at,
      started_at: started_at,
      ended_at: ended_at,
      published_at: published_at,
      trigger_source: trigger_source,
      batch_member_count: batch_member_count
    }
    |> put_turn_account(account_id, account_label)
    |> put_turn_hold(hold_since, hold_incident_id, hold_failure_class)
  end

  defp put_turn_account(row, nil, _label), do: row

  defp put_turn_account(row, id, label),
    do: Map.merge(row, %{account_id: id, account_label: label})

  # A queued turn behind a standing park fence says so. The fields exist only
  # while held; the release wording is shared with the repair refusal.
  defp put_turn_hold(row, nil, _incident_id, _failure_class), do: row

  defp put_turn_hold(row, since, incident_id, failure_class) do
    Map.merge(row, %{
      hold_since: since,
      hold_incident_id: incident_id,
      hold_failure_class: failure_class,
      hold_release: Tightbeam.HarnessHealth.Hold.release_text(incident_id, failure_class)
    })
  end

  defp message_row([
         seq,
         id,
         session_key,
         role,
         message_type,
         content,
         marker_kind,
         marker_from,
         marker_to,
         at,
         sender,
         submitter,
         device_id,
         client_message_id,
         reply_to_message_id,
         reply_to_client_message_id,
         llm_visible_message_id,
         attachments,
         attention_tier,
         turn_seq,
         assignment_id,
         job_ref,
         harness,
         model,
         effort,
         context,
         account_id,
         account_label,
         is_batch_carrier,
         turn_includes_human,
         delivery_results,
         delivery_result_count,
         record_event_ids
       ]) do
    {harness, model, effort, context} =
      if role == "assistant",
        do: {harness, model, effort, context},
        else: {nil, nil, nil, nil}

    %{
      seq: seq,
      id: id,
      session_key: session_key,
      role: role,
      message_type: message_type,
      marker_kind: marker_kind,
      marker_from: marker_from,
      marker_to: marker_to,
      content: content,
      at: at,
      sender: sender,
      submitter: if(submitter, do: JSON.decode!(submitter)),
      device_id: device_id,
      client_message_id: client_message_id,
      reply_to_message_id: reply_to_message_id,
      reply_to_client_message_id: reply_to_client_message_id,
      llm_visible_message_id: llm_visible_message_id,
      attachments: project_attachment_delivery(JSON.decode!(attachments), delivery_results),
      attention_tier: attention_tier,
      turn_seq: turn_seq,
      is_batch_carrier: is_batch_carrier == 1,
      turn_includes_human:
        case turn_includes_human do
          1 -> true
          0 -> false
          nil -> nil
        end,
      record_event_ids: JSON.decode!(record_event_ids),
      assignment_id: assignment_id,
      job_ref: job_ref,
      harness: harness,
      model: model,
      effort: effort,
      context: context,
      # A staged human row gains its turn association when it is delivered.
      # Include that sequence so publishing the updated projection advances
      # rowVersion even when the message timestamp is unchanged.
      row_version:
        max(seq, at) + if(is_integer(turn_seq), do: turn_seq, else: 0) + delivery_result_count
    }
    |> put_turn_account(account_id, account_label)
  end

  defp project_attachment_delivery(attachments, encoded_results) do
    deliveries =
      encoded_results
      |> JSON.decode!()
      |> Map.new(fn result ->
        {result["assetId"], %{"outcome" => result["outcome"], "reason" => result["reason"]}}
      end)

    Enum.map(attachments, fn attachment ->
      case Map.fetch(deliveries, attachment["assetId"]) do
        {:ok, delivery} -> Map.put(attachment, "delivery", delivery)
        :error -> attachment
      end
    end)
  end

  defp message_sender!(row, message_type) do
    sender = nullable_string!(value(row, :sender), "sender")

    if value(row, :role) == "user" and is_nil(message_type) and
         (not is_binary(sender) or sender == "") do
      raise ArgumentError, "human message sender is projection_invalid"
    end

    sender
  end

  defp message_marker(row) do
    case {value(row, :marker_kind), value(row, :marker_from), value(row, :marker_to)} do
      {nil, nil, nil} ->
        nil

      {kind, from, to}
      when is_binary(kind) and is_binary(from) and is_binary(to) ->
        %{"kind" => kind, "from" => from, "to" => to}

      _incomplete ->
        raise ArgumentError, "message marker is projection_invalid"
    end
  end

  defp correlate(row, primary, source) do
    case row[source] do
      nil -> row
      value -> Map.put_new(row, primary, value)
    end
  end

  defp closed_projection(row, resource) do
    fields = conditional_fields!(resource, item_fields(resource), row)
    item = Map.take(row, fields)
    exact_item_keys!(resource, item, fields)
    item
  end

  defp decision_request_projection(row, revision) do
    row_version = value(row, :row_version)
    status = value(row, :status)

    validate_decision_revision!(revision, status)

    unless is_integer(row_version) and row_version > 0 do
      raise ArgumentError, "decision request rowVersion is projection_invalid"
    end

    row =
      row
      |> Map.put(:row_version, row_version)
      |> public()
      |> Map.update!("options", &decision_options!/1)
      |> decision_context!()

    validate_decision_deadline!(row)

    row =
      case row["kind"] do
        kind when kind in ~w(statute agent) ->
          case {row["lineageRung"], row["effortGeneration"]} do
            {nil, nil} ->
              row
              |> Map.put("lineageRung", 0)
              |> Map.put("effortGeneration", 0)

            _stored_values ->
              raise ArgumentError,
                    "lineageRung and effortGeneration must be null when not applicable"
          end

        "effort" ->
          if is_integer(row["lineageRung"]) and is_integer(row["effortGeneration"]) do
            row
          else
            raise ArgumentError,
                  "lineageRung and effortGeneration must be stored integers for effort"
          end

        _other_kind ->
          row
      end

    row =
      if row["kind"] == "agent" do
        Enum.reduce(~w(returnedBy returnReason returnedAt), row, &Map.put_new(&2, &1, nil))
      else
        Map.drop(row, ~w(returnedBy returnReason returnedAt))
      end

    validate_item_invariants!("decision requests", row)
    closed_projection(row, "decision requests")
  end

  defp validate_decision_revision!(revision, status) when revision in [1, 2] do
    allowed =
      if revision == 1,
        do: ~w(open answered ruled consumed withdrawn superseded),
        else: ~w(open answered returned ruled consumed withdrawn superseded)

    if status in allowed do
      :ok
    else
      raise ArgumentError, "decision request status is projection_invalid for rowSchemaRevision"
    end
  end

  defp validate_decision_revision!(_revision, _status),
    do: raise(ArgumentError, "decision request rowSchemaRevision is projection_invalid")

  defp validate_decision_deadline!(%{"kind" => "agent", "deadlineAt" => nil}), do: :ok

  defp validate_decision_deadline!(%{"kind" => kind, "deadlineAt" => deadline_at})
       when kind in ~w(statute effort) and is_integer(deadline_at) and deadline_at > 0,
       do: :ok

  defp validate_decision_deadline!(%{"kind" => kind}) when kind in ~w(statute effort agent),
    do: raise(ArgumentError, "decision request deadlineAt is projection_invalid")

  defp validate_decision_deadline!(_row), do: :ok

  defp decision_options!(nil), do: []

  defp decision_options!(options) when is_list(options) do
    Enum.map(options, fn
      label when is_binary(label) ->
        %{"label" => label}

      %{"label" => label, "effect" => effect}
      when is_binary(label) and effect in ["allow", "deny"] ->
        %{"label" => label}

      %{"label" => label} = option when is_binary(label) and not is_map_key(option, "effect") ->
        %{"label" => label}

      _invalid ->
        raise ArgumentError, "decision request options are projection_invalid"
    end)
  end

  defp decision_options!({:invalid_json, error}),
    do:
      raise(
        ArgumentError,
        "decision request options are projection_invalid: #{stored_json_error(error)}"
      )

  defp decision_options!(_invalid),
    do: raise(ArgumentError, "decision request options are projection_invalid")

  defp decision_context!(%{"context" => {:invalid_json, error}}),
    do:
      raise(
        ArgumentError,
        "decision request context is projection_invalid: #{stored_json_error(error)}"
      )

  defp decision_context!(row), do: row

  # The parser's offset, not the bytes: stored context can carry anything.
  defp stored_json_error({:invalid_byte, offset, _byte}),
    do: "stored JSON has an invalid byte at offset #{offset}"

  defp stored_json_error({:unexpected_end, offset}),
    do: "stored JSON ends unexpectedly at offset #{offset}"

  defp stored_json_error({:unexpected_sequence, offset, _bytes}),
    do: "stored JSON has an unexpected sequence at offset #{offset}"

  defp session_model_selection(row) do
    row = Map.put(row, :row_version, value(row, :row_version) || value(row, :updated_at))

    case value(row, :model) do
      %Tightbeam.Model{family: family, effort: effort, context: context} ->
        row
        |> Map.put(:model, family)
        |> Map.put(:thinking_level, effort)
        |> Map.put(:model_context, context)

      _scalar_or_nil ->
        row
    end
  end

  # The stored running model arrives as an atom-keyed map from the session row and
  # as a string-keyed map when a public item is projected again; both become the
  # one closed wire object.
  defp session_wire_running_model(row) do
    case value(row, :running_model) do
      %{} = model ->
        wire =
          Map.new(~w(id label harness), fn field ->
            {field, Map.get(model, field) || Map.get(model, String.to_existing_atom(field))}
          end)

        Map.put(row, :running_model, wire)

      _none ->
        Map.put(row, :running_model, nil)
    end
  end

  defp session_wire_overrides(row) do
    overrides = value(row, :overrides)

    wire_overrides =
      if Enum.all?(Map.keys(row), &is_binary/1) do
        overrides
      else
        case overrides do
          nil ->
            nil

          storage when is_map(storage) ->
            if map_size(storage) > 0 and
                 Enum.all?(Map.keys(storage), &(&1 in ["skills_add", "guidance_extra"])) do
              %{
                "skillsAdd" => Map.get(storage, "skills_add", []),
                "guidanceExtra" => Map.get(storage, "guidance_extra")
              }
            else
              storage
            end

          invalid ->
            invalid
        end
      end

    Map.put(row, :overrides, wire_overrides)
  end

  defp session_wire_value!(row, field, wire_field) do
    value = row |> value(field) |> normalize_session_wire_value()

    validate_wire_value!(
      value,
      item_field_type!("sessions", wire_field),
      "sessions.#{wire_field}"
    )

    value
  end

  defp normalize_session_wire_value(nil), do: nil
  defp normalize_session_wire_value(value) when is_boolean(value), do: value
  defp normalize_session_wire_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_session_wire_value(value), do: value

  defp exact!(resource, item) do
    expected = item_fields(resource)
    expected = conditional_fields!(resource, expected, item)

    if Enum.sort(Map.keys(item)) == Enum.sort(expected) do
      item
    else
      raise ArgumentError, "#{resource} projection fields do not match the ruled contract"
    end
  end

  defp reject_public_shape_drift!(row, resource) when is_map(row) do
    keys = Map.keys(row)

    if keys != [] and Enum.all?(keys, &is_binary/1) do
      expected = item_fields(resource)

      expected =
        if resource in ["wakes", "sessions"], do: conditional_fields!(resource, expected, row), else: expected

      unless Enum.sort(keys) == Enum.sort(expected) do
        raise ArgumentError, "#{resource} public item has an extra or missing field"
      end
    end

    :ok
  end

  defp value(row, field) when is_map(row) do
    camel = field |> Atom.to_string() |> camel_key()

    [field, Atom.to_string(field), camel]
    |> Enum.find_value(fn key ->
      if Map.has_key?(row, key), do: {:found, Map.fetch!(row, key)}, else: nil
    end)
    |> case do
      {:found, found} -> found
      nil -> nil
    end
  end

  defp required_string!(row, field) do
    case value(row, field) do
      value when is_binary(value) and value != "" -> value
      _ -> raise ArgumentError, "#{field} must be a non-empty string"
    end
  end

  defp nullable_string!(nil, _field), do: nil
  defp nullable_string!(value, _field) when is_binary(value), do: value

  defp nullable_string!(_value, field),
    do: raise(ArgumentError, "#{field} must be a string or null")

  defp required_integer!(row, field) do
    case value(row, field) do
      value when is_integer(value) -> value
      _ -> raise ArgumentError, "#{field} must be an integer"
    end
  end

  defp nullable_integer!(nil, _field), do: nil
  defp nullable_integer!(value, _field) when is_integer(value), do: value

  defp nullable_integer!(_value, field),
    do: raise(ArgumentError, "#{field} must be an integer or null")

  defp message_at!(row) do
    case value(row, :at) || value(row, :timestamp) do
      at when is_integer(at) -> at
      _ -> raise ArgumentError, "at must be an integer"
    end
  end

  defp message_provider(row) do
    case value(row, :provider) do
      nil ->
        case value(row, :harness) do
          nil ->
            nil

          harness when is_binary(harness) ->
            with module when not is_nil(module) <- Harness.known_module(harness),
                 family = nullable_string!(value(row, :model), "model"),
                 provider when not is_nil(provider) <-
                   Harness.historical_credential_provider(module, family) do
              Atom.to_string(provider)
            end

          _other ->
            raise ArgumentError, "harness must be a string or null"
        end

      provider ->
        nullable_string!(provider, "provider")
    end
  end

  defp message_effort(row),
    do: nullable_string!(value(row, :effort) || value(row, :thinking_level), "effort")

  defp message_context(row) do
    case value(row, :context) do
      nil -> value(row, :model_context)
      context -> context
    end
  end

  defp message_row_version!(row) do
    case value(row, :row_version) || value(row, :seq) do
      version when is_integer(version) and version > 0 -> version
      _ -> raise ArgumentError, "rowVersion must be a positive integer"
    end
  end

  defp required_version!(row) do
    case value(row, :row_version) do
      value when is_integer(value) and value > 0 -> value
      _ -> raise ArgumentError, "rowVersion must be a positive integer"
    end
  end

  defp required_boolean!(row, field) do
    case value(row, field) do
      value when is_boolean(value) -> value
      _ -> raise ArgumentError, "#{field} must be a boolean"
    end
  end

  defp required_list!(value, _field) when is_list(value), do: value
  defp required_list!(_value, field), do: raise(ArgumentError, "#{field} must be an array")

  defp required_wire_string!(value, _field) when is_binary(value), do: value
  defp required_wire_string!(_value, field), do: raise(ArgumentError, "#{field} must be a string")

  defp sorted_strings!(value, field) do
    value
    |> required_list!(field)
    |> then(fn values ->
      if Enum.all?(values, &is_binary/1),
        do: Enum.sort(values),
        else: raise(ArgumentError, "#{field} must contain only strings")
    end)
  end

  defp sorted_string_map!(value) when is_map(value) do
    value |> sorted_string_pairs!() |> Map.new()
  end

  defp sorted_string_map!(_value),
    do: raise(ArgumentError, "sessionRevisions must be a string-to-string map")

  defp encode_admin_field("identity", "sessionRevisions", value) do
    encoded =
      value
      |> sorted_string_pairs!()
      |> Enum.map_join(",", fn {key, item} ->
        JSON.encode!(key) <> ":" <> JSON.encode!(item)
      end)

    "{" <> encoded <> "}"
  end

  defp encode_admin_field(_resource, _field, value), do: JSON.encode!(value)

  defp sorted_string_pairs!(value) when is_map(value) do
    if Enum.all?(value, fn {key, item} -> is_binary(key) and is_binary(item) end) do
      Enum.sort_by(value, &elem(&1, 0))
    else
      raise ArgumentError, "sessionRevisions must be a string-to-string map"
    end
  end

  defp sorted_string_pairs!(_value),
    do: raise(ArgumentError, "sessionRevisions must be a string-to-string map")

  defp state_name(:ready), do: "ready"
  defp state_name(:relearn_conflicted), do: "relearn_conflicted"
  defp state_name(value) when is_binary(value), do: value
  defp state_name(_value), do: raise(ArgumentError, "unknown identity state")

  defp camel_key(field) do
    field
    |> String.split("_")
    |> case do
      [head | tail] -> head <> Enum.map_join(tail, &String.capitalize/1)
      [] -> ""
    end
  end

  defp turn_account_columns(source) do
    if account_projection_storage?(source) do
      "t.accountId, (SELECT account.label FROM provider_accounts AS account WHERE account.id = t.accountId)"
    else
      "NULL, NULL"
    end
  end

  defp account_projection_storage?(source) do
    query(source, "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='provider_accounts'", []) ==
      [[1]]
  end

  defp query(%Txn{} = txn, sql, params), do: Txn.q(txn, sql, params)

  defp with_read_transaction(%Txn{} = txn, fun), do: fun.(txn)

  # Session history, turns, wakes, work items and assignments pages read here.
  # They run on a read connection, never in the database writer.
  defp with_read_transaction(db, fun), do: DB.read_transaction!(db, fun)

  defp query(db, sql, params) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end

  defp public(row) when is_struct(row), do: row |> Map.from_struct() |> public()

  defp public(row) when is_map(row) do
    Map.new(row, fn {key, value} -> {wire_key(key), public(value)} end)
    |> Map.reject(fn {key, _value} -> MapSet.member?(@secret_keys, key) end)
    |> ensure_row_version()
  end

  defp public(rows) when is_list(rows), do: Enum.map(rows, &public/1)
  defp public(nil), do: nil
  defp public(value) when is_boolean(value), do: value
  defp public(value) when is_atom(value), do: Atom.to_string(value)
  defp public(value), do: value

  defp ensure_row_version(row) do
    version = row["rowVersion"] || natural_version(row)

    if is_integer(version), do: Map.put_new(row, "rowVersion", version), else: row
  end

  defp natural_version(row) do
    ~w(updatedAt endedAt firedAt canceledAt closedAt retiredAt ruledAt withdrawnAt startedAt createdAt openedAt ts seq id)
    |> Enum.map(&row[&1])
    |> Enum.filter(&is_integer/1)
    |> Enum.max(fn -> nil end)
  end

  defp wire_key(key) when is_binary(key), do: key

  defp wire_key(key) when is_atom(key) do
    key
    |> Atom.to_string()
    |> String.split("_")
    |> case do
      [head | tail] -> head <> Enum.map_join(tail, &String.capitalize/1)
      [] -> ""
    end
  end

  defp wire_key(key), do: to_string(key)
end
