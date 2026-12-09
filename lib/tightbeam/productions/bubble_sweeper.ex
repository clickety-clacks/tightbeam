defmodule Tightbeam.Productions.BubbleSweeper do
  @moduledoc """
  Recognizes committed terminals from turn-end signals, retrying a failed
  signal with backoff. A boot sweep recognizes whatever terminalized while
  no sweeper was alive, from the durable terminal-prefix cursor.
  An in-memory set prevents repeated recognition of out-of-order terminals
  until restart. Recognition is idempotent across restarts.
  """

  use GenServer

  alias Tightbeam.{DB, ErrorDiagnostic}
  alias Tightbeam.Productions.Bubble

  require Logger

  @cursor_name "bubble"
  @batch 200

  @ddl """
  CREATE TABLE IF NOT EXISTS production_cursors (
    name TEXT PRIMARY KEY,
    seq  INTEGER NOT NULL
  );
  """

  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ DB), do: DB.execute(db, @ddl)

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "The wired edge: fire-and-forget recognition of one committed terminal."
  @spec recognize(GenServer.server(), integer()) :: :ok
  def recognize(server \\ __MODULE__, seq), do: GenServer.cast(server, {:recognize, seq})

  @doc "One synchronous sweep pass — the test seam for cursor semantics."
  @spec sweep_now(GenServer.server()) :: non_neg_integer()
  def sweep_now(server \\ __MODULE__), do: GenServer.call(server, :sweep)

  @impl true
  def init(opts) do
    state = %{
      db: Keyword.get(opts, :db, Tightbeam.DB),
      recognized: MapSet.new(),
      failures: %{},
      retries: %{},
      advance_retry: nil,
      row_retry_at: %{},
      boot_attempt: 0
    }

    # Boot IS a sweep: whatever terminalized while no sweeper was alive —
    # boot-recovered failed_unknown rows, retire-drained cancels, and any
    # terminal whose cast was lost to a crash — is behind the cursor.
    send(self(), :boot_sweep)
    {:ok, state}
  end

  @impl true
  def handle_cast({:recognize, seq}, state) do
    # A turn already waiting on a retry, from a signal or from the boot sweep,
    # keeps that one retry and its backoff.
    if retry_pending?(state, seq),
      do: {:noreply, state},
      else: {:noreply, attempt(state, seq)}
  end

  defp retry_pending?(state, seq) do
    due = Map.get(Map.get(state, :row_retry_at, %{}), seq)

    Map.has_key?(Map.get(state, :retries, %{}), seq) or
      (is_integer(due) and due > System.system_time(:millisecond))
  end

  # A failed or refused cast-path recognition retries itself with backoff,
  # under the sweep's rule: an overload is not a failure, and the fifth real
  # failure skips the turn so it cannot hold the cursor.
  defp attempt(state, seq) do
    outcome =
      DB.background_pass(
        fn ->
          cond do
            seq <= read_cursor(state.db) or MapSet.member?(state.recognized, seq) -> :done
            true -> recognize_one(state.db, seq)
          end
        end,
        {:error, %DB.Overloaded{}}
      )

    case outcome do
      :done ->
        clear_retry(state, seq)

      :ok ->
        state
        |> clear_retry(seq)
        |> settle_row(seq)
        |> advance_cursor_or_defer()

      {:error, %DB.Overloaded{}} ->
        retry_later(state, seq)

      {:error, reason} ->
        failures = Map.get(state.failures, seq, 0) + 1

        if failures >= 5 do
          Logger.error(
            "bubble recognition skipping turn #{seq} after #{failures} failures (#{ErrorDiagnostic.log_summary(:error, reason)})"
          )

          state
          |> clear_retry(seq)
          |> settle_row(seq)
          |> advance_cursor_or_defer()
        else
          retry_later(%{state | failures: Map.put(state.failures, seq, failures)}, seq)
        end
    end
  end

  # A refused cursor advance is retried on its own, so the recognized prefix
  # does not wait for the next signal or sweep.
  defp advance_cursor_or_defer(state) do
    case DB.background_pass(fn -> {:advanced, advance_cursor(state)} end, :deferred) do
      {:advanced, state} -> state
      :deferred -> retry_advance_later(state)
    end
  end

  # One owed cursor advance has one live retry. Its token makes any timer
  # from an earlier, since-settled retry inert.
  defp retry_advance_later(%{advance_retry: %{}} = state), do: state

  defp retry_advance_later(state), do: arm_advance_retry(state, 1)

  defp arm_advance_retry(state, attempt) do
    token = make_ref()
    delay = min(1_000 * Integer.pow(2, attempt - 1), 30_000)
    Process.send_after(self(), {:retry_advance, token}, delay)
    Map.put(state, :advance_retry, %{token: token, attempt: attempt})
  end

  defp retry_later(state, seq) do
    retries = Map.get(state, :retries, %{})
    attempt = Map.get(retries, seq, 0)
    delay = min(1_000 * Integer.pow(2, attempt), 30_000)
    Process.send_after(self(), {:retry_recognize, seq}, delay)

    # The signal path now owns this turn's retry; the boot sweep leaves it out.
    state
    |> Map.put(:retries, Map.put(retries, seq, attempt + 1))
    |> Map.update(:row_retry_at, %{}, &Map.delete(&1, seq))
  end

  defp clear_retry(state, seq),
    do: Map.update(state, :retries, %{}, &Map.delete(&1, seq))

  @impl true
  def handle_call(:sweep, _from, state) do
    {count, state} = sweep(state)
    {:reply, count, state}
  end

  @impl true
  def handle_info({:retry_recognize, seq}, state), do: {:noreply, attempt(state, seq)}

  def handle_info(
        {:retry_advance, token},
        %{advance_retry: %{token: token, attempt: attempt}} = state
      ) do
    case DB.background_pass(fn -> {:advanced, advance_cursor(state)} end, :deferred) do
      {:advanced, state} -> {:noreply, state}
      :deferred -> {:noreply, arm_advance_retry(state, attempt + 1)}
    end
  end

  # A timer from a retry that an intervening advance already settled.
  def handle_info({:retry_advance, _stale}, state), do: {:noreply, state}

  # The boot sweep pages through the backlog until a page comes back short,
  # and a refused page is retried with backoff: there is no periodic pass.
  def handle_info(:boot_sweep, state) do
    case DB.background_pass(fn -> sweep_pass(state, true) end, :deferred) do
      :deferred ->
        attempt = state.boot_attempt
        Process.send_after(self(), :boot_sweep, min(1_000 * Integer.pow(2, attempt), 30_000))
        {:noreply, %{state | boot_attempt: attempt + 1}}

      {_count, state} ->
        # Recognition is kept even when the cursor advance is refused; that
        # advance is retried on its own.
        state = advance_cursor_or_defer(%{state | boot_attempt: 0})

        cond do
          # A full page: take the next one now. Rows waiting out their own
          # backoff are left out of it, so healthy work keeps moving.
          state.page_full ->
            send(self(), :boot_sweep)
            {:noreply, state}

          # A short page with rows still owed: come back when the first is due.
          map_size(Map.get(state, :row_retry_at, %{})) > 0 ->
            due = state.row_retry_at |> Map.values() |> Enum.min()
            delay = max(due - System.system_time(:millisecond), 0)
            Process.send_after(self(), :boot_sweep, delay)
            {:noreply, state}

          true ->
            {:noreply, state}
        end
    end
  end

  # The explicit sweep (the test seam) takes every unrecognized row; only the
  # boot sweep honours each row's own backoff.
  defp sweep(state) do
    case DB.background_pass(fn -> sweep_pass(state, false) end, :deferred) do
      :deferred -> {0, state}
      {count, state} -> {count, advance_cursor_or_defer(state)}
    end
  end

  defp sweep_pass(state, honor_backoff?) do
    cursor = read_cursor(state.db)

    {:ok, rows} =
      DB.query(
        state.db,
        """
        SELECT seq, endedAt FROM turns
        WHERE seq > ?1 AND endedAt IS NOT NULL
          AND seq NOT IN (SELECT value FROM json_each(?3))
        ORDER BY seq LIMIT ?2
        """,
        [cursor, @batch, JSON.encode!(excluded(state, honor_backoff?))]
      )

    {count, state} =
      Enum.reduce(rows, {0, state}, fn [seq, _ended_at], {count, state} ->
        case recognize_one(state.db, seq) do
          :ok ->
            {count + 1, settle_row(state, seq)}

          {:error, %DB.Overloaded{}} ->
            {count, delay_row(state, seq, 0)}

          {:error, reason} ->
            failures = Map.get(state.failures, seq, 0) + 1

            if failures >= 5 do
              Logger.error(
                "bubble recognition skipping turn #{seq} after #{failures} failures (#{ErrorDiagnostic.log_summary(:error, reason)})"
              )

              {count, settle_row(state, seq)}
            else
              state = %{state | failures: Map.put(state.failures, seq, failures)}
              {count, delay_row(state, seq, failures)}
            end
        end
      end)

    state =
      state |> Map.put(:page_full, length(rows) == @batch) |> Map.put(:page_rows, length(rows))

    {count, state}
  end

  # Recognized rows, and rows still waiting out their own backoff.
  defp excluded(state, false), do: MapSet.to_list(state.recognized)

  defp excluded(state, true) do
    now = System.system_time(:millisecond)
    waiting = for {seq, due} <- Map.get(state, :row_retry_at, %{}), due > now, do: seq
    signalled = Map.keys(Map.get(state, :retries, %{}))
    MapSet.to_list(state.recognized) ++ waiting ++ signalled
  end

  defp settle_row(state, seq) do
    state
    |> Map.update!(:recognized, &MapSet.put(&1, seq))
    |> Map.update!(:failures, &Map.delete(&1, seq))
    |> Map.update(:row_retry_at, %{}, &Map.delete(&1, seq))
  end

  # A failed row waits 1 s, doubling per counted failure to at most 30 s; an
  # overload (not counted) waits 1 s.
  defp delay_row(state, seq, failures) do
    delay = min(1_000 * Integer.pow(2, max(failures - 1, 0)), 30_000)
    due = System.system_time(:millisecond) + delay
    Map.update(state, :row_retry_at, %{seq => due}, &Map.put(&1, seq, due))
  end

  defp advance_cursor(state) do
    cursor = read_cursor(state.db)
    last = contiguous_end(state, cursor)

    if last > cursor do
      {:ok, _} =
        DB.query(
          state.db,
          "INSERT INTO production_cursors(name,seq) VALUES('bubble',?1) ON CONFLICT(name) DO UPDATE SET seq=excluded.seq",
          [last]
        )
    end

    # A completed advance settles any owed cursor retry.
    %{state | recognized: MapSet.reject(state.recognized, &(&1 <= last))}
    |> Map.put(:advance_retry, nil)
  end

  # The end of the recognized terminal prefix after `from`, read a window at a
  # time until a gap or the end of the turns.
  defp contiguous_end(state, from) do
    {:ok, rows} =
      DB.query(
        state.db,
        "SELECT seq, endedAt IS NOT NULL FROM turns WHERE seq>?1 ORDER BY seq LIMIT ?2",
        [from, @batch]
      )

    prefix =
      Enum.take_while(rows, fn [seq, ended] ->
        ended == 1 and MapSet.member?(state.recognized, seq)
      end)

    cond do
      prefix == [] -> from
      length(prefix) == @batch -> contiguous_end(state, prefix |> List.last() |> hd())
      true -> prefix |> List.last() |> hd()
    end
  end

  # An aggregated outcome is an overload only when each of its parts either
  # succeeded or was only refused admission. Any genuine failure counts.
  defp overload_only?(%DB.Overloaded{}), do: true
  defp overload_only?({:error, inner}), do: overload_only?(inner)
  defp overload_only?({:source_actions_unavailable, inner}), do: overload_only?(inner)

  defp overload_only?({first, second}),
    do: settled?(first) and settled?(second) and (overload_only?(first) or overload_only?(second))

  defp overload_only?([_ | _] = parts),
    do: Enum.all?(parts, &settled?/1) and Enum.any?(parts, &overload_only?/1)

  defp overload_only?(other), do: DB.overload_error?(other)

  defp settled?(:ok), do: true
  defp settled?(part), do: overload_only?(part)

  defp read_cursor(db) do
    case DB.query(db, "SELECT seq FROM production_cursors WHERE name = ?1", [@cursor_name]) do
      {:ok, [[seq]]} -> seq
      {:ok, []} -> 0
      {:error, error} -> raise error
    end
  end

  defp recognize_one(db, seq) do
    case Bubble.recognize_terminal(db, seq) do
      {:error, error} ->
        if overload_only?(error), do: {:error, %DB.Overloaded{}}, else: {:error, error}

      _ ->
        :ok
    end
  rescue
    error in DB.Overloaded ->
      Logger.debug("database overloaded; background pass deferred")
      {:error, error}

    # A refused read inside recognition surfaces as a match on its result.
    error in [MatchError, CaseClauseError] ->
      if DB.overload_error?(error) do
        Logger.debug("database overloaded; background pass deferred")
        {:error, %DB.Overloaded{}}
      else
        Logger.error(
          "bubble recognition of turn #{seq} crashed and was contained: " <>
            Exception.format(:error, error, __STACKTRACE__)
        )

        {:error, error}
      end

    error ->
      Logger.error(
        "bubble recognition of turn #{seq} crashed and was contained: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, error}
  catch
    kind, reason ->
      Logger.error(
        "bubble recognition of turn #{seq} crashed and was contained: #{inspect({kind, reason})}"
      )

      {:error, {kind, reason}}
  end
end
