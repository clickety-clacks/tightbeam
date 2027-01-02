defmodule Tightbeam.AccountSelection do
  @moduledoc false

  alias Tightbeam.{AccountSelectionReads, AccountServing, CoordinatorHoldDecisions, HarnessRouteCustody, Org}
  alias Tightbeam.DB.Txn
  alias Tightbeam.RowReactions.CapacityEvents
  alias Tightbeam.HarnessHealth.{RecoverySchedule, RecoveryScheduler}

  @fresh_ms 30 * 60 * 1_000
  @capacity_service Application.compile_env!(:tightbeam, :account_capacity_service)

  @fence_callbacks Application.compile_env!(:tightbeam, :account_fence_probe_callbacks)

  defp fence_callback(key, args) do
    {module, function} = Keyword.fetch!(@fence_callbacks, key)
    apply(module, function, args)
  end

  def set_switching_in_txn(txn, harness, value, recover_fences?) do
    previous = if AccountSelectionReads.switching_enabled_in_txn?(txn, harness), do: "on", else: "off"

    if previous != value do
      :ok = Org.put_setting_in_txn(txn, AccountSelectionReads.setting_key(harness), value)
      CoordinatorHoldDecisions.changed_in_txn(txn)

      if value == "on" and recover_fences? do
        request_switch_on_probes_in_txn(txn, harness, System.system_time(:millisecond))
      end

      :changed
    else
      :unchanged
    end
  end

  defp request_switch_on_probes_in_txn(txn, harness, now) do
    Txn.q(
      txn,
      """
      SELECT DISTINCT account.host,serving.accountId
      FROM provider_accounts account
      JOIN harness_park_fences fence ON fence.adapterKey=account.harness || ':shared@' || account.host
      LEFT JOIN account_serving serving ON serving.host=account.host AND serving.harness=account.harness
      WHERE account.harness=?1
      """,
      [harness]
    )
    |> Enum.each(fn [host, serving] ->
      if account_id = AccountSelectionReads.next_in_txn(txn, harness, host, serving, now) do
        request_probe_if_parked_in_txn(txn, account_id, now)
      end
    end)
  end

  def exhausted_in_txn(txn, harness, host, account_id, observed_at, evidence, turn_seq, reset_at) do
    if AccountSelectionReads.switching_enabled_in_txn?(txn, harness) and AccountSelectionReads.plan_login_in_txn?(txn, account_id) do
      :ok = record_exhaustion_in_txn(txn, account_id, observed_at, evidence, turn_seq, reset_at)

      case Txn.q(
             txn,
             "SELECT accountId, revision FROM account_serving WHERE harness = ?1 AND host = ?2",
             [harness, host]
           ) do
        [[^account_id, revision]] ->
          switch_from_exhausted(txn, harness, host, account_id, revision, observed_at, turn_seq)

        [[current, _revision]] when is_binary(current) ->
          case AccountSelectionReads.ranked_accounts(txn, harness, host, account_id, observed_at) do
            [] -> :all_exhausted
            candidates -> if current in candidates, do: :late_failure, else: :no_replay
          end

        _ ->
          :all_exhausted
      end
    else
      :legacy
    end
  end

  @doc """
  A session's pinned account ran out. Its limit is recorded so the session's
  held message waits for that account, and the account serving the route moves
  on as `exhausted_in_txn/8` would move it. Other sessions on the route keep
  running.
  """
  def pinned_exhausted_in_txn(txn, harness, host, account_id, observed_at, evidence, turn_seq, reset_at) do
    :ok = record_exhaustion_in_txn(txn, account_id, observed_at, evidence, turn_seq, reset_at)

    if AccountSelectionReads.switching_enabled_in_txn?(txn, harness) and AccountSelectionReads.plan_login_in_txn?(txn, account_id) do
      case Txn.q(txn, "SELECT revision FROM account_serving WHERE harness=?1 AND host=?2 AND accountId=?3", [
             harness,
             host,
             account_id
           ]) do
        [[revision]] -> switch_from_exhausted(txn, harness, host, account_id, revision, observed_at, turn_seq)
        [] -> :ok
      end
    end

    :pinned_held
  end

  defp switch_from_exhausted(txn, harness, host, account_id, revision, now, turn_seq) do
    candidates = AccountSelectionReads.ranked_accounts(txn, harness, host, account_id, now)

    candidate =
      Enum.find(candidates, &AccountSelectionReads.untried_in_pass?(txn, turn_seq, &1)) || List.first(candidates)

    case candidate do
      nil ->
        :all_exhausted

      next_id ->
        {:ok, _revision} =
          AccountServing.choose_serving_in_txn(
            txn,
            harness,
            host,
            next_id,
            revision,
            "exhausted"
          )

        :switched
    end
  end

  def usable_successor_serving_in_txn?(txn, harness, host, failed_id, now) do
    key = {harness, "shared", host}

    if AccountSelectionReads.switching_enabled_in_txn?(txn, harness) and not HarnessRouteCustody.parked_in_txn?(txn, key) do
      case Txn.q(txn, "SELECT accountId FROM account_serving WHERE harness=?1 AND host=?2", [
             harness,
             host
           ]) do
        [[serving]] -> serving in AccountSelectionReads.ranked_accounts(txn, harness, host, failed_id, now)
        [] -> false
      end
    else
      false
    end
  end

  def login_unusable_in_txn(txn, %{id: id, harness: harness, host: host}, now) do
    case Txn.q(
           txn,
           "SELECT accountId,revision FROM account_serving WHERE harness=?1 AND host=?2",
           [
             harness,
             host
           ]
         ) do
      [[^id, revision]] ->
        successor =
          if AccountSelectionReads.switching_enabled_in_txn?(txn, harness), do: AccountSelectionReads.next_in_txn(txn, harness, host, id, now)

        if successor do
          {:ok, _} =
            AccountServing.choose_serving_in_txn(
              txn,
              harness,
              host,
              successor,
              revision,
              "login_unusable"
            )

          if HarnessRouteCustody.parked_in_txn?(txn, {harness, "shared", host}) do
            request_probe_if_parked_in_txn(txn, successor, now)
          else
            fence_callback(:resume_queued, [txn, harness, host])
          end

          :switched
        else
          :all_unusable
        end

      _ ->
        :nonserving
    end
  end

  def record_exhaustion_in_txn(txn, account_id, now, evidence, turn_seq, reported_reset) do
    id = "al_" <> Tightbeam.Id.uuid4()

    {reset_at, reset_source} =
      if is_integer(reported_reset),
        do: {reported_reset, "provider_stated"},
        else: {now + @fresh_ms, "assumed"}

    Txn.q(
      txn,
      """
      INSERT INTO account_limits (
        id, accountId, identityKey, scope, observedAt, lastObservedAt, resetAt, resetSource,
        standingId, evidenceKind, evidenceTurnSeq
      )
      SELECT ?1, account.id, account.identityKey, 'account', ?3, ?3, ?4, ?5,
             COALESCE((
               SELECT previous.standingId FROM account_limits previous
               JOIN turns failed ON failed.seq=?7 AND failed.accountId=account.id
               WHERE previous.id=(
                 SELECT latest.id FROM account_limits latest
                 WHERE latest.accountId=account.id AND latest.scope='account'
                 ORDER BY latest.observedAt DESC,latest.rowid DESC LIMIT 1
               )
                 AND previous.clearCause='assumed_expiry'
                 AND failed.startedAt>=previous.clearedAt
                 AND NOT EXISTS (
                   SELECT 1 FROM turns delivered
                   WHERE delivered.accountId=account.id AND delivered.status='delivered'
                     AND delivered.startedAt>=previous.clearedAt AND delivered.endedAt<=?3
                 )
             ), ?1), ?6, ?7
      FROM provider_accounts account WHERE account.id = ?2
      ON CONFLICT(accountId, scope) WHERE clearedAt IS NULL DO UPDATE SET
        lastObservedAt = MAX(account_limits.lastObservedAt, excluded.lastObservedAt),
        resetAt = CASE
          WHEN excluded.resetSource = 'provider_stated' OR account_limits.resetSource != 'provider_stated'
          THEN excluded.resetAt ELSE account_limits.resetAt END,
        resetSource = CASE
          WHEN excluded.resetSource = 'provider_stated' OR account_limits.resetSource != 'provider_stated'
          THEN excluded.resetSource ELSE account_limits.resetSource END,
        evidenceKind = excluded.evidenceKind,
        evidenceTurnSeq = excluded.evidenceTurnSeq
      """,
      [id, account_id, now, reset_at, reset_source, evidence, turn_seq]
    )

    if Txn.changes(txn) == 1 do
      Txn.handoff(
        txn,
        @capacity_service,
        {:account_changed, account_id, :limit_observed}
      )
    end

    Txn.q(txn, "DELETE FROM account_recovery_due WHERE accountId=?1 AND requestedAt<=?2", [
      account_id,
      now
    ])

    Txn.q(
      txn,
      """
      INSERT OR IGNORE INTO account_turn_limit_attempts (failedTurnSeq, standingId)
      SELECT failed.seq, standing.standingId
      FROM turns failed JOIN account_limits standing ON standing.accountId=failed.accountId
      WHERE failed.seq=?1 AND failed.accountId=?2 AND failed.status='failed'
        AND standing.scope='account' AND standing.clearedAt IS NULL
      """,
      [turn_seq, account_id]
    )

    CoordinatorHoldDecisions.changed_in_txn(txn)
    :ok
  end

  def clear_from_reading_in_txn(txn, account_id, observed_at) do
    txn
    |> Txn.q(
      """
      SELECT standing.id FROM account_limits AS standing
      WHERE standing.clearedAt IS NULL AND standing.scope = 'account' AND (
        standing.accountId = ?1 OR
        standing.identityKey = (SELECT a.identityKey FROM provider_accounts AS a WHERE a.id = ?1)
      )
      AND EXISTS (
        SELECT 1 FROM capacity_windows AS window
        WHERE window.accountId = ?1 AND window.windowScope = 'account'
          AND window.freshness = 'current' AND window.readAttemptAt > standing.lastObservedAt
          AND window.observedAt BETWEEN ?3 AND ?2
          AND (window.resetAt IS NULL OR window.resetAt > ?2)
      )
      AND NOT EXISTS (
        SELECT 1 FROM capacity_windows AS window
        WHERE window.accountId = ?1 AND window.windowScope = 'account' AND (
          window.freshness != 'current' OR window.readAttemptAt <= standing.lastObservedAt
          OR window.observedAt NOT BETWEEN ?3 AND ?2
          OR (window.resetAt IS NOT NULL AND window.resetAt <= ?2)
          OR window.usedPercent >= 100
        )
      )
      """,
      [account_id, observed_at, observed_at - @fresh_ms]
    )
    |> Enum.count(fn [id] ->
      settle_limit_in_txn(txn, id, observed_at, "reading_below_limit") == :cleared
    end)
  end

  def settle_limit_in_txn(txn, limit_id, now, cause) do
    case Txn.q(
           txn,
           """
           SELECT account.id, fence.adapterKey
           FROM account_limits standing
           JOIN provider_accounts account ON account.id=standing.accountId
           LEFT JOIN harness_park_fences fence
             ON fence.adapterKey=account.harness || ':shared@' || account.host
           WHERE standing.id=?1 AND standing.clearedAt IS NULL
           """,
           [limit_id]
         ) do
      [[_account_id, nil]] ->
        clear_limit_in_txn(txn, limit_id, now, cause)
        :cleared

      [[account_id, _fence]] ->
        request_probe_if_parked_in_txn(txn, account_id, now)
        :probe_due

      [] ->
        :already_cleared
    end
  end

  def clear_limit_in_txn(txn, limit_id, now, cause) do
    Txn.q(
      txn,
      "UPDATE account_limits SET clearedAt=?2,clearCause=?3 WHERE id=?1 AND clearedAt IS NULL",
      [limit_id, now, cause]
    )

    if Txn.changes(txn) == 1 do
      CoordinatorHoldDecisions.changed_in_txn(txn)
      Tightbeam.Wakes.redeliver_pinned_account_holds_in_txn(txn, limit_id)
      :ok = CapacityEvents.account_limit_cleared_in_txn(txn, limit_id)
    end

    :ok
  end

  def request_probe_in_txn(txn, account_id, now) do
    Txn.q(
      txn,
      """
      INSERT INTO account_recovery_due(accountId,requestedAt) VALUES (?1,?2)
      ON CONFLICT(accountId) DO UPDATE SET requestedAt=MAX(requestedAt+1, excluded.requestedAt)
      """,
      [account_id, now]
    )

    Txn.q(
      txn,
      """
      SELECT incident.id FROM harness_health_incidents incident
      JOIN provider_accounts account ON account.harness=incident.harness AND account.host=incident.host
      WHERE account.id=?1 AND incident.state='open' AND incident.failureClass='rate-limit-dead'
      """,
      [account_id]
    )
    |> Enum.each(fn [id] ->
      RecoverySchedule.retry_now_in_txn(txn, id, now, :coordinator)
    end)

    Txn.handoff(txn, RecoveryScheduler, :refresh)
    :ok
  end

  def request_fenced_route_probes_in_txn(txn, harness, host, now) do
    Txn.q(
      txn,
      """
      INSERT INTO account_recovery_due(accountId,requestedAt)
      SELECT id,?3 FROM provider_accounts account
      WHERE harness=?1 AND host=?2 AND enabled=1 AND loginState='signed_in'
        AND #{AccountSelectionReads.plan_login_sql("account")}
        AND EXISTS (SELECT 1 FROM harness_park_fences WHERE adapterKey=?1 || ':shared@' || ?2)
      ON CONFLICT(accountId) DO NOTHING
      """,
      [harness, host, now]
    )
  end

  def request_probe_if_parked_in_txn(txn, id, now) do
    case Txn.q(
           txn,
           """
           SELECT account.harness,account.host,account.slot
           FROM provider_accounts account
           JOIN harness_park_fences fence ON fence.adapterKey=account.harness || ':shared@' || account.host
           WHERE account.id=?1 AND account.enabled=1 AND account.loginState='signed_in'
             AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
           """,
           [id]
         ) do
      [[harness, host, slot]] ->
        # An added login can recover an all-account park. It cannot extend a
        # shared-only fence to the route or serve as evidence for that login.
        route_parked? = HarnessRouteCustody.route_parked_in_txn?(txn, {harness, slot, host})

        cond do
          route_parked? and recovery_check?(harness) ->
            :ok = fence_callback(:begin_park, [txn, harness, host])
            request_probe_in_txn(txn, id, now)

          slot == "shared" and recovery_check?(harness) ->
            if Txn.q(
                 txn,
                 """
                 SELECT 1 FROM harness_health_incidents
                 WHERE harness=?1 AND host=?2 AND state='open' AND failureClass='rate-limit-dead'
                 """,
                 [harness, host]
               ) != [] do
              request_probe_in_txn(txn, id, now)
            else
              :ok
            end

          true ->
            :ok
        end

      [] ->
        :ok
    end
  end

  @doc "Whether a check can show that a held route's account has room again."
  def recovery_check?(harness), do: fence_callback(:probe_supported?, [harness])

  @doc "Whether a provider reset lifts a held route as it does without a check."
  def reset_lifts?(harness), do: fence_callback(:reset_lifts?, [harness])

  @doc """
  Every account on a route is out. Switching passed over the ones whose usage
  readings say so without trying them, so each gets a limit with the reset it
  was read with. Returns their IDs.
  """
  def record_read_exhaustion_in_txn(txn, harness, host, now, turn_seq) do
    for [id, reset_at] <- AccountSelectionReads.read_exhausted_in_txn(txn, harness, host, now) do
      :ok = record_exhaustion_in_txn(txn, id, now, "capacity-reading", turn_seq, reset_at)
      id
    end
  end

  def accept_recovery_in_txn(txn, account_id, harness, host, now) do
    :ok = accept_account_recovery_in_txn(txn, account_id, now)

    Txn.q(
      txn,
      """
      DELETE FROM account_recovery_due WHERE accountId IN (
        SELECT id FROM provider_accounts WHERE harness=?1 AND host=?2
      )
      """,
      [harness, host]
    )

    serve_recovered_in_txn(txn, harness, host, account_id)
  end

  def accept_account_recovery_in_txn(txn, account_id, now) do
    Txn.q(
      txn,
      """
      UPDATE account_limits SET clearedAt=?2,clearCause='probe_succeeded'
      WHERE accountId=?1 AND scope='account' AND clearedAt IS NULL
        AND EXISTS (SELECT 1 FROM provider_accounts account WHERE id=?1 AND #{AccountSelectionReads.plan_login_sql("account")})
      RETURNING id
      """,
      [account_id, now]
    )
    |> Enum.each(fn [id] -> :ok = CapacityEvents.account_limit_cleared_in_txn(txn, id) end)

    Txn.q(txn, "DELETE FROM account_recovery_due WHERE accountId=?1", [account_id])
    Txn.q(txn, "DELETE FROM account_reset_trials WHERE accountId=?1", [account_id])
    :ok
  end

  def serve_recovered_in_txn(txn, harness, host, account_id) do
    revision =
      case Txn.q(txn, "SELECT revision FROM account_serving WHERE harness=?1 AND host=?2", [
             harness,
             host
           ]) do
        [[revision]] -> revision
        [] -> 0
      end

    {:ok, _} =
      AccountServing.choose_serving_in_txn(
        txn,
        harness,
        host,
        account_id,
        revision,
        "recovered_from_none"
      )

    :ok
  end

  def clear_from_success_in_txn(txn, turn_seq, now) do
    Txn.q(
      txn,
      """
      UPDATE account_limits AS standing
      SET clearedAt=?2, clearCause='turn_succeeded'
      WHERE standing.scope='account' AND standing.clearedAt IS NULL
        AND EXISTS (
          SELECT 1 FROM turns delivered
          JOIN provider_accounts account ON account.id=delivered.accountId
            AND #{AccountSelectionReads.plan_login_sql("account")}
          WHERE delivered.seq=?1 AND delivered.status='delivered'
            AND delivered.accountId=standing.accountId AND delivered.startedAt>standing.observedAt
        )
      RETURNING id
      """,
      [turn_seq, now]
    )
    |> Enum.map(fn [id] ->
      :ok = CapacityEvents.account_limit_cleared_in_txn(txn, id)
      id
    end)
    |> length()
  end

  def success_can_resolve_incident_in_txn?(txn, incident_id, turn_seq) do
    case Txn.q(
           txn,
           """
           SELECT failed.accountId, observation.observedAt
           FROM harness_health_observations observation
           JOIN account_turn_limit_attempts attempt
             ON observation.correlationId='harness-turn:' || attempt.failedTurnSeq || ':rate-limit-dead'
           JOIN turns failed ON failed.seq=attempt.failedTurnSeq
           WHERE observation.incidentId=?1
           UNION ALL
           SELECT login.accountId, observation.observedAt
           FROM harness_health_observations observation
           JOIN account_login_failures login ON login.failureId=observation.correlationId
           WHERE observation.incidentId=?1
           ORDER BY 2 DESC LIMIT 1
           """,
           [incident_id]
         ) do
      [[account_id, observed_at]] ->
        Txn.q(
          txn,
          """
          SELECT 1 FROM turns
          WHERE seq=?1 AND status='delivered' AND accountId=?2 AND startedAt>?3
          """,
          [turn_seq, account_id, observed_at]
        ) == [[1]] or reset_account_served_in_txn?(txn, turn_seq, observed_at)

      [] ->
        legacy_incident_success?(txn, incident_id, turn_seq)
    end
  end

  # An alternate login can answer while a legacy quota fence still covers
  # only the shared adapter. That answer says nothing about the shared quota.
  defp legacy_incident_success?(txn, incident_id, turn_seq) do
    case Txn.q(
           txn,
           """
           SELECT incident.harness, incident.host, account.slot
           FROM harness_health_incidents incident
           JOIN turns turn ON turn.seq=?2
           JOIN provider_accounts account ON account.id=turn.accountId
           WHERE incident.id=?1 AND incident.failureClass='rate-limit-dead'
           """,
           [incident_id, turn_seq]
         ) do
      [[harness, host, "acct_" <> _]] ->
        shared = {harness, "shared", host}

        not HarnessRouteCustody.parked_in_txn?(txn, shared) or
          HarnessRouteCustody.route_parked_in_txn?(txn, shared)

      _ ->
        true
    end
  end

  # With a recovery check, the check resolves an incident on whichever account
  # it finds room. Without one, a turn does, on the account whose reset lifted
  # the hold after the last failure, which now serves.
  defp reset_account_served_in_txn?(txn, turn_seq, observed_at) do
    case Txn.q(
           txn,
           """
           SELECT account.harness,account.id FROM turns served
           JOIN provider_accounts account ON account.id=served.accountId
           JOIN account_serving serving ON serving.accountId=account.id
           JOIN account_limits passed ON passed.accountId=account.id AND passed.scope='account'
           WHERE served.seq=?1 AND served.status='delivered' AND passed.clearedAt>?2
             AND passed.clearCause IN ('reset_passed','assumed_expiry')
             AND served.startedAt>=passed.clearedAt
           LIMIT 1
           """,
           [turn_seq, observed_at]
         ) do
      [[harness, account_id]] ->
        reset_lifts?(harness) or
          Tightbeam.HarnessHealth.RecoveryCheck.wait_for_reset_in_txn?(txn, account_id)

      [] -> false
    end
  end
end
