defmodule Tightbeam.DB do
  @moduledoc """
  Single-writer database owner. Transactions and statements that write are
  serialized here. File-backed databases also open four read-only connections
  for plain queries, so WAL readers do not wait behind a writer. Private
  in-memory databases retain their single connection.
  """

  use GenServer
  require Logger
  alias Exqlite.Sqlite3
  alias Tightbeam.{DBObservation, ErrorDiagnostic}

  @default_owner_adapters Application.compile_env!(:tightbeam, :db_owner_adapters)
  @default_admission_adapter Application.compile_env!(:tightbeam, :db_admission_adapter)

  defmodule Migration do
    @moduledoc false
    @enforce_keys [:server]
    defstruct [:server]
    @type t :: %__MODULE__{server: GenServer.server()}
  end

  @typedoc "The DB owner, or its explicit boot-only migration context."
  @type server :: GenServer.server() | Migration.t()
  @startup_wait_key {__MODULE__, :startup_wait}

  @doc """
  Give schema bootstrap an explicit unbounded client context. Pass this value
  through delegated schema calls; it changes neither the owner nor application
  configuration. Discard it after bootstrap. Runtime callers keep their bounded
  server handle, and SQLite's separate lock-wait bound is unchanged.
  """
  @spec migration_context(server()) :: Migration.t()
  def migration_context(%Migration{} = context), do: context
  def migration_context(server), do: %Migration{server: server}

  @doc "Wait for startup database steps in this process without changing runtime callers."
  @spec startup_wait((-> result)) :: result when result: term()
  def startup_wait(fun) when is_function(fun, 0) do
    previous = Process.get(@startup_wait_key)
    Process.put(@startup_wait_key, true)

    try do
      fun.()
    after
      if previous == nil,
        do: Process.delete(@startup_wait_key),
        else: Process.put(@startup_wait_key, previous)
    end
  end

  @typedoc "One result row, positional (SELECT column order)."
  @type row :: [term()]

  defmodule NotStarted do
    @moduledoc false
    defstruct [:reason]
  end

  defmodule RolledBack do
    @moduledoc false
    defstruct [:reason, :phase]
  end

  defmodule Error do
    @moduledoc "SQLite failure surfaced as an exception (exqlite returns tuples; we raise)."
    defexception [:message, retryable: false]
  end

  defmodule CallbackFailure do
    @moduledoc "An exit or throw caught while executing a transaction callback."
    defexception [:kind, :diagnostic, message: "database transaction callback failed"]
  end

  defmodule Timeout do
    @moduledoc "A sanitized caller timeout; never contains SQL, params or the DB message."
    defexception [
      :request_id,
      :db_call_id,
      :operation,
      :effect_kind,
      :elapsed_ms,
      :budget_ms,
      timeout_source: "otp_db_call",
      effect_state: "unknown",
      message: "database operation timed out"
    ]
  end

  defmodule ReferenceFenceError do
    @moduledoc "A reference write was refused while an archetype is being released."
    defexception [:archetypes]

    @impl true
    def message(%__MODULE__{archetypes: archetypes}) do
      "archetype release in progress: #{Enum.join(archetypes, ", ")}"
    end
  end

  defmodule DeadlineExceeded do
    @moduledoc false
    defexception message: "database transaction deadline exceeded", retryable: false
  end

  defmodule Overloaded do
    @moduledoc "The database owner has reached its fixed queue limit; retry later."
    defexception message: "database owner overloaded"
  end

  @queue_limit 128
  @owed_work_key {__MODULE__, :owed_work}
  @admission_poll_ms 10
  @admission_poll_max_ms 250
  @admission_report_ms 10_000
  @owed_wait_ms 1_000
  @owed_report_ms 30_000
  @startup_progress_ms 5_000
  @deadline_key {__MODULE__, :deadline}
  @statement_cache_key {__MODULE__, :statement_cache}
  # Bound per-connection statement memory while letting recent hot queries stay cached.
  @statement_cache_limit 64

  @doc false
  def overloaded?(server) do
    server = if match?(%Migration{}, server), do: server.server, else: server

    case GenServer.whereis(server) do
      pid when is_pid(pid) ->
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, length} -> length >= @queue_limit
          _ -> false
        end

      _ ->
        false
    end
  end

  @doc """
  Mark work the gateway itself owes, so that it waits out an overloaded owner.

  An overloaded owner refuses a new call so that its caller can be told to
  retry later. Work the gateway owes has no caller to tell: a session lane
  claiming or finishing a turn, or the task running that turn, is its own
  retrier, and a refusal handed to it becomes a crash or a lost turn. The
  refusal is issued before the call is sent, so nothing has run and asking
  again cannot repeat an effect.

  Inside this scope a refused call therefore waits outside the owner's queue
  until the queue is back under its limit and is then sent again. The queue
  limit is unchanged and binds every other caller. Each wait is logged.

  Once sent, an owed call waits for its answer without a client timeout, for
  the same reason: a timeout raised in a lane, a coordinator or an adapter drops
  the work. It is also the only safe wait for a write, whose effect a timeout
  would leave unknown. The wait ends with the database process, and once the
  waiting process has been told to stop it is bounded by the ordinary timeout.
  A wait is logged every 30 s, naming its caller. Calls that carry their own deadline (`transaction_until/3`,
  `query_until/4`) keep their deadline and the refusal.

  `owed_work/0` marks the calling process for its lifetime; `owed_work/1` marks
  it while `fun` runs. `refusable/1` is the way back: inside a marked process it
  runs `fun` with the ordinary refusal, for the calls that process makes on
  behalf of a caller who can be told to retry. A call it does send is still
  waited for: a timeout would end the process that owes the other work.
  """
  @spec owed_work() :: :ok
  def owed_work do
    Process.put(@owed_work_key, true)
    :ok
  end

  @spec owed_work((-> result)) :: result when result: term()
  def owed_work(fun) when is_function(fun, 0) do
    previous = Process.get(@owed_work_key)
    Process.put(@owed_work_key, true)

    try do
      fun.()
    after
      if previous == nil,
        do: Process.delete(@owed_work_key),
        else: Process.put(@owed_work_key, previous)
    end
  end

  @spec refusable((-> result)) :: result when result: term()
  def refusable(fun) when is_function(fun, 0) do
    previous = Process.get(@owed_work_key)
    if previous != nil, do: Process.put(@owed_work_key, :refusable)

    try do
      fun.()
    after
      if previous != nil, do: Process.put(@owed_work_key, previous)
    end
  end

  @doc false
  def owed_work?, do: Process.get(@owed_work_key) == true

  @doc false
  def waits_for_answer?, do: Process.get(@owed_work_key) != nil

  @doc false
  # `GenServer.call/3` for owed work, sent once: it ends with an answer or the
  # server.
  def owed_call(server, request, operation) do
    now = System.monotonic_time(:millisecond)
    owed_wait(:gen_server.send_request(server, request), operation, now, owed_report_ms())
  end

  @doc false
  # Not the client timeout, which an installation may set to minutes.
  def owed_report_ms, do: min(@owed_report_ms, call_timeout())

  defp owed_wait(id, operation, started, report_at) do
    case :gen_server.wait_response(id, min(@owed_wait_ms, owed_report_ms())) do
      {:reply, reply} ->
        reply

      {:error, {reason, _server}} ->
        exit({reason, {GenServer, :call, [:redacted]}})

      :timeout ->
        waited = System.monotonic_time(:millisecond) - started

        cond do
          waited >= call_timeout() and stopping?() ->
            case :gen_server.receive_response(id, 0) do
              {:reply, reply} ->
                reply

              {:error, {reason, _server}} ->
                cause = ErrorDiagnostic.log_summary(:exit, reason)
                Logger.warning("database owed-work shutdown recheck failed: #{cause}")
                exit({:timeout, {GenServer, :call, [:redacted]}})

              _ ->
                exit({:timeout, {GenServer, :call, [:redacted]}})
            end

          waited < report_at ->
            owed_wait(id, operation, started, report_at)

          true ->
            Logger.warning(
              "database has not answered owed #{operation} after #{waited}ms; " <>
                "caller=#{owed_caller()} pid=#{inspect(self())}"
            )

            owed_wait(id, operation, started, waited + owed_report_ms())
        end
    end
  end

  # A process that traps exits finds its supervisor's stop in its mailbox, where
  # a blocked call would never read it. Leave it there for the process to handle.
  defp stopping? do
    parent =
      case Process.get(:"$ancestors") do
        [parent | _] when is_atom(parent) -> Process.whereis(parent)
        [parent | _] -> parent
        _ -> nil
      end

    receive do
      {:EXIT, ^parent, _reason} = stop ->
        send(self(), stop)
        true
    after
      0 -> false
    end
  end

  # A tail call leaves no frame; the process then names itself.
  defp owed_caller do
    {:current_stacktrace, frames} = Process.info(self(), :current_stacktrace)

    process =
      case {Process.info(self(), :registered_name), Process.get(:"$initial_call")} do
        {{:registered_name, name}, _} when is_atom(name) -> inspect(name)
        {_, {module, function, arity}} -> Exception.format_mfa(module, function, arity)
        _ -> "unknown"
      end

    Enum.find_value(frames, process, fn {module, function, arity, _location} ->
      name = Atom.to_string(module)

      if String.starts_with?(name, "Elixir.Tightbeam.") and
           module not in [__MODULE__, DBObservation, __MODULE__.Reader],
         do: Exception.format_mfa(module, function, arity)
    end)
  end

  @doc false
  # Block until the owner's queue is back under its limit, or the process is
  # told to stop. Returns whether the call may be sent.
  def await_admission(server, operation) do
    started = System.monotonic_time(:millisecond)
    Logger.warning("database overloaded; owed work is waiting to send #{operation}")
    admitted? = admission_wait(server, operation, started, started, @admission_poll_ms)
    waited = System.monotonic_time(:millisecond) - started

    if admitted? and waited >= @admission_report_ms,
      do: Logger.warning("database overload passed; owed #{operation} sent after #{waited}ms")

    admitted?
  end

  defp admission_wait(server, operation, started, reported, pause) do
    # Jitter keeps a crowd of waiting lanes from re-asking in the same instant.
    Process.sleep(pause + :rand.uniform(pause))
    now = System.monotonic_time(:millisecond)

    cond do
      not overloaded?(server) ->
        true

      now - started >= call_timeout() and stopping?() ->
        false

      now - reported >= @admission_report_ms ->
        Logger.warning(
          "database still overloaded; owed #{operation} has waited #{now - started}ms"
        )

        admission_wait(server, operation, started, now, pause)

      true ->
        admission_wait(
          server,
          operation,
          started,
          reported,
          min(pause * 2, @admission_poll_max_ms)
        )
    end
  end

  @doc false
  def background_pass(fun, deferred \\ :ok) do
    case fun.() do
      {:error, %Overloaded{}} ->
        Logger.debug("database overloaded; background pass deferred")
        deferred

      result ->
        result
    end
  rescue
    _error in Overloaded ->
      Logger.debug("database overloaded; background pass deferred")
      deferred

    error in MatchError ->
      if match?({:error, %Overloaded{}}, error.term) do
        Logger.debug("database overloaded; background pass deferred")
        deferred
      else
        reraise error, __STACKTRACE__
      end
  end

  @doc false
  # The refusal itself, or the strict match on a database result that it tripped.
  def overload_error?(%Overloaded{}), do: true
  def overload_error?(%MatchError{term: {:error, %Overloaded{}}}), do: true
  def overload_error?(%CaseClauseError{term: {:error, %Overloaded{}}}), do: true
  def overload_error?(_error), do: false

  @doc false
  # Only the owner tags a transient error after rejecting work or confirming
  # rollback. A caller timeout, or a failed post-commit phase, is not proof.
  def transient_error?(%{retryable: true}), do: true
  def transient_error?(%MatchError{term: {:error, error}}), do: transient_error?(error)
  def transient_error?(%CaseClauseError{term: {:error, error}}), do: transient_error?(error)
  def transient_error?({:badmatch, {:error, error}}), do: transient_error?(error)
  def transient_error?({:case_clause, {:error, error}}), do: transient_error?(error)
  def transient_error?(_), do: false

  defp retryable_rollback(%DeadlineExceeded{} = error), do: %{error | retryable: true}

  defp retryable_rollback(%Error{message: message} = error)
       when message in ["database is locked", "database table is locked"],
       do: %{error | retryable: true}

  defp retryable_rollback(%MatchError{term: {:error, message}} = error)
       when message in ["database is locked", "database table is locked"],
       do: Map.put(error, :retryable, true)

  defp retryable_rollback(error), do: error

  @doc false
  # What a caller is told when its operation met the refusal: nothing is wrong
  # with the request, and the same request can be sent again.
  def overload_refusal,
    do: %{code: "db_overloaded", message: "database overloaded; retry later"}

  @doc false
  def reader(server, sql) do
    if Regex.match?(~r/\A(?:\s|--[^\n]*(?:\n|$)|\/\*[\s\S]*?\*\/)*(SELECT|WITH|EXPLAIN)\b/i, sql) do
      with pid when is_pid(pid) <- GenServer.whereis(server),
           [_ | _] = readers <- :persistent_term.get({__MODULE__, pid}, []) do
        Enum.at(readers, :erlang.phash2(self(), length(readers)))
      else
        _ -> nil
      end
    else
      nil
    end
  end

  @doc false
  def read_query(conn, sql, params) do
    {:ok, run_query(conn, sql, params)}
  rescue
    error -> {:error, error}
  end

  @doc false
  def enable_statement_cache(conn) do
    key = {@statement_cache_key, conn}
    if is_nil(Process.get(key)), do: Process.put(key, %{})
    :ok
  end

  @doc false
  def clear_statement_cache(conn) do
    case Process.delete({@statement_cache_key, conn}) do
      cache when is_map(cache) ->
        release_cached_statements(conn, cache, "statement cache clear")

      _ ->
        :ok
    end

    :ok
  end

  @doc false
  def close_connection(conn, operation) do
    result = Sqlite3.close(conn)
    log_sqlite_cleanup_failure(operation, result)
    result
  end

  @doc false
  def statement_cache_size(conn) do
    case Process.get({@statement_cache_key, conn}) do
      cache when is_map(cache) -> map_size(cache)
      _ -> 0
    end
  end

  ## Client

  # How long a client waits for the owner to answer. Every call here used to
  # take the inherited GenServer default of 5s — not a knob, just what nobody
  # passed. Calls are short (prepared statements, microseconds); this bounds a
  # wedged or deeply queued owner, so it is a ceiling, not a budget.
  #
  # Validated once in `init/1` rather than on this path: the DB client path is
  # hot, and a bad value should stop the owner starting, not surface as a
  # per-call crash.
  # 30s is a conservative queue-plus-execution ceiling for a single serialized
  # runtime owner, not a migration budget. Ecto.Repo uses 15s per query and
  # SqlClient defaults to 30s of network reads (different semantics); our
  # supported transient owner backlog already exceeds GenServer's 5s default.
  # Keep this bounded, configurable ceiling without changing the 5s SQLite
  # lock wait. See docs/migration-timeouts.md for comparisons and limitations.
  @default_call_timeout_ms 30_000

  @doc "Configured client wait for a DB call, ms (`:db_call_timeout_ms`, default 30_000)."
  @spec call_timeout() :: pos_integer()
  def call_timeout do
    Application.get_env(:tightbeam, :db_call_timeout_ms, @default_call_timeout_ms)
  end

  @doc false
  @spec validate_call_timeout!() :: pos_integer()
  def validate_call_timeout! do
    case Application.get_env(:tightbeam, :db_call_timeout_ms, @default_call_timeout_ms) do
      ms when is_integer(ms) and ms > 0 ->
        ms

      bad ->
        raise ArgumentError,
              ":db_call_timeout_ms must be a positive integer of milliseconds, got #{inspect(bad)}"
    end
  end

  @doc "Start the owner. Required: `:path` (SQLite file or `\":memory:\"`). Optional `:name`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Run one SQL statement with params; returns `{:ok, rows}` (rows are positional lists)."
  @spec query(server(), String.t(), [term()]) :: {:ok, [row()]} | {:error, Exception.t()}
  def query(server \\ __MODULE__, sql, params \\ [])

  def query(%{__struct__: Tightbeam.DB.Txn} = txn, sql, params) do
    {:ok, Tightbeam.DB.Txn.q(txn, sql, params)}
  rescue
    error -> {:error, error}
  end

  def query(server, sql, params) do
    observed_call(server, {:query, sql, params}, "db.query", call_timeout())
  end

  @doc false
  def query_for(server, operation, sql, params)
      when operation in ["auth.session_by_cli_token", "wake.due_scan"] do
    case server do
      %{__struct__: Tightbeam.DB.Txn} -> query(server, sql, params)
      _ -> observed_call(server, {:query, sql, params}, operation, call_timeout())
    end
  end

  @doc """
  `query/3` bounded by the caller's monotonic deadline.

  The wait is the SMALLER of the configured call timeout and the time left, so
  an enclosing deadline can only shorten it. Returns `DeadlineExceeded` rather
  than exiting, because a caller holding a deadline has somewhere else to be.
  """
  @spec query_until(server(), String.t(), [term()], integer()) ::
          {:ok, [row()]} | {:error, Exception.t() | term()}
  def query_until(server, sql, params, deadline) when is_integer(deadline) do
    case timeout_until(deadline) do
      :expired ->
        {:error, %DeadlineExceeded{}}

      timeout ->
        try do
          DBObservation.call(server, {:query, sql, params}, "db.query", timeout, :deadline)
        catch
          :exit, {:timeout, _} -> {:error, %DeadlineExceeded{}}
          :exit, reason -> {:error, reason}
        end
    end
  end

  defp timeout_until(deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0, do: :expired, else: min(call_timeout(), remaining)
  end

  @doc "Execute DDL / statements without results."
  @spec execute(server(), String.t()) :: :ok | {:error, term()}
  def execute(server \\ __MODULE__, sql) do
    observed_call(server, {:execute, sql}, "db.execute", call_timeout())
  end

  @doc """
  Run `fun` inside BEGIN IMMEDIATE … COMMIT, in the owner process — THE way to
  make a multi-statement change atomic. `fun` receives a `Txn` handle
  (`q/3`, `exec/2`, `changes/1`). A raise, exit or throw rolls back and
  returns `{:error, exception}`; exits and throws are wrapped in
  `CallbackFailure`. Returns `{:ok, fun_result}` on commit.
  """
  @spec transaction(server(), (Tightbeam.DB.Txn.t() -> result)) ::
          {:ok, result} | {:error, Exception.t()}
        when result: term()
  def transaction(server \\ __MODULE__, fun) when is_function(fun, 1) do
    observed_call(server, {:transaction, fun}, "db.transaction", call_timeout())
  end

  @doc """
  Run a transaction only while the monotonic deadline remains available.

  The deadline is enforced by the DB owner, not only by the caller's wait:
  queued work is rejected before it starts, SQLite lock waits use the remaining
  time, and a callback that overruns is rolled back before commit.
  """
  @spec transaction_until(server(), (Tightbeam.DB.Txn.t() -> result), integer()) ::
          {:ok, result} | {:error, Exception.t() | term()}
        when result: term()
  def transaction_until(server \\ __MODULE__, fun, deadline)
      when is_function(fun, 1) and is_integer(deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, %DeadlineExceeded{retryable: true}}
    else
      try do
        DBObservation.call(
          server,
          {:transaction_until, fun, deadline},
          "db.transaction",
          remaining + 50,
          :deadline
        )
      catch
        :exit, {:timeout, _} -> {:error, %DeadlineExceeded{}}
        :exit, reason -> {:error, reason}
      end
    end
  end

  @doc "Run a read-only snapshot callback on the file-backed reader pool."
  @spec read_transaction(server(), (Tightbeam.DB.Txn.t() -> result)) ::
          {:ok, result} | {:error, Exception.t()}
        when result: term()
  def read_transaction(server \\ __MODULE__, fun) when is_function(fun, 1) do
    if match?(%Migration{}, server) or Process.get(@startup_wait_key) do
      transaction(migration_context(server), fun)
    else
      case reader(server, "SELECT 1") do
        reader when is_pid(reader) ->
          timeout = if waits_for_answer?(), do: :infinity, else: call_timeout()
          Tightbeam.DB.Reader.read_transaction(reader, fun, timeout)

        _ ->
          # Private in-memory databases have no separate connection pool.
          transaction(server, fun)
      end
    end
  end

  @doc """
  `read_transaction/2` for a request path: the callback's result, or a raised
  error. A read that runs out of time on its read connection raises the same
  sanitized `Timeout` a caller's wait for the owner does, so a client is told
  to retry rather than handed a server error.
  """
  @spec read_transaction!(server(), (Tightbeam.DB.Txn.t() -> result)) :: result
        when result: term()
  def read_transaction!(server \\ __MODULE__, fun) when is_function(fun, 1) do
    case read_transaction(server, fun) do
      {:ok, result} -> result
      {:error, error} -> raise_read_error!(error)
    end
  end

  @doc """
  Raise the error a failed `read_transaction/2` returned. A read that ran out
  of time on its read connection becomes the sanitized `Timeout`.
  """
  @spec raise_read_error!(Exception.t() | term()) :: no_return()
  def raise_read_error!(%DeadlineExceeded{}) do
    raise Timeout,
      request_id: DBObservation.request_id(),
      operation: "db.read_transaction",
      effect_kind: "read",
      budget_ms: call_timeout(),
      timeout_source: "reader_deadline",
      effect_state: "none"
  end

  def raise_read_error!(error), do: raise(error)

  @doc """
  Commit one transaction, then run a publication callback after the owner has replied.

  An arity-one callback receives the prepared result in the caller process. Keeping arbitrary
  publication work out of the DB owner means a slow filesystem or Git operation cannot stop
  unrelated callers from being served. An arity-two callback receives the owner's transaction
  handle followed by the prepared result; it runs in a second transaction after the first
  commit. This is the row-commit recognition seam: the callback cannot recursively enter the
  DB owner.

  `after_commit` may instead name a follow-up kind registered by the
  transaction-followup adapter. The commit then stores the kind's facts as data rather
  than a callback, so any later build that knows the kind can replay it, and the caller
  receives the prepared result.

  A caller converting a closure passes the closure with `data_kind: <kind name>`, and
  `data_transitions:` when the closure's transitions come from its result. The
  transaction-followup adapter decides which of the two the commit stores.
  """
  def transaction_then(server \\ __MODULE__, prepare, after_commit)

  def transaction_then(server, prepare, after_commit)
      when is_function(prepare, 1) and (is_function(after_commit) or is_atom(after_commit)) do
    transaction_then(server, prepare, after_commit, [])
  end

  @doc false
  def transaction_then(server, prepare, after_commit, opts)
      when is_function(prepare, 1) and (is_function(after_commit) or is_atom(after_commit)) do
    {prepare, after_commit, opts} =
      owner_adapter!(:transaction_followups).follow_up(prepare, after_commit, opts)

    startup? = match?(%Migration{}, server) or Process.get(@startup_wait_key)
    deadline = if startup?, do: nil, else: System.monotonic_time(:millisecond) + call_timeout()

    result =
      observed_call(
        server,
        if(opts == [],
          do: {:transaction_then, prepare, after_commit},
          else: {:transaction_then, prepare, after_commit, opts}
        ),
        "db.transaction",
        call_timeout()
      )

    owner_adapter!(:transaction_followups).inline_result(
      server,
      result,
      after_commit,
      opts,
      deadline
    )
  end

  @doc false
  def publish_transaction(server, callback) do
    DBObservation.call(
      server,
      {:transaction, callback},
      "db.transaction",
      call_timeout(),
      :publication
    )
  end

  @doc "Atomically check references and hold a monitored archetype-release fence."
  @spec begin_reference_fence(
          server(),
          [String.t()],
          (Tightbeam.DB.Txn.t() -> {:ok, term()} | {:error, term()})
        ) :: {:ok, reference(), term()} | {:error, term()}
  def begin_reference_fence(server \\ __MODULE__, archetypes, check)
      when is_list(archetypes) and is_function(check, 1) do
    DBObservation.call(
      server,
      {:begin_reference_fence, Enum.uniq(archetypes), check, self()},
      "db.reference_fence",
      call_timeout()
    )
  end

  @doc "Release a fence previously returned by begin_reference_fence/3."
  @spec end_reference_fence(server(), reference()) :: :ok
  def end_reference_fence(server \\ __MODULE__, token) when is_reference(token) do
    DBObservation.call(
      server,
      {:end_reference_fence, token},
      "db.reference_fence",
      call_timeout()
    )
  end

  ## Txn handle passed to transaction callbacks (runs inside the owner process)

  require Logger

  defmodule Txn do
    @moduledoc """
    Handle passed to `Tightbeam.DB.transaction/2` callbacks. Runs in the owner
    process — never hold one outside the callback. Errors RAISE (rolling the
    transaction back) rather than returning tuples.
    """
    @type t :: %__MODULE__{
            conn: reference(),
            outbox: reference() | nil,
            outbox_owner: pid() | nil,
            query_trace: term(),
            notice_occurrence: {String.t(), String.t() | nil, reference()} | nil,
            settled_notice_occurrence?: boolean(),
            spare_side_records?: boolean(),
            fenced_archetypes: MapSet.t(),
            deadline: integer() | :infinity
          }
    defstruct [
      :conn,
      :outbox,
      :outbox_owner,
      :query_trace,
      :notice_occurrence,
      settled_notice_occurrence?: false,
      spare_side_records?: false,
      fenced_archetypes: MapSet.new(),
      deadline: :infinity
    ]

    # Two independent guards on one transaction handle. `fenced_archetypes` is
    # reference safety and `deadline` is time; neither reads the other's field
    # and neither changes when the other fires. They are carried together only
    # because a transaction has exactly one handle.
    @doc false
    @spec assert_archetype_available!(t(), String.t()) :: :ok
    def assert_archetype_available!(%__MODULE__{fenced_archetypes: fenced}, archetype)
        when is_binary(archetype) do
      if MapSet.member?(fenced, archetype) do
        raise Tightbeam.DB.ReferenceFenceError, archetypes: [archetype]
      end

      :ok
    end

    @doc false
    def ensure_before_deadline(%__MODULE__{deadline: :infinity}), do: :ok

    def ensure_before_deadline(%__MODULE__{deadline: deadline})
        when is_integer(deadline) do
      if System.monotonic_time(:millisecond) < deadline do
        :ok
      else
        raise Tightbeam.DB.DeadlineExceeded
      end
    end

    @doc false
    def observe_queries(%__MODULE__{} = txn, trace), do: %{txn | query_trace: trace}

    @doc "Queue a nonblocking handoff for this transaction's successful COMMIT."
    def handoff(%__MODULE__{outbox: token, outbox_owner: owner}, server, message)
        when is_reference(token) and owner == self() do
      key = {__MODULE__, :outbox, token}

      case Process.get(key) do
        pending when is_list(pending) ->
          Process.put(key, [{server, message} | pending])
          :ok

        _ ->
          raise ArgumentError, "transaction handoff used outside its live phase"
      end
    end

    def handoff(%__MODULE__{}, _server, _message),
      do: raise(ArgumentError, "transaction handoff used outside its owner")

    @doc false
    def handoff_checkpoint(%__MODULE__{outbox: token, outbox_owner: owner})
        when is_reference(token) and owner == self() do
      {token, Process.get({__MODULE__, :outbox, token})}
    end

    @doc false
    def restore_handoffs(%__MODULE__{outbox: token, outbox_owner: owner}, {token, pending})
        when owner == self() and is_list(pending) do
      Process.put({__MODULE__, :outbox, token}, pending)
      :ok
    end

    @doc """
    Run a step that accompanies a transaction's main result. Its failure rolls
    the transaction back like any other, unless the transaction was told to
    spare side records: then only this step is undone and logged.
    """
    def side_record(%__MODULE__{spare_side_records?: false}, _label, fun), do: fun.()

    def side_record(%__MODULE__{} = txn, label, fun) do
      handoffs = handoff_checkpoint(txn)
      row_commits = Tightbeam.DB.row_commit_checkpoint(txn)
      :ok = exec(txn, "SAVEPOINT side_record")

      try do
        result = fun.()
        :ok = exec(txn, "RELEASE side_record")
        result
      rescue
        error ->
          :ok = exec(txn, "ROLLBACK TO side_record")
          :ok = exec(txn, "RELEASE side_record")
          restore_handoffs(txn, handoffs)
          Tightbeam.DB.restore_row_commits(txn, row_commits)

          Logger.error(
            "#{label} was not recorded: #{Tightbeam.ErrorDiagnostic.safe_log_summary(error)}"
          )

          nil
      end
    end

    @doc "Run one SQL statement inside the transaction; returns rows (positional lists)."
    @spec q(t(), String.t(), [term()]) :: [Tightbeam.DB.row()]
    def q(%__MODULE__{conn: conn, query_trace: trace} = txn, sql, params \\ []) do
      ensure_before_deadline(txn)
      trace_query(trace, sql, params)
      Tightbeam.DB.run_query(conn, sql, params)
    end

    defp trace_query(nil, _sql, _params), do: :ok

    defp trace_query(pid, sql, params) when is_pid(pid) do
      send(pid, {:core_detail_trace, {:sql_query, sql, params}})
      :ok
    end

    defp trace_query(trace, sql, params) when is_function(trace, 1) do
      trace.({:sql_query, sql, params})
      :ok
    end

    @doc "Execute a statement without results inside the transaction."
    @spec exec(t(), String.t()) :: :ok
    def exec(%__MODULE__{conn: conn} = txn, sql) do
      ensure_before_deadline(txn)
      Tightbeam.DB.execute_sql!(conn, sql)
    end

    @doc "Rows changed by the last statement — the CAS check for guarded UPDATEs."
    @spec changes(t()) :: non_neg_integer()
    def changes(%__MODULE__{conn: conn} = txn) do
      ensure_before_deadline(txn)
      {:ok, n} = Sqlite3.changes(conn)
      n
    end
  end

  @doc false
  def record_row_commit(%Txn{conn: conn}, transition) when is_map(transition) do
    key = row_commit_key(conn)
    Process.put(key, [transition | Process.get(key, [])])
    :ok
  end

  @doc false
  def row_commit_checkpoint(%Txn{conn: conn}), do: Process.get(row_commit_key(conn), [])

  @doc false
  def restore_row_commits(%Txn{conn: conn}, checkpoint) do
    Process.put(row_commit_key(conn), checkpoint)
    :ok
  end

  @doc false
  # Record transitions ahead of the ones this commit has recorded so far: the
  # order Tightbeam.Wakes.row_commit_in_txn/2 gives an explicit list.
  def record_row_commits_ahead(%Txn{} = txn, transitions) do
    recorded = take_row_commits(txn)
    Enum.each(List.wrap(transitions) ++ recorded, &record_row_commit(txn, &1))
  end

  @doc false
  def take_row_commits(%Txn{conn: conn}) do
    key = row_commit_key(conn)
    transitions = key |> Process.get([]) |> Enum.reverse()
    Process.put(key, [])
    transitions
  end

  ## Server

  @doc false
  def prepare_schema(server, tour_birth? \\ false),
    do: observed_call(server, {:prepare_schema, tour_birth?}, "schema.ensure", call_timeout())

  @doc false
  def finish_schema(server),
    do: observed_call(server, :finish_schema, "schema.ensure", call_timeout())

  defp call(%Migration{server: server}, request) do
    operation = if is_tuple(request), do: elem(request, 0), else: request
    started = System.monotonic_time(:millisecond)
    Logger.info("database startup call #{operation}: begin")
    request_id = :gen_server.send_request(server, request)
    result = await_startup_reply(request_id, operation, started)
    elapsed = System.monotonic_time(:millisecond) - started
    outcome = if match?({:error, _}, result), do: "failed", else: "finished"
    Logger.info("database startup call #{operation}: #{outcome} elapsed_ms=#{elapsed}")
    result
  end

  defp await_startup_reply(request_id, operation, started) do
    case :gen_server.wait_response(request_id, @startup_progress_ms) do
      {:reply, reply} ->
        reply

      :timeout ->
        elapsed = System.monotonic_time(:millisecond) - started
        Logger.info("database startup call #{operation}: still waiting elapsed_ms=#{elapsed}")
        await_startup_reply(request_id, operation, started)

      {:error, {reason, server}} ->
        exit({reason, {:gen_server, :call, [server, :redacted, :infinity]}})
    end
  end

  defp call(server, request), do: GenServer.call(server, request, call_timeout())

  # Current 0.1.9 schema bootstrap passes this explicit context through query,
  # DDL, and schema calls. Preserve its unbounded migration wait and logging;
  # only ordinary runtime owner calls use the diagnostic envelope.
  defp observed_call(server, request, _operation, _budget)
       when is_struct(server, Migration),
       do: call(server, request)

  defp observed_call(server, request, operation, budget) do
    if Process.get(@startup_wait_key) do
      call(migration_context(server), request)
    else
      reply = DBObservation.call(server, request, operation, budget)
      unsent? = DBObservation.take_unsent_refusal()

      # A refused call was never sent. Owed work asks again once the queue has
      # room; every other caller is handed the refusal.
      if unsent? and owed_work?() and match?({:error, %Overloaded{}}, reply) and
           await_admission(server, operation),
         do: observed_call(server, request, operation, budget),
         else: reply
    end
  end

  @doc """
  Run a schema migration in the DB owner without the runtime client deadline.

  Migrations are serialized, transactional work whose duration is determined by
  the database size. They must not be sent through the ordinary bounded runtime
  calls: a caller timeout can leave the owner finishing the transaction while a
  cleanup call waits behind it and reports the wrong phase. The SQLite
  `busy_timeout` remains the connection's lock-wait bound; this `:infinity`
  applies only to the caller waiting for this migration result.

  Primary references: `GenServer.call/3` timeout semantics
  (https://www.erlang.org/doc/apps/stdlib/gen_server.html#call/3) and SQLite's
  `busy_timeout` pragma (https://sqlite.org/pragma.html#pragma_busy_timeout) and
  `ignore_check_constraints` pragma
  (https://sqlite.org/pragma.html#pragma_ignore_check_constraints).
  """
  @spec migration_transaction(
          server(),
          atom(),
          [String.t()],
          [String.t()],
          (Tightbeam.DB.Txn.t() -> result)
        ) :: {:ok, result} | {:error, Exception.t()}
        when result: term()
  def migration_transaction(server, label, before, restore, fun)
      when is_atom(label) and is_list(before) and is_list(restore) and is_function(fun, 1) do
    call(migration_context(server), {:migration_transaction, label, before, restore, fun})
  end

  @doc false
  def assert_base_admitted!(server, base) do
    case observed_call(
           server,
           {:assert_base_admitted, base},
           "schema.ensure",
           call_timeout()
         ) do
      :ok -> :ok
      {:error, error} -> raise error
    end
  end

  defp owner_adapter!(name) do
    :tightbeam
    |> Application.get_env(:db_owner_adapters, @default_owner_adapters)
    |> Keyword.fetch!(name)
  end

  defp admission_adapter do
    Application.get_env(:tightbeam, :db_admission_adapter, @default_admission_adapter)
  end

  @impl true
  def init(opts) do
    # Before the connection: a bad call timeout stops this owner starting, which
    # under the tree's rest_for_one ordering stops the boot, rather than
    # crashing the first caller that happens to need the DB.
    _ = validate_call_timeout!()

    # An orderly stop reaches the owner as its supervisor's exit signal. A
    # process that does not trap exits dies on that signal without running
    # terminate/2, so its connections were only closed later by garbage
    # collection, in no set order. When a read-only reader closed last, SQLite
    # could not checkpoint, and the write-ahead log was left behind after every
    # stop. Trapping exits makes the supervisor's stop run terminate/2.
    Process.flag(:trap_exit, true)

    path = Keyword.fetch!(opts, :path)
    {path, admission} = prepare_persistent_admission!(path, opts)

    if admission do
      _ = admission_adapter().revalidate!(admission)
      File.mkdir_p!(admission.base)
    end

    {:ok, conn} = Sqlite3.open(path)

    try do
      for pragma <- [
            "PRAGMA journal_mode=WAL",
            "PRAGMA foreign_keys=ON",
            "PRAGMA synchronous=NORMAL",
            "PRAGMA busy_timeout=5000"
          ] do
        execute_sql!(conn, pragma)
      end

      :ok = load_topline_unicode(conn)

      if path == ":memory:",
        do: :ok = owner_adapter!(:transaction_followups).ensure_sqlite_schema(conn)

      {:ok, retry} = owner_adapter!(:transaction_followups).start_link(self(), path == ":memory:")
      audits = start_audits(path)
      readers = open_readers(path)
      :persistent_term.put({__MODULE__, self()}, readers)
      :ok = Tightbeam.DBOwnerWatchdog.start(self())

      {:ok,
       %{
         conn: conn,
         readers: readers,
         retry: retry,
         audits: audits,
         admission: admission,
         reference_fences: %{}
       }}
    rescue
      error ->
        :ok = Sqlite3.close(conn)
        reraise error, __STACKTRACE__
    end
  end

  defp start_audits(":memory:"), do: nil

  defp start_audits(_path) do
    {:ok, audits} = owner_adapter!(:audit_worker).start_link(self())
    audits
  end

  defp open_readers(":memory:"), do: []

  defp open_readers(path) do
    Enum.map(1..4, fn _ ->
      {:ok, reader} = Tightbeam.DB.Reader.start_link(path)
      reader
    end)
  end

  defp prepare_persistent_admission!(":memory:", _opts), do: {":memory:", nil}

  defp prepare_persistent_admission!(path, opts) when is_binary(path) do
    if String.starts_with?(path, "file:") or Path.basename(path) != "state.db",
      do: raise(ArgumentError, "persistent DB requires a canonical base/state.db path")

    guard = admission_adapter()
    base = guard.canonical!(Path.dirname(Path.expand(path)))

    payload =
      opts
      |> Keyword.get(:payload_root, Application.app_dir(:tightbeam))
      |> guard.canonical!()

    inputs = Keyword.fetch!(opts, :guard_inputs)

    unless Keyword.keyword?(inputs) and Enum.all?(Keyword.keys(inputs), &(&1 == :transition)),
      do: raise(ArgumentError, "guard inputs accept only an exact transition")

    admission = guard.prepare!(base, Keyword.put(inputs, :payload_root, payload))
    {Path.join(base, "state.db"), admission}
  end

  @impl true
  def terminate(reason, %{conn: conn, readers: readers, retry: retry, audits: audits}) do
    for child <- [retry, audits], is_pid(child) do
      Process.unlink(child)
      Process.exit(child, worker_exit_reason(reason))
    end

    Enum.each(owner_adapter!(:owner_registrations), &:persistent_term.erase({&1, self()}))
    :persistent_term.erase({__MODULE__, self()})
    Tightbeam.DBOwnerWatchdog.stop(self())
    Enum.each(readers, &GenServer.stop/1)
    :ok = clear_statement_cache(conn)
    checkpoint_on_stop(conn)
    # close_v2 may defer destruction until remaining statements finalize.
    # Abnormal process death uses the same Exqlite resource destructor.
    close_connection(conn, "database owner close")
    :ok
  end

  # A failed owner stops its workers with its own reason, as their link did
  # before the owner trapped exits; any other stop shuts them down.
  defp worker_exit_reason(reason) when reason in [:normal, :shutdown], do: :shutdown
  defp worker_exit_reason({:shutdown, _}), do: :shutdown
  defp worker_exit_reason(reason), do: reason

  # The readers are closed by now, so the checkpoint can fold the whole
  # write-ahead log into the database file and empty it. A connection outside
  # the gateway that is still reading the log keeps the checkpoint from
  # finishing. The stop does not wait for it: the log is kept, and the next
  # open replays it, so no committed data is lost.
  defp checkpoint_on_stop(conn) do
    with :ok <- Sqlite3.execute(conn, "PRAGMA busy_timeout=0"),
         {:ok, [[0, _log_frames, _checkpointed]]} <-
           read_query(conn, "PRAGMA wal_checkpoint(TRUNCATE)", []) do
      :ok
    else
      {:ok, [[_busy, log_frames, checkpointed]]} ->
        Logger.warning(
          "database stop checkpoint incomplete: another connection is still reading the " <>
            "write-ahead log (#{checkpointed} of #{log_frames} frames checkpointed); " <>
            "the log is kept and replayed on the next start"
        )

      {:error, _reason} = failure ->
        Logger.warning(
          "database stop checkpoint failed: #{sqlite_failure_class(failure)}; " <>
            "the write-ahead log is kept and replayed on the next start"
        )
    end
  end

  @impl true
  def handle_call({:db_call, envelope, payload}, from, state) do
    # Delegate to the existing handler so admission, fences, deadlines and all
    # state transitions retain their current owner and ordering (R2/R3).
    DBObservation.server(envelope, 5_000, fn ->
      with_deadline(
        envelope.deadline,
        fn ->
          handle_call(payload, from, state)
        end,
        state
      )
    end)
  end

  defp observed_transaction(callback, state, run) do
    case DBObservation.transaction_metadata(callback) do
      {:ok, envelope, original_callback} ->
        # The callback names the code that holds the owner for a slow-statement
        # report. Only its module and function name are kept, never the closure.
        envelope = Map.put(envelope, :callback, DBObservation.callback_name(original_callback))

        DBObservation.server(envelope, 5_000, fn ->
          with_deadline(envelope.deadline, fn -> run.(original_callback) end, state)
        end)

      :none ->
        run.(callback)
    end
  end

  defp with_deadline(deadline, fun, state) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:reply, {:error, %DeadlineExceeded{retryable: true}}, state}
    else
      previous = Process.put(@deadline_key, deadline)

      try do
        fun.()
      after
        if previous, do: Process.put(@deadline_key, previous), else: Process.delete(@deadline_key)
      end
    end
  end

  def handle_call({:assert_base_admitted, base}, _from, state) do
    unless state.admission && admission_adapter().canonical!(base) == state.admission.base,
      do: raise(ArgumentError, "startup requires this base's persistent DB admission")

    :ok = admission_adapter().validate_owned_files!(state.admission)
    {:reply, :ok, state}
  rescue
    error -> {:reply, {:error, error}, state}
  end

  def handle_call(:finish_schema, _from, %{admission: nil, conn: conn} = state) do
    :ok = enable_statement_cache(conn)
    {:reply, :ok, state}
  end

  def handle_call(:finish_schema, _from, %{conn: conn, admission: admission} = state) do
    rows = run_query(conn, "SELECT shape FROM schema_stamp", [])
    current = admission_adapter().publish_marker!(admission, rows)
    :ok = enable_statement_cache(conn)
    {:reply, :ok, %{state | admission: current}}
  rescue
    error -> {:reply, {:error, error}, state}
  end

  def handle_call(
        {:prepare_schema, tour_birth?},
        _from,
        %{conn: conn, admission: admission} = state
      ) do
    execute_sql!(conn, "BEGIN IMMEDIATE")

    try do
      if admission && admission.stamp != :fresh do
        rows = run_query(conn, "SELECT shape FROM schema_stamp", [])

        unless rows == admission.stamp,
          do:
            raise(Tightbeam.Schema.ShapeError, message: "schema changed after guarded inspection")

        :ok = Tightbeam.Schema.qualify_guard_stamp!(admission.decision, rows)
      end

      fresh_tour? =
        tour_birth? and match?(%{stamp: :fresh}, admission) and
          run_query(
            conn,
            "SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1",
            []
          ) == []

      :ok =
        execute_sql!(conn, """
        CREATE TABLE IF NOT EXISTS schema_stamp (
          shape TEXT PRIMARY KEY,
          stampedAt INTEGER NOT NULL
        );
        """)

      if fresh_tour? do
        :ok = Tightbeam.Schema.record_fresh_tour_birth_in_txn(%Txn{conn: conn})
      end

      execute_sql!(conn, "COMMIT")
      {:reply, :ok, state}
    rescue
      error ->
        rollback_with_diagnostic!(conn, "schema preparation", cleanup_class(:error, error))
        {:reply, {:error, error}, state}
    end
  end

  def handle_call(
        {:migration_transaction, label, before, restore, fun},
        _from,
        %{conn: conn} = state
      ) do
    Logger.info("database migration #{label}: begin")
    Process.put(row_commit_key(conn), [])

    result =
      try do
        :ok = execute_migration_pragmas(conn, before)
        commit_phase(conn, fun, fenced_archetypes(state))
      rescue
        error -> {:error, error}
      after
        Process.delete(row_commit_key(conn))
      end

    case restore_migration_pragmas(conn, restore) do
      [] ->
        outcome = if match?({:ok, _}, result), do: "committed", else: "failed"
        Logger.info("database migration #{label}: #{outcome}; runtime checks restored")
        {:reply, result, state}

      errors ->
        primary =
          case result do
            {:error, error} ->
              primary_class = cleanup_class(:error, error)

              Logger.warning(
                "migration PRAGMA restoration failed after transaction failure: #{primary_class}"
              )

              Exception.message(error)

            {:ok, _} ->
              "transaction committed"
          end

        error = %Error{
          message: "migration #{label}: #{primary}; pragma restoration failed: #{inspect(errors)}"
        }

        # Never reuse a connection whose enforcement state could not be restored.
        # Preserve the primary failure alongside the cleanup failure.
        {:stop, error, {:error, error}, state}
    end
  end

  def handle_call({:query, sql, params}, _from, %{conn: conn} = state) do
    reply =
      if DBObservation.audit_active?() do
        commit_phase(conn, fn txn -> Txn.q(txn, sql, params) end, fenced_archetypes(state))
      else
        {:ok, run_query(conn, sql, params)}
      end

    {:reply, reply, state}
  rescue
    e -> {:reply, {:error, e}, state}
  end

  def handle_call({:execute, sql}, _from, %{conn: conn} = state) do
    reply =
      if DBObservation.audit_active?() do
        case commit_phase(conn, fn _ -> execute_sql!(conn, sql) end, fenced_archetypes(state)) do
          {:ok, :ok} -> :ok
          error -> error
        end
      else
        execute_sql(conn, sql)
      end

    {:reply, reply, state}
  end

  def handle_call({:transaction, fun}, _from, %{conn: conn} = state) do
    observed_transaction(fun, state, fn callback ->
      Process.put(row_commit_key(conn), [])

      try do
        {:reply, commit_phase(conn, callback, fenced_archetypes(state)), state}
      after
        Process.delete(row_commit_key(conn))
      end
    end)
  end

  def handle_call({:transaction_until, fun, deadline}, _from, %{conn: conn} = state) do
    observed_transaction(fun, state, fn callback ->
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        DBObservation.sqlite_budget(nil)
        {:reply, {:error, %DeadlineExceeded{retryable: true}}, state}
      else
        DBObservation.sqlite_budget(max(remaining, 1))
        execute_sql!(conn, "PRAGMA busy_timeout=#{max(remaining, 1)}")
        Process.put(row_commit_key(conn), [])

        try do
          {:reply, commit_phase(conn, callback, fenced_archetypes(state), deadline), state}
        after
          Process.delete(row_commit_key(conn))
          restored = execute_sql(conn, "PRAGMA busy_timeout=5000")
          if restored != :ok, do: DBObservation.cleanup_failure(restored)
        end
      end
    end)
  end

  def handle_call(
        {:transaction_then, prepare, after_commit},
        from,
        state
      ) do
    handle_call({:transaction_then, prepare, after_commit, []}, from, state)
  end

  def handle_call(
        {:transaction_then, prepare, after_commit, opts},
        _from,
        %{conn: conn} = state
      )
      when is_function(after_commit) or is_atom(after_commit) do
    observed_transaction(prepare, state, fn callback ->
      Process.put(row_commit_key(conn), [])

      try do
        reply =
          commit_phase(
            conn,
            fn txn ->
              result = callback.(txn)
              transitions = take_row_commits(txn)

              owner_adapter!(:transaction_followups).record(
                txn,
                after_commit,
                result,
                transitions,
                opts
              )
            end,
            fenced_archetypes(state),
            nil,
            Keyword.get(opts, :rollback_receipt, false)
          )

        {:reply, reply, state}
      after
        Process.delete(row_commit_key(conn))
      end
    end)
  end

  def handle_call(
        {:begin_reference_fence, archetypes, check, owner},
        _from,
        %{conn: conn, reference_fences: fences} = state
      ) do
    case overlapping_fences(fences, archetypes) do
      [] ->
        case fence_check_phase(conn, check, fenced_archetypes(state)) do
          {:ok, result} ->
            token = make_ref()
            monitor = Process.monitor(owner)

            fence = %{archetypes: MapSet.new(archetypes), owner: owner, monitor: monitor}

            {:reply, {:ok, token, result},
             %{state | reference_fences: Map.put(fences, token, fence)}}

          {:error, error} ->
            {:reply, {:error, error}, state}
        end

      overlapping ->
        {:reply, {:error, %ReferenceFenceError{archetypes: overlapping}}, state}
    end
  end

  def handle_call(
        {:end_reference_fence, token},
        {owner, _tag},
        %{reference_fences: fences} = state
      ) do
    case Map.get(fences, token) do
      %{owner: ^owner, monitor: monitor} ->
        Process.demonitor(monitor, [:flush])
        {:reply, :ok, %{state | reference_fences: Map.delete(fences, token)}}

      nil ->
        {:reply, :ok, state}

      _fence ->
        {:reply, {:error, :not_fence_owner}, state}
    end
  end

  @impl true
  def handle_cast({:dispatch_audit, record, deadline}, %{conn: conn} = state) do
    case commit_phase(conn, record, fenced_archetypes(state), deadline) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.warning("dispatch audit could not be recorded: #{audit_failure_summary(error)}")
    end

    {:noreply, state}
  end

  @doc false
  def audit_failure_summary(%CallbackFailure{kind: kind, diagnostic: diagnostic}) do
    ErrorDiagnostic.log_summary(kind, get_in(diagnostic, ["cause", "reason"]))
  end

  def audit_failure_summary(error), do: ErrorDiagnostic.log_summary(:error, error)

  # The owner traps exits only so an orderly stop runs terminate/2. A linked
  # reader or worker that fails still stops the owner with its reason, as the
  # link did before; a normal exit is ignored, as it was before. A failed reader
  # is dropped first so terminate/2 does not try to stop it again.
  @impl true
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, state),
    do: {:stop, reason, %{state | readers: List.delete(state.readers, pid)}}

  def handle_info({:DOWN, monitor, :process, owner, _reason}, %{reference_fences: fences} = state) do
    fences =
      Enum.reduce(fences, fences, fn {token, fence}, acc ->
        if fence.monitor == monitor and fence.owner == owner,
          do: Map.delete(acc, token),
          else: acc
      end)

    {:noreply, %{state | reference_fences: fences}}
  end

  defp row_commit_key(conn), do: {__MODULE__, :row_commits, conn}

  defp execute_migration_pragmas(conn, statements) do
    Enum.each(statements, fn statement -> :ok = Sqlite3.execute(conn, statement) end)
    :ok
  end

  defp restore_migration_pragmas(conn, statements) do
    Enum.flat_map(statements, fn statement ->
      case Sqlite3.execute(conn, statement) do
        :ok -> []
        error -> [{statement, error}]
      end
    end)
  end

  @commit_phase_key {__MODULE__, :commit_phase}

  # Each real transaction owns a distinct queue. Invalidate it before sending
  # casts; later recognition failure cannot undo the first committed phase.
  # Runtime calls inherit their caller's absolute deadline. Explicit deadlines
  # can shorten it; migration callbacks retain an unbounded transaction handle.
  defp commit_phase(conn, fun, fenced_archetypes, deadline \\ nil, rollback_receipt \\ false) do
    deadline =
      case {deadline, Process.get(@deadline_key, :infinity)} do
        {nil, inherited} -> inherited
        {explicit, :infinity} -> explicit
        {explicit, inherited} -> min(explicit, inherited)
      end

    token = make_ref()
    key = {Txn, :outbox, token}
    Process.put(key, [])

    txn = %Txn{
      conn: conn,
      outbox: token,
      outbox_owner: self(),
      fenced_archetypes: fenced_archetypes,
      deadline: deadline
    }

    previous_phase = Process.get(@commit_phase_key)
    Process.put(@commit_phase_key, :before_begin)

    outcome =
      try do
        # Before BEGIN, so an already-spent deadline never opens a transaction.
        # This raise is why the outer rescue below exists: there is nothing to
        # roll back yet.
        Txn.ensure_before_deadline(txn)
        Process.put(@commit_phase_key, :begin)
        execute_sql!(conn, "BEGIN IMMEDIATE")

        try do
          if Application.get_env(:tightbeam, :row_reaction_work_item_state_capture, false),
            do: owner_adapter!(:row_capture).begin_in_txn(txn)

          Process.put(@commit_phase_key, :callback)

          changes_before =
            if DBObservation.audit_active?(), do: Txn.q(txn, "SELECT total_changes()")

          result = DBObservation.callback(fn -> invoke_callback(fun, txn) end)

          if changes_before do
            changes_after = Txn.q(txn, "SELECT total_changes()")
            DBObservation.audit_in_txn(txn, changes_after != changes_before)
          end

          # The capture owner is composed above DB. Its TEMP staging belongs to
          # this transaction and must settle before the source COMMIT.
          if Application.get_env(:tightbeam, :row_reaction_work_item_state_capture, false),
            do: owner_adapter!(:row_capture).drain_in_txn(txn, DBObservation.envelope())

          Process.put(@commit_phase_key, :before_commit)
          Txn.ensure_before_deadline(txn)
          Process.put(@commit_phase_key, :commit)
          execute_sql!(conn, "COMMIT")
          {:committed, result, Enum.reverse(Process.get(key))}
        rescue
          error ->
            origin_stacktrace = __STACKTRACE__
            failed_phase = Process.get(@commit_phase_key)

            # Not `:ok =`: under a deadline the busy_timeout is the remaining
            # time, so ROLLBACK can itself fail, and asserting on it would
            # replace the real error with a MatchError.
            #
            # But the result may not be DISCARDED either. This is the only place
            # that learns the connection was not restored, and the tuple below
            # asserts a rollback that may not have happened. Say so, and still
            # return the real error.
            Process.put(@commit_phase_key, :rollback)

            case execute_sql(conn, "ROLLBACK") do
              :ok ->
                reason =
                  caller_error(error, failed_phase, origin_stacktrace) |> retryable_rollback()

                reason =
                  if rollback_receipt,
                    do: %RolledBack{reason: reason, phase: failed_phase},
                    else: reason

                {:rolled_back, reason}

              other ->
                DBObservation.cleanup_failure(other)
                log_rollback_failure(other)

                cleanup = DBObservation.cleanup_failure_diagnostic(other)

                {:rolled_back, caller_error(error, failed_phase, origin_stacktrace, cleanup)}
            end
        end
      rescue
        error ->
          phase = Process.get(@commit_phase_key)
          reason = caller_error(error, phase, __STACKTRACE__)

          reason =
            if phase in [:before_begin, :begin], do: retryable_rollback(reason), else: reason

          reason =
            if rollback_receipt and phase in [:before_begin, :begin],
              do: %NotStarted{reason: reason},
              else: reason

          {:rolled_back, reason}
      after
        Process.delete(key)
        restore_commit_phase(previous_phase)
      end

    case outcome do
      {:committed, result, handoffs} ->
        Enum.each(handoffs, &deliver_handoff/1)
        {:ok, result}

      {:rolled_back, error} ->
        {:error, error}
    end
  end

  defp invoke_callback(fun, txn) do
    fun.(txn)
  catch
    kind, reason when kind in [:exit, :throw] ->
      Logger.error("database transaction callback failed (#{kind})")

      raise CallbackFailure,
        kind: kind,
        diagnostic: ErrorDiagnostic.caught(kind, reason, __STACKTRACE__, [])
  end

  defp caller_error(error, phase, stacktrace, cleanup \\ nil) do
    existing_diagnostic = Map.get(error, :diagnostic) || Map.get(error, "diagnostic")
    facts = [operation: "db.transaction", origin: "db_owner"]
    facts = if is_atom(phase), do: facts ++ [phase: Atom.to_string(phase)], else: facts

    facts =
      case existing_diagnostic do
        node when is_map(node) -> facts ++ [cause: node]
        nil -> facts
        other -> facts ++ [reason_cause: other]
      end

    diagnostic = ErrorDiagnostic.exception(error, stacktrace, facts)
    diagnostic = if cleanup, do: Map.put(diagnostic, "cleanup", cleanup), else: diagnostic
    ErrorDiagnostic.put(error, diagnostic)
  end

  defp log_rollback_failure(result) do
    case sqlite_failure_class(result) do
      nil -> Logger.error("transaction rollback failed")
      result_class -> Logger.error("transaction rollback failed (#{result_class})")
    end
  end

  defp rollback_with_diagnostic!(conn, operation, primary_class) do
    execute_sql!(conn, "ROLLBACK")
  catch
    kind, reason ->
      rollback_class =
        case reason do
          %MatchError{term: result} -> sqlite_failure_class(result) || cleanup_class(kind, reason)
          _ -> cleanup_class(kind, reason)
        end

      Logger.warning(
        "#{operation} rollback failed: primary #{primary_class}, rollback #{rollback_class}"
      )

      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp restore_commit_phase(nil), do: Process.delete(@commit_phase_key)
  defp restore_commit_phase(phase), do: Process.put(@commit_phase_key, phase)

  defp deliver_handoff({server, message}) do
    GenServer.cast(server, message)
  catch
    kind, reason ->
      # A transport failure is not a database rollback or a consumer receipt.
      Logger.error(
        "post-commit handoff transport failed: #{ErrorDiagnostic.log_summary(kind, reason)}"
      )

      :ok
  end

  defp fenced_archetypes(%{reference_fences: fences}) do
    Enum.reduce(fences, MapSet.new(), fn {_token, fence}, acc ->
      MapSet.union(acc, fence.archetypes)
    end)
  end

  defp overlapping_fences(fences, archetypes) do
    wanted = MapSet.new(archetypes)

    fences
    |> Enum.flat_map(fn {_token, fence} ->
      MapSet.to_list(MapSet.intersection(wanted, fence.archetypes))
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp fence_check_phase(conn, check, fenced_archetypes) do
    execute_sql!(conn, "BEGIN IMMEDIATE")

    try do
      result =
        DBObservation.callback(fn ->
          invoke_callback(check, %Txn{
            conn: conn,
            fenced_archetypes: fenced_archetypes,
            deadline: Process.get(@deadline_key, :infinity)
          })
        end)

      case result do
        {:ok, value} ->
          execute_sql!(conn, "COMMIT")
          {:ok, value}

        {:error, reason} ->
          primary_class = ErrorDiagnostic.log_summary(:error, reason)
          rollback_with_diagnostic!(conn, "reference fence check", "rejected (#{primary_class})")
          {:error, reason}

        other ->
          rollback_with_diagnostic!(
            conn,
            "reference fence check",
            "invalid_reference_fence_check"
          )

          {:error, {:invalid_reference_fence_check, other}}
      end
    rescue
      error ->
        rollback_with_diagnostic!(conn, "reference fence check", cleanup_class(:error, error))
        {:error, error}
    end
  end

  @doc false
  def run_query(conn, sql, params) do
    DBObservation.sqlite(sql, fn -> run_query_measured(conn, sql, params) end)
  end

  @doc false
  def execute_sql(conn, sql), do: DBObservation.sqlite(sql, fn -> Sqlite3.execute(conn, sql) end)

  @doc false
  def execute_sql!(conn, sql),
    do: DBObservation.sqlite(sql, fn -> :ok = Sqlite3.execute(conn, sql) end)

  defp run_query_measured(conn, sql, params) do
    {stmt, cached?} = prepare_statement(conn, sql)

    try do
      bound = Sqlite3.bind(stmt, params)

      DBObservation.sqlite_error(bound, fn ->
        case bound do
          :ok -> :ok
          {:error, reason} -> raise Error, message: to_string(reason)
        end
      end)

      collect(conn, stmt, [])
    after
      unless cached? do
        log_sqlite_cleanup_failure("uncached statement release", Sqlite3.release(conn, stmt))
      end
    end
  end

  defp log_sqlite_cleanup_failure(_operation, :ok), do: :ok

  defp log_sqlite_cleanup_failure(operation, failure) do
    cause = sqlite_failure_class(failure) || "unexpected result"
    Logger.warning("#{operation} failed: #{cause}")
  end

  defp sqlite_failure_class({:error, reason} = failure),
    do: DBObservation.sqlite_class(failure) || ErrorDiagnostic.log_summary(:error, reason)

  defp sqlite_failure_class(failure), do: DBObservation.sqlite_class(failure)

  defp release_cached_statements(conn, cache, operation) do
    Enum.each(Map.values(cache), fn stmt ->
      log_sqlite_cleanup_failure(operation, Sqlite3.release(conn, stmt))
    end)
  end

  defp prepare_statement(conn, sql) do
    key = {@statement_cache_key, conn}

    case Process.get(key) do
      cache when is_map(cache) ->
        case Map.fetch(cache, sql) do
          {:ok, stmt} ->
            {stmt, true}

          :error when map_size(cache) < @statement_cache_limit ->
            {:ok, stmt} = Sqlite3.prepare(conn, sql)
            Process.put(key, Map.put(cache, sql, stmt))
            {stmt, true}

          :error ->
            Process.put(key, %{})
            release_cached_statements(conn, cache, "statement cache eviction")
            {:ok, stmt} = Sqlite3.prepare(conn, sql)
            Process.put(key, %{sql => stmt})
            {stmt, true}
        end

      _ ->
        {:ok, stmt} = Sqlite3.prepare(conn, sql)
        {stmt, false}
    end
  end

  defp collect(conn, stmt, acc) do
    result = Sqlite3.step(conn, stmt)

    DBObservation.sqlite_error(result, fn ->
      case result do
        {:row, row} -> collect(conn, stmt, [row | acc])
        :done -> Enum.reverse(acc)
        {:error, reason} -> raise Error, message: to_string(reason)
      end
    end)
  end

  @doc false
  def load_topline_unicode(conn) do
    extension = if match?({:unix, :darwin}, :os.type()), do: ".dylib", else: ".so"
    path = Application.app_dir(:tightbeam, "priv/topline_unicode#{extension}")
    :ok = Sqlite3.enable_load_extension(conn, true)

    load =
      try do
        [[nil]] =
          run_query(conn, "SELECT load_extension(?1, 'sqlite3_topline_unicode_init')", [path])

        :ok
      catch
        kind, reason -> {:failed, kind, reason, __STACKTRACE__}
      end

    try do
      :ok = Sqlite3.enable_load_extension(conn, false)
    catch
      kind, reason ->
        case load do
          {:failed, load_kind, load_reason, _stacktrace} ->
            load_cause = ErrorDiagnostic.log_summary(load_kind, load_reason)
            disable_cause = ErrorDiagnostic.log_summary(kind, reason)

            Logger.warning(
              "SQLite extension load and disable both failed: load #{load_cause}, disable #{disable_cause}"
            )

          :ok ->
            :ok
        end

        :erlang.raise(kind, reason, __STACKTRACE__)
    end

    case load do
      :ok -> :ok
      {:failed, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp cleanup_class(_kind, %{__exception__: true, __struct__: type}), do: inspect(type)
  defp cleanup_class(kind, _reason), do: Atom.to_string(kind)
end
