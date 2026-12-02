defmodule Tightbeam.ColdHistory.Reader do
  @moduledoc """
  Holds read-only handles on cold-history segment files.

  Callers reach it through `Tightbeam.ColdHistory.lookup/5` with a call
  timeout, so a slow or hung archive drive bounds the caller's wait. It
  rechecks the root's marker at most once per second (and after
  `ColdHistory.drop_cache/0`), requires that marker to equal the recorded id
  the caller passes, and checks each segment's manifest `markerId` when the
  segment is opened. An empty mount point, a different disk at the same path,
  or an unmounted drive therefore gives a reason, never another archive's
  bytes; when the drive returns, reads recover on the next recheck.
  """
  use GenServer
  alias Exqlite.Sqlite3

  @recheck_ms 1_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, [], name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(_), do: {:ok, %{gen: nil, root: nil, marker: nil, checked_at: 0, handles: %{}}}

  @impl true
  def handle_call(
        {:lookup, _gen, _root, _expected, segment, _table, _key, _col} = request,
        _from,
        state
      ) do
    lookup(request, state)
  rescue
    e ->
      {:reply, {:error, {:segment_unreadable, Exception.message(e) |> String.slice(0, 80)}},
       evict(state, segment)}
  end

  defp lookup({:lookup, gen, root, expected, segment, table, key, col}, state) do
    state = refresh(state, gen, root)

    case state.marker do
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      {:ok, marker} when marker != expected ->
        {:reply, {:error, :archive_root_mismatch}, state}

      {:ok, marker} ->
        case handle(state, segment, root, marker) do
          {:error, reason, state} ->
            {:reply, {:error, reason}, state}

          {:ok, {conn, stmt}, state} ->
            case Application.get_env(:tightbeam, :cold_history_test_read_delay_ms) do
              ms when is_integer(ms) -> Process.sleep(ms)
              _ -> :ok
            end

            :ok = Sqlite3.bind(stmt, [table, key, col])
            step = Sqlite3.step(conn, stmt)
            Sqlite3.reset(stmt)

            case step do
              {:row, [sha, data]} ->
                {:reply, {:ok, sha, data}, state}

              :done ->
                {:reply, :absent, state}

              {:error, reason} ->
                {:reply, {:error, {:segment_unreadable, reason}}, evict(state, segment)}
            end
        end
    end
  end

  defp refresh(state, gen, root) do
    now = System.monotonic_time(:millisecond)

    if state.gen != gen or state.root != root or now - state.checked_at > @recheck_ms do
      state = if state.gen != gen or state.root != root, do: close_all(state), else: state
      marker = Tightbeam.ColdHistory.read_marker(root)
      state = if marker != state.marker, do: close_all(state), else: state
      %{state | gen: gen, root: root, marker: marker, checked_at: now}
    else
      state
    end
  end

  defp handle(state, segment, root, marker) do
    case state.handles do
      %{^segment => h} ->
        {:ok, h, state}

      _ ->
        path = Path.join([root, "v1", segment <> ".tbcold"])

        with true <- File.regular?(path) || {:error, :segment_missing},
             {:ok, conn} <- Sqlite3.open(path, mode: :readonly) do
          case check_manifest(conn, marker) do
            :ok ->
              case Sqlite3.prepare(
                     conn,
                     "SELECT sha256, data FROM payloads WHERE tbl=?1 AND rowKey=?2 AND col=?3"
                   ) do
                {:ok, stmt} ->
                  {:ok, {conn, stmt},
                   %{state | handles: Map.put(state.handles, segment, {conn, stmt})}}

                {:error, _} ->
                  Sqlite3.close(conn)
                  {:error, :segment_unreadable, state}
              end

            {:error, reason} ->
              Sqlite3.close(conn)
              {:error, reason, state}
          end
        else
          {:error, reason} -> {:error, reason, state}
        end
    end
  end

  defp check_manifest(conn, marker) do
    case Sqlite3.prepare(conn, "SELECT v FROM manifest WHERE k='markerId'") do
      {:ok, stmt} ->
        step = Sqlite3.step(conn, stmt)
        Sqlite3.release(conn, stmt)

        case step do
          {:row, [^marker]} -> :ok
          {:row, _} -> {:error, :archive_root_mismatch}
          _ -> {:error, :segment_unreadable}
        end

      {:error, _} ->
        {:error, :segment_unreadable}
    end
  end

  defp evict(state, segment) do
    case state.handles do
      %{^segment => {conn, _}} ->
        Sqlite3.close(conn)
        %{state | handles: Map.delete(state.handles, segment)}

      _ ->
        state
    end
  end

  defp close_all(state) do
    Enum.each(state.handles, fn {_, {conn, _}} -> Sqlite3.close(conn) end)
    %{state | handles: %{}}
  end
end
