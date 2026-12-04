defmodule Tightbeam.WakeStore do
  @moduledoc false

  alias Tightbeam.{DB, RetiredEffortWakes, WakeMessages}
  alias Tightbeam.DB.Txn

  def get(db, wake_id) do
    {:ok, rows} = DB.query(db, select_sql() <> " WHERE wakeId = ?1", [wake_id])
    decode_lookup(rows)
  end

  def get_in_txn(%Txn{} = txn, wake_id) do
    txn
    |> Txn.q(select_sql() <> " WHERE wakeId=?1", [wake_id])
    |> decode_lookup()
  end

  defp decode_lookup([row]), do: decode(row)
  defp decode_lookup([]), do: nil

  def select_sql(extra_columns \\ "") do
    "SELECT wakeId, sessionKey, targetRole, origin, #{WakeMessages.prompt_sql()}, consumer, dueAt, state, createdAt, firedAt, reresolve, reresolveSeed, reresolveRung, conditionKind, conditionScope, conditionAfterId, firedBy, creatorSessionKey, rumination, work_item_id, assignmentId, canceledAt, targetGate, class, classElection, deliveryRule, digest, summon, ownerUserId, obligationRef, waitMode, predicate, resolverKind, resolverId, resolverHolder, resolverAddressee, necessity, verificationAssignmentId, verificationHolderKey, selectedPolicyName, verificationState, verificationAttestId, verificationNoticeWakeId, originatingTurnSeq, recognitionAt, recognitionPath, recognitionReason, recognitionEvidence, recognitionDisposition, recognitionTransition, deliveredTurnSeq,(SELECT reason FROM wake_wait_reasons WHERE wakeId=wakes.wakeId)#{extra_columns} FROM wakes"
  end

  def decode([
        wake_id,
        session_key,
        target_role,
        origin,
        prompt,
        consumer,
        due_at,
        state,
        created_at,
        fired_at,
        reresolve,
        reresolve_seed,
        reresolve_rung,
        condition_kind,
        condition_scope,
        condition_after_id,
        fired_by,
        creator_session_key,
        rumination,
        work_item_id,
        assignment_id,
        canceled_at,
        target_gate,
        class,
        class_election,
        delivery_rule,
        digest,
        summon,
        owner_user_id,
        obligation_ref,
        wait_mode,
        predicate,
        resolver_kind,
        resolver_id,
        resolver_holder,
        resolver_addressee,
        necessity,
        verification_assignment_id,
        verification_holder_key,
        selected_policy_name,
        verification_state,
        verification_attest_id,
        verification_notice_wake_id,
        originating_turn_seq,
        recognition_at,
        recognition_path,
        recognition_reason,
        recognition_evidence,
        recognition_disposition,
        recognition_transition,
        delivered_turn_seq,
        wait_reason
      ]) do
    %{
      wake_id: wake_id,
      session_key: session_key,
      target_role: target_role,
      origin: origin,
      prompt: prompt,
      consumer: consumer,
      due_at: due_at,
      state: state,
      created_at: created_at,
      fired_at: fired_at,
      reresolve: reresolve,
      reresolve_seed: reresolve_seed,
      reresolve_rung: reresolve_rung,
      condition_kind: condition_kind,
      condition_scope: condition_scope,
      condition_after_id: condition_after_id,
      fired_by: fired_by,
      creator_session_key: creator_session_key,
      rumination: rumination == 1,
      work_item_id: work_item_id,
      assignment_id: assignment_id,
      canceled_at: canceled_at,
      target_gate: target_gate,
      class: class,
      class_election: class_election,
      delivery_rule: delivery_rule,
      digest: digest == 1,
      summon: summon == 1,
      owner_user_id: owner_user_id,
      obligation_ref: obligation_ref,
      wait_mode: wait_mode,
      predicate: decode_optional(predicate),
      resolver_kind: resolver_kind,
      resolver_id: resolver_id,
      resolver_holder: resolver_holder,
      resolver_addressee: resolver_addressee,
      necessity: necessity,
      verification_assignment_id: verification_assignment_id,
      verification_holder_key: verification_holder_key,
      selected_policy_name: selected_policy_name,
      verification_state: verification_state,
      verification_attest_id: verification_attest_id,
      verification_notice_wake_id: verification_notice_wake_id,
      originating_turn_seq: originating_turn_seq,
      recognition_at: recognition_at,
      recognition_path: recognition_path,
      recognition_reason: recognition_reason,
      recognition_evidence: decode_optional(recognition_evidence),
      recognition_disposition: recognition_disposition,
      recognition_transition: decode_optional(recognition_transition),
      delivered_turn_seq: delivered_turn_seq,
      wait_reason: wait_reason
    }
  end

  def prompt_eligibility_sql(wake) do
    """
    #{wake}.digest=0 AND COALESCE(#{wake}.deliveryRule,'')<>'turn-boundary-digest r1'
    AND #{RetiredEffortWakes.retired_prompt_sql(:exclude, wake)}
    AND (#{wake}.conditionKind IS NULL OR #{wake}.firedAt IS NOT NULL)
    AND (#{wake}.waitMode IS NULL OR #{wake}.recognitionAt IS NOT NULL)
    """
  end

  # A recipient-specific pass considers only the sources that can resolve to
  # that recipient: its own session-addressed prompts, prompts for a role bound
  # to it, and role prompts whose role resolves to no active session (so they
  # are still disposed of promptly). A session-addressed prompt resolves only to
  # its own stored session (Tightbeam.Delivery.delivery_target/3), so prompts addressed to
  # other sessions can never belong to this recipient. Without this, every turn
  # end walked every prompt due anywhere in the org.
  @recipient_candidates_sql """
  AND w.wakeId IN (
    SELECT c.wakeId FROM wakes c
    WHERE c.sessionKey=?2 AND c.state='pending' AND c.consumer='prompt'
      AND c.targetRole IS NULL
    UNION ALL
    SELECT c.wakeId FROM wakes c
    WHERE c.targetRole IS NOT NULL AND c.state='pending' AND c.consumer='prompt'
      AND NOT EXISTS (
        SELECT 1 FROM roles r JOIN sessions s ON s.sessionKey=r.boundSessionKey
        WHERE r.name=c.targetRole AND s.state='active' AND s.sessionKey<>?2))
  """

  # Every ready source in the org (`:all`), or only those that can resolve to
  # one recipient (`:recipient`, parameter ?2).
  defp ready_sources_sql(scope) when scope in [:all, :recipient] do
    candidates = if scope == :recipient, do: @recipient_candidates_sql, else: ""

    """
      SELECT w.wakeId FROM wakes w
      WHERE w.state='pending' AND w.consumer='prompt'
        #{candidates}
        AND #{prompt_eligibility_sql("w")}
        AND (w.dueAt<=?1 OR w.firedAt IS NOT NULL OR w.recognitionAt IS NOT NULL)
        AND (w.dueAt<=?1 OR NOT EXISTS (
          SELECT 1 FROM wake_retry_attempts r WHERE r.wakeId=w.wakeId))
        AND NOT EXISTS (SELECT 1 FROM notice_batch_members m
          WHERE m.sourceWakeId=w.wakeId AND m.state IN ('active','included'))
      ORDER BY CASE w.class WHEN 'algedonic' THEN 0 WHEN 'blocker' THEN 1
        WHEN 'input-needed' THEN 2 WHEN 'status-query' THEN 3
        WHEN 'fyi' THEN 4 WHEN 'information' THEN 4 ELSE 5 END,
        w.createdAt,COALESCE((SELECT root.rowid FROM wake_retry_attempts r
          JOIN wakes root ON root.wakeId=r.rootWakeId WHERE r.wakeId=w.wakeId),w.rowid)
    """
  end

  def ready_source_ids_in_txn(%Txn{} = txn, at, recipient) do
    {sql, params} =
      if is_nil(recipient),
        do: {ready_sources_sql(:all), [at]},
        else: {ready_sources_sql(:recipient), [at, recipient]}

    txn
    |> Txn.q(sql, params)
    |> Enum.map(&hd/1)
  end

  def retry_lineage_in_txn(%Txn{} = txn, wake_id) do
    case Txn.q(
           txn,
           """
           SELECT rootWakeId,attempt,sourceTurnSeq,retryWakeId FROM wake_retry_attempts
           WHERE wakeId=?1
           """,
           [wake_id]
         ) do
      [] -> {wake_id, 0, nil, nil}
      [[root, attempt, previous_seq, successor]] -> {root, attempt, previous_seq, successor}
    end
  end

  def retry_wake_id(root_wake_id, attempt) do
    digest = :crypto.hash(:sha256, "#{root_wake_id}:#{attempt}")
    "wr_" <> Base.encode16(digest, case: :lower)
  end

  defp decode_optional(nil), do: nil
  defp decode_optional(value), do: JSON.decode!(value)
end
