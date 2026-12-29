defmodule Tightbeam.ArtifactBlobStore do
  @moduledoc false
  use GenServer
  require Logger

  alias Tightbeam.{ArtifactArchive, ArtifactBlobTombstone, ErrorDiagnostic}

  @gib 1024 * 1024 * 1024
  @default_floor_bytes 10 * @gib
  @default_floor_percent 10
  @full_notice_interval_ms 24 * 60 * 60 * 1000

  def options(base_dir, overrides \\ []) do
    archive = Tightbeam.WorkspaceCleanup.archive_root(%{ssh: nil, base_dir: base_dir})
    archive = Path.expand(archive)
    match = fn name, default -> Application.get_env(:tightbeam, name, default) end

    options =
      Keyword.merge(
        [
          name: __MODULE__,
          root: match.(:artifact_blob_root, Path.join(Path.dirname(archive), "artifact-blobs")),
          secondary_roots: secondary_roots(),
          budget_bytes: match.(:artifact_blob_budget_bytes, nil),
          floor_bytes: match.(:artifact_blob_free_floor_bytes, nil),
          floor_percent: match.(:artifact_blob_free_floor_percent, nil)
        ],
        overrides
      )

    root = options |> Keyword.fetch!(:root) |> Path.expand()

    if root == archive or String.starts_with?(root, archive <> "/") or
         String.starts_with?(archive, root <> "/"),
       do: raise(ArgumentError, "artifact blob root must be outside the archive tree")

    Keyword.put(options, :root, root)
  end

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  def begin_upload(store, opts \\ []), do: GenServer.call(store, {:begin_upload, opts}, :infinity)
  def append(store, upload, bytes), do: GenServer.call(store, {:append, upload, bytes}, :infinity)
  def finish(store, upload), do: GenServer.call(store, {:finish, upload}, :infinity)
  def abort(store, upload), do: GenServer.call(store, {:abort, upload})

  def tombstone(store, digest, who, reason),
    do: GenServer.call(store, {:tombstone, digest, who, reason}, :infinity)

  def capacity(store), do: GenServer.call(store, :capacity)

  def secondary_roots, do: Application.get_env(:tightbeam, :artifact_blob_secondary_roots, [])

  def inspect_blob(root, digest, limit, roots \\ secondary_roots()) do
    with {:ok, path} <- Tightbeam.ArtifactBlobPath.resolve(blob_path(root, digest), roots) do
      ArtifactArchive.read_local(path, limit, fn file, blob ->
        if blob.sha256 == digest do
          {:ok, blob}
        else
          {:ok, 0} = :file.position(file, :bof)

          case ArtifactBlobTombstone.probe(file, digest) do
            :content -> {:ok, blob}
            result -> result
          end
        end
      end)
    end
  end

  @impl true
  def init(opts) do
    root = Keyword.fetch!(opts, :root)
    staging = Path.join(root, "staging")

    case File.ls(staging) do
      {:ok, names} -> Enum.each(names, &File.rm!(Path.join(staging, &1)))
      {:error, :enoent} -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "list staging", path: staging
    end

    used =
      ["blobs/*/*", "quarantine/*"]
      |> Enum.flat_map(&Path.wildcard(Path.join(root, &1)))
      |> Enum.sum_by(fn path ->
        # Relocated bytes remain in the logical budget. A dangling link consumes
        # only its own directory-entry bytes and must not prevent store startup.
        case File.stat(path) do
          {:ok, stat} -> stat.size
          {:error, :enoent} -> File.lstat!(path).size
          {:error, reason} -> raise File.Error, reason: reason, action: "stat blob", path: path
        end
      end)

    state =
      %{
        root: root,
        staging: staging,
        secondary_roots: Keyword.get(opts, :secondary_roots, secondary_roots()),
        used: used,
        staged: 0,
        budget: Keyword.get(opts, :budget_bytes),
        floor_bytes: opts[:floor_bytes],
        floor_percent: opts[:floor_percent],
        disk_space: Keyword.get(opts, :disk_space, &disk_space/1),
        uploads: %{},
        db: Keyword.get(opts, :db),
        clock: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end),
        full_notice: nil
      }

    {:ok, %{state | full_notice: load_full_notice(state)}}
  end

  @impl true
  def handle_call({:begin_upload, opts}, {caller, _}, state) do
    state =
      if state.full_notice, do: observe_recovery(state, measure_capacity(state)), else: state

    upload = Process.monitor(caller)

    entry = %{
      expected: Keyword.get(opts, :expected_sha),
      artifact: Keyword.get(opts, :artifact),
      allow_unpinned: Keyword.get(opts, :allow_unpinned, false),
      hash: :crypto.hash_init(:sha256),
      size: 0,
      staged: 0,
      file: nil,
      path: nil,
      out_of_space: false
    }

    {:reply, {:ok, upload}, put_in(state.uploads[upload], entry)}
  end

  def handle_call({:append, upload, bytes}, _from, state) do
    entry = Map.fetch!(state.uploads, upload)

    entry = %{
      entry
      | hash: :crypto.hash_update(entry.hash, bytes),
        size: entry.size + byte_size(bytes)
    }

    case append_bytes(state, entry, bytes) do
      {:ok, state, entry} ->
        {:reply, :ok, put_in(state.uploads[upload], entry)}

      {:error, reason, state, entry} ->
        {:reply, {:error, reason}, put_in(state.uploads[upload], entry)}
    end
  end

  def handle_call({:finish, upload}, _from, state) do
    {entry, state} = pop_in(state.uploads[upload])
    Process.demonitor(upload, [:flush])
    digest = entry.hash |> :crypto.hash_final() |> Base.encode16(case: :lower)
    {result, state, entry} = finish_upload(state, entry, digest)
    {state, _} = discard_stage(state, entry)
    {:reply, result, state}
  end

  def handle_call({:abort, upload}, _from, state) do
    Process.demonitor(upload, [:flush])
    {:reply, :ok, cleanup(state, upload)}
  end

  def handle_call({:tombstone, digest, who, reason}, _from, state) do
    if is_binary(digest) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest) and
         is_binary(who) and is_binary(reason) and reason != "" do
      path = blob_path(state.root, digest)

      case inspect_blob(state.root, digest, 0, state.secondary_roots) do
        {:error, {:tombstoned, metadata}} ->
          {:reply, {:ok, metadata}, state}

        {:ok, %{sha256: ^digest, size: size, home: home}} ->
          metadata = %{
            "who" => who,
            "when" => state.clock.(),
            "why" => reason,
            "sha256" => digest,
            "size" => size
          }

          case ArtifactBlobTombstone.write(path, metadata) do
            :ok ->
              marker_size = File.stat!(path).size
              state = %{state | used: state.used - size + marker_size}

              case remove_secondary(path, home, digest, state.secondary_roots) do
                :ok ->
                  {:reply, {:ok, metadata}, state}

                {:error, reason} ->
                  {:reply, {:error, {:tombstoned_secondary_cleanup_failed, home, reason}}, state}
              end

            error ->
              {:reply, error, state}
          end

        {:ok, _} ->
          {:reply, {:error, :blob_hash_mismatch}, state}

        error ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :invalid_tombstone_input}, state}
    end
  end

  def handle_call(:capacity, _from, state) do
    result = measure_capacity(state)
    {:reply, result, observe_recovery(state, result)}
  end

  defp remove_secondary(path, path, _digest, _roots), do: :ok

  defp remove_secondary(_path, home, digest, roots) do
    with {:ok, target} <- Tightbeam.ArtifactBlobPath.secondary_target(home, roots),
         {:ok, %{sha256: ^digest}} <- ArtifactArchive.read_local(target, 0),
         :ok <- File.rm(target) do
      :ok
    else
      {:ok, _mismatched} -> {:error, :blob_hash_mismatch}
      error -> error
    end
  end

  @impl true
  def handle_info({:DOWN, upload, :process, _, _}, state), do: {:noreply, cleanup(state, upload)}

  defp append_bytes(state, %{out_of_space: true} = entry, _bytes), do: {:ok, state, entry}

  defp append_bytes(state, entry, bytes) do
    with {:ok, capacity} <- measure_capacity(state),
         true <-
           capacity.used_bytes + capacity.staged_bytes + byte_size(bytes) <=
             capacity.effective_limit_bytes,
         {:ok, entry} <- open_stage(state, entry) do
      case :file.write(entry.file, bytes) do
        :ok ->
          length = byte_size(bytes)

          {:ok, %{state | staged: state.staged + length},
           %{entry | staged: entry.staged + length}}

        {:error, :enospc} = error ->
          stop_staging(state, entry, error)

        {:error, reason} ->
          {state, entry} = discard_stage(state, entry)
          {:error, reason, state, entry}
      end
    else
      false -> stop_staging(state, entry)
      {:error, :enospc} = error -> stop_staging(state, entry, error)
      {:error, reason} -> {:error, reason, state, entry}
    end
  end

  defp stop_staging(state, entry, error) do
    log_file_result(error, "stage artifact upload")
    stop_staging(state, entry)
  end

  defp stop_staging(state, entry) do
    {state, entry} = discard_stage(state, entry)
    {:ok, state, %{entry | out_of_space: true}}
  end

  defp open_stage(_state, %{file: file} = entry) when not is_nil(file), do: {:ok, entry}

  defp open_stage(state, entry) do
    name = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    path = Path.join(state.staging, name)

    with :ok <- File.mkdir_p(state.staging),
         {:ok, file} <- File.open(path, [:write, :binary, :raw, :exclusive]) do
      case File.chmod(path, 0o600) do
        :ok ->
          {:ok, %{entry | file: file, path: path}}

        error ->
          log_file_result(File.close(file), "close artifact staging file")
          log_file_result(File.rm(path), "remove artifact staging file")
          error
      end
    end
  end

  defp finish_upload(state, entry, digest) do
    cond do
      entry.expected && entry.expected != digest ->
        {{:error, {:sha_mismatch, entry.expected, digest}}, state, entry}

      true ->
        case inspect_blob(state.root, digest, 0, state.secondary_roots) do
          {:ok, %{sha256: ^digest, size: size}} when size == entry.size ->
            {{:ok, pin(entry, digest)}, state, entry}

          {:ok, _different} ->
            if entry.out_of_space,
              do: no_capacity(state, entry, digest),
              else: publish(state, entry, digest, :replace)

          {:error, {:tombstoned, _metadata}} ->
            if entry.out_of_space,
              do: no_capacity(state, entry, digest),
              else:
                publish(
                  state,
                  entry,
                  digest,
                  {:restore, File.stat!(blob_path(state.root, digest)).size}
                )

          {:error, :enoent} ->
            if entry.out_of_space,
              do: no_capacity(state, entry, digest),
              else: publish(state, entry, digest, :new)

          {:error, reason} ->
            {{:error, reason}, state, entry}
        end
    end
  end

  defp publish(state, entry, digest, mode) do
    path = blob_path(state.root, digest)

    with {:ok, capacity} <- measure_capacity(state),
         true <- capacity.free_bytes >= capacity.free_floor_bytes,
         {:ok, entry} <- open_stage(state, entry) do
      with :ok <- :file.sync(entry.file),
           :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- install_blob(state.root, entry.path, path, mode) do
        {{:ok, pin(entry, digest)},
         %{state | used: state.used + entry.staged - replaced_tombstone_size(mode)},
         %{entry | path: nil}}
      else
        {:error, :enospc} = error -> no_capacity(state, entry, digest, error)
        {:error, reason} -> {{:error, reason}, state, entry}
      end
    else
      false -> no_capacity(state, entry, digest)
      {:error, :enospc} = error -> no_capacity(state, entry, digest, error)
      {:error, reason} -> {{:error, reason}, state, entry}
    end
  end

  defp replaced_tombstone_size({:restore, size}), do: size
  defp replaced_tombstone_size(_mode), do: 0

  defp install_blob(_root, stage, path, {:restore, _size}), do: File.rename(stage, path)
  defp install_blob(_root, stage, path, :new), do: File.rename(stage, path)

  defp install_blob(root, stage, path, :replace) do
    directory = Path.join(root, "quarantine")
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    quarantine = Path.join(directory, Path.basename(path) <> "-" <> suffix)

    with :ok <- File.mkdir_p(directory),
         :ok <- File.ln(path, quarantine) do
      case File.rename(stage, path) do
        :ok ->
          Logger.warning(
            "replaced corrupt artifact blob #{Path.basename(path)}; kept at #{quarantine}"
          )

          :ok

        error ->
          log_file_result(File.rm(quarantine), "remove artifact quarantine file")
          error
      end
    end
  end

  defp no_capacity(state, entry, digest, error) do
    log_file_result(error, "publish artifact upload")
    no_capacity(state, entry, digest)
  end

  defp no_capacity(state, entry, digest) do
    {state, entry} = discard_stage(state, entry)

    capacity = measure_capacity(state)
    state = notify_full(state, entry, digest, capacity)

    result =
      if entry.allow_unpinned do
        {:ok, %{pin(entry, digest) | custody: "unpinned"}}
      else
        case capacity do
          {:ok, capacity} -> {:error, {:capacity, capacity}}
          error -> error
        end
      end

    {result, state, entry}
  end

  defp observe_recovery(%{full_notice: %{size: size}} = state, {:ok, capacity}) do
    if capacity.used_bytes + capacity.staged_bytes + size <= capacity.effective_limit_bytes and
         capacity.free_bytes > capacity.free_floor_bytes,
       do: clear_full_notice(state),
       else: state
  end

  defp observe_recovery(state, _capacity), do: state

  defp notify_full(%{db: nil} = state, _entry, _digest, _capacity), do: state

  defp notify_full(state, entry, digest, {:ok, capacity}) do
    at = state.clock.()

    if is_nil(state.full_notice) or at - state.full_notice.at >= @full_notice_interval_ms do
      artifact = entry.artifact || "sha256:" <> digest

      prompt =
        "Artifact content capture refused: #{artifact} (#{entry.size} bytes). " <>
          "Artifact store full: used #{capacity.used_bytes} bytes versus effective limit " <>
          "#{capacity.effective_limit_bytes} bytes; volume free #{capacity.free_bytes} bytes " <>
          "versus floor #{capacity.free_floor_bytes} bytes. " <>
          "Free space, move data to a second drive, or, with the user's yes, adjust " <>
          "TIGHTBEAM_ARTIFACT_BLOB_BUDGET_BYTES / TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_BYTES / " <>
          "TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_PERCENT. Raising the budget allows more blobs; " <>
          "lowering the free floor permits using more of the volume."

      result =
        notice_transaction(state, fn txn ->
          # Same user-contact Main selection as the instance-wide auth blocker notice.
          case Tightbeam.DB.Txn.q(txn, """
               SELECT sessionKey,ownerUserId FROM sessions
               WHERE kind='main' AND state='active'
               ORDER BY ownerUserId,sessionKey LIMIT 1
               """) do
            [[key, owner]] ->
              Tightbeam.Wakes.schedule_in_txn(txn, %{
                session_key: key,
                owner_user_id: owner,
                origin: "process:tightbeam",
                prompt: prompt,
                due_at: at,
                class: "blocker"
              })

              notice = %{at: at, size: entry.size}

              Tightbeam.DB.Txn.q(
                txn,
                """
                INSERT INTO org_settings(key,value,updatedAt) VALUES(?1,?2,?3)
                ON CONFLICT(key) DO UPDATE SET value=excluded.value,updatedAt=excluded.updatedAt
                """,
                [notice_key(state), JSON.encode!(notice), at]
              )

              notice

            [] ->
              Logger.warning(prompt <> " No active Main session available.")
              false
          end
        end)

      case result do
        {:ok, %{at: _} = notice} -> %{state | full_notice: notice}
        _ -> state
      end
    else
      state
    end
  end

  defp notify_full(state, _entry, _digest, _capacity), do: state

  defp notice_key(state), do: "artifact_blob_full_notice:" <> state.root

  defp load_full_notice(%{db: nil}), do: nil

  defp load_full_notice(state) do
    case notice_transaction(state, fn txn ->
           case Tightbeam.DB.Txn.q(txn, "SELECT value FROM org_settings WHERE key=?1", [
                  notice_key(state)
                ]) do
             [[value]] ->
               %{"at" => at, "size" => size} = JSON.decode!(value)
               %{at: at, size: size}

             [] ->
               nil
           end
         end) do
      {:ok, notice} -> notice
      _ -> nil
    end
  end

  defp clear_full_notice(%{db: nil} = state), do: %{state | full_notice: nil}

  defp clear_full_notice(state) do
    case notice_transaction(state, fn txn ->
           Tightbeam.DB.Txn.q(txn, "DELETE FROM org_settings WHERE key=?1", [notice_key(state)])
         end) do
      {:ok, _} -> %{state | full_notice: nil}
      _ -> state
    end
  end

  # Notification failure must never replace the capture refusal or kill other uploads.
  defp notice_transaction(state, fun) do
    try do
      case Tightbeam.DB.transaction(state.db, fun) do
        {:ok, _} = result ->
          result

        {:error, cause} = error ->
          Logger.warning(
            "Artifact store full notice persistence failed (#{notice_error_summary(cause)}); will retry on refusal"
          )

          error
      end
    rescue
      cause ->
        Logger.warning(
          "Artifact store full notice persistence raised (#{notice_error_summary(cause)}); will retry on refusal"
        )

        {:error, :notice_failed}
    catch
      kind, cause ->
        Logger.warning(
          "Artifact store full notice persistence #{notice_caught_summary(kind, cause)}; will retry on refusal"
        )

        {:error, :notice_failed}
    end
  end

  defp notice_error_summary(%MatchError{} = cause), do: ErrorDiagnostic.safe_log_summary(cause)

  defp notice_error_summary(%Tightbeam.DB.Error{} = cause),
    do: ErrorDiagnostic.safe_log_summary(cause)

  defp notice_error_summary(cause), do: Tightbeam.DB.audit_failure_summary(cause)

  defp notice_caught_summary(
         :exit,
         {{%{__exception__: true} = cause, stack}, {GenServer, :call, _}}
       )
       when is_list(stack),
       do: "exit #{notice_error_summary(cause)}"

  defp notice_caught_summary(:exit, {cause, {GenServer, :call, _}}),
    do: ErrorDiagnostic.log_summary(:exit, cause)

  defp notice_caught_summary(kind, cause), do: ErrorDiagnostic.log_summary(kind, cause)

  defp pin(entry, digest), do: %{custody: "pinned", sha256: digest, size: entry.size}

  defp cleanup(state, upload) do
    case pop_in(state.uploads[upload]) do
      {nil, state} -> state
      {entry, state} -> elem(discard_stage(state, entry), 0)
    end
  end

  defp discard_stage(state, %{file: nil} = entry), do: {state, entry}

  defp discard_stage(state, entry) do
    log_file_result(File.close(entry.file), "close artifact staging file")
    if entry.path, do: log_file_result(File.rm(entry.path), "remove artifact staging file")

    {%{state | staged: state.staged - entry.staged}, %{entry | file: nil, path: nil, staged: 0}}
  end

  defp log_file_result(:ok, _operation), do: :ok

  defp log_file_result({:error, reason}, operation) do
    Logger.warning("Could not #{operation} (#{reason}): #{:file.format_error(reason)}")
  end

  defp measure_capacity(state) do
    with {:ok, total, free} <- state.disk_space.(existing_directory(state.root)) do
      floor = free_floor(state, total)
      disk_limit = state.used + state.staged + max(free - floor, 0)
      effective = if is_nil(state.budget), do: disk_limit, else: min(state.budget, disk_limit)

      {:ok,
       %{
         used_bytes: state.used,
         staged_bytes: state.staged,
         free_bytes: free,
         free_floor_bytes: floor,
         effective_limit_bytes: effective
       }}
    end
  end

  # By default a small disk keeps a share of itself free rather than a fixed
  # amount it may never have. Configured values replace the default; with both
  # set, the larger applies.
  defp free_floor(%{floor_bytes: nil, floor_percent: nil}, total),
    do: min(@default_floor_bytes, div(total * @default_floor_percent, 100))

  defp free_floor(state, total),
    do: max(state.floor_bytes || 0, div(total * (state.floor_percent || 0), 100))

  defp existing_directory(path) do
    case File.stat(path) do
      {:ok, %{type: :directory}} ->
        path

      {:error, reason} = error when reason != :enoent ->
        log_file_result(error, "stat artifact storage directory")
        existing_directory(Path.dirname(path))

      _ ->
        existing_directory(Path.dirname(path))
    end
  end

  defp disk_space(root) do
    # Resolve the executable before the shell handles redirection so a missing
    # df still raises an executable lookup error instead of returning status 127.
    df = System.find_executable("df") || :erlang.error(:enoent)

    with {output, 0} <-
           System.cmd("/bin/sh", ["-c", "exec \"$@\" 2>/dev/null", "df", df, "-Pk", root],
             env: [{"LC_ALL", "C"}]
           ),
         [_, total, free] <- Regex.run(~r/\s+(\d+)\s+\d+\s+(\d+)\s+\d+%\s/, output) do
      {:ok, String.to_integer(total) * 1024, String.to_integer(free) * 1024}
    else
      {_output, status} ->
        Logger.warning(
          "Artifact filesystem capacity unavailable (df_exit): exit status #{status}"
        )

        {:error, :artifact_filesystem_capacity_unavailable}

      nil ->
        Logger.warning(
          "Artifact filesystem capacity unavailable (df_decode): unexpected df output"
        )

        {:error, :artifact_filesystem_capacity_unavailable}
    end
  end

  defp blob_path(root, digest), do: Path.join([root, "blobs", binary_part(digest, 0, 2), digest])
end
