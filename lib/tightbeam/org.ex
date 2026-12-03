defmodule Tightbeam.Org.DisplayNameError do
  @moduledoc false
  defexception [:code, :message]
end

defmodule Tightbeam.Org do
  @moduledoc """
  Session registry for wire identity, organization identity, model provenance,
  and append-only harness-session pointer chains.
  """

  require Logger

  alias Tightbeam.{
    AdminProjection,
    DB,
    EventLog,
    Keyset,
    NoticeBatcher,
    Supervision,
    TerminalCredentialFailure,
    Wakes
  }

  alias Tightbeam.DB.Txn

  @doc "Current lineage parent, with immutable spawning provenance as the fallback."
  def current_parent(db, session_key) do
    case DB.query(db, "SELECT #{current_parent_sql("s")} FROM sessions s WHERE s.sessionKey=?1", [
           session_key
         ]) do
      {:ok, [[parent]]} -> parent
      {:ok, []} -> nil
    end
  end

  @doc false
  # SQL consumers (including recursive authority queries) use the same resolver.
  # The alias is source-owned SQL, never caller input.
  # Keep eventSeq order within each history; writers use createdAt strictly after
  # both histories so their latest entries can be compared across the two tables.
  def current_parent_sql(session_alias) do
    key = "#{session_alias}.sessionKey"

    "COALESCE((CASE WHEN EXISTS (" <>
      "SELECT 1 FROM session_retirement_parent_moves rm " <>
      "WHERE rm.childSessionKey=#{key}) THEN CASE WHEN " <>
      "COALESCE((SELECT rp.createdAt FROM session_reparent_events rp " <>
      "WHERE rp.childSessionKey=#{key} ORDER BY rp.eventSeq DESC LIMIT 1), -1) > " <>
      "(SELECT rm.createdAt FROM session_retirement_parent_moves rm " <>
      "WHERE rm.childSessionKey=#{key} ORDER BY rm.eventSeq DESC LIMIT 1) THEN " <>
      "(SELECT rp.newCurrentParentSessionKey FROM session_reparent_events rp " <>
      "WHERE rp.childSessionKey=#{key} ORDER BY rp.eventSeq DESC LIMIT 1) ELSE " <>
      "(SELECT rm.newCurrentParentSessionKey FROM session_retirement_parent_moves rm " <>
      "WHERE rm.childSessionKey=#{key} ORDER BY rm.eventSeq DESC LIMIT 1) END ELSE " <>
      "(SELECT rp.newCurrentParentSessionKey FROM session_reparent_events rp " <>
      "WHERE rp.childSessionKey=#{key} ORDER BY rp.eventSeq DESC LIMIT 1) END), " <>
      "#{session_alias}.spawnedBy)"
  end

  @doc false
  # Historical schema migrations keep the predecessor trigger byte shape; the
  # retirement-move resolver is installed by its own later migration.
  def current_parent_reparent_sql(session_alias) do
    "COALESCE((SELECT rp.newCurrentParentSessionKey FROM session_reparent_events rp " <>
      "WHERE rp.childSessionKey=#{session_alias}.sessionKey ORDER BY rp.eventSeq DESC LIMIT 1), " <>
      "#{session_alias}.spawnedBy)"
  end

  @doc false
  def next_current_parent_event_at_in_txn(%Txn{} = txn, session_key) do
    [[latest]] =
      Txn.q(
        txn,
        """
        SELECT MAX(createdAt) FROM (
          SELECT createdAt FROM session_reparent_events WHERE childSessionKey=?1
          UNION ALL
          SELECT createdAt FROM session_retirement_parent_moves WHERE childSessionKey=?1
        )
        """,
        [session_key]
      )

    max(now(), (latest || 0) + 1)
  end

  @doc false
  def record_retirement_parent_move_in_txn(
        %Txn{} = txn,
        owner_user_id,
        session_key,
        retired_target_session_key,
        new_parent_session_key,
        principal_ref,
        retirement_request_id,
        idempotency_key
      ) do
    previous_parent_session_key = current_parent(txn, session_key)

    if previous_parent_session_key == new_parent_session_key do
      :unchanged
    else
      event_id = "trm_" <> Tightbeam.Id.uuid4()
      created_at = next_current_parent_event_at_in_txn(txn, session_key)

      {_change, session, event} =
        mutate_session_in_txn(txn, session_key, fn ->
          Txn.q(
            txn,
            """
            INSERT INTO session_retirement_parent_moves
              (eventId,ownerUserId,childSessionKey,retiredTargetSessionKey,
               previousCurrentParentSessionKey,newCurrentParentSessionKey,
               retirementRequestId,principalRef,idempotencyKey,createdAt)
            VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
            """,
            [
              event_id,
              owner_user_id,
              session_key,
              retired_target_session_key,
              previous_parent_session_key,
              new_parent_session_key,
              retirement_request_id,
              principal_ref,
              idempotency_key,
              created_at
            ]
          )

          %{event_id: event_id, created_at: created_at}
        end)

      [[new_parent_display_name]] =
        Txn.q(txn, "SELECT displayName FROM sessions WHERE sessionKey=?1", [
          new_parent_session_key
        ])

      Map.merge(event, %{
        session_key: session_key,
        display_name: session.display_name,
        previous_parent_session_key: previous_parent_session_key,
        new_parent_session_key: new_parent_session_key,
        new_parent_display_name: new_parent_display_name
      })
    end
  end

  alias Tightbeam.Firehose.Publisher
  alias Tightbeam.Model

  @doc """
  Organizational parent, distinct from creation provenance and authority lineage.

  Each user's Main is a root. Other sessions retain their current lineage parent
  when present, otherwise Main represents the user's organizational ownership.
  Its stable key also represents the root before Main is materialized.
  This projection never changes `spawned_by`, `owner_user_id`, or `current_parent`.
  """
  def topology_parent(db, session_key) do
    case DB.query(
           db,
           "SELECT #{topology_parent_sql("s")} FROM sessions s WHERE s.sessionKey=?1",
           [
             session_key
           ]
         ) do
      {:ok, [[parent]]} -> parent
      {:ok, []} -> nil
    end
  end

  @doc false
  # Source-owned alias only, as with current_parent_sql/1. No duplicate stored edge.
  def topology_parent_sql(session_alias) do
    main = "('agent:main:clawline:' || #{session_alias}.ownerUserId || ':main')"

    "CASE WHEN #{session_alias}.sessionKey = #{main} THEN NULL " <>
      "ELSE COALESCE(#{current_parent_sql(session_alias)}, #{main}) END"
  end

  @type db :: GenServer.server()

  @typedoc """
  A session row. Identity-is-data: `origin`/`spawned_by` record WHO created it
  (provenance is append-only fact, not judgment); `handle` is the vestigial
  spawn-time name record; `archetype`/`harness`/`provider`/`model` are the current
  tuning.
  """
  @type session :: %{
          session_key: String.t(),
          display_name: String.t(),
          kind: String.t(),
          order_index: integer(),
          is_built_in: boolean(),
          adopted: boolean(),
          owner_user_id: String.t(),
          origin: String.t(),
          spawned_by: String.t() | nil,
          topology_parent: String.t() | nil,
          handle: String.t() | nil,
          archetype: String.t(),
          overrides: map() | nil,
          identity_name: String.t(),
          identity_revision: String.t() | nil,
          identity_render_contract: String.t() | nil,
          identity_guidance_digest: String.t() | nil,
          cli_token: String.t() | nil,
          harness: String.t(),
          provider: String.t(),
          model: Model.t() | nil,
          host: String.t(),
          cleared_through_seq: integer(),
          state: String.t(),
          mechanical_status: String.t(),
          running_model: running_model() | nil,
          created_at: integer(),
          updated_at: integer()
        }

  @typedoc "The model a session's harness reports it is running right now; nil when unknown."
  @type running_model :: %{id: String.t(), label: String.t() | nil, harness: String.t()}

  @typedoc "One link in a session's append-only harness-session pointer chain."
  @type pointer :: %{
          session_key: String.t(),
          harness_session_id: String.t(),
          source_session_ref: String.t(),
          harness: String.t(),
          machine: String.t(),
          reason: String.t(),
          created_at: integer()
        }

  @retirement_parent_moves_schema_objects [
    %{
      type: "table",
      name: "session_retirement_parent_moves",
      sql: """
      CREATE TABLE session_retirement_parent_moves (
        eventSeq INTEGER PRIMARY KEY AUTOINCREMENT,
        eventId TEXT NOT NULL UNIQUE,
        ownerUserId TEXT NOT NULL,
        childSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
        retiredTargetSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
        previousCurrentParentSessionKey TEXT REFERENCES sessions(sessionKey),
        newCurrentParentSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
        retirementRequestId TEXT NOT NULL,
        principalRef TEXT NOT NULL CHECK (length(principalRef)>0),
        idempotencyKey TEXT,
        createdAt INTEGER NOT NULL CHECK (createdAt>=0)
      )
      """
    },
    %{
      type: "index",
      name: "session_retirement_parent_moves_child",
      sql:
        "CREATE INDEX session_retirement_parent_moves_child ON session_retirement_parent_moves(childSessionKey,eventSeq)"
    },
    %{
      type: "index",
      name: "session_retirement_parent_moves_request",
      sql:
        "CREATE INDEX session_retirement_parent_moves_request ON session_retirement_parent_moves(retirementRequestId,eventSeq)"
    },
    %{
      type: "index",
      name: "session_retirement_parent_moves_idempotency",
      sql:
        "CREATE INDEX session_retirement_parent_moves_idempotency ON session_retirement_parent_moves(retiredTargetSessionKey,ownerUserId,idempotencyKey,eventSeq)"
    },
    %{
      type: "trigger",
      name: "session_retirement_parent_moves_no_update",
      sql:
        "CREATE TRIGGER session_retirement_parent_moves_no_update BEFORE UPDATE ON session_retirement_parent_moves BEGIN SELECT RAISE(ABORT,'session_retirement_parent_moves is append-only'); END"
    },
    %{
      type: "trigger",
      name: "session_retirement_parent_moves_no_delete",
      sql:
        "CREATE TRIGGER session_retirement_parent_moves_no_delete BEFORE DELETE ON session_retirement_parent_moves BEGIN SELECT RAISE(ABORT,'session_retirement_parent_moves is append-only'); END"
    }
  ]

  @doc false
  def retirement_parent_moves_schema_objects, do: @retirement_parent_moves_schema_objects

  @settings_ddl """
  CREATE TABLE IF NOT EXISTS org_settings (
    key       TEXT PRIMARY KEY,
    value     TEXT NOT NULL,
    updatedAt INTEGER NOT NULL
  );
  """

  @doc false
  def settings_ddl, do: @settings_ddl

  @ddl """
  CREATE TABLE IF NOT EXISTS sessions (
    sessionKey    TEXT PRIMARY KEY,
    displayName   TEXT NOT NULL,
    kind          TEXT NOT NULL DEFAULT 'custom' CHECK (kind IN ('main','dm','custom')),
    orderIndex    INTEGER NOT NULL DEFAULT 0,
    isBuiltIn     INTEGER NOT NULL DEFAULT 0,
    adopted       INTEGER NOT NULL DEFAULT 0,
    ownerUserId   TEXT NOT NULL,
    origin        TEXT NOT NULL,
    spawnedBy     TEXT,
    handle        TEXT UNIQUE,
    archetype     TEXT NOT NULL,
    overrides     TEXT,
    identityName  TEXT,
    identityRevision TEXT,
    identityRenderContract TEXT,
    identityGuidanceDigest TEXT,
    cliToken      TEXT,
    harness       TEXT NOT NULL CHECK (typeof(harness) = 'text' AND trim(harness, char(9,10,11,12,13,32)) <> ''),
    provider      TEXT NOT NULL CHECK (typeof(provider) = 'text' AND trim(provider, char(9,10,11,12,13,32)) <> ''),
    model         TEXT NOT NULL,
    thinkingLevel TEXT,
    modelContext  TEXT,
    host          TEXT NOT NULL DEFAULT 'local',
    clearedThroughSeq INTEGER NOT NULL DEFAULT 0,
    state         TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('active','retired')),
    mechanicalStatus TEXT NOT NULL DEFAULT 'idle'
                     CHECK (mechanicalStatus IN ('idle','running')),
    createdAt     INTEGER NOT NULL,
    updatedAt     INTEGER NOT NULL,
    runningModelId    TEXT,
    runningModelLabel TEXT,
    runningModelHarness TEXT
  );
  CREATE INDEX IF NOT EXISTS sessions_owner ON sessions (ownerUserId, state);
  CREATE TABLE IF NOT EXISTS harness_pointers (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    sessionKey       TEXT NOT NULL REFERENCES sessions(sessionKey),
    harnessSessionId TEXT NOT NULL,
    sourceSessionRef TEXT NOT NULL,
    harness          TEXT NOT NULL,
    machine          TEXT NOT NULL,
    reason           TEXT NOT NULL CHECK (reason IN ('created','loaded','fallback')),
    createdAt        INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS pointers_session ON harness_pointers (sessionKey, id);
  #{@settings_ddl}
  CREATE TABLE IF NOT EXISTS rail_scope_migrations (
    migrationId TEXT PRIMARY KEY,
    reportJson  TEXT NOT NULL,
    completedAt INTEGER NOT NULL
  );
  """

  @spec ensure_schema(db()) :: :ok | {:error, term()}
  @r1_ddl """
  CREATE TABLE IF NOT EXISTS sessions (
    sessionKey    TEXT PRIMARY KEY,
    displayName   TEXT NOT NULL,
    kind          TEXT NOT NULL DEFAULT 'custom' CHECK (kind IN ('main','dm','custom')),
    orderIndex    INTEGER NOT NULL DEFAULT 0,
    isBuiltIn     INTEGER NOT NULL DEFAULT 0,
    adopted       INTEGER NOT NULL DEFAULT 0,
    ownerUserId   TEXT NOT NULL,
    origin        TEXT NOT NULL,
    spawnedBy     TEXT,
    handle        TEXT UNIQUE,
    archetype     TEXT NOT NULL,
    overrides     TEXT,
    identityName  TEXT,
    identityRevision TEXT,
    identityRenderContract TEXT,
    identityGuidanceDigest TEXT,
    cliToken      TEXT,
    harness       TEXT NOT NULL CHECK (typeof(harness) = 'text' AND trim(harness, char(9,10,11,12,13,32)) <> ''),
    provider      TEXT NOT NULL CHECK (typeof(provider) = 'text' AND trim(provider, char(9,10,11,12,13,32)) <> ''),
    model         TEXT NOT NULL,
    thinkingLevel TEXT,
    modelContext  TEXT,
    host          TEXT NOT NULL DEFAULT 'local',
    clearedThroughSeq INTEGER NOT NULL DEFAULT 0,
    state         TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('active','retired')),
    createdAt     INTEGER NOT NULL,
    updatedAt     INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS sessions_owner ON sessions (ownerUserId, state);
  CREATE TABLE IF NOT EXISTS harness_pointers (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    sessionKey       TEXT NOT NULL REFERENCES sessions(sessionKey),
    harnessSessionId TEXT NOT NULL,
    sourceSessionRef TEXT NOT NULL,
    harness          TEXT NOT NULL,
    machine          TEXT NOT NULL,
    reason           TEXT NOT NULL CHECK (reason IN ('created','loaded','fallback')),
    createdAt        INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS pointers_session ON harness_pointers (sessionKey, id);
  #{@settings_ddl}
  """

  @doc false
  def ensure_r1_schema(db), do: ensure_schema_ddl(db, @r1_ddl)

  @running_model_columns ~w(runningModelId runningModelLabel runningModelHarness)

  # The published running model is additive and nullable, so a database opened
  # from any predecessor gains the columns here without a new schema stamp, as
  # messages.submitter did. Nothing is backfilled: null means "not reported".
  @doc false
  def ensure_running_model_columns(db \\ Tightbeam.DB) do
    {:ok, columns} = DB.query(db, "PRAGMA table_info(sessions)")
    present = MapSet.new(columns, &Enum.at(&1, 1))

    Enum.each(@running_model_columns, fn column ->
      unless MapSet.member?(present, column),
        do: :ok = DB.execute(db, "ALTER TABLE sessions ADD COLUMN #{column} TEXT")
    end)

    :ok
  end

  def ensure_schema(db \\ Tightbeam.DB), do: ensure_schema_ddl(db, @ddl)

  defp ensure_schema_ddl(db, schema_ddl) do
    result = DB.execute(db, schema_ddl)

    {:ok, _} =
      DB.query(db, "CREATE UNIQUE INDEX IF NOT EXISTS sessions_cli_token ON sessions(cliToken)")

    :ok =
      DB.execute(
        db,
        """
        CREATE INDEX IF NOT EXISTS pointers_source ON harness_pointers (sourceSessionRef, id);
        CREATE TRIGGER IF NOT EXISTS harness_pointer_reverse_unique
        BEFORE INSERT ON harness_pointers
        WHEN EXISTS (
          SELECT 1 FROM harness_pointers
          WHERE sourceSessionRef = NEW.sourceSessionRef
            AND sessionKey != NEW.sessionKey
        )
        BEGIN
          SELECT RAISE(ABORT, 'harness source session already belongs to another parent');
        END;
        """
      )

    with :ok <- result, do: AdminProjection.ensure_storage(db)
  end

  @doc "Read an organization setting, or nil when it is unset."
  @spec get_setting(db(), String.t()) :: String.t() | nil
  def get_setting(db \\ Tightbeam.DB, key) do
    {:ok, rows} = DB.query(db, "SELECT value FROM org_settings WHERE key = ?1", [key])

    case rows do
      [[value]] -> value
      [] -> nil
    end
  end

  @doc "Write an organization setting."
  @spec put_setting(db(), String.t(), String.t()) :: :ok
  def put_setting(db \\ Tightbeam.DB, key, value) do
    transaction!(db, fn txn ->
      put_setting_projected_in_txn(txn, key, value)
      :ok
    end)
  end

  @doc false
  @spec put_setting_in_txn(Txn.t(), String.t(), String.t()) :: :ok
  def put_setting_in_txn(%Txn{} = txn, key, value) do
    put_setting_projected_in_txn(txn, key, value)
    :ok
  end

  @doc false
  def put_setting_projected_in_txn(%Txn{} = txn, key, value) do
    if key == "default-archetype", do: Txn.assert_archetype_available!(txn, value)

    updated_at = now()

    Txn.q(
      txn,
      """
      INSERT INTO org_settings (key, value, updatedAt) VALUES (?1, ?2, ?3)
      ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt
      WHERE org_settings.value != excluded.value
      """,
      [key, value, updated_at]
    )

    changed = Txn.changes(txn) == 1

    if changed do
      AdminProjection.allocate_in_txn(txn, "config", key, updated_at)
    end

    %{changed: changed, projection: Tightbeam.StateResources.query_config(txn, key)}
  end

  @doc false
  @spec apply_notice_batching_lane_policy(
          map(),
          boolean(),
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) :: map()
  def apply_notice_batching_lane_policy(
        recipient_lane,
        enabled,
        policy_ref,
        selected_by,
        cause,
        at
      ) do
    transaction!(Tightbeam.DB, fn txn ->
      apply_notice_batching_lane_policy_in_txn(
        txn,
        recipient_lane,
        enabled,
        policy_ref,
        selected_by,
        cause,
        at
      )
    end)
  end

  @doc false
  @spec apply_notice_batching_lane_policy_in_txn(
          Txn.t(),
          map(),
          boolean(),
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) :: map()
  def apply_notice_batching_lane_policy_in_txn(
        %Txn{} = txn,
        recipient_lane,
        enabled,
        policy_ref,
        selected_by,
        cause,
        at
      ) do
    policy =
      NoticeBatcher.apply_lane_policy_in_txn(
        txn,
        recipient_lane,
        enabled,
        policy_ref,
        selected_by,
        cause,
        at
      )

    projection_key = [policy.recipient_address, policy.visibility_scope]

    row_version =
      AdminProjection.allocate_in_txn(
        txn,
        "notice batching lane policies",
        projection_key,
        at,
        item: JSON.encode!(policy)
      )

    EventLog.lifecycle_in_txn(
      txn,
      "notice_batching_lane_policy_applied",
      policy_ref,
      "recipientAddress=#{policy.recipient_address} visibilityScope=#{policy.visibility_scope} " <>
        "enabled=#{enabled} revision=#{policy.policy_revision} selectedBy=#{selected_by} " <>
        "cause=#{cause} selectedAt=#{at}"
    )

    Map.put(policy, :row_version, row_version)
  end

  @doc """
  Create a session. Required: `:display_name`, `:owner_user_id`, `:origin`,
  `:archetype`, `:harness`, `:provider`, `:model`. `:session_key` defaults to
  a fresh custom key. Raises on duplicate key/handle (UNIQUE) — spawn
  idempotency lives in the dispatch layer, not here.
  """
  @spec create(db(), map()) :: session()
  def create(db \\ Tightbeam.DB, input) do
    transaction!(db, fn txn -> create_in_txn(txn, input) end)
  end

  @doc false
  @spec create_in_txn(Txn.t(), map()) :: session()
  def create_in_txn(%Txn{} = txn, input) do
    Txn.assert_archetype_available!(txn, Map.fetch!(input, :archetype))
    validate_display_name!(txn, Map.fetch!(input, :display_name))

    session_key =
      Map.get(input, :session_key) || custom_session_key(Map.fetch!(input, :owner_user_id))

    validate_topology_creation!(txn, session_key, input)

    now = now()
    cli_token = session_token()
    %Model{} = model = Map.fetch!(input, :model)

    Txn.q(
      txn,
      """
        INSERT INTO sessions (sessionKey, displayName, kind, orderIndex, isBuiltIn, adopted,
          ownerUserId, origin, spawnedBy, handle, archetype, overrides, identityName,
          identityRevision, cliToken,
          harness, provider, model, thinkingLevel, modelContext, host, state, createdAt, updatedAt)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14,
          ?15, ?16, ?17, ?18, ?19, ?20, ?21, 'active', ?22, ?22)
      """,
      [
        session_key,
        Map.fetch!(input, :display_name),
        Map.get(input, :kind, "custom"),
        Map.get(input, :order_index, 0),
        if(Map.get(input, :is_built_in, false), do: 1, else: 0),
        if(Map.get(input, :adopted, false), do: 1, else: 0),
        Map.fetch!(input, :owner_user_id),
        Map.fetch!(input, :origin),
        Map.get(input, :spawned_by),
        Map.get(input, :handle),
        Map.fetch!(input, :archetype),
        encode_overrides(Map.get(input, :overrides)),
        Map.get(input, :identity_name, Map.fetch!(input, :archetype)),
        Map.get(input, :identity_revision),
        cli_token,
        Map.fetch!(input, :harness),
        Map.fetch!(input, :provider),
        model.family,
        model.effort,
        model.context,
        Map.fetch!(input, :host),
        now
      ]
    )

    session = must_get(txn, session_key)
    owner_user_id = Map.fetch!(input, :owner_user_id)

    if session_key == personal_session_key(owner_user_id) do
      :ok = TerminalCredentialFailure.reconcile_personal_session_in_txn(txn, owner_user_id)
    end

    publish_session_in_txn(txn, "session.spawned", session)

    if session.kind == "main" do
      Tightbeam.HarnessRecoveryNotice.retry_owner_in_txn(txn, owner_user_id, now)
    end

    session
  end

  @doc false
  @spec initial_display_name_in_txn(Txn.t(), String.t()) :: String.t()
  def initial_display_name_in_txn(%Txn{} = txn, base_name) when is_binary(base_name) do
    available_initial_display_name!(txn, base_name, 1)
  end

  defp available_initial_display_name!(txn, base_name, suffix) do
    candidate = if suffix == 1, do: base_name, else: "#{base_name} (#{suffix})"
    validate_display_name!(txn, candidate)
    candidate
  rescue
    error in Tightbeam.Org.DisplayNameError ->
      if error.code == "display_name_taken" do
        available_initial_display_name!(txn, base_name, suffix + 1)
      else
        reraise error, __STACKTRACE__
      end
  end

  # Main may be virtual until its first connection. Only an explicitly supplied
  # parent requires a stored session; the derived fallback never creates one.
  defp validate_topology_creation!(txn, key, input) do
    owner = Map.fetch!(input, :owner_user_id)
    main = personal_session_key(owner)
    parent = Map.get(input, :spawned_by)
    kind = Map.get(input, :kind, "custom")

    cond do
      key == main != (kind == "main") ->
        raise ArgumentError, "invalid topology root"

      key == main and parent != nil ->
        raise ArgumentError, "Main cannot have an organizational parent"

      parent == nil ->
        :ok

      parent == key ->
        raise ArgumentError, "topology cycle"

      true ->
        case get_in_txn(txn, parent) do
          %{owner_user_id: ^owner, state: "active"} ->
            validate_topology_ancestry!(txn, parent, owner, MapSet.new([key]))

          _ ->
            raise ArgumentError, "invalid organizational parent"
        end
    end
  end

  defp validate_display_name!(
         txn,
         display_name,
         excluding_session_key \\ nil,
         unchanged? \\ false
       )

  defp validate_display_name!(txn, display_name, excluding_session_key, unchanged?)
       when is_binary(display_name) do
    if String.trim(display_name) == "" do
      raise Tightbeam.Org.DisplayNameError,
        code: "display_name_empty",
        message: "display name must not be empty"
    end

    unless unchanged? do
      normalized = normalized_display_name(display_name)

      collision? =
        txn
        |> Txn.q("SELECT sessionKey, displayName FROM sessions ORDER BY sessionKey", [])
        |> Enum.any?(fn [session_key, existing_name] ->
          session_key != excluding_session_key and
            normalized_display_name(existing_name) == normalized
        end)

      if collision? do
        raise Tightbeam.Org.DisplayNameError,
          code: "display_name_taken",
          message: "display name is already in use"
      end
    end

    :ok
  end

  defp validate_display_name!(_txn, _display_name, _excluding_session_key, _unchanged?) do
    raise Tightbeam.Org.DisplayNameError,
      code: "display_name_invalid",
      message: "display name must be text"
  end

  defp normalized_display_name(display_name) do
    display_name
    |> String.trim()
    |> String.to_charlist()
    |> :string.casefold()
    |> List.to_string()
  end

  defp validate_topology_ancestry!(txn, key, owner, seen) do
    cond do
      MapSet.member?(seen, key) ->
        raise ArgumentError, "topology cycle"

      key == personal_session_key(owner) ->
        :ok

      true ->
        case get_in_txn(txn, key) do
          %{owner_user_id: ^owner} ->
            validate_topology_ancestry!(
              txn,
              topology_parent(txn, key),
              owner,
              MapSet.put(seen, key)
            )

          _ ->
            raise ArgumentError, "invalid organizational parent"
        end
    end
  end

  @doc "Fetch an active session by its CLI token, or nil."
  @spec by_cli_token(db(), String.t()) :: session() | nil
  def by_cli_token(db \\ Tightbeam.DB, token) do
    {:ok, rows} =
      DB.query_for(
        db,
        "auth.session_by_cli_token",
        select_session_sql() <> " WHERE cliToken = ?1 AND state = 'active'",
        [token]
      )

    case rows do
      [row] -> to_session(row)
      [] -> nil
    end
  end

  @doc "Fetch the exact active session key bound to a session bearer, or nil."
  @spec active_session_key_by_cli_token(db(), String.t()) :: String.t() | nil
  def active_session_key_by_cli_token(db \\ Tightbeam.DB, token)

  def active_session_key_by_cli_token(db, token) when is_binary(token) do
    case DB.query_for(
           db,
           "auth.session_by_cli_token",
           "SELECT sessionKey FROM sessions WHERE cliToken = ?1 AND state = 'active'",
           [token]
         ) do
      {:ok, [[session_key]]} ->
        session_key

      {:ok, []} ->
        nil

      # A partial synthetic database may intentionally omit the session
      # catalog. It cannot establish a session principal, so let the caller
      # continue to the exact device-token lookup instead of crashing before
      # that authority can be checked.
      {:error, reason} ->
        {kind, message} = session_token_lookup_failure(reason)
        Logger.warning("active session token lookup failed (#{kind}): #{message}")
        nil
    end
  end

  def active_session_key_by_cli_token(_db, _token), do: nil

  # SQLite and exception messages can contain data. Only known database
  # diagnostics and exception types from this read are safe to log.
  defp session_token_lookup_failure(%MatchError{term: {:error, message}}),
    do: {MatchError, session_token_sqlite_message(message)}

  defp session_token_lookup_failure(%DB.Error{message: message}),
    do: {DB.Error, session_token_sqlite_message(message)}

  defp session_token_lookup_failure(%kind{} = error)
       when kind in [DB.Overloaded, DB.DeadlineExceeded, DB.Timeout],
       do: {kind, Exception.message(error)}

  defp session_token_lookup_failure(%kind{}), do: {kind, "database read failed"}
  defp session_token_lookup_failure(_), do: {:unknown, "database read failed"}

  defp session_token_sqlite_message(message)
       when message in [
              "no such table: sessions",
              "no such column: cliToken",
              "database is locked",
              "database table is locked",
              "database disk image is malformed",
              "disk I/O error",
              "interrupted"
            ],
       do: message

  defp session_token_sqlite_message(_), do: "SQLite read failed"

  @doc "Fetch a session by key, or nil."
  @spec get(db(), String.t()) :: session() | nil
  def get(db \\ Tightbeam.DB, session_key) do
    {:ok, rows} = DB.query(db, select_session_sql() <> " WHERE sessionKey = ?1", [session_key])

    case rows do
      [row] -> to_session(row)
      [] -> nil
    end
  end

  @doc false
  @spec owner_user_id_in_txn(Txn.t(), String.t() | nil) :: String.t() | nil
  def owner_user_id_in_txn(%Txn{} = txn, session_key) do
    case Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey = ?1", [session_key]) do
      [[owner_user_id]] -> owner_user_id
      [] -> nil
    end
  end

  @doc false
  @spec get_in_txn(Txn.t(), String.t()) :: session() | nil
  def get_in_txn(%Txn{} = txn, session_key) do
    case Txn.q(txn, select_session_sql() <> " WHERE sessionKey = ?1", [session_key]) do
      [row] -> to_session(row)
      [] -> nil
    end
  end

  @doc """
  Sessions for a user. `is_admin: true` returns ALL active sessions — a
  management capability. WIRE CALLERS MUST PASS `false`: chat catalogs,
  replay, and broadcast are owner-only for everyone, admin included (spec
  §Multi-user: admin is powers, not a merged feed).
  """
  @spec list_for_user(db(), String.t(), boolean()) :: [session()]
  def list_for_user(db \\ Tightbeam.DB, user_id, is_admin) do
    {where, params, order} =
      if is_admin do
        {"state = 'active'", [], "ownerUserId, orderIndex, createdAt"}
      else
        {"ownerUserId = ?1 AND state = 'active'", [user_id], "orderIndex, createdAt"}
      end

    {:ok, rows} =
      DB.query(db, select_session_sql() <> " WHERE #{where} ORDER BY #{order}", params)

    Enum.flat_map(rows, fn row ->
      try do
        [to_session(row)]
      rescue
        error in JSON.DecodeError ->
          Logger.warning(
            "session #{hd(row)} unavailable: invalid overrides (#{JSON.DecodeError}): " <>
              "#{overrides_decode_detail(error.message)} at byte offset #{error.offset}"
          )

          []
      end
    end)
  end

  defp overrides_decode_detail("unexpected end of JSON binary" <> _), do: "unexpected end of JSON"
  defp overrides_decode_detail("invalid byte " <> _), do: "invalid byte"
  defp overrides_decode_detail("unexpected sequence " <> _), do: "unexpected sequence"
  defp overrides_decode_detail(_), do: "invalid JSON"

  @doc "Return one bounded owner-only active-session page in the existing UI order."
  def list_for_user_page(db, user_id, boundary, limit) do
    case DB.transaction(db, fn txn ->
           query = fn sql, params -> Txn.q(txn, sql, params) end

           Keyset.page(
             query,
             select_session_sql(),
             "sessions",
             "ownerUserId = ? AND state = 'active'",
             [user_id],
             ["orderIndex", "createdAt", "sessionKey"],
             boundary,
             limit,
             fn row -> [Enum.at(row, 3), Enum.at(row, 26), hd(row)] end
           )
         end) do
      {:ok, page} -> %{rows: Enum.map(page.rows, &to_session/1), flags: page}
      {:error, error} -> raise error
    end
  end

  @doc "Every session, including retired rows, in deterministic creation order."
  @spec list_all(db()) :: [session()]
  def list_all(db \\ Tightbeam.DB) do
    {:ok, rows} = DB.query(db, select_session_sql() <> " ORDER BY createdAt, sessionKey")
    Enum.map(rows, &to_session/1)
  end

  @doc "An active session carrying an effective identity name, or nil."
  @spec active_by_identity_name(db(), String.t()) :: session() | nil
  def active_by_identity_name(db \\ Tightbeam.DB, identity_name) do
    case active_all_by_identity_name(db, identity_name) do
      [session | _] -> session
      [] -> nil
    end
  end

  @doc "All active sessions carrying an effective identity name."
  @spec active_all_by_identity_name(db(), String.t()) :: [session()]
  def active_all_by_identity_name(db \\ Tightbeam.DB, identity_name) do
    {:ok, rows} =
      DB.query(
        db,
        select_session_sql() <>
          " WHERE identityName = ?1 AND state = 'active' ORDER BY createdAt, sessionKey",
        [identity_name]
      )

    Enum.map(rows, &to_session/1)
  end

  @doc "Every session carrying an identity name, including retired rows."
  @spec all_by_identity_name(db(), String.t()) :: [session()]
  def all_by_identity_name(db \\ Tightbeam.DB, identity_name) do
    {:ok, rows} =
      DB.query(
        db,
        select_session_sql() <> " WHERE identityName = ?1 ORDER BY createdAt, sessionKey",
        [identity_name]
      )

    Enum.map(rows, &to_session/1)
  end

  @doc "Whether any session row still references an effective identity name."
  @spec identity_name_exists?(db(), String.t()) :: boolean()
  def identity_name_exists?(db \\ Tightbeam.DB, identity_name) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM sessions WHERE identityName = ?1", [identity_name])

    count > 0
  end

  @doc "Rename a session (raises if unknown). Returns the updated session."
  @spec rename(db(), String.t(), String.t()) :: session()
  def rename(db \\ Tightbeam.DB, session_key, display_name) do
    transaction!(db, fn txn ->
      current = must_get(txn, session_key)

      validate_display_name!(
        txn,
        display_name,
        session_key,
        display_name == current.display_name
      )

      update_in_txn(txn, session_key, "displayName = ?2", [display_name])
    end)
  end

  @doc """
  Set a session's adoption — the client-side view-membership flag (the `tune`
  adopt write). Agent- and substrate-started sessions exist and are addressable
  whether or not they are adopted; adoption only decides whether the chat client
  lists the session by default. Returns the updated session.
  """
  @spec set_adopted(db(), String.t(), boolean()) :: session()
  def set_adopted(db \\ Tightbeam.DB, session_key, adopted) do
    update(db, session_key, "adopted = ?2", [if(adopted, do: 1, else: 0)])
  end

  @doc """
  Retune a session's engine wholesale — harness+provider+model (the `tune`
  set_harness write). Same identity, different engine: the next turn's
  adapter checkout targets the new harness; the old harness session can't
  load there, so the existing fallback pointer path starts a fresh model
  context. Chat history is substrate-side and unaffected. Returns the
  updated session.
  """
  @spec set_harness(db(), String.t(), String.t(), String.t(), Model.t()) :: session()
  def set_harness(db \\ Tightbeam.DB, session_key, harness, provider, model) do
    transaction!(db, fn txn ->
      current = must_get(txn, session_key)

      case swap_model_in_txn(
             txn,
             session_key,
             {current.model, current.harness},
             {model, harness, provider}
           ) do
        {:ok, session} -> session
        {:duplicate, session} -> session
        :stale -> raise "model mutation race"
      end
    end)
  end

  @doc "Retune a session's model+provider (the `tune` verb's write). Returns the updated session."
  @spec set_model(db(), String.t(), Model.t(), String.t()) :: session()
  def set_model(db \\ Tightbeam.DB, session_key, model, provider) do
    transaction!(db, fn txn ->
      current = must_get(txn, session_key)

      case swap_model_in_txn(
             txn,
             session_key,
             {current.model, current.harness},
             {model, current.harness, provider}
           ) do
        {:ok, session} -> session
        {:duplicate, session} -> session
        :stale -> raise "model mutation race"
      end
    end)
  end

  @doc "Serialized expected-version mutation seam for every model/harness change."
  @spec swap_model_in_txn(
          Txn.t(),
          String.t(),
          {Model.t() | nil, String.t()},
          {Model.t(), String.t(), String.t()}
        ) :: {:ok, session()} | {:duplicate, session()} | :stale
  def swap_model_in_txn(
        %Txn{} = txn,
        session_key,
        {expected_model, expected_harness},
        {%Model{} = model, harness, provider}
      ) do
    swap_model_in_txn(
      txn,
      session_key,
      {expected_model, expected_harness},
      {model, harness, provider},
      []
    )
  end

  @doc "Serialized model/harness change with optional same-commit session fields."
  @spec swap_model_in_txn(
          Txn.t(),
          String.t(),
          {Model.t() | nil, String.t()},
          {Model.t(), String.t(), String.t()},
          keyword()
        ) :: {:ok, session()} | {:duplicate, session()} | :stale
  def swap_model_in_txn(
        %Txn{} = txn,
        session_key,
        {expected_model, expected_harness},
        {%Model{} = model, harness, provider},
        opts
      ) do
    current = must_get(txn, session_key)
    cleared_through = Keyword.get(opts, :cleared_through, current.cleared_through_seq)

    # With registry routes, a provider-only change is a real route change.
    same_provider? =
      not Tightbeam.FeatureFlags.registry_routes?() or current.provider == provider

    if current.model == model and current.harness == harness and same_provider? and
         current.cleared_through_seq == cleared_through do
      {:duplicate, current}
    else
      expected = expected_model || %Model{family: nil}

      mutate_session_in_txn(txn, session_key, fn ->
        Txn.q(
          txn,
          """
          UPDATE sessions SET model=?4, thinkingLevel=?7, modelContext=?8, harness=?5,
            provider=?6, clearedThroughSeq=?11,
            #{running_model_kept_while("harness = ?5")}
          WHERE sessionKey=?1 AND model IS ?2 AND thinkingLevel IS ?9
            AND modelContext IS ?10 AND harness=?3
          """,
          [
            session_key,
            expected.family,
            expected_harness,
            model.family,
            harness,
            provider,
            model.effort,
            model.context,
            expected.effort,
            expected.context,
            cleared_through
          ]
        )

        Txn.changes(txn)
      end)
      |> case do
        {:changed, session, 1} -> {:ok, session}
        {:unchanged, _session, 0} -> :stale
        {:unchanged, session, 1} -> {:duplicate, session}
      end
    end
  end

  @doc """
  Re-home a session (the move half of `tune`). Records the new host only —
  the next turn's adapter checkout uses it; the old harness session's
  load-failure falls back to a fresh session by existing pointer machinery.
  Constitutional validation (host ∈ archetype.where) happens in Placement
  BEFORE this write; this is the dumb recorder. Returns the updated session.
  """
  @spec set_host(db(), String.t(), String.t()) :: session()
  def set_host(db \\ Tightbeam.DB, session_key, host) do
    update(db, session_key, "host = ?2, #{running_model_kept_while("host = ?2")}", [host])
  end

  @doc false
  @spec sync_mechanical_status_in_txn(Txn.t(), String.t()) :: session() | nil
  def sync_mechanical_status_in_txn(%Txn{} = txn, session_key) do
    case get_in_txn(txn, session_key) do
      nil ->
        nil

      _session ->
        [[pending]] =
          Txn.q(
            txn,
            "SELECT COUNT(*) FROM turns WHERE sessionKey = ?1 AND status IN ('queued','running')",
            [session_key]
          )

        status = if pending == 0, do: "idle", else: "running"

        update_in_txn(txn, session_key, "mechanicalStatus = ?2", [status])
    end
  end

  @doc "Transaction-owned host recorder for workspace-motion compositions."
  @spec set_host_in_txn(Txn.t(), String.t(), String.t()) :: session()
  def set_host_in_txn(%Txn{} = txn, session_key, host) do
    update_in_txn(txn, session_key, "host = ?2, #{running_model_kept_while("host = ?2")}", [host])
  end

  @doc "Replace the normalized overrides and their derived identity name together."
  @spec set_identity(db(), String.t(), map() | nil, String.t()) :: session()
  def set_identity(db \\ Tightbeam.DB, session_key, overrides, identity_name) do
    update(db, session_key, "overrides = ?2, identityName = ?3", [
      encode_overrides(overrides),
      identity_name
    ])
  end

  @doc "Stamp the single immutable identity revision provisioned into a session."
  @spec set_identity_revision(db(), String.t(), String.t()) :: session()
  def set_identity_revision(db \\ Tightbeam.DB, session_key, revision) do
    update(db, session_key, "identityRevision = ?2", [revision])
  end

  @doc "Stamp the complete immutable served render provisioned into a session."
  def set_identity_stamp(db \\ Tightbeam.DB, session_key, revision, contract, digest) do
    update(
      db,
      session_key,
      "identityRevision = ?2, identityRenderContract = ?3, identityGuidanceDigest = ?4",
      [revision, contract, digest]
    )
  end

  @doc false
  def set_identity_stamp_in_txn(%Txn{} = txn, session_key, revision, contract, digest) do
    update_in_txn(
      txn,
      session_key,
      "identityRevision = ?2, identityRenderContract = ?3, identityGuidanceDigest = ?4",
      [revision, contract, digest]
    )
  end

  @doc """
  Record the history barrier: replay serves only messages with seq > this.
  Rows are never deleted — the chat's past remains in the store (and in any
  export) but stops being presented. Set on harness switches (fresh engine,
  fresh visible slate) or any future explicit clear.
  """
  @spec set_cleared_through(db(), String.t(), integer()) :: session()
  def set_cleared_through(db \\ Tightbeam.DB, session_key, seq) do
    update(db, session_key, "clearedThroughSeq = ?2", [seq])
  end

  @doc false
  @spec set_cleared_through_in_txn(Txn.t(), String.t(), integer()) :: session()
  def set_cleared_through_in_txn(%Txn{} = txn, session_key, seq) do
    update_in_txn(txn, session_key, "clearedThroughSeq = ?2", [seq])
  end

  @doc """
  Retire a session — soft state flip, never a delete: history, provenance, and
  the pointer chain remain queryable. Returns the updated session.
  """
  @spec retire(db(), String.t(), String.t()) :: session()
  def retire(db \\ Tightbeam.DB, session_key, principal)

  def retire(db, session_key, principal) when is_binary(principal) and principal != "" do
    # The token is immutable. Read it before retiring so recognition never
    # stores it and a failed read cannot mask a committed retirement.
    token =
      case DB.query(db, "SELECT cliToken FROM sessions WHERE sessionKey=?1", [session_key]) do
        {:ok, [[token]]} -> token
        {:ok, []} -> raise ArgumentError, "unknown session: #{session_key}"
        {:error, error} -> raise error
      end

    case DB.transaction_then(
           db,
           fn txn -> txn |> retire_in_txn(session_key, principal) |> Map.delete(:cli_token) end,
           fn txn, session ->
             Tightbeam.Wakes.row_commit_in_txn(txn, [])
             session
           end,
           fallback: fn session -> session end
         ) do
      {:ok, session} -> Map.put(session, :cli_token, token)
      {:error, error} -> raise error
    end
  end

  def retire(_db, _session_key, _principal) do
    raise ArgumentError, "retirement requires a non-empty principal"
  end

  # Compatibility for callers on the immediately preceding source line. The
  # former interval selected only the removed inactivity reminder; retirement
  # itself no longer depends on it.
  def retire(db, session_key, principal, _legacy_supervision_interval_ms),
    do: retire(db, session_key, principal)

  @doc false
  @spec retire_in_txn(Txn.t(), String.t(), String.t()) :: session()
  def retire_in_txn(%Txn{} = txn, session_key, principal)
      when is_binary(principal) and principal != "" do
    retire_in_txn(txn, session_key, principal, [])
  end

  @spec retire_in_txn(Txn.t(), String.t(), String.t(), keyword()) :: session()
  def retire_in_txn(%Txn{} = txn, session_key, principal, opts)
      when is_binary(principal) and principal != "" and is_list(opts) do
    session = must_get(txn, session_key)
    mode = Keyword.get(opts, :mode, :ordinary)

    case {session.state, mode} do
      {"retired", :ordinary} ->
        session

      {"retired", :ephemeral} ->
        apply_retirement_in_txn(txn, session_key, principal, mode, opts)

      {"active", mode} when mode in [:ordinary, :ephemeral] ->
        apply_retirement_in_txn(txn, session_key, principal, mode, opts)
    end
  end

  # Keep accepting the former interval argument for callers on the preceding
  # source line; current callers that defer handoff pass options directly.
  def retire_in_txn(%Txn{} = txn, session_key, principal, _legacy_supervision_interval_ms)
      when is_binary(principal) and principal != "",
      do: retire_in_txn(txn, session_key, principal)

  def retire_in_txn(%Txn{}, _session_key, _principal) do
    raise ArgumentError, "retirement requires a non-empty principal"
  end

  def retire_in_txn(%Txn{}, _session_key, _principal, _opts) do
    raise ArgumentError, "retirement requires a non-empty principal"
  end

  @doc false
  def retire_member_in_txn(%Txn{} = txn, session_key, owner, principal, drain_reason) do
    assignments =
      Tightbeam.Assignments.interrupt_for_retire_in_txn(txn, session_key, owner, principal)

    retire_in_txn(txn, session_key, principal,
      defer_harklight: true,
      defer_people_messages: true,
      interrupted_work_items: Enum.map(assignments, & &1.work_item_id)
    )

    Tightbeam.Ledger.drain_queued_for_retire_in_txn(txn, session_key, drain_reason)
    assignments
  end

  @doc false
  def finish_retirement_group_in_txn(%Txn{} = txn, session_keys) do
    Enum.each(session_keys, &retire_conversations_in_txn(txn, &1, []))
  end

  defp apply_retirement_in_txn(txn, session_key, principal, mode, opts) do
    retirement_epoch = now()
    Tightbeam.Retirements.retiring_in_txn(txn, [session_key])

    case mode do
      :ordinary ->
        Txn.q(
          txn,
          """
          UPDATE sessions
          SET state = 'retired',
              mechanicalStatus = CASE WHEN EXISTS (
                SELECT 1 FROM turns
                WHERE turns.sessionKey = sessions.sessionKey
                  AND turns.status IN ('queued','running')
              ) THEN 'running' ELSE 'idle' END,
              runningModelId = NULL, runningModelLabel = NULL, runningModelHarness = NULL
          WHERE sessionKey = ?1 AND state = 'active'
          """,
          [session_key]
        )

      :ephemeral ->
        Txn.q(
          txn,
          """
          UPDATE sessions SET state='retired', mechanicalStatus='idle', updatedAt=MAX(updatedAt+1,?2),
            runningModelId=NULL, runningModelLabel=NULL, runningModelHarness=NULL
          WHERE sessionKey=?1 AND state='active'
          """,
          [session_key, now()]
        )
    end

    retired? = Txn.changes(txn) == 1
    if mode == :ordinary and not retired?, do: raise("retirement state changed before commit")
    Tightbeam.Retirements.session_retired_in_txn(txn, session_key)

    if retired?, do: retire_conversations_in_txn(txn, session_key, opts)

    Tightbeam.SentinelSubscriptions.end_session_in_txn(txn, session_key)

    session =
      case mode do
        :ordinary ->
          readdress_retirement_notices_in_txn!(txn, session_key)
          session = stamp_session_change_in_txn(txn, session_key, retirement_epoch)
          publish_session_in_txn(txn, "session.retired", session)
          session

        :ephemeral ->
          session = must_get(txn, session_key)

          Publisher.committed_in_txn(txn, "session.retired", session, %{
            "sessionKey" => session_key
          })

          session
      end

    if retired? do
      Tightbeam.Escalation.withdraw_retiring_requests_in_txn(txn, session_key, retirement_epoch)

      closed_items = Keyword.get(opts, :interrupted_work_items, [])

      Txn.q(
        txn,
        "SELECT id FROM work_items WHERE deliveryOwnerSessionKey=?1 AND state='open' ORDER BY id",
        [session_key]
      )
      |> Enum.each(fn [item_id] ->
        unless item_id in closed_items do
          Tightbeam.WorkItems.observe_coverage_in_txn(txn, item_id, %{
            kind: "delivery_owner_retired",
            id: session_key <> ":" <> Integer.to_string(retirement_epoch),
            at: retirement_epoch,
            old_session: session_key,
            retiring_session: session_key,
            actor: principal
          })

          Wakes.readdress_accountability_notices_in_txn(txn, item_id)
        end
      end)
    end

    session
  end

  defp retire_conversations_in_txn(txn, session_key, opts) do
    unless Keyword.get(opts, :defer_people_messages, false),
      do: Tightbeam.PeopleMessages.retire_in_txn(txn, session_key)

    unless Keyword.get(opts, :defer_harklight, false) do
      Txn.handoff(
        txn,
        Tightbeam.HarklightWakes,
        Tightbeam.HarklightWakes.retirement_handoff_in_txn(txn, session_key)
      )
    end
  end

  # SN9: a pending notice to the retiring session is readdressed whatever its
  # targetGate. Effort timers keep the earlier gated selection and handling.
  defp readdress_retirement_notices_in_txn!(txn, session_key) do
    people_exclusions =
      if Tightbeam.PeopleMessages.enabled?(), do: people_wake_exclusions(), else: ""

    Txn.q(
      txn,
      """
      SELECT w.wakeId,w.targetRole,w.reresolve,w.reresolveSeed,w.reresolveRung,
             w.work_item_id,w.assignmentId,w.consumer
      FROM wakes w
      LEFT JOIN roles r ON r.name=w.targetRole
      WHERE w.state='pending' AND (w.consumer='prompt' OR w.targetGate=1)
        AND ((w.targetRole IS NULL AND w.sessionKey=?1) OR r.boundSessionKey=?1)
        #{people_exclusions}
        AND NOT EXISTS (
          SELECT 1 FROM harklight_wake_entries e WHERE e.wakeId=w.wakeId
        )
        AND NOT EXISTS (
          SELECT 1 FROM sentinel_subscription_wake_matches m WHERE m.wakeId=w.wakeId
        )
        AND NOT EXISTS (
          SELECT 1 FROM harklight_wake_deliveries d WHERE d.wakeId=w.wakeId
        )
        AND NOT EXISTS (
          SELECT 1 FROM wake_retry_attempts retry
          JOIN harklight_wake_deliveries d ON d.wakeId=retry.rootWakeId
          WHERE retry.wakeId=w.wakeId
        )
      ORDER BY w.createdAt,w.wakeId
      """,
      [session_key]
    )
    |> Enum.each(fn row -> readdress_retired_notice_in_txn!(txn, session_key, row) end)
  end

  defp people_wake_exclusions do
    """
    AND NOT EXISTS (SELECT 1 FROM people_events e WHERE e.wakeId=w.wakeId AND w.conditionKind IS NULL)
    AND NOT EXISTS (SELECT 1 FROM people_operations o WHERE o.wakeId=w.wakeId)
    """
  end

  defp readdress_retired_notice_in_txn!(
         txn,
         session_key,
         [wake_id, target_role, reresolve, seed, rung, work_item_id, assignment_id, consumer]
       ) do
    if retirement_assignment_disposition?(txn, assignment_id, session_key) do
      cancel_retired_notice!(
        txn,
        wake_id,
        consumer,
        assignment_disposition_command(txn, work_item_id, assignment_id),
        nil
      )
    else
      case retirement_replacement_target(
             txn,
             session_key,
             target_role,
             reresolve,
             seed,
             rung,
             consumer
           ) do
        nil ->
          outcome =
            put_liveness_trigger(
              %{kind: "no_replacement"},
              retirement_liveness_trigger(txn, work_item_id, assignment_id)
            )

          cancel_retired_notice!(
            txn,
            wake_id,
            consumer,
            target_retirement_command(session_key, outcome),
            nil
          )

        replacement_target ->
          if consumer == "prompt" and is_nil(target_role) and is_nil(reresolve) do
            case Wakes.readdress_pending_in_txn(txn, wake_id, replacement_target) do
              {:ok, %{wake_id: ^wake_id}} ->
                :ok

              {:error, refusal} ->
                raise "retirement readdress refused for #{wake_id}: #{inspect(refusal)}"

              other ->
                raise "invalid retirement readdress result for #{wake_id}: #{inspect(other)}"
            end
          else
            retarget_retired_notice_in_txn!(
              txn,
              session_key,
              wake_id,
              consumer,
              replacement_target
            )
          end
      end
    end
  end

  defp retarget_retired_notice_in_txn!(txn, session_key, wake_id, consumer, replacement_target) do
    options = if consumer == "prompt", do: [ordinary_address: true], else: []

    case Wakes.retarget_in_txn(txn, wake_id, replacement_target, options) do
      %{wake_id: replacement_wake_id} ->
        after_cancellation =
          case NoticeBatcher.preserve_retargeted_source_in_txn(
                 txn,
                 wake_id,
                 replacement_wake_id
               ) do
            :not_batched ->
              nil

            {:immutable_delivery, %{delivery_wake_id: delivery_wake_id}} ->
              {:supersede_by_carrier, replacement_wake_id, delivery_wake_id}

            {:error, refusal} ->
              raise "retirement replacement batching refused: #{inspect(refusal)}"
          end

        cancel_retired_notice!(
          txn,
          wake_id,
          consumer,
          target_retirement_command(session_key, %{
            kind: "replacement",
            replacement_wake_id: replacement_wake_id
          }),
          after_cancellation
        )

      :error ->
        raise "retirement replacement refused for #{wake_id}"
    end
  end

  defp retirement_assignment_disposition?(_txn, nil, _session_key), do: false

  defp retirement_assignment_disposition?(txn, assignment_id, session_key) do
    Txn.q(
      txn,
      """
      SELECT 1
      FROM assignments a
      JOIN assignment_interruptions i ON i.assignmentId=a.id
      WHERE a.id=?1 AND a.state='closed' AND a.outcome='revoked'
        AND i.sessionKey=?2 AND i.reason='interrupted-by-retire'
      """,
      [assignment_id, session_key]
    ) == [[1]]
  end

  defp assignment_disposition_command(txn, direct_work_item_id, assignment_id) do
    outcome = %{
      kind: "disposition",
      disposition_kind: "assignment_transition",
      disposition_id: assignment_id
    }

    %{
      requester: %{kind: "process", id: "tightbeam:retirement"},
      reason_kind: "obligation_disposed",
      causal_source: %{kind: "assignment_transition", id: assignment_id},
      outcome:
        put_liveness_trigger(
          outcome,
          retirement_liveness_trigger(txn, direct_work_item_id, assignment_id)
        )
    }
  end

  defp target_retirement_command(session_key, outcome) do
    %{
      requester: %{kind: "process", id: "tightbeam:retirement"},
      reason_kind: "target_retired",
      causal_source: %{kind: "session_transition", id: session_key},
      outcome: outcome
    }
  end

  defp retirement_replacement_target(
         txn,
         _session_key,
         target_role,
         _reresolve,
         _seed,
         _rung,
         _consumer
       )
       when is_binary(target_role) do
    case Txn.q(
           txn,
           "SELECT boundSessionKey, ownerUserId FROM roles WHERE name=?1",
           [target_role]
         ) do
      [[bound_session_key, owner_user_id]] ->
        active_session_or_main(txn, bound_session_key, owner_user_id)

      [] ->
        nil
    end
  end

  defp retirement_replacement_target(txn, _session_key, _role, "lineage", seed, rung, _consumer)
       when is_binary(seed) and is_integer(rung) and rung > 0 do
    Supervision.ladder_target(txn, seed, rung)
  end

  # SN9 acceptance: a direct notice goes to the nearest active ancestor, or Main.
  defp retirement_replacement_target(txn, session_key, nil, nil, _seed, _rung, "prompt") do
    Supervision.ladder_target(txn, session_key, 1)
  end

  defp retirement_replacement_target(
         _txn,
         _session_key,
         _role,
         _reresolve,
         _seed,
         _rung,
         _consumer
       ),
       do: nil

  defp active_session_or_main(txn, bound_session_key, owner_user_id) do
    cond do
      active_session?(txn, bound_session_key) ->
        bound_session_key

      active_session?(txn, personal_session_key(owner_user_id)) ->
        personal_session_key(owner_user_id)

      true ->
        nil
    end
  end

  defp active_session?(_txn, nil), do: false

  defp active_session?(txn, session_key) do
    Txn.q(txn, "SELECT 1 FROM sessions WHERE sessionKey=?1 AND state='active'", [session_key]) ==
      [[1]]
  end

  defp retirement_liveness_trigger(txn, direct_work_item_id, assignment_id) do
    case primary_liveness_ref(txn, direct_work_item_id, assignment_id) do
      nil ->
        nil

      primary ->
        case Supervision.liveness_trigger_in_txn(txn, primary) do
          {:ok, trigger} when is_map(trigger) -> trigger
          :none -> nil
        end
    end
  end

  defp primary_liveness_ref(txn, direct_work_item_id, assignment_id)
       when is_binary(assignment_id) do
    case Txn.q(txn, "SELECT state, workItemId FROM assignments WHERE id=?1", [assignment_id]) do
      [["open", _work_item_id]] ->
        {:assignment, assignment_id}

      [[_state, assignment_work_item_id]] ->
        open_work_item_ref(txn, assignment_work_item_id || direct_work_item_id)

      [] ->
        nil
    end
  end

  defp primary_liveness_ref(txn, direct_work_item_id, nil),
    do: open_work_item_ref(txn, direct_work_item_id)

  defp open_work_item_ref(_txn, nil), do: nil

  defp open_work_item_ref(txn, work_item_id) do
    if Txn.q(txn, "SELECT 1 FROM work_items WHERE id=?1 AND state='open'", [work_item_id]) == [
         [1]
       ],
       do: {:work_item, work_item_id},
       else: nil
  end

  defp put_liveness_trigger(outcome, trigger) when is_map(trigger),
    do: Map.put(outcome, :liveness_trigger, trigger)

  defp put_liveness_trigger(outcome, nil), do: outcome

  defp cancel_retired_notice!(txn, wake_id, _consumer, command, after_cancellation) do
    unless Wakes.cancel_in_txn(txn, Map.put(command, :wake_id, wake_id)) do
      raise "typed retirement cancellation refused for #{wake_id}"
    end

    finalize_retirement_replacement_in_txn!(txn, after_cancellation)
  end

  defp finalize_retirement_replacement_in_txn!(_txn, nil), do: :ok

  defp finalize_retirement_replacement_in_txn!(
         txn,
         {:supersede_by_carrier, replacement_wake_id, delivery_wake_id}
       ) do
    command = %{
      wake_id: replacement_wake_id,
      requester: %{kind: "process", id: "tightbeam:batcher"},
      reason_kind: "superseded",
      causal_source: %{kind: "wake", id: delivery_wake_id},
      outcome: %{kind: "replacement", replacement_wake_id: delivery_wake_id}
    }

    unless Wakes.cancel_in_txn(txn, command) do
      raise "retirement replacement carrier supersession refused for #{replacement_wake_id}"
    end
  end

  @doc "Repoint a retired session to another archetype and its base identity."
  @spec repoint_retired_archetype(db(), String.t(), String.t()) ::
          {:ok, session()} | {:error, :not_found | :not_retired}
  def repoint_retired_archetype(db \\ Tightbeam.DB, session_key, archetype) do
    case transaction!(db, fn txn ->
           repoint_archetype_in_txn(txn, session_key, archetype, false)
         end) do
      {:error, :not_repointable} -> {:error, :not_retired}
      result -> result
    end
  end

  @doc false
  @spec repoint_archetype_in_txn(Txn.t(), String.t(), String.t()) ::
          {:ok, session()} | {:error, :not_found | :not_repointable}
  def repoint_archetype_in_txn(%Txn{} = txn, session_key, archetype) do
    repoint_archetype_in_txn(txn, session_key, archetype, true)
  end

  defp repoint_archetype_in_txn(txn, session_key, archetype, allow_permanent?) do
    Txn.assert_archetype_available!(txn, archetype)

    case Txn.q(txn, select_session_sql() <> " WHERE sessionKey = ?1", [session_key]) do
      [] ->
        {:error, :not_found}

      [row] ->
        session = to_session(row)

        if session.state == "retired" or
             (allow_permanent? and (session.kind == "main" or session.is_built_in)) do
          result =
            mutate_session_in_txn(txn, session_key, fn ->
              Txn.q(
                txn,
                """
                UPDATE sessions
                SET archetype = ?2, overrides = NULL, identityName = ?2,
                    identityRevision = NULL, identityRenderContract = NULL,
                    identityGuidanceDigest = NULL
                WHERE sessionKey = ?1
                """,
                [session_key, archetype]
              )

              Txn.changes(txn)
            end)

          case result do
            {:changed, session, _changes} -> {:ok, session}
            {:unchanged, session, _changes} -> {:ok, session}
          end
        else
          {:error, :not_repointable}
        end
    end
  end

  @doc """
  Serialize release of a set of archetype names with every durable reference.

  Each enumerated reference carries the supported command sequence that clears
  it. The enumeration and its remedies therefore cannot acquire separate case
  lists. The reference check and fence are committed atomically; the callbacks
  then run in the caller so filesystem and Git work cannot occupy the DB owner.
  """
  @spec release_archetypes(db(), [String.t()], (-> prepared), (prepared -> result)) ::
          {:referenced, [map()]} | {:released, result}
        when prepared: term(), result: term()
  def release_archetypes(db \\ Tightbeam.DB, archetypes, prepare, release)
      when is_function(prepare, 0) and is_function(release, 1) do
    case DB.begin_reference_fence(db, archetypes, fn txn ->
           case archetype_references_in_txn(txn, archetypes) do
             [] -> {:ok, :clear}
             references -> {:error, {:referenced, references}}
           end
         end) do
      {:ok, token, :clear} ->
        try do
          {:released, release.(prepare.())}
        catch
          kind, reason ->
            stacktrace = __STACKTRACE__
            end_release_fence(db, token, release_failure_class(kind, reason, stacktrace))
            :erlang.raise(kind, reason, stacktrace)
        else
          {:released, result} = released ->
            end_release_fence(db, token, release_result_class(result))
            released
        end

      {:error, {:referenced, references}} ->
        {:referenced, references}

      {:error, error} ->
        raise error
    end
  end

  defp release_result_class({:marker_failed, _error}), do: :marker_failed
  defp release_result_class({:denied, _marker, _error}), do: :denied
  defp release_result_class(_), do: nil

  defp end_release_fence(db, token, nil), do: :ok = DB.end_reference_fence(db, token)

  defp end_release_fence(db, token, release_class) do
    :ok = DB.end_reference_fence(db, token)
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      require Logger

      Logger.warning(
        "release_archetypes: end_reference_fence failed " <>
          "(cleanup=#{release_failure_class(kind, reason, stacktrace)}, release=#{release_class})"
      )

      :erlang.raise(kind, reason, stacktrace)
  end

  defp release_failure_class(:error, reason, stacktrace) do
    case Exception.normalize(:error, reason, stacktrace) do
      %{__exception__: true, __struct__: type} when is_atom(type) and type != ErlangError ->
        if function_exported?(type, :exception, 1) and function_exported?(type, :message, 1),
          do: type,
          else: :error

      _ ->
        :error
    end
  end

  defp release_failure_class(kind, _reason, _stacktrace), do: kind

  defp archetype_references_in_txn(txn, archetypes) do
    placeholders = Enum.map_join(archetypes, ",", fn _ -> "?" end)

    sessions =
      if archetypes == [] do
        []
      else
        txn
        |> Txn.q(
          select_session_sql() <>
            " WHERE archetype IN (#{placeholders}) ORDER BY createdAt, sessionKey",
          archetypes
        )
        |> Enum.map(&session_archetype_reference/1)
      end

    setting =
      case Txn.q(txn, "SELECT value FROM org_settings WHERE key = 'default-archetype'") do
        [[archetype]] ->
          if archetype in archetypes do
            [
              %{
                kind: "setting",
                setting: "default-archetype",
                archetype: archetype,
                clear_commands: [
                  %{
                    verb: "config",
                    params: %{action: "set", setting: "default-archetype", value: "default"}
                  }
                ]
              }
            ]
          else
            []
          end

        _ ->
          []
      end

    sessions ++ setting
  end

  defp session_archetype_reference(row) do
    session = to_session(row)

    repoint = %{
      verb: "identity-repoint",
      session_key: session.session_key,
      params: %{archetype: "default"}
    }

    clear_commands =
      if session.state == "active" and session.kind != "main" and not session.is_built_in do
        [%{verb: "retire", session_key: session.session_key, params: %{}}, repoint]
      else
        [repoint]
      end

    %{
      kind: "session",
      session_key: session.session_key,
      state: session.state,
      archetype: session.archetype,
      clear_commands: clear_commands
    }
  end

  @doc """
  Append a harness-session pointer (`reason`: created | loaded | fallback).
  The chain is append-only — repointing never erases where the session used to
  live. Raises if the session is unknown.
  """
  @spec append_pointer(db(), String.t(), String.t(), String.t()) :: pointer()
  def append_pointer(db \\ Tightbeam.DB, session_key, harness_session_id, reason) do
    transaction!(db, fn txn ->
      append_pointer_in_txn(txn, session_key, harness_session_id, reason)
    end)
  end

  @doc false
  @spec append_pointer_in_txn(Txn.t(), String.t(), String.t(), String.t()) :: pointer()
  def append_pointer_in_txn(txn, session_key, harness_session_id, reason) do
    session = must_get(txn, session_key)
    previous_pointer = current_pointer_snapshot_in_txn(txn, session_key)
    created_at = now()

    source_session_ref =
      source_session_ref(session.harness, session.host, harness_session_id)

    Txn.q(
      txn,
      """
        INSERT INTO harness_pointers
          (sessionKey, harnessSessionId, sourceSessionRef, harness, machine, reason, createdAt)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
      """,
      [
        session_key,
        harness_session_id,
        source_session_ref,
        session.harness,
        session.host,
        reason,
        created_at
      ]
    )

    # A different harness session is a different engine state (fork, reset, engine
    # swap, resumed elsewhere): the old value no longer describes it. Empty it in
    # this transaction; the writer restores a report it already holds for the new
    # id when the handoff below arrives.
    if previous_pointer && previous_pointer.harness_session_id != harness_session_id do
      mutate_session_in_txn(txn, session_key, fn ->
        Txn.q(
          txn,
          """
          UPDATE sessions
          SET runningModelId=NULL, runningModelLabel=NULL, runningModelHarness=NULL
          WHERE sessionKey=?1
          """,
          [session_key]
        )
      end)
    end

    # A harness reports its model when it creates a session, a moment before this
    # pointer exists; the writer holds that report until the pointer names it.
    Txn.handoff(txn, Tightbeam.RunningModel, {:pointer_recorded, session_key, harness_session_id})

    # Loading an existing harness session still belongs in the pointer history,
    # but does not invalidate its healthy Harklight listener.
    if is_nil(previous_pointer) or previous_pointer.harness_session_id != harness_session_id do
      Txn.handoff(txn, Tightbeam.HarklightWakes, {:pointer_changed, session_key})
    end

    %{
      session_key: session_key,
      harness_session_id: harness_session_id,
      source_session_ref: source_session_ref,
      harness: session.harness,
      machine: session.host,
      reason: reason,
      created_at: created_at
    }
  end

  @doc "The newest pointer for a session (where it currently lives), or nil."
  @spec current_pointer(db(), String.t()) :: pointer() | nil
  def current_pointer(db \\ Tightbeam.DB, session_key) do
    case Enum.reverse(pointer_chain(db, session_key)) do
      [pointer | _] -> pointer
      [] -> nil
    end
  end

  @doc "The newest pointer with its immutable row identity, or nil."
  @spec current_pointer_snapshot(db(), String.t()) :: map() | nil
  def current_pointer_snapshot(db \\ Tightbeam.DB, session_key) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT id,harnessSessionId FROM harness_pointers
        WHERE sessionKey=?1 ORDER BY id DESC LIMIT 1
        """,
        [session_key]
      )

    pointer_snapshot(rows)
  end

  @doc false
  @spec current_pointer_snapshot_in_txn(Txn.t(), String.t()) :: map() | nil
  def current_pointer_snapshot_in_txn(%Txn{} = txn, session_key) do
    txn
    |> Txn.q(
      """
      SELECT id,harnessSessionId FROM harness_pointers
      WHERE sessionKey=?1 ORDER BY id DESC LIMIT 1
      """,
      [session_key]
    )
    |> pointer_snapshot()
  end

  defp pointer_snapshot([[id, harness_session_id]]),
    do: %{id: id, harness_session_id: harness_session_id}

  defp pointer_snapshot([]), do: nil

  @doc "The full pointer chain, oldest first — the session's harness-residence history."
  @spec pointer_chain(db(), String.t()) :: [pointer()]
  def pointer_chain(db \\ Tightbeam.DB, session_key) do
    {:ok, rows} =
      DB.query(
        db,
        """
          SELECT sessionKey, harnessSessionId, sourceSessionRef, harness, machine, reason, createdAt
          FROM harness_pointers WHERE sessionKey = ?1 ORDER BY id ASC
        """,
        [session_key]
      )

    Enum.map(rows, fn [
                        key,
                        harness_session_id,
                        source_session_ref,
                        harness,
                        machine,
                        reason,
                        created_at
                      ] ->
      %{
        session_key: key,
        harness_session_id: harness_session_id,
        source_session_ref: source_session_ref,
        harness: harness,
        machine: machine,
        reason: reason,
        created_at: created_at
      }
    end)
  end

  @doc "Canonical adapter-source reference for one harness session."
  @spec source_session_ref(atom() | String.t(), String.t(), String.t()) :: String.t()
  def source_session_ref(harness, machine, harness_session_id) do
    encoded =
      [to_string(harness), machine, harness_session_id]
      |> JSON.encode!()
      |> Base.url_encode64(padding: false)

    "acp:" <> encoded
  end

  @doc """
  The canonical personal-session key for a user (Clawline wire format).

      iex> Tightbeam.Org.personal_session_key("flynn")
      "agent:main:clawline:flynn:main"
  """
  @spec personal_session_key(String.t()) :: String.t()
  def personal_session_key(user_id), do: "agent:main:clawline:#{user_id}:main"

  @doc "A fresh custom-session key for a user (personal key + random suffix)."
  @spec custom_session_key(String.t()) :: String.t()
  def custom_session_key(user_id) do
    "agent:main:clawline:#{user_id}:main s_#{String.slice(Tightbeam.Id.uuid4(), 0, 8)}"
  end

  defp update(db, session_key, sets, values) do
    transaction!(db, fn txn ->
      update_in_txn(txn, session_key, sets, values)
    end)
  end

  defp update_in_txn(txn, session_key, sets, values) do
    mutate_session_in_txn(txn, session_key, fn ->
      Txn.q(txn, "UPDATE sessions SET #{sets} WHERE sessionKey = ?1", [session_key | values])
      Txn.changes(txn)
    end)
    |> then(fn {_outcome, session, _changes} -> session end)
  end

  # Every public session change passes this seam. It compares the canonical
  # item without its version, advances the durable per-session version once,
  # and queues exactly one post-commit state notice. A duplicate write does
  # none of those things.
  @doc false
  def mutate_session_in_txn(txn, session_key, mutation) do
    before = must_get(txn, session_key)
    result = mutation.()
    after_mutation = must_get(txn, session_key)

    if session_projection(before) == session_projection(after_mutation) do
      {:unchanged, after_mutation, result}
    else
      session = stamp_session_change_in_txn(txn, session_key, now())

      class =
        if before.harness == after_mutation.harness do
          "session.updated"
        else
          "session.harness_changed"
        end

      publish_session_in_txn(txn, class, session)

      if before.host != session.host or before.state != session.state,
        do: Txn.handoff(txn, Tightbeam.HarklightWakes, {:origin_changed, session_key})

      placement_fields = [:harness, :host, :model, :archetype, :state]

      if Map.take(before, placement_fields) != Map.take(session, placement_fields),
        do: Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)

      {:changed, session, result}
    end
  end

  @doc """
  Store the model (`%{id:, label:}`) a session's harness reports it is running,
  or clear it with nil. The harness stored is the session's own at that moment.

  The only writer of the running-model columns. It goes through the same seam as
  every public session change, so an unchanged value writes nothing, publishes
  nothing and leaves the row version alone, and a changed one bumps the version
  and publishes `session.updated` after commit. `current?` runs inside the
  transaction with the session row and says whether the report still belongs to
  it (current pointer, harness, host); a stale report is dropped. Gateway-initiated
  clears use the default and always apply. Returns `:changed`, `:unchanged` or `:stale`.
  """
  @spec set_running_model(
          db(),
          String.t(),
          %{id: String.t(), label: String.t() | nil} | nil,
          (Txn.t(), session() -> boolean())
        ) ::
          :changed | :unchanged | :stale | :unknown_session
  def set_running_model(
        db \\ Tightbeam.DB,
        session_key,
        running_model,
        current? \\ fn _, _ -> true end
      ) do
    transaction!(db, fn txn ->
      case Txn.q(txn, select_session_sql() <> " WHERE sessionKey = ?1", [session_key]) do
        [] ->
          :unknown_session

        [row] ->
          session = to_session(row)

          cond do
            not current?.(txn, session) or (running_model && session.state != "active") ->
              :stale

            true ->
              {id, label, harness} = running_model_columns(running_model, session)

              {outcome, _session, _} =
                mutate_session_in_txn(txn, session_key, fn ->
                  Txn.q(
                    txn,
                    """
                    UPDATE sessions
                    SET runningModelId=?2, runningModelLabel=?3, runningModelHarness=?4
                    WHERE sessionKey=?1
                    """,
                    [session_key, id, label, harness]
                  )
                end)

              outcome
          end
      end
    end)
  end

  # SET-clause fragment for statements that move a session to another harness or
  # host: the reported model survives only when the move leaves that placement as
  # it was (SQLite evaluates the right side against the row before the update), so
  # the new placement and the emptied model commit as one row change.
  defp running_model_kept_while(same_placement) do
    Enum.map_join(@running_model_columns, ", ", fn column ->
      "#{column} = CASE WHEN #{same_placement} THEN #{column} ELSE NULL END"
    end)
  end

  defp running_model_columns(nil, _session), do: {nil, nil, nil}
  defp running_model_columns(%{id: id, label: label}, session), do: {id, label, session.harness}

  defp stamp_session_change_in_txn(txn, session_key, occurred_at) do
    [[current]] =
      Txn.q(txn, "SELECT updatedAt FROM sessions WHERE sessionKey = ?1", [session_key])

    next_version = max(occurred_at, current + 1)

    Txn.q(txn, "UPDATE sessions SET updatedAt = ?2 WHERE sessionKey = ?1", [
      session_key,
      next_version
    ])

    must_get(txn, session_key)
  end

  defp publish_session_in_txn(txn, class, session) do
    if class in ["session.spawned", "session.retired"],
      do: Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)

    Publisher.committed_in_txn(txn, class, session, %{
      "sessionKey" => session.session_key
    })
  end

  defp session_projection(session), do: Map.drop(session, [:updated_at, :cli_token])

  defp must_get(txn, session_key) do
    case Txn.q(txn, select_session_sql() <> " WHERE sessionKey = ?1", [session_key]) do
      [row] -> to_session(row)
      [] -> raise ArgumentError, "unknown session: #{session_key}"
    end
  end

  defp select_session_sql do
    """
    SELECT sessionKey, displayName, kind, orderIndex, isBuiltIn, adopted,
           ownerUserId, origin, spawnedBy, handle, archetype, overrides, identityName,
           identityRevision, identityRenderContract, identityGuidanceDigest, cliToken, harness, provider,
           model, thinkingLevel, modelContext, host, clearedThroughSeq, state,
           mechanicalStatus, createdAt, updatedAt, #{current_parent_sql("sessions")},
           #{topology_parent_sql("sessions")},
           runningModelId, runningModelLabel, runningModelHarness
    FROM sessions
    """
  end

  defp to_session([
         session_key,
         display_name,
         kind,
         order_index,
         is_built_in,
         adopted,
         owner_user_id,
         origin,
         spawned_by,
         handle,
         archetype,
         overrides,
         identity_name,
         identity_revision,
         identity_render_contract,
         identity_guidance_digest,
         cli_token,
         harness,
         provider,
         model,
         thinking_level,
         model_context,
         host,
         cleared_through_seq,
         state,
         mechanical_status,
         created_at,
         updated_at,
         current_parent,
         topology_parent,
         running_model_id,
         running_model_label,
         running_model_harness
       ]) do
    %{
      session_key: session_key,
      display_name: display_name,
      kind: kind,
      order_index: order_index,
      is_built_in: is_built_in == 1,
      adopted: adopted == 1,
      owner_user_id: owner_user_id,
      origin: origin,
      spawned_by: spawned_by,
      current_parent: current_parent,
      topology_parent: topology_parent,
      handle: handle,
      archetype: archetype,
      overrides: decode_overrides(overrides),
      identity_name: identity_name || archetype,
      identity_revision: identity_revision,
      identity_render_contract: identity_render_contract,
      identity_guidance_digest: identity_guidance_digest,
      cli_token: cli_token,
      harness: harness,
      provider: provider,
      model: model && %Model{family: model, effort: thinking_level, context: model_context},
      host: host,
      cleared_through_seq: cleared_through_seq,
      state: state,
      mechanical_status: mechanical_status,
      running_model:
        running_model_id &&
          %{id: running_model_id, label: running_model_label, harness: running_model_harness},
      created_at: created_at,
      updated_at: updated_at
    }
  end

  defp transaction!(db, fun) do
    case DB.transaction(db, fun) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  defp now, do: System.system_time(:millisecond)

  defp session_token do
    "tbs_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
  end

  defp encode_overrides(nil), do: nil
  defp encode_overrides(overrides), do: JSON.encode!(overrides)

  defp decode_overrides(nil), do: nil
  defp decode_overrides(overrides), do: JSON.decode!(overrides)
end
