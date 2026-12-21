defmodule Tightbeam.RateLimitReset do
  @moduledoc false

  alias Tightbeam.{AccountSelection, AccountSelectionReads, DB, EventLog, HarnessProcess, Wakes}
  alias Tightbeam.DB.Txn
  alias Tightbeam.Harness.Claude

  @consumer "rate_limit_reset"
  @account_prefix "account-rate-limit-reset:"

  # The effective wake survives deletion of the shared admission fence. A
  # later independent close must not reinstate a quota hold already lifted.
  @ddl """
  CREATE TABLE IF NOT EXISTS harness_rate_limit_reset_owners (
    incidentId TEXT PRIMARY KEY REFERENCES harness_health_incidents(id) ON DELETE CASCADE,
    wakeId TEXT NOT NULL,
    releasedAt INTEGER
  );
  """

  def ensure_schema(db) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        :ok = Txn.exec(txn, @ddl)
        recover_legacy_releases_in_txn(txn)
      end)

    :ok
  end

  # A legacy release event is evidence of actual admission. A fired wake
  # without that event may have been consumed on an unrelated or superseded
  # hold. Leave any extant legacy fence to its own settlement path.
  defp recover_legacy_releases_in_txn(txn) do
    Txn.q(txn, legacy_release_recovery_sql(), [@consumer, Claude.wire_name()])

    :ok
  end

  # Startup runs this while holding the single writer. Drive it from the few
  # open rate-limit incidents: CROSS JOIN fixes that order, and the redundant
  # failureClass!='other' lets the open-incident partial index serve it. Left
  # to itself the planner starts from every fired wake, by state.
  @doc false
  def legacy_release_recovery_sql do
    """
    WITH releases AS (
      SELECT e.id, e.ts, i.id AS incidentId, i.harness, i.host,
             CASE WHEN json_valid(e.detail) THEN e.detail ELSE '{}' END AS payload
      FROM harness_health_incidents i
      CROSS JOIN lifecycle_events e ON e.subject=i.id AND e.kind='rate_limit_hold_released'
      WHERE i.state='open' AND i.failureClass='rate-limit-dead' AND i.failureClass!='other'
        AND i.harness=?2
        AND NOT EXISTS (
          SELECT 1 FROM harness_rate_limit_reset_owners owner WHERE owner.incidentId=i.id
        )
        AND NOT EXISTS (
          SELECT 1 FROM harness_park_fences f WHERE f.adapterKey=i.harness || ':shared@' || i.host
        )
    ), proved AS (
      SELECT r.incidentId,w.wakeId,r.payload->>'releasedAt' AS releasedAt,
             row_number() OVER (PARTITION BY r.incidentId ORDER BY r.id DESC) AS ordinal
      FROM releases r
      CROSS JOIN harness_health_observations o ON o.id=r.payload->>'observationId'
        AND o.incidentId=r.incidentId AND o.failureClass='rate-limit-dead'
        AND o.harness=r.harness AND o.host=r.host
      CROSS JOIN wakes w ON w.wakeId='rate-limit-reset:' || o.id AND w.prompt=o.id
      WHERE w.consumer=?1 AND w.state='fired' AND w.firedAt>=w.dueAt
        AND w.dueAt=r.payload->>'resetAt'
        AND json_type(r.payload,'$.resetAt')='integer'
        AND json_type(r.payload,'$.releasedAt')='integer'
        AND r.payload->>'releasedAt' BETWEEN w.dueAt AND r.ts
        AND w.firedAt<=r.ts
        AND NOT EXISTS (
          SELECT 1 FROM harness_health_observations newer
          CROSS JOIN wakes pending ON pending.wakeId='rate-limit-reset:' || newer.id
            AND pending.prompt=newer.id
          WHERE newer.incidentId=r.incidentId AND pending.consumer=?1
            AND pending.state IN ('pending','fired') AND pending.wakeId<>w.wakeId
            AND (
              pending.dueAt>r.payload->>'releasedAt'
              OR pending.createdAt>r.payload->>'releasedAt'
              OR (pending.createdAt=r.payload->>'releasedAt' AND pending.rowid>w.rowid)
            )
        )
    )
    INSERT INTO harness_rate_limit_reset_owners (incidentId,wakeId,releasedAt)
    SELECT incidentId,wakeId,releasedAt FROM proved WHERE ordinal=1
    """
  end

  def schedule_in_txn(%Txn{} = txn, session, result, reset_at) do
    with true <- is_integer(reset_at),
         {_, %{observationId: observation_id}} <- result do
      wake_id = "rate-limit-reset:" <> observation_id

      if Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1", [wake_id]) == [] do
        Wakes.schedule_in_txn(txn, %{
          wake_id: wake_id,
          session_key: session.session_key,
          origin: "process:tightbeam",
          consumer: @consumer,
          prompt: observation_id,
          due_at: reset_at
        })

        case open_incident(txn, observation_id) do
          [[incident_id, harness, host]] ->
            # A retry can rearm an open incident without claiming its launch.
            HarnessProcess.fence_in_txn(
              txn,
              {Tightbeam.Harness.parse!(harness).id(), "shared", host}
            )

            bind_in_txn(txn, incident_id, wake_id)

          [] ->
            :ok
        end
      end
    end

    :ok
  end

  def schedule_account_in_txn(%Txn{} = txn, session, account_id, turn_seq) do
    case Txn.q(
           txn,
           """
           SELECT id,resetAt FROM account_limits
           WHERE accountId=?1 AND scope='account' AND clearedAt IS NULL AND evidenceTurnSeq=?2
           """,
           [account_id, turn_seq]
         ) do
      [[limit_id, reset_at]] when is_integer(reset_at) ->
        wake_id = account_wake_id(limit_id, reset_at, turn_seq)

        if Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1", [wake_id]) == [] do
          Wakes.schedule_in_txn(txn, %{
            wake_id: wake_id,
            session_key: session.session_key,
            origin: "process:tightbeam",
            consumer: @consumer,
            prompt: limit_id,
            due_at: reset_at
          })
        end

      _ ->
        :ok
    end

    :ok
  end

  # A provider-stated reset may have already asked for a throwaway check by
  # the time the adapter reports it cannot make one. Give that same limit a
  # real-turn trial, still due at the provider's original reset.
  def schedule_skipped_probe_in_txn(%Txn{} = txn, %{"accountId" => account_id}) do
    case Txn.q(
           txn,
           """
           SELECT standing.id,standing.resetAt,standing.evidenceTurnSeq,turn.sessionKey
           FROM account_limits standing JOIN turns turn ON turn.seq=standing.evidenceTurnSeq
           WHERE standing.accountId=?1 AND standing.scope='account'
             AND standing.clearedAt IS NULL AND standing.resetSource='provider_stated'
           """,
           [account_id]
         ) do
      [[limit_id, reset_at, turn_seq, session_key]] when is_integer(reset_at) ->
        original = account_wake_id(limit_id, reset_at, turn_seq)
        trial = original <> ":recovery-trial"

        if Txn.q(
             txn,
             "SELECT 1 FROM wakes WHERE (wakeId=?1 AND state='pending') OR wakeId=?2",
             [original, trial]
           ) == [] do
          Wakes.schedule_in_txn(txn, %{
            wake_id: trial,
            session_key: session_key,
            origin: "process:tightbeam",
            consumer: @consumer,
            prompt: limit_id,
            due_at: reset_at
          })
        end

      _ ->
        :ok
    end

    :ok
  end

  def schedule_skipped_probe_in_txn(_txn, _route), do: :ok

  # A route with no recovery check lifts only at a reset, so the accounts that
  # readings show to be out need theirs scheduled too.
  def schedule_read_accounts_in_txn(%Txn{} = txn, session, harness, observed_at, turn_seq) do
    unless AccountSelection.recovery_check?(harness) do
      txn
      |> AccountSelection.record_read_exhaustion_in_txn(
        harness,
        session.host,
        observed_at,
        turn_seq
      )
      |> Enum.each(&schedule_account_in_txn(txn, session, &1, turn_seq))
    end

    :ok
  end

  def release(db, %{wake_id: wake_id}) do
    DB.transaction(db, fn txn ->
      at = System.system_time(:millisecond)

      case Txn.q(
             txn,
             "SELECT prompt,dueAt FROM wakes WHERE wakeId=?1 AND consumer=?2 AND state='pending'",
             [wake_id, @consumer]
           ) do
        [[reference, due_at]] when due_at <= at ->
          case wake_id do
            <<@account_prefix, _::binary>> ->
              released =
                if account_trials_available?(txn),
                  do: release_account_in_txn(txn, reference, wake_id, due_at, at),
                  else: :ok

              if released == :ok, do: Wakes.consume_internal_in_txn(txn, wake_id)
              released

            _ ->
              consume_reset_in_txn(txn, wake_id, open_incident(txn, reference))
          end

        [[_, _]] ->
          {:deferred, :before_reset}

        [] ->
          :already_consumed
      end
    end)
  end

  defp account_wake_id(id, reset_at, evidence_turn_seq),
    do: "#{@account_prefix}#{id}:#{reset_at}:#{evidence_turn_seq}"

  defp release_account_in_txn(txn, limit_id, wake_id, due_at, at) do
    case Txn.q(
           txn,
           """
           SELECT standing.resetSource,standing.evidenceTurnSeq,account.id,account.harness,account.host
           FROM account_limits standing JOIN provider_accounts account ON account.id=standing.accountId
           WHERE standing.id=?1 AND standing.scope='account'
             AND standing.resetAt=?2 AND standing.clearedAt IS NULL
           """,
           [limit_id, due_at]
         ) do
      [[reset_source, evidence_turn_seq, account_id, harness, host]] ->
        original = account_wake_id(limit_id, due_at, evidence_turn_seq)

        by_reset? =
          reset_source == "provider_stated" and
            Tightbeam.HarnessHealth.RecoveryCheck.wait_for_reset_in_txn?(txn, account_id)

        if wake_id == original or (by_reset? and wake_id == original <> ":recovery-trial") do
          cause = if reset_source == "assumed", do: "assumed_expiry", else: "reset_passed"
          only_reset? = only_reset_lifts?(txn, harness, host) or by_reset?
          key = {Tightbeam.Harness.parse!(harness).id(), "shared", host}
          shared_only? = by_reset? and not HarnessProcess.route_parked_in_txn?(txn, key)

          any_account? =
            only_reset? and not shared_only? and
              AccountSelectionReads.switching_enabled_in_txn?(txn, harness)

          trial = %{any_account?: any_account?, shared_only?: shared_only?}

          cond do
            (reset_source == "provider_stated" or only_reset?) and
                admit_trial_in_txn(txn, account_id, harness, host, at, trial) ->
              AccountSelection.clear_limit_in_txn(txn, limit_id, at, cause)

            # The engines stopped for the hold are still closing. Nothing else
            # will lift it, so this reset is tried again.
            only_reset? and
                not trial_settled?(txn, harness, host, shared_only?) ->
              :retry

            only_reset? ->
              AccountSelection.clear_limit_in_txn(txn, limit_id, at, cause)

            true ->
              AccountSelection.settle_limit_in_txn(txn, limit_id, at, cause)
              :ok
          end
        else
          :ok
        end

      [] ->
        :ok
    end
  end

  # A hold opened because every account was out marks its route, and then only a
  # recovery check lifts it. Without a check, a reset must. Any other hold has
  # its own timer.
  defp only_reset_lifts?(txn, harness, host) do
    key = {Tightbeam.Harness.parse!(harness).id(), "shared", host}
    not AccountSelection.recovery_check?(harness) and HarnessProcess.route_parked_in_txn?(txn, key)
  end

  # Normally only the serving account is tried at its reset. `any_account?` is
  # for a hold that only a reset lifts, with automatic switching on: whichever
  # account resets first is tried, and serves.
  defp admit_trial_in_txn(txn, account_id, harness, host, at, trial) do
    key = {Tightbeam.Harness.parse!(harness).id(), "shared", host}

    if HarnessProcess.parked_in_txn?(txn, key) and
         trial_settled?(txn, harness, host, trial.shared_only?) do
      Txn.q(
        txn,
        """
        INSERT OR IGNORE INTO account_reset_trials(accountId)
        SELECT account.id FROM provider_accounts account
        LEFT JOIN account_serving serving
          ON serving.harness=account.harness AND serving.host=account.host
        WHERE account.id=?1 AND account.enabled=1 AND account.loginState='signed_in'
          AND ((?3=1 AND account.slot='shared') OR
               (?3=0 AND (?2=1 OR serving.accountId=account.id)))
          AND EXISTS (
            SELECT 1 FROM harness_health_incidents incident
            WHERE incident.harness=account.harness AND incident.host=account.host
              AND incident.failureClass='rate-limit-dead' AND incident.state='open'
          )
        """,
        [account_id, if(trial.any_account?, do: 1, else: 0), if(trial.shared_only?, do: 1, else: 0)]
      )

      if Txn.changes(txn) == 1 do
        if trial.any_account?,
          do: :ok = AccountSelection.serve_recovered_in_txn(txn, harness, host, account_id)

        HarnessProcess.complete_proven_park_in_txn(txn, key)

        EventLog.lifecycle_in_txn(
          txn,
          "rate_limit_hold_released",
          account_id,
          JSON.encode!(%{accountId: account_id, releasedAt: at})
        )

        HarnessProcess.resume_queued_in_txn(txn, harness, host)
        true
      else
        false
      end
    else
      false
    end
  end

  defp trial_settled?(txn, harness, host, true),
    do: Tightbeam.HarnessRouteCustody.shared_settled_in_txn?(txn, harness, host)

  defp trial_settled?(txn, harness, host, false),
    do: Tightbeam.HarnessRouteCustody.route_settled_in_txn?(txn, harness, host)

  def claim_account_trial_in_txn(txn, account_id, turn_seq) do
    if account_trials_available?(txn) do
      Txn.q(
        txn,
        "UPDATE account_reset_trials SET firstTurnSeq=?2 WHERE accountId=?1 AND firstTurnSeq IS NULL",
        [account_id, turn_seq]
      )
    end

    :ok
  end

  def account_trials_available?(txn) do
    Txn.q(txn, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='account_reset_trials'") !=
      []
  end

  def finish_ledger_account_trial_in_txn(txn, turn_seq, terminal, enabled?, at) do
    if (enabled? or terminal == "failed_unknown") and account_trials_available?(txn) do
      finish_account_trial_in_txn(txn, turn_seq, terminal == "delivered", at)
    end

    :ok
  end

  def finish_account_trial_in_txn(txn, turn_seq, succeeded?, at) do
    case Txn.q(
           txn,
           """
           SELECT account.id,account.harness,account.host FROM account_reset_trials trial
           JOIN provider_accounts account ON account.id=trial.accountId
           WHERE trial.firstTurnSeq=?1
           """,
           [turn_seq]
         ) do
      [[account_id, harness, host]] ->
        Txn.q(txn, "DELETE FROM account_reset_trials WHERE firstTurnSeq=?1", [turn_seq])

        # Without a recovery check a hold opened here could never lift, whatever the
        # switching setting. A usage limit opens its own hold, and any other failure
        # is that turn's alone.
        if succeeded? or not AccountSelection.recovery_check?(harness) or
             Tightbeam.HarnessHealth.RecoveryCheck.wait_for_reset_in_txn?(txn, account_id) do
          HarnessProcess.resume_queued_in_txn(txn, harness, host)
        else
          HarnessProcess.begin_route_park_in_txn(txn, {Tightbeam.Harness.parse!(harness).id(), "shared", host})
          AccountSelection.request_probe_in_txn(txn, account_id, at)
        end

      [] ->
        :ok
    end

    :ok
  end

  defp consume_reset_in_txn(txn, wake_id, [[incident_id, harness, host]]) do
    # A legacy pending wake can be the first callback after an upgrade.
    # Establish timing only, leaving physical fence ownership untouched.
    bind_in_txn(txn, incident_id)
    Wakes.consume_internal_in_txn(txn, wake_id)
    HarnessProcess.release_reset_fence_in_txn(txn, key(harness, host), wake_id)
    :ok
  end

  defp consume_reset_in_txn(txn, wake_id, []), do: Wakes.consume_internal_in_txn(txn, wake_id)

  # Opening attaches earlier evidence, which may already have a pending wake.
  # A new observation competes with every still-future pending wake, including
  # legacy wakes that predate the binding table. Already-due predecessors
  # cannot arm a new hold; insertion order breaks equal deadlines.
  def bind_in_txn(txn, incident_id, new_wake_id \\ nil) do
    Txn.q(
      txn,
      """
      INSERT INTO harness_rate_limit_reset_owners (incidentId,wakeId)
      SELECT ?1,w.wakeId FROM harness_health_observations o
      JOIN wakes w ON w.wakeId='rate-limit-reset:' || o.id AND w.prompt=o.id
      WHERE o.incidentId=?1 AND w.consumer=?2 AND w.state='pending'
        AND (?3 IS NULL OR w.wakeId=?3 OR w.dueAt>?4)
        AND (?3 IS NOT NULL OR NOT EXISTS (
          SELECT 1 FROM harness_rate_limit_reset_owners owner WHERE owner.incidentId=?1
        ))
      ORDER BY w.dueAt DESC, w.rowid DESC
      LIMIT 1
      ON CONFLICT(incidentId) DO UPDATE SET wakeId=excluded.wakeId,releasedAt=NULL
      WHERE wakeId<>excluded.wakeId
      """,
      [incident_id, @consumer, new_wake_id, System.system_time(:millisecond)]
    )

    :ok
  end

  def fired_reset_in_txn(txn, incident_id, expected_wake_id) do
    case Txn.q(
           txn,
           """
           SELECT w.wakeId,w.prompt,w.dueAt
           FROM harness_rate_limit_reset_owners owner
           JOIN wakes w ON w.wakeId=owner.wakeId
           JOIN harness_health_observations o ON o.id=w.prompt AND o.incidentId=owner.incidentId
           WHERE owner.incidentId=?1 AND (?2 IS NULL OR owner.wakeId=?2)
             AND w.consumer=?3 AND w.state='fired' AND w.firedAt>=w.dueAt
           """,
           [incident_id, expected_wake_id, @consumer]
         ) do
      [[wake_id, observation_id, due_at]] ->
        {incident_id, wake_id, observation_id, due_at}

      [] ->
        nil
    end
  end

  def released_in_txn(txn, {incident_id, wake_id, observation_id, due_at}) do
    at = System.system_time(:millisecond)

    Txn.q(
      txn,
      """
      UPDATE harness_rate_limit_reset_owners SET releasedAt=?3
      WHERE incidentId=?1 AND wakeId=?2 AND releasedAt IS NULL
      """,
      [incident_id, wake_id, at]
    )

    if Txn.changes(txn) == 1 do
      # Only recovery can resolve the incident or authorize redelivery.
      EventLog.lifecycle_in_txn(
        txn,
        "rate_limit_hold_released",
        incident_id,
        JSON.encode!(%{observationId: observation_id, resetAt: due_at, releasedAt: at})
      )
    end
  end

  defp open_incident(txn, observation_id) do
    Txn.q(
      txn,
      """
      SELECT i.id,i.harness,i.host FROM harness_health_observations o
      JOIN harness_health_incidents i ON i.id=o.incidentId
      WHERE o.id=?1 AND i.state='open' AND i.failureClass='rate-limit-dead'
      """,
      [observation_id]
    )
  end

  defp key(harness, host), do: "#{harness}:shared@#{host}"
end
