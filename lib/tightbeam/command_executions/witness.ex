defmodule Tightbeam.CommandExecutions.Witness do
  @moduledoc """
  Supervised command runs for `tightbeam run --witness`.

  The caller's request and the supervisor's measurements are kept apart. The
  request is the argv digest, the caller's directory label, the accounting
  assignment, an explicit step bind and the placement the gateway selected.
  Measurements arrive only as frames on the launch channel the gateway itself
  opened: the installed supervisor's stdout, locally through a port and on a
  satellite through the SSH pipe. Raw arguments and output never enter a
  record. A file the agent's account could write is never used to recover a
  terminal result, so a lost channel leaves the execution unknown.

  One execution is one occurrence. Retrying the same key with the same request
  returns it without relaunching, whatever its state.
  """

  alias Tightbeam.{DB, Id, Wakes}
  alias Tightbeam.DB.Txn

  @typedoc "Called with `(txn, {:runner, execution_id})` when a receipt changes."
  @type on_change :: (Txn.t(), {:runner, String.t()} -> :ok) | nil

  @argv_encoding "tightbeam-argv-v1"
  @operation "run-witness"

  @columns """
  executionId, idempotencyKey, holderSessionKey, assignmentId, turnSeq, host, cwd,
  commandSha256, state, osPid, processGroupId, preparedAt, startedAt, finishedAt,
  exitCode, signal, stdoutBytes, stdoutSha256, stderrBytes, stderrSha256, lastError,
  witnessRequest, witnessMeasurement
  """

  @doc "The canonical argv digest. Arguments are raw bytes; empty ones count."
  @spec argv_sha256([binary()]) :: String.t()
  def argv_sha256(argv) when is_list(argv) do
    encoded =
      Enum.reduce(argv, [@argv_encoding, 0, <<length(argv)::unsigned-big-64>>], fn arg, acc ->
        [acc, <<byte_size(arg)::unsigned-big-64>>, arg]
      end)

    :crypto.hash(:sha256, encoded) |> Base.encode16(case: :lower)
  end

  @doc """
  Dispatch handler for `run-witness` and `run-witness-receipt`.

  This module sits below the session, placement and reader layers, so the
  gateway supplies them:

    * `:session` — `fn session_key -> session | nil end`
    * `:placement` — `fn session -> {:ok, placement} | {:error, error} end`, where
      placement has `"kind"`, `"host"`, `"channel"` and the launch `"command"`
    * `:assignment_visible?` — `fn txn, assignment_id, call -> boolean end`
    * `:launcher` — `fn db, launch -> :ok end`
  """
  @spec handle(DB.server(), String.t(), map(), map()) :: map()
  def handle(db, "run-witness", call, deps) do
    case request(db, call, deps) do
      {:ok, receipt, nil} ->
        Map.put(receipt, "replayed", true)

      {:ok, receipt, launch} ->
        :ok = deps.launcher.(db, launch)
        Map.put(receipt, "replayed", false)

      {:error, error} ->
        error
    end
  end

  def handle(db, "run-witness-receipt", call, deps) do
    case read(db, call, deps) do
      {:ok, receipt} -> receipt
      {:error, error} -> error
    end
  end

  @doc """
  Admit a run request. Returns the existing or newly prepared execution and,
  for a new one, the launch the caller must start after commit.
  """
  @spec request(DB.server(), map(), map()) ::
          {:ok, map(), nil | map()} | {:error, map()}
  def request(db, call, deps) do
    params = Map.get(call, :params, %{})

    with {:ok, session_key} <- caller(call),
         {:ok, argv} <- decode_argv(params[:argv]),
         {:ok, cwd} <- label(params[:cwd], "cwd"),
         {:ok, key} <- key(params[:idempotency_key]),
         {:ok, rendezvous} <- label(params[:rendezvous], "rendezvous"),
         {:ok, assignment} <- optional_label(params[:assignment_id], "assignmentId"),
         {:ok, step} <- optional_label(params[:step_id], "stepId") do
      stored_key = "#{@operation}:#{session_key}:#{key}"

      # A retry is the same request when the caller asked for the same thing.
      # It is compared before anything that can change after launch (open
      # assignments, plan steps, placement), so an identical retry returns its
      # execution whatever those have done since.
      fingerprint = sha256(JSON.encode!([argv_sha256(argv), cwd, assignment, step]))

      {:ok, prior} = DB.transaction(db, &prior_in_txn(&1, stored_key, fingerprint))

      case prior do
        {:existing, row} ->
          {:ok, receipt(row), nil}

        {:error, _} = error ->
          error

        :none ->
          admit(db, deps, %{
            session_key: session_key,
            stored_key: stored_key,
            fingerprint: fingerprint,
            argv: argv,
            cwd: cwd,
            rendezvous: rendezvous,
            assignment: assignment,
            step: step
          })
      end
    end
  end

  # A new execution: the current session, placement, accounting and step are
  # validated now and bound to it.
  defp admit(db, deps, request) do
    with {:ok, session} <- session(deps, request.session_key),
         {:ok, placement} <- deps.placement.(session) do
      case DB.transaction(db, fn txn ->
             case prior_in_txn(txn, request.stored_key, request.fingerprint) do
               :none -> admit_in_txn(txn, request, placement)
               prior -> prior
             end
           end) do
        {:ok, {:existing, row}} ->
          {:ok, receipt(row), nil}

        {:ok, {:new, row}} ->
          launch = %{
            execution_id: row.execution_id,
            command: placement["command"],
            env: Map.get(placement, "env", %{}),
            manifest: %{
              "executionId" => row.execution_id,
              "argv" => Enum.map(request.argv, &Base.encode64/1),
              "argvSha256" => row.request["argv"]["sha256"],
              "rendezvous" => request.rendezvous,
              "host" => placement["host"]
            }
          }

          {:ok, receipt(row), launch}

        {:ok, {:error, _} = error} ->
          error

        {:error, error} ->
          raise error
      end
    end
  end

  defp prior_in_txn(txn, stored_key, fingerprint) do
    case Txn.q(
           txn,
           "SELECT #{@columns} FROM command_executions WHERE idempotencyKey = ?1",
           [stored_key]
         ) do
      [row] ->
        row = decode(row)

        if row.request["requestSha256"] == fingerprint,
          do: {:existing, row},
          else: error("idempotency_conflict", "idempotency key conflicts with a prior request")

      [] ->
        :none
    end
  end

  defp admit_in_txn(txn, request, placement) do
    with {:ok, assignment_id} <- accounting(txn, request.session_key, request.assignment),
         :ok <- step_bound(txn, assignment_id, request.step) do
      witness_request = %{
        "v" => 1,
        "argv" => %{
          "encoding" => @argv_encoding,
          "count" => length(request.argv),
          "sha256" => argv_sha256(request.argv)
        },
        "cwd" => request.cwd,
        "stepId" => request.step,
        "placement" => Map.take(placement, ["kind", "host"]),
        "channel" => placement["channel"],
        "requestSha256" => request.fingerprint,
        # Which running gateway owns the launch channel; boot reconciliation
        # leaves a live channel of this same gateway alone.
        "launchOwner" => launch_owner()
      }

      id = Id.ulid()
      root = Path.join(["/", ".tightbeam-witness-keeps-no-receipt-files", id])
      now = now()

      # The legacy receipt-path columns are NOT NULL. Witness runs keep no
      # receipt files, so these name paths that are never created; the
      # file-receipt reconciler skips rows that carry a witness request.
      Txn.q(
        txn,
        """
        INSERT INTO command_executions
          (executionId, idempotencyKey, holderSessionKey, assignmentId, turnIntent,
           turnSeq, host, cwd, commandJson, commandSha256, cause, principal,
           preparedPath, claimPath, launcherIdentityPath, startedPath, stdoutPath,
           stderrPath, notStartedPath, terminalPath, state, preparedAt, witnessRequest)
        VALUES
          (?1, ?2, ?3, ?4, 'run-witness', NULL, ?5, ?6, ?7, ?8, 'run-witness', ?9,
           ?10, ?10, ?10, ?10, ?10, ?10, ?10, ?10, 'prepared', ?11, ?12)
        """,
        [
          id,
          request.stored_key,
          request.session_key,
          assignment_id,
          witness_request["placement"]["host"],
          witness_request["cwd"],
          # Never the raw argv: only its encoding, count and digest.
          JSON.encode!(witness_request["argv"]),
          witness_request["argv"]["sha256"],
          "session:" <> request.session_key,
          root,
          now,
          JSON.encode!(witness_request)
        ]
      )

      [row] =
        Txn.q(txn, "SELECT #{@columns} FROM command_executions WHERE executionId = ?1", [id])

      {:new, decode(row)}
    end
  end

  @doc """
  The identity of this running gateway for the launch channels it owns. It
  is new for every gateway start and the same for the life of one.
  """
  @spec launch_owner() :: String.t()
  def launch_owner do
    case :persistent_term.get({__MODULE__, :launch_owner}, nil) do
      nil ->
        owner = "gateway-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
        :persistent_term.put({__MODULE__, :launch_owner}, owner)
        owner

      owner ->
        owner
    end
  end

  @doc """
  Apply one supervisor frame from the launch channel. Frames after a terminal
  never replace it; a later `streams` frame only completes stream coverage.
  """
  @spec apply_frame(DB.server(), String.t(), map(), on_change()) :: :ok
  def apply_frame(db, execution_id, frame, on_change \\ nil) when is_map(frame) do
    {:ok, _} =
      receipt_transaction(db, on_change, fn txn ->
        with [row] <-
               Txn.q(
                 txn,
                 "SELECT #{@columns} FROM command_executions WHERE executionId = ?1",
                 [execution_id]
               ) do
          row = decode(row)
          apply_in_txn(txn, row, frame["frame"], frame)

          if frame["frame"] in ~w(not_started exit streams),
            do: changed(txn, on_change, execution_id)
        end
      end)

    :ok
  end

  defp apply_in_txn(txn, %{state: "prepared"} = row, "launcher", frame) do
    Txn.q(
      txn,
      "UPDATE command_executions SET osPid=?2, processGroupId=?3 WHERE executionId=?1",
      [row.execution_id, int(frame["osPid"]), int(frame["processGroupId"])]
    )
  end

  defp apply_in_txn(txn, %{state: "prepared"} = row, "not_started", frame) do
    Txn.q(
      txn,
      """
      UPDATE command_executions SET state='not_started', finishedAt=?2, lastError=?3
      WHERE executionId=?1
      """,
      [row.execution_id, now(), text(frame["error"]) || "supervisor reported no start"]
    )
  end

  defp apply_in_txn(txn, %{state: "prepared"} = row, "started", frame) do
    measurement = %{
      "v" => 1,
      "argv" => measured_argv(frame["argv"]),
      "cwd" => text(frame["cwd"]),
      "environment" => "caller",
      "streams" => nil,
      "workingTree" => %{"before" => observation(frame["workingTree"]), "after" => nil}
    }

    Txn.q(
      txn,
      """
      UPDATE command_executions
         SET state='started', osPid=?2, startedAt=?3, witnessMeasurement=?4
       WHERE executionId=?1
      """,
      [row.execution_id, int(frame["osPid"]), now(), JSON.encode!(measurement)]
    )
  end

  defp apply_in_txn(txn, %{state: "started"} = row, "exit", frame) do
    {exit_code, signal} = wait_result(frame)
    streams = streams(frame["streams"])

    if is_nil(exit_code) and is_nil(signal) do
      unknown_in_txn(txn, row, "supervisor reported an undecodable wait result")
    else
      measurement =
        (row.measurement || %{"v" => 1})
        |> Map.put("streams", streams)
        |> Map.update(
          "workingTree",
          %{"before" => nil, "after" => observation(frame["workingTree"])},
          &Map.put(&1, "after", observation(frame["workingTree"]))
        )

      Txn.q(
        txn,
        """
        UPDATE command_executions
           SET state='finished', finishedAt=?2, exitCode=?3, signal=?4,
               stdoutBytes=?5, stdoutSha256=?6, stderrBytes=?7, stderrSha256=?8,
               witnessMeasurement=?9
         WHERE executionId=?1
        """,
        [
          row.execution_id,
          now(),
          exit_code,
          signal,
          streams["stdout"]["bytes"],
          streams["stdout"]["sha256"],
          streams["stderr"]["bytes"],
          streams["stderr"]["sha256"],
          JSON.encode!(measurement)
        ]
      )
    end
  end

  # A stream that was still open at exit completes on the same record. A
  # completed stream never changes again.
  defp apply_in_txn(txn, %{state: "finished"} = row, "streams", frame) do
    previous = (row.measurement || %{})["streams"] || %{}
    incoming = streams(frame["streams"])

    merged =
      Map.new(~w(stdout stderr), fn name ->
        old = previous[name] || unknown_stream()
        new = incoming[name]
        {name, if(old["state"] == "partial" and new["state"] == "complete", do: new, else: old)}
      end)

    if merged != previous do
      measurement = Map.put(row.measurement, "streams", merged)

      Txn.q(
        txn,
        """
        UPDATE command_executions
           SET stdoutBytes=?2, stdoutSha256=?3, stderrBytes=?4, stderrSha256=?5,
               witnessMeasurement=?6
         WHERE executionId=?1
        """,
        [
          row.execution_id,
          merged["stdout"]["bytes"],
          merged["stdout"]["sha256"],
          merged["stderr"]["bytes"],
          merged["stderr"]["sha256"],
          JSON.encode!(measurement)
        ]
      )
    end
  end

  defp apply_in_txn(_txn, _row, _frame, _value), do: :ok

  @doc """
  The launch channel ended. Anything not yet terminal stays without a
  trustworthy terminal: `started_unknown`, never `finished`.
  """
  @spec channel_closed(DB.server(), String.t(), String.t(), on_change()) :: :ok
  def channel_closed(db, execution_id, reason, on_change \\ nil) do
    {:ok, _} =
      receipt_transaction(db, on_change, fn txn ->
        case Txn.q(
               txn,
               "SELECT #{@columns} FROM command_executions WHERE executionId = ?1",
               [execution_id]
             ) do
          [row] ->
            row = decode(row)

            cond do
              row.state in ~w(prepared started) ->
                unknown_in_txn(txn, row, reason)

              row.state == "finished" ->
                close_open_streams_in_txn(txn, row)

              true ->
                :ok
            end

            changed(txn, on_change, execution_id)

          [] ->
            :ok
        end
      end)

    :ok
  end

  @doc """
  The launch channel provably never started the supervisor (its task or its
  port could not start), so a prepared execution did not start.
  """
  @spec never_launched(DB.server(), String.t(), String.t(), on_change()) :: :ok
  def never_launched(db, execution_id, reason, on_change \\ nil) do
    {:ok, _} =
      receipt_transaction(db, on_change, fn txn ->
        Txn.q(
          txn,
          """
          UPDATE command_executions SET state='not_started', finishedAt=?2, lastError=?3
           WHERE executionId=?1 AND state='prepared'
          """,
          [execution_id, now(), reason]
        )

        changed(txn, on_change, execution_id)
      end)

    :ok
  end

  # `on_change`, when given, receives `(txn, {:runner, execution_id})` in the
  # transaction that changes a receipt's terminal state or stream coverage, so a
  # higher layer can re-read what depends on it. It must return `:ok`. With a
  # callback the write also carries the row-commit follow-up, so a rule notice
  # the callback's writes record is delivered.
  defp changed(_txn, nil, _execution_id), do: :ok
  defp changed(txn, on_change, execution_id), do: :ok = on_change.(txn, {:runner, execution_id})

  defp receipt_transaction(db, nil, write), do: DB.transaction(db, write)

  defp receipt_transaction(db, _on_change, write) do
    DB.transaction_then(
      db,
      write,
      fn txn, result ->
        Wakes.row_commit_in_txn(txn, [])
        result
      end,
      data_kind: "row-commit-effects"
    )
  end

  # A partial stream whose channel closed can no longer complete.
  defp close_open_streams_in_txn(txn, row) do
    streams = (row.measurement || %{})["streams"] || %{}

    closed =
      Map.new(streams, fn
        {name, %{"state" => "partial"} = stream} -> {name, Map.put(stream, "state", "unknown")}
        other -> other
      end)

    if closed != streams do
      Txn.q(
        txn,
        "UPDATE command_executions SET witnessMeasurement=?2 WHERE executionId=?1",
        [row.execution_id, JSON.encode!(Map.put(row.measurement, "streams", closed))]
      )
    end
  end

  defp unknown_in_txn(txn, row, reason) do
    Txn.q(
      txn,
      "UPDATE command_executions SET state='started_unknown', lastError=?2 WHERE executionId=?1",
      [row.execution_id, reason]
    )
  end

  @doc """
  Boot: a witness launch channel cannot survive a gateway restart, so every
  unresolved witness row an earlier gateway launched becomes unknown. A
  channel this same gateway still owns (for example across a coordinator
  restart) is left to finish. Nothing is relaunched.
  """
  @spec reconcile(DB.server(), on_change()) :: :ok
  def reconcile(db, on_change \\ nil) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT executionId FROM command_executions
         WHERE witnessRequest IS NOT NULL
           AND json_extract(witnessRequest, '$.launchOwner') IS NOT ?1
           AND (state IN ('prepared','started')
                OR (state = 'finished'
                    AND json_extract(witnessMeasurement, '$.streams.stdout.state') = 'partial')
                OR (state = 'finished'
                    AND json_extract(witnessMeasurement, '$.streams.stderr.state') = 'partial'))
        """,
        [launch_owner()]
      )

    Enum.each(rows, fn [id] ->
      channel_closed(
        db,
        id,
        "launch channel ended with the gateway before a terminal result",
        on_change
      )
    end)
  end

  @doc """
  Typed lookup by execution ID inside a transaction, unscoped. The plan
  matcher evaluates with it; readers apply their own access first. Returns
  nil for an unknown or non-witnessed execution.
  """
  @spec get_in_txn(Txn.t(), String.t()) :: map() | nil
  def get_in_txn(%Txn{} = txn, execution_id) when is_binary(execution_id) do
    case Txn.q(
           txn,
           "SELECT #{@columns} FROM command_executions WHERE executionId = ?1 AND witnessRequest IS NOT NULL",
           [execution_id]
         ) do
      [row] -> row |> decode() |> receipt()
      [] -> nil
    end
  end

  @doc """
  Scoped read: a session-only receipt is visible to its holder session; an
  assigned receipt to whoever can read that assignment.
  """
  @spec observation_in_txn(Txn.t(), String.t(), map(), map()) :: map() | nil
  def observation_in_txn(%Txn{} = txn, execution_id, call, deps) do
    with %{} = receipt <- get_in_txn(txn, execution_id),
         true <- visible?(txn, receipt, call, deps) do
      receipt
    else
      _ -> nil
    end
  end

  defp visible?(_txn, %{"assignmentId" => nil, "holderSessionKey" => holder}, call, _deps),
    do: Map.get(call, :principal) == {:session, holder}

  defp visible?(txn, %{"assignmentId" => assignment}, call, deps),
    do: deps.assignment_visible?.(txn, assignment, call) == true

  @doc "Read one receipt for the `run --witness --receipt` readback."
  @spec read(DB.server(), map(), map()) :: {:ok, map()} | {:error, map()}
  def read(db, call, deps) do
    with {:ok, id} <- label(Map.get(call, :params, %{})[:execution_id], "executionId") do
      case DB.read_transaction!(db, &observation_in_txn(&1, id, call, deps)) do
        nil -> error("not_found", "no visible witnessed execution #{id}")
        receipt -> {:ok, receipt}
      end
    end
  end

  defp receipt(row) do
    measurement = row.measurement || %{}

    %{
      "schemaVersion" => 1,
      "executionId" => row.execution_id,
      "assignmentId" => row.assignment_id,
      "holderSessionKey" => row.holder_session_key,
      "stepId" => row.request["stepId"],
      "state" => row.state,
      "request" => Map.take(row.request, ~w(argv cwd placement channel requestSha256)),
      "measured" => %{
        "argv" => measurement["argv"],
        "cwd" => measurement["cwd"],
        "environment" => measurement["environment"],
        "osPid" => row.os_pid,
        "processGroupId" => row.process_group_id,
        "exitCode" => row.exit_code,
        "signal" => row.signal,
        "streams" => measurement["streams"],
        "workingTree" => working_tree(measurement["workingTree"])
      },
      "preparedAt" => row.prepared_at,
      "startedAt" => row.started_at,
      "finishedAt" => row.finished_at,
      "reason" => row.last_error
    }
  end

  defp caller(%{principal: {:session, key}}) when is_binary(key), do: {:ok, key}

  defp caller(_call),
    do: error("invalid_caller", "run --witness runs only for the calling session")

  defp session(deps, key) do
    case deps.session.(key) do
      nil -> error("unknown_session", "session #{key} is not registered")
      session -> {:ok, session}
    end
  end

  # An explicit assignment must be held by the caller. Otherwise exactly one
  # open held assignment supplies accounting; with none or several the run
  # belongs to the holder session alone.
  defp accounting(txn, session_key, nil) do
    case Txn.q(
           txn,
           "SELECT id FROM assignments WHERE holderKey=?1 AND state='open' ORDER BY openedAt LIMIT 2",
           [session_key]
         ) do
      [[id]] -> {:ok, id}
      _ -> {:ok, nil}
    end
  end

  defp accounting(txn, session_key, id) when is_binary(id) do
    case Txn.q(txn, "SELECT holderKey, state FROM assignments WHERE id=?1", [id]) do
      [[^session_key, "open"]] -> {:ok, id}
      [[^session_key, _]] -> error("assignment_closed", "assignment #{id} is not open")
      [_] -> error("not_holder", "assignment #{id} is not held by the calling session")
      [] -> error("unknown_assignment", "unknown assignment #{id}")
    end
  end

  # A step binds only when requested, and only to a step on the plan of the
  # accounting assignment's work item.
  defp step_bound(_txn, _assignment, nil), do: :ok

  defp step_bound(_txn, nil, step),
    do: error("unresolved_step", "step #{step} needs an assignment on that work item")

  defp step_bound(txn, assignment, step) do
    case Txn.q(
           txn,
           """
           SELECT 1 FROM assignments a
             JOIN work_item_plans p ON p.workItemId = a.workItemId,
                  json_each(p.document, '$.steps') s
            WHERE a.id = ?1 AND json_extract(s.value, '$.id') = ?2
           """,
           [assignment, step]
         ) do
      [_ | _] ->
        :ok

      [] ->
        error("unresolved_step", "step #{step} is not on the plan of #{assignment}'s work item")
    end
  end

  defp decode_argv([_ | _] = encoded) do
    decoded = Enum.map(encoded, &(is_binary(&1) && Base.decode64(&1)))

    if Enum.all?(decoded, &match?({:ok, _}, &1)) do
      argv = Enum.map(decoded, fn {:ok, arg} -> arg end)

      if hd(argv) != "" and Enum.all?(argv, &(not String.contains?(&1, <<0>>))),
        do: {:ok, argv},
        else: error("invalid_params", "argv needs a program name and no NUL bytes")
    else
      error("invalid_params", "argv elements must be base64 strings")
    end
  end

  defp decode_argv(_), do: error("invalid_params", "argv must be a non-empty list")

  defp key(value) do
    if Tightbeam.Idempotency.valid_key?(value),
      do: {:ok, value},
      else: error("invalid_params", "idempotencyKey must be 1-200 characters")
  end

  defp label(value, _name) when is_binary(value) and value != "", do: {:ok, value}
  defp label(_value, name), do: error("invalid_params", "#{name} must be a non-empty string")

  defp optional_label(nil, _name), do: {:ok, nil}
  defp optional_label(value, name), do: label(value, name)

  defp measured_argv(%{"count" => count, "sha256" => sha})
       when is_integer(count) and is_binary(sha),
       do: %{"encoding" => @argv_encoding, "count" => count, "sha256" => sha}

  defp measured_argv(_), do: nil

  # The supervisor's own report of one working-tree observation. An absent or
  # malformed report stays absent rather than being filled in.
  defp observation(%{"state" => state} = observation) when is_binary(state), do: observation
  defp observation(_), do: nil

  # Two observations around the run, never a snapshot of what it read. The
  # repository and commit are those seen before the command started.
  defp working_tree(%{"before" => earlier, "after" => later}) do
    seen = earlier || %{}

    %{
      "repo" => seen["repo"],
      "commit" => seen["commit"],
      "before" => earlier,
      "after" => later,
      "coverage" => seen["coverage"]
    }
  end

  defp working_tree(_), do: nil

  defp wait_result(%{"exitCode" => code, "signal" => nil}) when is_integer(code), do: {code, nil}
  defp wait_result(%{"exitCode" => nil, "signal" => sig}) when is_integer(sig), do: {nil, sig}
  defp wait_result(_), do: {nil, nil}

  defp streams(value) when is_map(value),
    do: Map.new(~w(stdout stderr), &{&1, stream(value[&1])})

  defp streams(_), do: %{"stdout" => unknown_stream(), "stderr" => unknown_stream()}

  defp stream(%{"state" => "complete", "bytes" => bytes, "sha256" => sha})
       when is_integer(bytes) and bytes >= 0 and is_binary(sha),
       do: %{"state" => "complete", "bytes" => bytes, "sha256" => sha}

  defp stream(%{"state" => "partial", "bytes" => bytes}) when is_integer(bytes) and bytes >= 0,
    do: %{"state" => "partial", "bytes" => bytes, "sha256" => nil}

  defp stream(_), do: unknown_stream()

  defp unknown_stream, do: %{"state" => "unknown", "bytes" => nil, "sha256" => nil}

  defp decode([
         execution_id,
         idempotency_key,
         holder_session_key,
         assignment_id,
         turn_seq,
         host,
         cwd,
         command_sha256,
         state,
         os_pid,
         process_group_id,
         prepared_at,
         started_at,
         finished_at,
         exit_code,
         signal,
         stdout_bytes,
         stdout_sha256,
         stderr_bytes,
         stderr_sha256,
         last_error,
         request,
         measurement
       ]) do
    %{
      execution_id: execution_id,
      idempotency_key: idempotency_key,
      holder_session_key: holder_session_key,
      assignment_id: assignment_id,
      turn_seq: turn_seq,
      host: host,
      cwd: cwd,
      command_sha256: command_sha256,
      state: state,
      os_pid: os_pid,
      process_group_id: process_group_id,
      prepared_at: prepared_at,
      started_at: started_at,
      finished_at: finished_at,
      exit_code: exit_code,
      signal: signal,
      stdout_bytes: stdout_bytes,
      stdout_sha256: stdout_sha256,
      stderr_bytes: stderr_bytes,
      stderr_sha256: stderr_sha256,
      last_error: last_error,
      request: request && JSON.decode!(request),
      measurement: measurement && JSON.decode!(measurement)
    }
  end

  defp int(value) when is_integer(value), do: value
  defp int(_), do: nil
  defp text(value) when is_binary(value), do: value
  defp text(_), do: nil
  defp error(code, message), do: {:error, %{code: code, message: message}}
  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  defp now, do: System.system_time(:millisecond)
end
