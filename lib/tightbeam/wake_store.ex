defmodule Tightbeam.WakeStore do
  @moduledoc false

  alias Tightbeam.{DB, RetiredEffortWakes, WakeMessages, WakeTriggers}
  alias Tightbeam.DB.Txn

  @columns ~w(wakeId sessionKey targetRole origin prompt consumer dueAt state createdAt firedAt
    reresolve reresolveSeed reresolveRung conditionKind conditionScope conditionAfterId firedBy
    creatorSessionKey rumination work_item_id assignmentId canceledAt targetGate class
    classElection deliveryRule digest summon ownerUserId obligationRef waitMode predicate
    resolverKind resolverId resolverHolder resolverAddressee necessity verificationAssignmentId
    verificationHolderKey selectedPolicyName verificationState verificationAttestId
    verificationNoticeWakeId originatingTurnSeq recognitionAt recognitionPath recognitionReason
    recognitionEvidence recognitionDisposition recognitionTransition deliveredTurnSeq)

  @trigger_columns WakeTriggers.columns()

  def get(db, wake_id) do
    {:ok, rows} = DB.query(db, select_sql() <> " WHERE wakeId = ?1", [wake_id])
    decode_lookup(rows)
  end

  def get_in_txn(%Txn{} = txn, wake_id, layout \\ :mixed) do
    txn
    |> Txn.q(select_sql("", layout) <> " WHERE wakeId=?1", [wake_id])
    |> decode_lookup()
  end

  defp decode_lookup([row]), do: decode(row)
  defp decode_lookup([]), do: nil

  def select_sql(extra_columns \\ "", layout \\ :mixed) do
    trigger = if layout == :mixed, do: "trigger_row"
    columns = Enum.map_join(@columns, ", ", &project_column(&1, trigger))
    join = if trigger, do: "LEFT JOIN wake_triggers AS trigger_row USING (wakeId)", else: ""

    """
    SELECT #{columns},
           (SELECT reason FROM wake_wait_reasons WHERE wakeId=wakes.wakeId)#{extra_columns}
    FROM wakes #{join}
    """
  end

  defp project_column("prompt", _trigger), do: WakeMessages.prompt_sql()

  def due_at_sql(wake, trigger) do
    """
    CASE WHEN #{wake}.consumer='cron' THEN COALESCE(
      (SELECT nextDueAt FROM cron_wake_jobs WHERE wakeId=#{wake}.wakeId), #{wake}.dueAt)
    ELSE #{WakeTriggers.field_sql(wake, trigger, "dueAt")} END
    """
  end

  defp project_column("dueAt", trigger), do: "#{due_at_sql("wakes", trigger)} AS dueAt"

  # The companion owns the entire trigger, including nullable fields.
  defp project_column(column, trigger) when column in @trigger_columns,
    do: "#{WakeTriggers.field_sql("wakes", trigger, column)} AS #{column}"

  defp project_column(column, _trigger), do: "wakes.#{column}"

  def trigger_layout_in_txn(%Txn{} = txn) do
    case Txn.q(txn, "SELECT 1 FROM wake_triggers LIMIT 1") do
      [] -> :inline
      [[1]] -> :mixed
    end
  end

  # Both branches can seek their own condition index. The predecessor census
  # runs before companion storage exists and uses only the inline selection.
  def condition_candidates_sql(kind, scope, layout \\ :mixed) do
    inline = """
    SELECT w.wakeId, w.rowid AS rid, w.dueAt, w.conditionAfterId
    FROM wakes w INDEXED BY wakes_condition
    WHERE w.state IN ('pending','fired','canceled')
      AND w.conditionKind=#{kind} AND w.conditionScope=#{scope}
    """

    case layout do
      :inline ->
        inline

      :mixed ->
        inline <>
          """
            AND NOT EXISTS (SELECT 1 FROM wake_triggers t WHERE t.wakeId=w.wakeId)
          UNION ALL
          SELECT w.wakeId, w.rowid AS rid, t.dueAt, t.conditionAfterId
          FROM wake_triggers t INDEXED BY wake_triggers_condition
          CROSS JOIN wakes w ON w.wakeId=t.wakeId
          WHERE t.conditionKind=#{kind} AND t.conditionScope=#{scope}
            AND w.state IN ('pending','fired','canceled')
          """
    end
  end

  def fact_matches_sql(fact_filter, layout \\ :mixed, result \\ :candidates) do
    candidates = "'C' AS branch, w.wakeId, f.id AS factId, f.scope, w.rowid AS rid"
    columns = if layout == :inline and result == :wake_ids, do: "w.wakeId", else: candidates
    join = if layout == :mixed, do: "CROSS JOIN", else: "JOIN"

    inline = """
    SELECT #{columns}
    FROM condition_facts f
    #{join} wakes w INDEXED BY wakes_condition ON w.conditionKind=f.kind
    WHERE #{fact_filter} AND w.state='pending' AND w.firedAt IS NULL
      AND f.id>w.conditionAfterId
    """

    # Companion rows outlive their wake, so seeking them by kind would walk
    # every same-kind wait ever filed. Collect the pending companions once
    # (LIMIT -1 keeps the subquery from being flattened back into that seek)
    # and join the fact window to them: cost follows the pending count, not
    # trigger history.
    mixed = """
    AND NOT EXISTS (SELECT 1 FROM wake_triggers t WHERE t.wakeId=w.wakeId)
    UNION ALL
      SELECT #{columns}
    FROM condition_facts f
    CROSS JOIN (
      SELECT w.rowid AS rid, t.conditionKind AS kind, t.conditionAfterId AS afterId
      FROM wakes w INDEXED BY wakes_due
      CROSS JOIN wake_triggers t ON t.wakeId=w.wakeId
      WHERE w.state='pending' AND w.firedAt IS NULL AND t.conditionKind IS NOT NULL
      LIMIT -1
    ) pending ON pending.kind=f.kind
    CROSS JOIN wakes w ON w.rowid=pending.rid
    WHERE #{fact_filter} AND f.id>pending.afterId
    """

    case {layout, result} do
      {:inline, :wake_ids} -> inline <> " ORDER BY f.id,w.rowid"
      {:inline, :candidates} -> inline <> " ORDER BY factId,rid"
      {:mixed, :wake_ids} -> "SELECT wakeId FROM (#{inline <> mixed}) ORDER BY factId,rid"
      {:mixed, :candidates} -> inline <> mixed <> " ORDER BY factId,rid"
    end
  end

  @no_deadline 253_402_300_799_000

  defp compact_deadline_possible_sql do
    # Put the time parameter before the partial-index predicate so SQLite
    # uses the actual deadline as the upper bound of the seek.
    """
    (?1>=#{@no_deadline} OR EXISTS (
      SELECT 1 FROM wake_triggers INDEXED BY wake_triggers_due
      WHERE dueAt<=?1 AND dueAt<#{@no_deadline}
    ))
    """
  end

  def fallback_candidates_sql do
    # Enumerate pending identities in filing order so the shared limit can
    # stop either format without sorting past trigger history.
    """
    SELECT 'F' AS branch, w.wakeId, NULL AS factId, NULL AS scope, w.rowid AS rid
    FROM wakes w LEFT JOIN wake_triggers t ON t.wakeId=w.wakeId
    WHERE w.rowid IN (
      SELECT rowid FROM wakes INDEXED BY wakes_due
      WHERE state='pending' AND dueAt<=CASE
        WHEN #{compact_deadline_possible_sql()} THEN 9223372036854775807 ELSE ?1 END
    )
      AND w.firedAt IS NULL
      AND ((t.wakeId IS NULL AND w.dueAt<=?1 AND w.conditionKind IS NOT NULL)
        OR (t.wakeId IS NOT NULL AND t.dueAt<=?1 AND t.conditionKind IS NOT NULL))
    ORDER BY rid LIMIT ?2
    """
  end

  def due_candidate_ids_sql do
    """
    SELECT w.wakeId FROM wakes w INDEXED BY wakes_due
    WHERE w.state='pending' AND w.dueAt<=?1
      AND NOT EXISTS (SELECT 1 FROM wake_triggers t WHERE t.wakeId=w.wakeId)
    UNION ALL
    SELECT w.wakeId FROM wakes w INDEXED BY wakes_due
    CROSS JOIN wake_triggers t ON t.wakeId=w.wakeId
    WHERE #{compact_deadline_possible_sql()} AND w.state='pending' AND t.dueAt<=?1
    """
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

  def prompt_eligibility_sql(wake, trigger \\ nil) do
    """
    #{wake}.digest=0 AND COALESCE(#{wake}.deliveryRule,'')<>'turn-boundary-digest r1'
    AND #{RetiredEffortWakes.retired_prompt_sql(:exclude, wake)}
    AND (#{WakeTriggers.field_sql(wake, trigger, "conditionKind")} IS NULL OR #{wake}.firedAt IS NOT NULL)
    AND (#{WakeTriggers.field_sql(wake, trigger, "waitMode")} IS NULL OR
         #{WakeTriggers.field_sql(wake, trigger, "recognitionAt")} IS NOT NULL)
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
  defp ready_sources_sql(scope, layout) when scope in [:all, :recipient] do
    candidates = if scope == :recipient, do: @recipient_candidates_sql, else: ""
    trigger = if layout == :mixed, do: "t"
    join = if trigger, do: "LEFT JOIN wake_triggers t ON t.wakeId=w.wakeId", else: ""
    due_at = WakeTriggers.field_sql("w", trigger, "dueAt")
    recognition_at = WakeTriggers.field_sql("w", trigger, "recognitionAt")

    """
      SELECT w.wakeId FROM wakes w #{join}
      WHERE w.state='pending' AND w.consumer='prompt'
        #{candidates}
        AND (#{due_at}<=?1 OR w.firedAt IS NOT NULL OR #{recognition_at} IS NOT NULL)
        AND #{prompt_eligibility_sql("w", trigger)}
        AND (#{due_at}<=?1 OR NOT EXISTS (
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
    layout = trigger_layout_in_txn(txn)

    {sql, params} =
      if is_nil(recipient),
        do: {ready_sources_sql(:all, layout), [at]},
        else: {ready_sources_sql(:recipient, layout), [at, recipient]}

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
