defmodule Tightbeam.AccountSelectionReads do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @fresh_ms 30 * 60 * 1_000
  @plan_key_harnesses Application.compile_env!(:tightbeam, :account_plan_key_harnesses)

  def setting_key(harness), do: "account-switching:" <> harness

  @doc """
  SQL for "this account's login is a usage plan's", the accounts automatic
  switching moves between. A subscription is one everywhere; an API key is one
  only for a harness whose adapter says its key belongs to a plan.
  """
  def plan_login_sql(account) do
    {module, function} = @plan_key_harnesses
    harnesses = Enum.map_join(apply(module, function, []), ",", &"'#{&1}'")
    "(#{account}.kind='subscription' OR #{account}.harness IN (#{harnesses}))"
  end

  def plan_login_in_txn?(txn, id) do
    Txn.q(
      txn,
      "SELECT 1 FROM provider_accounts account WHERE id=?1 AND #{plan_login_sql("account")}",
      [id]
    ) == [[1]]
  end

  @doc "Whether automatic switching may move sessions off this account."
  def switches_from_in_txn?(txn, harness, account_id),
    do: switching_enabled_in_txn?(txn, harness) and plan_login_in_txn?(txn, account_id)

  @doc "Whether a standing limit already says this account is out."
  def limited_in_txn?(txn, account_id) do
    Txn.q(
      txn,
      "SELECT 1 FROM account_limits WHERE accountId=?1 AND scope='account' AND clearedAt IS NULL",
      [account_id]
    ) != []
  end

  def switching_enabled_in_txn?(txn, harness) do
    Txn.q(txn, "SELECT value FROM org_settings WHERE key = ?1", [setting_key(harness)]) == [
      ["on"]
    ]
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

  def outages_in_txn(txn, owner, local_host, now) do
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
      WHERE account.enabled=1 AND #{plan_login_sql("account")}
        AND (account.loginState='signed_in' OR (
          account.loginState='needs_sign_in' AND account.loginReason='rejected_by_provider'
        ))
        AND (account.host=?2 OR EXISTS(SELECT 1 FROM hosts WHERE name=account.host))
        AND EXISTS (
          SELECT 1 FROM sessions WHERE ownerUserId=?1 AND harness=account.harness AND state='active'
        )
      ORDER BY account.harness,account.host,account.label,account.id
      """,
      [owner, local_host, now]
    )
    |> Enum.group_by(&hd/1)
    |> Enum.flat_map(fn {harness, accounts} ->
      hosts = accounts |> Enum.map(&Enum.at(&1, 1)) |> Enum.uniq()

      identities =
        for [_, _, _, _, "signed_in", identity, _] <- accounts, uniq: true, do: identity

      if length(identities) >= 2 and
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

  def ranked_accounts(txn, harness, host, current_account, now) do
    txn
    |> Txn.q(
      """
      SELECT candidate.id, candidate.signedInAt,
             (SELECT MAX(previous.lastObservedAt)
              FROM account_limits AS previous WHERE previous.accountId = candidate.id)
      FROM provider_accounts AS candidate
      WHERE candidate.harness = ?1 AND candidate.host = ?2 AND candidate.id IS NOT ?3
        AND candidate.enabled = 1 AND candidate.loginState = 'signed_in'
        AND #{plan_login_sql("candidate")}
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

  @doc "Usable accounts whose current readings say they are out, with the reset read for each."
  def read_exhausted_in_txn(txn, harness, host, now) do
    Txn.q(
      txn,
      """
      SELECT account.id, MAX(window.resetAt) FROM provider_accounts account
      JOIN capacity_windows window ON window.accountId=account.id
      WHERE account.harness=?1 AND account.host=?2 AND account.enabled=1
        AND account.loginState='signed_in' AND #{plan_login_sql("account")}
        AND window.windowScope='account' AND window.freshness='current'
        AND window.usedPercent>=100 AND window.resetAt>?3
        AND window.observedAt BETWEEN ?4 AND ?3
        AND NOT EXISTS (
          SELECT 1 FROM account_limits standing
          WHERE standing.accountId=account.id AND standing.scope='account'
            AND standing.clearedAt IS NULL
        )
      GROUP BY account.id
      """,
      [harness, host, now, now - @fresh_ms]
    )
  end

  def replay_claim_allowed?(txn, turn_seq, account_id) do
    if Txn.q(
         txn,
         "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='account_turn_limit_attempts'"
       ) == [[1]] do
      case Txn.q(
             txn,
             "SELECT failedTurnSeq FROM account_turn_limit_attempts WHERE redeliveryTurnSeq=?1",
             [turn_seq]
           ) do
        [[failed_turn_seq]] ->
          is_binary(account_id) and untried_in_pass?(txn, failed_turn_seq, account_id)

        [] ->
          true
      end
    else
      true
    end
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
end
