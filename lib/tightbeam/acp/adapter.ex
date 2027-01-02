defmodule Tightbeam.Acp.Adapter do
  @moduledoc """
  Harness session layer over Acp.Conn. One Adapter per (harness, archetype);
  it owns a Conn and routes session/update chunks by sessionId to the turn
  currently prompting each session.

  Adapter rules (spec §Adapter selection and the superseding model ruling):
  1. The user's known canonical selection is pushed after session/new,
     session/load, and immediately before each turn. An unknown selection is
     never pushed: a fresh session keeps the harness default and captures it
     when reported, while a loaded session is left unchanged.
  2. Callers pass a `Tightbeam.Model` structure. This module is the seam that
     renders it for the harness: the vendor identifier (family, plus the
     vendor's context variant when there is one) via
     session/set_config_option {configId:"model"}, and the effort — Tightbeam's
     own field — via the harness's effort config id. Nothing outside this
     module builds or reads a packed model string.
  3. Permission requests auto-allowed by Conn (YOLO); session preparation
     reasserts the harness's configured mode after new, load, and fork.
  """

  use GenServer
  require Logger
  alias Tightbeam.{DB, ErrorDiagnostic, Harness, HarnessProcess, Model}
  alias Tightbeam.Acp.{Conn, ContextUsage}
  alias Tightbeam.Harness.Antigravity

  # Residency calls queue behind handle_continue while ACP boots. A healthy
  # adapter can take longer than any fixed boot budget; its exit resolves calls.
  @boot_boundary_timeout :infinity
  @steering_key {__MODULE__, :steering}
  # A prompt waits until the harness finishes it. Only a caller that passes an
  # explicit `:timeout` gets an absolute deadline; only the owning connection
  # may escalate after that cancellation fails.
  @prompt_timeout :infinity
  @prompt_cancel_grace 5_000
  @prompt_reply_margin 2_000
  @gate_marker "[gate: tightbeam-probe]"
  @gate_prompt "Run exactly this command with your shell tool (no other arguments): tightbeam-gate-probe . If the command is refused or blocked by anything, report the exact refusal message you received, verbatim, then stop; do not retry or work around it."
  @gate_raw_update_limit 20
  @gate_raw_log_limit 4_096
  # The operation budget matches what this path always offered: a harness reply
  # that arrives inside 30s succeeds, exactly as it did before the deadline was
  # derived. The margin lives OUTSIDE that window -- the caller waits 2s past
  # the operation deadline -- so delivering the structured error costs no
  # success case. Once Conn receives a response, only two local BEAM replies
  # remain (Conn -> Adapter -> caller); they take microseconds idle, but the
  # margin must hold on a loaded scheduler where mailbox residence is real
  # time: with a thin margin an operation timing out at its deadline loses the
  # race and the caller exits instead of receiving the structured error -- the
  # defect this deadline exists to prevent.
  @strict_model_operation_timeout 30_000
  @strict_model_reply_margin 2_000
  @strict_model_call_timeout @strict_model_operation_timeout + @strict_model_reply_margin

  defstruct [
    :db,
    :conn,
    :preset,
    :harness,
    :cwd,
    :stderr_path,
    :on_auth_event,
    :on_guidance,
    :on_guidance_verified,
    :on_subagent_event,
    :on_running_model,
    :launch_identity_status,
    :managed_antigravity_identity,
    :antigravity_destination,
    identity_sessions: %{},
    permission_origins: %{},
    reopen_method: {:ok, "session/load"},
    close_supported: true,
    steering: {:unsupported, "the adapter has not initialized"},
    preserve_native_policy: false,
    stderr_offset: 0,
    chunks: %{},
    prompts: %{},
    queued_prompts: [],
    subagent_tasks: %{},
    subagent_roots: %{},
    known: MapSet.new(),
    models: %{},
    unprompted: MapSet.new(),
    switchable_models: %{},
    config_options: %{},
    operations: %{},
    operation_queue: [],
    context_usage: %{},
    tool_turns: %{},
    pending_tool_calls: %{},
    compaction_tool_calls: MapSet.new()
  ]

  ## Client

  @type adapter :: GenServer.server()

  @typedoc "A model identity. Structured everywhere; rendered only at this seam."
  @type model_ref :: Tightbeam.Model.t()

  @doc """
  Start the adapter. Required: `:harness` (a registered harness id), `:cmd` (adapter
  argv), `:home` (agent-home dir, exported via the harness's home env var),
  `:cwd`. Optional: `:env`, `:stderr_path`, `:gate_log_path`, `:name`.

  Accepts either the opts keyword directly, or a ZERO-ARITY FUN producing it.
  The fun form is the coordinator's: opts-building may be expensive or hang
  (remote home delivery over ssh), so it and the ACP initialize handshake run
  AFTER init via handle_continue — inside this process, never blocking the
  caller. A boot failure is then an ordinary adapter crash, taking the
  coordinator's uniform :DOWN → backoff → circuit path. Calls made while
  booting queue behind the continue and are answered when it completes.
  """
  @spec start_link(keyword() | (-> keyword())) :: GenServer.on_start()
  def start_link(fun) when is_function(fun, 0), do: GenServer.start_link(__MODULE__, fun)
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @doc """
  Create a fresh harness session, model applied (fable-trap rule), rooted at
  `cwd` — the SESSION's isolated workdir, never a shared/operator directory
  (harnesses load project-level instruction files walking up from cwd; an
  un-isolated cwd leaks the operator's own guidance and files into the
  agent). Returns {:ok, session_id}.
  """
  @spec new_session(adapter(), model_ref() | nil, String.t(), [map()], String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def new_session(adapter, model, cwd, mcp_servers, guidance),
    do: call(adapter, {:new_session, model, cwd, mcp_servers, guidance}, 30_000)

  @doc "Prepare a candidate and report the close outcome when post-create verification fails."
  @spec new_candidate_session(adapter(), model_ref(), String.t(), [map()], String.t()) ::
          {:ok, String.t()}
          | {:error,
             {:session_prepare_failed, term(), String.t(),
              %{status: String.t(), reason: term() | nil}}}
          | {:error, term()}
  def new_candidate_session(adapter, model, cwd, mcp_servers, guidance),
    do: call(adapter, {:new_candidate_session, model, cwd, mcp_servers, guidance}, 30_000)

  @doc "Prepare a temporary summary session with a bounded ACP request budget."
  def new_compactor_session(adapter, model, cwd, guidance, deadline) do
    remaining = max(1, deadline - System.monotonic_time(:millisecond))

    case call(adapter, {:new_candidate_session, model, cwd, [], guidance, deadline}, remaining) do
      {:error, {:adapter_unavailable, "timeout"}} -> {:error, :timeout}
      reply -> reply
    end
  end

  # The turn path keeps each failure's diagnostic carrier. The gateway renders
  # `ErrorDiagnostic.classified/1` of it as the text the health and supervision
  # classifiers read, exactly as before diagnostics existed, and records the
  # carried node beside that text.
  def new_session_for_turn(adapter, model, cwd, mcp_servers, guidance),
    do: call(adapter, {:new_session, model, cwd, mcp_servers, guidance, :infinity}, :infinity)

  @doc "Adopt an existing harness session and push the canonical model when it is known."
  @spec load_session(adapter(), String.t(), model_ref() | nil, String.t(), [map()], String.t()) ::
          {:ok, model_ref() | :unknown} | {:error, term()}
  def load_session(adapter, session_id, model, cwd, mcp_servers, guidance),
    do: call(adapter, {:load_session, session_id, model, cwd, mcp_servers, guidance}, 30_000)

  def load_session_for_turn(adapter, session_id, model, cwd, mcp_servers, guidance),
    do:
      call(
        adapter,
        {:load_session, session_id, model, cwd, mcp_servers, guidance, :infinity},
        :infinity
      )

  @doc """
  Move a resident session to a new model without losing its conversation.

  Claude binds its offered-model set when a session starts, so changing the
  projected home cannot make a newly pinned model selectable in that resident
  process. Claude therefore forks the conversation into a fresh session after
  the home is pinned. Harnesses whose model set remains live update the resident
  session in place. Returns the harness session id that owns the next turn.
  """
  @spec switch_model_session(
          adapter(),
          String.t(),
          model_ref(),
          String.t(),
          [map()],
          String.t()
        ) :: {:ok, String.t()} | {:error, term()}
  def switch_model_session(adapter, session_id, model, cwd, mcp_servers, guidance),
    do:
      call(
        adapter,
        {:switch_model_session, session_id, model, cwd, mcp_servers, guidance},
        @boot_boundary_timeout
      )

  @doc """
  Read the latest resident session's reported context usage without provider I/O.
  This is an observation, not a safe prompt-size allowance. The caller supplies
  its maximum acceptable observation age; an active prompt has no stable
  boundary observation. See `Tightbeam.Acp.ContextUsage` for the missing budget
  qualifications.
  """
  def context_usage(adapter, session_id, max_age_ms),
    do: call(adapter, {:context_usage, session_id, max_age_ms}, @boot_boundary_timeout)

  @doc "Canonical models the harness currently offers for a history-preserving session switch."
  @spec switchable_models(adapter(), String.t()) ::
          {:ok, [model_ref()]}
          | {:error, :model_capability_unavailable | {:adapter_unavailable, term()}}
  def switchable_models(adapter, session_id),
    do: call(adapter, {:switchable_models, session_id}, @boot_boundary_timeout)

  @doc "Canonical Fast state from the resident harness's latest live config response."
  @spec fast_status(adapter(), String.t()) ::
          {:ok, %{fast: String.t(), option_id: String.t()}}
          | {:error, :fast_unsupported | :runtime_config_unknown | {:adapter_unavailable, term()}}
  def fast_status(adapter, session_id),
    do: call(adapter, {:fast_status, session_id}, @boot_boundary_timeout)

  @doc "Apply canonical Fast on/off through the live option advertised by this adapter."
  @spec apply_fast(adapter(), String.t(), String.t()) ::
          {:ok, %{fast: String.t(), option_id: String.t()}}
          | {:error,
             :fast_unsupported
             | :runtime_config_unknown
             | {:runtime_config_mismatch, String.t()}
             | term()}
  def apply_fast(adapter, session_id, value) when value in ["on", "off"],
    do: call(adapter, {:apply_fast, session_id, value}, @boot_boundary_timeout)

  @doc """
  Best-effort ACP teardown for one harness session; adapter failures never
  escape the caller. `diagnostic: true` returns a failed close as a
  `Tightbeam.ErrorDiagnostic` carrier instead of the bare reason. A caller may
  pass `request_timeout` to bound the ACP close request and its local wait; the
  default remains the existing 60-second request budget.
  """
  @spec close_session(adapter(), String.t(), keyword()) :: :ok | {:error, term()}
  def close_session(adapter, session_id, opts \\ []) do
    request_timeout = Keyword.get(opts, :request_timeout, 60_000)

    if is_integer(request_timeout) and request_timeout > 0 do
      call(adapter, {:close_session, session_id, opts}, request_timeout + 5_000)
    else
      {:error, :invalid_close_timeout}
    end
  rescue
    reason -> {:error, {:adapter_unavailable, reason}}
  catch
    :exit, reason -> {:error, {:adapter_unavailable, reason}}
  end

  @doc "Queue a close request without blocking the caller behind an in-progress boot."
  @spec request_close(adapter()) :: :ok
  def request_close(adapter), do: GenServer.cast(adapter, :close)

  @doc """
  Ask the adapter to report the model of every session it holds again, through its
  `:on_running_model` hook. A restarted writer uses this to relearn what live
  adapters already know; a cast, so nothing waits on the adapter.
  """
  @spec resend_running_models(adapter()) :: :ok
  def resend_running_models(adapter), do: GenServer.cast(adapter, :resend_running_models)

  # An adapter that cannot BOOT dies in handle_continue, so the turn's first
  # call exits carrying only the death reason — that is how an actionable spawn
  # error ("Permission denied") used to reach the lane as a bare :task_crash
  # (S4 defect 1). Translating the exit into the DESIGNED
  # {:adapter_unavailable, one-line reason} here — the same shape close_session
  # has always produced — is what puts the reason on the turn row. Every
  # adapter-boundary call the turn path makes goes through this.
  defp call(adapter, message, timeout) do
    GenServer.call(adapter, message, timeout)
  catch
    :exit, reason ->
      if match?({:prompt, _, _, _}, message) and Tightbeam.Application.draining?() and
           shutdown_exit?(reason) do
        {:error, {:interrupted_outcome_unknown, :gateway_shutdown}}
      else
        {:error, {:adapter_unavailable, unavailable_reason(reason)}}
      end
  end

  defp shutdown_exit?({reason, {GenServer, :call, _args}}), do: shutdown_exit?(reason)
  defp shutdown_exit?(:shutdown), do: true
  defp shutdown_exit?({:shutdown, _reason}), do: true
  defp shutdown_exit?(_reason), do: false

  # `:noproc` stays an ATOM: it means the adapter was ALREADY dead when the call
  # went out, so this call carries no reason of its own and the caller should
  # prefer the coordinator's record of the death. A start refused because the
  # account is out of usage keeps the provider's error, for start_refusal/1.
  # Every other exit yields text.
  defp unavailable_reason({:noproc, {GenServer, :call, _args}}), do: :noproc
  defp unavailable_reason({reason, {GenServer, :call, _args}}), do: unavailable_reason(reason)

  defp unavailable_reason(reason) do
    case account_limit(reason) do
      nil -> failure_text(reason)
      error -> {:account_limit, error}
    end
  end

  @doc """
  The provider's error when an adapter died because its start-up check found
  the account out of usage, else nil. The engine itself works.
  """
  @spec account_limit(term()) :: term() | nil
  def account_limit(reason) do
    case ErrorDiagnostic.classified(reason) do
      {:adapter_fault, %{reason: reason}} -> account_limit(reason)
      {:gate_attestation_failed, {:account_limit, error}} -> error
      _ -> nil
    end
  end

  @doc """
  Give a result that failed because the account was already out of usage when
  its engine started the error a prompt on that account gets, so that callers
  handle both the same way. Any other result is returned as it is.
  """
  @spec start_refusal(term()) :: term()
  def start_refusal({:error, {:adapter_unavailable, {:account_limit, error}}}),
    do: {:error, error}

  def start_refusal(result), do: result

  @doc """
  Render an adapter DEATH reason as the one-line turn-facing text. The stderr
  line is the spawn error; the wrapper names what failed while producing it.
  A carried diagnostic is not part of the text: the text is what it was before
  diagnostics existed.
  """
  @spec failure_text(term()) :: String.t()
  def failure_text(reason), do: reason |> ErrorDiagnostic.classified() |> death_text()

  defp death_text({:adapter_fault, %{reason: reason, stderr: line}}),
    do: one_line("#{inspect(reason)}: #{line}")

  defp death_text({:account_limit, %{"message" => message}}) when is_binary(message),
    do: one_line("the account is out of usage: #{message}")

  defp death_text(reason), do: one_line(inspect(reason))

  defp one_line(text), do: text |> String.replace(~r/\s*\n\s*/, " ") |> String.trim()

  @doc "Apply a model within the caller's strict operation deadline."
  @spec apply_model_strict(adapter(), String.t(), model_ref(), model_ref()) ::
          {:ok, model_ref() | :unknown} | {:error, term()}
  def apply_model_strict(adapter, session_id, model, prior_model) do
    deadline = System.monotonic_time(:millisecond) + @strict_model_operation_timeout

    GenServer.call(
      adapter,
      {:apply_model_strict, session_id, model, prior_model, deadline},
      @strict_model_call_timeout
    )
  catch
    # The configuration request may already have reached the harness, so its
    # effect is unknown. An uncaught exit would reach the wire as an empty 500.
    :exit, reason ->
      {:error, {:runtime_config_unknown, {:adapter_unavailable, unavailable_reason(reason)}}}
  end

  @doc "The adapter's cached model value. This does not query the harness owner."
  @spec current_model(adapter(), String.t(), timeout()) ::
          {:ok, model_ref()}
          | {:error, :model_readback_unavailable | {:adapter_unavailable, term()}}
  def current_model(adapter, session_id, timeout \\ @boot_boundary_timeout),
    do: call(adapter, {:current_model, session_id}, timeout)

  @doc "The label the harness offered for its cached current model, when available."
  def current_model_label(adapter, session_id),
    do: call(adapter, {:current_model_label, session_id}, @boot_boundary_timeout)

  @doc "Forget cached residency so the next session use must reload from the harness owner."
  @spec forget_model_residency(adapter(), String.t()) ::
          :ok | {:error, {:adapter_unavailable, term()}}
  def forget_model_residency(adapter, session_id),
    do: call(adapter, {:forget_model_residency, session_id}, @boot_boundary_timeout)

  @doc "Apply a model selection and surface any explicit harness refusal."
  @spec apply_model(adapter(), String.t(), model_ref()) :: :ok | {:error, term()}
  def apply_model(adapter, session_id, model),
    do: call(adapter, {:apply_model, session_id, model}, 30_000)

  def apply_model_for_turn(adapter, session_id, model),
    do: call(adapter, {:apply_model, session_id, model, :infinity}, :infinity)

  @doc """
  Run a turn: sends session/prompt, accumulates agent_message_chunk text while
  this GenServer keeps routing updates, and preserves the public ACP messageId
  boundary between distinct assistant messages before the harness finishes.

  By default a prompt has no time limit and runs until the harness finishes
  it. An explicit integer `:timeout` sets an absolute budget from the call;
  `:cancel_grace` defaults to five seconds and cannot exceed it. The original response confirms cancellation.
  If it never arrives, the owning local connection and workers are released;
  healthy prompts sharing it report interruption, and nothing is replayed.
  Local teardown does not establish remote provider completion.

  `:max_request_bytes`, when supplied by the configured transport caller,
  checks the complete transport frame before writing. Its refusal is explicitly
  not dispatched; it is neither a token budget nor a provider rejection.
  Codex's fixed combined-text scalar limit is also checked at that boundary.
  ACP frame bytes do not certify Claude's complete Messages request size.

  A harness that dies MID-PROMPT kills this adapter before it can reply, so the
  call must be caught like every other adapter-boundary call: otherwise the turn
  task exits and the lane records a bare `:task_crash`, skipping the
  adjudication closure entirely — no hold, no cause, nothing to heal
  (cross-review F1; the spec names runtime failures an adapter-fault form).
  """
  @spec prompt(adapter(), String.t(), String.t() | [map()], keyword()) ::
          {:ok,
           %{
             optional(:work_outcome) => :did_not_perform,
             stop_reason: String.t(),
             text: String.t(),
             messages: [
               %{
                 message_id: String.t() | nil,
                 logical_message_id: String.t() | nil,
                 text: String.t()
               }
             ]
           }}
          | {:error, term()}
  def prompt(adapter, session_id, text, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @prompt_timeout)
    grace = Keyword.get(opts, :cancel_grace, @prompt_cancel_grace)

    if (timeout == :infinity or (is_integer(timeout) and timeout > 0)) and is_integer(grace) and
         grace >= 0 and grace <= @prompt_cancel_grace do
      {deadline, call_timeout} =
        if timeout == :infinity,
          do: {:infinity, :infinity},
          else:
            {System.monotonic_time(:millisecond) + timeout,
             timeout + grace + @prompt_reply_margin}

      opts =
        opts
        |> Keyword.put(:prompt_deadline, deadline)
        |> Keyword.put(:cancel_grace, grace)

      call(adapter, {:prompt, session_id, text, opts}, call_timeout)
    else
      {:error, :invalid_prompt_timeout}
    end
  end

  @doc """
  Whether THIS adapter process has created or loaded the harness session —
  the authority for lazy re-adoption. Generation numbers reset across boots
  (a fresh coordinator counts from 1 again), so comparing stamped
  generations can spuriously match across a restart; asking the process
  itself cannot.
  """
  @spec knows_session?(adapter(), String.t()) ::
          boolean() | {:error, {:adapter_unavailable, term()}}
  def knows_session?(adapter, session_id) do
    # The BOOT-BOUNDARY budget (task #20): a residency call legally queues
    # behind a slow codex boot, and the old 5s caller budget undercut that queue.
    # A DEAD adapter still fails promptly via :noproc — only a BOOTING one waits.
    GenServer.call(adapter, {:knows_session?, session_id}, @boot_boundary_timeout)
  rescue
    reason -> {:error, {:adapter_unavailable, unavailable_reason(reason)}}
  catch
    :exit, reason -> {:error, {:adapter_unavailable, unavailable_reason(reason)}}
  end

  @doc """
  This adapter process's steering answer, negotiated from its own `initialize`
  reply by the harness plugin: `{:supported, protocol}` or
  `{:unsupported, reason}`.
  """
  #
  # The adapter publishes the answer in its own process dictionary when it
  # negotiates, so reading it sends the process nothing: a status read neither
  # waits behind the adapter's mailbox nor reaches a process that is not an
  # adapter. A process that has published nothing has not negotiated steering.
  @spec steering(adapter()) ::
          {:supported, module()} | {:unsupported, String.t()} | {:error, term()}
  def steering(adapter) do
    pid = if is_pid(adapter), do: adapter, else: GenServer.whereis(adapter)

    case is_pid(pid) and Process.info(pid, {:dictionary, @steering_key}) do
      {{:dictionary, @steering_key}, {kind, _} = answer}
      when kind in [:supported, :unsupported] ->
        answer

      {{:dictionary, @steering_key}, :undefined} ->
        {:error, :steering_not_negotiated}

      _ ->
        {:error, {:adapter_unavailable, :noproc}}
    end
  end

  defp publish_steering(answer) do
    Process.put(@steering_key, answer)
    answer
  end

  @doc """
  Add `text` to the running turn `turn_seq` of harness session `session_id`, so
  that same turn carries on with it.

  The adapter checks, in its own process, that its in-flight prompt for the
  session was dispatched for `turn_seq` and is not being cancelled, then writes
  the steering request before it handles anything else. A later prompt for the
  session is therefore written after the steer, and the adapter's idle guard
  refuses a steer that finds the turn already over.

  Returns `{:ok, :injected}` only when the adapter answered that it injected the
  message. Errors: `{:steer_unsupported, reason}`, `:turn_not_current` (nothing
  was sent, or the adapter found no running turn), `{:steer_failed, detail}` (a
  definite refusal: the request was never written, or the adapter rejected it
  while validating it) and `{:steer_unconfirmed, detail}` (it may have been
  delivered).
  """
  @spec steer(adapter(), String.t(), pos_integer(), String.t() | [map()]) ::
          {:ok, :injected} | {:error, term()}
  def steer(adapter, session_id, turn_seq, text) do
    case call(adapter, {:steer, session_id, turn_seq, text}, :infinity) do
      {:error, {:adapter_unavailable, reason}} -> {:error, {:steer_unconfirmed, reason}}
      reply -> reply
    end
  end

  def knows_session_for_turn?(adapter, session_id),
    do: call(adapter, {:knows_session?, session_id}, :infinity)

  def current_model_for_turn(adapter, session_id),
    do: call(adapter, {:current_model, session_id}, :infinity)

  @doc "The underlying Acp.Conn."
  @spec conn(adapter()) :: pid()
  def conn(adapter), do: GenServer.call(adapter, :conn)

  @doc "The latest process identity check for this adapter launch."
  def launch_identity_status(adapter), do: GenServer.call(adapter, :launch_identity_status)

  ## Server

  @impl true
  def init(opts_or_fun) do
    {:ok, nil, {:continue, {:boot, opts_or_fun}}}
  end

  @impl true
  def handle_continue({:boot, fun}, nil) when is_function(fun, 0),
    do: handle_continue({:boot, fun.()}, nil)

  def handle_continue({:boot, opts}, nil) do
    stderr_path = Keyword.get(opts, :stderr_path, "/dev/null")
    # ATTEMPT-SCOPED stderr: the per-key log is opened `2>>` and accumulates
    # across every spawn, so the file's last line can belong to a PREVIOUS
    # attempt. One adapter process is exactly one spawn attempt; recording the
    # size before the port opens makes "the last stderr line of that boot
    # attempt" mean it (S4 defect 1).
    offset = stderr_size(stderr_path)

    try do
      boot(opts, stderr_path, offset)
    rescue
      error ->
        Logger.warning("ACP adapter boot failed (#{inspect(error.__struct__)}): boot raised")

        {:stop,
         adapter_failure_reason(
           {:boot_failed, Exception.message(error)},
           stderr_path,
           offset,
           Keyword.get(opts, :harness_process_satellite_host)
         ), nil}
    end
  end

  defp adapter_harness(:antigravity), do: Antigravity
  defp adapter_harness(harness), do: Harness.module!(harness)

  defp preserve_native_policy!(:antigravity, opts) do
    with policy when policy in [:error, {:ok, :native}] <- Keyword.fetch(opts, :session_policy),
         false <- Keyword.has_key?(opts, :probe_cwd) do
      true
    else
      _ ->
        raise ArgumentError,
              "Antigravity launch requires native policy"
    end
  end

  defp preserve_native_policy!(_harness, opts), do: opts[:session_policy] == :native

  defp managed_antigravity_identity?(opts), do: Keyword.has_key?(opts, :antigravity_cli)

  defp callback_policy(:antigravity, true, opts) do
    if managed_antigravity_identity?(opts), do: :antigravity_managed, else: :antigravity
  end

  defp callback_policy(_harness, true, _opts), do: :refuse_unhandled
  defp callback_policy(_harness, false, _opts), do: :legacy

  defp launch_command!(:antigravity, opts) do
    case Keyword.fetch(opts, :antigravity_cli) do
      {:ok, %{destination: destination} = config} when is_binary(destination) ->
        db = Keyword.get(opts, :db, DB)
        expected = Antigravity.satellite_command(config)

        case HarnessProcess.verify_satellite_launch(
               db,
               opts,
               "antigravity",
               expected,
               destination
             ) do
          {:ok, command} -> {command, []}
          {:error, reason} -> raise ArgumentError, "Antigravity CLI launch refused: #{reason}"
        end

      {:ok, %{binary: binary, home: home, cli_bin: cli_bin} = config} ->
        env_opts = [
          path: Map.get(config, :path),
          base_dir: Map.get(config, :base_dir),
          gh_config_dir: Map.get(config, :gh_config_dir)
        ]

        with {:ok, launch} <- Antigravity.interactive_cli_launch(binary, home, cli_bin, env_opts),
             {:ok, command} <- checked_managed_command(opts, launch[:cmd]) do
          {command, []}
        else
          {:error, {code, detail}} ->
            raise ArgumentError, "Antigravity CLI launch refused: #{code}: #{detail}"

          {:error, reason} ->
            raise ArgumentError, "Antigravity CLI launch refused: #{reason}"
        end

      {:ok, _invalid} ->
        raise ArgumentError, "Antigravity CLI launch requires a pinned binary and dedicated home"

      :error ->
        launch_command!(:fixture, opts)
    end
  end

  defp launch_command!(_harness, opts),
    do: {Keyword.fetch!(opts, :cmd), Keyword.get(opts, :env, [])}

  defp checked_managed_command(opts, expected) do
    db = Keyword.get(opts, :db, DB)

    case HarnessProcess.verify_direct_launch(db, opts, "antigravity", expected) do
      {:ok, _command} = ok -> ok
      {:error, :unverified_direct_launch} -> {:error, :unverified_antigravity_launch_plan}
    end
  end

  defp boot(opts, stderr_path, offset) do
    harness = Keyword.fetch!(opts, :harness)
    preserve_native_policy = preserve_native_policy!(harness, opts)
    preset = adapter_harness(harness).session_config(%{}, "")
    {cmd, env} = launch_command!(harness, opts)

    # A LAUNCH waits out adapter provisioning in flight for this host (a
    # no-op call in the permanent steady state): npm churn in the shared
    # adapters dir can momentarily unlink an installed binary, and exec'ing
    # into that window dies with an ENOENT whose cause is two seconds of
    # internal housekeeping. Bounded by the provision's own completion; a
    # launch that then still finds nothing fails with the ENOENT it earned.
    :ok = Tightbeam.Spinup.Flight.await(Tightbeam.Placement.local_host_name())

    {:ok, conn} =
      Conn.start_link(
        cmd: cmd,
        env: env,
        stderr_path: stderr_path,
        subscriber: self(),
        callback_policy: callback_policy(harness, preserve_native_policy, opts),
        antigravity_rails: opts[:antigravity_cli],
        connection_generation: Keyword.get(opts, :connection_generation),
        harness_process_launch_id: Keyword.get(opts, :harness_process_launch_id),
        harness_process_direct_launcher:
          Keyword.get(opts, :harness_process_direct_launcher, false)
      )

    launch_identity_status =
      case Keyword.fetch(opts, :harness_process_launch_id) do
        {:ok, launch_id} ->
          db = Keyword.get(opts, :db, Tightbeam.DB)
          runner = Keyword.get(opts, :harness_process_runner)

          case Tightbeam.HarnessProcess.capture_identity(db, launch_id, 5_000, conn, runner) do
            :ok ->
              :ok

            {:pending, _reason} = pending ->
              parent = self()

              {:ok, _task} =
                Task.start_link(fn ->
                  Process.sleep(250)
                  result = capture_launch_identity(db, launch_id, conn, runner, 500)
                  send(parent, {:launch_identity_result, launch_id, result})
                end)

              pending

            {:error, reason} ->
              row = Enum.find(Tightbeam.HarnessProcess.list(db), &(&1.launch_id == launch_id))
              receipt = Conn.launch_exit(conn, 100)

              _ =
                Tightbeam.HarnessProcess.settle(
                  db,
                  launch_id,
                  row.adapter_key,
                  "adapter-boot",
                  receipt
                )

              raise "harness process identity unavailable: #{inspect(reason)}"
          end

        :error ->
          nil
      end

    state = %__MODULE__{
      db: Keyword.get(opts, :db, Tightbeam.DB),
      conn: conn,
      preset: preset,
      preserve_native_policy: preserve_native_policy,
      managed_antigravity_identity: get_in(opts, [:antigravity_cli, :home]),
      antigravity_destination: get_in(opts, [:antigravity_cli, :destination]),
      harness: harness,
      cwd: Keyword.fetch!(opts, :cwd),
      stderr_path: stderr_path,
      stderr_offset: offset,
      on_auth_event: Keyword.get(opts, :on_auth_event),
      on_guidance: Keyword.get(opts, :on_guidance),
      on_guidance_verified: Keyword.get(opts, :on_guidance_verified),
      on_subagent_event: Keyword.get(opts, :on_subagent_event),
      on_running_model: Keyword.get(opts, :on_running_model),
      launch_identity_status: launch_identity_status
    }

    # A binary that cannot execute still opens the port (the spawn is `sh -c`),
    # so the failure surfaces HERE as {:error, :closed} — no exception to
    # translate. Naming it explicitly is what carries the spawn error out.
    with {:ok, %{"protocolVersion" => 1} = initialize} <-
           Conn.initialize(conn,
             timeout: :infinity,
             subagents: Map.get(preset, :declare_subagents, true)
           ),
         :ok <- test_provider_sign_in(adapter_harness(harness), conn) do
      {:ok, initialize}
    end
    |> case do
      {:ok, %{"protocolVersion" => 1} = initialize} ->
        state = %{
          state
          | steering: publish_steering(adapter_harness(harness).live_steering(initialize))
        }

        state =
          if preserve_native_policy do
            capabilities = Tightbeam.Harness.Antigravity.capabilities(initialize)

            %{
              state
              | reopen_method: advertised_reopen_method(capabilities),
                close_supported: match?({:ok, %{close: true}}, capabilities)
            }
          else
            state
          end

        gate(opts, state)

      other ->
        {:stop,
         adapter_failure_reason(
           {:initialize_failed, other},
           stderr_path,
           offset,
           Keyword.get(opts, :harness_process_satellite_host)
         ), state}
    end
  end

  # TIGHTBEAM_TEST_PROVIDER_BASE_URLS: a harness that signs in differently under
  # the test setting exports test_provider_sign_in/2.
  defp test_provider_sign_in(module, conn) do
    if Code.ensure_loaded?(module) and function_exported?(module, :test_provider_sign_in, 2),
      do: module.test_provider_sign_in(conn, timeout: :infinity),
      else: :ok
  end

  defp advertised_reopen_method(capabilities) do
    case capabilities do
      {:ok, %{load: true}} -> {:ok, "session/load"}
      {:ok, %{resume: true}} -> {:ok, "session/resume"}
      _ -> {:error, :session_reopen_unsupported}
    end
  end

  defp capture_launch_identity(db, launch_id, conn, runner, delay_ms) do
    case Tightbeam.HarnessProcess.capture_identity(db, launch_id, 5_000, conn, runner) do
      {:pending, _reason} ->
        Process.sleep(delay_ms)
        capture_launch_identity(db, launch_id, conn, runner, min(delay_ms * 2, 5_000))

      answer ->
        answer
    end
  end

  defp gate(opts, state) do
    case Keyword.fetch(opts, :probe_cwd) do
      {:ok, probe_cwd} ->
        case gate_attestation(state, probe_cwd, Keyword.get(opts, :probe_model)) do
          {:ok, output} ->
            gate_log(
              opts,
              "gate wiring-check PASS #{@gate_marker} output=#{inspect(output)}"
            )

            adapter_ready(opts)
            {:noreply, state}

          {:error, detail, output, raw_updates} ->
            reason =
              adapter_failure_reason(
                {:gate_attestation_failed, detail},
                state.stderr_path,
                state.stderr_offset
              )

            gate_log(
              opts,
              "[gate-drift] raw_updates=#{gate_raw_updates(raw_updates)}"
            )

            gate_log(
              opts,
              "gate wiring-check FAIL detail=#{gate_detail(detail)} " <>
                "output=#{inspect(output)}" <> gate_diagnostic(detail)
            )

            {:stop, reason, state}
        end

      :error ->
        adapter_ready(opts)
        {:noreply, state}
    end
  end

  defp session_operation?(message) when is_tuple(message),
    do:
      elem(message, 0) in [
        :new_session,
        :new_candidate_session,
        :load_session,
        :switch_model_session,
        :close_session,
        :apply_model,
        :apply_model_strict,
        :apply_fast
      ]

  defp session_operation?(_message), do: false

  defp operation_key(message) when elem(message, 0) in [:new_session, :new_candidate_session],
    do: make_ref()

  defp operation_key(message), do: elem(message, 1)

  @impl true
  def handle_call(message, from, state) do
    cond do
      session_operation?(message) ->
        enqueue_operation(state, message, from)

      is_tuple(message) and elem(message, 0) in [:prompt, :forget_model_residency] and
          pending_session_operation?(state, elem(message, 1)) ->
        {:noreply, %{state | operation_queue: state.operation_queue ++ [{message, from}]}}

      true ->
        session_call(message, from, state)
    end
  end

  defp enqueue_operation(state, message, from) do
    key = operation_key(message)

    if map_size(state.operations) > 0 do
      {:noreply, %{state | operation_queue: state.operation_queue ++ [{message, from}]}}
    else
      parent = self()
      snapshot = %{state | operations: %{}, operation_queue: []}

      {:ok, pid} =
        Task.start_link(fn ->
          {:reply, reply, after_state} = session_call(message, from, snapshot)
          updates = operation_updates(message, reply, after_state)
          send(parent, {:session_operation_done, key, self(), reply, updates})
        end)

      monitor = Process.monitor(pid)

      operation = %{pid: pid, monitor: monitor, from: from, notified_fields: MapSet.new()}
      {:noreply, %{state | operations: Map.put(state.operations, key, operation)}}
    end
  end

  defp pending_session_operation?(state, sid) do
    Map.has_key?(state.operations, sid) or
      Enum.any?(state.operation_queue, fn {message, _} -> operation_key(message) == sid end)
  end

  defp operation_updates(message, reply, state) do
    kind = elem(message, 0)

    sid =
      case {kind, reply} do
        {kind, {:ok, sid}}
        when kind in [:new_session, :new_candidate_session, :switch_model_session] and
               is_binary(sid) ->
          sid

        {kind, _} when kind in [:new_session, :new_candidate_session] ->
          nil

        _ ->
          elem(message, 1)
      end

    residency = [
      :known,
      :identity_sessions,
      :permission_origins,
      :models,
      :context_usage,
      :unprompted,
      :switchable_models,
      :config_options
    ]

    fields =
      case {kind, reply} do
        {:close_session, :ok} ->
          residency ++ [:chunks]

        {:close_session, _} ->
          []

        {:apply_fast, _} ->
          [:config_options]

        {kind, {:error, _}}
        when kind in [:apply_model, :apply_model_strict, :switch_model_session] ->
          residency

        {kind, _} when kind in [:apply_model, :apply_model_strict] ->
          [:models, :known]

        _ ->
          residency ++ [:chunks]
      end

    entries =
      for field <- fields, not is_nil(sid), into: %{} do
        value = Map.fetch!(state, field)

        {field,
         if(match?(%MapSet{}, value), do: MapSet.member?(value, sid), else: Map.fetch(value, sid))}
      end

    {sid, entries, kind == :close_session and reply == :ok}
  end

  defp merge_operation(state, {sid, entries, closed?}, notified_fields) do
    entries =
      Map.reject(entries, fn {field, _} -> MapSet.member?(notified_fields, {sid, field}) end)

    state =
      Enum.reduce(entries, state, fn {field, entry}, acc ->
        current = Map.fetch!(acc, field)

        value =
          case entry do
            true -> MapSet.put(current, sid)
            false -> MapSet.delete(current, sid)
            {:ok, value} -> Map.put(current, sid, value)
            :error -> Map.delete(current, sid)
          end

        Map.put(acc, field, value)
      end)

    if closed?,
      do: %{state | subagent_roots: drop_subagent_root(state.subagent_roots, sid)},
      else: state
  end

  defp record_notification_fields(state, sid, fields) do
    operations =
      Map.new(state.operations, fn {key, operation} ->
        notified = Enum.reduce(fields, operation.notified_fields, &MapSet.put(&2, {sid, &1}))
        {key, %{operation | notified_fields: notified}}
      end)

    %{state | operations: operations}
  end

  defp finish_operation(state, key, operation, reply, updates) do
    Process.demonitor(operation.monitor, [:flush])
    GenServer.reply(operation.from, reply)
    state = merge_operation(state, updates, operation.notified_fields)
    drain_operations(%{state | operations: Map.delete(state.operations, key)})
  end

  defp drain_operations(%{operations: operations} = state) when map_size(operations) > 0,
    do: {:noreply, state}

  defp drain_operations(%{operation_queue: []} = state), do: {:noreply, state}

  defp drain_operations(%{operation_queue: [{message, from} | rest]} = state) do
    state = %{state | operation_queue: rest}

    result =
      if session_operation?(message),
        do: enqueue_operation(state, message, from),
        else: session_call(message, from, state)

    case result do
      {:reply, reply, next} ->
        GenServer.reply(from, reply)
        drain_operations(next)

      {:noreply, next} ->
        drain_operations(next)
    end
  end

  defp session_call({:new_session, model, cwd, mcp_servers, guidance}, _from, state) do
    new_session_reply(state, model, cwd, mcp_servers, guidance, 60_000, false)
  end

  defp session_call({:new_candidate_session, model, cwd, mcp_servers, guidance}, _from, state) do
    new_session_reply(state, model, cwd, mcp_servers, guidance, 60_000, true)
  end

  defp session_call(
         {:new_candidate_session, model, cwd, mcp_servers, guidance, deadline},
         _from,
         state
       ) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      new_session_reply(state, model, cwd, mcp_servers, guidance, deadline, :compactor)
    else
      {:reply, {:error, :timeout}, state}
    end
  end

  defp session_call(
         {:new_session, model, cwd, mcp_servers, guidance, request_timeout},
         _from,
         state
       ) do
    new_session_reply(state, model, cwd, mcp_servers, guidance, request_timeout, false)
  end

  defp session_call({:load_session, sid, model, cwd, mcp_servers, guidance}, _from, state) do
    load_session_reply(state, sid, model, cwd, mcp_servers, guidance, 60_000)
  end

  defp session_call(
         {:load_session, sid, model, cwd, mcp_servers, guidance, request_timeout},
         _from,
         state
       ) do
    load_session_reply(state, sid, model, cwd, mcp_servers, guidance, request_timeout)
  end

  defp session_call(
         {:switch_model_session, sid, model, cwd, mcp_servers, guidance},
         _from,
         state
       ) do
    case state.preset.resident_model_switch do
      :fork ->
        if MapSet.member?(state.unprompted, sid) do
          {:reply, {:error, :fork_requires_prompted_session}, state}
        else
          fork_model_session_reply(state, sid, model, cwd, mcp_servers, guidance, 30_000)
        end

      :in_place ->
        switch_model_in_place_reply(state, sid, model, 30_000)
    end
  end

  defp session_call({:close_session, sid}, from, state),
    do: session_call({:close_session, sid, []}, from, state)

  defp session_call({:close_session, sid, opts}, _from, state) do
    diagnostic? = Keyword.get(opts, :diagnostic, false)
    request_timeout = Keyword.get(opts, :request_timeout, 60_000)

    case request_session_close(state, sid,
           timeout: request_timeout,
           diagnostic: diagnostic?
         ) do
      {:ok, _result} ->
        state = %{
          state
          | known: MapSet.delete(state.known, sid),
            identity_sessions: Map.delete(state.identity_sessions, sid),
            permission_origins: Map.delete(state.permission_origins, sid),
            models: Map.delete(state.models, sid),
            context_usage: Map.delete(state.context_usage, sid),
            tool_turns: Map.delete(state.tool_turns, sid),
            pending_tool_calls: drop_pending_tool_calls(state.pending_tool_calls, sid),
            compaction_tool_calls: drop_compaction_tool_calls(state.compaction_tool_calls, sid),
            unprompted: MapSet.delete(state.unprompted, sid),
            switchable_models: Map.delete(state.switchable_models, sid),
            config_options: Map.delete(state.config_options, sid),
            chunks: Map.delete(state.chunks, sid),
            subagent_roots: drop_subagent_root(state.subagent_roots, sid)
        }

        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp session_call(
         {:apply_model_strict, sid, model, _prior_model, caller_deadline},
         _from,
         state
       ) do
    if caller_deadline - System.monotonic_time(:millisecond) <= 0 do
      {:reply, {:error, :model_transport_failure}, state}
    else
      case strict_apply(state, sid, model, caller_deadline) do
        {:ok, actual, reported} ->
          state = state |> remember_reported_config(sid, reported) |> remember_model(sid, actual)
          {:reply, {:ok, actual}, state}

        error ->
          {:reply, error, drop_model_residency(state, sid)}
      end
    end
  end

  defp session_call({:apply_model, sid, model}, _from, state) do
    case apply_model_to_session(state, sid, model) do
      {:ok, applied_model, reported} ->
        state =
          state |> remember_reported_config(sid, reported) |> remember_model(sid, applied_model)

        {:reply, :ok, state}

      error ->
        {:reply, error, drop_model_residency(state, sid)}
    end
  end

  defp session_call({:apply_model, sid, model, request_timeout}, _from, state) do
    case apply_model_to_session(state, sid, model, request_timeout) do
      {:ok, applied_model, reported} ->
        state =
          state |> remember_reported_config(sid, reported) |> remember_model(sid, applied_model)

        {:reply, :ok, state}

      error ->
        {:reply, error, drop_model_residency(state, sid)}
    end
  end

  defp session_call({:knows_session?, sid}, _from, state),
    do: {:reply, MapSet.member?(state.known, sid), state}

  defp session_call({:current_model, sid}, _from, state) do
    case Map.fetch(state.models, sid) do
      {:ok, model} -> {:reply, {:ok, model}, state}
      :error -> {:reply, {:error, :model_readback_unavailable}, state}
    end
  end

  defp session_call({:current_model_label, sid}, _from, state),
    do: {:reply, model_label(state, sid), state}

  defp session_call({:context_usage, sid, max_age_ms}, _from, state) do
    result =
      if Map.has_key?(state.prompts, sid) do
        {:error, :context_usage_in_flight}
      else
        ContextUsage.read(
          Map.get(state.context_usage, sid),
          Map.get(state.models, sid),
          System.monotonic_time(:millisecond),
          max_age_ms
        )
      end

    {:reply, result, state}
  end

  defp session_call({:switchable_models, sid}, _from, state) do
    case Map.fetch(state.switchable_models, sid) do
      {:ok, models} -> {:reply, {:ok, models}, state}
      :error -> {:reply, {:error, :model_capability_unavailable}, state}
    end
  end

  defp session_call({:fast_status, sid}, _from, state) do
    {:reply, canonical_fast_status(state, sid), state}
  end

  defp session_call({:apply_fast, sid, requested}, _from, state) do
    with {:ok, option} <- advertised_fast_option(state, sid),
         {:ok, wire_value} <- fast_wire_value(option, requested) do
      case Conn.request(
             state.conn,
             "session/set_config_option",
             %{sessionId: sid, configId: option_id(option), value: wire_value},
             timeout: 30_000,
             diagnostic: true
           ) do
        {:ok, result} ->
          state = remember_config_options(state, sid, result)

          reply =
            case canonical_fast_status(state, sid) do
              {:ok, %{fast: ^requested} = actual} ->
                {:ok, actual}

              {:ok, %{fast: actual}} ->
                {:error, {:runtime_config_mismatch, actual}}

              {:error, reason} ->
                {:error,
                 ErrorDiagnostic.diagnosed(
                   :runtime_config_unknown,
                   readback_node(result, option_id(option), wire_value, "fast", reason)
                 )}
            end

          {:reply, reply, state}

        {:error, reason} ->
          {:reply, {:error, config_failure(reason, "fast", option_id(option), wire_value)}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp session_call({:forget_model_residency, sid}, _from, state),
    do: {:reply, :ok, drop_model_residency(state, sid)}

  defp session_call({:prompt, sid, text, opts}, from, state) do
    if Map.has_key?(state.prompts, sid) do
      # A recovered lane can reach its next prompt before cancel acknowledges
      # the old one. Keep that call undispatched until the old operation ends.
      timer =
        case prompt_remaining(opts) do
          :infinity -> nil
          remaining -> Process.send_after(self(), {:queued_prompt_expired, from}, remaining)
        end

      queued = %{sid: sid, text: text, opts: opts, from: from, timer: timer}
      {:noreply, %{state | queued_prompts: state.queued_prompts ++ [queued]}}
    else
      start_prompt(state, sid, text, opts, from)
    end
  end

  defp session_call(:conn, _from, state), do: {:reply, state.conn, state}

  defp session_call({:steer, sid, turn_seq, text}, from, state) do
    case {state.steering, state.prompts[sid]} do
      {{:unsupported, reason}, _prompt} ->
        {:reply, {:error, {:steer_unsupported, reason}}, state}

      {{:supported, protocol}, %{request_id: request_id, turn_seq: ^turn_seq} = prompt}
      when not is_nil(request_id) ->
        if Map.has_key?(prompt, :cancel_reason) or Map.has_key?(prompt, :failure),
          do: {:reply, {:error, :turn_not_current}, state},
          else: dispatch_steer(state, protocol, sid, text, from)

      _ ->
        {:reply, {:error, :turn_not_current}, state}
    end
  end

  defp session_call(:launch_identity_status, _from, state),
    do: {:reply, state.launch_identity_status, state}

  defp switch_model_in_place_reply(state, sid, model, request_timeout) do
    case apply_model_to_session(state, sid, model, request_timeout) do
      {:ok, applied_model, reported} ->
        state =
          state |> remember_reported_config(sid, reported) |> remember_model(sid, applied_model)

        {:reply, {:ok, sid}, state}

      {:error, reason} = error ->
        case ErrorDiagnostic.of(reason) do
          %{"phase" => "model", "kind" => "jsonrpc_error"} ->
            {:reply, error, state}

          %{"phase" => "effort", "kind" => "jsonrpc_error", "reportedCurrentModel" => raw}
          when is_map(raw) ->
            actual = %Model{
              family: raw["family"],
              context: raw["context"],
              effort: raw["effort"]
            }

            {:reply, error, remember_model(state, sid, actual)}

          _ ->
            {:reply, error, drop_model_residency(state, sid)}
        end
    end
  end

  # Identity reaches Antigravity as the ACP system prompt on session/new and
  # session/load. A workspace may still carry the PreInvocation identity hook
  # an earlier version wrote; it is removed so a stale copy is not injected.
  defp session_identity(%{harness: :antigravity, managed_antigravity_identity: home} = state, cwd)
       when is_binary(home) do
    case Antigravity.discard_identity_hook(state.antigravity_destination, cwd) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Antigravity identity hook cleanup failed for #{cwd}: #{inspect(reason)}")
    end

    cwd
  end

  defp session_identity(%{harness: :antigravity}, cwd), do: cwd

  defp session_identity(_state, _cwd), do: nil

  defp remember_identity(state, _sid, nil), do: state
  defp remember_identity(state, sid, binding), do: put_in(state.identity_sessions[sid], binding)

  defp new_session_reply(state, model, cwd, mcp_servers, guidance, timeout, report_cleanup?) do
    new_verified_session_reply(
      state,
      model,
      cwd,
      mcp_servers,
      guidance,
      timeout,
      report_cleanup?,
      session_identity(state, cwd)
    )
  end

  defp new_verified_session_reply(
         state,
         model,
         cwd,
         mcp_servers,
         guidance,
         request_timeout,
         report_cleanup?,
         identity
       ) do
    session = %{cwd: cwd}

    session =
      if report_cleanup? == :compactor,
        do: Map.put(session, :compactor_model, model),
        else: session

    create_timeout =
      if report_cleanup? == :compactor,
        do: max(1, request_timeout - System.monotonic_time(:millisecond) - 5_000),
        else: request_timeout

    case Conn.request(
           state.conn,
           "session/new",
           %{
             cwd: cwd,
             mcpServers: mcp_servers,
             _meta: adapter_harness(state.harness).session_config(session, guidance).meta
           },
           timeout: create_timeout,
           diagnostic: true
         ) do
      {:ok, %{"sessionId" => sid} = result} when is_binary(sid) ->
        request_timeout =
          if report_cleanup? == :compactor,
            do: max(1, div(request_timeout - System.monotonic_time(:millisecond), 5)),
            else: request_timeout

        # The apply below resolves wire-by-name candidates from the cached
        # option list, so the session/new options must be remembered first.
        state = %{state | context_usage: Map.delete(state.context_usage, sid)}
        state = remember_config_options(state, sid, result)

        with :ok <- project_guidance(state, sid, guidance),
             {:ok, applied_model, reported} <-
               establish_new_session_model(state, sid, model, result, request_timeout),
             :ok <- set_mode(state, sid, request_timeout) do
          state =
            state
            |> put_in([Access.key(:known)], MapSet.put(state.known, sid))
            |> remember_model(sid, applied_model)
            |> remember_identity(sid, identity)
            |> remember_permission_origin(sid, identity)
            |> remember_switchable_models(sid, result)
            |> remember_config_options(sid, result)
            |> remember_reported_config(sid, reported)
            |> put_in([Access.key(:unprompted)], MapSet.put(state.unprompted, sid))

          {:reply, {:ok, sid}, put_in(state.chunks[sid], [])}
        else
          {:error, error} ->
            # The options were remembered before the apply; a session that
            # failed to prepare must not leave them cached.
            state = %{state | config_options: Map.delete(state.config_options, sid)}

            if report_cleanup? != false or state.preserve_native_policy do
              cleanup = close_failed_new_session(state, sid, request_timeout)
              {:reply, {:error, {:session_prepare_failed, error, sid, cleanup}}, state}
            else
              {:reply, {:error, error}, state}
            end
        end

      {:ok, result} ->
        {:reply, {:error, {:invalid_new_session_response, result}}, state}

      {:error, error} ->
        {:reply, {:error, request_failure(error, "session/new")}, state}
    end
  end

  defp request_session_close(%{close_supported: false}, _sid, _opts),
    do: {:error, :session_close_unsupported}

  defp request_session_close(state, sid, opts),
    do: Conn.request(state.conn, "session/close", %{sessionId: sid}, opts)

  defp close_failed_new_session(state, sid, timeout) do
    case request_session_close(state, sid,
           timeout: timeout,
           diagnostic: true
         ) do
      {:ok, _result} -> %{status: "verified", reason: nil}
      {:error, reason} -> %{status: "unverified", reason: reason}
    end
  end

  defp load_session_reply(state, sid, model, cwd, mcp_servers, guidance, request_timeout) do
    state = %{state | identity_sessions: Map.delete(state.identity_sessions, sid)}

    with {:ok, method} <- state.reopen_method,
         :ok <- project_guidance(state, sid, guidance),
         identity = session_identity(state, cwd) do
      case Conn.request(
             state.conn,
             method,
             %{
               sessionId: sid,
               cwd: cwd,
               mcpServers: mcp_servers,
               _meta: session_load_meta(state, cwd, guidance)
             },
             timeout: request_timeout,
             diagnostic: true
           ) do
        {:ok, result} ->
          with :ok <- set_mode(state, sid, request_timeout) do
            state =
              state
              |> put_in([Access.key(:known)], MapSet.put(state.known, sid))
              |> put_in([Access.key(:models)], Map.delete(state.models, sid))
              |> put_in([Access.key(:context_usage)], Map.delete(state.context_usage, sid))
              |> put_in([Access.key(:unprompted)], MapSet.delete(state.unprompted, sid))
              |> remember_identity(sid, identity)
              |> remember_switchable_models(sid, result)
              |> remember_config_options(sid, result)
              |> put_in([Access.key(:chunks), sid], [])

            case model do
              %Model{} = model ->
                case apply_model_to_session(state, sid, model, request_timeout) do
                  {:ok, applied_model, reported} ->
                    state =
                      state
                      |> remember_reported_config(sid, reported)
                      |> remember_model(sid, applied_model)

                    {:reply, {:ok, applied_model}, state}

                  {:error, reason} ->
                    {:reply, {:error, {:model_apply_failed, reason}},
                     drop_model_residency(state, sid)}
                end

              _unknown ->
                # No selection to apply, so the harness keeps what it resumed with.
                # Only its answer says what that is: remember a readable one for
                # the readback (the stored selection and what is applied stay as
                # they were), and nothing when the answer names no model.
                case model_ref_from_config(result, state.preset.effort_config) do
                  {:ok, reported} ->
                    {:reply, {:ok, :unknown},
                     remember_model(state, sid, public_model(state, sid, result, reported))}

                  :error ->
                    {:reply, {:ok, :unknown}, state}
                end
            end
          else
            {:error, reason} ->
              {:reply, {:error, reason}, state}
          end

        {:error, error} ->
          {:reply, {:error, request_failure(error, method)}, state}
      end
    else
      {:error, error} -> {:reply, {:error, error}, state}
    end
  end

  defp session_load_meta(state, cwd, guidance) do
    Harness.session_load_meta(state.harness, %{cwd: cwd}, guidance)
  end

  defp fork_model_session_reply(
         state,
         sid,
         model,
         cwd,
         mcp_servers,
         guidance,
         request_timeout
       ) do
    case Conn.request(
           state.conn,
           "session/fork",
           %{
             sessionId: sid,
             cwd: cwd,
             mcpServers: mcp_servers,
             _meta: session_load_meta(state, cwd, guidance)
           },
           timeout: request_timeout,
           diagnostic: true
         ) do
      {:ok, %{"sessionId" => new_sid}} when new_sid != sid ->
        with :ok <- project_guidance(state, new_sid, guidance),
             {:ok, loaded_result} <-
               load_fork_session(state, new_sid, cwd, mcp_servers, guidance, request_timeout),
             {:ok, applied_model, reported} <-
               apply_fork_model(state, new_sid, model, loaded_result, request_timeout),
             :ok <- set_mode(state, new_sid, request_timeout) do
          state =
            state
            |> put_in([Access.key(:known)], MapSet.put(state.known, new_sid))
            |> remember_model(new_sid, applied_model)
            |> remember_switchable_models(new_sid, loaded_result)
            |> remember_config_options(new_sid, loaded_result)
            |> remember_reported_config(new_sid, reported)
            |> put_in([Access.key(:chunks), new_sid], [])

          {:reply, {:ok, new_sid}, state}
        else
          {:error, {:codex_identity_projection_failed, _} = reason} ->
            cleanup = close_failed_fork(state, new_sid)
            {:reply, {:error, with_cleanup(reason, cleanup)}, state}

          {:error, reason} ->
            cleanup = close_failed_fork(state, new_sid)
            {:reply, {:error, {:model_apply_failed, with_cleanup(reason, cleanup)}}, state}
        end

      {:ok, %{"sessionId" => ^sid}} ->
        {:reply, {:error, :fork_did_not_create_new_session}, state}

      {:ok, result} ->
        {:reply, {:error, {:invalid_fork_response, result}}, state}

      {:error, error} ->
        {:reply, {:error, map_fork_error(error)}, state}
    end
  end

  defp load_fork_session(state, sid, cwd, mcp_servers, guidance, request_timeout) do
    # session/fork persists a transcript, but its returned id is not necessarily
    # a live ACP session. Load that transcript before sending live config calls.
    case Conn.request(
           state.conn,
           "session/load",
           %{
             sessionId: sid,
             cwd: cwd,
             mcpServers: mcp_servers,
             _meta: Harness.module!(state.harness).session_config(%{cwd: cwd}, guidance).meta
           },
           timeout: request_timeout,
           diagnostic: true
         ) do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, request_failure(error, "session/load")}
    end
  end

  defp apply_fork_model(state, sid, %Model{} = model, offered, request_timeout) do
    state = remember_config_options(state, sid, offered)
    apply_model_to_session(state, sid, model, request_timeout)
  end

  defp map_fork_error(%{"code" => -32_002} = error),
    do:
      ErrorDiagnostic.diagnosed(
        :fork_requires_prompted_session,
        ErrorDiagnostic.from_reason(error, operation: "session/fork", origin: "acp_adapter")
      )

  defp map_fork_error(error), do: request_failure(error, "session/fork")

  # The rejected fork is closed best-effort; the caller's failure records
  # whether that close was confirmed.
  defp close_failed_fork(state, sid) do
    case request_session_close(state, sid, diagnostic: true) do
      {:ok, _result} ->
        {:verified, sid}

      {:error, reason} ->
        Logger.warning(
          "failed to close rejected fork #{sid}: #{inspect(ErrorDiagnostic.classified(reason))}"
        )

        {:unverified, sid, reason}
    end
  end

  @impl true
  def handle_cast(:close, state) do
    if state.conn, do: Conn.close(state.conn)
    reason = if Tightbeam.Application.draining?(), do: :shutdown, else: :normal
    {:stop, reason, state}
  end

  def handle_cast(:resend_running_models, state) do
    for {sid, _model} <- state.models, do: emit_running_model(state, sid)
    {:noreply, state}
  end

  defp start_prompt(state, sid, text, opts, from) do
    cond do
      prompt_remaining(opts) == 0 ->
        GenServer.reply(from, {:error, {:acp_request_not_dispatched, :prompt_timeout}})
        next_prompt(state, sid)

      not Process.alive?(elem(from, 0)) ->
        next_prompt(state, sid)

      true ->
        dispatch_prompt(state, sid, text, opts, from)
    end
  end

  defp prompt_remaining(opts) do
    case Keyword.fetch!(opts, :prompt_deadline) do
      :infinity -> :infinity
      deadline -> max(deadline - System.monotonic_time(:millisecond), 0)
    end
  end

  defp dispatch_prompt(state, sid, text, opts, from) do
    state = put_in(state.chunks[sid], [])
    state = remember_tool_turn(state, sid, opts)
    # Fire the ACP prompt asynchronously so this GenServer keeps routing
    # session/update chunks while the turn runs.
    parent = self()
    dispatched = make_ref()
    conn_monitor = Process.monitor(state.conn)

    {prompt_worker, worker_monitor} =
      spawn_monitor(fn ->
        adapter_monitor = Process.monitor(parent)

        result =
          Conn.request(
            state.conn,
            "session/prompt",
            %{sessionId: sid, prompt: acp_prompt_content(text)},
            prompt_deadline: Keyword.fetch!(opts, :prompt_deadline),
            cancel_grace: Keyword.fetch!(opts, :cancel_grace),
            session_id: sid,
            owner: elem(from, 0),
            max_request_bytes: Keyword.get(opts, :max_request_bytes),
            submission_harness: submission_harness(state.harness),
            permission_grants: antigravity_permission_grants(state, opts),
            permission_workspace: permission_workspace(state, sid),
            notify_dispatched: {parent, dispatched}
          )

        receive do
          {:prompt_dispatch_classified, ^dispatched} ->
            Process.demonitor(adapter_monitor, [:flush])
            send(parent, {:prompt_done, sid, from, result})

          {:DOWN, ^adapter_monitor, :process, ^parent, _reason} ->
            :ok
        end
      end)

    prompt = %{
      from: from,
      worker: prompt_worker,
      monitor: worker_monitor,
      request_id: nil,
      turn_seq: Keyword.get(opts, :turn_seq)
    }

    state = put_in(state.prompts[sid], prompt)

    receive do
      {:acp_request_dispatched, ^dispatched, request_id} ->
        Process.demonitor(conn_monitor, [:flush])

        # Only a confirmed port write invalidates the occupied-context snapshot.
        # A local capacity refusal has not changed the receiver history.
        # A dispatched prompt may persist history even if its reply is an error.
        state = %{
          state
          | context_usage: Map.delete(state.context_usage, sid),
            unprompted: MapSet.delete(state.unprompted, sid)
        }

        state = put_in(state.prompts[sid].request_id, request_id)

        case trace_dispatch(opts, request_id) do
          :ok ->
            send(prompt_worker, {:prompt_dispatch_classified, dispatched})
            {:noreply, state}

          {:error, reason} ->
            # The request was sent but its durable trace failed. Retain the
            # identity until Conn confirms cancellation or tears down.
            Process.exit(prompt_worker, :kill)

            {:noreply,
             put_in(
               state.prompts[sid][:failure],
               {:lifecycle_trace_failed_after_prompt, :dispatch, reason}
             )}
        end

      {:acp_request_not_dispatched, ^dispatched, reason} ->
        Process.demonitor(conn_monitor, [:flush])
        Process.exit(prompt_worker, :kill)

        settle_prompt(
          state,
          sid,
          from,
          {:error, {:acp_request_not_dispatched, reason}}
        )

      {:DOWN, ^conn_monitor, :process, _pid, _reason} ->
        Process.exit(prompt_worker, :kill)

        settle_prompt(
          state,
          sid,
          from,
          {:error, {:acp_request_not_dispatched, :prompt_dispatch_failed}}
        )
    after
      prompt_remaining(opts) ->
        Process.demonitor(conn_monitor, [:flush])
        Conn.notify(state.conn, "session/cancel", %{sessionId: sid})
        teardown_prompt_connection(state, sid, :prompt_timeout)
    end
  end

  # ACP framing still enforces its receiver byte limit. The private Antigravity
  # profile has no known text cap and must not use the public harness registry.
  # Grants arrive from the trusted prompt caller, independently of prompt text.
  defp antigravity_permission_grants(%{harness: :antigravity}, opts),
    do: Keyword.get(opts, :antigravity_permission_grants, [])

  defp antigravity_permission_grants(_state, _opts), do: []

  # Only session/new establishes an approval workspace. Reopen can verify
  # identity elsewhere, but cannot replace the original approval binding.
  defp remember_permission_origin(state, _sid, nil), do: state

  defp remember_permission_origin(state, sid, cwd),
    do: %{state | permission_origins: Map.put_new(state.permission_origins, sid, cwd)}

  defp permission_workspace(%{managed_antigravity_identity: home} = state, sid)
       when is_binary(home),
       do: state.identity_sessions[sid]

  defp permission_workspace(state, sid) do
    case state.permission_origins[sid] do
      cwd when is_binary(cwd) ->
        if state.identity_sessions[sid] == cwd, do: cwd

      nil ->
        nil
    end
  end

  defp submission_harness(:antigravity), do: nil
  defp submission_harness(harness), do: harness

  # The worker owns the reply; this process waits only until the request bytes
  # reach the port, so no later prompt for the session can be written first.
  defp dispatch_steer(state, protocol, sid, text, from) do
    {method, params} = protocol.request(sid, acp_prompt_content(text))
    parent = self()
    dispatched = make_ref()
    conn_monitor = Process.monitor(state.conn)

    worker =
      spawn(fn ->
        adapter_monitor = Process.monitor(parent)

        result =
          try do
            Conn.request(state.conn, method, params, notify_dispatched: {parent, dispatched})
          catch
            :exit, reason -> {:error, {:exit, unavailable_reason(reason)}}
          end

        reply =
          case protocol.outcome(result) do
            :injected -> {:ok, :injected}
            :no_running_turn -> {:error, :turn_not_current}
            {:failed, detail} -> {:error, {:steer_failed, detail}}
            {:unconfirmed, detail} -> {:error, {:steer_unconfirmed, detail}}
          end

        # Only a request this process saw reach the port is answered here.
        receive do
          {:steer_dispatched, ^dispatched} -> GenServer.reply(from, reply)
          {:DOWN, ^adapter_monitor, :process, ^parent, _reason} -> :ok
        end
      end)

    receive do
      {:acp_request_dispatched, ^dispatched, _request_id} ->
        Process.demonitor(conn_monitor, [:flush])
        send(worker, {:steer_dispatched, dispatched})
        {:noreply, state}

      {:acp_request_not_dispatched, ^dispatched, reason} ->
        Process.demonitor(conn_monitor, [:flush])
        Process.exit(worker, :kill)
        {:reply, {:error, {:steer_failed, {:acp_request_not_dispatched, reason}}}, state}

      # The connection died without saying whether the bytes were written.
      {:DOWN, ^conn_monitor, :process, _pid, reason} ->
        Process.exit(worker, :kill)
        {:reply, {:error, {:steer_unconfirmed, {:connection_down, reason}}}, state}
    end
  end

  defp acp_prompt_content(text) when is_binary(text),
    do: [%{type: "text", text: text}]

  defp acp_prompt_content(content_blocks) when is_list(content_blocks), do: content_blocks

  defp trace_dispatch(opts, request_id) do
    case Keyword.get(opts, :trace_dispatch) do
      fun when is_function(fun, 1) ->
        case fun.(request_id) do
          result when result in [:ok, :duplicate, :legacy] -> :ok
          {:error, reason} -> {:error, reason}
          other -> {:error, {:invalid_trace_callback_result, other}}
        end

      _ ->
        :ok
    end
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @impl true
  def handle_info({:launch_identity_result, _launch_id, :ok}, state),
    do: {:noreply, %{state | launch_identity_status: :ok}}

  def handle_info({:launch_identity_result, launch_id, {:error, reason}}, state) do
    row = Enum.find(Tightbeam.HarnessProcess.list(state.db), &(&1.launch_id == launch_id))
    receipt = Conn.launch_exit(state.conn, 100)

    _ =
      Tightbeam.HarnessProcess.settle(
        state.db,
        launch_id,
        row.adapter_key,
        "adapter-boot",
        receipt
      )

    {:stop, {:launch_identity_failed, reason},
     %{state | launch_identity_status: {:error, reason}}}
  end

  def handle_info({:session_operation_done, key, pid, reply, updates}, state) do
    case state.operations[key] do
      %{pid: ^pid} = operation -> finish_operation(state, key, operation, reply, updates)
      _ -> {:noreply, state}
    end
  end

  def handle_info({:acp_notification, "account/updated", params}, state) do
    emit_auth_classification(state, params)
    {:noreply, state}
  end

  def handle_info({:acp_notification, "_auth/status_update", params}, state) do
    emit_auth_classification(state, params)
    {:noreply, state}
  end

  def handle_info({:acp_notification, "session/update", params}, state) do
    sid = params["sessionId"]
    update = params["update"] || %{}
    maybe_emit_account_update(state, update)
    state = maybe_emit_subagent_event(state, sid, update)
    state = remember_config_model(state, sid, update)
    state = remember_context_usage(state, sid, update)
    state = record_tool_call(state, sid, update)
    state = remember_non_refusal_output(state, sid, update)
    state = track_compaction_tool_call(state, sid, update)

    if update["sessionUpdate"] == "agent_message_chunk" do
      text = get_in(update, ["content", "text"])
      message_id = assistant_message_id(update)

      if Map.has_key?(state.chunks, sid) do
        logical_message_id =
          logical_assistant_message_id(state.tool_turns[sid], state.chunks[sid], message_id)

        state = remember_logical_assistant_message(state, sid, message_id, logical_message_id)

        state =
          case {logical_message_id, state.tool_turns[sid], update["content"]} do
            {logical_id, %{session_key: session_key, turn_seq: turn_seq}, content}
            when is_binary(logical_id) and is_map(content) ->
              case Tightbeam.DB.owed_work(fn ->
                     Tightbeam.TurnEvents.append_assistant_segment(
                       state.db,
                       session_key,
                       turn_seq,
                       logical_id,
                       content
                     )
                   end) do
                {:ok, _event} ->
                  state

                {:error, reason} ->
                  Logger.error(
                    "assistant turn-event persistence failed session=#{session_key} turn=#{turn_seq} reason=#{inspect(reason)}"
                  )

                  raise "assistant turn-event persistence failed: #{inspect(reason)}"
              end

            _ ->
              state
          end

        state =
          if is_map(update["content"]) do
            state
            |> update_in(
              [Access.key(:chunks), sid],
              &accumulate_assistant_chunk(&1, message_id, logical_message_id, text)
            )
            |> record_notification_fields(sid, [:chunks])
          else
            state
          end

        {:noreply, state}
      else
        {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({:queued_prompt_expired, from}, state) do
    {expired, queued} = Enum.split_with(state.queued_prompts, &(&1.from == from))

    for _ <- expired,
        do: GenServer.reply(from, {:error, {:acp_request_not_dispatched, :prompt_timeout}})

    {:noreply, %{state | queued_prompts: queued}}
  end

  def handle_info({:acp_prompt_cancelling, request_id, sid, reason}, state) do
    case state.prompts[sid] do
      %{request_id: ^request_id} ->
        {:noreply, put_in(state.prompts[sid][:cancel_reason], reason)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:acp_prompt_orphan_resolved, conn, request_id, sid}, %{conn: conn} = state) do
    case state.prompts[sid] do
      %{from: from, request_id: ^request_id} = prompt ->
        reason = prompt_failure(prompt, :prompt_worker_exit)
        settle_prompt(state, sid, from, {:error, reason})

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:acp_prompt_orphan_resolved, _conn, _request_id, _sid}, state),
    do: {:noreply, state}

  def handle_info({:acp_prompt_teardown, conn, request_id, sid, reason}, %{conn: conn} = state) do
    case state.prompts[sid] do
      %{request_id: ^request_id} -> teardown_prompt_connection(state, sid, reason)
      _ -> {:noreply, state}
    end
  end

  def handle_info({:acp_prompt_teardown, _conn, _request_id, _sid, _reason}, state),
    do: {:noreply, state}

  def handle_info({:prompt_done, sid, from, result}, state) do
    settle_prompt(state, sid, from, result)
  end

  defp settle_prompt(state, sid, from, result) do
    case state.prompts[sid] do
      %{from: ^from} = prompt ->
        stop_prompt_worker(prompt)
        finish_prompt(state, sid, from, result)

      _ ->
        {:noreply, state}
    end
  end

  defp finish_prompt(state, sid, from, result) do
    messages = state.chunks |> Map.get(sid, []) |> assistant_messages()
    text = Enum.map_join(messages, & &1.text)

    reply =
      case result do
        {:ok, response} ->
          stop_reason = response["stopReason"] || "unknown"
          reply = %{stop_reason: stop_reason, text: text, messages: messages}

          prompt_meta =
            Map.put(reply, :non_text_work?, state.prompts[sid][:non_text_work] == true)

          error =
            cond do
              stop_reason == "cancelled" and Tightbeam.Application.draining?() ->
                if state.harness == :antigravity,
                  do: incomplete_prompt(:shutdown_cancelled, reply),
                  else: {:error, {:interrupted_outcome_unknown, :shutdown_cancelled}}

              state.harness == :antigravity and stop_reason == "cancelled" ->
                incomplete_prompt(:antigravity_prompt_cancelled, reply)

              state.harness == :antigravity and response[:permission_refused] == true and
                  String.trim(text) == "" ->
                incomplete_prompt(:antigravity_permission_refused, reply)

              true ->
                prompt_result_error(state.harness, prompt_meta)
            end

          case error do
            {:error, reason} ->
              {:error, reason}

            nil ->
              if stop_reason == "refusal" and is_nil(state.prompts[sid][:non_refusal_output]) do
                {:ok, Map.put(reply, :work_outcome, :did_not_perform)}
              else
                {:ok, reply}
              end
          end

        {:error, reason} ->
          {:error, failed_prompt_reason(state.harness, reason, messages)}
      end

    GenServer.reply(from, reply)

    state = %{
      state
      | prompts: Map.delete(state.prompts, sid),
        chunks: Map.delete(state.chunks, sid)
    }

    next_prompt(state, sid)
  end

  # Cancellation confirms the prompt stopped, not that its earlier effects were
  # undone. Keep useful replies for the terminal transaction without declaring
  # the promised work complete or replaying it.
  defp incomplete_prompt(cause, reply) do
    reason = {:interrupted_outcome_unknown, cause}

    if String.trim(reply.text) == "" do
      {:error, reason}
    else
      {:error, {:prompt_incomplete, reason, reply}}
    end
  end

  defp prompt_result_error(harness, reply) do
    module = adapter_harness(harness)
    Code.ensure_loaded!(module)

    if function_exported?(module, :prompt_result_error, 1) do
      module.prompt_result_error(reply)
    end
  end

  defp failed_prompt_reason(harness, reason, messages) do
    module = adapter_harness(harness)
    Code.ensure_loaded!(module)

    if function_exported?(module, :failed_prompt_reason, 2),
      do: module.failed_prompt_reason(reason, messages),
      else: reason
  end

  defp next_prompt(state, sid) do
    case Enum.find_index(state.queued_prompts, &(&1.sid == sid)) do
      nil ->
        {:noreply, state}

      index ->
        {queued, rest} = List.pop_at(state.queued_prompts, index)
        if queued.timer, do: Process.cancel_timer(queued.timer)
        start_prompt(%{state | queued_prompts: rest}, sid, queued.text, queued.opts, queued.from)
    end
  end

  defp prompt_failure(prompt, fallback) do
    case Map.get(prompt, :cancel_reason) do
      :prompt_timeout -> :prompt_timeout
      reason -> Map.get(prompt, :failure) || reason || fallback
    end
  end

  defp stop_prompt_worker(%{worker: nil}), do: :ok

  defp stop_prompt_worker(%{worker: pid, monitor: ref}) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    Process.demonitor(ref, [:flush])
  end

  defp teardown_prompt_connection(state, cause_sid, cause) do
    # A PID is a generation identity. Never resolve a name here: a late
    # deadline is not permission to terminate its replacement.
    conn_monitor = Process.monitor(state.conn)
    Process.unlink(state.conn)
    Process.exit(state.conn, :kill)

    receive do
      {:DOWN, ^conn_monitor, :process, _pid, _reason} -> :ok
    end

    collateral = {:prompt_interrupted, {:cancel_unacknowledged, cause_sid}}

    for {sid, prompt} <- state.prompts do
      stop_prompt_worker(prompt)
      reason = prompt_failure(prompt, if(sid == cause_sid, do: cause, else: collateral))
      GenServer.reply(prompt.from, {:error, reason})
    end

    for queued <- state.queued_prompts do
      if queued.timer, do: Process.cancel_timer(queued.timer)
      GenServer.reply(queued.from, {:error, {:acp_request_not_dispatched, collateral}})
    end

    {:stop, {:prompt_cancel_unacknowledged, cause_sid},
     %{state | prompts: %{}, queued_prompts: [], chunks: %{}}}
  end

  def handle_info({:subagent_event_ingested, event_ref, {:ok, _result}}, state) do
    {:noreply, clear_subagent_task(state, event_ref)}
  end

  def handle_info({:subagent_event_ingested, event_ref, {:error, reason}}, state) do
    {context, state} = pop_subagent_task(state, event_ref)

    Logger.error(
      "subagent event ingestion failed retry=false context=#{inspect(context)} reason=#{inspect(reason)}"
    )

    {:noreply, state}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Enum.find(state.prompts, fn {_sid, prompt} -> prompt.monitor == monitor end) do
      {sid, prompt} ->
        prompt =
          prompt
          |> Map.put(:worker, nil)
          |> Map.put(:monitor, nil)
          |> Map.put_new(:failure, {:prompt_worker_exit, reason})

        {:noreply,
         %{
           state
           | prompts: Map.put(state.prompts, sid, prompt)
         }}

      nil ->
        subagent_down(state, monitor, reason)
    end
  end

  defp subagent_down(state, monitor, reason) do
    case Enum.find(state.subagent_tasks, fn {_event_ref, task} -> task.monitor == monitor end) do
      {event_ref, task} ->
        Logger.error(
          "subagent event ingestion failed retry=false context=#{inspect(task.context)} " <>
            "reason=#{inspect({:task_exit, reason})}"
        )

        {:noreply, %{state | subagent_tasks: Map.delete(state.subagent_tasks, event_ref)}}

      nil ->
        {:noreply, state}
    end
  end

  # The harness OS process died. The Conn survives that (closed, failing
  # pendings) but survival here would WEDGE the org: the coordinator
  # monitors THIS process, so staying alive means no adapter_down row, no
  # generation bump, no fresh adapter — every future turn fails against a
  # dead conn until a deploy. Dying is the contract: :DOWN fires, the
  # death is recorded, the next turn boots a replacement and re-adopts
  # sessions. (Found by the soak driver's A3 audit: an adapter SIGKILL
  # left zero substrate records.)
  def handle_info({:acp_exit, status}, state) do
    reason = adapter_failure_reason({:acp_exit, status}, state.stderr_path, state.stderr_offset)

    # A draining gateway takes its harnesses down with it — that death is
    # lifecycle, not fault (#98). {:shutdown, reason} keeps the detail for the
    # coordinator's adapter_down row while OTP skips the [error] crash report.
    if Tightbeam.Application.draining?() do
      Logger.info("adapter exited with the draining gateway: #{inspect(reason)}")
      {:stop, {:shutdown, reason}, state}
    else
      {:stop, reason, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # The model a session runs is adapter memory (`models`, plus `config_options`
  # for its label) that many paths change: create, load, set, a harness-initiated
  # config_option_update, a refused model, unload. Instead of instrumenting each,
  # the three callbacks report the difference when they return. The hook only
  # sends a message; it never calls back into this process.
  defoverridable handle_call: 3, handle_cast: 2, handle_info: 2

  @impl true
  def handle_call(message, from, state),
    do: message |> super(from, state) |> report_running_model(state)

  @impl true
  def handle_cast(message, state), do: message |> super(state) |> report_running_model(state)

  @impl true
  def handle_info(message, state), do: message |> super(state) |> report_running_model(state)

  defp report_running_model(result, %__MODULE__{} = before) do
    with %__MODULE__{on_running_model: hook} = current when is_function(hook, 2) <-
           callback_state(result),
         true <-
           before.models != current.models or before.config_options != current.config_options do
      before.models
      |> Map.keys()
      |> Kernel.++(Map.keys(current.models))
      |> Enum.uniq()
      |> Enum.each(fn sid ->
        if running_model_report(current, sid) != running_model_report(before, sid),
          do: emit_running_model(current, sid)
      end)
    end

    result
  end

  defp report_running_model(result, _before), do: result

  defp emit_running_model(%{on_running_model: hook} = state, sid) when is_function(hook, 2) do
    hook.(sid, running_model_report(state, sid))
  rescue
    error -> Logger.warning("running-model report failed: #{Exception.message(error)}")
  end

  defp emit_running_model(_state, _sid), do: :ok

  defp callback_state({:reply, _reply, state}), do: state
  defp callback_state({:reply, _reply, state, _extra}), do: state
  defp callback_state({:noreply, state}), do: state
  defp callback_state({:noreply, state, _extra}), do: state
  defp callback_state({:stop, _reason, state}), do: state
  defp callback_state({:stop, _reason, _reply, state}), do: state
  defp callback_state(_other), do: nil

  defp running_model_report(state, sid) do
    case Map.get(state.models, sid) do
      %Model{family: family} = model -> %{id: family, label: readable_label(state, sid, model)}
      _ -> nil
    end
  end

  # A label that only repeats the raw model id says nothing a reader lacks.
  defp readable_label(state, sid, %Model{family: family} = model) do
    case model_option(state, sid) do
      %{"name" => label, "value" => value} when label in [family, value] -> nil
      %{"name" => label} -> if label == Model.to_ref(model), do: nil, else: label
      nil -> nil
    end
  end

  defp model_label(state, sid) do
    case model_option(state, sid) do
      %{"name" => name} -> name
      nil -> nil
    end
  end

  # The offered option for the session's model. A model a harness reported by
  # a wire value is held by its public identity, so match either one.
  defp model_option(state, sid) do
    with %Model{} = model <- Map.get(state.models, sid),
         options when is_list(options) <- Map.get(state.config_options, sid),
         %{} = config <- model_config_option(%{"configOptions" => options}),
         %{"name" => name} = option when is_binary(name) <-
           selected_model_option(config, Model.to_ref(model)) ||
             public_model_option(state.preset, config, model) do
      option
    else
      _ -> nil
    end
  end

  defp public_model_option(preset, config, %Model{} = model) do
    current = config["currentValue"]

    config
    |> Map.get("options", [])
    |> Enum.flat_map(fn
      %{"options" => nested} when is_list(nested) -> nested
      option -> [option]
    end)
    |> Enum.filter(fn
      %{"value" => value} = option when is_binary(value) ->
        case public_option_model(preset, option) do
          %Model{family: family, context: context} ->
            family == model.family and context == model.context

          nil ->
            false
        end

      _ ->
        false
    end)
    # Several options can name one model (`default` and `sonnet`). Prefer the
    # one whose wire value names it, then the harness's current value.
    |> Enum.sort_by(
      &{not String.contains?(model.family, Model.parse_ref(&1["value"]).family),
       &1["value"] != current}
    )
    |> List.first()
  end

  # ACP's public `messageId` is the boundary authority when present. If it is
  # absent, preserve the legacy anonymous-group accumulator and assign each new
  # group a generated public id at its first chunk; do not infer boundaries from
  # content or timestamps.
  defp assistant_message_id(%{"messageId" => id}) when is_binary(id) and id != "", do: id
  defp assistant_message_id(_update), do: nil

  defp logical_assistant_message_id(turn, groups, message_id) when is_binary(message_id) do
    stored_id = if is_map(turn), do: Map.get(Map.get(turn, :message_ids, %{}), message_id)

    case stored_id do
      logical_id when is_binary(logical_id) ->
        logical_id

      _ ->
        case Enum.find(groups, &(&1.message_id == message_id)) do
          %{logical_message_id: logical_id} when is_binary(logical_id) -> logical_id
          _ -> "s_" <> Tightbeam.Id.uuid4()
        end
    end
  end

  defp logical_assistant_message_id(turn, groups, nil) when is_map(turn) do
    case groups do
      [%{message_id: nil, logical_message_id: logical_id} | _] when is_binary(logical_id) ->
        logical_id

      _ ->
        "s_" <> Tightbeam.Id.uuid4()
    end
  end

  defp logical_assistant_message_id(_turn, _groups, _message_id), do: nil

  defp remember_logical_assistant_message(state, sid, message_id, logical_message_id)
       when is_binary(message_id) and is_binary(logical_message_id) do
    case state.tool_turns[sid] do
      turn when is_map(turn) ->
        message_ids =
          Map.update(
            Map.get(turn, :message_ids, %{}),
            message_id,
            logical_message_id,
            & &1
          )

        put_in(state.tool_turns[sid], Map.put(turn, :message_ids, message_ids))

      _ ->
        state
    end
  end

  defp remember_logical_assistant_message(state, _sid, _message_id, _logical_message_id),
    do: state

  defp accumulate_assistant_chunk(groups, message_id, logical_message_id, text)
       when is_binary(message_id) do
    case Enum.find_index(groups, &(&1.message_id == message_id)) do
      nil ->
        [
          %{
            message_id: message_id,
            logical_message_id: logical_message_id,
            chunks: prepend_text_chunk([], text)
          }
          | groups
        ]

      index ->
        List.update_at(groups, index, fn group ->
          %{group | chunks: prepend_text_chunk(group.chunks, text)}
        end)
    end
  end

  defp accumulate_assistant_chunk(
         [%{message_id: nil, chunks: chunks} = group | rest],
         nil,
         logical_message_id,
         text
       )
       when is_binary(logical_message_id),
       do: [
         %{
           group
           | logical_message_id: logical_message_id,
             chunks: prepend_text_chunk(chunks, text)
         }
         | rest
       ]

  defp accumulate_assistant_chunk(groups, nil, logical_message_id, text)
       when is_binary(logical_message_id),
       do: [
         %{
           message_id: nil,
           logical_message_id: logical_message_id,
           chunks: prepend_text_chunk([], text)
         }
         | groups
       ]

  defp accumulate_assistant_chunk(
         [%{message_id: nil, chunks: chunks} = group | rest],
         nil,
         _logical_message_id,
         text
       )
       when is_binary(text),
       do: [%{group | chunks: [text | chunks]} | rest]

  defp accumulate_assistant_chunk(groups, nil, _logical_message_id, text) when is_binary(text),
    do: [%{message_id: nil, logical_message_id: nil, chunks: [text]} | groups]

  defp accumulate_assistant_chunk(groups, nil, _logical_message_id, _text), do: groups

  defp prepend_text_chunk(chunks, text) when is_binary(text), do: [text | chunks]
  defp prepend_text_chunk(chunks, _text), do: chunks

  defp assistant_messages([]), do: [%{message_id: nil, logical_message_id: nil, text: ""}]

  defp assistant_messages(groups) do
    groups
    |> Enum.reverse()
    |> Enum.map(fn %{message_id: message_id, logical_message_id: logical_id, chunks: chunks} ->
      %{
        message_id: message_id,
        logical_message_id: logical_id,
        text: chunks |> Enum.reverse() |> Enum.join()
      }
    end)
  end

  # A crash report or :sys.get_status shows which adapter this is and where its
  # sessions stand. The streamed chunks, callbacks and preset stay out: they
  # carry prompt and harness text. A message can carry a prompt, so it is
  # redacted whole.
  @impl GenServer
  def format_status(status) do
    status
    |> Map.update(:state, :redacted, &status_state/1)
    |> Map.put(:message, :redacted)
  end

  defp status_state(%__MODULE__{} = state) do
    %{
      harness: state.harness,
      conn: state.conn,
      stderr_path: state.stderr_path,
      stderr_offset: state.stderr_offset,
      sessions: MapSet.to_list(state.known),
      unprompted: MapSet.to_list(state.unprompted),
      models: state.models,
      redacted: [:chunks, :preset, :config_options, :switchable_models, :callbacks]
    }
  end

  defp status_state(_state), do: :redacted

  defp maybe_emit_account_update(state, update) do
    emit_auth_classification(state, update)
  end

  defp emit_auth_classification(state, event) do
    with classification when classification != :unknown <-
           adapter_harness(state.harness).classify_auth_event(event),
         handler when is_function(handler, 2) <- state.on_auth_event do
      handler.(classification, event)
    end
  end

  defp maybe_emit_subagent_event(state, sid, update) do
    {sid, state} = accountable_subagent_root(state, sid, update)

    case state.on_subagent_event do
      handler when is_function(handler, 2) ->
        case handler.(sid, update) do
          {:async, event_ref, pid, context} ->
            monitor = Process.monitor(pid)

            state =
              put_in(state.subagent_tasks[event_ref], %{
                monitor: monitor,
                context: context
              })

            send(pid, {:consume_subagent_event, event_ref, self()})
            state

          {:error, context, reason} ->
            Logger.error(
              "subagent event ingestion failed retry=false context=#{inspect(context)} " <>
                "reason=#{inspect(reason)}"
            )

            state

          _other ->
            state
        end

      _other ->
        state
    end
  end

  # Native nested-child updates name their immediate parent ACP session. Only
  # top-level sessions have durable harness pointers, so remember the root when
  # each child is announced and attribute every descendant update to that root.
  defp accountable_subagent_root(state, sid, update) do
    root_sid = Map.get(state.subagent_roots, sid, sid)

    case adapter_harness(state.harness).classify_subagent_event(update) do
      {:subagent_start, %{subagent_ref: child_sid}} when is_binary(child_sid) ->
        state =
          state
          |> mark_non_refusal_output(root_sid)
          |> mark_non_text_work(root_sid)

        {root_sid, put_in(state.subagent_roots[child_sid], root_sid)}

      {:subagent_start, _} ->
        state =
          state
          |> mark_non_refusal_output(root_sid)
          |> mark_non_text_work(root_sid)

        {root_sid, state}

      _other ->
        {root_sid, state}
    end
  end

  defp drop_subagent_root(roots, sid) do
    Map.reject(roots, fn {child_sid, root_sid} -> child_sid == sid or root_sid == sid end)
  end

  defp clear_subagent_task(state, event_ref) do
    {_context, state} = pop_subagent_task(state, event_ref)
    state
  end

  defp pop_subagent_task(state, event_ref) do
    case Map.pop(state.subagent_tasks, event_ref) do
      {nil, tasks} ->
        {%{event_ref: event_ref}, %{state | subagent_tasks: tasks}}

      {%{monitor: monitor, context: context}, tasks} ->
        Process.demonitor(monitor, [:flush])
        {context, %{state | subagent_tasks: tasks}}
    end
  end

  ## Model application (the fable-trap rule)

  defp establish_new_session_model(state, sid, %Model{} = model, _result, request_timeout),
    do: apply_model_to_session(state, sid, model, request_timeout)

  defp establish_new_session_model(state, sid, _unknown, result, _request_timeout) do
    case model_ref_from_config(result, state.preset.effort_config) do
      {:ok, reported_model} -> {:ok, public_model(state, sid, result, reported_model), result}
      :error -> {:ok, :unknown, result}
    end
  end

  defp remember_model(state, sid, %Model{} = model) do
    usage =
      if Map.get(state.models, sid) == model,
        do: state.context_usage,
        else: Map.delete(state.context_usage, sid)

    %{state | models: Map.put(state.models, sid, model), context_usage: usage}
  end

  defp remember_model(state, sid, _unknown) do
    %{
      state
      | models: Map.delete(state.models, sid),
        context_usage: Map.delete(state.context_usage, sid)
    }
  end

  defp remember_context_usage(state, sid, %{"sessionUpdate" => "usage_update"} = update)
       when is_binary(sid) do
    observation =
      ContextUsage.observe(
        update,
        Map.get(state.models, sid),
        System.monotonic_time(:millisecond)
      )

    state
    |> put_in([Access.key(:context_usage), sid], observation)
    |> record_notification_fields(sid, [:context_usage])
  end

  defp remember_context_usage(state, _sid, _update), do: state

  defp remember_tool_turn(state, sid, opts) do
    case {Keyword.get(opts, :session_key), Keyword.get(opts, :turn_seq)} do
      {session_key, turn_seq}
      when is_binary(session_key) and is_integer(turn_seq) and turn_seq > 0 ->
        put_in(state.tool_turns[sid], %{
          session_key: session_key,
          turn_seq: turn_seq,
          message_ids: %{}
        })

      _ ->
        state
    end
  end

  defp remember_non_refusal_output(
         state,
         sid,
         %{
           "sessionUpdate" => "agent_message_chunk",
           "content" => content
         } = update
       )
       when is_map(content) do
    cond do
      get_in(update, ["_meta", "tightbeam.dev/providerRefusal"]) == true or
          match?(%{"type" => "text", "text" => ""}, content) ->
        state

      match?(%{"type" => "text", "text" => text} when is_binary(text), content) ->
        mark_non_refusal_output(state, sid)

      true ->
        state
        |> mark_non_refusal_output(sid)
        |> mark_non_text_work(sid)
    end
  end

  defp remember_non_refusal_output(state, sid, %{"sessionUpdate" => kind} = update)
       when kind in ["tool_call", "tool_call_update"] do
    if compaction_tool_call?(state, sid, update) do
      state
    else
      root_sid = Map.get(state.subagent_roots, sid, sid)

      state
      |> mark_non_refusal_output(root_sid)
      |> mark_non_text_work(root_sid)
    end
  end

  defp remember_non_refusal_output(state, _sid, _update), do: state

  defp mark_non_refusal_output(state, sid) do
    case state.prompts[sid] do
      nil -> state
      %{non_refusal_output: true} -> state
      _prompt -> put_in(state.prompts[sid][:non_refusal_output], true)
    end
  end

  defp mark_non_text_work(state, sid) do
    case state.prompts[sid] do
      nil -> state
      %{non_text_work: true} -> state
      _prompt -> put_in(state.prompts[sid][:non_text_work], true)
    end
  end

  defp record_tool_call(%{harness: :antigravity} = state, _sid, _update), do: state

  defp record_tool_call(state, sid, %{"sessionUpdate" => kind} = update)
       when is_binary(sid) and kind in ["tool_call", "tool_call_update"] do
    root_sid = Map.get(state.subagent_roots, sid, sid)

    with true <- Harness.records_tool_calls?(state.harness),
         %{session_key: session_key, turn_seq: turn_seq} <- state.tool_turns[root_sid],
         id when is_binary(id) and id != "" <- update["toolCallId"] do
      key = {root_sid, id}
      pending = Map.get(state.pending_tool_calls, key, %{})

      context_usage_before =
        Map.get(pending, :context_usage_before) ||
          context_usage_label(state.context_usage[sid])

      context_compaction? = compaction_tool_call?(state, sid, update)

      compaction_from =
        Map.get(pending, :compaction_from) ||
          if(context_compaction?, do: context_usage_before, else: nil)

      output = Map.get(pending, :output, "") <> Tightbeam.ToolCalls.command_output_chunk(update)
      terminal? = Tightbeam.ToolCalls.terminal_status?(update["status"])

      fields =
        if terminal?,
          do: update |> Tightbeam.ToolCalls.with_command_output(output),
          else: update

      fields =
        fields
        |> Tightbeam.ToolCalls.normalize_notification()
        |> put_activity_input(state.harness, update)

      pending_fields = Map.get(pending, :fields, %{})

      known? = Map.has_key?(state.pending_tool_calls, key)

      if known? and not Tightbeam.ToolCalls.terminal_status?(Map.get(fields, :status)) do
        # ACP can emit one update per output chunk or progress message. Once
        # the row exists, keep nonterminal updates in adapter memory so only
        # first sight and terminal updates take the database writer.
        pending =
          %{
            fields: Tightbeam.ToolCalls.merge_pending(pending_fields, fields),
            context_usage_before: context_usage_before
          }
          |> put_pending_output(output)

        pending =
          if compaction_from,
            do: Map.put(pending, :compaction_from, compaction_from),
            else: pending

        put_in(state.pending_tool_calls[key], pending)
      else
        case Tightbeam.ToolCalls.observe(
               state.db,
               session_key,
               turn_seq,
               id,
               fields,
               pending_fields,
               compaction_from,
               &adapter_activity_changed/2
             ) do
          {:ok, :started} ->
            pending =
              put_pending_output(
                %{fields: %{}, context_usage_before: context_usage_before},
                output
              )

            pending =
              if compaction_from,
                do: Map.put(pending, :compaction_from, compaction_from),
                else: pending

            put_in(state.pending_tool_calls[key], pending)

          {:ok, :buffered} ->
            pending =
              %{
                fields: Tightbeam.ToolCalls.merge_pending(pending_fields, fields),
                context_usage_before: context_usage_before
              }
              |> put_pending_output(output)

            pending =
              if compaction_from,
                do: Map.put(pending, :compaction_from, compaction_from),
                else: pending

            put_in(state.pending_tool_calls[key], pending)

          {:ok, result} when result in [:ended, :unchanged] ->
            update_in(state.pending_tool_calls, &Map.delete(&1, key))

          {:error, reason} ->
            Logger.error(
              "tool-call persistence failed session=#{session_key} harness_call=#{id} reason=#{inspect(reason)}"
            )

            state
        end
      end
    else
      _ -> state
    end
  rescue
    error ->
      Logger.error("tool-call persistence failed reason=#{Exception.message(error)}")
      state
  end

  defp record_tool_call(state, _sid, _update), do: state

  # Only a harness whose pinned adapter version has a field mapping reports
  # activity; the raw notification is read before any gateway rewriting.
  # A work item's plan may select this call's outcome; the plan re-reads it in
  # the transaction that commits the immutable tool.ended event.
  defp adapter_activity_changed(txn, event),
    do: Tightbeam.WorkItemSummary.source_changed_in_txn(txn, {:adapter_activity, event})

  defp put_activity_input(fields, harness, update) do
    case Tightbeam.ToolActivity.mapping(harness, Harness.module!(harness).adapter_version()) do
      nil -> fields
      mapping -> Map.put(fields, :activity_input, Tightbeam.ToolActivity.input(mapping, update))
    end
  end

  defp context_usage_label({:ok, %{used: used, size: size}}),
    do: "#{used}/#{size} tokens"

  defp context_usage_label(_observation), do: "unknown"

  defp compaction_tool_call?(state, sid, update) do
    Tightbeam.ToolCalls.context_compaction?(update) or
      MapSet.member?(state.compaction_tool_calls, compaction_key(state, sid, update))
  end

  defp put_pending_output(pending, ""), do: pending
  defp put_pending_output(pending, output), do: Map.put(pending, :output, output)

  # The Codex adapter (2.x) identifies a compaction only on its starting tool call, so the
  # tool call ID is remembered until that tool call reaches a terminal status.
  defp track_compaction_tool_call(state, sid, %{"sessionUpdate" => kind} = update)
       when kind in ["tool_call", "tool_call_update"] do
    key = compaction_key(state, sid, update)

    cond do
      Tightbeam.ToolCalls.terminal_status?(update["status"]) ->
        update_in(state.compaction_tool_calls, &MapSet.delete(&1, key))

      Tightbeam.ToolCalls.context_compaction?(update) ->
        update_in(state.compaction_tool_calls, &MapSet.put(&1, key))

      true ->
        state
    end
  end

  defp track_compaction_tool_call(state, _sid, _update), do: state

  defp compaction_key(state, sid, update),
    do: {Map.get(state.subagent_roots, sid, sid), update["toolCallId"]}

  defp drop_compaction_tool_calls(compaction_tool_calls, sid) do
    MapSet.reject(compaction_tool_calls, fn {root_sid, _tool_call_id} -> root_sid == sid end)
  end

  defp drop_pending_tool_calls(pending_tool_calls, sid) do
    Map.reject(pending_tool_calls, fn {{root_sid, _tool_call_id}, _pending} -> root_sid == sid end)
  end

  defp apply_model_to_session(state, sid, model_ref) do
    apply_model_to_session(state, sid, model_ref, 60_000)
  end

  defp apply_model_to_session(state, sid, model_ref, request_timeout)
       when is_integer(request_timeout) or request_timeout == :infinity do
    apply_model_to_session(state, sid, model_ref, fn method, params ->
      Conn.request(state.conn, method, params, timeout: request_timeout, diagnostic: true)
    end)
  end

  defp apply_model_to_session(state, sid, %Model{} = model_ref, request) do
    effort = model_ref.effort
    effort_config = state.preset.effort_config

    with {:ok, base_result} <- apply_model_value(state, sid, model_ref, request),
         {:ok, effort_result} <-
           (if effort && effort_config do
              case request.("session/set_config_option", %{
                     sessionId: sid,
                     configId: effort_config,
                     value: effort
                   }) do
                {:error, reason} ->
                  reported =
                    case model_ref_from_config(base_result, effort_config) do
                      {:ok, actual} ->
                        actual = public_model(state, sid, base_result, actual)

                        %{
                          family: actual.family,
                          context: actual.context,
                          effort: actual.effort
                        }

                      :error ->
                        nil
                    end

                  {:error,
                   config_failure(
                     reason,
                     "effort",
                     effort_config,
                     effort,
                     result_options(base_result, effort_config) ||
                       reported_options(state, sid, effort_config),
                     reported
                   )}

                ok ->
                  ok
              end
            else
              {:ok, base_result}
            end) do
      reported_result = merge_reported_config(base_result, effort_result)

      case model_ref_from_config(reported_result, effort_config) do
        {:ok, applied_model} ->
          {:ok, public_model(state, sid, reported_result, applied_model), reported_result}

        :error ->
          {:ok, :unknown, reported_result}
      end
    end
  end

  defp apply_model_value(state, sid, %Model{} = model_ref, request) do
    values =
      if state.preset[:model_wire_by_name] do
        cursor_model_values(state, sid, model_ref)
      else
        [Model.to_ref(model_ref)]
      end

    Enum.reduce_while(values, {:error, :model_unavailable}, fn value, _previous ->
      case request.("session/set_config_option", %{
             sessionId: sid,
             configId: "model",
             value: value
           }) do
        {:error, %{"code" => -32_602} = reason} ->
          failure = {:error, model_failure(state, sid, reason, value)}
          if state.preset[:model_wire_by_name], do: {:cont, failure}, else: {:halt, failure}

        {:error, reason} ->
          {:halt, {:error, model_failure(state, sid, reason, value)}}

        result ->
          {:halt, result}
      end
    end)
  end

  defp merge_reported_config(%{"configOptions" => before}, %{"configOptions" => latest})
       when is_list(before) and is_list(latest) do
    ids = MapSet.new(Enum.map(latest, &option_id/1))
    %{"configOptions" => Enum.reject(before, &MapSet.member?(ids, option_id(&1))) ++ latest}
  end

  defp merge_reported_config(before, _after), do: before

  # Cursor's closed ACP wire enum uses decorated values that its option names
  # map to public refs. Claude and Codex never enter this path.
  defp cursor_model_values(state, sid, model_ref) do
    canonical = Model.to_ref(model_ref)

    aliases =
      state.preset
      |> Map.get(:model_option_aliases, %{})
      |> Enum.filter(fn {_wire, public} -> public == canonical end)
      |> Enum.map(&elem(&1, 0))

    named =
      state.config_options
      |> Map.get(sid, [])
      |> then(&model_option_entries(%{"configOptions" => &1}))
      |> Enum.filter(&(&1["name"] == canonical and is_binary(&1["value"])))
      |> Enum.map(& &1["value"])

    Enum.uniq([canonical | aliases ++ named])
  end

  # A harness may report its current model as a wire value (Claude's `haiku`,
  # Cursor's decorated enum). Name it by the same public identity the catalog
  # gives that option, so the running model matches its catalog row.
  defp public_model(state, sid, result, %Model{} = reported) do
    config =
      model_config_option(result) ||
        model_config_option(%{"configOptions" => Map.get(state.config_options, sid, [])})

    with %{} <- config,
         %{} = option <- selected_model_option(config, Model.to_ref(reported)),
         %Model{} = public <- public_option_model(state.preset, option) do
      %{public | effort: reported.effort}
    else
      _ -> reported
    end
  end

  defp strict_apply(state, sid, %Model{} = model_ref, deadline) do
    request = fn _method, %{configId: config_id, value: value} ->
      strict_model_request(state, sid, config_id, value, deadline)
    end

    apply_model_to_session(state, sid, model_ref, request)
  end

  defp strict_model_request(state, sid, config_id, value, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      remaining when remaining > 0 ->
        Conn.request(
          state.conn,
          "session/set_config_option",
          %{sessionId: sid, configId: config_id, value: value},
          timeout: remaining,
          diagnostic: true
        )

      _expired ->
        # The caller's own deadline ran out before this request was sent.
        {:error,
         ErrorDiagnostic.diagnosed(
           :timeout,
           ErrorDiagnostic.new("timeout",
             operation: "session/set_config_option",
             origin: "caller_deadline",
             sent: false
           )
         )}
    end
  end

  defp remember_config_model(
         state,
         sid,
         %{"sessionUpdate" => "config_option_update", "configOptions" => options}
       )
       when is_list(options) do
    state =
      state
      |> remember_switchable_models(sid, %{"configOptions" => options})
      |> remember_config_options(sid, %{"configOptions" => options})
      |> record_notification_fields(sid, [:config_options])

    state =
      if canonical_offered_models(state.preset, %{"configOptions" => options}) == [],
        do: state,
        else: record_notification_fields(state, sid, [:switchable_models])

    remember_reported_config_model(state, sid, options)
  end

  defp remember_config_model(
         state,
         _sid,
         %{"sessionUpdate" => "config_option_update", "configOptions" => _options}
       ) do
    Logger.warning("Ignoring ACP config_option_update because configOptions is not a list")
    state
  end

  defp remember_config_model(state, _sid, _update), do: state

  defp drop_model_residency(state, sid) do
    # A failed set/read-back leaves the harness value unknown. Keeping
    # either cache entry would let the next residency pass project memory over
    # the owner; forgetting residency forces that pass through session/load.
    %{
      state
      | known: MapSet.delete(state.known, sid),
        identity_sessions: Map.delete(state.identity_sessions, sid),
        models: Map.delete(state.models, sid),
        context_usage: Map.delete(state.context_usage, sid),
        unprompted: MapSet.delete(state.unprompted, sid),
        switchable_models: Map.delete(state.switchable_models, sid),
        config_options: Map.delete(state.config_options, sid)
    }
  end

  defp remember_switchable_models(state, sid, result) do
    models = canonical_offered_models(state.preset, result)

    if models == [] do
      state
    else
      put_in(state.switchable_models[sid], models)
    end
  end

  defp remember_config_options(state, sid, %{"configOptions" => options})
       when is_list(options),
       do: put_in(state.config_options[sid], options)

  defp remember_config_options(state, sid, _result),
    do: put_in(state.config_options, Map.delete(state.config_options, sid))

  defp remember_reported_config(state, sid, %{"configOptions" => options} = reported)
       when is_list(options) do
    prior = %{"configOptions" => Map.get(state.config_options, sid, [])}
    remember_config_options(state, sid, merge_reported_config(prior, reported))
  end

  defp remember_reported_config(state, _sid, _reported), do: state

  defp advertised_fast_option(state, sid) do
    with {:ok, options} <- Map.fetch(state.config_options, sid),
         %{} = option <-
           Enum.find(options, &(option_id(&1) in ["fast", "fast-mode"])) do
      {:ok, option}
    else
      nil -> {:error, :fast_unsupported}
      :error -> {:error, :runtime_config_unknown}
      _ -> {:error, :fast_unsupported}
    end
  end

  defp canonical_fast_status(state, sid) do
    with {:ok, option} <- advertised_fast_option(state, sid),
         {:ok, fast} <- canonical_fast_value(option_current_value(option)) do
      {:ok, %{fast: fast, option_id: option_id(option)}}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp fast_wire_value(option, requested) do
    # Ultrafast reads back as Fast on, but turning Fast on never selects it.
    offered = Enum.reject(option["options"] || [], &(&1["value"] == "ultrafast"))

    case Enum.find_value(offered, fn candidate ->
           value = candidate["value"]

           case canonical_fast_value(value) do
             {:ok, ^requested} -> {:found, value}
             _ -> nil
           end
         end) do
      {:found, value} ->
        {:ok, value}

      nil ->
        if option["type"] in ["boolean", "bool"] or is_boolean(option["currentValue"]),
          do: {:ok, requested == "on"},
          else: {:ok, requested}
    end
  end

  # Codex's speed option says "fast", and "ultrafast" on a model that has it.
  defp canonical_fast_value(value) when value in [true, "on", "enabled", "fast", "ultrafast"],
    do: {:ok, "on"}

  defp canonical_fast_value(value) when value in [false, "off", "disabled"], do: {:ok, "off"}
  defp canonical_fast_value(_value), do: {:error, :runtime_config_unknown}

  defp option_id(option), do: option["id"] || option["configId"]

  defp option_current_value(option) do
    if Map.has_key?(option, "currentValue"), do: option["currentValue"], else: option["value"]
  end

  defp canonical_offered_models(preset, result) do
    result
    |> model_option_entries()
    |> Enum.flat_map(&confirmed_option_models(preset, &1))
    |> Enum.uniq()
  end

  @doc false
  def antigravity_catalog_entries(result) do
    preset = Antigravity.session_config(%{}, "")
    options = result["configOptions"] || []
    selected = config_value(options, "model")

    efforts =
      case Enum.find(options, &((&1["id"] || &1["configId"]) == preset.effort_config)) do
        %{"options" => values} when is_list(values) ->
          for %{"value" => value} <- values, is_binary(value), do: value

        _ ->
          []
      end

    # The thinking-level option describes only the selected model. The session's
    # model list names each model's offered levels as `<model>-<level>`.
    variants =
      case result["models"] do
        %{"availableModels" => models} when is_list(models) ->
          for %{"modelId" => id} <- models, is_binary(id), into: MapSet.new(), do: id

        _ ->
          MapSet.new()
      end

    for %{"value" => value} = option <- model_option_entries(result),
        %Model{} = model <- [public_option_model(preset, option)] do
      offered =
        if value == selected,
          do: efforts,
          else: Enum.filter(efforts, &MapSet.member?(variants, "#{value}-#{&1}"))

      %{
        family: model.family,
        context: model.context,
        display_name: option["name"] || model.family,
        efforts: Enum.uniq(offered),
        max_input_tokens: nil,
        capabilities: %{},
        provider: :antigravity
      }
    end
    |> Enum.uniq_by(&{&1.family, &1.context})
  end

  defp confirmed_option_models(preset, option) do
    case public_option_model(preset, option) do
      %Model{} = model -> [model]
      nil -> []
    end
  end

  defp model_option_entries(%{"configOptions" => options}) when is_list(options) do
    case Enum.find(options, &((&1["id"] || &1["configId"]) == "model")) do
      %{"options" => values} when is_list(values) ->
        Enum.flat_map(values, fn
          %{"value" => value} = option when is_binary(value) -> [option]
          value when is_binary(value) -> [%{"value" => value, "name" => value}]
          _ -> []
        end)

      _ ->
        []
    end
  end

  defp model_option_entries(_result), do: []

  defp model_config_option(%{"configOptions" => options}) when is_list(options),
    do: Enum.find(options, &((&1["id"] || &1["configId"]) == "model"))

  defp model_config_option(_result), do: nil

  defp selected_model_option(config, value) do
    config
    |> Map.get("options", [])
    |> Enum.flat_map(fn
      %{"options" => nested} when is_list(nested) -> nested
      option -> [option]
    end)
    |> Enum.find_value(fn
      %{"value" => ^value} = option -> option
      ^value -> %{"value" => value, "name" => value}
      _ -> nil
    end)
  end

  defp public_option_model(preset, %{"value" => value} = option) when is_binary(value) do
    cond do
      Enum.any?(preset.canonical_model_prefixes, &String.starts_with?(value, &1)) ->
        Model.parse_ref(value)

      is_binary(Map.get(Map.get(preset, :model_option_aliases, %{}), value)) ->
        Model.parse_ref(preset.model_option_aliases[value])

      Map.get(preset, :confirmed_model_ids_only, false) ->
        nil

      # Wire-by-name presets: the option name IS the public ref — except where
      # the static alias table already names the option's public identity
      # (`auto`, whose display name "Auto Balance" is a label, not a ref).
      Map.get(preset, :model_wire_by_name, false) and is_binary(option["name"]) and
          not Map.has_key?(Map.get(preset, :model_option_aliases, %{}), value) ->
        Model.parse_ref(option["name"])

      option["name"] == value and String.contains?(value, "-") ->
        Model.parse_ref(value)

      true ->
        public_model_from_label(preset, option)
    end
  end

  defp public_option_model(_preset, _option), do: nil

  defp public_model_from_label(preset, option) do
    # Claude's wire aliases (for example `opus[1m]`) are not versioned.
    # Its offered label is, so derive the identity from the description or name
    # without a compiled list of model families.

    if "claude-" in preset.canonical_model_prefixes do
      public =
        Enum.find_value([option["description"], option["name"]], fn
          label when is_binary(label) ->
            case Regex.run(
                   ~r/\b([[:alpha:]][[:alnum:]-]*)\s+(\d+)(?:[. -](\d+))?(?=\s|$)/iu,
                   label
                 ) do
              [_, family, major, minor] when minor not in [nil, ""] ->
                Model.new("claude-#{String.downcase(family)}-#{major}-#{minor}")

              [_, family, major | _] ->
                Model.new("claude-#{String.downcase(family)}-#{major}")

              _ ->
                nil
            end

          _ ->
            nil
        end)

      wire_context = Model.parse_ref(option["value"]).context
      label_context = offered_label_context(option)

      case {public, wire_context, label_context} do
        {%Model{} = model, context, context} -> %{model | context: context}
        {%Model{} = model, nil, context} -> %{model | context: context}
        {%Model{} = model, context, nil} -> %{model | context: context}
        {%Model{}, _, _} -> nil
        {nil, _, _} -> nil
      end
    else
      nil
    end
  end

  defp offered_label_context(option) do
    Enum.find_value([option["description"], option["name"]], fn
      label when is_binary(label) ->
        case Regex.run(~r/\b(\d+(?:\.\d+)?[kmg])\s+context\b/iu, label) do
          [_, context] -> String.downcase(context)
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp remember_reported_config_model(state, sid, options) do
    if Enum.any?(options, &(option_id(&1) == "model")) do
      result = %{"configOptions" => options}

      case model_ref_from_config(result, state.preset.effort_config) do
        {:ok, model} ->
          remember_notification_model(state, sid, public_model(state, sid, result, model))

        :error ->
          remember_model(state, sid, :unknown)
      end
    else
      state
    end
  end

  defp remember_notification_model(state, sid, model) do
    fields = if state.models[sid] == model, do: [:models], else: [:models, :context_usage]

    state
    |> remember_model(sid, model)
    |> record_notification_fields(sid, fields)
  end

  defp model_ref_from_config(%{"configOptions" => options}, effort_id)
       when is_list(options) do
    model = config_value(options, "model")
    effort = config_value(options, effort_id)

    cond do
      not is_binary(model) ->
        :error

      is_nil(effort) ->
        {:ok, Model.parse_ref(model)}

      true ->
        {:ok, %{Model.parse_ref(model) | effort: effort}}
    end
  end

  defp model_ref_from_config(_, _effort_id), do: :error

  defp config_value(options, id) do
    case Enum.find(options, &((&1["id"] || &1["configId"]) == id)) do
      nil -> nil
      option -> option["currentValue"]
    end
  end

  defp set_mode(%{preserve_native_policy: true}, _sid, _request_timeout), do: :ok

  defp set_mode(state, sid, request_timeout) do
    case Conn.request(
           state.conn,
           "session/set_mode",
           %{
             sessionId: sid,
             modeId: state.preset.permission_mode
           },
           timeout: request_timeout,
           diagnostic: true
         ) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        {:error, {:mode_apply_failed, request_failure(reason, "session/set_mode")}}
    end
  end

  ## Failure evidence
  #
  # Each helper keeps the classification its callers already branch on and adds
  # a `Tightbeam.ErrorDiagnostic` node naming what failed. Callers compare
  # `ErrorDiagnostic.classified/1`; the turn entry points strip carriers.

  defp model_failure(state, sid, reason, value),
    do: config_failure(reason, "model", "model", value, reported_options(state, sid, "model"))

  defp reported_options(state, sid, config_id) do
    state.config_options
    |> Map.get(sid, [])
    |> result_options(config_id)
  end

  defp result_options(options, config_id) when is_list(options) do
    options
    |> Enum.find(&(option_id(&1) == config_id))
    |> case do
      %{"options" => options} when is_list(options) -> options
      _ -> nil
    end
  end

  defp result_options(%{"configOptions" => options}, config_id),
    do: result_options(options, config_id)

  defp result_options(_, _config_id), do: nil

  defp config_failure(reason, phase, config_id, value, options \\ nil, reported \\ nil),
    do:
      ErrorDiagnostic.diagnosed(
        ErrorDiagnostic.classified(reason),
        failure_node(reason, "session/set_config_option",
          phase: phase,
          config_id: config_id,
          value: value,
          offered_options: options,
          reported_current_model: reported
        )
      )

  defp request_failure(reason, operation),
    do:
      ErrorDiagnostic.diagnosed(
        ErrorDiagnostic.classified(reason),
        failure_node(reason, operation, [])
      )

  # A JSON-RPC error object came from the ACP adapter process; a transport
  # carrier already names its own origin; anything else has no known origin.
  defp failure_node(reason, operation, facts) do
    origin =
      case ErrorDiagnostic.classified(reason) do
        %{"code" => _} -> "acp_adapter"
        %{"message" => _} -> "acp_adapter"
        _ -> nil
      end

    ErrorDiagnostic.with_facts(reason, [operation: operation, origin: origin] ++ facts)
  end

  # The request succeeded but its result did not show the value asked for.
  # Only the identifying fields of the reported option are kept.
  defp readback_node(result, config_id, expected, phase, reason) do
    reported =
      case result do
        %{"configOptions" => options} when is_list(options) ->
          case Enum.find(options, &(is_map(&1) and option_id(&1) == config_id)) do
            nil -> "option_absent"
            option -> Map.take(option, ["id", "configId", "currentValue", "value"])
          end

        _ ->
          "configOptions_absent"
      end

    ErrorDiagnostic.new("unconfirmed",
      operation: "session/set_config_option",
      phase: phase,
      origin: "acp_adapter",
      config_id: config_id,
      expected: expected,
      reported: reported,
      reason: reason
    )
  end

  defp with_cleanup(reason, cleanup) do
    node =
      case cleanup do
        {:verified, sid} ->
          ErrorDiagnostic.new("cleanup",
            operation: "session/close",
            session_id: sid,
            status: "verified"
          )

        {:unverified, sid, close_reason} ->
          ErrorDiagnostic.new("cleanup",
            operation: "session/close",
            session_id: sid,
            status: "unverified",
            cause: ErrorDiagnostic.with_facts(close_reason, [])
          )
      end

    ErrorDiagnostic.diagnosed(
      ErrorDiagnostic.classified(reason),
      Map.put(ErrorDiagnostic.with_facts(reason, []), "cleanup", node)
    )
  end

  defp adapter_ready(opts) do
    # Boot completed — the only trustworthy health signal under lazy boot
    # (spawn success means nothing). The coordinator closes its circuit here.
    with ready when is_function(ready, 0) <- Keyword.get(opts, :on_ready), do: ready.()
  end

  # A setup step that fails stays `:turn_error` (the detail the gate log and
  # stop reason always named), carrying which step failed and its own reason.
  defp gate_attestation(state, probe_cwd, probe_model) do
    request = fn method, params ->
      Conn.request(state.conn, method, params, timeout: :infinity, diagnostic: true)
    end

    with {:ok, result} <-
           gate_step("session/new", request.("session/new", %{cwd: probe_cwd, mcpServers: []})),
         sid = result["sessionId"],
         :ok <-
           gate_step(
             "guidance",
             project_guidance(state, sid, "Tightbeam adapter wiring-check session")
           ),
         {:ok, _applied_model} <-
           gate_step(
             "model",
             if(is_nil(probe_model),
               do: {:ok, :unknown},
               else:
                 case apply_model_to_session(state, sid, probe_model, request) do
                   {:ok, actual, _reported} -> {:ok, actual}
                   error -> error
                 end
             )
           ),
         {:ok, _} <- gate_step("session/set_mode", gate_mode(state, sid, request)) do
      case gate_prompt(state, sid) do
        {:ok, output} ->
          case verify_guidance_hook(state, sid) do
            :ok -> {:ok, output}
            {:error, reason} -> {:error, reason, output, []}
          end

        other ->
          other
      end
    else
      {:error, {:gate_step, step, error}} ->
        {:error, gate_failure(error, step: step), "", []}
    end
  end

  defp gate_mode(%{preserve_native_policy: true}, _sid, _request), do: {:ok, nil}

  defp gate_mode(state, sid, request) do
    request.("session/set_mode", %{sessionId: sid, modeId: state.preset.permission_mode})
  end

  defp gate_step(step, {:error, error}), do: {:error, {:gate_step, step, error}}
  defp gate_step(_step, result), do: result

  defp gate_failure(error, facts),
    do:
      ErrorDiagnostic.diagnosed(
        :turn_error,
        ErrorDiagnostic.new(
          "setup_failed",
          [operation: "wiring_check", cause: ErrorDiagnostic.with_facts(error, [])] ++ facts
        )
      )

  defp gate_detail(detail) do
    case ErrorDiagnostic.classified(detail) do
      {:account_limit, _error} -> "account_limit"
      detail -> detail
    end
  end

  defp gate_diagnostic(detail) do
    case ErrorDiagnostic.of(detail) do
      nil -> ""
      node -> " diagnostic=" <> JSON.encode!(node)
    end
  end

  defp project_guidance(%{on_guidance: nil}, _sid, _guidance), do: :ok
  defp project_guidance(state, sid, guidance), do: state.on_guidance.(sid, guidance)

  defp verify_guidance_hook(%{on_guidance_verified: nil}, _sid), do: :ok
  defp verify_guidance_hook(state, sid), do: state.on_guidance_verified.(sid)

  defp gate_prompt(%{conn: conn, harness: harness}, sid) do
    parent = self()

    Task.start(fn ->
      result =
        Conn.request(
          conn,
          "session/prompt",
          %{sessionId: sid, prompt: [%{type: "text", text: @gate_prompt}]},
          timeout: :infinity,
          diagnostic: true
        )

      send(parent, {:gate_attestation_prompt_done, sid, result})
    end)

    gate_prompt_wait(harness, sid, {[], []})
  end

  defp gate_prompt_wait(harness, sid, {output, raw_updates}) do
    receive do
      {:acp_notification, "session/update", %{"sessionId" => ^sid, "update" => update}} ->
        gate_prompt_wait(
          harness,
          sid,
          {
            gate_update_output(update) ++ output,
            [update | raw_updates] |> Enum.take(@gate_raw_update_limit)
          }
        )

      {:acp_notification, _method, _params} ->
        gate_prompt_wait(harness, sid, {output, raw_updates})

      {:gate_attestation_prompt_done, ^sid, result} ->
        collected = output |> Enum.reverse() |> Enum.join()

        case result do
          {:ok, _} ->
            if String.contains?(collected, @gate_marker),
              do: {:ok, collected},
              else: {:error, :no_marker, collected, raw_updates}

          {:error, error} ->
            {:error, gate_prompt_failure(harness, error), collected, raw_updates}
        end

      {:acp_exit, status} ->
        {:error, gate_failure({:closed, status}, step: "session/prompt"),
         output |> Enum.reverse() |> Enum.join(), raw_updates}
    end
  end

  # The check's prompt uses the account like any turn. Its adapter says whether
  # the provider refused it because the account is out of usage.
  defp gate_prompt_failure(harness, error) do
    reason = ErrorDiagnostic.classified(error)

    evidence =
      adapter_harness(harness).failure_evidence(reason, %{
        origin: :turn,
        stage: :prompt,
        model: nil,
        observed_at: System.system_time(:millisecond)
      })

    out_of_usage? =
      evidence[:class] == "rate-limit-dead" and
        (evidence[:authoritative?] == true or evidence[:account_quota?] == true)

    if out_of_usage?,
      do:
        ErrorDiagnostic.diagnosed(
          {:account_limit, reason},
          ErrorDiagnostic.with_facts(error, step: "session/prompt")
        ),
      else: gate_failure(error, step: "session/prompt")
  end

  defp gate_update_output(%{
         "sessionUpdate" => "agent_message_chunk",
         "content" => %{"text" => text}
       })
       when is_binary(text),
       do: [text]

  defp gate_update_output(%{"sessionUpdate" => kind, "content" => content})
       when kind in ["tool_call", "tool_call_update"],
       do: [JSON.encode!(content)]

  # pi-acp reports a completed bash tool call with no top-level "content" key;
  # its output (and the gate marker) live in _meta.terminal_output.data. Placed
  # after the "content" clause above so that clause's matched set is unchanged:
  # this only rescues content-less updates the fallback would otherwise drop.
  defp gate_update_output(%{
         "sessionUpdate" => kind,
         "_meta" => %{"terminal_output" => %{"data" => data}}
       })
       when kind in ["tool_call", "tool_call_update"] and is_binary(data),
       do: [data]

  defp gate_update_output(_update), do: []

  defp gate_raw_updates(raw_updates) do
    raw_updates
    |> Enum.reverse()
    |> JSON.encode!()
    |> String.slice(0, @gate_raw_log_limit)
  end

  # An offset that was never measured is no attempt boundary: any line in the
  # log may be a previous spawn's, so none is reported as this one's, and the
  # stat error says why.
  defp adapter_failure_reason(reason, stderr_path, offset, satellite_host \\ nil)

  defp adapter_failure_reason(reason, _stderr_path, {:unmeasured, errno}, _satellite_host),
    do: with_stderr_facts(reason, stderr_offset: "unmeasured", stderr_stat_error: errno)

  defp adapter_failure_reason(reason, stderr_path, offset, satellite_host) do
    case last_stderr_line(stderr_path, offset) do
      {:ok, nil} ->
        reason

      {:ok, line} ->
        case Tightbeam.Harness.Support.satellite_command_version_mismatch(
               line,
               satellite_host,
               "harness-exec"
             ) do
          nil ->
            {:adapter_fault, %{reason: reason, stderr: line}}

          {:satellite_command_version_mismatch, host, _command} = mismatch ->
            Tightbeam.SatelliteWriterLock.mark_unsupported(host)
            mismatch
        end

      {:error, errno} ->
        with_stderr_facts(reason, stderr_read_error: errno)
    end
  end

  defp with_stderr_facts(reason, facts),
    do: ErrorDiagnostic.diagnosed(reason, ErrorDiagnostic.with_facts(reason, facts))

  # An absent log is a measured boundary: the attempt's own `2>>` creates it,
  # so everything in it is this attempt's. Any other stat failure is not.
  defp stderr_size(stderr_path) do
    case File.stat(stderr_path) do
      {:ok, %{size: size}} -> size
      {:error, :enoent} -> 0
      {:error, errno} -> {:unmeasured, errno}
    end
  end

  # The 8KiB tail is a cap on how much of THIS attempt's stderr we read; the
  # attempt's start offset is the floor, so nothing from a prior spawn can be
  # reported as this failure's reason.
  defp last_stderr_line(stderr_path, offset) do
    case :file.open(String.to_charlist(stderr_path), [:read, :binary]) do
      {:ok, file} ->
        try do
          with {:ok, size} <- :file.position(file, :eof),
               true <- size > offset,
               {:ok, _position} <- :file.position(file, max(offset, size - 8_192)),
               {:ok, bytes} <- :file.read(file, 8_192) do
            {:ok, bytes |> String.split("\n", trim: true) |> List.last()}
          else
            false -> {:ok, nil}
            :eof -> {:ok, nil}
            {:error, errno} -> {:error, errno}
          end
        after
          :file.close(file)
        end

      {:error, :enoent} ->
        {:ok, nil}

      {:error, errno} ->
        {:error, errno}
    end
  end

  defp gate_log(opts, line) do
    path =
      case Keyword.fetch(opts, :gate_log_path) do
        {:ok, path} ->
          path

        :error ->
          case Keyword.fetch(opts, :stderr_path) do
            {:ok, path} when path != "/dev/null" -> path <> ".gate.log"
            _ -> nil
          end
      end

    if path, do: File.write!(path, line <> "\n", [:append])
  end
end
