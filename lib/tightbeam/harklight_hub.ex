defmodule Tightbeam.HarklightHub do
  @moduledoc false

  # One Harklight stream per account, for the whole gateway.
  #
  # The account's Agent follows every conversation of its identity on one
  # connection (`listen --follow --all-sessions`). Each row is applied to the
  # conversation it belongs to through the capture path a conversation's own
  # listener uses, so nothing downstream of capture changes. A row of a
  # conversation this gateway does not follow is passed over.
  #
  # The position belongs to the account: the Server numbers one sequence per
  # identity, and a conversation's feed is a filter of it. The first start
  # continues from the lowest position any of the account's conversations had
  # saved; capture skips what a conversation already applied. A position the
  # Server no longer serves is recovered with the Agent's all-sessions pending
  # read (Agent 0.2.19), whose token and position are stored before any row is
  # asked for.
  #
  # Rows are applied at least once and captured once: a row that cannot be
  # applied yet stops the stream, which continues from the saved position.

  use GenServer
  require Logger

  alias Tightbeam.{
    DB,
    FeatureFlags,
    HarklightAccounts,
    HarklightAgent,
    HarklightChild,
    HarklightFailures,
    HarklightWakes
  }

  @ddl """
  CREATE TABLE IF NOT EXISTS harklight_account_feeds (
    account TEXT PRIMARY KEY,
    rev INTEGER,
    recoveryRev INTEGER,
    recoveryToken TEXT,
    CHECK ((recoveryRev IS NULL) = (recoveryToken IS NULL))
  );
  """

  @retry_delays [250, 1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 64_000, 128_000, 300_000]

  # A row waits for these and is tried again; any other refusal is the row's.
  @later ~w(capture_unavailable harklight_send_pending harklight_message_lookup_failed)

  # The account a conversation's sends went out on; '' is the default.
  @account_sql """
  COALESCE((SELECT json_extract(o.payload,'$.account') FROM harklight_send_operations o
    WHERE o.handle=h.handle AND o.state='bound' ORDER BY o.createdAt LIMIT 1),'')
  """

  def enabled?, do: FeatureFlags.read(:harklight_shared_feed) == true

  def ensure_schema(db), do: if(enabled?(), do: DB.execute(db, @ddl), else: :ok)

  @doc "The key an account's stream is kept under; the default account is ''."
  def key(account), do: account || ""

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Answers a manual retry: the stream is up, or it is tried again now instead of
  at its next retry.
  """
  def retry(hub) do
    GenServer.call(hub, :retry, 2_000)
  catch
    :exit, _ -> :in_progress
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      db: Keyword.fetch!(opts, :db),
      account: Keyword.get(opts, :account),
      child_opts: Keyword.get(opts, :child_opts, []),
      retry_delays: Keyword.get(opts, :retry_delays, @retry_delays),
      attempt: 0,
      timer: nil,
      port: nil,
      buffer: "",
      expired: false,
      diagnostics: [],
      executable: nil,
      env: []
    }

    send(self(), :open)
    {:ok, state}
  end

  @impl true
  def handle_call(:retry, _from, %{port: nil} = state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    send(self(), :open)
    {:reply, :in_progress, %{state | timer: nil, attempt: 0}}
  end

  def handle_call(:retry, _from, state), do: {:reply, {:listening, %{}}, state}

  @impl true
  def handle_info(:open, %{port: nil} = state) do
    state = %{state | timer: nil}

    with {:ok, env} <- HarklightAccounts.agent_env(state.account),
         executable when is_binary(executable) <- HarklightAgent.find_executable(),
         state = %{state | env: env, executable: executable},
         :ok <- finish_conversation_opens(state),
         {:ok, rev} <- position(state) do
      follow(state, rev)
    else
      nil -> {:noreply, later(state, "cli_missing")}
      {:error, reason} -> {:noreply, later(state, reason)}
    end
  end

  def handle_info(:open, state), do: {:noreply, state}

  def handle_info({port, {:data, bytes}}, %{port: port} = state) do
    {lines, rest} = complete_lines(state.buffer <> bytes)

    case apply_lines(%{state | buffer: rest}, lines) do
      {:ok, state} -> {:noreply, state}
      {:error, reason, state} -> {:noreply, state |> close() |> later(reason)}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    state = %{state | port: nil, buffer: ""}

    cond do
      state.expired ->
        send(self(), :open)
        {:noreply, forget_position(%{state | expired: false})}

      true ->
        reason =
          HarklightFailures.classify_agent_output({:listen_exit, status, state.diagnostics})

        {:noreply, later(state, reason)}
    end
  end

  def handle_info({:EXIT, _from, _reason}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close(state)
    :ok
  end

  # ---- position

  defp position(state) do
    key = key(state.account)

    case DB.query(
           state.db,
           "SELECT rev,recoveryRev,recoveryToken FROM harklight_account_feeds WHERE account=?1",
           [key]
         ) do
      {:ok, [[_, rev, token]]} when is_binary(token) ->
        recover(state, rev, token)

      {:ok, [[rev, nil, nil]]} when is_integer(rev) ->
        {:ok, rev}

      # Its saved position expired.
      {:ok, [[nil, nil, nil]]} ->
        recover(state)

      {:ok, []} ->
        case DB.query(
               state.db,
               """
               SELECT min(c.rev) FROM harklight_feed_checkpoints c
               JOIN harklight_wake_handles h ON h.handle=c.handle
               WHERE h.state IN ('active','unavailable') AND #{@account_sql}=?1
               """,
               [key]
             ) do
          {:ok, [[rev]]} when is_integer(rev) ->
            with :ok <- save(state, rev), do: {:ok, rev}

          {:ok, _} ->
            recover(state)

          {:error, reason} ->
            db_error("shared feed position read", reason)
        end

      {:error, reason} ->
        db_error("shared feed position read", reason)
    end
  end

  defp save(state, rev) do
    case DB.query(
           state.db,
           """
           INSERT INTO harklight_account_feeds(account,rev) VALUES(?1,?2)
           ON CONFLICT(account) DO UPDATE SET rev=excluded.rev,recoveryRev=NULL,recoveryToken=NULL
           """,
           [key(state.account), rev]
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> db_error("shared feed position write", reason)
    end
  end

  # The Server no longer serves the saved position, so the next open recovers.
  defp forget_position(state) do
    case DB.query(
           state.db,
           "UPDATE harklight_account_feeds SET rev=NULL WHERE account=?1 AND recoveryToken IS NULL",
           [key(state.account)]
         ) do
      {:ok, _} ->
        state

      {:error, reason} ->
        HarklightFailures.log_db_failure("shared feed position write", reason)
        state
    end
  end

  defp db_error(step, reason) do
    HarklightFailures.log_db_failure(step, reason)
    {:error, "capture_unavailable"}
  end

  # ---- recovery

  # Everything waiting for the identity, at one fixed position. The token and
  # position are stored first, so an interrupted recovery asks for the same
  # rows again.
  defp recover(state) do
    case run(state, ["read", "--all-sessions", "--pending", "--prepare"]) do
      {output, 0} ->
        case records(output) do
          [%{"kind" => "baseline_prepared", "rev" => rev, "token" => token, "answers" => "all"}]
          when is_integer(rev) and rev >= 0 and is_binary(token) and token != "" ->
            case DB.query(
                   state.db,
                   """
                   INSERT INTO harklight_account_feeds(account,recoveryRev,recoveryToken)
                   VALUES(?1,?2,?3)
                   ON CONFLICT(account) DO UPDATE
                     SET recoveryRev=excluded.recoveryRev,recoveryToken=excluded.recoveryToken
                   """,
                   [key(state.account), rev, token]
                 ) do
              {:ok, _} -> recover(state, rev, token)
              {:error, reason} -> db_error("shared feed recovery write", reason)
            end

          _ ->
            {:error, "shared_feed_recovery_unavailable"}
        end

      {output, status} ->
        {:error, recovery_failure(output, status)}
    end
  end

  defp recover(state, rev, token) do
    case run(state, ["read", "--all-sessions", "--pending", "--resume", token]) do
      {output, 0} ->
        with {:ok, rows} <- baseline_rows(records(output), rev),
             :ok <- apply_rows(state, Enum.sort_by(rows, & &1["rev"]), :recovered),
             :ok <- save(state, rev) do
          {:ok, rev}
        end

      {output, status} ->
        if Enum.any?(records(output), &match?(%{"kind" => "token_invalid"}, &1)) do
          # The attempt is gone; a new one serves what is still waiting.
          case DB.query(
                 state.db,
                 "UPDATE harklight_account_feeds SET recoveryRev=NULL,recoveryToken=NULL WHERE account=?1",
                 [key(state.account)]
               ) do
            {:ok, _} -> recover(state)
            {:error, reason} -> db_error("shared feed recovery write", reason)
          end
        else
          {:error, recovery_failure(output, status)}
        end
    end
  end

  # A conversation's own pending read that was under way when its account moved
  # to the shared stream is finished first: the Server does not offer rows it
  # served to one attempt to another.
  defp finish_conversation_opens(state) do
    if FeatureFlags.read(:harklight_pending_open_enabled) do
      case DB.query(
             state.db,
             """
             SELECT o.handle,o.rev,o.token FROM harklight_pending_opens o
             JOIN harklight_wake_handles h ON h.handle=o.handle
             WHERE o.token IS NOT NULL AND o.stopped=0 AND #{@account_sql}=?1
             ORDER BY o.handle
             """,
             [key(state.account)]
           ) do
        {:ok, opens} ->
          Enum.reduce_while(opens, :ok, fn [handle, rev, token], :ok ->
            case finish_conversation_open(state, handle, rev, token) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end
          end)

        {:error, reason} ->
          db_error("shared feed pending-open read", reason)
      end
    else
      :ok
    end
  end

  defp finish_conversation_open(state, handle, rev, token) do
    case run(state, HarklightAgent.read_args(handle, {:resume, token})) do
      {output, 0} ->
        with {:ok, rows} <- baseline_rows(records(output), rev) do
          rows = Enum.sort_by(rows, & &1["rev"])

          case HarklightWakes.capture_shared(state.db, handle, rev, rows, {:pending, token}) do
            :ok -> :ok
            {:error, reason} when reason in @later -> {:error, reason}
            {:error, reason} -> passed_over(handle, reason)
          end
        end

      {output, status} ->
        if Enum.any?(records(output), &match?(%{"kind" => "token_invalid"}, &1)),
          do: HarklightWakes.drop_pending_open(state.db, handle, token),
          else: {:error, recovery_failure(output, status)}
    end
  end

  defp baseline_rows([%{"kind" => "baseline", "rev" => rev} | rest], rev) do
    case List.pop_at(rest, -1) do
      {%{"kind" => "baseline_complete", "rev" => ^rev}, rows} ->
        if :damaged in rows, do: {:error, "invalid_listener_line"}, else: {:ok, rows}

      _ ->
        {:error, "invalid_listener_line"}
    end
  end

  defp baseline_rows(_records, _rev), do: {:error, "invalid_listener_line"}

  defp records(output) do
    for line <- String.split(output, "\n"), line =~ ~r/[{}]/ do
      case JSON.decode(line) do
        {:ok, %{"kind" => _} = record} -> record
        _ -> :damaged
      end
    end
  end

  # An Agent before 0.2.19 refuses the all-sessions pending read on its command
  # line (0.2.17 asks for `--session <UUID>`); a Server without the route
  # answers unsupported.
  defp recovery_failure(output, status) do
    if status == 5 or (status == 2 and output =~ "--session <UUID>") or
         HarklightFailures.classify_agent_output({:pending_options_refused, status, output}),
       do: "shared_feed_recovery_unavailable",
       else: "listener_stopped"
  end

  defp run(state, args) do
    opts = Keyword.put(state.child_opts, :env, state.env)

    case HarklightChild.open({:account, key(state.account), :read}, state.executable, args, opts) do
      {:ok, port, initial} -> HarklightChild.collect(port, initial)
      {:error, _} -> {"", 1}
    end
  end

  # ---- the stream

  defp follow(state, rev) do
    args =
      ["listen", "--follow", "--all-sessions", "--after", to_string(rev)] ++
        ["--on-expired", "exit"]

    opts = Keyword.put(state.child_opts, :env, state.env)

    case HarklightChild.open({:account, key(state.account)}, state.executable, args, opts) do
      {:ok, port, initial} ->
        true = Port.command(port, "continue\n")
        state = %{state | port: port, buffer: "", expired: false, diagnostics: []}
        handle_info({port, {:data, initial}}, state)

      {:error, _} ->
        {:noreply, later(state, "listener_failed")}
    end
  end

  defp complete_lines(bytes) do
    case String.split(bytes, "\n") do
      [rest] -> {[], rest}
      parts -> {Enum.drop(parts, -1), List.last(parts)}
    end
  end

  defp apply_lines(state, []), do: {:ok, state}

  defp apply_lines(state, [line | rest]) do
    case apply_line(state, line) do
      {:ok, state} -> apply_lines(state, rest)
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp apply_line(state, line) do
    case JSON.decode(line) do
      {:ok, %{"kind" => "caught_up", "rev" => rev}} when is_integer(rev) and rev >= 0 ->
        with :ok <- save(state, rev), do: {:ok, %{state | attempt: 0}}

      {:ok, %{"kind" => "cursor_expired"}} ->
        {:ok, %{state | expired: true}}

      {:ok, %{"kind" => "focus"}} ->
        {:ok, state}

      {:ok, %{"kind" => kind, "rev" => rev, "data" => data} = row}
      when kind in ["message", "entry", "advisory"] and is_integer(rev) and rev > 0 and
             is_map(data) ->
        with :ok <- apply_rows(state, [row], :live),
             :ok <- save(state, rev),
             do: {:ok, state}

      {:ok, _} ->
        {:error, "unexpected_feed_record"}

      {:error, _} ->
        if line =~ ~r/[{}]/ do
          {:error, "invalid_listener_line"}
        else
          {:ok, %{state | diagnostics: Enum.take([line | state.diagnostics], 3)}}
        end
    end
  end

  # ---- routing

  defp apply_rows(_state, [], _mode), do: :ok

  defp apply_rows(state, [row | rest], mode) do
    with :ok <- apply_row(state, row, mode), do: apply_rows(state, rest, mode)
  end

  defp apply_row(state, %{"rev" => rev} = row, mode) do
    case carries?(row) && route(state, row) do
      false ->
        :ok

      {:ok, handle, row} ->
        case HarklightWakes.capture_shared(state.db, handle, rev, [row], mode) do
          :ok -> :ok
          {:error, reason} when reason in @later -> {:error, reason}
          {:error, reason} -> passed_over(handle, reason)
        end

      :pass ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp apply_row(_state, _row, _mode), do: {:error, "unexpected_feed_record"}

  # What capture applies: a message that ended, a person's reply, an advisory.
  # Anything else, such as the row a send of ours produces, changes nothing
  # here and is not looked up.
  defp carries?(%{"kind" => "message", "data" => %{"terminal" => %{"state" => state}}}),
    do: state in ["answered", "cleared", "expired", "superseded"]

  defp carries?(%{"kind" => "entry", "data" => %{"kind" => "reply", "author" => "person"}}),
    do: true

  defp carries?(%{"kind" => "advisory"}), do: true
  defp carries?(_row), do: false

  # A row a conversation refuses is that row's: the stream goes on for the
  # others.
  defp passed_over(_handle, reason)
       when reason in ["harklight_origin_unavailable", "listener_fenced"],
       do: :ok

  defp passed_over(_handle, reason) do
    HarklightFailures.log_local_failure("shared feed row", reason)
    :ok
  end

  defp route(state, %{"kind" => "message", "data" => %{"session" => session}} = row)
       when is_binary(session),
       do: followed(state, session, row)

  defp route(state, %{"data" => %{"item_id" => item}} = row) when is_binary(item) do
    case DB.query(
           state.db,
           "SELECT DISTINCT handle FROM harklight_wake_requests WHERE messageId=?1",
           [item]
         ) do
      {:ok, [[handle]]} ->
        followed(state, handle, row)

      {:ok, _} ->
        with {:ok, %{"session" => session} = message} when is_binary(session) <-
               message(state, item) do
          row = if row["kind"] == "entry", do: Map.put(row, "item", message), else: row
          followed(state, session, row)
        else
          {:ok, _} -> :pass
          error -> error
        end

      {:error, reason} ->
        db_error("shared feed route", reason)
    end
  end

  defp route(_state, _row), do: :pass

  # A conversation whose send has not settled is not known yet; its row waits.
  defp followed(state, handle, row) do
    case DB.query(
           state.db,
           """
           SELECT (SELECT state FROM harklight_wake_handles WHERE handle=?1),
             EXISTS(SELECT 1 FROM harklight_send_operations s
               LEFT JOIN harklight_command_results c ON c.opId=s.opId
               WHERE s.state='pending' AND s.attemptedAt IS NOT NULL AND c.opId IS NULL
                 AND json_extract(s.payload,'$.request.session_handle')=?1
                 AND json_extract(s.payload,'$.request.protocol')=2)
           """,
           [handle]
         ) do
      {:ok, [[known, _]]} when known in ["active", "unavailable"] -> {:ok, handle, row}
      {:ok, [[nil, 1]]} -> {:error, "harklight_send_pending"}
      {:ok, _} -> :pass
      {:error, reason} -> db_error("shared feed route", reason)
    end
  end

  defp message(state, item) do
    case HarklightAgent.run(state.executable, HarklightAgent.message_get_args(item), state.env) do
      {output, 0} ->
        case JSON.decode(output) do
          {:ok, %{"message" => %{"item_id" => ^item} = message}} -> {:ok, message}
          _ -> {:error, "harklight_message_lookup_failed"}
        end

      {_, _} ->
        {:error, "harklight_message_lookup_failed"}
    end
  rescue
    error ->
      HarklightFailures.log_local_failure(
        "shared feed message lookup",
        HarklightFailures.local_class(error)
      )

      {:error, "harklight_message_lookup_failed"}
  end

  # ---- lifetime

  defp close(%{port: nil} = state), do: state

  defp close(%{port: port} = state) do
    HarklightChild.request_stop(port)
    if Port.info(port), do: Port.close(port)
    flush(port)
    %{state | port: nil, buffer: ""}
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  defp later(state, reason) do
    delay = Enum.at(state.retry_delays, state.attempt, List.last(state.retry_delays))
    class = if is_tuple(reason), do: elem(reason, tuple_size(reason) - 1), else: reason

    Logger.warning("Harklight shared feed stopped (#{class}); trying again in #{delay} ms.")

    timer = Process.send_after(self(), :open, delay)
    %{state | timer: timer, attempt: state.attempt + 1}
  end
end
