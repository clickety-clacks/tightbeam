defmodule Tightbeam.Placement do
  @moduledoc """
  Placement mechanics (spec §Placement) — the ONE module that knows hosts
  exist. Everything else addresses identity; this module turns a host NAME
  into an adapter command, a delivered shared home, and an allow/deny answer.

  Hosts are DB ROWS behind the org's DB owner — the serialization seam — written
  by `assimilate` through `register_host/3` and read back as name =>
  %{ssh: destination-or-nil, base_dir: path, cli_bin: path-or-nil,
  toolchain_dirs: ordered-paths-when-configured}
  (host-registry-v1). `gateway.json` stays a FILE — the CLI reads it
  before any DB exists. The gateway's own machine is under its
  REAL hostname (`local_host_name/0`; ssh: nil) — never under an indexical
  like "local", because the org's vocabulary must match the operator's
  ("spawn on host-a" has to resolve on host-a, including on host-a itself). Which
  machine is local is carried by `ssh: nil`, not by a special name. Host
  names are what archetype `where` lists and session rows refer to; the ssh
  destination is how to reach one. WHY a host set contains what it does is
  the operator's statute — nothing here hardcodes a topology.

  Four responsibilities, each a pure-ish function:

  1. `resolve/2` — the CONSTITUTIONAL check (set membership of data against
     data, no rule engine): a spawn/tune host must be a member of the
     archetype's `where` AND a configured host. Nil host resolves to the
     FIRST element of `where` (deterministic; richer choice — least-loaded,
     failover — is a resolver rail, later). Denials return the map Dispatch
     expects (%{code: ...}), citing what was denied and the allowed set, so
     agents learn the law by hitting it.

  2. `adapter_opts/2` — build Acp.Adapter start opts for a placement key
     {harness, "shared", host}. A harness may also allocate session-scoped worker keys.
     - local: exactly the previous behavior (local binary path, local home
       from Homes.project, env in the local Port).
     - remote: cmd is SSH-WRAPPED — ["ssh", dest, "exec", "env", "K=V"...,
       binary] — because a remote process ignores the local Port env, ALL
       agent env (harness home var, PATH with the
       remote cli_bin) is embedded in the remote command line. The home var
       points at the REMOTE home path (remote base_dir). stderr_path stays
       LOCAL and unchanged: the Conn's `sh -c '... 2>>log'` wraps the ssh
       client, so remote stderr rides the ssh connection into the local log.
       The CLI uses the advertised URL and session credential from each session's
       marker. The launcher leaves explicit endpoint settings unset; the org token
       is never placed in remote env.

  3. `deliver_home/3` — materialize the generic `{harness, machine}` home on
     the session's host. Regeneration owns only the rails artifact, projection
     manifest, and baseline skills; every harness-owned byte survives.
     It never reads, removes, copies, links, or writes the credential file.

     `materialize_identity/4` separately projects elected skills into the
     exact session cwd and writes the reserved git exclusion only when that
     cwd is itself a repository checkout.
     Shell execution goes through an injectable runner (`:sh` opt, default
     System.cmd) so tests capture command lines instead of running ssh.

  4. `move_workdir/4` — carry a session's durable scratch when placement
     changes. Local copies use File.cp_r!; remote legs use gateway-originated
     rsync, and remote→remote stages through the gateway because rsync's
     source-host hop is unsupported. Missing source means a fresh session;
     every other failure is returned so the caller can refuse the host write
     rather than silently strand memory.

  Failure posture: deliver_home raising fails the adapter start, which the
  AdapterCoordinator already treats as a failed start (backoff, circuit) —
  an unreachable host degrades exactly like a dead adapter, per spec.
  """

  require Logger

  alias Tightbeam.{
    AdminProjection,
    Archetypes,
    Credentials,
    DB,
    Harness,
    HarnessHealth,
    Homes,
    Identity,
    Org,
    Rails,
    StateResources
  }

  import Bitwise

  defmodule Refusal do
    @moduledoc "A placement refusal that synchronous and turn boundaries can relay by name."
    @enforce_keys [:code, :host, :harness, :message]
    defexception [:code, :host, :harness, :message]
  end

  defmodule RemoteWorkspaceSetupError do
    @moduledoc "Remote workspace setup failed before the prompt was sent."
    @enforce_keys [:host, :exit_status]
    defexception [:host, :exit_status]

    @impl true
    def message(%{host: host, exit_status: code}) do
      "Tightbeam couldn't prepare the remote workspace on #{host} (exit #{code}). The prompt wasn't sent."
    end
  end

  # Non-interactive, bounded ssh everywhere placement reaches out: a dead or
  # misconfigured host must fail in seconds with a reason, never hang on TCP
  # timeouts or an invisible password prompt.
  @ssh_opts ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]

  @typedoc "A configured host. ssh: nil marks the reserved local host."
  @type host_config :: %{
          required(:ssh) => String.t() | nil,
          required(:base_dir) => String.t(),
          optional(:cli_bin) => String.t() | nil,
          optional(:toolchain_dirs) => [String.t()]
        }

  @typedoc "Adapter key. `shared` is placement-scoped; harnesses may also have private session keys."
  @type adapter_key :: {harness :: atom(), archetype :: String.t(), host :: String.t()}

  @doc false
  def placement_adapter_key({harness, identity, host}) do
    case Tightbeam.Sandbox.parse_identity(identity) do
      {slot, _session_key} -> {harness, slot, host}
      nil -> {harness, "shared", host}
    end
  end

  @hosts_ddl """
  CREATE TABLE IF NOT EXISTS hosts (
    name          TEXT PRIMARY KEY,
    ssh           TEXT,
    baseDir       TEXT NOT NULL,
    cliBin        TEXT,
    adapterBinDir TEXT
  )
  """

  @harness_env_overlays_ddl """
  CREATE TABLE IF NOT EXISTS harness_env_overlays (
    host    TEXT NOT NULL,
    harness TEXT NOT NULL,
    name    TEXT NOT NULL,
    value   TEXT NOT NULL,
    setBy   TEXT NOT NULL,
    setAt   INTEGER NOT NULL,
    PRIMARY KEY (host, harness, name)
  )
  """

  @host_toolchain_dirs_ddl """
  CREATE TABLE IF NOT EXISTS host_toolchain_dirs (
    host     TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    dir      TEXT NOT NULL,
    setBy    TEXT NOT NULL,
    setAt    INTEGER NOT NULL,
    PRIMARY KEY (host, position)
  )
  """

  @posix_path ["/usr/local/bin", "/usr/bin", "/bin"]

  @env_name ~r/^[A-Z_][A-Z0-9_]*$/

  @doc "Create the placement schema."
  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ DB) do
    with :ok <- DB.execute(db, @hosts_ddl),
         :ok <- DB.execute(db, @harness_env_overlays_ddl),
         do: DB.execute(db, @host_toolchain_dirs_ddl)
  end

  @doc """
  The known hosts map with the gateway's own machine always present under
  `local_host_name/0` (ssh: nil, base_dir = the gateway's base_dir).

  ONE source: the `hosts` table, written only by `register_host/3` — what
  `assimilate` records through. Then the gateway's own entry, which nothing may
  redefine. `base_dir` is still an argument because that own entry IS the
  gateway's base_dir; it no longer says where the registry lives.

  There was a second source until 2026-07-28: a `TIGHTBEAM_HOSTS` env var merged
  in ON TOP of the registry, so a stale env entry silently won over what
  assimilate had just written for the same name, and the gateway then dialled a
  different ssh destination than the one it had reported installing. Removed —
  two stores for one fact is the same defect as the four base_dir resolvers.
  """
  @spec hosts(String.t(), DB.server()) :: %{optional(String.t()) => host_config()}
  def hosts(base_dir, db \\ DB) do
    configured =
      db
      |> registered_hosts()
      |> Map.put(local_host_name(), %{ssh: nil, base_dir: base_dir, cli_bin: nil})

    Enum.reduce(registered_toolchain_dirs(db), configured, fn {host, dirs}, acc ->
      case Map.fetch(acc, host) do
        {:ok, host_config} ->
          Map.put(acc, host, Map.put(host_config, :toolchain_dirs, dirs))

        :error ->
          Logger.warning("ignoring toolchain directories for unknown host #{host}")
          acc
      end
    end)
  end

  # Placement's own callers hand it the gateway config, which carries both the
  # DB owner and the base_dir the local entry is built from.
  defp hosts_for(config), do: hosts(config.base_dir, Map.get(config, :db, DB))

  @doc "The named denial for a host absent from the configured host registry."
  @spec unknown_host_denial(String.t(), String.t() | nil) :: %{
          code: String.t(),
          message: String.t()
        }
  def unknown_host_denial(host, harness \\ nil) do
    harness_scope = if harness, do: " for #{harness}", else: ""

    %{
      code: "unknown_host",
      message:
        "host #{host} is not configured#{harness_scope}; run tightbeam assimilate " <>
          "<ssh-dest> --name #{host}"
    }
  end

  @doc "Set one host- and harness-scoped environment overlay after write-time validation."
  @spec set_env_overlay(
          DB.server(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: {:ok, map()} | {:error, map()}
  def set_env_overlay(db, host, harness, name, value, set_by) do
    with :ok <- valid_env_name(name),
         {:ok, _module} <- known_harness(harness),
         :ok <- unreserved_env_name(name) do
      set_at = System.system_time(:millisecond)

      case DB.transaction(db, fn txn ->
             if known_host_in_txn?(txn, host) do
               DB.Txn.q(
                 txn,
                 """
                 INSERT INTO harness_env_overlays (host, harness, name, value, setBy, setAt)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                 ON CONFLICT(host, harness, name) DO UPDATE SET
                   value = excluded.value,
                   setBy = excluded.setBy,
                   setAt = excluded.setAt
                 """,
                 [host, harness, name, value, set_by, set_at]
               )

               {:ok,
                %{
                  host: host,
                  harness: harness,
                  name: name,
                  value: value,
                  set_by: set_by,
                  set_at: set_at
                }}
             else
               denial = unknown_host_denial(host, harness)

               {:error, %{denial | message: "unknown_host rule: " <> denial.message}}
             end
           end) do
        {:ok, result} -> result
        {:error, error} -> raise error
      end
    end
  end

  @doc false
  def set_env_overlay_with_firehose(db, host, harness, name, value, set_by, call) do
    with :ok <- valid_env_name(name),
         {:ok, _module} <- known_harness(harness),
         :ok <- unreserved_env_name(name) do
      updated_at = System.system_time(:millisecond)

      case DB.transaction(db, fn txn ->
             if known_host_in_txn?(txn, host) do
               DB.Txn.q(
                 txn,
                 """
                 INSERT INTO harness_env_overlays (host, harness, name, value, setBy, setAt)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                 ON CONFLICT(host, harness, name) DO UPDATE SET
                   value = excluded.value,
                   setBy = excluded.setBy,
                   setAt = excluded.setAt
                 WHERE harness_env_overlays.value != excluded.value
                 """,
                 [host, harness, name, value, set_by, updated_at]
               )

               changed = DB.Txn.changes(txn) == 1
               Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

               if changed do
                 row_version =
                   AdminProjection.allocate_in_txn(
                     txn,
                     "host environment",
                     [host, harness, name],
                     updated_at
                   )

                 DB.Txn.q(
                   txn,
                   """
                   INSERT INTO host_environment_projection
                     (host, harness, name, valuePresent, updatedAt, rowVersion)
                   VALUES (?1, ?2, ?3, 1, ?4, ?5)
                   ON CONFLICT(host, harness, name) DO UPDATE SET
                     valuePresent = 1, updatedAt = excluded.updatedAt,
                     rowVersion = excluded.rowVersion
                   """,
                   [host, harness, name, updated_at, row_version]
                 )

                 projection = StateResources.query_host_environment(txn, host, harness, name)

                 Tightbeam.Firehose.Publisher.committed_in_txn(
                   txn,
                   "host_env.updated",
                   projection,
                   %{"host" => host, "harness" => harness, "name" => name}
                 )
               end

               %{
                 projection: StateResources.query_host_environment(txn, host, harness, name),
                 changed: changed
               }
             else
               denial = unknown_host_denial(host, harness)
               {:error, %{denial | message: "unknown_host rule: " <> denial.message}}
             end
           end) do
        {:ok, result} -> result
        {:error, error} -> raise error
      end
    end
  end

  @doc """
  Set one sentinel-scoped environment value on `host`.

  Sentinel values share the overlay table under the scope `sentinel:<bundle>/<name>`.
  No harness reads that scope, and it has no host-environment projection or state
  notice, so it never appears as a harness environment.
  """
  @spec set_sentinel_env(
          DB.server(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          map()
        ) ::
          {:ok, %{changed: boolean()}} | {:error, map()}
  def set_sentinel_env(db, host, scope, name, value, set_by, call) do
    "sentinel:" <> _qualified = scope

    # Sentinel settings are operator-selected and passed through opaquely; the
    # harness reservation policy applies only to harness environment overlays.
    with :ok <- valid_env_name(name) do
      {:ok, changed} =
        DB.transaction(db, fn txn ->
          DB.Txn.q(
            txn,
            """
            INSERT INTO harness_env_overlays (host, harness, name, value, setBy, setAt)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6)
            ON CONFLICT(host, harness, name) DO UPDATE SET
              value = excluded.value,
              setBy = excluded.setBy,
              setAt = excluded.setAt
            WHERE harness_env_overlays.value != excluded.value
            """,
            [host, scope, name, value, set_by, System.system_time(:millisecond)]
          )

          changed = DB.Txn.changes(txn) == 1
          Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)
          changed
        end)

      {:ok, %{changed: changed}}
    end
  end

  @doc "Remove one sentinel-scoped environment value."
  @spec unset_sentinel_env(DB.server(), String.t(), String.t(), String.t(), map()) :: boolean()
  def unset_sentinel_env(db, host, scope, name, call) do
    "sentinel:" <> _qualified = scope

    {:ok, removed} =
      DB.transaction(db, fn txn ->
        DB.Txn.q(
          txn,
          "DELETE FROM harness_env_overlays WHERE host = ?1 AND harness = ?2 AND name = ?3",
          [host, scope, name]
        )

        removed = DB.Txn.changes(txn) == 1
        Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)
        removed
      end)

    removed
  end

  @doc "Remove every sentinel-scoped value of one bundle on `host`."
  @spec delete_bundle_sentinel_env(DB.Txn.t(), String.t(), String.t()) :: :ok
  def delete_bundle_sentinel_env(%DB.Txn{} = txn, host, bundle) do
    DB.Txn.q(
      txn,
      "DELETE FROM harness_env_overlays WHERE host = ?1 AND substr(harness, 1, ?2) = ?3",
      [host, String.length("sentinel:#{bundle}/"), "sentinel:#{bundle}/"]
    )

    :ok
  end

  @doc "List stored overlay rows, optionally filtered by exact host and harness."
  @spec env_overlays(DB.server(), String.t() | nil, String.t() | nil) :: [map()]
  def env_overlays(db, host \\ nil, harness \\ nil) do
    {where, params} =
      case {host, harness} do
        {nil, nil} -> {"", []}
        {host, nil} -> {" WHERE host = ?1", [host]}
        {nil, harness} -> {" WHERE harness = ?1", [harness]}
        {host, harness} -> {" WHERE host = ?1 AND harness = ?2", [host, harness]}
      end

    {:ok, rows} =
      DB.query(
        db,
        "SELECT host, harness, name, value, setBy, setAt FROM harness_env_overlays" <>
          where <> " ORDER BY host, harness, name",
        params
      )

    Enum.map(rows, fn [row_host, row_harness, name, value, set_by, set_at] ->
      %{
        host: row_host,
        harness: row_harness,
        name: name,
        value: value,
        set_by: set_by,
        set_at: set_at
      }
    end)
  end

  @doc "Remove one exact overlay row."
  @spec unset_env_overlay(DB.server(), String.t(), String.t(), String.t()) :: map()
  def unset_env_overlay(db, host, harness, name) do
    {:ok, removed} =
      DB.transaction(db, fn txn ->
        DB.Txn.q(
          txn,
          "DELETE FROM harness_env_overlays WHERE host = ?1 AND harness = ?2 AND name = ?3",
          [host, harness, name]
        )

        DB.Txn.changes(txn) == 1
      end)

    %{host: host, harness: harness, name: name, removed: removed}
  end

  @doc false
  def unset_env_overlay_with_firehose(db, host, harness, name, call) do
    {:ok, result} =
      DB.transaction(db, fn txn ->
        DB.Txn.q(
          txn,
          "DELETE FROM harness_env_overlays WHERE host = ?1 AND harness = ?2 AND name = ?3",
          [host, harness, name]
        )

        changed = DB.Txn.changes(txn) == 1
        Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

        if changed do
          updated_at = System.system_time(:millisecond)

          row_version =
            AdminProjection.allocate_in_txn(
              txn,
              "host environment",
              [host, harness, name],
              updated_at
            )

          DB.Txn.q(
            txn,
            """
            INSERT INTO host_environment_projection
              (host, harness, name, valuePresent, updatedAt, rowVersion)
            VALUES (?1, ?2, ?3, 0, ?4, ?5)
            ON CONFLICT(host, harness, name) DO UPDATE SET
              valuePresent = 0, updatedAt = excluded.updatedAt,
              rowVersion = excluded.rowVersion
            """,
            [host, harness, name, updated_at, row_version]
          )

          item = StateResources.query_host_environment(txn, host, harness, name)

          Tightbeam.Firehose.Publisher.committed_in_txn(
            txn,
            "host_env.updated",
            item,
            %{"host" => host, "harness" => harness, "name" => name}
          )
        end

        projection = StateResources.query_host_environment(txn, host, harness, name)

        %{projection: projection, changed: changed}
      end)

    result
  end

  @doc "Replace one host's ordered toolchain directories in the host registry."
  @spec set_toolchain_dirs(DB.server(), String.t(), [String.t()], String.t()) ::
          {:ok, map()} | {:error, map()}
  def set_toolchain_dirs(db, host, dirs, set_by) when is_list(dirs) do
    set_at = System.system_time(:millisecond)

    case DB.transaction(db, fn txn ->
           if known_host_in_txn?(txn, host) do
             DB.Txn.q(txn, "DELETE FROM host_toolchain_dirs WHERE host = ?1", [host])

             dirs
             |> Enum.with_index()
             |> Enum.each(fn {dir, position} ->
               DB.Txn.q(
                 txn,
                 """
                 INSERT INTO host_toolchain_dirs (host, position, dir, setBy, setAt)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 """,
                 [host, position, dir, set_by, set_at]
               )
             end)

             {:ok, %{host: host, dirs: dirs, set_by: set_by, set_at: set_at}}
           else
             denial = unknown_host_denial(host)
             {:error, %{denial | message: "unknown_host rule: " <> denial.message}}
           end
         end) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  @doc """
  The gateway machine's registered name — its real hostname (override:
  :local_host_name config / TIGHTBEAM_LOCAL_HOST_NAME). This is a NAME, not
  a role: it participates in `where` sets, session rows, and displays like
  any other host's.
  """
  @spec local_host_name() :: String.t()
  def local_host_name do
    Application.get_env(:tightbeam, :local_host_name) ||
      (
        {:ok, name} = :inet.gethostname()
        List.to_string(name)
      )
  end

  @doc """
  Resolve and ensure a holder session's workdir on its configured host.

  Every session works in its own directory on its host, never the operator's
  home and never a shared directory. The workdir also carries the session's
  durable scratch across engine swaps.
  """
  @spec holder_workdir(map(), map()) :: String.t()
  def holder_workdir(_config, %{ephemeral: true}),
    do:
      Process.get({__MODULE__, :turn_directory}) ||
        raise("ephemeral tools require a turn directory")

  def holder_workdir(config, holder_session) do
    if config[:db] && Tightbeam.Ephemeral.session?(config.db, holder_session.session_key) do
      Process.get({__MODULE__, :turn_directory}) ||
        raise("ephemeral tools require a turn directory")
    else
      host = fetch_session_host!(config, holder_session)
      path = workdir_path(config, holder_session)

      url =
        if host.ssh == nil,
          do: "http://127.0.0.1:#{config.port}",
          else: Application.fetch_env!(:tightbeam, :advertised_url)

      content =
        JSON.encode!(%{
          url: url,
          token: holder_session.cli_token,
          sessionKey: holder_session.session_key
        })

      ensure_opts = [
        base_dir: config.base_dir,
        host_name: holder_session.host,
        sandboxed: Archetypes.sandboxed?(holder_session)
      ]

      ensure_opts =
        if config[:sh], do: Keyword.put(ensure_opts, :sh, config.sh), else: ensure_opts

      ensure_opts =
        if config[:sh_out],
          do: Keyword.put(ensure_opts, :sh_out, config.sh_out),
          else: ensure_opts

      ensure_workdir(host, path, content, ensure_opts)

      ensure_session_rail_scope(
        host,
        path,
        Rails.session_scope_content(holder_session.archetype),
        ensure_opts
      )

      path
    end
  end

  defp unlink_workdir(config, host, session, path, names) do
    if Archetypes.sandboxed?(session) do
      target = %{host_config: host, sh: Map.get(config, :sh, &system_cmd/1)}
      Tightbeam.Sandbox.unlink(target, path, names)
    end
  end

  @doc false
  def deliver_attachment(config, holder_session, message_id, source_path, index, filename) do
    host = fetch_session_host!(config, holder_session)
    workdir = attachment_workdir(config, host, holder_session)
    safe_name = safe_attachment_name(filename)
    relative_path = Path.join([".tightbeam", "attachments", message_id, "#{index}-#{safe_name}"])
    destination = Path.join(workdir, relative_path)
    unlink_workdir(config, host, holder_session, workdir, [".tightbeam", ".tightbeam/attachments"])

    with {:ok, source_hash} <- file_sha256(source_path),
         :ok <- deliver_attachment_file(config, host, source_path, workdir, relative_path),
         {:ok, destination_hash} <- holder_file_sha256(config, host, destination),
         true <- source_hash == destination_hash do
      {:ok, destination, source_hash}
    else
      false -> {:error, :digest_mismatch}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error ->
      Logger.warning("Attachment delivery raised #{inspect(error.__struct__)}")
      {:error, :transfer_failed}
  end

  def with_turn_directory(config, session, fun) do
    if Tightbeam.Ephemeral.session?(config.db, session.session_key) do
      host = fetch_session_host!(config, session)
      sh = Map.get(config, :sh, &system_cmd/1)
      sh_out = Map.get(config, :sh_out, &system_cmd_out/1)

      run = fn args ->
        invocation = if host.ssh == nil, do: args, else: ["ssh" | @ssh_opts] ++ [host.ssh | args]

        case sh.(invocation) do
          {output, 0} ->
            String.trim(output)

          {output, code} ->
            raise "ephemeral temporary directory command failed (#{code}): #{output}"
        end
      end

      # A sandbox hides the host's /tmp, so its turns run in the session's own.
      temp_root =
        if Archetypes.sandboxed?(session) do
          root = Tightbeam.Sandbox.temp_dir(host, session.session_key)
          run.(["mkdir", "-p", root])
          root
        else
          "/tmp"
        end

      owner = self()

      {cleaner, ref} =
        spawn_monitor(fn ->
          monitor = Process.monitor(owner)
          path = run.(["mktemp", "-d", Path.join(temp_root, "tightbeam-helper.XXXXXXXXXX")])
          send(owner, {self(), :directory, path})

          receive do
            :cleanup -> :ok
            {:DOWN, ^monitor, :process, ^owner, _} -> :ok
          end

          Process.demonitor(monitor, [:flush])

          try do
            run.(["rm", "-rf", "--", path])
          rescue
            error ->
              Logger.warning(
                "Ephemeral temporary directory cleanup failed for #{session.session_key} at #{path}: #{Exception.message(error)}"
              )
          catch
            kind, reason ->
              Logger.warning(
                "Ephemeral temporary directory cleanup failed for #{session.session_key} at #{path}: #{kind} #{inspect(reason)}"
              )
          end
        end)

      path =
        receive do
          {^cleaner, :directory, path} -> path
          {:DOWN, ^ref, :process, ^cleaner, reason} -> exit({:temporary_directory_failed, reason})
        end

      ensure_session_rail_scope(
        host,
        path,
        Rails.session_scope_content(session.archetype),
        base_dir: config.base_dir,
        sandboxed: Archetypes.sandboxed?(session),
        sh: sh,
        sh_out: sh_out
      )

      Process.put({__MODULE__, :turn_directory}, path)

      try do
        fun.()
      after
        Process.delete({__MODULE__, :turn_directory})

        # Teardown must not replace or delay the runner's terminal result.
        # The unlinked cleaner retains ownership, including after owner death.
        Process.demonitor(ref, [:flush])
        send(cleaner, :cleanup)
      end
    else
      fun.()
    end
  end

  @doc "Materialize one already-resolved identity snapshot at the session's exact cwd."
  @spec materialize_identity(map(), map(), Identity.snapshot(), keyword()) :: Identity.snapshot()
  def materialize_identity(config, session, snapshot, opts \\ []) do
    host = fetch_session_host!(config, session)
    cwd = holder_workdir(config, session)
    materialize_identity(config, host, session, snapshot, cwd, opts)
  end

  defp materialize_identity(config, host, session, snapshot, cwd, opts) do
    module = Harness.parse!(session.harness)
    sh = Keyword.get(opts, :sh, Map.get(config, :sh, &system_cmd/1))

    module.materialize_skills(
      %{
        base_dir: config.base_dir,
        host_config: host,
        host_name: session.host,
        session_key: session.session_key,
        sandboxed: Archetypes.sandboxed?(session),
        sh: sh
      },
      cwd,
      snapshot
    )
  end

  @doc "Derive a session's durable workspace path without creating it."
  @spec workdir_path(map(), map()) :: String.t()
  def workdir_path(config, session) do
    host = fetch_session_host!(config, session)

    host_workdir_path(host, session.session_key)
  end

  @doc false
  def host_in_txn(txn, base_dir, name) do
    if name == local_host_name() do
      if is_binary(base_dir), do: %{ssh: nil, base_dir: base_dir, cli_bin: nil}
    else
      case DB.Txn.q(txn, "SELECT ssh, baseDir, cliBin FROM hosts WHERE name=?1", [name]) do
        [[ssh, host_base_dir, cli_bin]] ->
          %{ssh: ssh, base_dir: host_base_dir, cli_bin: cli_bin}

        [] ->
          nil
      end
    end
  end

  @doc """
  Record (or update) a host in the instance registry — the DUMB half of
  assimilation: the CLI ceremony prepares the machine; this writes the fact.
  Admin gating happens in the verb handler, not here. Returns the stored
  config.
  """
  @spec register_host(DB.server(), String.t(), host_config()) :: {:ok, host_config()}
  def register_host(db \\ DB, name, config) do
    entry = %{
      ssh: Map.fetch!(config, :ssh),
      base_dir: Map.fetch!(config, :base_dir),
      cli_bin: Map.get(config, :cli_bin),
      adapter_bin_dir: Map.get(config, :adapter_bin_dir)
    }

    # One row upsert, inside the DB owner's transaction. There is nothing to read
    # first, so there is no window to lose a concurrent registration in.
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        upsert_host_in_txn(txn, name, entry)
        :ok
      end)

    {:ok, entry}
  end

  @doc false
  def register_host_with_firehose(db, name, config, call) do
    entry = %{
      ssh: Map.fetch!(config, :ssh),
      base_dir: Map.fetch!(config, :base_dir),
      cli_bin: Map.get(config, :cli_bin),
      adapter_bin_dir: Map.get(config, :adapter_bin_dir)
    }

    {:ok, result} =
      DB.transaction(db, fn txn ->
        new_host? = DB.Txn.q(txn, "SELECT 1 FROM hosts WHERE name = ?1", [name]) == []

        needs_projection? =
          new_host? or AdminProjection.version(txn, "hosts", name) == nil

        upsert_host_in_txn(txn, name, entry)
        Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

        projection =
          if needs_projection? do
            AdminProjection.allocate_in_txn(
              txn,
              "hosts",
              name,
              System.system_time(:millisecond)
            )

            item = StateResources.query_host(txn, name)

            Tightbeam.Firehose.Publisher.committed_in_txn(
              txn,
              "host.registered",
              item,
              %{"host" => name}
            )

            item
          else
            StateResources.query_host(txn, name)
          end

        %{entry: entry, projection: projection, changed: new_host?}
      end)

    {:ok, result}
  end

  @doc """
  Write the OPERATOR endpoint file on a satellite: `gateway.json` in the host's
  remote base_dir, mode 0600, naming the gateway's advertised url, the org
  token, and this host's registered name.

  Every agent the gateway launches on a satellite is handed a per-SESSION token
  in its workdir's `.tightbeam-session`. An operator shell has no session and no
  workdir, so `tightbeam onboard` — a three-phase conversation with the gateway,
  which must run ON the host whose credentials it banks — had no url and no
  token at all and died reading a file assimilation never wrote. This is that
  file. It names the ADVERTISED url: the gateway host's own gateway.json carries
  a port, and 127.0.0.1 is correct there and nowhere else.

  Content is staged locally at 0600 and rsynced, never interpolated into an ssh
  command line, so the org token never appears in a remote process table. The
  local host is skipped — `hosts/1` shadows its registry entry, and the gateway
  writes its own gateway.json at boot.
  """
  @spec provision_endpoint(String.t(), String.t(), host_config(), keyword()) ::
          :ok | {:error, :advertised_url_missing | :cli_token_missing}
  def provision_endpoint(base_dir, name, host, opts \\ [])

  def provision_endpoint(_base_dir, _name, %{ssh: nil}, _opts), do: :ok

  def provision_endpoint(base_dir, name, %{ssh: dest} = host, opts) do
    url = Keyword.get(opts, :url) || Application.get_env(:tightbeam, :advertised_url)
    token = Keyword.get(opts, :token) || org_cli_token(base_dir)

    cond do
      name == local_host_name() -> :ok
      url in [nil, ""] -> {:error, :advertised_url_missing}
      token in [nil, ""] -> {:error, :cli_token_missing}
      true -> write_endpoint(base_dir, name, dest, host.base_dir, url, token, opts)
    end
  end

  defp org_cli_token(base_dir) do
    with {:ok, encoded} <- File.read(Path.join(base_dir, "gateway.json")),
         {:ok, %{"cliToken" => token}} <- JSON.decode(encoded),
         true <- is_binary(token) do
      token
    else
      _ -> nil
    end
  end

  defp write_endpoint(base_dir, name, dest, remote_base_dir, url, token, opts) do
    sh = Keyword.get(opts, :sh, &system_cmd/1)
    stage = Path.join([base_dir, "staging", "gateway-files", name])
    stage_file = Path.join(stage, "gateway.json")
    File.mkdir_p!(stage)

    try do
      # `machine` is this host's REGISTERED name. An operator ceremony run here
      # acts on this machine, and the gateway defaults an unnamed one to its own
      # hostname — so onboarding a satellite without it stages credentials into
      # the gateway's directories while the provider CLI writes them here.
      File.write!(stage_file, JSON.encode!(%{url: url, cliToken: token, machine: name}))
      File.chmod!(stage_file, 0o600)
      run!(sh, ["ssh" | @ssh_opts] ++ [dest, "mkdir", "-p", remote_base_dir])

      run!(sh, [
        "rsync",
        "-a",
        "-e",
        Enum.join(["ssh" | @ssh_opts], " "),
        stage_file,
        "#{dest}:#{remote_base_dir}/"
      ])
    after
      File.rm_rf!(stage)
    end

    :ok
  end

  defp upsert_host_in_txn(txn, name, entry) do
    DB.Txn.q(
      txn,
      """
      INSERT INTO hosts (name, ssh, baseDir, cliBin, adapterBinDir)
      VALUES (?1, ?2, ?3, ?4, ?5)
      ON CONFLICT(name) DO UPDATE SET
        ssh = excluded.ssh, baseDir = excluded.baseDir, cliBin = excluded.cliBin,
        adapterBinDir = excluded.adapterBinDir
      """,
      [
        name,
        entry.ssh,
        entry.base_dir,
        Map.get(entry, :cli_bin),
        Map.get(entry, :adapter_bin_dir)
      ]
    )
  end

  defp valid_env_name(name) when is_binary(name) do
    if Regex.match?(@env_name, name) do
      :ok
    else
      {:error,
       %{
         code: "invalid_env_name",
         message: "invalid_env_name rule: #{inspect(name)} must match [A-Z_][A-Z0-9_]*"
       }}
    end
  end

  defp valid_env_name(name) do
    {:error,
     %{
       code: "invalid_env_name",
       message: "invalid_env_name rule: #{inspect(name)} must match [A-Z_][A-Z0-9_]*"
     }}
  end

  defp known_harness(wire_name) do
    case Enum.find(Harness.all(), &(&1.wire_name() == wire_name)) do
      nil ->
        {:error,
         %{
           code: "unknown_harness",
           message:
             "unknown_harness rule: #{inspect(wire_name)} is not registered; expected one of: " <>
               Enum.map_join(Harness.all(), ", ", & &1.wire_name())
         }}

      module ->
        {:ok, module}
    end
  end

  defp unreserved_env_name(name) do
    credential_env_names = Enum.flat_map(Harness.all(), & &1.credential_env_vars())

    cond do
      name == "GH_CONFIG_DIR" ->
        {:error,
         %{
           code: "reserved_env_name",
           message:
             "reserved_env_name rule: Tightbeam owns GH_CONFIG_DIR; use tightbeam onboard github to change the GitHub bank"
         }}

      String.starts_with?(name, "TIGHTBEAM_") or
        name in Tightbeam.Harness.Support.reserved_overlay_env_vars() or
        Enum.any?(Tightbeam.ProductionIdentityEnv.prefixes(), &String.starts_with?(name, &1)) or
          name in credential_env_names ->
        {:error,
         %{
           code: "reserved_env_name",
           message: "reserved_env_name rule: Tightbeam owns #{name}; it cannot be an overlay"
         }}

      true ->
        :ok
    end
  end

  defp known_host_in_txn?(txn, host) do
    host == local_host_name() or
      DB.Txn.q(txn, "SELECT 1 FROM hosts WHERE name = ?1", [host]) != []
  end

  # No missing-table fallback. A registry table that is not there is a broken
  # substrate, and reading it as "no hosts registered" would deny every spawn
  # while looking like an empty fleet.
  defp registered_hosts(db) do
    {:ok, rows} = DB.query(db, "SELECT name, ssh, baseDir, cliBin, adapterBinDir FROM hosts")

    Map.new(rows, fn [name, ssh, base_dir, cli_bin, adapter_bin_dir] ->
      {name, %{ssh: ssh, base_dir: base_dir, cli_bin: cli_bin, adapter_bin_dir: adapter_bin_dir}}
    end)
  end

  defp registered_toolchain_dirs(db) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT host, dir FROM host_toolchain_dirs ORDER BY host, position"
      )

    Enum.group_by(rows, fn [host, _dir] -> host end, fn [_host, dir] -> dir end)
  end

  @doc "Ensure a session workdir and its converged credential file."
  @spec ensure_workdir(host_config(), String.t(), String.t(), keyword()) :: :ok
  def ensure_workdir(%{ssh: nil}, path, content, opts) do
    File.mkdir_p!(path)
    file = Path.join(path, ".tightbeam-session")

    current = if File.exists?(file), do: File.read!(file), else: nil
    mode = if File.exists?(file), do: File.stat!(file).mode &&& 0o777, else: nil

    if current != content or mode != 0o600,
      do: Tightbeam.Harness.Support.replace_file!(path, ".tightbeam-session", content, 0o600)

    unless opts[:sandboxed], do: heal_git_exclude(path)
    :ok
  end

  def ensure_workdir(%{ssh: dest}, path, content, opts) do
    sh = Keyword.get(opts, :sh, &system_cmd/1)
    sh_out = Keyword.get(opts, :sh_out, &system_cmd_out/1)
    file = Path.join(path, ".tightbeam-session")

    script =
      "mkdir -p #{path} && " <>
        "{ find #{file} -maxdepth 0 -perm 600 -print 2>/dev/null | grep -q . && cat #{file} 2>/dev/null; true; }" <>
        if(opts[:sandboxed],
          do: "",
          else:
            " && if [ -d #{path}/.git/info ]; then " <>
              "for entry in .tightbeam-session #{Rails.session_scope_filename()}; do " <>
              "grep -qxF \"$entry\" #{path}/.git/info/exclude 2>/dev/null || " <>
              "printf '\\n%s\\n' \"$entry\" >> #{path}/.git/info/exclude; done; fi"
        )

    {current, code} =
      sh_out.(["ssh" | @ssh_opts] ++ [dest, "sh", "-c", shell_quote(script)])

    if code != 0 do
      raise RemoteWorkspaceSetupError,
        host: Keyword.get(opts, :host_name, dest),
        exit_status: code
    end

    if current != content do
      digest = Path.basename(path)
      stage = Path.join([Keyword.fetch!(opts, :base_dir), "staging", "session-files", digest])
      stage_file = Path.join(stage, ".tightbeam-session")
      File.mkdir_p!(stage)

      try do
        File.write!(stage_file, content)
        File.chmod!(stage_file, 0o600)

        run!(sh, [
          "rsync",
          "-a",
          "-e",
          Enum.join(["ssh" | @ssh_opts], " "),
          stage_file,
          "#{dest}:#{path}/"
        ])
      after
        File.rm_rf!(stage)
      end
    end

    :ok
  end

  defp heal_git_exclude(path) do
    info = Path.join([path, ".git", "info"])

    if File.dir?(info) do
      exclude = Path.join(info, "exclude")
      existing = if File.exists?(exclude), do: File.read!(exclude), else: ""
      lines = String.split(existing, "\n")

      if ".tightbeam-session" not in lines do
        separator = if existing == "" or String.ends_with?(existing, "\n"), do: "", else: "\n"
        File.write!(exclude, existing <> separator <> ".tightbeam-session\n")
      end

      existing = if File.exists?(exclude), do: File.read!(exclude), else: ""
      lines = String.split(existing, "\n")

      if Rails.session_scope_filename() not in lines do
        separator = if existing == "" or String.ends_with?(existing, "\n"), do: "", else: "\n"
        File.write!(exclude, existing <> separator <> Rails.session_scope_filename() <> "\n")
      end
    end
  end

  defp ensure_session_rail_scope(%{ssh: nil}, path, content, opts) do
    File.mkdir_p!(path)
    file = Path.join(path, Rails.session_scope_filename())
    current = if File.exists?(file), do: File.read!(file), else: nil
    mode = if File.exists?(file), do: File.stat!(file).mode &&& 0o777, else: nil

    if current != content or mode != 0o644,
      do:
        Tightbeam.Harness.Support.replace_file!(
          path,
          Rails.session_scope_filename(),
          content,
          0o644
        )

    unless opts[:sandboxed], do: heal_git_exclude(path)
    :ok
  end

  defp ensure_session_rail_scope(%{ssh: dest}, path, content, opts) do
    sh = Keyword.get(opts, :sh, &system_cmd/1)
    sh_out = Keyword.get(opts, :sh_out, &system_cmd_out/1)
    file = Path.join(path, Rails.session_scope_filename())

    case sh_out.(["ssh" | @ssh_opts] ++ [dest, "cat", file]) do
      {^content, 0} ->
        :ok

      _ ->
        stage =
          Path.join([
            Keyword.fetch!(opts, :base_dir),
            "staging",
            "session-files",
            Path.basename(path) <> "-scope-#{System.unique_integer([:positive])}"
          ])

        stage_file = Path.join(stage, Rails.session_scope_filename())
        File.mkdir_p!(stage)

        try do
          File.write!(stage_file, content)
          File.chmod!(stage_file, 0o644)

          run!(sh, [
            "rsync",
            "-a",
            "-e",
            Enum.join(["ssh" | @ssh_opts], " "),
            stage_file,
            "#{dest}:#{path}/"
          ])
        after
          File.rm_rf!(stage)
        end
    end

    # `rsync` has set it, and this would follow a link.
    unless opts[:sandboxed], do: run!(sh, ["ssh" | @ssh_opts] ++ [dest, "chmod", "644", file])

    :ok
  end

  @doc """
  Move a session workdir between configured hosts. The host names are
  resolved from `config.base_dir`; `config.sh` may inject the same argv
  runner used by home delivery. Returns `{:error, message}` on every copy or
  command failure so `tune set_host` can fail closed before changing Org.
  """
  @spec move_workdir(map(), String.t(), String.t(), String.t()) ::
          :ok | {:error, String.t()}
  def move_workdir(config, session_key, old_host_name, new_host_name),
    do: move_workdir(config, session_key, old_host_name, new_host_name, nil)

  @doc false
  def move_workdir(config, session_key, old_host_name, new_host_name, after_copy) do
    try do
      configured_hosts = hosts_for(config)
      old_host = Map.fetch!(configured_hosts, old_host_name)
      new_host = Map.fetch!(configured_hosts, new_host_name)
      source = host_workdir_path(old_host, session_key)
      destination = host_workdir_path(new_host, session_key)
      sh = Map.get(config, :sh) || (&system_cmd/1)

      different_host = not is_nil(after_copy) and old_host.ssh != new_host.ssh

      if source != destination or different_host do
        copy_workdir(sh, config.base_dir, old_host, source, new_host, destination, after_copy)

        with :ok <- verify_copied_workdir(after_copy, source, destination) do
          case old_host.ssh do
            nil -> ensure_local_token_absent!(source)
            ssh -> ensure_remote_token_absent!(sh, ssh, source)
          end
        end
      else
        :ok
      end
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  defp copy_workdir(_sh, _base_dir, %{ssh: nil}, source, %{ssh: nil}, destination, after_copy) do
    if File.dir?(source) do
      File.mkdir_p!(Path.dirname(destination))
      if after_copy do
        File.mkdir_p!(destination)

        for entry <- File.ls!(source), entry != ".tightbeam-session" do
          File.cp_r!(Path.join(source, entry), Path.join(destination, entry))
        end
      else
        File.cp_r!(source, destination)
      end
    end
  end

  defp copy_workdir(sh, _base_dir, %{ssh: nil}, source, %{ssh: destination_host}, destination, after_copy) do
    if File.dir?(source) do
      run!(sh, ["ssh" | @ssh_opts] ++ [destination_host, "mkdir", "-p", destination])

      run!(sh, rsync_args(after_copy) ++ [
        "-e",
        Enum.join(["ssh" | @ssh_opts], " "),
        source <> "/",
        "#{destination_host}:#{destination}/"
      ])
    end
  end

  defp copy_workdir(sh, _base_dir, %{ssh: source_host}, source, %{ssh: nil}, destination, after_copy) do
    if remote_dir?(sh, source_host, source) do
      File.mkdir_p!(destination)

      run!(sh, rsync_args(after_copy) ++ [
        "-e",
        Enum.join(["ssh" | @ssh_opts], " "),
        "#{source_host}:#{source}/",
        destination <> "/"
      ])
    end
  end

  defp copy_workdir(
         sh,
         base_dir,
         %{ssh: source_host},
         source,
         %{ssh: destination_host},
         destination,
         after_copy
       ) do
    if remote_dir?(sh, source_host, source) do
      digest = Path.basename(source)
      stage = Path.join([base_dir, "staging", "workdir-moves", digest])
      File.mkdir_p!(stage)

      try do
        run!(sh, rsync_args(after_copy) ++ [
          "-e",
          Enum.join(["ssh" | @ssh_opts], " "),
          "#{source_host}:#{source}/",
          stage <> "/"
        ])

        run!(sh, ["ssh" | @ssh_opts] ++ [destination_host, "mkdir", "-p", destination])

        run!(sh, rsync_args(after_copy) ++ [
          "-e",
          Enum.join(["ssh" | @ssh_opts], " "),
          stage <> "/",
          "#{destination_host}:#{destination}/"
        ])
      after
        File.rm_rf!(stage)
      end
    end
  end

  defp rsync_args(nil), do: ["rsync", "-a"]
  defp rsync_args(_after_copy), do: ["rsync", "-a", "--exclude=/.tightbeam-session"]

  defp verify_copied_workdir(nil, _source, _destination), do: :ok
  defp verify_copied_workdir(after_copy, source, destination), do: after_copy.(source, destination)

  defp ensure_local_token_absent!(source) do
    case File.rm(Path.join(source, ".tightbeam-session")) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> raise "source session token removal failed: #{inspect(reason)}"
    end
  end

  defp ensure_remote_token_absent!(sh, host, source) do
    run!(sh, ["ssh" | @ssh_opts] ++ [host, "rm", "-f", Path.join(source, ".tightbeam-session")])
  end

  defp remote_dir?(sh, host, path) do
    case sh.(["ssh" | @ssh_opts] ++ [host, "test", "-d", path]) do
      {_output, 0} -> true
      {_output, 1} -> false
      {_output, exit} -> raise "remote workdir check failed with exit #{exit}: #{host}:#{path}"
    end
  end

  @doc false
  def host_workdir_path(host, session_key) do
    digest =
      :crypto.hash(:sha256, session_key)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    Path.join([host.base_dir, "work", digest])
  end

  @doc """
  Resolve + constitutionally check a requested host for an archetype.
  nil → first of archetype.where. `where = ["*"]` grants ANYWHERE: any
  configured host is allowed and nil resolves to the gateway's own host (an
  explicit grant only — an empty where is an error at load, never a grant;
  law fails closed). Denies (never raises) with %{code: "host_not_allowed", message:
  names the host and the allowed set} when host ∉ archetype.where, and
  %{code: "unknown_host", message: ...} when host has no config entry.
  """
  @spec resolve(Archetypes.t(), String.t() | nil, %{optional(String.t()) => host_config()}) ::
          {:ok, String.t()} | {:error, %{code: String.t(), message: String.t()}}
  def resolve(archetype, requested_host, hosts) do
    anywhere? = archetype.where == ["*"]

    host =
      requested_host || if(anywhere?, do: local_host_name(), else: hd(archetype.where))

    cond do
      not anywhere? and host not in archetype.where ->
        {:error,
         %{
           code: "host_not_allowed",
           message:
             "host #{host} is not allowed; allowed hosts: #{Enum.join(archetype.where, ", ")}"
         }}

      not Map.has_key?(hosts, host) ->
        {:error, unknown_host_denial(host)}

      true ->
        {:ok, host}
    end
  end

  defp fetch_session_host!(config, session) do
    case Map.fetch(hosts_for(config), session.host) do
      {:ok, host} ->
        host

      :error ->
        denial = unknown_host_denial(session.host, Map.get(session, :harness))

        raise Refusal,
          code: denial.code,
          host: session.host,
          harness: Map.get(session, :harness),
          message: denial.message
    end
  end

  @doc """
  Build Acp.Adapter start opts for an adapter key per the moduledoc.
  `config` is the Gateway config map (base_dir, cwd, …). Local keys must
  produce exactly the pre-placement behavior. Calls deliver_home/3.
  """
  @spec adapter_opts(map(), adapter_key()) ::
          {:ok, keyword()} | {:error, Harness.launch_refusal()}
  def adapter_opts(config, {harness, identity_name, host} = key) do
    module = Harness.module!(harness)
    host_config = Map.fetch!(hosts_for(config), host)
    sh = Map.get(config, :sh, &system_cmd/1)

    target = harness_target(config, host, host_config, sh)

    projected_home = Credentials.resolved_home(config, target, module.id(), account_slot(identity_name))

    with :ok <- account_login_ready(config, host, module, account_slot(identity_name)),
         {:ok, _} <- locality_before_kind(module, target, projected_home),
         kind = launch_credential_kind(config, module, host, account_slot(identity_name)),
         {:ok, checked_opts} <-
           Harness.preflight_launch(module, target, projected_home, credential_kind: kind) do
      build_adapter_opts(
        config,
        key,
        module,
        target,
        checked_opts,
        projected_home,
        identity_name,
        host,
        host_config,
        sh
      )
    end
  end

  defp build_adapter_opts(
         config,
         {harness, _identity_name, _host} = key,
         module,
         target,
         checked_opts,
         projected_home,
         identity_name,
         host,
         host_config,
         sh
       ) do
    ensure_toolchain_dirs!(host, host_config, sh)
    slot = account_slot(identity_name)

    lineage_key =
      if slot == "shared", do: "#{harness}@#{host}", else: "#{harness}:#{slot}@#{host}"

    lineage = "tb1-" <> Base.url_encode64(lineage_key, padding: false)

    sandboxed = Tightbeam.Sandbox.parse_identity(identity_name)

    deliver_opts =
      [resolved_home: projected_home, launch: true]
      |> then(&if(config[:sh], do: Keyword.put(&1, :sh, config.sh), else: &1))
      |> then(&if(config[:sh_out], do: Keyword.put(&1, :sh_out, config.sh_out), else: &1))

    {home, projected_opts} = deliver_home_with_metadata(config, key, deliver_opts)

    stderr_path =
      Path.join(config.base_dir, "adapter-#{harness}:#{identity_name}@#{host}.stderr.log")

    overlay_env =
      config
      |> Map.get(:db, DB)
      |> env_overlays(host, module.wire_name())
      |> Enum.reject(&(&1.name == "GH_CONFIG_DIR"))
      |> Enum.map(&{&1.name, &1.value})

    path = adapter_path(config, host_config)

    common_env =
      [
        {"TIGHTBEAM_HOME", config.base_dir},
        {"TIGHTBEAM_MACHINE", host},
        {"PATH", path},
        {"TIGHTBEAM_LINEAGE", lineage}
      ] ++
        github_env(config.base_dir) ++ overlay_env ++ Tightbeam.ProviderEndpoints.harness_env()

    {common_env, identity_env, target} =
      case sandboxed do
        {_slot, session_key} ->
          dir = Tightbeam.Sandbox.identity_dir(host_config, session_key)

          {common_env ++ [{"TIGHTBEAM_SESSION_IDENTITY_DIR", dir}],
           ["TIGHTBEAM_SESSION_IDENTITY_DIR=#{dir}"],
           Map.put(target, :session_identity_dir, dir)}

        nil ->
          {common_env, [], target}
      end

    remote_env =
      if host_config.ssh do
        [
          "TIGHTBEAM_HOME=#{host_config.base_dir}",
          "TIGHTBEAM_MACHINE=#{host}",
          "PATH=#{path}",
          "TIGHTBEAM_LINEAGE=#{lineage}",
          # Unconditional on satellites: existence of the banked dir cannot be
          # checked cheaply over ssh, and pointing gh at an absent dir yields
          # the correct answer anyway (needs_onboarding on the satellite's own
          # store), where inheriting the remote user's keyring would repeat the
          # local trap: live from a terminal, unreadable from project work.
          "GH_CONFIG_DIR=#{Tightbeam.Harness.Support.shell_quote(Tightbeam.GithubAuth.config_dir(host_config.base_dir))}"
        ] ++
          Enum.map(overlay_env ++ Tightbeam.ProviderEndpoints.harness_env(), fn {name, value} ->
            "#{name}=#{Tightbeam.Harness.Support.shell_quote(value)}"
          end) ++ identity_env
      else
        []
      end

    launch_opts =
      [
        common_env: common_env,
        remote_env: remote_env,
        lineage: lineage,
        model: Map.get(target, :default_model),
        rails: Rails.hook_settings(harness),
        statutes: Rails.statutes?(),
        ensure_workdir: &ensure_workdir/4,
        sh_out: Map.get(config, :sh_out)
      ]
      |> Keyword.merge(projected_opts)
      |> Kernel.++(checked_opts)

    launch_opts =
      Harness.runtime_launch_opts(
        module,
        launch_opts,
        host_config,
        sandbox_harness_identity(module, identity_name, host)
      )

    process_identity_dir =
      if is_nil(host_config.ssh),
        do: Harness.process_identity_dir(module, home, host_config.base_dir),
        else: host_config.base_dir

    base = [
      harness: harness,
      home: home,
      cwd: config.cwd,
      stderr_path: stderr_path,
      process_ssh: host_config.ssh,
      process_identity_dir: process_identity_dir,
      process_helper: Path.join(host_config[:cli_bin] || config.cli_bin, "tightbeam"),
      on_auth_event: auth_event_handler(config, host, module, slot),
      on_subagent_event: subagent_event_handler(config, host, module),
      env: []
    ]

    base =
      if function_exported?(module, :project_session_identity, 3) do
        base
        |> Keyword.put(:on_guidance, fn session_id, guidance ->
          module.project_session_identity(target, session_id, guidance)
        end)
        |> Keyword.put(:on_guidance_verified, fn session_id ->
          module.verify_session_identity_hook(target, session_id)
        end)
      else
        base
      end

    base =
      if Tightbeam.FeatureFlags.account_writers?(config) and
           not (is_binary(host_config.ssh) and Tightbeam.SatelliteWriterLock.unsupported?(host)) do
        slot_home = Homes.home_path(host_config.base_dir, host, harness, slot)

        base =
          base
          |> Keyword.put(:account_writer_home, slot_home)
          |> Keyword.put(:account_writer_target, target)

        cond do
          not locks_launches?(config, module) ->
            base

          holds_lock_file?(key) ->
            Keyword.put(base, :account_writer_lock, Homes.account_writer_lock(slot_home))

          true ->
            Keyword.put(base, :account_writer_shared_home, true)
        end
      else
        base
      end

    with {:ok, plan} <- Harness.prepare_launch(module, target, home, launch_opts),
         {:ok, plan} <-
           sandbox_launch(config, key, module, target, home, plan, %{
             account_home: projected_home,
             log: stderr_path
           }) do
      {:ok, Keyword.merge(base, plan)}
    end
  end

  # Turn a harness's launch plan into the sandboxed launch for this key. Other keys
  # return the plan as it is.
  defp sandbox_launch(config, {_harness, identity, host}, module, target, home, plan, launch) do
    case Tightbeam.Sandbox.parse_identity(identity) do
      nil ->
        {:ok, plan}

      {_slot, session_key} ->
        with {:ok, grants} <- sandbox_grants(config, session_key),
             {:ok, runtime} <- Tightbeam.Spinup.ensure_sandbox_runtime(target) do
          # The parent adapter ran the permission probe in this home.
          plan = Keyword.drop(plan, [:probe_cwd, :probe_model])

          launch =
            Map.merge(launch, %{
              session_key: session_key,
              grants: grants,
              runtime: runtime,
              workdir: host_workdir_path(target.host_config, session_key),
              shared_home: Homes.home_path(target.host_config.base_dir, host, module.id())
            })

          case Tightbeam.Sandbox.spec(config, launch, module, target, home, plan) do
            {:ok, spec} -> {:ok, Keyword.put(plan, :sandbox_spec, spec)}
            {:refuse, message} -> sandbox_refusal("sandbox_refused", message)
          end
        end
    end
  end

  defp sandbox_grants(config, session_key) do
    with %{archetype: archetype} <- Org.get(Map.get(config, :db, DB), session_key),
         {:ok, grants} <- Archetypes.sandbox(archetype) do
      {:ok, grants}
    else
      {:refused, message} ->
        sandbox_refusal(
          "archetype_sandbox_refused",
          "This session's archetype is sandboxed: #{message}"
        )

      # Launching without grants would run outside the sandbox this key names.
      nil ->
        sandbox_refusal(
          "archetype_sandbox_changed",
          "This session's archetype no longer declares [sandbox]. Retry the turn."
        )
    end
  end

  defp sandbox_refusal(code, message), do: {:error, %{code: code, message: message}}

  # The identity the harness itself would use for this adapter unsandboxed.
  defp sandbox_harness_identity(module, identity, host) do
    case Tightbeam.Sandbox.parse_identity(identity) do
      nil ->
        identity

      {slot, session_key} ->
        if Harness.session_adapter_scope?(module),
          do: module.session_adapter_key(session_key, host) |> elem(1),
          else: slot
    end
  end

  # A launch holds its home's writer lock so a writer and a running harness
  # never share the home. Provider accounts write and remove every harness's
  # sign-ins; sign-in renewal writes only those its adapter says it does.
  defp locks_launches?(config, module) do
    Map.get(config, :provider_accounts_enabled, false) or
      (Tightbeam.FeatureFlags.sign_in_renewal?() and module.renews_as_account_writer?())
  end

  # Whether a launch under `key` holds the home's lock file for as long as it
  # runs. Only one process can, so a harness that runs several in one home, as
  # its adapter's key scopes say, does not: its launches are refused during a
  # write, and writers refused while any of them runs, by the durable records.
  defp holds_lock_file?(key) do
    case Harness.adapter_key_scope(key) do
      :readiness -> false
      {:session, _} -> false
      _ -> true
    end
  end

  @doc false
  def account_target(config, host) do
    with {:ok, host_config} <- Map.fetch(hosts_for(config), host) do
      {:ok, harness_target(config, host, host_config, Map.get(config, :sh, &system_cmd/1))}
    else
      :error -> {:error, :unknown_host}
    end
  end

  defp harness_target(config, host, host_config, sh) do
    Map.merge(
      %{
        base_dir: config.base_dir,
        host_config: host_config,
        host_name: host,
        sh: sh,
        cli_bin: Map.get(config, :cli_bin, Path.join(config.base_dir, "bin")),
        default_model: Map.get(config, :default_model),
        accounts: Map.take(config, [:provider_accounts_enabled, :db])
      },
      Map.get(config, :harness_target_overrides, %{})
    )
  end

  @doc false
  def adapter_opts!(config, key) do
    {:ok, opts} = adapter_opts(config, key)
    opts
  end

  @doc "Preview the exact PATH an adapter on a configured host will receive."
  @spec toolchain_path_preview(map(), String.t()) :: String.t()
  def toolchain_path_preview(config, host) do
    config
    |> hosts_for()
    |> Map.fetch!(host)
    |> then(&adapter_path(config, &1))
  end

  @doc "The PATH an adapter on this host receives. A satellite's can end in its own `$PATH`."
  @spec adapter_path(map(), map()) :: String.t()
  def adapter_path(config, %{ssh: ssh} = host_config) do
    case Map.fetch(host_config, :toolchain_dirs) do
      {:ok, dirs} ->
        cli_bin = if ssh, do: host_config[:cli_bin], else: local_cli_bin(config)

        [cli_bin | dirs ++ @posix_path]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(":")

      :error when is_nil(ssh) ->
        local_cli_bin(config) <> ":" <> (System.get_env("PATH") || "")

      :error ->
        "#{host_config[:cli_bin] || ""}:$PATH"
    end
  end

  # The gateway installs its own CLI at <base>/bin and puts that on the adapter
  # config as :cli_bin (Gateway.install_cli_bin/1). Home-only deliveries (turn
  # boundary, set_harness) run with the plain gateway config, which carries no
  # :cli_bin — derive the same location rather than crash on the missing key.
  defp local_cli_bin(config),
    do: Map.get(config, :cli_bin) || Path.join(config.base_dir, "bin")

  defp ensure_toolchain_dirs!(_host, host_config, _sh)
       when not is_map_key(host_config, :toolchain_dirs), do: :ok

  defp ensure_toolchain_dirs!(host, %{ssh: nil, toolchain_dirs: dirs}, _sh) do
    Enum.each(dirs, fn dir ->
      unless File.dir?(dir) do
        raise "host #{host} toolchain directory is unavailable at adapter start: #{dir}"
      end
    end)
  end

  defp ensure_toolchain_dirs!(host, %{ssh: destination, toolchain_dirs: dirs}, sh) do
    Enum.each(dirs, fn dir ->
      case sh.(["ssh" | @ssh_opts] ++ [destination, "test", "-d", dir]) do
        {_output, 0} ->
          :ok

        {_output, exit} ->
          raise "host #{host} toolchain directory is unavailable at adapter start (exit #{exit}): #{dir}"
      end
    end)
  end

  # The GitHub host capability reaches agents as a path, never as token bytes:
  # `tightbeam onboard github` banks a file-backed gh credential under the base
  # dir, and GH_CONFIG_DIR points gh (and git, through gh's credential helper)
  # at it. The OS login keychain is not an alternative here — agent processes
  # descend from the gateway daemon, and that context cannot read it
  # (errSecInteractionNotAllowed), so a keyring credential probes live from an
  # operator terminal while failing everywhere project work actually runs.
  # Unconditional, banked or not: pointing gh at an absent dir yields the
  # honest answer (needs_onboarding) where ambient fallback would let a store
  # agents cannot reach answer "live".
  defp github_env(base_dir), do: Tightbeam.GithubAuth.env(base_dir)

  @doc """
  Capture same-tier adapter boot inputs in the higher-tier coordinator.

  Adapter opts remain lazy because host delivery may block, but the credential
  lifecycle read must complete before the Adapter process is started.
  """
  @spec adapter_context(map(), adapter_key()) :: keyword()
  def adapter_context(config, {harness, identity_name, host}) do
    module = Harness.module!(harness)

    [credential_kind: adapter_slot_kind(config, module, host, account_slot(identity_name))]
  end

  defp launch_credential_kind(config, module, host, "acct_" <> _ = id),
    do: adapter_slot_kind(config, module, host, id)

  defp launch_credential_kind(config, module, host, _identity_name) do
    Harness.fixed_credential_kind(module) ||
      credential_kind(config, module.credential_provider(), host, module.wire_name())
  end

  defp adapter_slot_kind(%{provider_accounts_enabled: true} = config, module, host, "acct_" <> _ = id) do
    account = Tightbeam.ProviderAccountRows.get(Map.get(config, :db, DB), id)
    harness = module.wire_name()

    case account do
      %{
        "host" => ^host,
        "harness" => ^harness,
        "slot" => ^id,
        "kind" => "subscription",
        "loginState" => "signed_in"
      } ->
        :subscription

      _ ->
        :none
    end
  end

  defp adapter_slot_kind(_config, _module, _host, "acct_" <> _), do: :none

  defp adapter_slot_kind(config, module, host, _identity_name) do
    Harness.fixed_credential_kind(module) ||
      credential_kind(
        config,
        Harness.runtime_credential_providers(module),
        host,
        module.wire_name()
      )
  end

  defp account_slot("acct_" <> _ = slot), do: slot

  defp account_slot(identity_name) do
    case Tightbeam.Sandbox.parse_identity(identity_name) do
      {slot, _session_key} -> slot
      nil -> "shared"
    end
  end

  @doc "Derive the stored name for a normalized overridden identity."
  @spec identity_name(map(), Archetypes.t(), map() | nil, atom()) :: String.t()
  def identity_name(_config, archetype, nil, _harness), do: archetype.name

  def identity_name(config, archetype, overrides, harness) do
    identity_name(config, archetype, overrides, harness, archetype.name)
  end

  @doc false
  @spec identity_name(map(), Archetypes.t(), map(), atom(), String.t()) :: String.t()
  def identity_name(_config, archetype, nil, _harness, _source_identity_name), do: archetype.name

  def identity_name(config, archetype, overrides, _harness, source_identity_name) do
    effective =
      Archetypes.effective(archetype, overrides,
        base_dir: config.base_dir,
        identity_name: source_identity_name
      )

    digest = effective_identity_fingerprint(effective)
    archetype.name <> "--" <> binary_part(digest, 0, 16)
  end

  @doc "Resolve an adapter identity name back to its base and effective archetypes."
  @spec resolve_identity!(map(), String.t()) :: {Archetypes.t(), Archetypes.t(), map() | nil}
  def resolve_identity!(config, identity_name) do
    if String.contains?(identity_name, "--") do
      db = Map.get(config, :db, Tightbeam.DB)

      case Org.all_by_identity_name(db, identity_name) do
        [] ->
          raise ArgumentError, "no session carries identity #{identity_name}"

        sessions ->
          resolved =
            Enum.map(sessions, fn session ->
              base =
                Archetypes.get(session.archetype) ||
                  raise "unknown archetype: #{session.archetype}"

              effective =
                Archetypes.effective(base, session.overrides,
                  base_dir: config.base_dir,
                  db: db,
                  identity_name: identity_name
                )

              {effective_identity_fingerprint(effective), base, effective, session.overrides}
            end)

          case resolved |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
            [_fingerprint] ->
              [{_fingerprint, base, effective, overrides} | _] = resolved
              {base, effective, overrides}

            _fingerprints ->
              raise ArgumentError,
                    "identity name collision: sessions carry distinct effective content for #{identity_name}"
          end
      end
    else
      base = Archetypes.get(identity_name) || raise "unknown archetype: #{identity_name}"
      {base, base, nil}
    end
  end

  @doc """
  Resolve and execute a harness CLI's version command without contacting the
  harness service. A gateway config supplies the local installed-adapter
  context. A CLI bin directory alone performs standalone detection.
  """
  @spec harness_binary_probe(atom(), map() | String.t(), keyword()) ::
          {:ok, %{bin: String.t(), version: String.t()}}
          | {:error, :not_found}
          | {:error, {:exec_failed, String.t()}}
          | {:error, Harness.launch_refusal()}
  def harness_binary_probe(harness, config_or_bin, opts \\ [])

  def harness_binary_probe(harness, %{base_dir: base_dir} = config, opts) do
    module = Harness.module!(harness)
    host = local_host_name()
    local = %{base_dir: base_dir, ssh: nil}
    context = harness_target(config, host, local, Map.get(config, :sh, &system_cmd/1))

    target =
      context
      |> Map.merge(binary_probe_target(local_cli_bin(config), opts))
      |> Map.merge(%{
        cwd: Map.get(config, :cwd, File.cwd!()),
        selector_run: config[:sh_out] || (&system_cmd_out/1),
        boot?: Keyword.get(opts, :boot?, false),
        local_probe_env: fn names -> local_probe_env(config, host, module.wire_name(), names) end
      })

    Harness.probe_cli(module, target)
  end

  def harness_binary_probe(harness, cli_bin, opts) do
    target = Map.put(binary_probe_target(cli_bin, opts), :host_config, %{ssh: nil})
    Harness.probe_cli(Harness.module!(harness), target)
  end

  defp binary_probe_target(cli_bin, opts) do
    %{
      cli_bin: cli_bin,
      find_executable: Keyword.get(opts, :find_executable, &System.find_executable/1),
      timeout: Keyword.get(opts, :timeout, 2_000),
      run: Keyword.get(opts, :run, &system_cmd/1)
    }
  end

  defp local_probe_env(config, host, harness, names) do
    {dirs, overrides} =
      read_local_probe_settings(config, fn read ->
        dirs =
          read.("SELECT dir FROM host_toolchain_dirs WHERE host=?1 ORDER BY position", [host])
          |> Enum.map(fn [dir] -> dir end)

        names_sql = Enum.map_join(names, ",", fn _ -> "?" end)

        overrides =
          read.(
            """
            SELECT name,value FROM harness_env_overlays
            WHERE host=? AND harness=? AND name IN (#{names_sql})
            ORDER BY name
            """,
            [host, harness | names]
          )
          |> Enum.map(fn [name, value] -> {name, value} end)

        {dirs, overrides}
      end)

    local = if dirs == [], do: %{ssh: nil}, else: %{ssh: nil, toolchain_dirs: dirs}
    [{"PATH", adapter_path(config, local)} | overrides]
  end

  defp read_local_probe_settings(%{db: db}, read) when not is_nil(db) do
    read.(fn sql, params ->
      {:ok, rows} = DB.query(db, sql, params)
      rows
    end)
  end

  defp read_local_probe_settings(config, read) do
    # The installed-adapter preflight runs before the database owner starts.
    # Read only the existing local executable settings.
    case Tightbeam.LiveBaseAdmission.read_existing_state(config.base_dir, fn conn ->
           read.(&DB.run_query(conn, &1, &2))
         end) do
      {:ok, settings} -> settings
      :absent -> {[], []}
    end
  end

  defp account_login_ready(config, host, module, slot) do
    case managed_account(config, host, module, slot) do
      %{"loginState" => "needs_sign_in", "loginReason" => "rejected_by_provider"} ->
        {:error, %{code: "account_login_unusable", message: "Sign in to this account again."}}

      # A shared login found on its host that Tightbeam never signed in itself.
      # It has not been read yet, so let the harness try it.
      %{"slot" => "shared", "loginState" => "unknown", "signedInAt" => nil} ->
        :ok

      # A sign-in that started replacing this login and did not finish.
      %{"loginState" => "unknown", "loginReason" => "never_verified"} ->
        {:error, %{code: "account_login_unusable", message: "Sign in to this account again."}}

      %{"loginState" => "removed"} ->
        {:error, %{code: "account_removed", message: "This account has been removed."}}

      _ ->
        :ok
    end
  end

  defp account_subscription(config, host, module, slot) do
    case managed_account(config, host, module, slot) do
      %{"kind" => "subscription"} = account -> account
      _ -> nil
    end
  end

  defp managed_account(config, host, module, slot) do
    if Map.get(config, :provider_accounts_enabled, false) do
      Tightbeam.ProviderAccountRows.for_slot(Map.get(config, :db, DB), host, module.id(), slot)
    end
  end

  defp auth_event_handler(config, host, module, slot) do
    db = Map.get(config, :db, DB)
    account = account_subscription(config, host, module, slot)

    fn classification, event ->
      if classification == :terminal do
        Task.Supervisor.start_child(Tightbeam.TurnTaskSupervisor, fn ->
          case account do
            %{"loginState" => "signed_in"} ->
              if Tightbeam.Credentials.account_login_rejected?(config, account) do
                HarnessHealth.confirm_account_login_unusable(
                  db,
                  account["id"],
                  account["signedInAt"]
                )
              end

            nil when slot == "shared" ->
              persist_terminal_auth_event(db, host, module, event)

            _ ->
              :ok
          end
        end)

        :ok
      end
    end
  end

  defp persist_terminal_auth_event(db, host, module, event) do
    # Preserve adapter-confirmed terminal evidence when parking cannot be
    # attempted, except evidence its adapter says needs confirming first.
    mark_result =
      try do
        Tightbeam.Credentials.mark_terminal(
          module.credential_provider(),
          event,
          Tightbeam.Credentials.server(host)
        )
      catch
        :exit, reason -> {:error, {:credential_owner_exit, reason}}
      end

    mark_result =
      case mark_result do
        {:error, {:credential_owner_exit, reason}} = owner_exit ->
          Logger.error(
            "credential owner unavailable for #{module.id()} on #{host}: #{inspect(reason)}"
          )

          if Harness.auth_event_needs_confirmation?(module, event) do
            owner_exit
          else
            :confirmed_terminal_owner_exit
          end

        result ->
          result
      end

    # A failed park still means confirmed invalid credentials. An ambiguous
    # status (including an unavailable confirmation probe) is not auth-dead.
    case mark_result do
      :ignored ->
        Logger.info("unconfirmed logged-out status ignored for #{module.id()} on #{host}")

      {:error, {:auth_status_unconfirmed, reason}} ->
        Logger.warning(
          "auth status unconfirmed for #{module.id()} on #{host}: #{inspect(reason)}"
        )

      {:error, {:credential_owner_exit, _reason}} ->
        :ok

      result ->
        try do
          HarnessHealth.observe_provider_invalidation(db, module.id(), host, event,
            principal: "process:tightbeam/provider:#{module.credential_provider()}"
          )
        rescue
          error ->
            Logger.error(
              "harness auth incident record failed for #{module.id()} on #{host}: " <>
                Exception.format(:error, error, __STACKTRACE__)
            )
        end

        if match?({:error, _}, result) do
          Logger.error(
            "credential park failed for #{module.credential_provider()} on #{host}: #{inspect(result)}"
          )
        end
    end
  end

  defp subagent_event_handler(config, host, module) do
    db = Map.get(config, :db, Tightbeam.DB)

    fn harness_session_id, update ->
      context = %{
        harness: module.id(),
        machine: host,
        harness_session_id: harness_session_id
      }

      captured =
        try do
          Tightbeam.SubagentMarkers.capture_update(
            db,
            module.id(),
            host,
            harness_session_id,
            update
          )
        rescue
          error -> {:capture_failed, {:error, error, __STACKTRACE__}}
        catch
          kind, reason -> {:capture_failed, {kind, reason, __STACKTRACE__}}
        end

      case captured do
        :skip ->
          :ok

        {:capture_failed, failure} ->
          {:error, context, failure}

        captured ->
          event_ref = make_ref()

          case Task.Supervisor.start_child(Tightbeam.TurnTaskSupervisor, fn ->
                 receive do
                   {:consume_subagent_event, ^event_ref, adapter} ->
                     result =
                       try do
                         case Tightbeam.SubagentMarkers.consume_captured(
                                captured,
                                db,
                                Tightbeam.WakeScheduler
                              ) do
                           {:error, reason} -> {:error, {:refused, reason}}
                           marker -> {:ok, marker}
                         end
                       rescue
                         error -> {:error, {:error, error, __STACKTRACE__}}
                       catch
                         kind, reason -> {:error, {kind, reason, __STACKTRACE__}}
                       end

                     send(adapter, {:subagent_event_ingested, event_ref, result})
                 end
               end) do
            {:ok, pid} -> {:async, event_ref, pid, context}
            {:error, reason} -> {:error, context, {:task_start_failed, reason}}
          end
      end
    end
  end

  @doc """
  Materialize the home for an adapter key on its host per the moduledoc.
  Returns the home path AS SEEN BY THE ADAPTER PROCESS (local path for
  local, remote path for remote). opts: :sh (injectable runner,
  `(cmd :: [String.t()]) -> {output :: String.t(), exit :: integer()}`);
  :sh_out (the corresponding stdout-only runner for credential bytes);
  :model (a `Model.t()` to pin instead of the org default — the caller passes
  the provisioning session's resolved model so adapter acceptance tracks
  selection).
  """
  @spec deliver_home(map(), adapter_key(), keyword()) :: String.t()
  def deliver_home(config, {_harness, _identity_name, _host} = key, opts \\ []) do
    {home, _projected_opts} =
      deliver_home_with_metadata(config, key, opts)

    home
  end

  defp deliver_home_with_metadata(config, {harness, identity_name, host}, opts) do
    host_config = Map.fetch!(hosts_for(config), host)
    module = Harness.module!(harness)

    if Harness.local_only?(module) and not is_nil(host_config.ssh) do
      raise ArgumentError,
            "#{module.wire_name()} execution identity is local-only; SSH hosts are unsupported"
    end

    sh = Keyword.get(opts, :sh, &system_cmd/1)

    sh_out =
      Keyword.get_lazy(opts, :sh_out, fn ->
        if Keyword.has_key?(opts, :sh), do: sh, else: &system_cmd_out/1
      end)

    rails = Rails.hook_settings(harness)
    # The GitHub statute check and artifact observation call the `tightbeam`
    # helper (and `gh`) by bare name. A harness whose launcher pins PATH names
    # the PATH its hooks need. Only then is the adapter PATH built; other
    # harnesses must not require `cli_bin` here (deliver_home also runs for
    # home-only projections with minimal configs).
    rails_path = Harness.rails_path(module, fn -> adapter_path(config, host_config) end)

    desired = %{
      harness: harness,
      machine: host,
      rails: rails,
      rails_path: rails_path,
      # The pinned model tracks the SESSION'S resolved selection when the caller
      # supplies one (`:model`), falling back to the org default only when there
      # is no session context (adapter cold-boot). The claude adapter's offered
      # /accepted model set follows this home pin, so pinning the
      # selected model is what makes the adapter accept it at session/new — the
      # cure for the accepted-then-dead class.
      default_model: Keyword.get(opts, :model) || Map.get(config, :default_model)
    }

    target = %{
      base_dir: config.base_dir,
      host_config: host_config,
      host_name: host,
      sh: sh,
      sh_out: sh_out
    }

    slot = account_slot(identity_name)

    account_home =
      Keyword.get_lazy(opts, :resolved_home, fn ->
        Credentials.resolved_home(config, target, harness, slot)
      end)

    {home, desired} =
      case Tightbeam.Sandbox.parse_identity(identity_name) do
        {_slot, session_key} ->
          sandbox_home(config, target, module, account_home, session_key, desired, opts)

        nil ->
          {account_home, desired}
      end

    result =
      if slot == "shared" and home == Homes.home_path(host_config.base_dir, host, harness) do
        module.reconcile_home(target, home, desired)
      else
        Homes.project_account(target, desired, slot, home)
      end

    projected_opts =
      Harness.home_projected(module, Map.fetch!(result, :home_path), %{
        base_dir: host_config.base_dir,
        config: config,
        rails: rails,
        rails_path: rails_path,
        publisher: fn -> Path.join(local_cli_bin(config), "tightbeam") end
      })

    {Map.fetch!(result, :home_path), projected_opts}
  end

  # A sandboxed session has a home of its own, made afresh at each launch. A
  # later delivery only pins its model, for this process and for the next.
  defp sandbox_home(config, target, module, account_home, session_key, desired, opts) do
    if model = Keyword.get(opts, :model), do: Tightbeam.Sandbox.pin_model(session_key, model)

    model =
      Tightbeam.Sandbox.pinned_model(session_key) ||
        with(%{model: model} <- Org.get(Map.get(config, :db, DB), session_key), do: model)

    home =
      if Keyword.get(opts, :launch, false),
        do: Tightbeam.Sandbox.reset_home(target, module, account_home, session_key),
        else: Tightbeam.Sandbox.home_dir(target.host_config, session_key, module.id())

    {home, %{desired | default_model: model || desired.default_model}}
  end

  @doc """
  What of a session's sandbox on a host outlives it, for
  `Tightbeam.WorkspaceCleanup`: its `root`, and as `{harness, path}` what each
  harness's private home keeps.
  """
  def sandbox_history(config, host, session_key) do
    {:ok, target} = account_target(config, host)

    kept =
      for module <- Harness.all(),
          home = Tightbeam.Sandbox.home_dir(target.host_config, session_key, module.id()),
          path <- module.sandbox_home(target, home).keep,
          do: {to_string(module.id()), path}

    %{root: Tightbeam.Sandbox.root(target.host_config, session_key), kept: kept}
  end

  defp effective_identity_fingerprint(effective) do
    skill_names = effective.skills |> Enum.sort() |> Enum.intersperse(<<0>>)

    :crypto.hash(:sha256, [Archetypes.guidance(effective), <<0>>, skill_names])
    |> Base.encode16(case: :lower)
  end

  defp shell_quote(script), do: "'" <> String.replace(script, "'", "'\\''") <> "'"

  # A local-only harness launched remotely is refused through its own preflight
  # before any credential-store kind read (Placement.adapter_opts entry point).
  defp locality_before_kind(module, target, projected_home) do
    if Harness.local_only?(module) and get_in(target, [:host_config, :ssh]) != nil do
      module.preflight_launch(target, projected_home, [])
    else
      {:ok, []}
    end
  end

  defp credential_kind(config, providers, host, harness) when is_list(providers) do
    result =
      Enum.reduce_while(providers, nil, fn provider, first_error ->
        case read_credential_kind(config, provider, host) do
          {:error, reason} -> {:cont, first_error || reason}
          kind -> {:halt, {:ok, kind}}
        end
      end)

    case result do
      {:ok, kind} -> kind
      reason -> raise_credential_kind_refusal(reason, host, harness)
    end
  end

  defp credential_kind(config, provider, host, harness) when is_atom(provider),
    do: credential_kind(config, [provider], host, harness)

  defp raise_credential_kind_refusal(reason, host, harness) do
    code =
      case reason do
        {name, _detail} when is_atom(name) -> Atom.to_string(name)
        _other -> "host_unready"
      end

    raise Refusal,
      code: code,
      host: host,
      harness: harness,
      message: "credential kind for #{harness} on host #{host} is unreadable: #{inspect(reason)}"
  end

  defp read_credential_kind(%{credential_kind: kind}, _provider, _host)
       when is_atom(kind),
       do: kind

  defp read_credential_kind(%{credential_kind: kind}, provider, _host)
       when is_function(kind, 1),
       do: kind.(provider)

  defp read_credential_kind(%{credential_kind: kind}, provider, host)
       when is_function(kind, 2),
       do: kind.(provider, host)

  # Same seam shape as the gateway's and the catalog's credential reads: an
  # injected value or fun wins, otherwise the machine's own lifecycle owner is
  # asked.
  #
  # An unreachable lifecycle owner falls back to `:subscription` — the ONLY kind
  # that existed before this invariant. An owner that answers with an unreadable
  # store is different: it supplied a cause, so placement refuses the host with
  # that cause instead of passing an error tuple as a launch kind.
  defp read_credential_kind(_config, provider, host) do
    server = Tightbeam.Credentials.server(host)

    case GenServer.whereis(server) do
      nil ->
        :subscription

      _pid ->
        case Tightbeam.Credentials.kind(provider, server) do
          :none -> :subscription
          kind -> kind
        end
    end
  end

  defp system_cmd([command | args]), do: System.cmd(command, args, stderr_to_stdout: true)
  defp system_cmd_out([command | args]), do: System.cmd(command, args)

  defp safe_attachment_name(filename) when is_binary(filename) do
    name =
      filename
      |> String.replace("\\", "/")
      |> Path.basename()
      |> String.replace(~r/[\x00-\x1F\x7F]/u, "_")

    if name in ["", ".", ".."], do: "attachment", else: name
  end

  defp attachment_workdir(config, host, holder_session) do
    if config[:db] && Tightbeam.Ephemeral.session?(config.db, holder_session.session_key) do
      Process.get({__MODULE__, :turn_directory}) ||
        raise("ephemeral attachments require a turn directory")
    else
      host_workdir_path(host, holder_session.session_key)
    end
  end

  defp deliver_attachment_file(_config, %{ssh: nil}, source_path, workdir, name) do
    File.mkdir_p!(workdir |> Path.join(name) |> Path.dirname())
    mode = File.stat!(source_path).mode &&& 0o777
    Tightbeam.Harness.Support.replace_file!(workdir, name, File.read!(source_path), mode)
  end

  defp deliver_attachment_file(config, %{ssh: host}, source_path, workdir, name) do
    destination = Path.join(workdir, name)
    sh = Map.get(config, :sh, &system_cmd/1)
    parent = Path.dirname(destination)
    remote_script = "mkdir -p -- #{shell_quote(parent)}"
    run!(sh, ["ssh" | @ssh_opts] ++ [host, "sh", "-c", shell_quote(remote_script)])

    run!(sh, [
      "rsync",
      "-a",
      "-e",
      Enum.join(["ssh" | @ssh_opts], " "),
      source_path,
      "#{host}:#{destination}"
    ])

    :ok
  end

  defp holder_file_sha256(_config, %{ssh: nil}, path), do: file_sha256(path)

  defp holder_file_sha256(config, %{ssh: host}, path) do
    sh_out = Map.get(config, :sh_out, &system_cmd_out/1)
    script = "cat #{shell_quote(path)}"

    case sh_out.(["ssh" | @ssh_opts] ++ [host, "sh", "-c", shell_quote(script)]) do
      {bytes, 0} ->
        {:ok, sha256(bytes)}

      _ ->
        {:error, :destination_unreadable}
    end
  end

  defp file_sha256(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, sha256(bytes)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp run!(sh, command) do
    case sh.(command) do
      {_output, 0} -> :ok
      {_output, exit} -> raise "command failed with exit #{exit}: #{Enum.join(command, " ")}"
    end
  end
end
