defmodule Tightbeam.FeatureFlags do
  @moduledoc """
  Active rollout flags and settings documented in `docs/feature-flags.md`.

  Runtime config translates startup environment values into application config.
  Consumers read application config at the same point they use each setting.
  A storage effect of `:schema` means the switch controls table creation or
  definitions. `:data` means it can change persisted records under existing schema.
  """

  # {documented name, application key, environment key, default, storage effect, parser}
  # Keep startup order so invalid input is refused in the same order as before.
  @early_startup [
    {"TIGHTBEAM_HARNESS_VERSION_SEEN", :harness_version_seen, "TIGHTBEAM_HARNESS_VERSION_SEEN",
     false, :data, :boolean},
    {"TIGHTBEAM_KNOWN_MODELS", :known_models, "TIGHTBEAM_KNOWN_MODELS", false, :none, :boolean},
    {"TIGHTBEAM_KNOWN_MODELS_REFRESH", :known_models_refresh, "TIGHTBEAM_KNOWN_MODELS_REFRESH",
     false, :data, :boolean},
    {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", :antigravity_interactive,
     "TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", false, :data, :enable_only},
    {"TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE", :harklight_item_id_capture,
     "TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE", false, :schema, :enable_only},
    {"TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING", :harklight_item_id_matching,
     "TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING", false, :schema, :enable_only},
    {"TIGHTBEAM_PI_TYPED_TURN_FAILURES", :pi_typed_turn_failures_enabled,
     "TIGHTBEAM_PI_TYPED_TURN_FAILURES", false, :data, :one_only},
    {"TIGHTBEAM_COORDINATOR_HOLD_DECISIONS", :coordinator_hold_decisions_enabled,
     "TIGHTBEAM_COORDINATOR_HOLD_DECISIONS", true, :data, :boolean},
    {"TIGHTBEAM_DIAGNOSTIC_EXPIRY", :diagnostic_expiry, "TIGHTBEAM_DIAGNOSTIC_EXPIRY", false,
     :data, :boolean},
    {"subtree_rules", :subtree_rules, "TIGHTBEAM_SUBTREE_RULES", false, :data, :boolean},
    {"TIGHTBEAM_ROW_REACTION_ASSIGN_WRITER", :row_reaction_assign_writer,
     "TIGHTBEAM_ROW_REACTION_ASSIGN_WRITER", false, :data, :boolean},
    {"TIGHTBEAM_WORK_ITEM_STATE_CAPTURE", :row_reaction_work_item_state_capture,
     "TIGHTBEAM_WORK_ITEM_STATE_CAPTURE", false, :data, :boolean},
    {"TIGHTBEAM_REGISTRY_ROUTES", :registry_routes, "TIGHTBEAM_REGISTRY_ROUTES", false, :data,
     :boolean},
    {"harness_switch_context_enabled", :harness_switch_context_enabled,
     "TIGHTBEAM_HARNESS_SWITCH_CONTEXT_ENABLED", true, :data, :boolean},
    {"TIGHTBEAM_PEOPLE_MESSAGING", :people_messaging_enabled, "TIGHTBEAM_PEOPLE_MESSAGING", false,
     :schema, :boolean},
    {"TIGHTBEAM_PEOPLE_MESSAGE_RELAY_SESSION", :people_message_relay_session,
     "TIGHTBEAM_PEOPLE_MESSAGE_RELAY_SESSION", nil, :data, :raw},
    {"TIGHTBEAM_DECISION_RELAY_PROCESSES", :decision_relay_processes,
     "TIGHTBEAM_DECISION_RELAY_PROCESSES", nil, :data, :raw},
    {"harklight_multi_binding", :harklight_multi_binding, "TIGHTBEAM_HARKLIGHT_MULTI_BINDING",
     false, :data, :boolean},
    {"harklight_pending_open_enabled", :harklight_pending_open_enabled,
     "TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED", false, :schema, :boolean},
    {"harklight_focus_optin", :harklight_focus_optin, "TIGHTBEAM_HARKLIGHT_FOCUS_OPTIN", true,
     :schema, :boolean},
    {"harklight_postclose_chat_clause", :harklight_postclose_chat_clause,
     "TIGHTBEAM_HARKLIGHT_POSTCLOSE_CHAT_CLAUSE", true, :none, :boolean},
    {"harklight_shared_feed", :harklight_shared_feed, "TIGHTBEAM_HARKLIGHT_SHARED_FEED", false,
     :schema, :boolean},
    {"provider_accounts_enabled", :provider_accounts_enabled,
     "TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", false, :schema, :numeric_boolean},
    {"TIGHTBEAM_TEST_PROVIDER_BASE_URLS", :test_provider_base_urls,
     "TIGHTBEAM_TEST_PROVIDER_BASE_URLS", nil, :none, :provider_base_urls}
  ]
  @late_startup [
    {"TIGHTBEAM_WORK_ITEM_FOLLOWTHROUGH_ENABLED", :work_item_followthrough_enabled,
     "TIGHTBEAM_WORK_ITEM_FOLLOWTHROUGH_ENABLED", false, :data, :enable_only},
    {"TIGHTBEAM_WORK_ITEM_INDICATORS_ENABLED", :work_item_indicators_enabled,
     "TIGHTBEAM_WORK_ITEM_INDICATORS_ENABLED", false, :none, :boolean},
    {"TIGHTBEAM_WAIT_LINKS_ENABLED", :wait_links_enabled, "TIGHTBEAM_WAIT_LINKS_ENABLED", false,
     :data, :enable_only},
    {"TIGHTBEAM_WORK_ITEM_WAITS_ENABLED", :work_item_waits_enabled,
     "TIGHTBEAM_WORK_ITEM_WAITS_ENABLED", false, :data, :enable_only},
    {"holder-prod-hourly-cap", :holder_prod_hourly_cap, "TIGHTBEAM_HOLDER_PROD_HOURLY_CAP", 16,
     :data, :cap},
    {nil, :holder_prod_report_only, "TIGHTBEAM_HOLDER_PROD_REPORT_ONLY", false, :data,
     :enable_only},
    {"holder-prod-mode", :holder_prod_mode, "TIGHTBEAM_HOLDER_PROD_MODE", "off", :data, :mode},
    {"holder-prod-quiet-minutes", :holder_prod_quiet_minutes,
     "TIGHTBEAM_HOLDER_PROD_QUIET_MINUTES", 30, :data, :quiet_minutes},
    {"holder-prod-scan-interval-seconds", :holder_prod_scan_interval_seconds,
     "TIGHTBEAM_HOLDER_PROD_SCAN_INTERVAL_SECONDS", 60, :data, :cap},
    {"holder-prod-per-scan-cap", :holder_prod_per_scan_cap, "TIGHTBEAM_HOLDER_PROD_PER_SCAN_CAP",
     16, :data, :cap},
    {"TIGHTBEAM_FOLLOW_UP_DATA_ROWS", :follow_up_data_rows, "TIGHTBEAM_FOLLOW_UP_DATA_ROWS",
     false, :data, :boolean},
    {"TIGHTBEAM_COMPACT_WAKE_WRITES", :compact_wake_writes, "TIGHTBEAM_COMPACT_WAKE_WRITES",
     false, :data, :boolean}
  ]
  @settings @early_startup ++
              @late_startup ++
              [{"rail_sweep_cleanup", :rail_sweep_cleanup, nil, false, :data, nil}]

  @entries Map.new(@settings, fn {name, key, env, default, storage, parser} ->
             {key,
              %{
                name: name,
                config_key: key,
                environment_key: env,
                default: default,
                storage: storage,
                parser: parser
              }}
           end)

  @doc "Returns the settings in the written register that currently have a runtime path."
  def register do
    @entries
    |> Map.values()
    |> Enum.reject(&is_nil(&1.name))
    |> Enum.flat_map(fn
      %{config_key: :holder_prod_mode} = entry ->
        [entry, %{entry | name: "HolderProd shipped default of `off`"}]

      entry ->
        [entry]
    end)
  end

  @doc "Whether successful engine launches publish first-seen version facts."
  @spec harness_version_seen?() :: boolean()
  def harness_version_seen?, do: read(:harness_version_seen) == true

  @doc "Reads a setting from application config with its shipped default."
  def read(key), do: Application.get_env(:tightbeam, key, default(key))

  @doc false
  def fetch(key) when is_map_key(@entries, key), do: Application.fetch_env(:tightbeam, key)

  @doc false
  def default(key), do: Map.fetch!(@entries, key).default

  @doc false
  def startup_overrides(:early), do: read_startup_overrides(@early_startup)
  def startup_overrides(:late), do: read_startup_overrides(@late_startup)

  defp read_startup_overrides(settings) do
    for {_name, key, env, _default, _storage, parser} <- settings,
        value = System.get_env(env),
        {:ok, parsed} <- [parse(value, parser, env)] do
      {key, parsed}
    end
  end

  defp parse("1", :one_only, _env), do: {:ok, true}
  defp parse(_value, :one_only, _env), do: :ignore
  defp parse(value, :raw, _env), do: {:ok, value}

  defp parse(value, :provider_base_urls, env),
    do: {:ok, Tightbeam.ProviderEndpoints.parse!(value, env)}

  defp parse("false", :enable_only, _env), do: :ignore

  defp parse("true", type, _env) when type in [:boolean, :enable_only, :numeric_boolean],
    do: {:ok, true}

  defp parse("false", type, _env) when type in [:boolean, :numeric_boolean], do: {:ok, false}
  defp parse("1", :numeric_boolean, _env), do: {:ok, true}
  defp parse("0", :numeric_boolean, _env), do: {:ok, false}

  defp parse(_value, :numeric_boolean, env),
    do: raise(ArgumentError, "#{env} must be 1, true, 0, or false")

  defp parse(mode, :mode, _env) when mode in ~w(sending report-only off), do: {:ok, mode}

  defp parse(_value, :mode, env),
    do: raise(ArgumentError, "#{env} must be sending, report-only, or off")

  defp parse(value, :cap, env) do
    case Integer.parse(value) do
      {cap, ""} when cap > 0 -> {:ok, cap}
      _ -> raise ArgumentError, "#{env} must be a positive integer"
    end
  end

  defp parse(value, :quiet_minutes, env) do
    case Integer.parse(value) do
      {minutes, ""} when minutes in 1..525_600 -> {:ok, minutes}
      _ -> raise ArgumentError, "#{env} must be an integer from 1 through 525600"
    end
  end

  defp parse(_value, type, env) when type in [:boolean, :enable_only],
    do: raise(ArgumentError, "#{env} must be true or false")

  @doc false
  def harklight_multi_binding?, do: read(:harklight_multi_binding) == true

  @doc """
  Whether subtree rules are enabled: role-anchored rule scope, the `roles`
  filter, and the facts, operator and reminder form built on them.

  Configured as `config :tightbeam, :subtree_rules, true`, or with
  `TIGHTBEAM_SUBTREE_RULES=true` for a packaged gateway. Disabled by default.
  When disabled, Tightbeam uses the legacy rule loader and refuses saved-rule commands.
  """
  @spec subtree_rules?() :: boolean()
  def subtree_rules?, do: read(:subtree_rules) == true

  @doc "Whether a selected reaction may admit a new assignment action. Existing actions remain readable and executable with this writer disabled."
  def row_reaction_assign_writer?, do: read(:row_reaction_assign_writer) == true

  @doc """
  Whether new routes are validated against the harness registry: the selected
  adapter must own the catalog entry's credential provider, explicit `--harness`
  wins over the archetype preference at spawn, and Main and Tour Guide seeding,
  host moves and queued harness changes resolve their provider through
  `Tightbeam.Harness.Route`.

  Configured as `config :tightbeam, :registry_routes, true`, or with
  `TIGHTBEAM_REGISTRY_ROUTES=true` for a packaged gateway. Disabled by default.
  When disabled, write paths record and check providers as before.
  """
  @spec registry_routes?() :: boolean()
  def registry_routes?, do: read(:registry_routes) == true

  @doc """
  Whether converted post-commit follow-ups are written as data rows (format 2)
  instead of closure rows (format 1).

  Configured as `config :tightbeam, :follow_up_data_rows, true`, or with
  `TIGHTBEAM_FOLLOW_UP_DATA_ROWS=true` for a packaged gateway. Disabled by
  default. Only writes depend on it: this build carries out pending rows of
  both formats whatever the setting. A build with the data reader but without
  a converted kind's handler keeps that kind's rows parked and does not run
  them, so enable this only where the rollback release has both.
  """
  @spec follow_up_data_rows?() :: boolean()
  def follow_up_data_rows?, do: read(:follow_up_data_rows) == true

  @doc "Whether ordinary prompt retries write linked payloads."
  @spec compact_wake_writes?() :: boolean()
  def compact_wake_writes?, do: read(:compact_wake_writes) == true

  @doc "Whether consumers may use the shipped advisory model metadata."
  def known_models?, do: Tightbeam.KnownModels.Lookup.enabled?()

  @doc "Whether the Antigravity harness is opted in."
  @spec antigravity_interactive?() :: boolean()
  def antigravity_interactive?, do: read(:antigravity_interactive) == true
end
