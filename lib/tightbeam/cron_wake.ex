defmodule Tightbeam.CronWake do
  @moduledoc "Elect, store, list and claim recurring wakes in the gateway’s local time zone."
  alias Tightbeam.{DB, ErrorDiagnostic, Wakes}
  alias Tightbeam.NoticeTransition
  alias Tightbeam.DB.Txn
  require Logger

  def ensure_schema(db) do
    result =
      DB.transaction(db, fn txn ->
        Txn.exec(txn, """
        CREATE TABLE IF NOT EXISTS cron_wake_migration (
          id INTEGER PRIMARY KEY CHECK(id=0),
          appliedAt INTEGER NOT NULL
        );
        """)

        if Txn.q(txn, "SELECT id FROM cron_wake_migration WHERE id=0") == [] do
          Txn.exec(txn, """
          CREATE TABLE cron_wake_schedules (
            wakeId TEXT PRIMARY KEY REFERENCES wakes(wakeId),
            schedule TEXT NOT NULL
          );
          """)

          Txn.q(txn, "INSERT INTO cron_wake_migration VALUES(0,?1)", [
            System.system_time(:millisecond)
          ])
        end

        :ok
      end)

    case result do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @doc false
  def elect_root(input, clock) do
    case Map.get(input, :cron) do
      nil ->
        input

      schedule ->
        if Enum.any?([:condition_kind, :wait_mode], &Map.get(input, &1)),
          do: raise(ArgumentError, "cron cannot be combined with another trigger")

        Map.merge(input, %{consumer: "cron", classify: true, due_at: next_at(schedule, clock.())})
    end
  end

  @doc false
  def store_schedule_in_txn(%Txn{}, _wake_id, nil), do: :ok

  def store_schedule_in_txn(%Txn{} = txn, wake_id, schedule) do
    Txn.q(txn, "INSERT INTO cron_wake_schedules(wakeId,schedule) VALUES(?1,?2)", [
      wake_id,
      schedule
    ])
  end

  @doc false
  def store_job_in_txn(%Txn{} = txn, wake_id, schedule, due_at) do
    # Keep registration coupled to the optional legacy cron installation while
    # recurring listing still joins cron_wake_schedules when active roots exist.
    Txn.q(txn, "SELECT 1 FROM cron_wake_schedules LIMIT 0")
    NoticeTransition.apply_in_txn(txn, :create_cron_job, [wake_id, schedule, due_at])
  end

  @doc false
  def with_schedule_in_txn(%{consumer: "cron"} = wake, %Txn{} = txn) do
    case schedule_in_txn(txn, wake.wake_id) do
      {schedule, _advance} -> Map.put(wake, :cron, schedule)
      nil -> wake
    end
  end

  def with_schedule_in_txn(wake, %Txn{}), do: wake

  defp schedule_in_txn(txn, id) do
    case Txn.q(txn, "SELECT schedule FROM cron_wake_jobs WHERE wakeId=?1", [id]) do
      [[schedule]] ->
        {schedule, :advance_compact_cron}

      [] ->
        case Txn.q(txn, "SELECT schedule FROM cron_wake_schedules WHERE wakeId=?1", [id]) do
          [[schedule]] -> {schedule, :advance_cron}
          [] -> nil
        end
    end
  end

  def valid?(schedule) do
    next_at(schedule, System.system_time(:millisecond))
    true
  rescue
    ArgumentError -> false
  end

  def next_at(schedule, after_ms) do
    [minute, hour, day, month, weekday] = parse!(schedule)
    {date, _time} = :calendar.system_time_to_local_time(div(after_ms, 1000), :second)
    start_day = :calendar.date_to_gregorian_days(date)

    # Eight years covers the longest gap between leap days in the Gregorian calendar.
    Enum.find_value(0..(8 * 366), fn offset ->
      {year, mon, dom} = date = :calendar.gregorian_days_to_date(start_day + offset)
      dow = rem(:calendar.day_of_the_week(date), 7)

      day_match =
        if day.wild or weekday.wild,
          do: dom in day.values and dow in weekday.values,
          else: dom in day.values or dow in weekday.values

      if mon in month.values and day_match do
        for h <- hour.values,
            m <- minute.values,
            utc <- :calendar.local_time_to_universal_time_dst({{year, mon, dom}, {h, m, 0}}),
            at = (:calendar.datetime_to_gregorian_seconds(utc) - 62_167_219_200) * 1000,
            at > after_ms do
          at
        end
        |> Enum.min(fn -> nil end)
      end
    end) || raise ArgumentError, "cron schedule has no future occurrence"
  end

  defp parse!(schedule) when is_binary(schedule) do
    fields = String.split(schedule)
    if length(fields) != 5, do: raise(ArgumentError, "cron requires five numeric fields")

    Enum.zip(fields, [{0, 59}, {0, 23}, {1, 31}, {1, 12}, {0, 7}])
    |> Enum.map(fn {field, {lo, hi}} ->
      values =
        field
        |> String.split(",")
        |> Enum.flat_map(fn part ->
          {range, step} =
            case String.split(part, "/") do
              [range] -> {range, 1}
              [range, step] -> {range, number!(step, 1, hi)}
              _ -> raise ArgumentError, "invalid cron step"
            end

          {first, last} =
            case String.split(range, "-") do
              ["*"] ->
                {lo, hi}

              [value] ->
                n = number!(value, lo, hi)
                {n, n}

              [first, last] ->
                {number!(first, lo, hi), number!(last, lo, hi)}

              _ ->
                raise ArgumentError, "invalid cron range"
            end

          if first > last, do: raise(ArgumentError, "invalid cron range")
          Enum.take_every(Enum.to_list(first..last), step)
        end)

      values = if hi == 7, do: Enum.map(values, &rem(&1, 7)), else: values
      %{wild: String.starts_with?(field, "*"), values: Enum.sort(Enum.uniq(values))}
    end)
  end

  defp parse!(_), do: raise(ArgumentError, "cron must be a string")

  defp number!(text, lo, hi) do
    case Integer.parse(text) do
      {n, ""} when n >= lo and n <= hi -> n
      _ -> raise ArgumentError, "invalid cron value"
    end
  end

  @doc "List pending cron roots with their stored schedules, next due first."
  def list_active(db) do
    rows =
      DB.read_transaction!(db, fn txn ->
        # Boot can continue without the cron schema when its migration fails.
        # Ordinary listing needs no schedule lookup when there are no roots.
        case Txn.q(txn, "SELECT 1 FROM wakes WHERE state='pending' AND consumer='cron' LIMIT 1") do
          [] ->
            []

          [[1]] ->
            Txn.q(txn, """
            SELECT w.wakeId, w.sessionKey, w.targetRole, w.prompt,
                   COALESCE(j.nextDueAt,w.dueAt) AS deadline, COALESCE(j.schedule,s.schedule),
                   w.origin, w.creatorSessionKey,
                   (SELECT reason FROM wake_wait_reasons WHERE wakeId=w.wakeId)
            FROM wakes w
            LEFT JOIN cron_wake_jobs j ON j.wakeId=w.wakeId
            LEFT JOIN cron_wake_schedules s ON s.wakeId=w.wakeId
            WHERE w.state='pending' AND w.consumer='cron'
              AND (j.wakeId IS NOT NULL OR s.wakeId IS NOT NULL)
            ORDER BY deadline, w.wakeId
            """)
        end
      end)

    Enum.map(rows, fn [id, session, role, prompt, due_at, schedule, origin, creator, reason] ->
      %{
        wake_id: id,
        session_key: session,
        target_role: role,
        prompt: prompt,
        due_at: due_at,
        schedule: schedule,
        origin: origin,
        creator_session_key: creator
      }
      |> then(fn row ->
        if Tightbeam.WaitLinks.enabled?(), do: Map.put(row, :wait_reason, reason), else: row
      end)
    end)
  end

  def fire_due(db, at) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT w.wakeId, w.dueAt AS deadline, w.rowid AS filing_order
        FROM wakes w INDEXED BY wakes_due
        WHERE w.state='pending' AND w.consumer='cron' AND w.dueAt<=?1
          AND NOT EXISTS (SELECT 1 FROM cron_wake_jobs j WHERE j.wakeId=w.wakeId)
        UNION ALL
        SELECT w.wakeId, j.nextDueAt, w.rowid
        FROM cron_wake_jobs j INDEXED BY cron_wake_jobs_due
        CROSS JOIN wakes w ON w.wakeId=j.wakeId
        WHERE j.nextDueAt<=?1 AND w.state='pending' AND w.consumer='cron'
        ORDER BY deadline, filing_order
        """,
        [at]
      )

    Enum.each(rows, fn [id, _deadline, _filing_order] ->
      try do
        {:ok, :ok} = DB.transaction(db, &claim_due_in_txn(&1, id, at))
      rescue
        error in DB.Overloaded ->
          reraise error, __STACKTRACE__

        error in MatchError ->
          case error.term do
            {:error, %DB.Overloaded{}} -> reraise error, __STACKTRACE__
            {:error, %{__exception__: true} = cause} -> log_deferral(id, cause)
            _ -> log_deferral(id, error)
          end

        error ->
          log_deferral(id, error)
      end
    end)
  end

  defp log_deferral(id, error) do
    Logger.warning("cron wake #{id} deferred: #{ErrorDiagnostic.safe_log_summary(error)}")
  end

  # The due scan is advisory. Recheck the root inside the transaction that
  # creates the prompt occurrence and advances the root.
  defp claim_due_in_txn(txn, id, at) do
    case Wakes.get_in_txn(txn, id) do
      %{state: "pending", due_at: due} = wake when due <= at ->
        {schedule, advance} = schedule_in_txn(txn, id)
        next = next_at(schedule, at)
        input = if wake.class_election == "classifier", do: Map.delete(wake, :class), else: wake

        input
        |> Map.delete(:wake_id)
        |> Map.merge(%{consumer: "prompt", due_at: at})
        |> then(&Wakes.schedule_in_txn(txn, &1))

        NoticeTransition.apply_in_txn(txn, advance, [id, next, at])
        Wakes.schedule_changed_in_txn(txn, {:schedule_changed, next})

      _ ->
        :ok
    end

    :ok
  end
end
