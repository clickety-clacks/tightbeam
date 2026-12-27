defmodule Tightbeam.ClientE2E.LegGateway do
  require Logger

  @moduledoc """
  Provisions, boots and tears down the run-local gateway ONE LEG uses.

  A leg gets its own org, not a shared one. The reason is the client, not
  tidiness (client-e2e-v1 r2 F1): the app persists its device identity in the
  Keychain, so a reused org takes the known-device path instead of J0's
  first-user bootstrap, and every prior leg's rows are still in the catalog.
  Leg isolation therefore means a fresh `base_dir` provisioned AND torn down
  per leg — a fresh state.db over a copy of the org's credential material,
  which is exactly SMOKE.md's manual recipe for smoke orgs.

  What is copied from the template org and why (SMOKE.md §Fresh-org
  provisioning — every one of these was rediscovered the hard way):

  - `adapters/` — the pinned ACP adapter install (`node_modules/` and its
    `.bin/` links). A leg without it boots with ZERO adapters: its own boot
    summary says NOT READY, every adapter spawn faults while npm spends
    minutes installing, and the run is poisoned before turn 1 (#102). The
    copy is same-host by construction — the leg gateway runs on the machine
    the template lives on — so native deps and the relative `.bin` symlinks
    are valid as-is.
  - `homes/` — authoritative harness homes and their same-home metadata.
    Legacy `auth/` is never copied. Provisioning is not permission to run a
    second Codex refresher; source quiescence remains a caller obligation.
    The codex model catalog no
    longer lives here: it is one HTTPS call the host makes with its own
    grant, so nothing has to be seeded for a spawn to find a model.
  - `identity/` — archetypes, guidance and rails, WITH its git repo: the
    identity seam refuses to work from a dirty tree, so the copy keeps
    `.git` and commits nothing.
  - bin/tightbeam — the candidate CLI, built from the same clean checkout as
    the gateway before provisioning. Catalog preflight resolves this binary
    through the leg's base directory, so a template binary could test a
    different build.

  What is NOT copied: `state.db`, `gateway.json`, logs, `work/`. Those are the
  org's history, and history is the thing a fresh leg must not have.

  Teardown is existing operations only (r1 F8): SIGTERM the captured pid, wait
  for exit, remove the run-local directory.
  """

  @type t :: %__MODULE__{
          base_dir: String.t(),
          port: :inet.port_number(),
          os_pid: pos_integer() | nil,
          os_command: String.t() | nil,
          port_ref: port() | nil,
          log_path: String.t()
        }

  defstruct [
    :base_dir,
    :port,
    :os_pid,
    :os_command,
    :port_ref,
    :log_path,
    boot_opts: []
  ]

  @copied ~w(adapters homes identity)

  @doc """
  Copies a provisioned template org into `base_dir` (which must not exist).

  Raises when template credentials or the candidate CLI are missing —
  failing at provisioning with a legible message beats failing three journeys
  later as `model_unavailable`.
  """
  @spec provision!(String.t(), String.t(), String.t()) :: String.t()
  def provision!(template_dir, base_dir, cli_path) do
    if File.exists?(base_dir) do
      raise "client-e2e leg base_dir already exists: #{base_dir} (each leg provisions a fresh one)"
    end

    unless File.dir?(template_dir) do
      raise "no template org at #{template_dir}"
    end

    unless File.regular?(cli_path) do
      raise "no candidate CLI at #{cli_path}"
    end

    File.mkdir_p!(base_dir)

    for dir <- @copied, File.dir?(Path.join(template_dir, dir)) do
      File.cp_r!(Path.join(template_dir, dir), Path.join(base_dir, dir))
    end

    # The catalog preflight executes this binary from the fresh base. Always
    # copy it from the current candidate build; never inherit a template's CLI.
    bin_dir = Path.join(base_dir, "bin")
    File.mkdir_p!(bin_dir)
    leg_cli = Path.join(bin_dir, "tightbeam")
    File.cp!(cli_path, leg_cli)
    File.chmod!(leg_cli, 0o755)

    base_dir
  end

  @doc """
  Boots a gateway on `base_dir` and returns once `GET /version` answers.

  The command is `exec`ed through `sh` so the captured OS pid is the BEAM
  itself and not a wrapper — a teardown that signals a wrapper leaves the
  gateway holding the port, and the next leg fails to bind for reasons that
  look nothing like the cause.
  """
  @spec boot(String.t(), :inet.port_number(), keyword()) ::
          {:ok, t()} | {:error, term(), t()}
  def boot(base_dir, port, opts \\ []) do
    log_path = Path.join(base_dir, "gateway.log")
    repo_root = Keyword.get(opts, :repo_root, File.cwd!())

    package_dir = opts |> Keyword.fetch!(:package_dir) |> Path.expand()
    launcher = Path.join(package_dir, "bin/tightbeam-gateway")
    unless File.regular?(launcher), do: raise("no packaged gateway launcher at #{launcher}")
    opts = Keyword.put(opts, :package_dir, package_dir)

    explicit_env =
      [
        {~c"RELEASE_NODE", false},
        {~c"TIGHTBEAM_NODE", false},
        # A leg is a real child BEAM, but it does not need the host's full
        # scheduler count. Two parallel fixtures plus a restart can otherwise
        # ask a busy test host for hundreds of scheduler and dirty-scheduler
        # threads, making the replacement BEAM fail before /version binds.
        # Bound only this test child; its gateway, sockets, persisted database,
        # process death, and reconnect path remain real.
        {~c"ERL_FLAGS", ~c"+S 4:4 +SDcpu 2 +SDio 2"},
        {~c"TIGHTBEAM_BASE_DIR", to_charlist(base_dir)},
        # No leg asks the real release feed about updates. A test that needs a feed
        # passes its own stub's address in `:env`.
        {~c"TIGHTBEAM_UPDATE_FEED_URL", ~c"http://127.0.0.1:9/"},
        {~c"TIGHTBEAM_PORT", to_charlist(Integer.to_string(port))}
      ] ++ extra_env(opts)

    # The leg is its own scratch org: no Tightbeam or release variable from the
    # caller's environment (another install's advertised url, archive dir or
    # release root) reaches it, the same hygiene scripts/e2e.sh applies.
    explicit_names = MapSet.new(explicit_env, &elem(&1, 0))

    inherited_unset =
      for {name, _} <- System.get_env(),
          String.starts_with?(name, ["TIGHTBEAM_", "RELEASE_"]),
          not MapSet.member?(explicit_names, to_charlist(name)),
          do: {to_charlist(name), false}

    env = inherited_unset ++ explicit_env

    # `:wrap` is an argv prefix the launcher runs under (for example a
    # network sandbox); without it the launcher is exec'd directly.
    command = "log=$1; shift; exec \"$@\" >> \"$log\" 2>&1"
    wrap = Keyword.get(opts, :wrap, [])

    port_ref =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        args: ["-c", command, "packaged-leg", Path.expand(log_path)] ++ wrap ++ [launcher],
        cd: repo_root,
        env: env
      ])

    os_pid = port_ref |> Port.info(:os_pid) |> elem(1)

    gateway = %__MODULE__{
      base_dir: base_dir,
      port: port,
      os_pid: os_pid,
      # The command line is the pid's IDENTITY. A pid is a reusable integer: on a
      # busy box the process behind one can be replaced by somebody else's
      # between capture and signal, and a driver that signals a raw pid set can
      # then kill another lane's work. Nothing here is signalled unless its
      # command line still matches what was captured.
      os_command: process_command(os_pid),
      port_ref: port_ref,
      log_path: log_path,
      boot_opts: opts
    }

    case await_ready(gateway, Keyword.get(opts, :boot_timeout_ms, 60_000)) do
      :ok ->
        # Re-read the identity NOW, not at spawn: the packaged launcher is an
        # EXEC CHAIN (sh → release launcher → beam.smp) that rewrites this pid's
        # argv while it boots. An identity captured at spawn never matches the
        # booted process again, so every ours?-gated signal silently skips and
        # the gateway survives its own teardown/restart (found by the codex J7
        # leg: :port_still_answering with the BEAM orphaned to launchd).
        {:ok,
         %{
           gateway
           | os_command: process_command(gateway.os_pid)
         }}

      {:error, reason} ->
        # The half-booted gateway is returned WITH the error so the caller's
        # teardown owns it. Tearing it down here and raising loses the handle,
        # which is how a process ends up alive on a port nobody remembers.
        {:error, reason, gateway}
    end
  end

  @doc """
  `boot/3` or raise. Callers that cannot tear down a half-booted gateway
  themselves should prefer `boot/3` — this exists for scripts that already run
  their teardown from an `after` block covering the boot call.
  """
  @spec boot!(String.t(), :inet.port_number(), keyword()) :: t()
  def boot!(base_dir, port, opts \\ []) do
    case boot(base_dir, port, opts) do
      {:ok, gateway} ->
        gateway

      {:error, reason, gateway} ->
        teardown(gateway, remove: false)
        raise "gateway did not come up on port #{port} (#{reason}); log: #{gateway.log_path}"
    end
  end

  @doc """
  The readiness GATE the driver runs between boot and the first journey step.

  `/version` answering proves the wire is up; it does not prove a turn can
  run. Boot's own closing statement (`Tightbeam.Readiness`) already says
  whether this leg's {host, harness} can run a turn and, when it cannot,
  names the gap and the remedy — and the driver used to ignore it, walking
  journeys into a run whose turn 1 had already failed (#102). This reads that
  verdict back out of the gateway's own log:

  - verdict READY naming "harness on host" → `:ok`;
  - verdict present but the leg is not runnable → `{:error, {:not_ready,
    text}}`, where `text` QUOTES the gateway's own gap and remedy lines. The
    summary is emitted once per boot, so a not-ready verdict cannot flip;
    waiting on it would only bury the remedy under a timeout — and a wait
    that outlasts a genuine boot failure is worse than the failure;
  - no verdict within the bound → `{:error, {:no_verdict, text}}`.

  The wait is therefore only for the verdict to APPEAR: it lands
  asynchronously, after the catalog refresh settles. While waiting, progress
  output names what is being waited on — an ACP adapter install in flight
  (`Tightbeam.Spinup`'s start/done log lines) is the known case an operator
  needs to tell apart from a hang.
  """
  @spec await_runnable(t(), String.t(), String.t(), keyword()) ::
          :ok | {:error, {:not_ready | :no_verdict, String.t()}}
  def await_runnable(%__MODULE__{} = gateway, harness, host_name, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 60_000)
    poll_ms = Keyword.get(opts, :poll_ms, 500)
    progress = Keyword.get(opts, :progress, &IO.puts/1)
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    poll_verdict(gateway, "#{harness} on #{host_name}", deadline, poll_ms, progress, nil)
  end

  @doc """
  The same verdict from summary lines the caller already holds, such as the
  `lines` of `GET /api/setup-readiness`: the gateway's readiness now, where
  its log only has the readiness it found at boot.
  """
  @spec leg_verdict([String.t()], String.t(), String.t()) ::
          :ok | {:error, {:not_ready | :no_verdict, String.t()}}
  def leg_verdict(lines, harness, host_name) do
    case verdict(lines, "#{harness} on #{host_name}") do
      :runnable -> :ok
      {:not_runnable, quoted} -> {:error, {:not_ready, quoted}}
      :no_verdict -> {:error, {:no_verdict, Enum.join(lines, "\n")}}
    end
  end

  defp poll_verdict(gateway, leg_name, deadline, poll_ms, progress, last_progress_at) do
    {lines, read_error} = log_lines(gateway.log_path)

    case verdict(lines, leg_name) do
      :runnable ->
        :ok

      {:not_runnable, quoted} ->
        {:error, {:not_ready, quoted}}

      :no_verdict ->
        now = System.monotonic_time(:millisecond)

        if now >= deadline do
          {:error, {:no_verdict, no_verdict_text(gateway.log_path, read_error, lines)}}
        else
          last_progress_at =
            if is_nil(last_progress_at) or now - last_progress_at >= 5_000 do
              progress.("  waiting on the gateway's boot readiness verdict#{waiting_hint(lines)}")
              now
            else
              last_progress_at
            end

          Process.sleep(poll_ms)
          poll_verdict(gateway, leg_name, deadline, poll_ms, progress, last_progress_at)
        end
    end
  end

  # The known slow case, named while it is happening: Spinup logs a start line
  # before `npm install` and a complete/failed line after, so an open start line
  # means the silence is an install, not a hang. Drift here only degrades a
  # progress hint — the verdict itself never depends on these lines.
  defp waiting_hint(lines) do
    starts = Enum.count(lines, &String.contains?(&1, "installing ACP adapters into"))
    closers = Enum.count(lines, &String.contains?(&1, "ACP adapter install into"))

    if starts > closers, do: " (ACP adapters installing — npm can take minutes)", else: ""
  end

  # Strip the Logger console prefix ("12:34:56.789 [info] ") so the summary
  # lines compare against what Tightbeam.Readiness.render/2 actually produced,
  # indentation intact. The console writes a blank line after every entry; left
  # in, it would end a gap's row before its reason.
  # A read failure is kept beside the (empty) lines: a log that could not be
  # read must not be reported as a gateway that never published its verdict.
  defp log_lines(path) do
    case File.read(path) do
      {:ok, content} ->
        lines =
          content
          |> String.split("\n")
          |> Enum.map(&String.replace(&1, ~r/^\d{2}:\d{2}:\d{2}\.\d+ (?:[^\[]*)?\[[a-z]+\] /, ""))
          |> Enum.reject(&(String.trim(&1) == ""))

        {lines, nil}

      {:error, reason} ->
        {[], reason}
    end
  end

  defp no_verdict_text(path, nil, lines) do
    "the gateway never published its boot readiness verdict (READY/NOT READY) " <>
      "in #{path}" <> waiting_hint(lines)
  end

  defp no_verdict_text(path, :enoent, _lines) do
    "the gateway never published its boot readiness verdict (READY/NOT READY): " <>
      "its log #{path} was never created"
  end

  defp no_verdict_text(path, reason, _lines) do
    "the gateway's boot readiness verdict could not be read: " <>
      "#{path}: #{:file.format_error(reason)}"
  end

  defp verdict(lines, leg_name) do
    case last_verdict_index(lines) do
      nil ->
        :no_verdict

      index ->
        if leg_name in ready_names(Enum.at(lines, index)) do
          :runnable
        else
          {:not_runnable, quoted_block(lines, index, leg_name)}
        end
    end
  end

  defp last_verdict_index(lines) do
    lines
    |> Enum.with_index()
    |> Enum.reduce(nil, fn {line, index}, acc ->
      if String.starts_with?(line, "READY: ") or String.starts_with?(line, "NOT READY: "),
        do: index,
        else: acc
    end)
  end

  # The names in "READY: claude on host1, codex on host2 can run turns." —
  # the renderer's one READY shape, pinned exactly by the readiness suite.
  defp ready_names(line) do
    case Regex.run(~r/^READY: (.+) can run turns\.$/, line) do
      [_, names] -> String.split(names, ", ")
      nil -> []
    end
  end

  # Quote the gateway's own words: the verdict line, this leg's gap/remedy row
  # when the summary rendered one, and the doctor pointer. When the leg's row
  # is not found (the summary explains the whole org, not this leg), quote the
  # summary block wholesale — legibility beats brevity in a refusal.
  defp quoted_block(lines, verdict_index, leg_name) do
    rest = Enum.drop(lines, verdict_index)

    row =
      case Enum.find_index(rest, &(String.trim_trailing(&1) == "  " <> leg_name <> ":")) do
        nil ->
          []

        row_index ->
          [header | tail] = Enum.drop(rest, row_index)
          [header | Enum.take_while(tail, &String.starts_with?(&1, "    "))]
      end

    quoted =
      case row do
        [] -> summary_block(rest)
        row -> [hd(rest) | row] ++ diagnose_line(rest)
      end

    Enum.join(quoted, "\n")
  end

  defp diagnose_line(rest) do
    rest |> Enum.filter(&String.starts_with?(&1, "Diagnose further with:")) |> Enum.take(1)
  end

  defp summary_block(rest) do
    case Enum.find_index(rest, &String.starts_with?(&1, "Diagnose further with:")) do
      # No terminator to cut at; a bounded raw quote keeps the refusal legible
      # without replaying the whole log.
      nil -> Enum.take(rest, 20)
      index -> Enum.take(rest, index + 1)
    end
  end

  @doc """
  Restarts the gateway in place: SIGTERM the captured pid, wait for the process
  to exit AND for the health endpoint to go unreachable, then boot again on the
  SAME port and base_dir and confirm a NEW pid.

  J7's proof is executable precisely because each of those is checked (spec
  r1 F4). Killing a wrapper, or dropping a socket, or restarting on a fresh
  base_dir would all "pass" a weaker check while proving nothing about deploy
  semantics — so the old pid must be gone, the port must actually stop
  answering, and the new pid must differ.
  """
  @spec restart(t(), keyword()) :: {:ok, t()} | {:error, term()}
  def restart(%__MODULE__{} = gateway, opts \\ []) do
    old_pid = gateway.os_pid

    with :ok <- signal_exit(gateway, Keyword.get(opts, :exit_timeout_ms, 60_000)),
         :ok <- await_unreachable(gateway, Keyword.get(opts, :unreachable_timeout_ms, 30_000)) do
      if gateway.port_ref && Port.info(gateway.port_ref), do: Port.close(gateway.port_ref)

      case boot(gateway.base_dir, gateway.port, Keyword.merge(gateway.boot_opts, opts)) do
        {:ok, restarted} ->
          if restarted.os_pid == old_pid do
            {:error, {:same_pid, old_pid}}
          else
            {:ok, restarted}
          end

        {:error, reason, restarted} ->
          # Keep the half-booted process identity with the error. Callers own
          # teardown even when readiness fails; returning only its log path can
          # leave a gateway alive while cleanup removes its state directory.
          {:error, {:restart_boot_failed, reason, restarted}}
      end
    end
  end

  defp remove_base_dir(base_dir, attempts_left \\ 5) do
    case File.rm_rf(base_dir) do
      {:ok, _removed} ->
        :ok

      {:error, reason, path} when attempts_left > 1 ->
        _ = reason
        _ = path
        Process.sleep(500)
        remove_base_dir(base_dir, attempts_left - 1)

      {:error, reason, path} ->
        {:error, :not_removed, path, reason}
    end
  end

  defp signal_exit(gateway, timeout_ms) do
    # The tracked pid is the launcher; the BEAM that OWNS THE PORT is its child
    # and does not die with a TERM to the parent. Capture the tree BEFORE
    # signalling (children reparent once the parent is gone) and reap it too,
    # or the port keeps answering and a restart looks like :port_still_answering
    # (found by the codex J7 leg re-run after task #20).
    descendants = if ours?(gateway), do: capture_tree(gateway.os_pid), else: []

    if ours?(gateway) do
      signal(Integer.to_string(gateway.os_pid), gateway.os_command, "-TERM")
    end

    result =
      case await_exit(gateway, timeout_ms) do
        :ok -> :ok
        {:error, :still_running} -> {:error, {:still_running, gateway.os_pid}}
      end

    _ = reap_descendants(descendants, 15_000)
    result
  end

  @doc """
  Whether this gateway's pid still holds the process we booted.

  False when it has exited (the pid is free, or worse, reused). Every signal in
  this module is gated on it.
  """
  @spec ours?(t()) :: boolean()
  def ours?(%__MODULE__{os_pid: nil}), do: false
  def ours?(%__MODULE__{os_command: nil}), do: false
  def ours?(%__MODULE__{os_pid: pid, os_command: command}), do: process_command(pid) == command

  defp await_unreachable(gateway, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_unreachable(gateway, deadline)
  end

  defp poll_unreachable(gateway, deadline) do
    cond do
      not ready?(gateway) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :port_still_answering}

      true ->
        Process.sleep(250)
        poll_unreachable(gateway, deadline)
    end
  end

  @doc "True once `GET /version` answers with protocolVersion 1."
  @spec ready?(t()) :: boolean()
  def ready?(%__MODULE__{port: port}) do
    _ = Application.ensure_all_started(:inets)
    url = ~c"http://127.0.0.1:#{port}/version"

    case :httpc.request(:get, {url, []}, [{:timeout, 2_000}], body_format: :binary) do
      {:ok, {{_v, 200, _r}, _h, body}} ->
        match?({:ok, %{"protocolVersion" => 1}}, JSON.decode(body))

      _ ->
        false
    end
  end

  @doc """
  SIGTERMs the gateway, waits for exit, and removes the run-local base
  directory — but ONLY once the process is confirmed gone.

  Returns `:ok`, or `{:error, :still_running, pid}` when the process outlived
  the SIGTERM window, or `{:error, :not_removed, path, reason}` when the tree
  could not be removed. In BOTH failure cases the directory is KEPT and the
  caller is expected to report it. A gateway still holding its port while its
  state directory is deleted underneath it is worse than a leftover directory,
  and it makes the next leg's bind failure unexplainable.

  Removal retries: the gateway's adapter SUBPROCESSES outlive its SIGTERM by a
  moment and keep writing into the projected homes, so a single `rm_rf` races
  them and fails with EEXIST on a tree that is still changing. Cleanup that
  fails is reported, never raised — a lost cleanup must not cost the run its
  remaining legs, which is exactly what happened when this raised.
  """
  @spec teardown(t(), keyword()) ::
          :ok
          | {:error, :still_running, pos_integer()}
          | {:error, :not_removed, String.t(), term()}
  def teardown(%__MODULE__{} = gateway, opts \\ []) do
    # BEFORE the kill: the adapters are only findable while the gateway is still
    # their parent.
    descendants = if ours?(gateway), do: capture_tree(gateway.os_pid), else: []

    exit_result =
      cond do
        is_nil(gateway.os_pid) ->
          :ok

        # The pid no longer holds the process we booted: it exited and the
        # number was recycled. Signalling now would hit a stranger.
        not ours?(gateway) ->
          :ok

        true ->
          signal(Integer.to_string(gateway.os_pid), gateway.os_command, "-TERM")
          await_exit(gateway, Keyword.get(opts, :exit_timeout_ms, 30_000))
      end

    if gateway.port_ref && Port.info(gateway.port_ref), do: Port.close(gateway.port_ref)

    reap_descendants(descendants, Keyword.get(opts, :reap_timeout_ms, 5_000))

    remove? = Keyword.get(opts, :remove, true) and run_local?(gateway.base_dir)

    # RETURN this. An earlier version computed the same result and then fell
    # through to a bare `:ok`, so the survivor and removal warnings could never
    # fire and the whole point of reporting a failed teardown was inert.
    case {exit_result, remove?} do
      {:ok, true} -> remove_base_dir(gateway.base_dir)
      {:ok, false} -> :ok
      {{:error, :still_running}, _} -> {:error, :still_running, gateway.os_pid}
    end
  end

  @doc """
  Every descendant of `pid`, deepest last, via `pgrep -P`.

  Capture this BEFORE signalling the gateway: once it dies its children are
  reparented to launchd and the tree that named them is gone.
  """
  @spec descendant_pids(pos_integer() | String.t()) :: [String.t()]
  def descendant_pids(pid) do
    children =
      case System.cmd("pgrep", ["-P", to_string(pid)], stderr_to_stdout: true) do
        {out, 0} ->
          out |> String.split("\n", trim: true) |> Enum.filter(&Regex.match?(~r/^\d+$/, &1))

        _ ->
          []
      end

    children ++ Enum.flat_map(children, &descendant_pids/1)
  end

  @doc """
  Captures the descendant tree as `{pid, command}` pairs, so each pid's identity
  can be re-checked at the moment it is signalled.
  """
  @spec capture_tree(pos_integer() | String.t()) :: [{String.t(), String.t() | nil}]
  def capture_tree(pid), do: Enum.map(descendant_pids(pid), &{&1, process_command(&1)})

  @doc """
  The command line of a pid right now, or nil if it is gone. This is how a pid's
  identity is established before anything is signalled.
  """
  @spec process_command(pos_integer() | String.t()) :: String.t() | nil
  def process_command(pid) do
    case System.cmd("ps", ["-ww", "-o", "command=", "-p", to_string(pid)], stderr_to_stdout: true) do
      {out, 0} ->
        case String.trim(out) do
          "" -> nil
          command -> command
        end

      _ ->
        nil
    end
  end

  @doc """
  SIGTERMs the given pids, then KILLs whatever is still alive.

  These are the gateway's harness ADAPTERS. SIGTERM to the gateway does not take
  them with it: they outlive it holding the leg's projected homes open, which
  defeats directory removal and leaves harness processes running against an org
  that is supposed to be gone. Eight orphans accumulated across one afternoon of
  runs before this existed.

  Identified by process TREE rather than by environment: `ps -E` cannot read the
  environment of a BEAM-spawned process on macOS, so an env match found nothing
  and cheerfully reported success.
  """
  @spec reap_descendants([{String.t(), String.t() | nil}] | [String.t()], non_neg_integer()) ::
          :ok
  def reap_descendants([], _timeout_ms), do: :ok

  def reap_descendants(captured, timeout_ms) do
    captured = Enum.map(captured, &normalize_capture/1)
    for {pid, command} <- captured, do: signal(pid, command, "-TERM")
    await_reaped(captured, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp normalize_capture({pid, command}), do: {to_string(pid), command}
  defp normalize_capture(pid), do: {to_string(pid), process_command(pid)}

  # Signal ONLY if the pid still holds the process we captured. A pid whose
  # command line changed has been recycled and belongs to somebody else now;
  # signalling it is how a cleanup routine kills another lane's work.
  defp signal(pid, expected_command, flag) do
    cond do
      is_nil(expected_command) ->
        Logger.warning("leg teardown: pid #{pid} has no captured command — NOT signalling")
        :skipped

      process_command(pid) != expected_command ->
        Logger.warning(
          "leg teardown: pid #{pid} recycled — captured #{inspect(expected_command)}, " <>
            "now #{inspect(process_command(pid))} — NOT signalling"
        )

        :skipped

      true ->
        System.cmd("kill", [flag, pid], stderr_to_stdout: true)
        :signalled
    end
  end

  defp await_reaped(captured, deadline) do
    remaining = Enum.filter(captured, fn {pid, command} -> still_ours?(pid, command) end)

    cond do
      remaining == [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        # A harness adapter that ignores SIGTERM still must not outlive the org
        # it was serving — but only if it is still the process we captured.
        for {pid, command} <- remaining, do: signal(pid, command, "-KILL")
        :ok

      true ->
        Process.sleep(250)
        await_reaped(captured, deadline)
    end
  end

  defp still_ours?(pid, command),
    do: not is_nil(command) and process_command(pid) == command

  # A guard against the one mistake that is not recoverable: removing a real
  # org.  # A guard against the one mistake that is not recoverable: removing a real
  # org. The driver only ever deletes directories it provisioned, which are
  # named for this driver.
  defp run_local?(base_dir), do: String.contains?(Path.basename(base_dir), "client-e2e")

  defp await_ready(gateway, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_ready(gateway, deadline)
  end

  defp poll_ready(gateway, deadline) do
    cond do
      ready?(gateway) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :timeout}

      true ->
        Process.sleep(500)
        poll_ready(gateway, deadline)
    end
  end

  defp await_exit(gateway, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_exit(gateway, deadline)
  end

  defp poll_exit(gateway, deadline) do
    # "Gone" means the pid no longer holds OUR process — not merely that some
    # process answers to the number.
    alive? = ours?(gateway)

    cond do
      not alive? ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :still_running}

      true ->
        Process.sleep(250)
        poll_exit(gateway, deadline)
    end
  end

  defp extra_env(opts) do
    for {key, value} <- Keyword.get(opts, :env, []),
        do: {to_charlist(key), to_charlist(value)}
  end
end
