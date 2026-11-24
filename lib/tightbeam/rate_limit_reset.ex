defmodule Tightbeam.RateLimitReset do
  @moduledoc false

  alias Tightbeam.{AccountSelection, DB, EventLog, Harness, HarnessProcess, Wakes}
  alias Tightbeam.DB.Txn
  alias Tightbeam.Harness.Claude

  @consumer "rate_limit_reset"
  @account_prefix "account-rate-limit-reset:"

  def schedule_in_txn(%Txn{} = txn, session, result, reason, observed_at) do
    with true <- to_string(session.harness) == Claude.wire_name(),
         reset_at when is_integer(reset_at) <- from_error(reason, observed_at),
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

        # A retry can encounter another limit before a normal success has
        # resolved the incident. Reinstate admission's hold for that reset.
        if open_incident(txn, observation_id) != [] do
          HarnessProcess.begin_park_in_txn(txn, adapter_key(Claude.wire_name(), session.host))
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

  def release(db, %{wake_id: wake_id}) do
    DB.transaction(db, fn txn ->
      at = System.system_time(:millisecond)

      case Txn.q(
             txn,
             "SELECT prompt,dueAt FROM wakes WHERE wakeId=?1 AND consumer=?2 AND state='pending'",
             [wake_id, @consumer]
           ) do
        [[reference, due_at]] when due_at <= at ->
          Wakes.consume_internal_in_txn(txn, wake_id)

          case wake_id do
            <<@account_prefix, _::binary>> ->
              release_account_in_txn(txn, reference, wake_id, due_at, at)

            _ ->
              release_incident_in_txn(txn, reference, due_at, at)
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
        if wake_id == account_wake_id(limit_id, due_at, evidence_turn_seq) do
          cause = if reset_source == "assumed", do: "assumed_expiry", else: "reset_passed"

          if reset_source == "provider_stated" and harness == Claude.wire_name() and
               admit_claude_trial_in_txn(txn, account_id, host, at) do
            AccountSelection.clear_limit_in_txn(txn, limit_id, at, cause)
          else
            AccountSelection.settle_limit_in_txn(txn, limit_id, at, cause)
          end
        end

      [] ->
        :ok
    end

    :ok
  end

  defp admit_claude_trial_in_txn(txn, account_id, host, at) do
    harness = Claude.wire_name()
    key = adapter_key(harness, host)

    if HarnessProcess.parked_in_txn?(txn, key) and
         not HarnessProcess.route_unresolved_in_txn?(txn, harness, host) do
      Txn.q(
        txn,
        """
        INSERT OR IGNORE INTO account_reset_trials(accountId)
        SELECT account.id FROM provider_accounts account
        JOIN account_serving serving
          ON serving.accountId=account.id AND serving.harness=account.harness AND serving.host=account.host
        WHERE account.id=?1 AND account.enabled=1 AND account.loginState='signed_in'
          AND EXISTS (
            SELECT 1 FROM harness_health_incidents incident
            WHERE incident.harness=account.harness AND incident.host=account.host
              AND incident.failureClass='rate-limit-dead' AND incident.state='open'
          )
        """,
        [account_id]
      )

      if Txn.changes(txn) == 1 do
        HarnessProcess.complete_proven_park_in_txn(txn, key)

        EventLog.lifecycle_in_txn(
          txn,
          "rate_limit_hold_released",
          account_id,
          JSON.encode!(%{accountId: account_id, releasedAt: at})
        )

        resume_queued_in_txn(txn, harness, host)
        true
      else
        false
      end
    else
      false
    end
  end

  def claim_account_trial_in_txn(txn, account_id, turn_seq) do
    Txn.q(
      txn,
      "UPDATE account_reset_trials SET firstTurnSeq=?2 WHERE accountId=?1 AND firstTurnSeq IS NULL",
      [account_id, turn_seq]
    )

    :ok
  end

  def account_trials_available?(txn) do
    Txn.q(txn, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='account_reset_trials'") !=
      []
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

        if succeeded? do
          resume_queued_in_txn(txn, harness, host)
        else
          HarnessProcess.begin_route_park_in_txn(txn, adapter_key(harness, host))
          AccountSelection.request_probe_in_txn(txn, account_id, at)
        end

      [] ->
        :ok
    end

    :ok
  end

  defp release_incident_in_txn(txn, observation_id, due_at, at) do
    case open_incident(txn, observation_id) do
      [[incident_id, harness, host]] ->
        later_resets =
          Txn.q(
            txn,
            """
            SELECT 1 FROM wakes w
            JOIN harness_health_observations o ON o.id=w.prompt
            WHERE w.consumer=?1 AND w.state='pending' AND w.dueAt>?2
              AND o.incidentId=?3 LIMIT 1
            """,
            [@consumer, at, incident_id]
          )

        key = adapter_key(harness, host)

        if later_resets == [] and HarnessProcess.parked_in_txn?(txn, key) and
             not HarnessProcess.route_parked_in_txn?(txn, key) do
          HarnessProcess.complete_park_in_txn(txn, key)

          # Reset permits another attempt; it is not a successful provider
          # response and must not resolve health or authorize success redelivery.
          EventLog.lifecycle_in_txn(
            txn,
            "rate_limit_hold_released",
            incident_id,
            JSON.encode!(%{observationId: observation_id, resetAt: due_at, releasedAt: at})
          )

          resume_queued_in_txn(txn, harness, host)
        end

        :ok

      [] ->
        :ok
    end
  end

  defp resume_queued_in_txn(txn, harness, host) do
    Txn.q(
      txn,
      """
      SELECT DISTINCT s.sessionKey FROM sessions s JOIN turns t ON t.sessionKey=s.sessionKey
      WHERE s.harness=?1 AND s.host=?2 AND s.state='active' AND t.status='queued'
      """,
      [harness, host]
    )
    |> Enum.each(fn [session_key] ->
      Txn.handoff(txn, Tightbeam.LaneManager, {:ensure_lane, session_key})
    end)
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

  defp adapter_key(harness, host), do: {Harness.parse!(harness).id(), "shared", host}

  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)
  @reset ~r/\bresets\s+(?:(?<month>[A-Za-z]{3})\s+(?<day>\d{1,2})(?:,\s*|\s+at\s+))?(?<hour>\d{1,2})(?::(?<minute>\d{2}))?\s*(?<period>am|pm)\s*(?<zone>\([A-Za-z0-9_+\/-]+\)|UTC)(?![A-Za-z])/i

  # The reset text belongs to a typed terminal provider error. Assistant
  # output that happens to quote a limit message is not recovery evidence.
  def from_error(%{"data" => %{"errorKind" => "rate_limit"}, "message" => message}, at)
      when is_binary(message) and is_integer(at) do
    case Regex.named_captures(@reset, message) do
      nil -> nil
      fields -> reset_at(fields, DateTime.from_unix!(at, :millisecond))
    end
  end

  def from_error(_error, _at), do: nil

  defp reset_at(fields, observed) do
    hour = String.to_integer(fields["hour"])
    minute = if fields["minute"] == "", do: 0, else: String.to_integer(fields["minute"])
    zone = fields["zone"] |> String.trim_leading("(") |> String.trim_trailing(")")
    zone = if String.upcase(zone) == "UTC", do: "Etc/UTC", else: zone

    with true <- hour in 1..12 and minute in 0..59,
         {:ok, local_observed} <- DateTime.shift_zone(observed, zone, Tz.TimeZoneDatabase) do
      hour = rem(hour, 12) + if(String.downcase(fields["period"]) == "pm", do: 12, else: 0)
      time = Time.new!(hour, minute, 0)
      # Provider text has minute precision. An error received during that
      # minute must not turn an already-due reset into another day's hold.
      observed_minute = div(DateTime.to_unix(observed), 60) * 60

      fields
      |> dates(DateTime.to_date(local_observed))
      |> Enum.reduce_while(nil, fn date, nil ->
        case DateTime.new(date, time, zone, Tz.TimeZoneDatabase) do
          {:ok, reset} ->
            next_reset([reset], observed_minute)

          {:ambiguous, first, second} ->
            # During a repeated hour, use the next occurrence of the stated
            # clock time, including the second occurrence if the first passed.
            next_reset([first, second], observed_minute)

          {:gap, _before_gap, after_gap} ->
            # A future nonexistent local time does not identify a deadline.
            # Keep the hold rather than inventing a reset after the clock jump.
            if DateTime.to_unix(after_gap) >= observed_minute,
              do: {:halt, nil},
              else: {:cont, nil}

          {:error, _} ->
            {:halt, nil}
        end
      end)
    else
      _ -> nil
    end
  end

  defp next_reset(resets, observed_minute) do
    case Enum.find(resets, &(DateTime.to_unix(&1) >= observed_minute)) do
      nil -> {:cont, nil}
      reset -> {:halt, DateTime.to_unix(reset, :millisecond)}
    end
  end

  defp dates(%{"month" => ""}, date), do: [date, Date.add(date, 1)]

  defp dates(%{"month" => month, "day" => day}, date) do
    case Enum.find_index(@months, &(&1 == String.downcase(month))) do
      nil ->
        []

      index ->
        for year <- [date.year, date.year + 1],
            {:ok, reset} <- [Date.new(year, index + 1, String.to_integer(day))],
            do: reset
    end
  end
end
