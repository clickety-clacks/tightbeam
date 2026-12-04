defmodule Tightbeam.WakeStore do
  @moduledoc false

  alias Tightbeam.DB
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
    "SELECT wakeId, sessionKey, targetRole, origin, prompt, consumer, dueAt, state, createdAt, firedAt, reresolve, reresolveSeed, reresolveRung, conditionKind, conditionScope, conditionAfterId, firedBy, creatorSessionKey, rumination, work_item_id, assignmentId, canceledAt, targetGate, class, classElection, deliveryRule, digest, summon, ownerUserId, obligationRef, waitMode, predicate, resolverKind, resolverId, resolverHolder, resolverAddressee, necessity, verificationAssignmentId, verificationHolderKey, selectedPolicyName, verificationState, verificationAttestId, verificationNoticeWakeId, originatingTurnSeq, recognitionAt, recognitionPath, recognitionReason, recognitionEvidence, recognitionDisposition, recognitionTransition, deliveredTurnSeq,(SELECT reason FROM wake_wait_reasons WHERE wakeId=wakes.wakeId)#{extra_columns} FROM wakes"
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
