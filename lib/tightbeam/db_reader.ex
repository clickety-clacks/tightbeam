defmodule Tightbeam.DB.Reader do
  @moduledoc false
  use GenServer
  require Logger
  alias Exqlite.Sqlite3
  alias Tightbeam.{DB, DBObservation, ErrorDiagnostic}

  def start_link(path), do: GenServer.start_link(__MODULE__, path)

  def query(reader, sql, params, envelope) do
    call(reader, {:query, sql, params, envelope}, remaining(envelope.deadline), "db.query")
  end

  def read_transaction(reader, fun, timeout) when is_function(fun, 1) do
    deadline =
      if timeout == :infinity,
        do: :infinity,
        else: System.monotonic_time(:millisecond) + timeout

    try do
      call(reader, {:read_transaction, fun, deadline}, timeout, "db.read_transaction")
    catch
      :exit, {:timeout, _} -> {:error, %DB.DeadlineExceeded{}}
      :exit, reason -> {:error, reason}
    end
  end

  defp call(reader, request, :infinity, operation), do: DB.owed_call(reader, request, operation)
  defp call(reader, request, timeout, _operation), do: GenServer.call(reader, request, timeout)

  @impl true
  def init(path) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)
    :ok = Sqlite3.execute(conn, "PRAGMA foreign_keys=ON")
    :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout=5000")
    :ok = DB.load_topline_unicode(conn)
    :ok = DB.enable_statement_cache(conn)
    {:ok, conn}
  end

  @impl true
  def handle_call({:query, sql, params, envelope}, _from, conn) do
    remaining = remaining(envelope.deadline)

    # The timer covers the race where the caller times out just before this
    # request starts. Join it before admitting the next statement.
    timer = start_interrupt_timer(conn, remaining, "query")

    reply =
      DBObservation.server(envelope, if(remaining != :infinity, do: remaining), fn ->
        result =
          if remaining > 0,
            do: DB.read_query(conn, sql, params),
            else: {:error, %DB.DeadlineExceeded{}}

        result =
          if System.monotonic_time(:millisecond) >= envelope.deadline do
            log_late_query_error(result)
            {:error, %DB.DeadlineExceeded{}}
          else
            result
          end

        {:reply, result, nil}
      end)

    finish_interrupt_timer(timer, "query")
    {:reply, response, nil} = reply
    {:reply, response, conn}
  end

  def handle_call({:read_transaction, fun, deadline}, _from, conn) do
    remaining = remaining(deadline)

    timer = start_interrupt_timer(conn, remaining, "transaction")

    result =
      if remaining > 0,
        do: run_read_transaction(conn, fun, deadline),
        else: {:error, %DB.DeadlineExceeded{}}

    finish_interrupt_timer(timer, "transaction")
    {:reply, result, conn}
  end

  defp start_interrupt_timer(conn, remaining, operation) do
    spawn_monitor(fn ->
      receive do
        :done -> :ok
      after
        remaining ->
          case Sqlite3.interrupt(conn) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "database reader #{operation} interrupt failed: " <>
                  ErrorDiagnostic.log_summary(:error, reason)
              )

            _ ->
              Logger.warning("database reader #{operation} interrupt failed: unexpected result")
          end
      end
    end)
  end

  defp log_late_query_error({:error, %DB.DeadlineExceeded{}}), do: :ok

  defp log_late_query_error({:error, error}) do
    cause = ErrorDiagnostic.log_summary(:error, error)
    Logger.warning("database reader query failed before deadline reply: #{cause}")
  end

  defp log_late_query_error({:ok, _}), do: :ok

  defp finish_interrupt_timer({timer, ref}, operation) do
    send(timer, :done)

    receive do
      {:DOWN, ^ref, :process, ^timer, :normal} ->
        :ok

      {:DOWN, ^ref, :process, ^timer, {%{__exception__: true} = error, _stacktrace}} ->
        Logger.warning(
          "database reader #{operation} interrupt worker failed: " <>
            ErrorDiagnostic.log_summary(:error, error)
        )

      {:DOWN, ^ref, :process, ^timer, reason} ->
        Logger.warning(
          "database reader #{operation} interrupt worker failed: " <>
            ErrorDiagnostic.log_summary(:exit, reason)
        )
    end
  end

  # `:infinity` sorts above every integer, so the deadline comparisons hold.
  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp run_read_transaction(conn, fun, deadline) do
    txn = %DB.Txn{conn: conn, deadline: deadline}

    try do
      DB.Txn.ensure_before_deadline(txn)
      :ok = DB.execute_sql!(conn, "BEGIN")
      result = fun.(txn)
      DB.Txn.ensure_before_deadline(txn)
      :ok = DB.execute_sql!(conn, "COMMIT")
      {:ok, result}
    rescue
      error ->
        _ = Sqlite3.execute(conn, "ROLLBACK")
        {:error, error}
    end
  end

  @impl true
  def terminate(_, conn) do
    :ok = DB.clear_statement_cache(conn)
    DB.close_connection(conn, "database reader close")
  end
end
