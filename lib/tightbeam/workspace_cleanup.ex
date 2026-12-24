defmodule Tightbeam.WorkspaceCleanup do
  @moduledoc false
  use GenServer
  require Logger

  alias Tightbeam.{ArtifactOrigins, DB, ErrorDiagnostic, EventLog}
  alias Tightbeam.DB.Txn

  @ssh_opts [
    "-o",
    "BatchMode=yes",
    "-o",
    "ConnectTimeout=5",
    "-o",
    "ServerAliveInterval=5",
    "-o",
    "ServerAliveCountMax=2"
  ]
  @default_runner_timeout_ms 900_000
  @default_stuck_attempts 3
  # How many artifacts one cleanup database call reads or moves. Each call is
  # short whatever the session holds, so the single database owner is never
  # held for a time that grows with the session.
  @default_batch_size 200
  @external_resource Path.join(__DIR__, "workspace_inventory.py")
  @inventory_script File.read!(@external_resource)
  @archive_limits %{
    workspace_archive_max_entries: 5_000,
    workspace_archive_max_bytes: 200 * 1024 * 1024,
    workspace_archive_reserve_bytes: 50 * 1024 * 1024 * 1024,
    workspace_archive_reserve_percent: 5
  }

  # A cleanup released to an operator outside Tightbeam (`release/5`) is no
  # longer Tightbeam's work: no pass, history move, archive relocation or
  # retry touches it again. Its report carries `released` (who, when, why).
  @not_released "instr(COALESCE(report,''),'\"released\":{')=0"
  # Marks for the processes working on a session's cleanup now: a pass, a
  # history move or an archive move, and each command one of them starts. A
  # release waits while any is held. Each process holds its own mark, so two
  # never collide; the registry outlives this worker, and a mark goes with the
  # process that holds it.
  @marks Tightbeam.LaneRegistry

  @report_of "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1"

  @local_archived_home """
  state='archived' AND (originHost=?2 OR originHost IS NULL)
    AND (home=?1 OR substr(home,1,length(?1)+1)=?1 || '/')
  """

  # The next cleanup due. A stuck row holding work is taken again until its
  # workspace has been archived whole (rows held before archiving existed); a
  # finished or archived-while-held row whose harness history has not moved
  # yet gets a history pass. A released row is never due. The query is one
  # literal, with @not_released written out, because the lifecycle index tests
  # read it from the source and explain it as it stands.
  @due_cleanup """
  SELECT sessionKey,nextAt,kind FROM (
    SELECT * FROM (
      SELECT sessionKey,nextAt,
             CASE WHEN reason LIKE 'stuck:%'
                       AND instr(COALESCE(report,''),'"held_archive":true')>0
                  THEN 'history' ELSE 'cleanup' END AS kind
      FROM retired_workspace_cleanup
      WHERE completed=0
        AND (COALESCE(reason,'') NOT LIKE 'stuck:%'
             OR (reason LIKE '%uncaptured_work%'
                 AND instr(COALESCE(report,''),'"held_archive":true')=0)
             OR (reason LIKE 'stuck:%'
                 AND instr(COALESCE(report,''),'"held_archive":true')>0
                 AND instr(COALESCE(report,''),'"harness_history_moved":true')=0))
      ORDER BY nextAt,sessionKey LIMIT 1)
    UNION ALL
    SELECT * FROM (
      SELECT sessionKey,nextAt,'history' AS kind
      FROM retired_workspace_cleanup
      WHERE completed=1 AND instr(COALESCE(report,''),'"harness_history_moved":true')=0
        AND instr(COALESCE(report,''),'"released":{')=0
      ORDER BY nextAt,sessionKey LIMIT 1))
  ORDER BY nextAt,sessionKey LIMIT 1
  """

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def kick do
    if pid = Process.whereis(__MODULE__), do: send(pid, :drain)
    :ok
  end

  def init(opts) do
    config = Keyword.fetch!(opts, :config)
    timer = Process.send_after(self(), :drain, 30_000)

    {:ok,
     %{
       config: config,
       db: Map.get(config, :db, DB),
       timer: timer,
       relocation_failures: %{},
       relocation_backoff: 1_000,
       relocation_next_at: nil
     }}
  end

  def handle_info(:drain, state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    delay =
      try do
        now = System.system_time(:millisecond)

        {:ok, rows} = DB.query(state.db, @due_cleanup)

        case rows do
          [[key, at, "history"]] when at <= now ->
            process_history(state.config, state.db, key)
            1_000

          [[key, at, _]] when at <= now ->
            process_session(state.config, state.db, key)
            1_000

          [[_, at, _]] ->
            max(at - now, 1_000)

          [] ->
            nil
        end
      rescue
        error ->
          Logger.warning("workspace cleanup drain deferred (#{cleanup_error_class(error)})")
          60_000
      catch
        kind, error ->
          Logger.warning("workspace cleanup deferred: #{kind}: #{inspect(error)}")
          60_000
      end

    now = System.monotonic_time(:millisecond)

    {relocation_delay, relocation_failures, backoff} =
      if state.relocation_next_at && state.relocation_next_at > now do
        {state.relocation_next_at - now, state.relocation_failures, state.relocation_backoff}
      else
        relocate_archive(
          state.config,
          state.db,
          state.relocation_failures,
          state.relocation_backoff
        )
      end

    next_at =
      cond do
        state.relocation_next_at && state.relocation_next_at > now ->
          state.relocation_next_at

        relocation_delay && backoff > 1_000 ->
          System.monotonic_time(:millisecond) + relocation_delay

        true ->
          nil
      end

    delay = if relocation_delay, do: min(delay || relocation_delay, relocation_delay), else: delay
    timer = if delay, do: Process.send_after(self(), :drain, delay)

    {:noreply,
     %{
       state
       | timer: timer,
         relocation_failures: relocation_failures,
         relocation_backoff: backoff,
         relocation_next_at: next_at
     }}
  end

  def archive_root(%{ssh: nil} = host),
    do: Application.get_env(:tightbeam, :archive_dir) || Path.join(host.base_dir, "archive")

  def archive_root(host), do: Path.join(host.base_dir, "archive")

  defp relocate_archive(config, db, failures, backoff) do
    source = Path.expand(Path.join(config.base_dir, "archive"))
    destination = Path.expand(archive_root(%{ssh: nil, base_dir: config.base_dir}))

    if source != destination do
      if relative_inside(destination, source) != nil or
           relative_inside(source, destination) != nil,
         do: raise(ArgumentError, "archive relocation directories overlap")

      # Old database prefixes also recover a move that finished before its transaction.
      {:ok, rows} =
        DB.query(
          db,
          """
          SELECT home FROM artifacts WHERE #{@local_archived_home} AND home<>?1
          UNION
          SELECT archivePath FROM retired_workspace_cleanup
          WHERE substr(archivePath,1,length(?1)+1)=?1 || '/' AND #{@not_released}
            AND sessionKey IN (SELECT sessionKey FROM sessions WHERE host=?2)
          """,
          [source, Tightbeam.Placement.local_host_name()]
        )

      recorded =
        Enum.map(rows, fn [path] -> path |> Path.relative_to(source) |> Path.split() |> hd() end)

      released = released_entries(db, source)

      entries =
        case File.ls(source) do
          {:ok, entries} ->
            entries

          {:error, :enoent} ->
            []

          {:error, reason} ->
            raise File.Error, reason: reason, action: "list archive", path: source
        end

      entries = Enum.sort(Enum.uniq(entries ++ recorded) -- released)
      failures = Map.take(failures, entries)
      now = System.monotonic_time(:millisecond)

      entry =
        Enum.find(entries, &(not Map.has_key?(failures, &1))) ||
          Enum.find(entries, &(is_integer(failures[&1]) and failures[&1] <= now))

      if entry do
        case relocate_entry(config, db, source, destination, entry) do
          :ok ->
            {1_000, Map.delete(failures, entry), 1_000}

          :retry ->
            delay = min(backoff * 2, 300_000)
            retry_at = System.monotonic_time(:millisecond) + 300_000
            {delay, Map.put(failures, entry, retry_at), delay}
        end
      else
        delay = failures |> Map.values() |> Enum.filter(&is_integer/1) |> Enum.min(fn -> nil end)
        {if(delay, do: max(delay - now, 1_000)), failures, backoff}
      end
    else
      {nil, failures, backoff}
    end
  rescue
    error ->
      Logger.warning("archive relocation deferred (#{cleanup_error_class(error)})")
      {300_000, failures, backoff}
  catch
    kind, error ->
      Logger.warning("archive relocation deferred: #{kind}: #{inspect(error)}")
      {300_000, failures, backoff}
  end

  # The archive entries of released cleanups: the recorded archive, and the
  # entry named for the session.
  defp released_entries(db, source) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT sessionKey,archivePath FROM retired_workspace_cleanup WHERE NOT (#{@not_released})"
      )

    Enum.flat_map(rows, fn [key, path] ->
      recorded =
        case is_binary(path) && relative_inside(path, source) do
          relative when is_binary(relative) and relative != "." -> [hd(Path.split(relative))]
          _ -> []
        end

      [archive_name(key) | recorded]
    end)
    |> Enum.uniq()
  end

  # An entry named for a session moves while marked in flight, so a release
  # of that session waits for it; a session released first keeps its entry.
  defp relocate_entry(config, db, source, destination, entry) do
    case Base.url_decode64(entry, padding: false) do
      {:ok, key} ->
        while_in_flight(key, fn ->
          case owner_read(
                 db,
                 "SELECT 1 FROM retired_workspace_cleanup WHERE sessionKey=?1 AND NOT (#{@not_released})",
                 [key]
               ) do
            [[1]] -> :ok
            [] -> move_entry(config, db, source, destination, entry, key)
          end
        end)

      :error ->
        move_entry(config, db, source, destination, entry, nil)
    end
  end

  defp move_entry(config, db, source, destination, entry, key) do
    old = Path.join(source, entry)
    target = Path.join(destination, entry)

    script =
      move_script() <>
        """

        if [ ! -e #{shell_quote(old)} ] && [ ! -L #{shell_quote(old)} ] &&
           [ ! -e #{shell_quote(target)} ] && [ ! -L #{shell_quote(target)} ]; then
          exit 3
        fi
        move_workspace #{shell_quote(old)} #{shell_quote(target)}
        """

    runner = Map.get(config, :workspace_cleanup_runner) || (&system_runner/3)

    guard = if key, do: {db, key}
    timeout = @default_runner_timeout_ms

    case run_bounded(runner, ["sh", "-c", script], script, "", timeout, guard) do
      {_, 0} ->
        repoint_relocated_entry(db, old, target)

      {_, 3} ->
        # Nothing exists to move. Point the records at the configured archive
        # once, so the entry is settled rather than retried and logged again.
        Logger.warning(
          "archive relocation settled an entry whose source and target are missing (exit 3)"
        )

        repoint_relocated_entry(db, old, target)

      {:runner_timeout, timeout_ms} ->
        Logger.warning("archive move timed out after #{timeout_ms}ms")
        :retry

      {:runner_exception, _detail} ->
        :retry

      {output, status} when is_binary(output) and is_integer(status) ->
        Logger.warning("archive move exited with status #{status}")
        :retry
    end
  rescue
    error ->
      Logger.warning("archive relocation deferred (#{cleanup_error_class(error)})")
      :retry
  catch
    kind, reason ->
      Logger.warning("archive relocation deferred (#{kind}: #{cleanup_exit_class(reason)})")
      :retry
  end

  defp repoint_relocated_entry(db, old, target) do
    {:ok, missing} =
      DB.transaction(db, fn txn ->
        missing =
          Txn.q(
            txn,
            "SELECT artifactId,home FROM artifacts WHERE #{@local_archived_home}",
            [old, Tightbeam.Placement.local_host_name()]
          )
          |> Enum.reduce([], fn [id, home], missing ->
            mapped = target <> String.replace_prefix(home, old, "")

            case File.stat(mapped) do
              {:ok, _} ->
                Tightbeam.Artifacts.repoint_archive_in_txn(txn, id, mapped)
                missing

              # The whole entry moved, so a file absent from the target was
              # absent from the source too: the record follows the archive.
              {:error, reason} when reason in [:enoent, :enotdir] ->
                Tightbeam.Artifacts.repoint_archive_in_txn(txn, id, mapped)
                [{id, mapped, reason} | missing]

              {:error, reason} ->
                [{id, mapped, reason} | missing]
            end
          end)

        Txn.q(
          txn,
          "UPDATE retired_workspace_cleanup SET archivePath=?2 WHERE archivePath=?1 AND #{@not_released} AND sessionKey IN (SELECT sessionKey FROM sessions WHERE host=?3)",
          [old, target, Tightbeam.Placement.local_host_name()]
        )

        missing
      end)

    Enum.each(missing, fn
      {id, _mapped, reason} when reason in [:enoent, :enotdir] ->
        Logger.warning("archive relocation repointed #{id} to a missing file (#{reason})")

      {id, mapped, reason} ->
        Logger.warning(
          "archive relocation kept the old home for #{id}: #{mapped} unavailable (#{reason})"
        )
    end)

    if Enum.all?(missing, fn {_, _, reason} -> reason in [:enoent, :enotdir] end),
      do: :ok,
      else: :retry
  end

  defp archive_name(key), do: Base.url_encode64(key, padding: false)

  # The Codex and Claude threads this retired session ran on its workspace's
  # host, less any thread a session that is not retired also points at: a
  # live session may still resume those. A sandboxed session's own conversations
  # are in its sandbox, which goes once they are safe in the archive.
  defp harness_history(config, db, key, machine, host) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT DISTINCT p.harness, p.harnessSessionId FROM harness_pointers p
        WHERE p.sessionKey=?1 AND p.machine=?2 AND p.harness IN ('codex','claude')
          AND NOT EXISTS (
            SELECT 1 FROM harness_pointers o JOIN sessions s ON s.sessionKey=o.sessionKey
            WHERE o.harnessSessionId=p.harnessSessionId AND s.state<>'retired')
        ORDER BY p.harness, p.harnessSessionId
        """,
        [key, machine]
      )

    # Each harness keeps its home at <base>/homes/<machine>/<harness>.
    %{
      homes: Path.join([host.base_dir, "homes", machine]),
      sandbox: sandbox_history(config, machine, key),
      entries:
        for(
          [harness, id] <- rows,
          Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, harness),
          Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id),
          do: {harness, id}
        )
    }
  end

  defp sandbox_history(config, machine, key) do
    if Tightbeam.FeatureFlags.archetype_sandbox?(),
      do: Tightbeam.Placement.sandbox_history(config, machine, key)
  end

  def archive_destination(host, key),
    do: Path.join(Path.expand(archive_root(host)), archive_name(key))

  def projected_archive(config, db, session) do
    hosts = Tightbeam.Placement.hosts(config.base_dir, db)
    archive_destination(Map.fetch!(hosts, session.host), session.session_key)
  rescue
    error ->
      Logger.warning("Workspace archive projection failed (#{inspect(error.__struct__)})")
      nil
  end

  defp archive_limits(config) do
    Enum.map(
      [
        :workspace_archive_max_entries,
        :workspace_archive_max_bytes,
        :workspace_archive_reserve_bytes,
        :workspace_archive_reserve_percent
      ],
      fn key ->
        limit = Map.get(config, key, Application.get_env(:tightbeam, key, @archive_limits[key]))
        if not (is_integer(limit) and limit >= 0), do: raise(ArgumentError, "invalid #{key}")
        limit
      end
    )
  end

  defp move_script(timeout_ms \\ @default_runner_timeout_ms) do
    """
    cleanup_deadline=$(($(date +%s) + #{max(div(timeout_ms, 1000) - 1, 1)}))
    device_id() {
      stat -c '%d' "$1" 2>/dev/null || stat -f '%d' "$1" 2>/dev/null
    }

    move_workspace() (
      source=$1
      target=$2
      [ ! -L "$source" ] && [ ! -L "$target" ] || exit 1
      if [ -d "$source" ]; then
        mkdir -p "$(dirname "$target")" || exit 1
        if [ ! -e "$target" ] && [ "$(device_id "$source")" = "$(device_id "$(dirname "$target")")" ]; then
          mv "$source" "$target"
        else
          mkdir -p "$target" || exit 1
          # An earlier move may have left read-only copies here. cp cannot write
          # over them, so open the ones it is about to replace; it restores the
          # source's permissions as it copies.
          find "$source" ! -type l -exec sh -c 's=$1; t=$2; shift 2
            for p; do
              q=$t${p#"$s"}
              [ ! -e "$q" ] || [ -L "$q" ] || [ -w "$q" ] || chmod u+w "$q"
            done' sh "$source" "$target" {} + || exit 1
          remaining=$((cleanup_deadline - $(date +%s)))
          [ "$remaining" -gt 0 ] || exit 1
          cp -a "$source/." "$target/" &
          copy_pid=$!
          (
            trap 'kill "$alarm" 2>/dev/null; wait "$alarm"; exit' TERM
            sleep "$remaining" &
            alarm=$!
            wait "$alarm"
            kill "$copy_pid" 2>/dev/null
          ) </dev/null >/dev/null 2>&1 &
          watchdog=$!
          wait "$copy_pid"
          result=$?
          kill "$watchdog" 2>/dev/null || :
          wait "$watchdog" 2>/dev/null || :
          [ "$result" -eq 0 ] || exit 1
          # rm cannot empty a read-only directory, even one of ours.
          find "$source" -type d ! -perm -u+w -exec chmod u+w {} + && rm -rf "$source"
        fi
      elif [ ! -e "$source" ] && [ -d "$target" ]; then
        :
      else
        exit 1
      fi
    )
    """
  end

  def process_session(config, db, key) do
    while_in_flight(key, fn ->
      previous =
        case owner_read(db, @report_of, [key]) do
          [[raw]] -> decoded_report(raw)
          [] -> %{}
        end

      case previous do
        %{"released" => %{}} -> released_pass(key)
        previous -> process_session(config, db, key, previous)
      end
    end)
  end

  # A released cleanup is left as it is: nothing runs and nothing is recorded.
  defp released_pass(key) do
    %{
      status: "released",
      session_key: key,
      removed_count: 0,
      removed_count_complete: true,
      result_confirmed: true,
      preserved_artifacts: [],
      blockers: []
    }
  end

  defp process_session(config, db, key, previous) do
    {report, cause_logged?} =
      try do
        session = Tightbeam.Org.get(db, key)
        hosts = Tightbeam.Placement.hosts(config.base_dir, db)
        host = session_host!(hosts, session.host)
        workspace = Tightbeam.Placement.workdir_path(config, session)
        root = Path.expand(archive_root(host))

        if relative_inside(root, workspace) != nil or relative_inside(workspace, root) != nil,
          do: raise(ArgumentError, "archive directory overlaps workspace")

        destination = archive_destination(host, key)

        acknowledged = previous |> Map.get("acknowledged", []) |> Enum.map(& &1["key"])

        {:ok, [[destination]]} =
          DB.query(
            db,
            "UPDATE retired_workspace_cleanup SET archivePath=COALESCE(archivePath,?2) WHERE sessionKey=?1 RETURNING archivePath",
            [key, destination]
          )

        reap_with_logged_failure(db,
          session_key: key,
          host_name: session.host,
          host: host,
          hosts: hosts,
          workspace: workspace,
          archive_path: destination,
          acknowledged_losses: acknowledged,
          archive_limits: archive_limits(config),
          harness_history: harness_history(config, db, key, session.host, host),
          held_archive: previous["held_archive"] == true,
          runner: Map.get(config, :workspace_cleanup_runner),
          runner_timeout_ms:
            Map.get(config, :workspace_cleanup_timeout_ms, @default_runner_timeout_ms),
          batch_size: batch_size(config)
        )
      rescue
        error ->
          Logger.warning("workspace cleanup incomplete (#{cleanup_error_class(error)})")
          {failed_report([session_key: key], "cleanup_failed", Exception.message(error)), true}
      catch
        kind, error ->
          Logger.warning("workspace cleanup incomplete (#{kind})")

          {failed_report([session_key: key], "cleanup_failed", "#{kind}: #{inspect(error)}"),
           true}
      end

    {:ok, retry_outcome} =
      DB.transaction(db, fn txn -> record_pass_in_txn(txn, key, report, previous, config) end)

    if retry_outcome do
      EventLog.lifecycle(
        db,
        "retired_workspace_cleanup_retry_outcome",
        key,
        JSON.encode!(Map.put(retry_outcome, "session_key", key))
      )
    end

    if report.status != "completed" and not cause_logged? do
      causes = report.blockers |> Enum.map(&cleanup_blocker_cause/1) |> Enum.uniq()
      Logger.warning("workspace cleanup incomplete (#{Enum.join(causes, ", ")})")
    end

    report
  end

  defp record_pass_in_txn(txn, key, report, previous, config) do
    [[attempts, raw_report]] =
      Txn.q(txn, "SELECT attempts,report FROM retired_workspace_cleanup WHERE sessionKey=?1", [
        key
      ])

    case decoded_report(raw_report) do
      %{"released" => %{}} ->
        nil

      current ->
        record_unreleased_pass_in_txn(txn, key, report, previous, config, attempts, current)
    end
  end

  defp record_unreleased_pass_in_txn(txn, key, report, previous, config, attempts, current) do
    completed? = report.status == "completed"

    # The scan only used the requests it saw at startup. Leave any newer request
    # queued so the next pass can apply it to a fresh inventory.
    requeued? =
      not completed? and
        (current["acknowledged"] != previous["acknowledged"] or
           current["retry_requested"] != previous["retry_requested"])

    summary = report_summary(report, current)

    {summary, stuck?} =
      if completed? or requeued?,
        do: {summary, false},
        else: track_blocker_streak(summary, current, config)

    requested_retry = current["retry_requested"]

    retry_outcome =
      if requested_retry && requested_retry == previous["retry_requested"] &&
           get_in(current, ["retry_outcome", "requested_at"]) != requested_retry["at"] do
        %{
          "requested_at" => requested_retry["at"],
          "completed" => completed?,
          "status" => if(stuck?, do: "stuck", else: report.status),
          "blockers" => Map.get(summary, :blocker_details, [])
        }
      end

    summary = if retry_outcome, do: Map.put(summary, :retry_outcome, retry_outcome), else: summary

    reason =
      report.blockers |> Enum.map(& &1.reason) |> Enum.uniq() |> Enum.sort() |> Enum.join(", ")

    reason = if stuck? and reason != "", do: "stuck: " <> reason, else: reason

    next_at =
      if requeued?,
        do: 0,
        else:
          System.system_time(:millisecond) +
            min(300_000 * Integer.pow(2, min(attempts, 8)), 86_400_000)

    Txn.q(
      txn,
      "UPDATE retired_workspace_cleanup SET completed=?2, nextAt=?3, report=?4, reason=?5, attempts=attempts+1 WHERE sessionKey=?1",
      [
        key,
        if(completed?, do: 1, else: 0),
        next_at,
        JSON.encode!(summary),
        if(requeued? or reason == "", do: nil, else: reason)
      ]
    )

    retry_outcome
  end

  @doc """
  Moves the harness history of a retired session whose cleanup finished, or
  whose held workspace was archived, before its history moved with it.
  Records the move in the cleanup report; a failed move is tried again an
  hour later.
  """
  def process_history(config, db, key) do
    while_in_flight(key, fn ->
      case owner_read(
             db,
             "SELECT archivePath, #{@not_released} FROM retired_workspace_cleanup WHERE sessionKey=?1",
             [key]
           ) do
        [[path, 1]] -> move_history(config, db, key, path)
        [[_path, 0]] -> :released
      end
    end)
  end

  defp move_history(config, db, key, path) do
    session = Tightbeam.Org.get(db, key)
    host = session_host!(Tightbeam.Placement.hosts(config.base_dir, db), session.host)
    archive = path || archive_destination(host, key)
    history = harness_history(config, db, key, session.host, host)

    result =
      if history.entries == [] and history.sandbox == nil do
        {:ok, false}
      else
        script = history_script(archive, history)

        invocation =
          case host.ssh do
            nil -> ["sh", "-c", script]
            ssh -> ["ssh" | @ssh_opts] ++ [ssh, "sh", "-lc", shell_quote(script)]
          end

        runner = Map.get(config, :workspace_cleanup_runner) || (&system_runner/3)
        timeout = Map.get(config, :workspace_cleanup_timeout_ms, @default_runner_timeout_ms)

        case run_bounded(
               runner,
               invocation,
               script,
               script_input(%{}, history),
               timeout,
               {db, key}
             ) do
          {output, 0} when is_binary(output) ->
            lines = String.split(output, "\n")
            if "M" in lines, do: {:ok, "A" in lines}, else: :retry

          _ ->
            :retry
        end
      end

    case result do
      {:ok, archived?} ->
        {:ok, _} =
          DB.transaction(db, fn txn ->
            [[raw]] =
              Txn.q(txn, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [key])

            report = Map.put(decoded_report(raw), "harness_history_moved", true)
            report = if archived?, do: Map.put(report, "archive_created", true), else: report

            Txn.q(
              txn,
              "UPDATE retired_workspace_cleanup SET report=?2, archivePath=COALESCE(archivePath,?3) WHERE sessionKey=?1 AND #{@not_released}",
              [key, JSON.encode!(report), archive]
            )
          end)

        :ok

      :retry ->
        Logger.warning("retired session harness history move incomplete; retrying in an hour")
        defer_history(db, key)
    end
  rescue
    error ->
      Logger.warning(
        "retired session harness history move failed (#{cleanup_error_class(error)})"
      )

      defer_history(db, key)
  end

  defp defer_history(db, key) do
    DB.query(
      db,
      "UPDATE retired_workspace_cleanup SET nextAt=?2 WHERE sessionKey=?1 AND #{@not_released}",
      [key, System.system_time(:millisecond) + 3_600_000]
    )

    :retry
  end

  def health(db \\ DB, owner \\ nil, config \\ nil) do
    rows = statuses(db, owner, config)

    {:ok, grouped} =
      DB.query(
        db,
        "SELECT completed,COALESCE(reason,'cleanup pending'),COUNT(*) FROM retired_workspace_cleanup c LEFT JOIN sessions s ON s.sessionKey=c.sessionKey WHERE (completed=0 OR reason IS NOT NULL) AND #{@not_released} AND (?1 IS NULL OR s.ownerUserId=?1) GROUP BY completed,reason ORDER BY completed,reason",
        [owner]
      )

    %{
      count:
        Enum.reduce(grouped, 0, fn [done, _, count], total ->
          if done == 0, do: total + count, else: total
        end),
      by_state:
        rows
        |> Enum.reject(&(&1.cleanup in ["completed", "released"]))
        |> Enum.frequencies_by(& &1.cleanup),
      sessions: Enum.map(rows, &Map.drop(&1, [:unrecorded, :losses])),
      reasons:
        Enum.map(grouped, fn [done, reason, count] ->
          %{completed: done == 1, reason: reason, count: count}
        end)
    }
  rescue
    error ->
      Logger.warning("workspace cleanup health lookup failed (#{cleanup_error_class(error)})")
      %{unavailable: Exception.message(error)}
  catch
    kind, error -> %{unavailable: "#{kind}: #{inspect(error)}"}
  end

  @doc false
  def reap(db, opts) do
    {report, _cause_logged?} = reap_with_logged_failure(db, opts)
    report
  end

  defp reap_with_logged_failure(db, opts) do
    session_key = Keyword.fetch!(opts, :session_key)

    {report, cause_logged?} =
      try do
        case cleanup_plan(db, opts) do
          {:ok, plan} ->
            run_cleanup_plan(db, plan, opts)

          {:blocked, blocker} ->
            {blocked_report(opts, blocker), false}

          {:error, reason} ->
            error = Exception.normalize(:error, reason)
            Logger.warning("workspace cleanup planning failed (#{cleanup_error_class(error)})")
            {failed_report(opts, "cleanup_plan_failed", inspect(reason)), true}
        end
      rescue
        error ->
          Logger.warning("workspace cleanup planning failed (#{cleanup_error_class(error)})")
          {failed_report(opts, "cleanup_plan_failed", Exception.message(error)), true}
      catch
        kind, reason ->
          Logger.warning("workspace cleanup planning failed (#{kind})")
          {failed_report(opts, "cleanup_plan_failed", "#{kind}: #{inspect(reason)}"), true}
      end

    {record_report(db, Map.put_new(report, :session_key, session_key)), cause_logged?}
  end

  @doc false
  def system_runner(invocation, _script, input) do
    manifest =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-cleanup-#{:crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)}"
      )

    try do
      {:ok, :ok} =
        File.open(manifest, [:write, :binary, :exclusive], fn file ->
          :ok = File.chmod(manifest, 0o600)
          IO.binwrite(file, input)
        end)

      command =
        "exec " <>
          Enum.map_join(invocation, " ", &shell_quote/1) <>
          " < " <> shell_quote(manifest)

      System.cmd("sh", ["-c", command], stderr_to_stdout: true)
    after
      case File.rm(manifest) do
        result when result in [:ok, {:error, :enoent}] ->
          :ok

        {:error, reason} ->
          Logger.warning("Workspace cleanup manifest removal failed (#{reason})")
      end
    end
  end

  # The route is checked in one short transaction; the artifacts to keep are
  # then read a page at a time, so planning never holds the database for a
  # time that grows with the session's artifacts.
  defp cleanup_plan(db, opts) do
    session_key = Keyword.fetch!(opts, :session_key)
    host_name = Keyword.fetch!(opts, :host_name)
    requested_workspace = Keyword.fetch!(opts, :workspace)
    batch = Keyword.get(opts, :batch_size, @default_batch_size)

    route =
      DB.transaction(db, fn txn ->
        current_route(txn, session_key, host_name, requested_workspace, opts)
      end)

    case route do
      {:ok, {:ok, host, hosts, workspace}} ->
        case protection_plan(db, host_name, host, hosts, workspace, batch) do
          {:ok, keep} ->
            keep = with_archived_artifacts(db, keep, Keyword.get(opts, :archive_path), batch)

            {:ok,
             %{
               session_key: session_key,
               host_name: host_name,
               host: host,
               hosts: hosts,
               workspace: workspace,
               keep: keep
             }}

          {:error, blocker} ->
            {:blocked, blocker}
        end

      {:ok, {:error, blocker}} ->
        {:blocked, blocker}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp run_cleanup_plan(db, plan, opts) do
    case execute(
           plan.host,
           plan.workspace,
           plan.keep,
           Keyword.get(opts, :archive_path),
           Keyword.get(opts, :runner),
           Keyword.get(opts, :runner_timeout_ms, @default_runner_timeout_ms),
           Keyword.get(opts, :acknowledged_losses, []),
           Keyword.get(opts, :archive_limits, archive_limits(%{})),
           %{
             scan_only: false,
             history: Keyword.get(opts, :harness_history),
             held_archive: Keyword.get(opts, :held_archive, false),
             release_guard: {db, plan.session_key}
           }
         ) do
      {:ok, execution} ->
        # Custody moves with the files: on completion, or when a held
        # workspace was archived whole.
        if (execution.status == "completed" or Map.get(execution, :held_archived, false)) and
             Keyword.get(opts, :archive_path) do
          move_custody(
            db,
            plan.keep.artifacts,
            execution.blockers,
            Keyword.fetch!(opts, :archive_path),
            Keyword.get(opts, :batch_size, @default_batch_size)
          )
        end

        {Map.merge(execution, %{
           session_key: plan.session_key,
           host: plan.host_name,
           workspace: plan.workspace,
           preserved_artifacts: plan.keep.artifacts
         }), false}

      {:error, blocker} ->
        {blocked_report(opts, blocker), false}
    end
  rescue
    error ->
      Logger.warning("workspace cleanup execution failed (#{cleanup_error_class(error)})")
      {failed_report(opts, "cleanup_failed", Exception.message(error)), true}
  catch
    kind, reason ->
      Logger.warning("workspace cleanup execution failed (#{kind})")
      {failed_report(opts, "cleanup_failed", "#{kind}: #{inspect(reason)}"), true}
  end

  # Each artifact found in the archive moves from in-workspace to archived, a
  # batch per transaction. A batch moves only artifacts still in-workspace and
  # publishes only the ones it moves, so a pass cut short between batches is
  # finished by the next one: the next plan keeps the archived ones' files.
  defp move_custody(db, artifacts, blockers, destination, batch) do
    missing =
      for %{reason: "artifact_missing", path: path} <- blockers, into: MapSet.new(), do: path

    artifacts
    |> Enum.reject(&MapSet.member?(missing, &1.relative_path))
    |> Enum.chunk_every(batch)
    |> Enum.each(fn chunk ->
      {:ok, :ok} =
        DB.transaction(db, fn txn ->
          Enum.each(chunk, fn artifact ->
            home = Path.join(destination, artifact.relative_path)
            Tightbeam.Artifacts.archive_cleaned_in_txn(txn, artifact.artifact_id, home)
          end)
        end)
    end)
  end

  defp blocked_report(opts, blocker) do
    %{
      status: "incomplete",
      session_key: Keyword.get(opts, :session_key),
      host: Keyword.get(opts, :host_name),
      workspace: Keyword.get(opts, :workspace),
      removed_count: 0,
      removed_count_complete: true,
      result_confirmed: true,
      preserved_artifacts: [],
      blockers: [blocker]
    }
  end

  defp failed_report(opts, reason, detail) do
    blocked_report(opts, %{reason: reason, detail: detail})
    |> Map.merge(%{removed_count_complete: false, result_confirmed: false})
  end

  # The stored report carries the operator's loss acknowledgements across
  # cleanup runs; a run never drops them.
  defp report_summary(report, stored \\ %{}) do
    losses = report |> Map.get(:losses, []) |> Enum.map(&Map.take(&1, [:kind, :path, :detail]))

    summary = %{
      removed_count: report.removed_count,
      blockers: report.blockers |> Enum.map(& &1.reason) |> Enum.uniq()
    }

    summary =
      if report.status == "completed" or report.blockers == [],
        do: summary,
        else:
          Map.put(
            summary,
            :blocker_details,
            Enum.map(report.blockers, &Map.take(&1, [:reason, :path, :detail, :exit]))
          )

    summary = if losses == [], do: summary, else: Map.put(summary, :losses, losses)

    summary =
      summary
      |> Map.put(:archive_created, Map.get(report, :archive_created, false))
      |> Map.put(:unrecorded, Map.get(report, :unrecorded, []))

    summary =
      case Map.get(report, :orphaned_worktrees, []) do
        [] -> summary
        paths -> Map.put(summary, :orphaned_worktrees, paths)
      end

    summary =
      if Map.get(report, :held_archived) || stored["held_archive"] == true,
        do: Map.put(summary, :held_archive, true),
        else: summary

    summary =
      if Map.get(report, :history_moved) || stored["harness_history_moved"] == true,
        do: Map.put(summary, :harness_history_moved, true),
        else: summary

    summary =
      case Map.get(stored, "acknowledged", []) do
        [] -> summary
        acknowledged -> Map.put(summary, :acknowledged, acknowledged)
      end

    case Map.get(stored, "retry_requested") do
      nil ->
        summary

      retry_requested ->
        summary = Map.put(summary, :retry_requested, retry_requested)

        case Map.get(stored, "retry_outcome") do
          nil -> summary
          retry_outcome -> Map.put(summary, :retry_outcome, retry_outcome)
        end
    end
  end

  defp stored_report(db, key) do
    case DB.query(db, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [key]) do
      {:ok, [[report]]} ->
        decoded_report(report)

      {:error, reason} ->
        cause = ErrorDiagnostic.safe_log_summary({:error, reason})
        Logger.warning("Workspace cleanup report lookup failed (#{cause})")
        %{}

      _ ->
        %{}
    end
  end

  @doc """
  Read-only preview for sessions that are still active: scans each session's
  workspace on its own host for work a retirement would hold back, without
  changing anything. Returns one entry per key with `scan: "ok"` and the
  losses, or `scan: "unavailable"` and a reason when the host cannot be read.
  """
  def preview(config, db, session_keys) do
    timeout = Map.get(config, :workspace_cleanup_scan_timeout_ms, 60_000)

    session_keys
    |> Task.async_stream(&preview_one(config, db, &1, timeout),
      max_concurrency: 4,
      timeout: timeout + 10_000,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Enum.zip(session_keys)
    |> Enum.map(fn
      {{:ok, entry}, _key} -> entry
      {{:exit, reason}, key} -> preview_entry(db, key, {:unavailable, inspect(reason)})
    end)
  end

  defp preview_one(config, db, key, timeout) do
    result =
      try do
        session = Tightbeam.Org.get(db, key)
        hosts = Tightbeam.Placement.hosts(config.base_dir, db)
        host = session_host!(hosts, session.host)
        workspace = Tightbeam.Placement.workdir_path(config, session)

        with {:ok, keep} <-
               protection_plan(db, session.host, host, hosts, workspace, batch_size(config)),
             {:ok, execution} <-
               execute(
                 host,
                 workspace,
                 keep,
                 archive_destination(host, key),
                 Map.get(config, :workspace_cleanup_runner),
                 timeout,
                 [],
                 archive_limits(config),
                 %{scan_only: true}
               ) do
          if execution.result_confirmed and
               Enum.all?(execution.blockers, &(&1.reason == "artifact_missing")) do
            {:ok, execution.losses, execution.unrecorded, session.host,
             archive_destination(host, key)}
          else
            Enum.each(execution.blockers, fn
              %{reason: "cleanup_command_failed", exit: status} ->
                Logger.warning("workspace cleanup preview command failed (exit #{status})")

              %{reason: "cleanup_runner_timeout", detail: timeout_ms}
              when is_integer(timeout_ms) ->
                Logger.warning("workspace cleanup preview timed out after #{timeout_ms}ms")

              _blocker ->
                :ok
            end)

            {:unavailable, inspect(Enum.map(execution.blockers, & &1.reason))}
          end
        else
          {:error, blocker} -> {:unavailable, inspect(blocker)}
          other -> {:unavailable, inspect(other)}
        end
      rescue
        error ->
          Logger.warning("workspace cleanup preview failed (#{cleanup_error_class(error)})")
          {:unavailable, Exception.message(error)}
      catch
        kind, reason -> {:unavailable, "#{kind}: #{inspect(reason)}"}
      end

    preview_entry(db, key, result)
  end

  defp preview_entry(db, key, {:ok, losses, unrecorded, host, destination}) do
    %{
      session_key: key,
      display_name: display_name(db, key),
      scan: "ok",
      archive_host: host,
      archive_path: destination,
      unrecorded: unrecorded,
      losses: Enum.map(losses, &Map.take(&1, [:kind, :path, :detail]))
    }
  end

  defp preview_entry(db, key, {:unavailable, reason}) do
    %{
      session_key: key,
      display_name: display_name(db, key),
      scan: "unavailable",
      detail: reason,
      losses: []
    }
  end

  defp display_name(db, key) do
    case Tightbeam.Org.get(db, key) do
      %{display_name: name} -> name
      _ -> nil
    end
  end

  @doc """
  Where a retired session's workspace cleanup stands, from its queue row and
  stored report: `queued` (not yet attempted), `completed`, `held` (work is
  waiting for acknowledgement), or `blocked` (attempts fail; `reasons` names
  why). Returns `nil` when the session has no cleanup row.
  """
  def status(db, key) do
    case DB.query(
           db,
           "SELECT completed, attempts, nextAt, reason, archivePath, report FROM retired_workspace_cleanup WHERE sessionKey=?1",
           [key]
         ) do
      {:ok, [row]} ->
        status_from_row(row, &recorded_archive?(db, &1))

      {:error, reason} ->
        Logger.warning("workspace cleanup status lookup failed (#{cleanup_error_class(reason)})")
        nil

      _ ->
        nil
    end
  end

  defp status_from_row([_completed, attempts, _next, _reason, path, raw_report] = row, archived?) do
    case decoded_report(raw_report) do
      %{"released" => %{} = released} = report ->
        %{
          cleanup: "released",
          released: released_fields(released),
          reasons: [],
          blockers: [],
          operator_action: nil,
          archive_path: path,
          unrecorded: Map.get(report, "unrecorded", []),
          orphaned_worktrees: Map.get(report, "orphaned_worktrees", []),
          losses: Map.get(report, "losses", []),
          attempts: attempts,
          next_attempt_at: nil
        }

      _report ->
        unreleased_status(row, archived?)
    end
  end

  defp unreleased_status([1, attempts, _next, _reason, path, report], archived?) do
    report = decoded_report(report)
    archived = Map.get_lazy(report, "archive_created", fn -> archived?.(path) end)

    %{
      cleanup: "completed",
      reasons: Map.get(report, "blockers", []),
      blockers: Map.get(report, "blocker_details", []),
      operator_action: nil,
      archive_path: if(archived, do: path),
      unrecorded: Map.get(report, "unrecorded", []),
      orphaned_worktrees: Map.get(report, "orphaned_worktrees", []),
      losses: Map.get(report, "losses", []),
      attempts: attempts,
      next_attempt_at: nil
    }
  end

  defp unreleased_status([0, attempts, next_at, nil, path, raw_report], _archived?) do
    report = decoded_report(raw_report)

    %{
      cleanup: "queued",
      reasons: [],
      blockers: [],
      archive_path: path,
      unrecorded: Map.get(report, "unrecorded", []),
      losses: Map.get(report, "losses", []),
      attempts: attempts,
      next_attempt_at: next_at
    }
  end

  defp unreleased_status([0, attempts, next_at, reason, path, report], _archived?) do
    report = decoded_report(report)

    reasons =
      Map.get(
        report,
        "blockers",
        if(is_binary(reason), do: String.split(reason, ", "), else: [])
      )

    held? = "uncaptured_work" in reasons
    stuck? = Map.get(report, "stuck", false) or String.starts_with?(reason || "", "stuck:")

    %{
      cleanup: if(held?, do: "held", else: "blocked"),
      blocker_state: if(stuck?, do: "stuck"),
      reasons: reasons,
      blockers: Map.get(report, "blocker_details", []),
      operator_action: Map.get(report, "operator_action"),
      operator_actions: Map.get(report, "operator_actions", []),
      archive_path: path,
      unrecorded: Map.get(report, "unrecorded", []),
      orphaned_worktrees: Map.get(report, "orphaned_worktrees", []),
      losses: Map.get(report, "losses", []),
      attempts: attempts,
      next_attempt_at: if(stuck?, do: nil, else: next_at)
    }
  end

  @doc """
  Lists cleanup status rows visible to an owner, or all rows for an admin;
  only `session_key`'s row when one is given. Reads every row in one query and
  answers each older completed row's "was an archive kept" from one pass over
  the archived artifacts, so the list stays prompt at thousands of rows.
  """
  def statuses(db, owner \\ nil, config \\ nil, session_key \\ nil) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT c.sessionKey,s.displayName,s.host,c.completed,c.attempts,c.nextAt,c.reason,c.archivePath,c.report
        FROM retired_workspace_cleanup c JOIN sessions s ON s.sessionKey=c.sessionKey
        WHERE (?1 IS NULL OR s.ownerUserId=?1) AND (?2 IS NULL OR c.sessionKey=?2)
        ORDER BY c.nextAt,c.sessionKey
        """,
        [owner, session_key]
      )

    archived? = archived_lookup(db, rows)

    hosts = fn ->
      try do
        Tightbeam.Placement.hosts(config.base_dir, db)
      rescue
        error ->
          Logger.warning("Workspace archive projection failed (#{inspect(error.__struct__)})")
          nil
      end
    end

    {statuses, _hosts} =
      Enum.map_reduce(rows, :unread, fn [key, name, host | status_row], hosts_read ->
        row = status_from_row(status_row, archived?)

        {archive_path, hosts_read} =
          cond do
            row.cleanup in ["completed", "released"] or row.archive_path != nil ->
              {row.archive_path, hosts_read}

            config == nil ->
              {nil, hosts_read}

            true ->
              hosts_read = if hosts_read == :unread, do: hosts.(), else: hosts_read
              {projected_archive_from(hosts_read, host, key), hosts_read}
          end

        {row
         |> Map.put(:archive_path, archive_path)
         |> Map.merge(%{session_key: key, display_name: name, workdir_host: host}), hosts_read}
      end)

    statuses
  rescue
    error ->
      Logger.warning("workspace cleanup status list failed (#{cleanup_error_class(error)})")
      {:error, Exception.message(error)}
  end

  # Completed rows written before reports carried `archive_created` answer it
  # from the archived artifacts. One query reads their homes; each home's
  # ancestors are matched against the rows' archive paths.
  defp archived_lookup(db, rows) do
    wanted =
      for [_key, _name, _host, 1, _attempts, _next, _reason, path, report] <- rows,
          is_binary(path),
          not String.contains?(report || "", "\"archive_created\""),
          not String.contains?(report || "", ~s("released":{)),
          into: MapSet.new(),
          do: path

    if MapSet.size(wanted) == 0 do
      fn _path -> false end
    else
      {:ok, homes} = DB.query(db, "SELECT home FROM artifacts WHERE state='archived'")

      kept =
        Enum.reduce(homes, MapSet.new(), fn
          [home], kept when is_binary(home) ->
            # Each "/" ends one of the home's ancestors.
            home
            |> :binary.matches("/")
            |> Enum.reduce(kept, fn {at, _}, kept ->
              ancestor = binary_part(home, 0, at)
              if MapSet.member?(wanted, ancestor), do: MapSet.put(kept, ancestor), else: kept
            end)

          _, kept ->
            kept
        end)

      &MapSet.member?(kept, &1)
    end
  end

  defp projected_archive_from(hosts, host, key) when is_map(hosts) do
    archive_destination(Map.fetch!(hosts, host), key)
  rescue
    error ->
      Logger.warning("Workspace archive projection failed (#{inspect(error.__struct__)})")
      nil
  end

  defp projected_archive_from(_hosts, _host, _key), do: nil

  @doc """
  Requeues an unfinished cleanup. All cleanup safeguards run again. A
  released cleanup is answered with its release and stays released.
  """
  def retry(db, key, by \\ "unknown") do
    result =
      DB.transaction(db, fn txn ->
        case Txn.q(
               txn,
               "SELECT completed,report FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [key]
             ) do
          [[completed, raw_report]] ->
            retry_in_txn(txn, key, by, completed, decoded_report(raw_report))

          [] ->
            :missing
        end
      end)

    case result do
      {:ok, :queued} ->
        kick()
        %{ok: true, session_key: key, cleanup: "queued"}

      {:ok, {:released, released}} ->
        %{
          code: "cleanup_released",
          message:
            "workspace cleanup was released to an operator outside Tightbeam; it is not retried",
          session_key: key,
          cleanup: "released",
          released: released_fields(released)
        }

      {:ok, :completed} ->
        %{code: "cleanup_already_completed", message: "workspace cleanup is already completed"}

      {:ok, :missing} ->
        %{code: "cleanup_not_found", message: "no retired workspace cleanup row for session"}

      {:error, error} ->
        Logger.warning("workspace cleanup retry failed (#{cleanup_error_class(error)})")
        %{code: "cleanup_retry_failed", message: Exception.message(error)}
    end
  end

  defp retry_in_txn(_txn, _key, _by, _completed, %{"released" => %{} = released}),
    do: {:released, released}

  defp retry_in_txn(_txn, _key, _by, 1, _report), do: :completed

  defp retry_in_txn(txn, key, by, 0, report) do
    requested_at = System.system_time(:millisecond)

    requeue_in_txn(
      txn,
      key,
      Map.put(report, "retry_requested", %{"by" => by, "at" => requested_at})
    )

    EventLog.lifecycle_in_txn(
      txn,
      "retired_workspace_cleanup_retry_requested",
      key,
      JSON.encode!(%{by: by, requested_at: requested_at})
    )

    :queued
  end

  # How many times a release counts its artifact records before it gives up
  # because more than a batch keeps arriving while it counts.
  @release_counts 3
  @release_row_sql "SELECT completed,archivePath,report FROM retired_workspace_cleanup WHERE sessionKey=?1"

  @doc """
  Records that a retired session's workspace cleanup was done by an operator
  outside Tightbeam, and stops Tightbeam's work on it: no cleanup pass, harness
  history move, archive relocation or retry touches it again. Writes who, when
  and why into the cleanup report, keeps its archive path for reference, and
  touches no files.

  Refused while a cleanup pass for the session runs, for a completed cleanup,
  and while any artifact recorded in the workspace or its archive is still in
  the workspace state: releasing would leave that record pointing at files
  nobody keeps. Releasing a released cleanup answers with its release. Fails
  if more artifact records than a batch keep arriving while it counts them.
  """
  def release(config, db, key, by, reason) do
    # A released or completed cleanup stays so, and answers before the
    # session's host is looked up: a release is replayed even after its host
    # has left the registry.
    result =
      case owner_read(db, @release_row_sql, [key]) do
        [] ->
          {:ok, :missing}

        [row] ->
          case settled_cleanup(row) do
            nil -> count_and_release(db, key, by, reason, release_scope(config, db, key), 1)
            settled -> {:ok, settled}
          end
      end

    case result do
      {:ok, {:released, released, archive_path}} ->
        %{
          ok: true,
          session_key: key,
          cleanup: "released",
          released: released_fields(released),
          archive_path: archive_path
        }

      {:ok, :completed} ->
        %{code: "cleanup_already_completed", message: "workspace cleanup is already completed"}

      {:ok, :in_progress} ->
        %{
          code: "cleanup_in_progress",
          message:
            "workspace cleanup work for this session is still running; release it after it ends"
        }

      {:ok, {:artifacts_in_workspace, count}} ->
        %{
          code: "cleanup_artifacts_in_workspace",
          message:
            "#{count} in-workspace artifact record(s) still point into this session's workspace or archive; " <>
              "releasing the cleanup would orphan them",
          count: count
        }

      {:ok, :missing} ->
        %{code: "cleanup_not_found", message: "no retired workspace cleanup row for session"}

      {:ok, :recount} ->
        release_failed(
          RuntimeError.exception(
            "artifact records kept being added while release counted them; try again"
          )
        )

      {:error, error} ->
        release_failed(error)
    end
  rescue
    error -> release_failed(error)
  end

  # Artifact records are only added, and none returns to the workspace state,
  # so the transaction re-reads only those added after the count began; the
  # others are counted a page at a time before it. When more than a batch was
  # added meanwhile, the transaction reads none of them and the count starts
  # over, so it never holds the database for longer than one batch takes.
  defp count_and_release(db, key, by, reason, scope, count) do
    {:ok, [[counted_through]]} = DB.query(db, "SELECT COALESCE(max(rowid),0) FROM artifacts")
    held = held_artifacts(db, scope)

    result =
      DB.transaction(db, fn txn ->
        case Txn.q(txn, @release_row_sql, [key]) do
          [row] ->
            release_in_txn(txn, key, by, reason, row, fn ->
              case held_artifacts_in_txn(txn, scope, counted_through) do
                {:ok, added} -> MapSet.size(MapSet.union(held, added))
                :recount -> :recount
              end
            end)

          [] ->
            :missing
        end
      end)

    case result do
      {:ok, :recount} when count < @release_counts ->
        count_and_release(db, key, by, reason, scope, count + 1)

      result ->
        result
    end
  end

  defp release_failed(error) do
    Logger.warning("workspace cleanup release failed (#{cleanup_error_class(error)})")
    %{code: "cleanup_release_failed", message: Exception.message(error)}
  end

  # Without its host, where a session's files and records lie cannot be told.
  # The error names that host and nothing else of the registry: its message
  # reaches the session's owner in cleanup reports, previews and replies.
  defp session_host!(hosts, name) do
    case Map.fetch(hosts, name) do
      {:ok, host} -> host
      :error -> raise ArgumentError, "the session's host #{name} is not configured"
    end
  end

  # The session's route and the paths an artifact record of its cleanup can
  # point into: its workspace and its archive, recorded or projected.
  defp release_scope(config, db, key) do
    session = Tightbeam.Org.get(db, key)
    hosts = Tightbeam.Placement.hosts(config.base_dir, db)
    host = session_host!(hosts, session.host)

    {:ok, recorded} =
      DB.query(db, "SELECT archivePath FROM retired_workspace_cleanup WHERE sessionKey=?1", [key])

    roots =
      [Tightbeam.Placement.workdir_path(config, session), archive_destination(host, key)]
      |> Kernel.++(for [path] <- recorded, is_binary(path), do: path)
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()

    %{host_name: session.host, host: host, hosts: hosts, roots: roots, batch: batch_size(config)}
  end

  # The in-workspace records a cleanup of the session would keep files for,
  # by the planner's own test, in any of its roots.
  defp held_artifacts(db, scope) do
    for root <- scope.roots,
        row <- in_workspace_rows(db, root, scope.batch),
        held_in?(row, scope, root),
        into: MapSet.new(),
        do: row.artifact_id
  end

  defp held_artifacts_in_txn(txn, scope, counted_through) do
    case Txn.q(txn, "SELECT COALESCE(max(rowid),0) FROM artifacts") do
      [[added_through]] when added_through - counted_through > scope.batch ->
        :recount

      _ ->
        roots = Enum.with_index(scope.roots, 2)

        rows =
          Txn.q(
            txn,
            """
            SELECT artifactId, originPath, originHost, originWorkspace FROM artifacts
            WHERE rowid > ?1 AND state='in-workspace'
              AND (#{Enum.map_join(roots, " OR ", fn {_, n} -> may_lie_in(n) end)})
            """,
            [counted_through | scope.roots]
          )

        added =
          for row <- Enum.map(rows, &artifact_row/1),
              Enum.any?(scope.roots, &held_in?(row, scope, &1)),
              into: MapSet.new(),
              do: row.artifact_id

        {:ok, added}
    end
  end

  defp held_in?(row, scope, root),
    do: kept_path(row, scope.host_name, scope.host, scope.hosts, root) != nil

  # A released cleanup answers with its release; a completed one is refused.
  defp settled_cleanup([completed, archive_path, raw_report]) do
    case decoded_report(raw_report) do
      %{"released" => released} when is_map(released) -> {:released, released, archive_path}
      _ when completed == 1 -> :completed
      _ -> nil
    end
  end

  defp release_in_txn(txn, key, by, reason, [_, archive_path, raw_report] = row, count_held) do
    cond do
      settled = settled_cleanup(row) ->
        settled

      in_flight?(key) ->
        :in_progress

      true ->
        case count_held.() do
          :recount ->
            :recount

          0 ->
            released = %{
              "by" => by,
              "at" => System.system_time(:millisecond),
              "reason" => reason
            }

            Txn.q(
              txn,
              "UPDATE retired_workspace_cleanup SET completed=1,reason=NULL,report=?2 WHERE sessionKey=?1",
              [key, JSON.encode!(Map.put(decoded_report(raw_report), "released", released))]
            )

            EventLog.lifecycle_in_txn(
              txn,
              "retired_workspace_cleanup_released",
              key,
              JSON.encode!(%{
                by: by,
                released_at: released["at"],
                reason: reason,
                archive_path: archive_path
              })
            )

            {:released, released, archive_path}

          count ->
            {:artifacts_in_workspace, count}
        end
    end
  end

  defp released_fields(released),
    do: %{by: released["by"], at: released["at"], reason: released["reason"]}

  # Reads through the database owner, never a reader connection. Once the
  # caller is marked running, a release either committed before this read,
  # and the caller sees it, or begins its transaction after it and finds the
  # mark (release/5); a reader connection could still show the row as it was
  # before a release that is committing. A failed read raises, and the drain
  # defers the pass, rather than guess whether the cleanup was released.
  defp owner_read(db, sql, params) do
    case DB.transaction(db, &Txn.q(&1, sql, params)) do
      {:ok, rows} -> rows
      {:error, error} -> raise error
    end
  end

  # Marks the calling process as working on `key`'s cleanup while `fun` runs,
  # so a release (which checks the marks inside its transaction) waits for it.
  # Each command the work starts marks itself too (run_bounded/6). With no
  # registry running, nothing is marked.
  defp while_in_flight(key, fun) do
    marked? = mark(key)

    try do
      fun.()
    after
      if marked?, do: unmark(key)
    end
  end

  defp mark(key) do
    match?({:ok, _}, Registry.register(@marks, {__MODULE__, key, self()}, nil))
  rescue
    ArgumentError -> false
  end

  defp unmark(key) do
    Registry.unregister(@marks, {__MODULE__, key, self()})
  rescue
    ArgumentError -> :ok
  end

  defp in_flight?(key) do
    Registry.select(@marks, [{{{__MODULE__, key, :_}, :_, :_}, [], [true]}]) != []
  rescue
    ArgumentError -> false
  end

  defp track_blocker_streak(summary, previous, config) do
    blockers = Map.get(summary, :blocker_details, [])
    reasons = Enum.map(blockers, & &1.reason) |> Enum.uniq() |> Enum.sort()

    signature =
      blockers
      |> Enum.map(&[&1.reason, Map.get(&1, :path)])
      |> Enum.uniq()
      |> Enum.sort()

    old_signature = Map.get(previous, "blocker_signature")
    old_streak = Map.get(previous, "blocker_streak", 0)

    streak =
      if signature != [] and signature == old_signature,
        do: old_streak + 1,
        else: if(signature == [], do: 0, else: 1)

    threshold = stuck_attempt_limit(config)

    # A workspace waiting on a process or an outside worktree is retaken with
    # backoff until it is free. A held workspace already in its archive stays
    # marked stuck, so an older build, which has no loss scan in the archive,
    # leaves it alone.
    waiting? = Enum.any?(reasons, &(&1 in ["workspace_in_use", "linked_worktree_outside"]))

    stuck? =
      "mount_boundary" in reasons or Map.get(summary, :held_archive) == true or
        (signature != [] and streak >= threshold and not waiting?)

    actions = blocker_operator_actions(reasons)

    {summary
     |> Map.put(:blocker_signature, signature)
     |> Map.put(:blocker_streak, streak)
     |> Map.put(:stuck, stuck?)
     |> Map.put(:operator_actions, actions)
     |> Map.put(:operator_action, Enum.join(actions, " ")), stuck?}
  end

  defp blocker_operator_actions(reasons) do
    Enum.map(reasons, fn
      "uncaptured_work" ->
        "Capture or copy the listed work, or acknowledge the exact inventory, then retry."

      "mount_boundary" ->
        "Move or remove the nested mount, then retry the cleanup."

      "workspace_in_use" ->
        "The workspace stays where it is: a running process uses the listed path. " <>
          "Cleanup retries and moves it once nothing uses it."

      "linked_worktree_outside" ->
        "The workspace stays where it is: a listed repository has a linked worktree " <>
          "outside it, which moving the repository would break."

      reason when reason in ["entry_remove_failed", "directory_remove_failed"] ->
        "Resolve filesystem permissions or open-file errors at the reported paths, then retry."

      _reason ->
        "Resolve the reported filesystem or cleanup error, then retry."
    end)
    |> Enum.uniq()
  end

  defp batch_size(config) do
    size =
      Map.get(
        config || %{},
        :workspace_cleanup_batch_size,
        Application.get_env(:tightbeam, :workspace_cleanup_batch_size, @default_batch_size)
      )

    if is_integer(size) and size > 0,
      do: size,
      else: raise(ArgumentError, "workspace_cleanup_batch_size must be a positive integer")
  end

  defp stuck_attempt_limit(config) do
    limit =
      Map.get(
        config || %{},
        :workspace_cleanup_stuck_attempts,
        Application.get_env(
          :tightbeam,
          :workspace_cleanup_stuck_attempts,
          @default_stuck_attempts
        )
      )

    if is_integer(limit) and limit > 0,
      do: limit,
      else: raise(ArgumentError, "workspace_cleanup_stuck_attempts must be a positive integer")
  end

  defp decoded_report(raw) when is_binary(raw) do
    case JSON.decode(raw) do
      {:ok, %{} = report} ->
        report

      {:ok, _other} ->
        Logger.warning("Workspace cleanup report is not a JSON object")
        %{}

      {:error, reason} ->
        Logger.warning("Workspace cleanup report decoding failed (#{report_json_error(reason)})")
        %{}
    end
  end

  defp decoded_report(_raw), do: %{}

  defp report_json_error({:unexpected_end, _offset}), do: :unexpected_end
  defp report_json_error({:invalid_byte, _offset, _byte}), do: :invalid_byte
  defp report_json_error({:unexpected_sequence, _offset, _bytes}), do: :unexpected_sequence
  defp report_json_error(_reason), do: :invalid_json

  defp recorded_archive?(_db, nil), do: false

  defp recorded_archive?(db, path) do
    match?(
      {:ok, [[1]]},
      DB.query(
        db,
        "SELECT 1 FROM artifacts WHERE state='archived' AND substr(home,1,length(?1)+1)=?1||'/' LIMIT 1",
        [path]
      )
    )
  end

  @doc """
  The losses a retired session's last cleanup run held back, as
  `%{kind, path, detail}` maps; `[]` when nothing is held.
  """
  def held_losses(db, key) do
    db |> stored_report(key) |> losses_on_hold()
  end

  defp losses_on_hold(%{"released" => %{}}), do: []

  defp losses_on_hold(%{"losses" => losses, "blockers" => blockers}) when is_list(losses),
    do: if("uncaptured_work" in blockers, do: losses, else: [])

  defp losses_on_hold(_report), do: []

  @doc """
  Acknowledges the losses currently held for a retired session so the next
  cleanup run may delete them. Returns `{:ok, acknowledged_losses}` or
  `{:error, :nothing_held}`. Acknowledgements are stored by loss key
  (`kind:path`) with who and when, in the cleanup report.
  """
  def acknowledge(db, key, by) do
    result =
      DB.transaction(db, fn txn ->
        with [[raw_report]] <-
               Txn.q(
                 txn,
                 "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1 AND completed=0",
                 [key]
               ),
             stored = decoded_report(raw_report),
             [_ | _] = losses <- losses_on_hold(stored) do
          now = System.system_time(:millisecond)

          entries =
            Enum.map(losses, fn loss ->
              %{"key" => loss_key(loss), "by" => by, "at" => now, "detail" => loss["detail"]}
            end)

          keys = Enum.map(entries, & &1["key"])
          previous = stored |> Map.get("acknowledged", []) |> Enum.reject(&(&1["key"] in keys))
          requeue_in_txn(txn, key, Map.put(stored, "acknowledged", previous ++ entries))

          EventLog.lifecycle_in_txn(
            txn,
            "retired_workspace_loss_acknowledged",
            key,
            JSON.encode!(%{by: by, acknowledged: keys})
          )

          losses
        else
          [] -> []
        end
      end)

    case result do
      {:ok, []} ->
        {:error, :nothing_held}

      {:ok, losses} ->
        kick()
        {:ok, losses}

      {:error, error} ->
        raise error
    end
  end

  defp requeue_in_txn(txn, key, report) do
    report = Map.drop(report, ["stuck", "blocker_streak", "blocker_signature"])

    Txn.q(
      txn,
      "UPDATE retired_workspace_cleanup SET nextAt=0,reason=NULL,report=?2 WHERE sessionKey=?1",
      [key, JSON.encode!(report)]
    )
  end

  defp record_report(db, report) do
    kind =
      if report.status == "completed",
        do: "retired_workspace_cleanup_completed",
        else: "retired_workspace_cleanup_incomplete"

    EventLog.lifecycle(
      db,
      kind,
      report.session_key,
      JSON.encode!(report_summary(report))
    )

    report
  rescue
    error ->
      Logger.warning("workspace cleanup audit failed (#{cleanup_error_class(error)})")
      report
  catch
    kind, reason ->
      Logger.warning("workspace cleanup audit failed: #{kind}: #{inspect(reason)}")
      report
  end

  defp cleanup_blocker_cause(%{reason: "cleanup_command_failed", exit: status})
       when is_integer(status),
       do: "cleanup_command_failed/exit #{status}"

  defp cleanup_blocker_cause(%{reason: "cleanup_runner_timeout", detail: timeout_ms})
       when is_integer(timeout_ms),
       do: "cleanup_runner_timeout/#{timeout_ms}ms"

  defp cleanup_blocker_cause(%{reason: reason})
       when reason in ~w(
         archive_move_failed artifact_missing artifact_parent_not_directory
         artifact_path_spelling_mismatch artifact_path_unrepresentable cleanup_incomplete
         cleanup_result_unconfirmed cleanup_runner_failed cleanup_runner_result_invalid
         cleanup_runner_timeout_invalid directory_remove_failed directory_unavailable
         entry_changed entry_remove_failed linked_worktree_outside mount_boundary workspace_in_use
         retirement_host_unavailable
         retirement_route_changed route_changed symlink_route uncaptured_work
         unrecorded_inventory_unavailable unsupported_newline_path workspace_path_invalid
         workspace_path_unrepresentable workspace_remove_failed workspace_unavailable
       ),
       do: reason

  defp cleanup_blocker_cause(_blocker), do: "unclassified blocker"

  defp cleanup_error_class(%MatchError{term: {:error, error}}) when is_exception(error),
    do: cleanup_error_class(error)

  defp cleanup_error_class(%MatchError{term: result}),
    do: Tightbeam.DBObservation.sqlite_class(result) || "MatchError"

  defp cleanup_error_class(%File.Error{reason: reason}) when is_atom(reason),
    do: Atom.to_string(reason)

  defp cleanup_error_class(error) when is_exception(error), do: inspect(error.__struct__)

  defp cleanup_error_class(reason), do: cleanup_error_class(Exception.normalize(:error, reason))

  defp cleanup_exit_class({reason, {GenServer, :call, _}}), do: cleanup_exit_class(reason)

  defp cleanup_exit_class({error, _stacktrace}) when is_exception(error),
    do: cleanup_error_class(error)

  defp cleanup_exit_class(reason) when reason in [:noproc, :timeout, :shutdown, :killed, :normal],
    do: Atom.to_string(reason)

  defp cleanup_exit_class(_), do: "unclassified reason"

  defp current_route(txn, session_key, host_name, requested_workspace, opts) do
    {session_host, session_state} =
      case Txn.q(txn, "SELECT host, state FROM sessions WHERE sessionKey=?1", [session_key]) do
        [[host, state]] -> {host, state}
        [] -> {nil, nil}
      end

    local_host_name = Tightbeam.Placement.local_host_name()

    registered_hosts =
      Txn.q(txn, "SELECT name, ssh, baseDir, cliBin FROM hosts")
      |> Map.new(fn [name, ssh, base_dir, cli_bin] ->
        {name, %{ssh: ssh, base_dir: base_dir, cli_bin: cli_bin}}
      end)

    local_host =
      Keyword.fetch!(opts, :hosts)
      |> Map.fetch!(local_host_name)

    hosts = Map.put(registered_hosts, local_host_name, local_host)

    host =
      if host_name == local_host_name do
        local_host
      else
        Map.get(registered_hosts, host_name)
      end

    with true <- session_host == host_name,
         true <- session_state == "retired",
         true <- is_map(host),
         expected <- Keyword.fetch!(opts, :host),
         true <- host.ssh == expected.ssh and host.base_dir == expected.base_dir,
         workspace <- Tightbeam.Placement.host_workdir_path(host, session_key),
         true <- Path.expand(workspace) == Path.expand(requested_workspace) do
      {:ok, host, hosts, workspace}
    else
      _ ->
        {:error,
         %{
           reason: "retirement_route_changed",
           session_host: session_host,
           session_state: session_state,
           requested_host: host_name
         }}
    end
  end

  defp protection_plan(db, host_name, host, hosts, workspace, batch) do
    with true <- Path.type(workspace) == :absolute,
         false <- contains_line_break?(workspace) do
      root = Path.expand(workspace)

      db
      |> in_workspace_rows(root, batch)
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        case kept_path(row, host_name, host, hosts, root) do
          nil ->
            {:cont, {:ok, acc}}

          relative ->
            if contains_line_break?(relative) do
              {:halt,
               {:error,
                %{
                  reason: "artifact_path_unrepresentable",
                  artifact_id: row.artifact_id,
                  relative_path: relative
                }}}
            else
              artifact = %{
                artifact_id: row.artifact_id,
                origin_path: row.origin_path,
                relative_path: relative
              }

              {:cont, {:ok, [artifact | acc]}}
            end
        end
      end)
      |> case do
        {:ok, artifacts} ->
          {:ok,
           %{
             artifacts: artifacts,
             paths: artifacts |> Enum.map(& &1.relative_path) |> Enum.uniq() |> Enum.sort()
           }}

        error ->
          error
      end
    else
      _ -> {:error, %{reason: "workspace_path_invalid"}}
    end
  end

  # The in-workspace records whose origin may lie in `root`, a page at a time.
  defp in_workspace_rows(db, root, batch) do
    db
    |> artifact_pages(
      """
      SELECT artifactId, originPath, originHost, originWorkspace
      FROM artifacts WHERE state='in-workspace' AND #{may_lie_in(1)}
      """,
      [root],
      batch
    )
    |> Stream.map(&artifact_row/1)
  end

  # Whether a record's origin may lie in the root bound to parameter `n`: the
  # SQL side of the test; kept_path/5 decides.
  defp may_lie_in(n) do
    """
    (originWorkspace=?#{n} OR originPath=?#{n}
     OR substr(originPath,1,length(?#{n})+1)=?#{n} || '/'
     OR instr(originPath,':' || ?#{n})>0)
    """
  end

  defp artifact_row([artifact_id, origin_path, origin_host, origin_workspace]) do
    %{
      artifact_id: artifact_id,
      origin_path: origin_path,
      origin_host: origin_host,
      origin_workspace: origin_workspace
    }
  end

  # Where in `root` a cleanup of `root` on this route finds the record's file:
  # its path relative to `root`, or nil when the file lies elsewhere, on
  # another route, or nowhere a filesystem names.
  defp kept_path(row, host_name, host, hosts, root) do
    with {:ok, origin_host, origin_path} <- ArtifactOrigins.possible_location(row),
         relative when is_binary(relative) <- relative_inside(origin_path, root),
         true <- is_nil(origin_host) or same_route?(origin_host, host_name, host, hosts) do
      relative
    else
      _ -> nil
    end
  end

  # Artifacts already in custody in this session's archive keep their files
  # there on a later pass: a held workspace archived whole moved its
  # artifacts' custody with it, and a pass cut short between custody batches
  # left some moved and some not.
  defp with_archived_artifacts(db, keep, archive, batch) do
    if is_binary(archive) do
      archived =
        db
        |> artifact_pages(
          "SELECT artifactId, home FROM artifacts WHERE state='archived' AND substr(home,1,length(?1)+1)=?1||'/'",
          [archive],
          batch
        )
        |> Enum.flat_map(fn [id, home] ->
          case relative_inside(home, archive) do
            nil -> []
            relative -> [%{artifact_id: id, origin_path: home, relative_path: relative}]
          end
        end)
        |> Enum.reject(&contains_line_break?(&1.relative_path))

      %{
        artifacts: keep.artifacts ++ archived,
        paths:
          (keep.paths ++ Enum.map(archived, & &1.relative_path)) |> Enum.uniq() |> Enum.sort()
      }
    else
      keep
    end
  end

  # The rows of an artifacts query, in artifactId order, read a page of
  # `batch` rows at a time; each page is its own short read. A later page
  # seeks past the last artifactId read rather than walking the index from
  # its start, so the reads stay linear in the session's artifacts. The
  # query's own parameters come first, then that artifactId and the page size.
  defp artifact_pages(db, sql, params, batch) do
    next = length(params) + 1
    first = "#{sql} ORDER BY artifactId LIMIT ?#{next}"
    later = "#{sql} AND artifactId > ?#{next} ORDER BY artifactId LIMIT ?#{next + 1}"

    Stream.unfold({:next, nil}, fn
      :done ->
        nil

      {:next, after_id} ->
        {:ok, rows} =
          if is_nil(after_id),
            do: DB.query(db, first, params ++ [batch]),
            else: DB.query(db, later, params ++ [after_id, batch])

        case rows do
          [] -> nil
          _ when length(rows) < batch -> {rows, :done}
          _ -> {rows, {:next, rows |> List.last() |> hd()}}
        end
    end)
    |> Stream.concat()
  end

  defp same_route?(origin_host, host_name, target_host, hosts) do
    cond do
      origin_host == host_name ->
        true

      is_binary(target_host.ssh) and origin_host == target_host.ssh ->
        true

      match?(%{ssh: ssh} when is_binary(ssh), Map.get(hosts, origin_host)) ->
        Map.fetch!(hosts, origin_host).ssh == target_host.ssh

      true ->
        false
    end
  end

  defp relative_inside(path, root) do
    expanded = Path.expand(path)
    relative = Path.relative_to(expanded, root)

    if Path.type(relative) == :absolute or relative == ".." or
         String.starts_with?(relative, "../") do
      nil
    else
      relative
    end
  end

  defp execute(
         host,
         workspace,
         keep,
         archive_path,
         runner,
         timeout_ms,
         acknowledged,
         limits,
         run
       ) do
    cond do
      contains_line_break?(workspace) ->
        {:error, %{reason: "workspace_path_unrepresentable"}}

      not (is_integer(timeout_ms) and timeout_ms > 0) ->
        {:error, %{reason: "cleanup_runner_timeout_invalid"}}

      true ->
        script = cleanup_script(Path.expand(workspace), archive_path, timeout_ms, limits, run)

        manifest =
          script_input(
            %{keep: keep.paths, acknowledged: acknowledged},
            Map.get(run, :history) || %{}
          )

        invocation =
          case host.ssh do
            nil ->
              ["sh", "-c", script]

            ssh when is_binary(ssh) and ssh != "" ->
              ["ssh" | @ssh_opts] ++ [ssh, "sh", "-lc", shell_quote(script)]

            _ ->
              nil
          end

        if is_nil(invocation) do
          {:error, %{reason: "retirement_host_unavailable"}}
        else
          response =
            run_bounded(
              runner || (&system_runner/3),
              invocation,
              script,
              manifest,
              timeout_ms,
              Map.get(run, :release_guard)
            )

          {:ok, execution_report(response)}
        end
    end
  end

  # `guard` is {db, key} for a command on a retired session's files: the
  # command marks itself for `key`, so a release waits for it until it ends,
  # even if the process that started it ends first, and then checks the
  # release itself (owner_read/3) before it runs, as a pass does. A release
  # that committed before the mark existed is seen; one after it waits.
  defp run_bounded(runner, invocation, script, manifest, timeout_ms, guard) do
    task =
      Task.Supervisor.async_nolink(Tightbeam.TurnTaskSupervisor, fn ->
        try do
          if released_once_marked?(guard),
            do: {:runner_exception, "workspace cleanup was released"},
            else: {:runner_result, runner.(invocation, script, manifest)}
        rescue
          error ->
            Logger.warning("Workspace cleanup runner failed (#{inspect(error.__struct__)})")
            {:runner_exception, Exception.message(error)}
        catch
          kind, reason ->
            Logger.warning("Workspace cleanup runner failed (#{kind})")
            {:runner_exception, "#{kind}: #{inspect(reason)}"}
        end
      end)

    case Task.yield(task, timeout_ms) do
      {:ok, {:runner_result, response}} ->
        response

      {:ok, {:runner_exception, detail}} ->
        {:runner_exception, detail}

      {:exit, reason} ->
        Logger.warning("Workspace cleanup runner exited (#{cleanup_exit_class(reason)})")
        {:runner_exception, inspect(reason)}

      nil ->
        case Task.shutdown(task, :brutal_kill) do
          {:exit, reason} when reason not in [:normal, :shutdown, :killed] ->
            Logger.warning(
              "Workspace cleanup runner exited after deadline (#{cleanup_exit_class(reason)})"
            )

          {:ok, {:runner_result, {output, status}}}
          when is_binary(output) and is_integer(status) and status != 0 ->
            Logger.warning("Workspace cleanup command failed after deadline (exit #{status})")

          _ ->
            :ok
        end

        {:runner_timeout, timeout_ms}
    end
  end

  defp released_once_marked?(nil), do: false

  defp released_once_marked?({db, key}) do
    mark(key)

    owner_read(
      db,
      "SELECT 1 FROM retired_workspace_cleanup WHERE sessionKey=?1 AND NOT (#{@not_released})",
      [key]
    ) != []
  end

  defp execution_report({output, status}) when is_binary(output) and is_integer(status) do
    {removed, errors, done, diagnostics, losses} = parse_output(output)

    command_errors =
      if status == 0, do: [], else: [%{reason: "cleanup_command_failed", exit: status}]

    confirmation_errors =
      if done in [0, 1], do: [], else: [%{reason: "cleanup_result_unconfirmed"}]

    incomplete_errors =
      if done == 1 and errors == [], do: [%{reason: "cleanup_incomplete"}], else: []

    blockers = errors ++ command_errors ++ confirmation_errors ++ incomplete_errors

    completed? =
      status == 0 and done == 0 and Enum.all?(errors, &(&1.reason == "artifact_missing"))

    %{
      status: if(completed?, do: "completed", else: "incomplete"),
      removed_count: removed,
      removed_count_complete: done in [0, 1],
      blockers: blockers,
      losses: losses,
      unrecorded: inventory_report(output),
      archive_created: "A" in String.split(output, "\n"),
      held_archived: "H" in String.split(output, "\n"),
      history_moved: "M" in String.split(output, "\n"),
      orphaned_worktrees: orphaned_worktrees(output),
      diagnostics: diagnostics,
      command_exit: status,
      result_confirmed: done in [0, 1]
    }
  end

  defp execution_report({:runner_exception, detail}),
    do: failed_report([], "cleanup_runner_failed", detail)

  defp execution_report({:runner_timeout, timeout_ms}),
    do: failed_report([], "cleanup_runner_timeout", timeout_ms)

  defp execution_report(other),
    do: failed_report([], "cleanup_runner_result_invalid", inspect(other))

  defp parse_output(output) do
    {removed, errors, done, diagnostics, losses} =
      Enum.reduce(String.split(output, "\n", trim: true), {0, [], nil, [], []}, fn line, acc ->
        {removed, errors, done, diagnostics, losses} = acc

        case String.split(line, "\t") do
          ["R"] ->
            {removed + 1, errors, done, diagnostics, losses}

          ["E", reason, hex] ->
            path =
              case decode_path(hex) do
                {:ok, decoded} -> decoded
                :error -> nil
              end

            {removed, [%{reason: reason, path: path} | errors], done, diagnostics, losses}

          ["L", kind, hex, detail] ->
            case decode_path(hex) do
              {:ok, path} ->
                loss = %{kind: kind, path: path, detail: detail}
                {removed, errors, done, diagnostics, [loss | losses]}

              :error ->
                {removed, errors, done, [line | diagnostics], losses}
            end

          [marker] when marker in ["A", "H", "M"] ->
            acc

          ["W", _] ->
            acc

          ["U", _, _, _, _] ->
            acc

          ["DONE", "0"] ->
            {removed, errors, 0, diagnostics, losses}

          ["DONE", "1"] ->
            {removed, errors, 1, diagnostics, losses}

          _ ->
            {removed, errors, done, [line | diagnostics], losses}
        end
      end)

    {removed, errors, done, diagnostics, Enum.sort_by(losses, &loss_key/1)}
  end

  defp orphaned_worktrees(output) do
    for line <- String.split(output, "\n"),
        ["W", hex] <- [String.split(line, "\t")],
        {:ok, path} <- [decode_path(hex)],
        do: path
  end

  defp inventory_report(output) do
    for line <- String.split(output, "\n"),
        ["U", hex, entries, bytes, disposition] <- [String.split(line, "\t")],
        {:ok, path} <- [decode_path(hex)],
        {entries, ""} <- [Integer.parse(entries)],
        {bytes, ""} <- [Integer.parse(bytes)] do
      %{path: path, entries: entries, bytes: bytes, disposition: disposition}
    end
  end

  # The acknowledgement key binds the loss to the scanned state, so work that
  # changes after it was acknowledged is held again.
  @doc false
  def loss_key(%{kind: kind, path: path} = loss),
    do: kind <> ":" <> path <> "@" <> loss_state(Map.get(loss, :detail))

  def loss_key(%{"kind" => kind, "path" => path} = loss),
    do: kind <> ":" <> path <> "@" <> loss_state(Map.get(loss, "detail"))

  defp loss_state(detail) when is_binary(detail) do
    case Regex.run(~r/ state=(\S+)$/, detail) do
      [_, state] -> state
      _ -> ""
    end
  end

  defp loss_state(_), do: ""

  defp decode_path(hex) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, path} ->
        if String.valid?(path),
          do: {:ok, path},
          else: {:ok, "hex:" <> Base.encode16(path, case: :lower)}

      :error ->
        :error
    end
  end

  # Everything whose size grows with the session reaches the script on its
  # standard input, never in its text: the text is one command-line argument,
  # and Linux refuses an argument over 128 KiB (E2BIG) before the script runs
  # a line. Each value is one line behind a one-letter section tag, so no value
  # can be read as another section's. Paths and keys with a line break are
  # refused before they get here; a newline would split a value, so one stops
  # the run rather than go through. The lines sit between BEGIN and an END
  # line that counts them, so the script can tell its input arrived whole (see
  # script_input_reader/0).
  defp script_input(lists, history) do
    sandbox = history[:sandbox] || %{root: "", kept: []}

    [
      {"K", Map.get(lists, :keep, [])},
      {"A", Map.get(lists, :acknowledged, [])},
      {"H",
       history |> Map.get(:entries, []) |> Enum.map(fn {harness, id} -> harness <> " " <> id end)},
      {"S", Enum.map(sandbox.kept, fn {harness, path} -> harness <> " " <> path end)}
    ]
    |> Enum.flat_map(fn {tag, values} ->
      Enum.map(values, fn value ->
        if String.contains?(value, "\n"),
          do: raise(ArgumentError, "cleanup script input value contains a newline")

        [tag, " ", value, "\n"]
      end)
    end)
    |> then(&IO.iodata_to_binary(["BEGIN\n", &1, "END #{length(&1)}\n"]))
  end

  # Reads the script's standard input once and defines `input_values TAG`,
  # which prints that section's values one per line, in order.
  #
  # Over ssh the script runs under `sh -lc`, so the remote login profile runs
  # first on the same standard input; one that reads it would leave the script
  # short lists, and a short keep list removes kept files. Whatever such a
  # reader takes starts at the first line and runs on, so the script stops
  # with exit 65, before it acts, unless BEGIN, every value and the END line
  # that counts them all arrived. A read that ends inside a value can leave a
  # line reading BEGIN first, but never as many lines as END counts.
  defp script_input_reader do
    """
    script_input=$(cat)
    input_lines=$(printf '%s\\n' "$script_input" | sed -n '$=')
    if [ "$(printf '%s\\n' "$script_input" | sed -n '1p')" != BEGIN ] ||
       [ "$(printf '%s\\n' "$script_input" | sed -n '$p')" != "END $((input_lines - 2))" ]; then
      printf 'cleanup input incomplete\\n' >&2
      exit 65
    fi
    input_values() {
      printf '%s\\n' "$script_input" | LC_ALL=C sed -n "s/^$1 //p"
    }
    """
  end

  defp history_variables(history) do
    sandbox = history[:sandbox] || %{root: "", kept: []}

    """
    history_homes=#{shell_quote(Map.get(history, :homes, ""))}
    history_list=$(input_values H)
    history_sandbox=#{shell_quote(sandbox.root)}
    history_kept=$(input_values S)
    history_dir=.tightbeam-harness-history
    history_moved=0
    history_failed=0
    """
  end

  defp history_functions do
    """
    move_history_path() {
      history_rel=$history_harness/${history_path#"$history_home"/}
      history_target=$archive/$history_dir/$history_rel
      if [ -d "$history_path" ] && [ -d "$history_target" ]; then
        cp -a "$history_path/." "$history_target/" && rm -rf "$history_path"
      else
        mkdir -p "${history_target%/*}" && mv "$history_path" "$history_target"
      fi
      if [ "$?" -eq 0 ]; then
        history_moved=1
      else
        emit_error harness_history_move_failed "$history_rel"
        history_failed=1
        had_error=1
      fi
    }

    # The conversation folders in a sandboxed session's private homes. The agent
    # could write there and in the workspace now archived, so its links go first,
    # and folders it closed are opened. On macOS it can also mark a file
    # unchangeable.
    move_sandbox_history() {
      if command -v chflags >/dev/null; then
        find "$history_sandbox" "$archive/$history_dir" \\( -flags +uchg,uappnd -exec chflags -h nouchg,nouappnd {} \\; -o -true \\) -type d ! -perm -700 -exec chmod u+rwx {} \\; 2>/dev/null
      else
        find "$history_sandbox" "$archive/$history_dir" -type d ! -perm -700 -exec chmod u+rwx {} \\; 2>/dev/null
      fi
      find "$history_sandbox/home" "$archive/$history_dir" -type l -exec rm -f {} + 2>/dev/null
      for history_entry in $history_kept; do
        history_harness=${history_entry%% *}
        history_home=$history_sandbox/home/$history_harness
        found=$(find "$history_home" -path "$history_home/${history_entry#* }" -type d -prune 2>/dev/null)
        for history_path in $found; do
          move_history_path
        done
      done
    }

    # Moves a retired session's harness history (Codex rollouts and Claude
    # transcripts of the threads only retired sessions point at) into its
    # archive. Each file moves on its own; a failed one is reported and the
    # rest still move, and the next pass retries it.
    move_history() {
      [ -d "$history_sandbox" ] || history_sandbox=
      if [ -z "$archive" ] || [ -z "$history_list$history_sandbox" ]; then
        printf 'M\n'
        return 0
      fi
      saved_ifs=$IFS
      IFS='
    '
      set -f
      [ -z "$history_sandbox" ] || move_sandbox_history
      for history_entry in $history_list; do
        history_harness=${history_entry%% *}
        history_id=${history_entry#* }
        [ -n "$history_homes" ] || continue
        history_home=$history_homes/$history_harness
        # A thread's rollout files under sessions/, and its transcript and
        # transcript directory under projects/<working directory>/.
        found=$( {
          find "$history_home/sessions" -type f -name "rollout-*-$history_id.jsonl"
          find "$history_home/projects" -mindepth 2 -maxdepth 2 \\( -name "$history_id.jsonl" -o -name "$history_id" \\)
        } 2>/dev/null)
        for history_path in $found; do
          move_history_path
        done
      done
      if [ -n "$history_sandbox" ] && [ "$history_failed" -eq 0 ] && ! rm -rf "$history_sandbox"; then
        emit_error sandbox_remove_failed "$history_sandbox"
        history_failed=1
        had_error=1
      fi
      set +f
      IFS=$saved_ifs
      [ "$history_moved" -eq 0 ] || printf 'A\n'
      [ "$history_failed" -eq 1 ] || printf 'M\n'
    }
    """
  end

  # The history pass for a cleanup that finished (or archived its held
  # workspace) before harness history moved with it.
  defp history_script(archive, history) do
    """
    umask 077
    archive=#{shell_quote(archive)}
    had_error=0
    #{script_input_reader()}
    #{history_variables(history)}
    emit_path() {
      printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'
    }

    emit_error() {
      encoded=$(emit_path "$2")
      printf 'E\t%s\t%s\n' "$1" "$encoded"
    }

    #{history_functions()}
    move_history
    exit "$had_error"
    """
  end

  defp cleanup_script(root, archive_path, timeout_ms, limits, run) do
    history = Map.get(run, :history) || %{}

    """
    #{move_script(timeout_ms)}
    umask 077
    root=#{shell_quote(root)}
    workspace_root=$root
    archive=#{shell_quote(archive_path || "")}
    #{script_input_reader()}
    ack_list=$(input_values A)
    keep_list=$(input_values K)
    loss_hold=0
    scan_only=#{if run.scan_only, do: 1, else: 0}
    archive_held=0
    workspace_archived=0
    inventory_failed=0
    inventory_limits=#{shell_quote(Enum.join(limits, " "))}
    archived_limits=#{shell_quote(limits |> Enum.take(2) |> Kernel.++([0, 0]) |> Enum.join(" "))}
    #{history_variables(history)}
    had_error=0
    unsafe_route=0
    present_keep_list=
    retained_dirs=

    emit_path() {
      printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'
    }

    emit_removed() {
      printf 'R\\n'
    }

    emit_error() {
      encoded=$(emit_path "$2")
      printf 'E\t%s\t%s\n' "$1" "$encoded"
    }

    stat_identity() {
      stat -c '%d:%i' "$1" 2>/dev/null || stat -f '%d:%i' "$1" 2>/dev/null
    }

    is_protected() {
      case "\n$keep_list\n" in
        *"\n$1\n"*) return 0 ;;
        *) return 1 ;;
      esac
    }

    is_retained_directory() {
      case "\n$retained_dirs\n" in
        *"\n$1\n"*) return 0 ;;
        *) return 1 ;;
      esac
    }

    has_protected_descendant() {
      case "\n$keep_list\n" in
        *"\n$1"/*) return 0 ;;
        *) return 1 ;;
      esac
    }

    emit_loss() {
      encoded=$(emit_path "$2")
      printf 'L\\t%s\\t%s\\t%s\\n' "$1" "$encoded" "$3"
    }

    is_acknowledged() {
      case "\n$ack_list\n" in
        *"\n$1:$2\n"*) return 0 ;;
        *) return 1 ;;
      esac
    }

    under_protected() (
      saved_ifs=$IFS
      IFS='
    '
      set -f
      for keep in $keep_list; do
        [ "$keep" = . ] && return 0
        case "$1" in
          "$keep"|"$keep"/*) return 0 ;;
        esac
      done
      return 1
    )

    git_in_repo() {
      git -c safe.directory='*' -C "$repo" "$@"
    }

    git_count() {
      out=$(git_in_repo "$@" 2>/dev/null) || { echo unknown; return; }
      if [ -z "$out" ]; then echo 0; else printf '%s\n' "$out" | awk 'END { print NR }'; fi
    }

    hash_untracked() (
      cd "$repo" || return 1
      # The producer reports a listing failure even when xargs exits successfully.
      { git -c safe.directory='*' ls-files -z --others --exclude-standard || printf 'unknown\\n' >&3; } |
        xargs -0 sh -c '
          for path do
            printf "%s\\000" "$path"
            if [ -L "$path" ]; then
              printf "symlink\\000"
              readlink "./$path" || exit 1
            elif [ -f "$path" ]; then
              printf "file\\000"
              git hash-object --no-filters -- "$path" || exit 1
            elif [ -d "$path" ]; then
              # Git can list an embedded repository as one directory entry.
              # The repository scan checks that directory separately.
              printf "directory"
            else
              exit 1
            fi
            printf "\\000"
          done
        ' sh
    )

    repo_state_bytes() {
      printf '%s\\000' "$head_oid" "$detached"
      git_in_repo for-each-ref || return 1
      printf '%s\\000' "$stash_entries"
      if [ "$bare" -eq 0 ]; then
        git_in_repo status --porcelain -z --untracked-files=no || return 1
        # Hash HEAD-to-index and index-to-worktree separately, including when one
        # change would cancel the other in a single HEAD-to-worktree diff.
        git_in_repo diff --cached --binary --no-ext-diff --no-textconv -- || return 1
        git_in_repo diff --binary --no-ext-diff --no-textconv -- || return 1
        hash_untracked || return 1
      fi
    }

    hash_repo_state() {
      # Keep the byte stream out of shell variables. Send failures around the
      # pipeline on fd 3 so a hash of partial input can never authorize removal.
      { { repo_state_bytes || printf 'unknown\\n' >&3; } | git hash-object --stdin; } 3>&1
    }

    # A remote counts as durable unless its URL is a local path inside the
    # workdir being removed (or a local path that cannot be resolved).
    remote_is_inside() {
      url=$1
      case "$url" in
        file://*) url=${url#file://} ;;
        /*) ;;
        *://*) return 1 ;;
        *:*) return 1 ;;
      esac
      case "$url" in
        /*) abs=$url ;;
        *) abs=$repo/$url ;;
      esac
      [ -e "$abs" ] || return 0
      abs=$(realpath "$abs" 2>/dev/null) || return 0
      case "$abs" in
        "$scan_root_real"|"$scan_root_real"/*) return 0 ;;
      esac
      return 1
    }

    # A linked worktree's .git file names its repository by absolute path. When
    # the workdir was moved (to another host's base directory, or into its
    # archive) that path names the old location. Find the same repository at
    # the longest suffix of that path that exists under the scanned root.
    # The test git itself applies before it treats a directory as a repository.
    is_git_directory() {
      [ -f "$1/HEAD" ] || [ -L "$1/HEAD" ] || return 1
      [ -d "$1/objects" ] || [ -f "$1/commondir" ] || return 1
      [ -d "$1/refs" ] || [ -f "$1/commondir" ]
    }

    moved_git_dir() (
      rest=${1#/}
      while :; do
        case "$rest" in
          */*) rest=${rest#*/} ;;
          *) exit 1 ;;
        esac
        candidate=$scan_root/$rest
        if [ -f "$candidate/HEAD" ] && { [ -f "$candidate/commondir" ] || [ -d "$candidate/objects" ]; }; then
          printf '%s\\n' "$candidate"
          exit 0
        fi
      done
    )

    # A linked worktree outside the workspace, of a repository inside it,
    # stops working if the repository moves; the report names the repository.
    # Uses $repo and $rel of the repository being scanned.
    report_outside_worktree() {
      common=$(git_in_repo rev-parse --git-common-dir 2>/dev/null) || common=
      case "$common" in
        ""|/*) ;;
        *) common=$repo/$common ;;
      esac
      common_real=$(CDPATH= cd -P "$common" 2>/dev/null && pwd -P) || common_real=
      case "$common_real" in
        "$scan_root_real"/*)
          printf '%s\n' "$1" | sed -n 's/^worktree //p' | while IFS= read -r tree; do
            case "$tree" in
              "$scan_root"|"$scan_root"/*|"$scan_root_real"|"$scan_root_real"/*) continue ;;
            esac
            if [ -e "$tree" ]; then
              printf 'X\t%s\n' "$(emit_path "$rel")"
              break
            fi
          done
          ;;
      esac
    }

    # Prints one L line when the repository holds work that no durable remote has.
    # The line carries a digest of the repository state; an acknowledgement is
    # bound to that digest, so changed work needs a fresh acknowledgement.
    # Runs in a subshell so a repository's git environment stays with it.
    scan_one_repo() (
      repo=$1
      rel=$2
      bare=$3
      export GIT_CEILING_DIRECTORIES=${repo%/*}
      if under_protected "$rel"; then
        # A recorded artifact keeps its repository, but a move into the
        # archive still breaks an outside worktree of it. In the archive it
        # has already moved, and a kept repository is never removed.
        [ "$archive_held" -eq 0 ] && command -v git >/dev/null 2>&1 &&
          report_outside_worktree "$(git_in_repo worktree list --porcelain 2>/dev/null)"
        return 0
      fi
      if ! command -v git >/dev/null 2>&1; then
        is_acknowledged git "$rel@" || emit_loss git "$rel" "git unavailable; repository state unknown"
        return 0
      fi
      if [ "$bare" -eq 0 ] && [ -f "$repo/.git" ] && [ ! -L "$repo/.git" ]; then
        gitdir=$(sed -n '1s/^gitdir: //p' "$repo/.git")
        case "$gitdir" in
          ""|/*) ;;
          *) gitdir=$repo/$gitdir ;;
        esac
        if [ -n "$gitdir" ] && [ ! -d "$gitdir" ]; then
          if gitdir=$(moved_git_dir "$gitdir"); then
            export GIT_DIR="$gitdir" GIT_WORK_TREE="$repo"
          else
            # Its repository, and the commits in it, no longer exist. The
            # unrecorded-file inventory covers its files; the report names it.
            printf 'W\t%s\n' "$(emit_path "$rel")"
            return 0
          fi
        fi
      fi
      durable=
      local_remotes=
      for remote in $(git -c safe.directory='*' -C "$repo" remote 2>/dev/null); do
        url=$(git -c safe.directory='*' -C "$repo" remote get-url "$remote" 2>/dev/null) || url=
        if remote_is_inside "$url"; then
          local_remotes="${local_remotes:+$local_remotes,}$remote"
        else
          durable="$durable --remotes=$remote"
        fi
      done
      head_oid=$(git_in_repo rev-parse -q --verify HEAD 2>/dev/null) || head_oid=
      worktrees=$(git_in_repo worktree list --porcelain 2>/dev/null) || {
        emit_loss git "$rel" "Git worktree list unavailable; repository state unknown"
        return 0
      }
      report_outside_worktree "$worktrees"
      # Include detached HEADs of all linked worktrees, including those outside
      # the workdir. Git's bare worktree record omits HEAD itself.
      detached=$(printf '%s\\n' "$worktrees" | awk '/^HEAD / { head = $2 } /^detached/ { print head }')
      if [ "$bare" -eq 1 ] && [ -n "$head_oid" ] && ! git_in_repo symbolic-ref -q HEAD >/dev/null 2>&1; then
        detached="$head_oid $detached"
      fi
      detached=$(printf '%s\\n' $detached | sort -u)
      not_args=
      [ -z "$durable" ] || not_args="--not $durable"
      # Every local branch tip (with or without an upstream), every tag and every
      # detached HEAD is tested for reachability from the durable remote refs.
      unpushed=$(git_in_repo rev-list --count --branches --tags $head_oid $detached $not_args 2>/dev/null) || unpushed=unknown
      unpushed_refs=
      if [ "$unpushed" != 0 ]; then
        for ref in $(git_in_repo for-each-ref --format='%(refname)' refs/heads refs/tags 2>/dev/null) $detached; do
          if [ -n "$(git_in_repo rev-list -n 1 "$ref" $not_args 2>/dev/null)" ]; then
            case "$ref" in
              refs/*) label=${ref#refs/} ;;
              *) label=detached:$ref ;;
            esac
            unpushed_refs="${unpushed_refs:+$unpushed_refs,}$label"
          fi
        done
      fi
      # Git requires a worktree argument for stash list even though the list
      # only reads the shared stash reflog, which a bare repo can also have.
      if stash_entries=$(git_in_repo --work-tree="$repo" stash list --format='%H %gd' 2>/dev/null); then
        stashes=$(printf '%s\\n' "$stash_entries" | awk 'NF { count++ } END { print count + 0 }')
      else
        stashes=unknown
      fi
      modified=0
      untracked=0
      if [ "$bare" -eq 0 ]; then
        modified=$(git_count status --porcelain --untracked-files=no)
        untracked=$(git_count ls-files --others --exclude-standard)
      fi
      if [ "$unpushed" = 0 ] && [ "$stashes" = 0 ] && [ "$modified" = 0 ] && [ "$untracked" = 0 ]; then
        return 0
      fi
      repo_state=unknown
      if [ "$stashes" != unknown ]; then
        repo_state=$(hash_repo_state 2>/dev/null) || repo_state=unknown
      fi
      case "$repo_state" in
        ""|*unknown*) repo_state=unknown ;;
        *) is_acknowledged git "$rel@$repo_state" && return 0 ;;
      esac
      detail="unpushed_commits=$unpushed stashes=$stashes modified=$modified untracked=$untracked"
      [ -z "$unpushed_refs" ] || detail="$detail unpushed_refs=$unpushed_refs"
      if [ "$stashes" != 0 ] && [ "$stashes" != unknown ]; then
        stash_names=$(printf '%s\\n' "$stash_entries" | awk '{print $2}' | paste -sd, -)
        [ -z "$stash_names" ] || detail="$detail stash_entries=$stash_names"
      fi
      [ "$bare" -eq 0 ] || detail="$detail bare=1"
      [ -z "$local_remotes" ] || detail="$detail workdir_remotes=$local_remotes"
      emit_loss git "$rel" "$detail state=$repo_state"
    )

    # Read-only. Prints one L line per unacknowledged loss: git work trees and
    # bare repositories carrying commits on no durable remote ref, stashes,
    # uncommitted changes or untracked files.
    scan_losses() {
      export GIT_OPTIONAL_LOCKS=0
      scan_root=$root
      scan_root_real=$(CDPATH= cd -P "$root" 2>/dev/null && pwd -P) || scan_root_real=$root
      while IFS= read -r gitpath; do
        [ -n "$gitpath" ] || continue
        # A .git directory git cannot open (empty, or without HEAD) is not a
        # repository; the unrecorded-file inventory covers its files.
        if [ -d "$gitpath" ] && [ ! -L "$gitpath" ] && ! is_git_directory "$gitpath"; then
          continue
        fi
        repo=${gitpath%/.git}
        if [ "$repo" = "$root" ]; then rel=.; else rel=${repo#"$root"/}; fi
        scan_one_repo "$repo" "$rel" 0
      done <<GITPATHS
    $(find "$root" -name .git \\( -type d -o -type f \\) -prune -print 2>/dev/null)
    GITPATHS
      while IFS= read -r headpath; do
        [ -n "$headpath" ] || continue
        dir=${headpath%/HEAD}
        [ -d "$dir/objects" ] && [ -d "$dir/refs" ] || continue
        [ "$(git -c safe.directory='*' -C "$dir" rev-parse --is-bare-repository 2>/dev/null)" = true ] || continue
        if [ "$dir" = "$root" ]; then rel=.; else rel=${dir#"$root"/}; fi
        scan_one_repo "$dir" "$rel" 1
      done <<BAREPATHS
    $(find "$root" -name .git -prune -o -type f -name HEAD -print 2>/dev/null)
    BAREPATHS
    }

    scan_unrecorded() {
      printf '%s\\000%s' "$keep_list" "$ack_list" |
        python3 -c #{shell_quote(@inventory_script)} "$root" "$archive" $inventory_limits
    }

    #{history_functions()}
    # Whether every directory in the tree is on one filesystem, so a copy and
    # removal of the tree can never reach into a nested mount.
    tree_on_one_device() {
      tree_device=$(device_id "$1") || return 1
      ! find "$1" -xdev -type d -exec sh -c 'stat -c %d "$@" 2>/dev/null || stat -f %d "$@"' sh {} + |
        grep -qvx "$tree_device"
    }

    # The first path inside the tree that a running process on this host uses:
    # its working directory, its executable, an open file, or a path among
    # its arguments. Linux answers from /proc, other hosts from lsof and ps.
    # A host with neither cannot rule a process out, so the tree counts as in
    # use and "." is printed. Prints nothing, and fails, when nothing uses it.
    workspace_in_use() (
      cd / || exit 0
      use_root=$1
      use_real=$(CDPATH= cd -P "$use_root" 2>/dev/null && pwd -P) || use_real=$use_root
      # The paths reach awk through its environment, not its arguments: some
      # awks rewrite their own arguments in place, so "a=<path>" would show up
      # in ps as the path itself and the check would find its own awk.
      inside='BEGIN { a = ENVIRON["use_root"]; b = ENVIRON["use_real"] } $0 == a || $0 == b || index($0, a "/") == 1 || index($0, b "/") == 1 { print; exit }'
      export use_root use_real
      if [ -d /proc/self/fd ] && [ -r /proc/self/cmdline ]; then
        used=$(find /proc -mindepth 2 -maxdepth 3 ! -path "/proc/$$/*" \\( -path '/proc/[0-9]*/cwd' -o -path '/proc/[0-9]*/exe' -o -path '/proc/[0-9]*/fd/*' \\) \\( -lname "$use_root" -o -lname "$use_root/*" -o -lname "$use_real" -o -lname "$use_real/*" \\) -print 2>/dev/null | head -n 1)
        if [ -n "$used" ]; then
          used=$(readlink "$used" 2>/dev/null) || used=.
        else
          for cmdline in /proc/[0-9]*/cmdline; do
            [ "$cmdline" != "/proc/$$/cmdline" ] || continue
            used=$(tr '\\000' '\\n' < "$cmdline" 2>/dev/null | awk "$inside")
            [ -z "$used" ] || break
          done
        fi
      elif command -v lsof >/dev/null 2>&1 && open_files=$(lsof -n -P -w -Fn 2>/dev/null) && [ -n "$open_files" ]; then
        used=$( { printf '%s\\n' "$open_files" | sed -n 's/^n//p'; ps -axww -o command= 2>/dev/null | tr ' ' '\\n'; } |
                awk "$inside")
      else
        used=.
      fi
      [ -n "$used" ] || exit 1
      case "$used" in
        "$use_root"/*) used=${used#"$use_root"/} ;;
        "$use_real"/*) used=${used#"$use_real"/} ;;
        "$use_root"|"$use_real") used=. ;;
      esac
      printf '%s\\n' "$used"
    )

    exact_keep_path() (
      set +f
      keep_path=$1
      [ "$keep_path" = . ] && return 0
      parent_rel=
      rest=$keep_path
      while [ -n "$rest" ]; do
        case "$rest" in
          */*) component=\${rest%%/*}; rest=\${rest#*/}; has_more=1 ;;
          *) component=$rest; rest=; has_more=0 ;;
        esac
        [ -n "$component" ] || return 1
        parent="$root\${parent_rel:+/$parent_rel}"
        [ ! -L "$parent" ] || return 2
        [ -d "$parent" ] || return 1
        found=0
        for entry in "$parent"/* "$parent"/.[!.]* "$parent"/..?*; do
          [ -e "$entry" ] || [ -L "$entry" ] || continue
          if [ "\${entry##*/}" = "$component" ]; then
            found=1
            break
          fi
        done
        [ "$found" -eq 1 ] || return 1
        parent_rel=\${parent_rel:+$parent_rel/}$component
        if [ "$has_more" -eq 1 ]; then
          [ ! -L "$root/$parent_rel" ] || return 2
          [ -d "$root/$parent_rel" ] || return 1
        fi
      done
      return 0
    )

    verify_route() {
      [ ! -L "$root" ] || return 1
      [ "$(stat_identity "$root")" = "$root_id" ] || return 1
      [ "$(pwd -P)" = "$expected_dir" ]
    }

    cleanup_dir() (
      dir_rel=$1
      if [ -n "$dir_rel" ]; then
        [ ! -L "$root/$dir_rel" ] || { emit_error symlink_route "$dir_rel"; exit 1; }
        cd -P "$root/$dir_rel" 2>/dev/null || { emit_error directory_unavailable "$dir_rel"; exit 1; }
        expected_dir="$root_real/$dir_rel"
      else
        cd -P "$root" 2>/dev/null || { emit_error workspace_unavailable .; exit 1; }
        expected_dir=$root_real
      fi

      [ "$(pwd -P)" = "$expected_dir" ] || { emit_error route_changed "$dir_rel"; exit 1; }
      current_id=$(stat_identity .) || { emit_error directory_unavailable "$dir_rel"; exit 1; }
      [ "${current_id%%:*}" = "$root_device" ] || { emit_error mount_boundary "$dir_rel"; exit 1; }
      local_failed=0

      for name in * .[!.]* ..?*; do
        [ -e "$name" ] || [ -L "$name" ] || continue
        child_rel=${dir_rel:+$dir_rel/}$name
        newline='
    '
        case "$name" in
          *"$newline"*)
            emit_error unsupported_newline_path "path contains a newline"
            local_failed=1
            continue
            ;;
        esac

        if is_protected "$child_rel"; then
          continue
        elif has_protected_descendant "$child_rel" || is_retained_directory "$child_rel"; then
          if [ -L "$name" ]; then
            emit_error symlink_route "$child_rel"
            local_failed=1
          elif [ -d "$name" ]; then
            if cleanup_dir "$child_rel"; then :; else local_failed=1; fi
          else
            emit_error artifact_parent_not_directory "$child_rel"
            local_failed=1
          fi
        elif [ -L "$name" ]; then
          if verify_route && rm -f "./$name"; then
            emit_removed "$child_rel"
          else
            emit_error entry_remove_failed "$child_rel"
            local_failed=1
          fi
        elif [ -d "$name" ]; then
          child_id=$(stat_identity "$name") || child_id=
          if [ -z "$child_id" ] || [ "${child_id%%:*}" != "$root_device" ]; then
            emit_error mount_boundary "$child_rel"
            local_failed=1
          elif cleanup_dir "$child_rel"; then
            if verify_route && [ ! -L "$name" ] &&
                 [ "$(stat_identity "$name")" = "$child_id" ] && rmdir "./$name" 2>/dev/null; then
              emit_removed "$child_rel"
            else
              emit_error directory_remove_failed "$child_rel"
              local_failed=1
            fi
          else
            local_failed=1
          fi
        elif [ -e "$name" ]; then
          if verify_route && rm -f "./$name"; then
            emit_removed "$child_rel"
          else
            emit_error entry_remove_failed "$child_rel"
            local_failed=1
          fi
        else
          emit_error entry_changed "$child_rel"
          local_failed=1
        fi
      done

      [ "$local_failed" -eq 0 ]
    )

    # A workspace present beside its archive is a move cut short, whether a
    # copy whose source removal failed or was interrupted: it is finished
    # first, so the workspace is never judged apart from what already moved.
    if [ "$scan_only" -eq 0 ] && [ -n "$archive" ] && [ -d "$archive" ] && [ ! -L "$archive" ] &&
       [ -d "$root" ] && [ ! -L "$root" ]; then
      outside_worktrees=$(scan_losses | sed -n 's/^X[[:space:]]//p')
      if [ -n "$outside_worktrees" ]; then
        for outside_hex in $outside_worktrees; do
          printf 'E\tlinked_worktree_outside\t%s\n' "$outside_hex"
        done
        printf 'DONE\t1\n'
        exit 2
      elif in_use=$(workspace_in_use "$root"); then
        emit_error workspace_in_use "$in_use"
        printf 'DONE\t1\n'
        exit 2
      elif ! tree_on_one_device "$root"; then
        emit_error mount_boundary .
        printf 'DONE\t1\n'
        exit 2
      elif ! move_workspace "$workspace_root" "$archive"; then
        emit_error archive_move_failed "$archive"
        printf 'DONE\t1\n'
        exit 2
      fi
    fi

    # A workspace gone with its archive present moved there, whether or not
    # that move was recorded: it is scanned and cleaned in the archive exactly
    # as in the workspace, so held work stays held until acknowledged.
    if [ ! -e "$root" ] && [ ! -L "$root" ] && [ -n "$archive" ] && [ -d "$archive" ]; then
      root=$archive
      archive_held=1
      inventory_limits=$archived_limits
    fi

    if [ ! -e "$root" ] && [ ! -L "$root" ]; then
      saved_ifs=$IFS
      IFS='
    '
      set -f
      for keep in $keep_list; do emit_error artifact_missing "$keep"; done
      set +f
      IFS=$saved_ifs
      [ "$scan_only" -eq 1 ] || move_history
      if [ "$had_error" -eq 0 ]; then
        printf 'DONE\\t0\\n'
        exit 0
      fi
      printf 'DONE\\t1\\n'
      exit 2
    fi

    if [ ! -d "$root" ] || [ -L "$root" ]; then
      emit_error workspace_unavailable .
      had_error=1
    else
      root_real=$(CDPATH= cd -P "$root" 2>/dev/null && pwd -P)
      root_id=$(stat_identity "$root") || root_id=
      if [ -z "$root_real" ] || [ -z "$root_id" ] || [ "$root_real" = / ]; then
        emit_error workspace_unavailable .
        had_error=1
      else
        root_device=${root_id%%:*}
        saved_ifs=$IFS
        newline='
    '
        IFS=$newline
        set -f
        for keep in $keep_list; do
          if [ ! -e "$root/$keep" ] && [ ! -L "$root/$keep" ]; then
            emit_error artifact_missing "$keep"
          else
            present_keep_list="${present_keep_list:+$present_keep_list$newline}$keep"
            exact_keep_path "$keep"
            keep_status=$?
            case "$keep_status" in
              0) ;;
              2) emit_error symlink_route "$keep"; had_error=1; unsafe_route=1 ;;
              *) emit_error artifact_path_spelling_mismatch "$keep"; had_error=1; unsafe_route=1 ;;
            esac
          fi
        done
        set +f
        IFS=$saved_ifs
        keep_list=$present_keep_list
        if [ "$archive_held" -eq 1 ] && { [ -e "$root/$history_dir" ] || [ -L "$root/$history_dir" ]; }; then
          keep_list="${keep_list:+$keep_list$newline}$history_dir"
        fi

        if [ "$unsafe_route" -eq 0 ]; then
          scan_output=$(scan_losses)
          outside_worktrees=$(printf '%s\n' "$scan_output" | sed -n 's/^X[[:space:]]//p')
          scan_output=$(printf '%s\n' "$scan_output" | grep -v '^X' || :)
          # A repository a linked worktree outside still uses is neither
          # removed nor moved, with or without losses or an acknowledgement.
          if [ -n "$outside_worktrees" ] && [ "$scan_only" -eq 0 ]; then
            for outside_hex in $outside_worktrees; do
              printf 'E\tlinked_worktree_outside\t%s\n' "$outside_hex"
            done
            loss_hold=1
            had_error=1
          fi
          if inventory_output=$(scan_unrecorded); then
            inventory_keep=$(printf '%s\\n' "$inventory_output" | sed -n 's/^K[[:space:]]//p')
            retained_dirs=$(printf '%s\\n' "$inventory_output" | sed -n 's/^D[[:space:]]//p')
          else
            emit_error unrecorded_inventory_unavailable .
            had_error=1
            loss_hold=1
            inventory_failed=1
          fi
          inventory_report=$(printf '%s\\n' "$inventory_output" | grep -v '^[KD]' || :)
          if [ -n "$inventory_report" ]; then
            scan_output=$(printf '%s\\n%s' "$scan_output" "$inventory_report")
          fi
          if [ -n "$inventory_keep" ] && [ "$loss_hold" -eq 0 ]; then
            keep_list=$(printf '%s\\n%s' "$keep_list" "$inventory_keep")
          fi
          [ -z "$scan_output" ] || printf '%s\n' "$scan_output"
          if [ "$scan_only" -eq 1 ]; then
            if [ "$had_error" -eq 0 ]; then
              printf 'DONE\t0\n'
              exit 0
            fi
            printf 'DONE\t1\n'
            exit 2
          fi
          loss_output=$(printf '%s\n' "$scan_output" | grep '^L' || :)
          if [ -n "$loss_output" ]; then
            saved_ifs=$IFS
            IFS='
    '
            set -f
            for loss_line in $loss_output; do
              loss_kind=$(printf '%s' "$loss_line" | cut -f2)
              loss_hex=$(printf '%s' "$loss_line" | cut -f3)
              printf 'E\tuncaptured_work\t%s\n' "$(emit_path "$loss_kind:")$loss_hex"
            done
            set +f
            IFS=$saved_ifs
            loss_hold=1
            had_error=1
            # Held work leaves the base directory whole: everything moves into
            # the archive, where it stays held until captured or acknowledged.
            # A repository another checkout outside depends on stays in place.
            if [ "$archive_held" -eq 1 ]; then
              printf 'H\n'
            elif [ "$inventory_failed" -eq 0 ] && [ -n "$archive" ]; then
              if [ -n "$outside_worktrees" ]; then
                :
              elif in_use=$(workspace_in_use "$root"); then
                # A running process works in it; it moves once nothing does.
                emit_error workspace_in_use "$in_use"
              elif ! tree_on_one_device "$root"; then
                emit_error mount_boundary .
              elif move_workspace "$workspace_root" "$archive"; then
                printf 'H\n'
                workspace_archived=1
              else
                emit_error archive_move_failed "$archive"
              fi
            fi
          fi
        fi

        if [ "$unsafe_route" -eq 0 ] && [ "$loss_hold" -eq 0 ] && ! is_protected .; then
          if cleanup_dir ""; then :; else had_error=1; fi
        fi

        if [ -z "$keep_list" ] && [ -z "$retained_dirs" ] && [ "$had_error" -eq 0 ]; then
          if [ ! -L "$root" ] && [ "$(stat_identity "$root")" = "$root_id" ] &&
             rmdir "$root" 2>/dev/null; then
            emit_removed .
          else
            emit_error workspace_remove_failed .
            had_error=1
          fi
        fi
      fi
    fi

    if [ "$had_error" -eq 0 ] && [ -n "$archive" ] &&
       { [ -n "$keep_list" ] || [ -n "$retained_dirs" ]; }; then
      if move_workspace "$workspace_root" "$archive"; then
        printf 'A\\n'
      else
        emit_error archive_move_failed "$archive"
        had_error=1
      fi
    fi

    if [ "$scan_only" -eq 0 ] &&
       { [ "$had_error" -eq 0 ] || [ "$workspace_archived" -eq 1 ] || [ "$archive_held" -eq 1 ]; }; then
      move_history
    fi

    if [ "$had_error" -eq 0 ]; then
      printf 'DONE\\t0\\n'
      exit 0
    else
      printf 'DONE\t1\n'
      exit 2
    fi
    """
  end

  defp contains_line_break?(value),
    do: String.contains?(value, "\n") or String.contains?(value, "\r")

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
