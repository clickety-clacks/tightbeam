defmodule Tightbeam.SessionDiagnose do
  @moduledoc false
  import Plug.Conn
  require Logger

  @max_body 1024
  @max_response 4096
  @lane_timeout 200
  @snapshot_timeout_ms 500

  # The snapshot does not query the DB, create lanes, or call adapters.
  def handle(conn, deps) do
    with :ok <- authenticate(conn, deps),
         :ok <- compatible(conn),
         {:ok, bytes, conn} <-
           read_body(conn, length: @max_body, read_length: @max_body, read_timeout: 500),
         {:ok, body} <- JSON.decode(bytes),
         %{"sessionKey" => key} <- body,
         true <- map_size(Map.drop(body, ["as", "asUser", "asProcess"])) == 1 and is_binary(key),
         true <- byte_size(key) in 1..512,
         false <- body["asProcess"] == "tightbeam" do
      metadata_deps = Map.take(deps, [:db, :lane_registry])

      case bounded_snapshot(fn -> snapshot(key, metadata_deps) end) do
        {:ok, value} -> reply(conn, 200, %{result: value})
        :timeout -> reply(conn, 503, %{error: %{code: "diagnostic_snapshot_timeout"}})
        :unavailable -> reply(conn, 503, %{error: %{code: "diagnostic_unavailable"}})
      end
    else
      {:error, :incompatible_cli} -> reply(conn, 426, %{error: %{code: "incompatible_cli"}})
      {:error, :unauthorized} -> reply(conn, 401, %{error: %{code: "unauthorized"}})
      _ -> reply(conn, 400, %{error: %{code: "invalid_diagnostic_request"}})
    end
  rescue
    error ->
      Logger.warning("Session diagnostic request failed (#{inspect(error.__struct__)})")
      reply(conn, 503, %{error: %{code: "diagnostic_unavailable"}})
  catch
    kind, reason ->
      Logger.warning("Session diagnostic request failed (#{caught_class(kind, reason)})")
      reply(conn, 503, %{error: %{code: "diagnostic_unavailable"}})
  end

  @doc false
  def bounded_snapshot(fun) when is_function(fun, 0) do
    parent = self()
    deadline = System.monotonic_time(:millisecond) + @snapshot_timeout_ms
    reply_alias = :erlang.alias()
    tag = make_ref()

    {guardian, monitor} =
      spawn_monitor(fn ->
        caller_monitor = Process.monitor(parent)
        guardian = self()

        {worker, worker_monitor} =
          spawn_monitor(fn ->
            result =
              try do
                {:ok, fun.()}
              rescue
                error ->
                  Logger.warning(
                    "Session diagnostic snapshot failed (#{inspect(error.__struct__)})"
                  )

                  :unavailable
              catch
                kind, reason ->
                  Logger.warning(
                    "Session diagnostic snapshot failed (#{caught_class(kind, reason)})"
                  )

                  :unavailable
              end

            send(guardian, {tag, result})
          end)

        # This deadline and caller monitor survive request-process termination.
        # Only our metadata helper is terminated, never an observed process.
        receive do
          {^tag, result} ->
            send(reply_alias, {tag, result})

          {:DOWN, ^worker_monitor, :process, ^worker, reason} ->
            log_abnormal_stop("snapshot worker", reason)

          {:DOWN, ^caller_monitor, :process, ^parent, _} ->
            Process.exit(worker, :kill)
        after
          remaining_ms(deadline) -> Process.exit(worker, :kill)
        end
      end)

    try do
      receive do
        {^tag, result} ->
          result

        {:DOWN, ^monitor, :process, ^guardian, reason} ->
          # The guardian exits after terminating a worker at the deadline. A
          # late DOWN must keep timeout semantics if it beats receive's timeout.
          result =
            if System.monotonic_time(:millisecond) >= deadline, do: :timeout, else: :unavailable

          log_abnormal_stop("snapshot guardian", reason)
          result
      after
        remaining_ms(deadline) -> :timeout
      end
    after
      # Revocation drops future replies. A reply already delivered during the
      # timeout selection is removed only after revocation closes the race.
      :erlang.unalias(reply_alias)
      Process.demonitor(monitor, [:flush])

      receive do
        {^tag, _} -> :ok
      after
        0 -> :ok
      end
    end
  end

  defp remaining_ms(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  defp log_abnormal_stop(_operation, :normal), do: :ok

  defp log_abnormal_stop(operation, reason) do
    Logger.warning("Session diagnostic #{operation} stopped (#{caught_class(:exit, reason)})")
  end

  defp caught_class(:exit, {reason, {GenServer, :call, _}})
       when reason in [:noproc, :timeout, :normal, :shutdown],
       do: "exit/#{reason}"

  defp caught_class(:exit, reason) when reason in [:killed, :shutdown], do: "exit/#{reason}"
  defp caught_class(:exit, {:shutdown, _}), do: "exit/shutdown"
  defp caught_class(kind, _reason), do: kind

  defp compatible(conn) do
    version =
      case get_req_header(conn, "x-tightbeam-cli-version") do
        [value] -> value
        _ -> nil
      end

    case Tightbeam.CliCompatibility.check(version) do
      :ok -> :ok
      _ -> {:error, :incompatible_cli}
    end
  end

  defp authenticate(conn, deps) do
    expected = deps[:cli_token]

    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        cond do
          is_binary(expected) and byte_size(expected) > 0 and
            byte_size(token) == byte_size(expected) and
              Plug.Crypto.secure_compare(token, expected) ->
            :ok

          Tightbeam.Org.active_session_key_by_cli_token(deps[:db] || Tightbeam.DB, token) ->
            :ok

          true ->
            {:error, :unauthorized}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp reply(conn, status, value) do
    bytes = JSON.encode!(value)

    {status, bytes} =
      if byte_size(bytes) <= @max_response,
        do: {status, bytes},
        else: {503, ~s({"error":{"code":"diagnostic_response_limit"}})}

    conn |> put_resp_content_type("application/json") |> send_resp(status, bytes)
  end

  def snapshot(key, deps) do
    registry = deps[:lane_registry] || Tightbeam.LaneRegistry

    lane =
      case Process.whereis(registry) do
        nil ->
          nil

        _ ->
          case Registry.lookup(registry, key) do
            [{pid, _}] -> pid
            _ -> nil
          end
      end

    recorded = lane_record(lane)

    %{
      schemaVersion: 1,
      sessionKey: key,
      sampledAtMs: System.system_time(:millisecond),
      db: process_metadata(deps[:db] || Tightbeam.DB),
      lane: %{process: process_metadata(lane), recorded: recorded},
      applicationDraining: Tightbeam.Application.draining?(),
      operationPhase: "unavailable_not_recorded",
      currentSql: "unavailable_not_recorded",
      dbCaller: "unavailable_not_recorded",
      ledgerCounts: "unavailable_without_db_query",
      reservationGate:
        Map.get(recorded, :reservationPresent, "unavailable_without_lane_snapshot"),
      parkGate: park_gate(recorded),
      claimError: "unavailable_not_recorded",
      scanAttemptAt: "unavailable_not_recorded"
    }
  end

  # What the lane itself recorded at its last start attempt; this endpoint
  # never queries the database. "fenced" means a park fence stood then, so a
  # queued turn waits for it rather than being stuck.
  defp park_gate(%{status: "available", held: %{} = held}) do
    %{
      status: "fenced",
      incidentId: held.incident_id,
      failureClass: held.failure_class,
      since: held.since,
      release: held.release
    }
  end

  defp park_gate(%{status: "available"}), do: %{status: "not_fenced_at_last_start_attempt"}
  defp park_gate(_), do: "unavailable_without_lane_snapshot"

  defp lane_record(nil), do: %{status: "absent"}

  defp lane_record(pid) do
    case GenServer.call(pid, :diagnostic_snapshot, @lane_timeout) do
      %{
        currentSeq: seq,
        taskPresent: present,
        taskAlive: alive,
        reservationPresent: reserved,
        settlementRechecking: rechecking,
        deferredDrain: deferred
      } = snapshot
      when (is_nil(seq) or is_integer(seq)) and is_boolean(present) and is_boolean(alive) and
             is_boolean(reserved) and is_boolean(rechecking) and is_boolean(deferred) ->
        %{
          status: "available",
          currentSeq: seq,
          taskPresent: present,
          taskAlive: alive,
          reservationPresent: reserved,
          settlementRechecking: rechecking,
          deferredDrain: deferred
        }
        |> then(fn record ->
          if is_map(snapshot[:held]), do: Map.put(record, :held, snapshot.held), else: record
        end)
        |> then(fn record ->
          if is_map(snapshot[:claimFailure]),
            do: Map.put(record, :claimFailure, snapshot.claimFailure),
            else: record
        end)

      _ ->
        %{status: "unavailable"}
    end
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :timeout] ->
      %{status: "unavailable_busy_or_exited"}

    :exit, reason ->
      Logger.warning("Session diagnostic lane snapshot failed (#{caught_class(:exit, reason)})")
      %{status: "unavailable_busy_or_exited"}
  end

  def process_metadata(name) when is_atom(name) and not is_nil(name),
    do: process_metadata(Process.whereis(name))

  def process_metadata(pid) when is_pid(pid) do
    case Process.info(pid, [:status, :current_function, :message_queue_len]) do
      nil ->
        %{exists: false}

      info ->
        {module, function, arity} = info[:current_function]

        %{
          exists: true,
          status: Atom.to_string(info[:status]),
          queueLength: info[:message_queue_len],
          currentFunction: %{
            module: Atom.to_string(module),
            function: Atom.to_string(function),
            arity: arity
          }
        }
    end
  end

  def process_metadata(_), do: %{exists: false}
end
