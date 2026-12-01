defmodule Tightbeam.RateLimitReset do
  @moduledoc false

  alias Tightbeam.{DB, EventLog, HarnessProcess, Wakes}
  alias Tightbeam.DB.Txn
  alias Tightbeam.Harness.Claude

  @consumer "rate_limit_reset"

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
    Txn.q(
      txn,
      """
      WITH releases AS (
        SELECT e.id, e.ts, i.id AS incidentId, i.harness, i.host,
               CASE WHEN json_valid(e.detail) THEN e.detail ELSE '{}' END AS payload
        FROM harness_health_incidents i
        JOIN lifecycle_events e ON e.subject=i.id AND e.kind='rate_limit_hold_released'
        WHERE i.state='open' AND i.failureClass='rate-limit-dead' AND i.harness=?2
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
        JOIN harness_health_observations o ON o.id=r.payload->>'observationId'
          AND o.incidentId=r.incidentId AND o.failureClass='rate-limit-dead'
          AND o.harness=r.harness AND o.host=r.host
        JOIN wakes w ON w.wakeId='rate-limit-reset:' || o.id AND w.prompt=o.id
        WHERE w.consumer=?1 AND w.state='fired' AND w.firedAt>=w.dueAt
          AND w.dueAt=r.payload->>'resetAt'
          AND json_type(r.payload,'$.resetAt')='integer'
          AND json_type(r.payload,'$.releasedAt')='integer'
          AND r.payload->>'releasedAt' BETWEEN w.dueAt AND r.ts
          AND w.firedAt<=r.ts
          AND NOT EXISTS (
            SELECT 1 FROM harness_health_observations newer
            JOIN wakes pending ON pending.wakeId='rate-limit-reset:' || newer.id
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
      """,
      [@consumer, Claude.wire_name()]
    )

    :ok
  end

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

        case open_incident(txn, observation_id) do
          [[incident_id, _harness, host]] ->
            # A retry can rearm an open incident without claiming its launch.
            HarnessProcess.fence_in_txn(txn, {Claude.id(), "shared", host})
            bind_in_txn(txn, incident_id, wake_id)

          [] ->
            :ok
        end
      end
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
        [[observation_id, due_at]] when due_at <= at ->
          consume_reset_in_txn(txn, wake_id, open_incident(txn, observation_id))

        [[_, _]] ->
          {:deferred, :before_reset}

        [] ->
          :already_consumed
      end
    end)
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
