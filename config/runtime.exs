import Config

if config_env() != :test do
  for {key, value} <- Tightbeam.FeatureFlags.startup_overrides(:early) do
    config :tightbeam, key, value
  end

  if binary = System.get_env("TIGHTBEAM_ANTIGRAVITY_CLI") do
    config :tightbeam, :antigravity_cli, binary
  end

  if home = System.get_env("TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME") do
    config :tightbeam, :antigravity_native_home, home
  end

  if value = Tightbeam.BaseDir.runtime_override() do
    config :tightbeam, :base_dir, value
  end

  # An operator may carry the exact serialized build transition into the
  # packaged gateway. Keep the bytes untouched here: LiveBaseAdmission owns
  # strict decoding, base/source/target matching, and schema qualification.
  if value = System.get_env("TIGHTBEAM_LIVE_BASE_TRANSITION") do
    config :tightbeam, :live_base_guard, transition: value
  end

  if System.get_env("TIGHTBEAM_LOOPBACK_ONLY") == "true" do
    config :tightbeam, :loopback_only, true
  end

  if System.get_env("TIGHTBEAM_DISABLE_LOCAL_CODEX") == "true" do
    config :tightbeam, :disable_local_codex, true
  end

  if value = System.get_env("TIGHTBEAM_PORT") do
    config :tightbeam, :port, String.to_integer(value)
  end

  if value = System.get_env("TIGHTBEAM_CWD") do
    config :tightbeam, :cwd, value
  end

  if value =
       System.get_env("TIGHTBEAM_CREDENTIALS_DIRECTORY") ||
         System.get_env("CREDENTIALS_DIRECTORY") do
    config :tightbeam, :credentials_directory, value
  end

  # Kept as the name given and resolved at start (`Tightbeam.Harness.default/0`),
  # once this file's settings are applied: Antigravity is enabled only by
  # settings read above, which are not in effect while this file runs. An
  # unknown or disabled name is still refused before the gateway starts.
  if value = System.get_env("TIGHTBEAM_DEFAULT_HARNESS") do
    config :tightbeam, :default_harness, value
  end

  # The default selection is FIELDS, not one packed string: a packed default is one
  # vendor collision away from reading a context variant as a reasoning level.
  if model = Tightbeam.Model.default_from_env() do
    config :tightbeam, :default_model, model
  end

  for {key, value} <- Tightbeam.FeatureFlags.startup_overrides(:late) do
    config :tightbeam, key, value
  end

  if value = System.get_env("TIGHTBEAM_PROD_LIMIT") do
    config :tightbeam, :prod_limit, String.to_integer(value)
  end

  if value = System.get_env("TIGHTBEAM_ESCALATION_DECISION_DEADLINE_MS") do
    config :tightbeam, :escalation_decision_deadline_ms, String.to_integer(value)
  end

  if value = System.get_env("TIGHTBEAM_WORK_ITEM_TRIAGE_DEADLINE_MS") do
    config :tightbeam, :work_item_triage_deadline_ms, String.to_integer(value)
  end

  if value = System.get_env("TIGHTBEAM_UPDATE_FEED_URL") do
    config :tightbeam, :update_feed_url, value
  end

  if value = System.get_env("TIGHTBEAM_ADVERTISED_URL") do
    config :tightbeam, :advertised_url, value
  end

  # Named Harklight connections, as a JSON object of account name to the
  # Harklight Agent environment for that account, for example
  # {"hosted":{"HARKLIGHT_IDENTITY_DIR":"/path","HARKLIGHT_CA_FILE":null}}.
  # The gateway's own environment stays the default connection.
  if value = System.get_env("TIGHTBEAM_HARKLIGHT_ACCOUNTS") do
    config :tightbeam, :harklight_accounts, JSON.decode!(value)
  end

  # Select only new Harklight sends and unqualified item lookups.
  if value = System.get_env("TIGHTBEAM_HARKLIGHT_DEFAULT_ACCOUNT") do
    config :tightbeam, :harklight_default_account, value
  end

  # The decision-request relay has its own account selection.
  if value = System.get_env("TIGHTBEAM_DECISION_RELAY_HARKLIGHT_ACCOUNT") do
    config :tightbeam, :decision_relay_harklight_account, value
  end

  # Hosts are registered in the database by `tightbeam assimilate`.

  if value = System.get_env("TIGHTBEAM_DRAIN_TIMEOUT_MS") do
    config :tightbeam, :drain_timeout_ms, String.to_integer(value)
  end

  if value = System.get_env("TIGHTBEAM_ARCHIVE_DIR") do
    config :tightbeam, :archive_dir, value
  end

  for {variable, key} <- [
        {"TIGHTBEAM_WORKSPACE_ARCHIVE_MAX_ENTRIES", :workspace_archive_max_entries},
        {"TIGHTBEAM_WORKSPACE_ARCHIVE_MAX_BYTES", :workspace_archive_max_bytes},
        {"TIGHTBEAM_WORKSPACE_ARCHIVE_RESERVE_BYTES", :workspace_archive_reserve_bytes},
        {"TIGHTBEAM_WORKSPACE_ARCHIVE_RESERVE_PERCENT", :workspace_archive_reserve_percent},
        {"TIGHTBEAM_WORKSPACE_CLEANUP_STUCK_ATTEMPTS", :workspace_cleanup_stuck_attempts}
      ],
      value = System.get_env(variable) do
    config :tightbeam, key, String.to_integer(value)
  end

  if value = System.get_env("TIGHTBEAM_ARTIFACT_ARCHIVE_INLINE_LIMIT_BYTES") do
    config :tightbeam, :artifact_archive_inline_limit_bytes, String.to_integer(value)
  end

  if root = System.get_env("TIGHTBEAM_ARTIFACT_BLOB_ROOT") do
    config :tightbeam, :artifact_blob_root, root
  end

  if roots = System.get_env("TIGHTBEAM_ARTIFACT_BLOB_SECONDARY_ROOTS") do
    config :tightbeam, :artifact_blob_secondary_roots, String.split(roots, ":", trim: true)
  end

  for {var, key} <- [
        {"TIGHTBEAM_ARTIFACT_BLOB_BUDGET_BYTES", :artifact_blob_budget_bytes},
        {"TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_BYTES", :artifact_blob_free_floor_bytes},
        {"TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_PERCENT", :artifact_blob_free_floor_percent}
      ],
      value = System.get_env(var) do
    config :tightbeam, key, String.to_integer(value)
  end

  if value = System.get_env("TIGHTBEAM_DB_CALL_TIMEOUT_MS") do
    config :tightbeam, :db_call_timeout_ms, String.to_integer(value)
  end

  if value = System.get_env("TIGHTBEAM_LOCAL_HOST_NAME") do
    config :tightbeam, :local_host_name, value
  end
end
