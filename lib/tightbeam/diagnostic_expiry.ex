defmodule Tightbeam.DiagnosticExpiry do
  @moduledoc """
  Expires a small allowlist of diagnostic lifecycle events. The walk goes
  oldest first in row ID order, in small paced batches, and stops at the
  first row inside the retention window. Its position is saved in the same
  transaction as each batch, so a restart resumes where the walk left off.
  """

  use GenServer
  require Logger

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @day_ms 86_400_000
  @retention_ms 30 * @day_ms
  @batch_size 50
  @yield_ms 100
  @retry_ms 30_000
  @deadline_ms 50
  @cursor "diagnostic_expiry"

  def start_link(opts), do: GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :db))

  def enabled?, do: Tightbeam.FeatureFlags.read(:diagnostic_expiry)

  @impl true
  def init(db) do
    Process.send_after(self(), :expire, @retry_ms)
    {:ok, %{db: db}}
  end

  @impl true
  def handle_info(:expire, state) do
    cutoff = System.system_time(:millisecond) - @retention_ms

    case expire_batch(state.db, cutoff) do
      {:ok, {:done, _removed}} ->
        Process.send_after(self(), :expire, @day_ms)

      {:ok, {:more, _removed}} ->
        Process.send_after(self(), :expire, @yield_ms)

      {:error, error} ->
        Logger.warning("diagnostic expiry batch deferred: #{inspect(error)}")
        Process.send_after(self(), :expire, @retry_ms)
    end

    {:noreply, state}
  end

  @doc false
  def expire_batch(db, cutoff) do
    deadline = System.monotonic_time(:millisecond) + @deadline_ms

    DB.transaction_until(
      db,
      fn txn ->
        cursor =
          case Txn.q(txn, "SELECT seq FROM production_cursors WHERE name = ?1", [@cursor]) do
            [[seq]] -> seq
            [] -> 0
          end

        rows =
          Txn.q(
            txn,
            "SELECT id, ts FROM lifecycle_events WHERE id > ?1 ORDER BY id LIMIT ?2",
            [cursor, @batch_size]
          )

        case Enum.take_while(rows, fn [_id, ts] -> ts < cutoff end) |> List.last() do
          nil ->
            {:done, 0}

          [last, _ts] ->
            Txn.q(
              txn,
              """
              DELETE FROM lifecycle_events
              WHERE id > ?1 AND id <= ?2 AND ts < ?3
                AND kind IN ('rule_effect_failed', 'rule_notice_failed', 'rail_episode_writer_unavailable')
              """,
              [cursor, last, cutoff]
            )

            removed = Txn.changes(txn)

            Txn.q(
              txn,
              "INSERT INTO production_cursors(name, seq) VALUES (?1, ?2) ON CONFLICT(name) DO UPDATE SET seq = excluded.seq",
              [@cursor, last]
            )

            # More remains only if this full batch was all past the cutoff.
            if length(rows) == @batch_size and [last] == Enum.take(List.last(rows), 1),
              do: {:more, removed},
              else: {:done, removed}
        end
      end,
      deadline
    )
  end
end
