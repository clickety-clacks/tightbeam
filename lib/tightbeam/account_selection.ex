defmodule Tightbeam.AccountSelection do
  @moduledoc false

  alias Tightbeam.{CoordinatorHoldDecisions, DB, Harness, HarnessProcess, Org, Placement}
  alias Tightbeam.DB.Txn
  alias Tightbeam.HarnessHealth.{RecoverySchedule, RecoveryScheduler}

  @fresh_ms 30 * 60 * 1_000
  @automatic_switching_harnesses ~w(claude codex)

  def ensure_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS account_turn_limit_attempts (
      failedTurnSeq INTEGER PRIMARY KEY REFERENCES turns(seq),
      standingId TEXT NOT NULL,
      redeliveryTurnSeq INTEGER UNIQUE REFERENCES turns(seq)
    );
    CREATE TABLE IF NOT EXISTS account_recovery_due (
      accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
      requestedAt INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS account_fence_probe_runs (
      accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
      token TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS account_login_failures (
      failureId TEXT PRIMARY KEY,
      accountId TEXT NOT NULL REFERENCES provider_accounts(id),
      signedInAt INTEGER,
      observedAt INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS account_reset_trials (
      accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
      firstTurnSeq INTEGER UNIQUE REFERENCES turns(seq)
    );
    """)
  end

  def setting_key(harness), do: "account-switching:" <> harness
  def automatic_switching_harnesses, do: @automatic_switching_harnesses

  def subscription_in_txn?(txn, id) do
    Txn.q(txn, "SELECT 1 FROM provider_accounts WHERE id=?1 AND kind='subscription'", [id]) == [
      [1]
    ]
  end

  def switching_enabled_in_txn?(txn, harness) do
    harness in @automatic_switching_harnesses and
      Txn.q(txn, "SELECT value FROM org_settings WHERE key = ?1", [setting_key(harness)]) == [
        ["on"]
      ]
  end

  def set_switching_in_txn(txn, harness, value, recover_fences?) do
    previous = if switching_enabled_in_txn?(txn, harness), do: "on", else: "off"

    if previous != value do
      :ok = Org.put_setting_in_txn(txn, setting_key(harness), value)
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
      if account_id = next_in_txn(txn, harness, host, serving, now) do
        request_probe_if_parked_in_txn(txn, account_id, now)
      end
    end)
  end

  def exhausted_in_txn(txn, harness, host, account_id, observed_at, evidence, turn_seq, reset_at) do
    if switching_enabled_in_txn?(txn, harness) and subscription_in_txn?(txn, account_id) do
      :ok = record_exhaustion_in_txn(txn, account_id, observed_at, evidence, turn_seq, reset_at)

      case Txn.q(
             txn,
             "SELECT accountId, revision FROM account_serving WHERE harness = ?1 AND host = ?2",
             [harness, host]
           ) do
        [[^account_id, revision]] ->
          switch_from_exhausted(txn, harness, host, account_id, revision, observed_at, turn_seq)

        [[current, _revision]] when is_binary(current) ->
          case ranked_accounts(txn, harness, host, account_id, observed_at) do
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

  defp switch_from_exhausted(txn, harness, host, account_id, revision, now, turn_seq) do
    candidates = ranked_accounts(txn, harness, host, account_id, now)

    candidate =
      Enum.find(candidates, &untried_in_pass?(txn, turn_seq, &1)) || List.first(candidates)

    case candidate do
      nil ->
        :all_exhausted

      next_id ->
        {:ok, _revision} =
          Tightbeam.ProviderAccounts.choose_serving_in_txn(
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

  def next_in_txn(txn, harness, host, current_account, now) do
    txn |> ranked_accounts(harness, host, current_account, now) |> List.first()
  end

  def manual_alternative_in_txn(txn, harness, host, now) do
    with false <- switching_enabled_in_txn?(txn, harness),
         [[id]] <-
           Txn.q(txn, "SELECT accountId FROM account_serving WHERE harness=?1 AND host=?2", [
             harness,
             host
           ]) do
      next_in_txn(txn, harness, host, id, now)
    else
      _ -> nil
    end
  end

  def manual_use_guidance(nil), do: ""

  def manual_use_guidance(id),
    do: " An admin can use the available account with `tightbeam accounts use #{id}`."

  def outages_in_txn(txn, owner, now) do
    Txn.q(
      txn,
      """
      SELECT account.harness,account.host,account.id,account.label,account.loginState,
             COALESCE(account.identityKey,account.id),
             (SELECT MIN(standing.resetAt) FROM account_limits standing
               WHERE standing.clearedAt IS NULL AND standing.scope='account'
                 AND standing.resetSource='provider_stated' AND standing.resetAt>?3
                 AND (standing.accountId=account.id OR standing.identityKey=account.identityKey))
      FROM provider_accounts account
      JOIN org_settings setting ON setting.key='account-switching:' || account.harness
        AND setting.value='on'
      WHERE account.enabled=1 AND account.kind='subscription'
        AND (account.loginState='signed_in' OR (
          account.loginState='needs_sign_in' AND account.loginReason='rejected_by_provider'
        ))
        AND (account.host=?2 OR EXISTS(SELECT 1 FROM hosts WHERE name=account.host))
        AND EXISTS (
          SELECT 1 FROM sessions WHERE ownerUserId=?1 AND harness=account.harness AND state='active'
        )
      ORDER BY account.harness,account.host,account.label,account.id
      """,
      [owner, Placement.local_host_name(), now]
    )
    |> Enum.group_by(&hd/1)
    |> Enum.flat_map(fn {harness, accounts} ->
      hosts = accounts |> Enum.map(&Enum.at(&1, 1)) |> Enum.uniq()

      identities =
        for [_, _, _, _, "signed_in", identity, _] <- accounts, uniq: true, do: identity

      if harness in @automatic_switching_harnesses and length(identities) >= 2 and
           Enum.all?(hosts, &(ranked_accounts(txn, harness, &1, nil, now) == [])) do
        details =
          Enum.map(accounts, fn [_, host, id, label, state, _identity, reset] ->
            %{
              "host" => host,
              "accountId" => id,
              "label" => label,
              "loginState" => state,
              "resetAt" => reset
            }
          end)

        [{harness, details}]
      else
        []
      end
    end)
    |> Map.new()
  end

  def usable_successor_serving_in_txn?(txn, harness, host, failed_id, now) do
    key = {Harness.parse!(harness).id(), "shared", host}

    if switching_enabled_in_txn?(txn, harness) and not HarnessProcess.parked_in_txn?(txn, key) do
      case Txn.q(txn, "SELECT accountId FROM account_serving WHERE harness=?1 AND host=?2", [
             harness,
             host
           ]) do
        [[serving]] -> serving in ranked_accounts(txn, harness, host, failed_id, now)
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
          if switching_enabled_in_txn?(txn, harness), do: next_in_txn(txn, harness, host, id, now)

        if successor do
          {:ok, _} =
            Tightbeam.ProviderAccounts.choose_serving_in_txn(
              txn,
              harness,
              host,
              successor,
              revision,
              "login_unusable"
            )

          if HarnessProcess.parked_in_txn?(txn, {Harness.parse!(harness).id(), "shared", host}) do
            request_probe_if_parked_in_txn(txn, successor, now)
          else
            HarnessProcess.resume_queued_in_txn(txn, harness, host)
          end

          :switched
        else
          :all_unusable
        end

      _ ->
        :nonserving
    end
  end

  defp ranked_accounts(txn, harness, host, current_account, now) do
    txn
    |> Txn.q(
      """
      SELECT candidate.id, candidate.signedInAt,
             (SELECT MAX(previous.lastObservedAt)
              FROM account_limits AS previous WHERE previous.accountId = candidate.id)
      FROM provider_accounts AS candidate
      WHERE candidate.harness = ?1 AND candidate.host = ?2 AND candidate.id IS NOT ?3
        AND candidate.enabled = 1 AND candidate.loginState = 'signed_in'
        AND candidate.kind = 'subscription'
        AND NOT EXISTS (
          SELECT 1 FROM account_limits AS standing
          WHERE standing.scope = 'account' AND standing.clearedAt IS NULL
            AND (standing.accountId = candidate.id OR (
              candidate.identityKey IS NOT NULL AND standing.identityKey = candidate.identityKey
            ))
        )
      """,
      [harness, host, current_account]
    )
    |> Enum.flat_map(fn [id, signed_in_at, last_limit] ->
      windows =
        Txn.q(
          txn,
          """
          SELECT usedPercent, resetAt, observedAt, freshness
          FROM capacity_windows WHERE accountId = ?1 AND windowScope = 'account'
          """,
          [id]
        )

      case capacity_rank(windows, last_limit, now) do
        :exhausted -> []
        {band, first, second} -> [{band, first, second, signed_in_at || 0, id}]
      end
    end)
    |> Enum.sort()
    |> Enum.map(fn {_band, _first, _second, _signed_in_at, id} -> id end)
  end

  def untried_in_pass?(txn, failed_turn_seq, candidate_id) do
    Txn.q(
      txn,
      """
      WITH RECURSIVE pass(seq) AS (
        SELECT ?1
        UNION ALL
        SELECT attempt.failedTurnSeq
        FROM account_turn_limit_attempts attempt JOIN pass ON attempt.redeliveryTurnSeq=pass.seq
      )
      SELECT 1 FROM pass JOIN turns tried ON tried.seq=pass.seq
      WHERE tried.accountId=?2 LIMIT 1
      """,
      [failed_turn_seq, candidate_id]
    ) == []
  end

  defp capacity_rank(windows, last_limit, now) do
    current =
      Enum.filter(windows, fn [_used, reset, observed, freshness] ->
        freshness == "current" and observed >= now - @fresh_ms and observed <= now and
          (is_nil(reset) or reset > now)
      end)

    cond do
      Enum.any?(current, fn [used, reset, _, _] -> used >= 100 and is_integer(reset) end) ->
        :exhausted

      current == [] or length(current) != length(windows) ->
        {2, last_limit || 0, 0}

      true ->
        [used, reset, _, _] =
          Enum.min_by(current, fn [used, reset, _, _] -> {-used, reset || :infinity} end)

        cond do
          used < 90 -> {0, reset || :infinity, used}
          used < 100 -> {1, used, 0}
          true -> {2, last_limit || 0, 0}
        end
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
        Tightbeam.Capacity.Service,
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

    if Txn.changes(txn) == 1, do: CoordinatorHoldDecisions.changed_in_txn(txn)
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
      SELECT id,?3 FROM provider_accounts
      WHERE harness=?1 AND host=?2 AND enabled=1 AND loginState='signed_in' AND kind='subscription'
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
           SELECT account.harness,account.host
           FROM provider_accounts account
           JOIN harness_park_fences fence ON fence.adapterKey=account.harness || ':shared@' || account.host
           WHERE account.id=?1 AND account.enabled=1 AND account.loginState='signed_in'
             AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
           """,
           [id]
         ) do
      [[harness, host]] ->
        :ok =
          HarnessProcess.begin_route_park_in_txn(
            txn,
            {Harness.parse!(harness).id(), "shared", host}
          )

        request_probe_in_txn(txn, id, now)

      [] ->
        :ok
    end
  end

  @recovery_storage_sql """
  SELECT 1 FROM sqlite_schema WHERE type='table' AND name='account_recovery_due'
  """

  def recovery_storage?(%Txn{} = txn), do: Txn.q(txn, @recovery_storage_sql) == [[1]]

  def recovery_storage?(db) do
    {:ok, rows} = DB.query(db, @recovery_storage_sql)
    rows == [[1]]
  end

  def scoped_recovery_in_txn?(txn, %{"failureClass" => "rate-limit-dead"} = hold) do
    recovery_storage?(txn) and
      Txn.q(
        txn,
        """
        SELECT 1 FROM harness_health_observations observation
        JOIN account_turn_limit_attempts attempt
          ON observation.correlationId='harness-turn:' || attempt.failedTurnSeq || ':rate-limit-dead'
        WHERE observation.incidentId=?1
        UNION ALL
        SELECT 1 FROM account_recovery_due due
        JOIN provider_accounts account ON account.id=due.accountId
        WHERE account.harness=?2 AND account.host=?3
        UNION ALL
        SELECT 1 FROM harness_health_recovery_checks check_row
        WHERE check_row.holdId=?1 AND json_extract(check_row.routeJson,'$.accountId') IS NOT NULL
        LIMIT 1
        """,
        [hold["id"], hold["harness"], hold["host"]]
      ) != []
  end

  def scoped_recovery_in_txn?(_txn, _hold), do: false

  def probe_pending_in_txn?(txn, harness, host) do
    recovery_storage?(txn) and
      Txn.q(
        txn,
        """
        SELECT 1 FROM account_recovery_due due JOIN provider_accounts account ON account.id=due.accountId
        WHERE account.harness=?1 AND account.host=?2 AND account.enabled=1
          AND account.loginState='signed_in'
          AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
        LIMIT 1
        """,
        [harness, host]
      ) != []
  end

  def accept_recovery_in_txn(txn, account_id, harness, host, now) do
    Txn.q(
      txn,
      """
      UPDATE account_limits SET clearedAt=?2,clearCause='probe_succeeded'
      WHERE accountId=?1 AND scope='account' AND clearedAt IS NULL
        AND EXISTS (SELECT 1 FROM provider_accounts WHERE id=?1 AND kind='subscription')
      """,
      [account_id, now]
    )

    Txn.q(
      txn,
      """
      DELETE FROM account_recovery_due WHERE accountId IN (
        SELECT id FROM provider_accounts WHERE harness=?1 AND host=?2
      )
      """,
      [harness, host]
    )

    Txn.q(txn, "DELETE FROM account_reset_trials WHERE accountId=?1", [account_id])

    revision =
      case Txn.q(txn, "SELECT revision FROM account_serving WHERE harness=?1 AND host=?2", [
             harness,
             host
           ]) do
        [[revision]] -> revision
        [] -> 0
      end

    {:ok, _} =
      Tightbeam.ProviderAccounts.choose_serving_in_txn(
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
          JOIN provider_accounts account ON account.id=delivered.accountId AND account.kind='subscription'
          WHERE delivered.seq=?1 AND delivered.status='delivered'
            AND delivered.accountId=standing.accountId AND delivered.startedAt>standing.observedAt
        )
      """,
      [turn_seq, now]
    )

    Txn.changes(txn)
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
        ) == [[1]]

      [] ->
        true
    end
  end
end
