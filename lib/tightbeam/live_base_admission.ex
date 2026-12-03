defmodule Tightbeam.LiveBaseAdmission do
  @moduledoc false
  require Logger
  alias Tightbeam.{LiveBaseGuard, Schema}

  defmodule Refusal do
    defexception [:message]
  end

  # Reread before a handoff/write. This remains an observation, not a public
  # permission flag. The eventual DB owner retains its own context and must
  # also recheck inside migration.
  def revalidate!(previous) do
    current =
      prepare!(
        previous.base,
        [payload_root: previous.payload_root, transition: previous.transition],
        previous
      )

    if current.files != previous.files and current.manifest_problem == :mismatch,
      do: refuse!("payload_manifest_mismatch before write")

    fields = [
      :base,
      :payload_root,
      :files,
      :marker,
      :stamp,
      :identity,
      :manifest_status,
      :manifest_observation,
      :manifest_problem,
      :decision
    ]

    unless Map.take(current, fields) == Map.take(previous, fields),
      do: refuse!("admission inputs changed before write")

    current
  end

  # DB-owner call after successful migrations. Schema rows come from that
  # owner's connection; file publication is not claimed atomic with SQLite.
  def publish_marker!(previous, rows) do
    :ok = validate_owned_files!(previous)

    unless rows == [[hd(Schema.guard_compatible_stamps())]],
      do: refuse!("schema migration did not reach the current target stamp")

    marker = %{"format" => "tightbeam-build-owner/v1", "buildIdentity" => previous.identity}
    path = Path.join(previous.base, "build-owner.json")

    unless previous.marker == marker do
      temporary = path <> ".tmp-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

      {:ok, :ok} =
        File.open(temporary, [:write, :exclusive, :binary], fn file ->
          :ok = IO.binwrite(file, JSON.encode!(marker))
          :file.sync(file)
        end)

      :ok = File.rename(temporary, path)
    end

    decision =
      checked!(
        LiveBaseGuard.admit_build(previous.base, previous.identity, marker, :existing, nil)
      )

    %{previous | marker: marker, stamp: rows, decision: decision, transition: nil}
  end

  def validate_owned_files!(previous) do
    unless canonical!(previous.base) == previous.base and
             canonical!(previous.payload_root) == previous.payload_root,
           do: refuse!("guard paths changed after admission")

    files = payload_files!(previous.payload_root)

    {manifest, diagnostic} = observed_manifest!(previous.payload_root, files)

    unless same_payload_observation?(previous, files, manifest) do
      if diagnostic, do: warn_manifest(diagnostic)
      refuse!("payload changed after admission")
    end

    path = Path.join(previous.base, "build-owner.json")

    marker =
      case File.lstat(path) do
        {:error, :enoent} ->
          :absent

        {:ok, %{type: :regular}} ->
          path |> File.read!() |> LiveBaseGuard.decode_marker() |> checked!()

        other ->
          refuse!("invalid marker file: #{inspect(other)}")
      end

    unless marker == previous.marker, do: refuse!("marker changed after admission")
    :ok
  end

  # Options name immutable inputs, never a verified/admitted Boolean. The
  # manifest cannot choose the observed file set. No base writes occur here.
  def prepare!(base, options), do: prepare!(base, options, nil)

  defp prepare!(base, options, previous) do
    base = canonical!(Path.expand(base))
    payload = canonical!(Keyword.fetch!(options, :payload_root))
    files = payload_files!(payload)
    {manifest, diagnostic} = observed_manifest!(payload, files)

    # Reread the payload after the first observation: a set that changed under
    # us is dirt to report, not a race to serialize away.
    observed = payload_files!(payload)
    {current_manifest, current_diagnostic} = observed_manifest!(payload, observed)

    unless observed == files and current_manifest == manifest do
      if diagnostic, do: warn_manifest(diagnostic)

      if current_diagnostic && current_diagnostic != diagnostic,
        do: warn_manifest(current_diagnostic)

      refuse!("payload changed during admission")
    end

    warn_unverified? =
      if previous do
        diagnostic != nil and not same_payload_observation?(previous, files, manifest)
      else
        manifest.status == :unverified
      end

    if warn_unverified?, do: warn_manifest(diagnostic)

    identity = manifest.identity

    marker_path = Path.join(base, "build-owner.json")

    marker =
      case File.lstat(marker_path) do
        {:error, :enoent} ->
          :absent

        {:ok, %{type: :regular}} ->
          marker_path |> File.read!() |> LiveBaseGuard.decode_marker() |> checked!()

        other ->
          refuse!("invalid marker file: #{inspect(other)}")
      end

    state = observe_base!(base, marker)

    database = Path.join(base, "state.db")

    transition =
      case Keyword.get(options, :transition) do
        nil ->
          nil

        bytes when is_binary(bytes) ->
          bytes
          |> LiveBaseGuard.decode_transition()
          |> checked!()
          |> Map.update!("base", &canonical!/1)

        _ ->
          refuse!("transition must be exact serialized input")
      end

    source_marker =
      case marker do
        :absent ->
          :absent

        %{"buildIdentity" => source} when source != identity ->
          marker

        _ ->
          nil
      end

    transition =
      if transition == nil and state == :existing and source_marker != nil and
           manifest.status == :verified and
           (source_marker == :absent or
              Tightbeam.LiveBaseRelease.automatic_transition_candidate?(payload)) do
        stamp = read_schema_stamp!(database)

        case Tightbeam.LiveBaseRelease.automatic_transition(
               payload,
               base,
               identity,
               stamp,
               source_marker
             ) do
          {:ok, generated} -> generated
          :none -> nil
        end
      else
        transition
      end

    admission = checked!(LiveBaseGuard.admit_build(base, identity, marker, state, transition))
    stamp = qualify_readonly!(database, state, admission)

    %{
      base: base,
      transition: Keyword.get(options, :transition),
      decision: admission,
      stamp: stamp,
      identity: manifest.identity,
      payload_root: payload,
      files: files,
      marker: marker,
      manifest_status: manifest.status,
      manifest_observation: manifest.observation,
      manifest_problem: manifest.problem
    }
  end

  defp observed_manifest!(payload, files) do
    actual = checked!(LiveBaseGuard.generate_manifest(files))["buildIdentity"]
    path = Path.join(payload, "build-manifest.json")

    case File.lstat(path) do
      {:error, :enoent} ->
        unverified_manifest(actual, :missing, :missing)

      {:error, reason} ->
        unreadable_manifest(actual, reason)

      {:ok, %{type: :regular}} ->
        read_manifest!(path, files, actual)

      {:ok, %{type: :symlink}} ->
        case File.stat(path) do
          {:ok, %{type: :regular}} ->
            read_manifest!(path, files, actual)

          {:error, reason} when reason in [:eacces, :eperm] ->
            unreadable_manifest(actual, reason)

          other ->
            refuse!("invalid build manifest file: #{inspect(other)}")
        end

      {:ok, %{type: type}} ->
        refuse!("invalid build manifest file: #{inspect(type)}")
    end
  end

  defp read_manifest!(path, files, actual) do
    case File.read(path) do
      {:ok, bytes} ->
        observation = {:readable, digest(bytes)}

        case JSON.decode(bytes) do
          {:ok, manifest} ->
            case LiveBaseGuard.verify_manifest(manifest, files) do
              {:ok, identity} ->
                {%{status: :verified, identity: identity, observation: observation, problem: nil},
                 nil}

              {:error, reason} ->
                unverified_manifest(
                  actual,
                  observation,
                  :mismatch,
                  verification_diagnostic(reason)
                )
            end

          {:error, reason} ->
            unverified_manifest(actual, observation, :mismatch, decode_diagnostic(reason))
        end

      {:error, reason} ->
        unreadable_manifest(actual, reason)
    end
  end

  defp verification_diagnostic(%{code: "payload_manifest_mismatch"}),
    do: "payload_manifest_mismatch"

  defp verification_diagnostic(%{code: "invalid_payload_files"}), do: "invalid_payload_files"
  defp verification_diagnostic(_reason), do: "manifest_verification_failed"

  defp decode_diagnostic({:unexpected_end, _offset}), do: "manifest_json_unexpected_end"
  defp decode_diagnostic({:invalid_byte, _offset, _byte}), do: "manifest_json_invalid_byte"

  defp decode_diagnostic({:unexpected_sequence, _offset, _bytes}),
    do: "manifest_json_unexpected_sequence"

  defp decode_diagnostic(_reason), do: "invalid_manifest_json"

  defp unreadable_manifest(identity, reason) do
    unverified_manifest(
      identity,
      {:unreadable, reason},
      :unreadable,
      "manifest_file_unreadable: #{reason}"
    )
  end

  defp unverified_manifest(identity, observation, problem, diagnostic \\ nil) do
    {%{status: :unverified, identity: identity, observation: observation, problem: problem},
     diagnostic}
  end

  defp same_payload_observation?(previous, files, manifest) do
    files == previous.files and manifest.identity == previous.identity and
      manifest.status == previous.manifest_status and
      manifest.observation == previous.manifest_observation and
      manifest.problem == previous.manifest_problem
  end

  defp warn_manifest(nil) do
    Logger.warning("build identity could not be verified from build-manifest.json")
  end

  defp warn_manifest(diagnostic) do
    Logger.warning(
      "build identity could not be verified from build-manifest.json (#{diagnostic})"
    )
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  # Onboarding, CLI provisioning and launchers write neighboring files before
  # first boot. Only the DB and marker determine whether history already exists.
  # Do not inspect neighboring entries. Their validation belongs to their owners.
  # lstat keeps a dangling DB link from being mistaken for an absent database.
  defp observe_base!(base, marker) do
    case File.lstat(Path.join(base, "state.db")) do
      {:error, :enoent} when marker == :absent ->
        :new_empty

      {:error, :enoent} ->
        :existing

      {:ok, _} ->
        :existing

      other ->
        refuse!("invalid persistent database: #{inspect(other)}")
    end
  end

  defp qualify_readonly!(path, state, admission) do
    case File.lstat(path) do
      {:error, :enoent} when state == :new_empty ->
        :fresh

      {:ok, %{type: :regular}} ->
        rows = read_schema_stamp!(path)
        :ok = Schema.qualify_guard_stamp!(admission, rows)
        rows

      other ->
        refuse!("invalid persistent database: #{inspect(other)}")
    end
  end

  defp read_schema_stamp!(path) do
    with_readonly_db(path, &Tightbeam.DB.run_query(&1, "SELECT shape FROM schema_stamp", []))
  end

  @doc false
  def read_existing_state(base, read) do
    path = Path.join(base, "state.db")

    case File.lstat(path) do
      {:error, :enoent} -> :absent
      _existing -> {:ok, with_readonly_db(path, read)}
    end
  end

  # A read-only connection cannot checkpoint or write the database or WAL.
  # Refuse symlinked sidecars before opening, including the SHM it may create.
  defp with_readonly_db(path, read) do
    alias Exqlite.Sqlite3

    for file <- [path, path <> "-wal", path <> "-shm", path <> "-journal"] do
      case File.lstat(file) do
        {:ok, %{type: :regular}} -> :ok
        {:error, :enoent} -> :ok
        other -> raise "schema inspection file refused: #{inspect(other)}"
      end
    end

    {:ok, conn} = Sqlite3.open(path, mode: :readonly)

    try do
      read.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  def payload_files!(root) do
    Tightbeam.LiveBasePayload.files!(root)
  rescue
    error -> refuse!(Exception.message(error))
  end

  # Resolve existing ancestors, including aliases of a not-yet-created base.
  # Bound link traversal; do not create any missing component.
  def canonical!(path), do: canonical!(Path.expand(path), 40)
  defp canonical!(_path, 0), do: refuse!("excessive path links")
  defp canonical!("/", _remaining), do: "/"

  defp canonical!(path, remaining) do
    parent = canonical!(Path.dirname(path), remaining - 1)
    resolved = Path.join(parent, Path.basename(path))

    case File.lstat(resolved) do
      {:ok, %{type: :symlink}} ->
        target = File.read_link!(resolved)
        canonical!(Path.expand(target, parent), remaining - 1)

      {:ok, _} ->
        resolved

      {:error, :enoent} ->
        resolved

      other ->
        refuse!("unreadable path: #{inspect(other)}")
    end
  end

  defp checked!({:ok, value}), do: value

  defp checked!({:error, %{code: "build_transition_required"}}) do
    refuse!(
      "build_transition_required: the build identity does not match a recorded owner for this database. " <>
        "No migration was applied. Use TIGHTBEAM_LIVE_BASE_TRANSITION to explicitly authorize the intended build transition."
    )
  end

  defp checked!({:error, reason}), do: refuse!(inspect(reason))
  defp refuse!(message), do: raise(Refusal, message: message)
end
