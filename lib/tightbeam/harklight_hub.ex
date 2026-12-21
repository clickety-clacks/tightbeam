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
  # The stream declares which conversations are this gateway's: `--owner ID` for
  # every sender ID a conversation of the account was started under, on the
  # listen and on every pending read (Agent 0.2.19, Server 0.2.49). The Server
  # then marks delivered only what those senders started; any other system's
  # conversation on the account is heard and passed over, and stays waiting for
  # its own reader.
  #
  # The position belongs to the account and to the declaration: a declared
  # reader is given the account's positions, which are not the positions a
  # conversation's own listener saves, so the two are never compared and a
  # conversation's own position is not moved by the stream. The first start
  # reads what is waiting with the Agent's all-sessions pending read, whose
  # token and position are stored before any row is asked for, and follows from
  # there. So does a position the Server no longer serves. When a conversation
  # is started under a sender ID not yet declared, the stream starts again with
  # it and reads what is waiting once, which marks what the Server served
  # before the ID was declared; it then continues from its position.
  #
  # Rows are applied at least once and captured once. A row of a conversation
  # whose send has not settled is kept and applied when the conversation
  # registers, so one conversation's row never holds up the others; the stream
  # stops, and continues from the saved position, only when nothing can be
  # applied.
  #
  # While the stream is stopped none of the account's conversations is read.
  # Each is given the outage a listener of its own would have, so its session
  # is told the same way when the stream stays down and when it is back. The
  # owner's Main gets the reports a listener sends it: an installed Agent this
  # release was not verified with, and a stop or a refused reconnect that shows
  # an incompatibility. A report names a conversation, so the account's
  # earliest one stands for the stream.

  use GenServer
  require Logger

  alias Tightbeam.{
    DB,
    FeatureFlags,
    HarklightAccounts,
    HarklightAgent,
    HarklightChild,
    HarklightCompatibility,
    HarklightFailures,
    HarklightFeedPosition,
    HarklightHoldReason,
    HarklightListenerOutage,
    HarklightWakes
  }

  alias Tightbeam.DB.Txn

  @ddl """
  CREATE TABLE IF NOT EXISTS harklight_account_feeds (
    account TEXT PRIMARY KEY,
    rev INTEGER,
    recoveryRev INTEGER,
    recoveryToken TEXT,
    owners TEXT NOT NULL,
    CHECK ((recoveryRev IS NULL) = (recoveryToken IS NULL))
  );
  CREATE TABLE IF NOT EXISTS harklight_account_feed_kept (
    account TEXT NOT NULL,
    handle TEXT NOT NULL,
    rev INTEGER NOT NULL,
    kind TEXT NOT NULL,
    id TEXT NOT NULL,
    row TEXT NOT NULL,
    PRIMARY KEY (account, handle, rev, kind, id)
  );
  """

  @retry_delays [250, 1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 64_000, 128_000, 300_000]

  # Nothing can be applied while these last, so the stream stops and tries
  # again. A row whose send has not settled, or whose conversation's session is
  # away, is kept instead; any other refusal or failure is the row's, and never
  # holds up the account.
  @later ~w(capture_unavailable harklight_message_lookup_failed)
  @unsettled "harklight_send_pending"
  # The conversation's session cannot be given the row now; it may come back.
  @away "harklight_origin_unavailable"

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
    # The stream is in a read or already gone; it is tried again by itself.
    :exit, reason ->
      HarklightFailures.log_local_failure(
        "shared feed retry",
        HarklightFailures.local_class(reason)
      )

      :in_progress
  end

  @doc "How long a stream that stopped waits before its next start; `:last` is the longest wait."
  def retry_delay(:last), do: List.last(@retry_delays)
  def retry_delay(attempt), do: Enum.at(@retry_delays, attempt, List.last(@retry_delays))

  @doc """
  A conversation registered a message or its session came back: rows kept for it
  are applied, and a sender ID it is the first to start a conversation under is
  declared.
  """
  def registered(hub, handle), do: GenServer.cast(hub, {:registered, handle})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      db: Keyword.fetch!(opts, :db),
      account: Keyword.get(opts, :account),
      child_opts: Keyword.get(opts, :child_opts, []),
      owner: Keyword.get(opts, :owner),
      caught_up: false,
      # The sender IDs the open stream declared.
      owners: [],
      # No conversation of the account has a sender to declare yet.
      idle: false,
      steady_delay: Keyword.get(opts, :steady_delay, 60_000),
      wall_now: Keyword.get(opts, :wall_now, fn -> System.system_time(:millisecond) end),
      # Why the stream is stopped, while its conversations are marked out.
      down: nil,
      # The conversations given an outage since the stream was last steady.
      out: MapSet.new(),
      # The refused reconnect Main was told of, until the Agent is through.
      reconnect: nil,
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

  # A closed stream applies what it kept when it opens. A conversation that
  # registers while the stream is stopped is out like the others.
  @impl true
  def handle_cast({:registered, handle}, %{port: nil, down: down} = state) when down != nil,
    do: {:noreply, went_down(state, down, handle)}

  def handle_cast({:registered, _handle}, %{port: nil, idle: true} = state) do
    send(self(), :open)
    {:noreply, %{state | idle: false}}
  end

  def handle_cast({:registered, _handle}, %{port: nil} = state), do: {:noreply, state}

  def handle_cast({:registered, handle}, state) do
    with {:ok, true} <- declared?(state, handle),
         :ok <- apply_kept(state, handle) do
      {:noreply, state}
    else
      # Its sender is new to the account: the stream starts again with it.
      {:ok, false} ->
        send(self(), :open)
        {:noreply, close(state)}

      {:error, reason} ->
        {:noreply, state |> close() |> later(reason)}
    end
  end

  @impl true
  def handle_info(:open, %{port: nil} = state) do
    state = %{state | timer: nil}

    with {:ok, env} <- HarklightAccounts.agent_env(state.account),
         executable when is_binary(executable) <- HarklightAgent.find_executable(),
         state = %{state | env: env, executable: executable},
         :ok <- note_agent_version(state),
         :ok <- release_crash_limit_holds(state),
         :ok <- finish_conversation_opens(state),
         :ok <- apply_kept(state, :all),
         {:ok, rev, owners} <- position(state) do
      follow(state, rev, owners)
    else
      nil -> {:noreply, later(state, "cli_missing")}
      :idle -> {:noreply, %{state | idle: true}}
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

        {:noreply, later(state, reason, listen_details(reason, state.diagnostics))}
    end
  end

  # The stream stayed up after catching up: its conversations have recovered.
  def handle_info({:steady, port}, %{port: port} = state) when is_port(port) do
    case finish_outages(state) do
      {:ok, handles} ->
        back = Enum.uniq(handles ++ MapSet.to_list(state.out))
        if back != [], do: tell(state, {:shared_recovered, back})
        {:noreply, %{state | out: MapSet.new()}}

      {:error, reason} ->
        HarklightFailures.log_db_failure("shared feed outage completion", reason)
        Process.send_after(self(), {:steady, port}, state.steady_delay)
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, _from, _reason}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close(state)
    :ok
  end

  # ---- holds from a conversation's own listener

  # A crash-limit hold stops a conversation's own listener from starting again.
  # The stream has no such listener, so the hold ends when the account is
  # followed on it; the stream then reads the conversation from the position
  # the hold left it at.
  defp release_crash_limit_holds(state) do
    case DB.query(
           state.db,
           """
           SELECT h.handle,h.lastError FROM harklight_wake_handles h
           JOIN harklight_feed_stops s ON s.handle=h.handle
           WHERE h.state='unavailable' AND #{@account_sql}=?1
           """,
           [key(state.account)]
         ) do
      {:ok, stops} ->
        held =
          for [handle, error] <- stops,
              HarklightHoldReason.from_record(nil, 1, error) == :owner_crash_limit,
              do: handle

        case held == [] ||
               DB.transaction(state.db, fn txn ->
                 Enum.each(held, fn handle ->
                   Txn.q(txn, "DELETE FROM harklight_feed_stops WHERE handle=?1", [handle])

                   Txn.q(
                     txn,
                     """
                     UPDATE harklight_wake_handles SET state='active',lastError=NULL,updatedAt=?2
                     WHERE handle=?1 AND state='unavailable'
                     """,
                     [handle, System.system_time(:millisecond)]
                   )
                 end)
               end) do
          {:error, reason} -> db_error("shared feed hold release", reason)
          _ -> :ok
        end

      {:error, reason} ->
        db_error("shared feed hold release", reason)
    end
  end

  # ---- position

  # The sender IDs the account's conversations were started under: the sender
  # of each conversation's first send.
  @owners_sql """
  SELECT DISTINCT senderId FROM (
    SELECT o.senderId AS senderId,
      COALESCE(json_extract(o.payload,'$.account'),'') AS account,min(o.createdAt)
    FROM harklight_send_operations o WHERE o.state='bound' GROUP BY o.handle)
  WHERE account=?1 ORDER BY senderId
  """

  defp declaration(state) do
    case DB.query(state.db, @owners_sql, [key(state.account)]) do
      {:ok, rows} -> {:ok, Enum.map(rows, &hd/1)}
      {:error, reason} -> db_error("shared feed owner read", reason)
    end
  end

  defp owner_args(owners), do: Enum.flat_map(owners, &["--owner", &1])

  # Whether the sender the conversation was started under is one the open
  # stream declared.
  defp declared?(state, handle) do
    case DB.query(
           state.db,
           """
           SELECT senderId FROM harklight_send_operations
           WHERE handle=?1 AND state='bound' ORDER BY createdAt LIMIT 1
           """,
           [handle]
         ) do
      {:ok, [[owner]]} -> {:ok, owner in state.owners}
      {:ok, []} -> {:ok, true}
      {:error, reason} -> db_error("shared feed owner read", reason)
    end
  end

  defp position(state) do
    case declaration(state) do
      {:ok, []} -> :idle
      {:ok, owners} -> position(state, owners)
      error -> error
    end
  end

  defp position(state, owners) do
    case DB.query(
           state.db,
           """
           SELECT rev,recoveryRev,recoveryToken,owners FROM harklight_account_feeds
           WHERE account=?1
           """,
           [key(state.account)]
         ) do
      # A recovery under way is finished under the declaration it was prepared
      # with; the token is bound to it.
      {:ok, [[_, rev, token, declared]]} when is_binary(token) ->
        with {:ok, _} <- recover(state, rev, token, JSON.decode!(declared)),
             do: position(state, owners)

      {:ok, [[rev, nil, nil, declared]]} when is_integer(rev) ->
        # The stream continues. With a sender added, what the Server served of
        # its conversations before it was declared is read once first, and the
        # position stays.
        if JSON.decode!(declared) == owners do
          account = key(state.account)

          case DB.transaction(state.db, fn txn ->
                 HarklightFeedPosition.adopt_shared_owners_in_txn(txn, account, owners)
               end) do
            {:ok, _} -> {:ok, rev, owners}
            {:error, reason} -> db_error("shared feed owner adoption", reason)
          end
        else
          with {:ok, rev} <- recover(state, owners), do: {:ok, rev, owners}
        end

      # Its saved position expired.
      {:ok, [[nil, nil, nil, _]]} ->
        with {:ok, rev} <- recover(state, owners), do: {:ok, rev, owners}

      # The first start.
      {:ok, []} ->
        with {:ok, rev} <- recover(state, owners), do: {:ok, rev, owners}

      {:error, reason} ->
        db_error("shared feed position read", reason)
    end
  end

  defp save(state, rev) do
    case DB.query(
           state.db,
           """
           UPDATE harklight_account_feeds SET rev=?2 WHERE account=?1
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

  # Everything waiting that the declaration hears, at one fixed position. The
  # token, its position and its declaration are stored first, so an interrupted
  # recovery asks for the same rows again.
  defp recover(state, owners) do
    args = ["read", "--all-sessions", "--pending", "--prepare"] ++ owner_args(owners)

    case run(state, args) do
      {output, 0} ->
        case records(output) do
          [%{"kind" => "baseline_prepared", "rev" => rev, "token" => token, "answers" => "all"}]
          when is_integer(rev) and rev >= 0 and is_binary(token) and token != "" ->
            case DB.query(
                   state.db,
                   """
                   INSERT INTO harklight_account_feeds(account,recoveryRev,recoveryToken,owners)
                   VALUES(?1,?2,?3,?4)
                   ON CONFLICT(account) DO UPDATE
                     SET recoveryRev=excluded.recoveryRev,recoveryToken=excluded.recoveryToken,
                       owners=excluded.owners
                   """,
                   [key(state.account), rev, token, JSON.encode!(owners)]
                 ) do
              {:ok, _} -> recover(state, rev, token, owners)
              {:error, reason} -> db_error("shared feed recovery write", reason)
            end

          _ ->
            {:error, "shared_feed_recovery_unavailable"}
        end

      {output, status} ->
        {:error, recovery_failure(output, status)}
    end
  end

  defp recover(state, rev, token, owners) do
    args = ["read", "--all-sessions", "--pending", "--resume", token] ++ owner_args(owners)

    case run(state, args) do
      {output, 0} ->
        with {:ok, rows} <- baseline_rows(records(output), rev),
             :ok <- apply_rows(state, rows) do
          # A position the stream still has is kept: the read was for a sender
          # that was added, and nothing after the position may be skipped.
          account = key(state.account)

          case DB.transaction(state.db, fn txn ->
                 [[position]] =
                   Txn.q(
                     txn,
                     """
                     UPDATE harklight_account_feeds
                     SET rev=COALESCE(rev,?2),recoveryRev=NULL,recoveryToken=NULL
                     WHERE account=?1 RETURNING rev
                     """,
                     [account, rev]
                   )

                 HarklightFeedPosition.adopt_shared_owners_in_txn(txn, account, owners)
                 position
               end) do
            {:ok, position} -> {:ok, position}
            {:error, reason} -> db_error("shared feed position write", reason)
          end
        end

      {output, status} ->
        if Enum.any?(records(output), &match?(%{"kind" => "token_invalid"}, &1)) do
          # The attempt is gone; a new one serves what is still waiting.
          case DB.query(
                 state.db,
                 "UPDATE harklight_account_feeds SET recoveryRev=NULL,recoveryToken=NULL WHERE account=?1",
                 [key(state.account)]
               ) do
            {:ok, _} -> recover(state, owners)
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
    pending = if FeatureFlags.read(:harklight_pending_open_enabled), do: 1, else: 0

    case DB.query(
           state.db,
           """
           SELECT o.handle,o.rev,o.token FROM harklight_pending_opens o
           JOIN harklight_wake_handles h ON h.handle=o.handle
           WHERE o.token IS NOT NULL AND o.stopped=0 AND #{@account_sql}=?1
             AND (?2=1 OR EXISTS(
               SELECT 1 FROM harklight_scoped_resumes r WHERE r.handle=o.handle))
           ORDER BY o.handle
           """,
           [key(state.account), pending]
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
  end

  defp finish_conversation_open(state, handle, rev, token) do
    case run(state, HarklightAgent.read_args(handle, {:resume, token})) do
      {output, 0} ->
        with {:ok, rows} <- baseline_rows(records(output), rev) do
          rows = Enum.sort_by(rows, & &1["rev"])

          case HarklightWakes.capture_shared(state.db, handle, rev, rows, {:pending, token}) do
            :ok ->
              :ok

            # The rows were served to this read only, so they are kept row by row.
            {:error, reason} when reason in [@unsettled, @away] ->
              with :ok <- keep_rows(state, handle, rows),
                   do: HarklightWakes.drop_pending_open(state.db, handle, token)

            {:error, reason} when reason in @later ->
              {:error, reason}

            {:error, reason} ->
              passed_over(handle, %{"rev" => rev}, reason)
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
      {:ok, port, initial} ->
        HarklightChild.collect(port, initial)

      {:error, reason} ->
        Logger.warning("Harklight shared feed read did not start (#{inspect(reason)}).")
        {"", 1}
    end
  end

  # ---- the stream

  defp follow(state, rev, owners) do
    args =
      ["listen", "--follow", "--all-sessions", "--after", to_string(rev)] ++
        ["--on-expired", "exit"] ++ owner_args(owners)

    opts = Keyword.put(state.child_opts, :env, state.env)

    case HarklightChild.open({:account, key(state.account)}, state.executable, args, opts) do
      {:ok, port, initial} ->
        true = Port.command(port, "continue\n")

        state = %{
          state
          | port: port,
            buffer: "",
            expired: false,
            diagnostics: [],
            caught_up: false,
            owners: owners,
            reconnect: nil
        }

        handle_info({port, {:data, initial}}, state)

      {:error, reason} ->
        {:noreply, later(state, {"listener_failed", inspect(reason)})}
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
        with :ok <- save(state, rev),
             :ok <- if(state.caught_up, do: :ok, else: reading_again(state)) do
          # Once for each time the stream opens; later rows say which
          # conversation they changed.
          if not state.caught_up do
            tell(state, :shared_caught_up)
            Process.send_after(self(), {:steady, state.port}, state.steady_delay)
          end

          {:ok, %{state | attempt: 0, caught_up: true, down: nil}}
        end

      {:ok, %{"kind" => "cursor_expired"}} ->
        {:ok, %{state | expired: true}}

      {:ok, %{"kind" => "focus"}} ->
        {:ok, state}

      {:ok, %{"kind" => kind, "rev" => rev, "data" => data} = row}
      when kind in ["message", "entry", "advisory"] and is_integer(rev) and rev > 0 and
             is_map(data) ->
        with :ok <- apply_rows(state, [row]),
             :ok <- save(state, rev),
             do: {:ok, state}

      {:ok, _} ->
        {:error, "unexpected_feed_record"}

      {:error, reason} ->
        if line =~ ~r/[{}]/ do
          HarklightFailures.log_local_failure(
            "shared feed line decode",
            HarklightFailures.local_class(reason)
          )

          {:error, "invalid_listener_line"}
        else
          state = %{state | diagnostics: Enum.take([line | state.diagnostics], 3)}
          {:ok, observe_reconnect(state, line)}
        end
    end
  end

  # ---- routing

  defp apply_rows(_state, []), do: :ok

  defp apply_rows(state, [row | rest]) do
    with :ok <- own_row(nil, row, fn -> apply_row(state, row) end),
         do: apply_rows(state, rest)
  end

  # A row that raises is that row's as well: it is logged and passed over.
  defp own_row(handle, row, apply) do
    apply.()
  rescue
    error -> passed_over(handle, row, inspect(error.__struct__))
  end

  defp apply_row(state, %{"rev" => rev} = row) do
    case carries?(row) && route(state, row) do
      false ->
        :ok

      {:ok, handle, row} ->
        # What was kept for the conversation is older than this row.
        with :ok <- apply_kept(state, handle) do
          applied =
            case HarklightWakes.capture_shared(state.db, handle, rev, [row], :account) do
              :ok ->
                :ok

              {:error, reason} when reason in [@unsettled, @away] ->
                keep_rows(state, handle, [row])

              {:error, reason} when reason in @later ->
                {:error, reason}

              {:error, reason} ->
                passed_over(handle, row, reason)
            end

          # The row may be the one that says when the conversation's Chat closes.
          if applied == :ok, do: tell(state, {:shared_conversation, handle})
          applied
        end

      {:keep, handle, row} ->
        keep_rows(state, handle, [row])

      :pass ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp apply_row(_state, _row), do: {:error, "unexpected_feed_record"}

  # ---- rows kept for a conversation whose send has not settled

  # The Server marks a row delivered when it serves it, so the conversation's
  # own read would not be given it again: the row itself is kept. The rows of
  # one pending read share its position, so a row is known by what it is of.
  defp keep_rows(state, handle, rows) do
    Enum.reduce_while(rows, :ok, fn
      %{"rev" => rev, "kind" => kind, "data" => data} = row, :ok
      when is_integer(rev) and is_binary(kind) and is_map(data) ->
        id = data["entry_id"] || data["advisory_id"] || data["item_id"] || ""

        case DB.query(
               state.db,
               """
               INSERT OR IGNORE INTO harklight_account_feed_kept(account,handle,rev,kind,id,row)
               VALUES(?1,?2,?3,?4,?5,?6)
               """,
               [key(state.account), handle, rev, kind, id, JSON.encode!(row)]
             ) do
          {:ok, _} -> {:cont, :ok}
          {:error, reason} -> {:halt, db_error("shared feed kept-row write", reason)}
        end

      _row, :ok ->
        {:halt, {:error, "unexpected_feed_record"}}
    end)
  end

  # Applies, in the order it was given, what was kept for one conversation or
  # for all of them. A row whose send is still not settled, or whose session is
  # still away, stays; a row of a send that failed or of a finished conversation
  # is nobody's and is dropped.
  defp apply_kept(state, which) do
    {filter, args} = if which == :all, do: {"", []}, else: {" AND handle=?2", [which]}

    case DB.query(
           state.db,
           """
           SELECT handle,rev,kind,id,row FROM harklight_account_feed_kept
           WHERE account=?1#{filter} ORDER BY rowid
           """,
           [key(state.account) | args]
         ) do
      {:ok, kept} ->
        Enum.reduce_while(kept, :ok, fn [handle, rev, kind, id, row], :ok ->
          case apply_kept_row(state, handle, {rev, kind, id}, JSON.decode!(row)) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)

      {:error, reason} ->
        db_error("shared feed kept-row read", reason)
    end
  end

  defp apply_kept_row(state, handle, {rev, kind, id}, row) do
    applied =
      own_row(handle, row, fn ->
        case followed(state, handle, row) do
          {:ok, handle, row} ->
            case HarklightWakes.capture_shared(state.db, handle, rev, [row], :account) do
              :ok -> :ok
              {:error, reason} when reason in [@unsettled, @away] -> :kept
              {:error, reason} when reason in @later -> {:error, reason}
              {:error, reason} -> passed_over(handle, row, reason)
            end

          {:keep, _handle, _row} ->
            :kept

          :pass ->
            :ok

          {:error, _} = error ->
            error
        end
      end)

    case applied do
      :ok ->
        case DB.query(
               state.db,
               """
               DELETE FROM harklight_account_feed_kept
               WHERE account=?1 AND handle=?2 AND rev=?3 AND kind=?4 AND id=?5
               """,
               [key(state.account), handle, rev, kind, id]
             ) do
          {:ok, _} ->
            # A conversation is not finished while a row is kept for it.
            tell(state, {:shared_conversation, handle})
            :ok

          {:error, reason} ->
            db_error("shared feed kept-row write", reason)
        end

      :kept ->
        :ok

      error ->
        error
    end
  end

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
  # others. The row is an answer or Chat that was not delivered, so the line
  # says which one.
  defp passed_over(handle, row, reason) do
    data = is_map(row) && row["data"]
    item = is_map(data) && data["item_id"]
    handle = handle || (is_map(data) && data["session"])

    Logger.warning(
      "Harklight shared feed row passed over (#{reason}) " <>
        "handle=#{if is_binary(handle), do: handle, else: "unknown"} " <>
        "rev=#{if is_map(row) and is_integer(row["rev"]), do: row["rev"], else: "unknown"} " <>
        "item=#{if is_binary(item), do: item, else: "unknown"}."
    )

    :ok
  end

  defp route(state, %{"kind" => "message", "data" => %{"session" => session}} = row)
       when is_binary(session),
       do: followed(state, session, row)

  defp route(state, %{"data" => %{"item_id" => item}} = row) when is_binary(item) do
    case DB.query(
           state.db,
           "SELECT DISTINCT h.handle FROM harklight_wake_requests r JOIN harklight_wake_handles h ON h.handle=r.handle WHERE r.messageId=?1 AND #{@account_sql}=?2",
           [item, key(state.account)]
         ) do
      {:ok, [[handle]]} ->
        followed(state, handle, row)

      {:ok, _} ->
        with {:ok, %{"session" => session} = message} when is_binary(session) <-
               message(state, item) do
          row = if row["kind"] == "entry", do: Map.put(row, "item", message), else: row
          followed(state, session, row)
        else
          {:ok, _} ->
            :pass

          :not_found ->
            passed_over(nil, row, "item_not_found")
            :pass

          error ->
            error
        end

      {:error, reason} ->
        db_error("shared feed route", reason)
    end
  end

  defp route(_state, _row), do: :pass

  # A conversation whose send has not settled is not known yet; its row is kept.
  # The stream also carries direct conversations; the Agent that sent them
  # brings their rows.
  defp followed(state, handle, row) do
    case DB.query(
           state.db,
           """
           SELECT (SELECT state FROM harklight_wake_handles WHERE handle=?1),
             EXISTS(SELECT 1 FROM harklight_send_operations s
               LEFT JOIN harklight_command_results c ON c.opId=s.opId
               WHERE s.state='pending' AND s.attemptedAt IS NOT NULL AND c.opId IS NULL
                 AND json_extract(s.payload,'$.request.session_handle')=?1
                 AND json_extract(s.payload,'$.request.protocol')=2),
             EXISTS(SELECT 1 FROM harklight_direct_conversations WHERE handle=?1)
           """,
           [handle]
         ) do
      {:ok, [[_, _, 1]]} -> :pass
      {:ok, [[known, _, _]]} when known in ["active", "unavailable"] -> {:ok, handle, row}
      {:ok, [["complete", _, _]]} -> reopened(state, handle, row)
      {:ok, [[nil, 1, _]]} -> {:keep, handle, row}
      {:ok, _} -> :pass
      {:error, reason} -> db_error("shared feed route", reason)
    end
  end

  # A conversation is finished by this gateway's clock at the time the Server
  # gave. Chat the Server accepted is inside the Server's window whatever this
  # clock says, so its conversation is followed again for the row, and finishes
  # again after it.
  defp reopened(state, handle, %{"kind" => "entry"} = row) do
    case DB.query(
           state.db,
           """
           UPDATE harklight_wake_handles SET state='active',lastError=NULL,updatedAt=?2
           WHERE handle=?1 AND state='complete'
           """,
           [handle, System.system_time(:millisecond)]
         ) do
      {:ok, _} -> {:ok, handle, row}
      {:error, reason} -> db_error("shared feed conversation reopen", reason)
    end
  end

  defp reopened(_state, _handle, _row), do: :pass

  # The gateway's listener manager keeps the time each conversation finishes.
  defp tell(%{owner: owner}, message) when is_pid(owner), do: send(owner, message)
  defp tell(_state, _message), do: :ok

  defp message(state, item) do
    case HarklightAgent.run(state.executable, HarklightAgent.message_get_args(item), state.env) do
      {output, 0} ->
        case JSON.decode(output) do
          {:ok, %{"message" => %{"item_id" => ^item} = message}} -> {:ok, message}
          # The stream hears every connection of the account. An item this
          # connection did not send is read in the account's view, and its
          # conversation is another connection's.
          {:ok, %{"view" => "account"}} -> {:ok, %{}}
          _ -> {:error, "harklight_message_lookup_failed"}
        end

      {output, 2} ->
        # The Server's answer that the item is not there is final: the row is
        # nobody's here. Any other failure is tried again.
        if Enum.any?(
             records(output),
             &match?(
               %{"kind" => "refused", "operation" => "message-get", "status" => status}
               when status in [404, 410],
               &1
             )
           ) do
          :not_found
        else
          {:error, "harklight_message_lookup_failed"}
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

  # ---- outages

  @doc """
  Starts the outage of every conversation of the account, or of one, and
  returns the outages for the listener manager, which times their notices.
  """
  def start_outages(db, account, details, now, which \\ :all) do
    {filter, args} = if which == :all, do: {"", []}, else: {" AND h.handle=?2", [which]}

    DB.transaction(db, fn txn ->
      handles =
        Txn.q(
          txn,
          """
          SELECT h.handle FROM harklight_wake_handles h
          WHERE h.state IN ('active','unavailable') AND #{@account_sql}=?1#{filter}
          ORDER BY h.createdAt,h.handle
          """,
          [account | args]
        )

      for [handle] <- handles,
          row = HarklightListenerOutage.start_in_txn(txn, handle, details, now),
          do: row
    end)
  end

  defp went_down(state, details, which) do
    case start_outages(state.db, key(state.account), details, state.wall_now.(), which) do
      {:ok, rows} ->
        if rows != [], do: tell(state, {:shared_outages, rows})

        # One report for the stream's stop, where a listener sends one for its
        # conversation's.
        with :all <- which, [[handle, episode | _] | _] <- rows do
          HarklightCompatibility.incompatibility_seen(state.db, handle, episode)
        end

        %{state | down: details, out: Enum.into(rows, state.out, &hd/1)}

      # The next stop of the stream starts them.
      {:error, reason} ->
        HarklightFailures.log_db_failure("shared feed outage start", reason)
        state
    end
  end

  # The stream has read to the end again, so its conversations are being read;
  # an outage is finished once the stream has stayed up.
  defp reading_again(state) do
    case DB.query(
           state.db,
           """
           UPDATE harklight_wake_handles AS h SET state='active',lastError=NULL,updatedAt=?2
           WHERE h.state='unavailable' AND #{@account_sql}=?1
             AND EXISTS(SELECT 1 FROM harklight_listener_outages o WHERE o.handle=h.handle)
             AND NOT EXISTS(SELECT 1 FROM harklight_feed_stops s WHERE s.handle=h.handle)
             AND NOT EXISTS(SELECT 1 FROM harklight_feed_pauses p WHERE p.handle=h.handle)
           """,
           [key(state.account), System.system_time(:millisecond)]
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> db_error("shared feed outage read", reason)
    end
  end

  # A session that was told its conversation stopped is told it is back.
  defp finish_outages(state) do
    now = state.wall_now.()

    DB.transaction(state.db, fn txn ->
      handles =
        Txn.q(
          txn,
          """
          SELECT h.handle FROM harklight_listener_outages o
          JOIN harklight_wake_handles h ON h.handle=o.handle
          WHERE #{@account_sql}=?1 ORDER BY h.handle
          """,
          [key(state.account)]
        )

      for [handle] <- handles do
        :ok = HarklightListenerOutage.finish_in_txn(txn, handle, true, now)
        handle
      end
    end)
  end

  # What the Agent said before its listen ended goes with the outage, as a
  # listener's does: the notice and the incompatibility report read it.
  defp listen_details(reason, diagnostics) do
    said =
      diagnostics
      |> Enum.reverse()
      |> Enum.join("\n")
      |> HarklightWakes.sanitize_refusal_output()

    case reason do
      {error, code} ->
        {error, "listen", Enum.join(["reason_code=" <> code | List.wrap(said)], " | ")}

      error ->
        {error, "listen", said}
    end
  end

  defp outage_details(reason) when is_tuple(reason), do: {"#{elem(reason, 0)}", nil, nil}
  defp outage_details(reason), do: {"#{reason}", nil, nil}

  # ---- reports to the owner's Main

  defp first_conversation(state) do
    case DB.query(
           state.db,
           """
           SELECT h.handle FROM harklight_wake_handles h
           WHERE h.state IN ('active','unavailable') AND #{@account_sql}=?1
           ORDER BY h.createdAt,h.handle LIMIT 1
           """,
           [key(state.account)]
         ) do
      {:ok, [[handle]]} ->
        handle

      {:ok, []} ->
        nil

      {:error, reason} ->
        HarklightFailures.log_db_failure("shared feed conversation read", reason)
        nil
    end
  end

  # Asked once per installed Agent; only an answer is remembered.
  defp note_agent_version(state) do
    with {_, nil} <- HarklightCompatibility.agent_version(),
         handle when is_binary(handle) <- first_conversation(state),
         {output, 0} <- run(state, HarklightAgent.version_args()),
         [_, version] <- Regex.run(~r/(\d+\.\d+\.\d+)/, output) do
      identity =
        with {:ok, stat} <- File.stat(state.executable), do: {stat.inode, stat.mtime, stat.size}

      HarklightCompatibility.remember_agent_version(state.executable, identity, version)
      HarklightCompatibility.agent_version_seen(state.db, handle, state.executable, version)
    end

    :ok
  end

  # A following Agent retries a refused certificate or identity itself, so the
  # stream never stops. Main hears of it once until the Agent says live updates
  # resumed.
  defp observe_reconnect(state, line) do
    case HarklightFailures.reconnect_incompatibility(line) do
      :resumed ->
        %{state | reconnect: nil}

      kind when is_binary(kind) and is_nil(state.reconnect) ->
        episode = Tightbeam.Id.uuid4()

        if handle = first_conversation(state) do
          HarklightCompatibility.reconnect_incompatibility_seen(
            state.db,
            handle,
            episode,
            kind,
            HarklightWakes.sanitize_refusal_output(line)
          )
        end

        %{state | reconnect: episode}

      _ ->
        state
    end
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

  defp later(state, reason), do: later(state, reason, outage_details(reason))

  defp later(state, reason, details) do
    delay = Enum.at(state.retry_delays, state.attempt, List.last(state.retry_delays))
    class = if is_tuple(reason), do: elem(reason, tuple_size(reason) - 1), else: reason

    Logger.warning("Harklight shared feed stopped (#{class}); trying again in #{delay} ms.")

    timer = Process.send_after(self(), :open, delay)
    state = %{state | timer: timer, attempt: state.attempt + 1}
    if state.down, do: state, else: went_down(state, details, :all)
  end
end
