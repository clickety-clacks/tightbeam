defmodule Tightbeam.Harness do
  @bundle_path Application.app_dir(:tightbeam, "priv/harness_bundle.json")
  @external_resource @bundle_path
  @bundle @bundle_path |> File.read!() |> JSON.decode!()
  @registry_path Application.app_dir(:tightbeam, "priv/harness_registry.json")
  @external_resource @registry_path
  @registry_rows @registry_path |> File.read!() |> JSON.decode!()
  @production_registry @registry_rows
                       |> Enum.reject(&(&1["enabled"] == false))
                       |> Enum.map(fn row ->
                         row["module"] |> String.split(".") |> Module.concat()
                       end)
  @dormant_registry @registry_rows
                    |> Enum.filter(&(&1["enabled"] == false))
                    |> Enum.map(fn row ->
                      row["module"] |> String.split(".") |> Module.concat()
                    end)
  @fixture_harness? Application.compile_env(:tightbeam, :fixture_harness, false)
  @registered_modules Map.new(@registry_rows, fn row ->
                        module = row["module"] |> String.split(".") |> Module.concat()
                        {String.to_atom(row["id"]), module}
                      end)
  @onboarding_providers (for row <- @registry_rows,
                             %{"command" => command, "id" => id, "ceremony" => ceremony} <-
                               Map.get(row, "providers", []),
                             into: %{} do
                           {command, {String.to_atom(id), ceremony}}
                         end)
  @provider_modules (for row <- @registry_rows,
                         %{"id" => provider} <- Map.get(row, "providers", []),
                         into: %{} do
                       {String.to_atom(provider),
                        Map.fetch!(@registered_modules, String.to_atom(row["id"]))}
                     end)
  @bundle_checklist Enum.map_join(@bundle["obligations"], "\n", fn obligation ->
                      "- `#{obligation["id"]}` — #{obligation["title"]}: " <>
                        obligation["description"]
                    end)

  @moduledoc """
  Stateless adapter boundary for every supported agent harness.

  Callers select a module from this registry and state intent. Harness
  implementations own their literals and perform the harness-shaped effects.

  Adding a harness is one bundle satisfaction surface:

  #{@bundle_checklist}
  """

  alias Tightbeam.Harness.{FailureEvidence, Fixture}

  @type target :: map()
  @type launch_plan :: keyword()
  @type launch_refusal :: %{
          required(:code) => String.t(),
          required(:message) => String.t(),
          optional(:details) => map()
        }
  @type preflight_result :: {:ok, keyword()} | {:error, launch_refusal()}
  @type launch_result :: {:ok, launch_plan()} | {:error, launch_refusal()}
  @type ensure_result :: {:ok, String.t()} | {:error, launch_refusal()}
  @type credential_migration_result ::
          :ok
          | {:error, %{path: String.t(), source: String.t(), reason: atom()}}
  @type probe_result ::
          {:ok, %{bin: String.t(), version: String.t()}}
          | {:error, :not_found | {:exec_failed, String.t()} | launch_refusal()}
  @type desired_home :: map()
  @type credential_liveness ::
          :live | {:dead, term()} | {:unknown, term()}

  @callback id() :: atom()
  @callback wire_name() :: String.t()
  @callback credential_provider() :: atom()
  @callback route_credential_providers(Tightbeam.Model.t() | nil) :: [atom()]
  @callback legacy_credential_names(atom(), Tightbeam.Model.t() | nil) :: [String.t()] | nil
  @callback runtime_credential_providers() :: [atom()]
  @callback persisted_credential_provider(term()) :: atom()
  @callback session_adapter_key(String.t(), String.t()) :: Tightbeam.Placement.adapter_key()
  @callback adapter_identity_scope(term()) :: :readiness | {:session, binary()} | :none
  @callback runtime_launch_opts(keyword(), map(), String.t()) :: keyword()
  @callback historical_credential_provider(String.t() | nil) :: atom() | nil
  @callback route_credential_names(
              Tightbeam.Model.t() | nil,
              atom(),
              :catalog | (-> {:ok, target()} | {:error, term()})
            ) :: {:ok, [String.t()]} | :error
  @callback credential_env_vars() :: [String.t()]

  @doc """
  The model a fresh org runs on this harness when nobody has chosen one.

  A CONSTANT in the boot path used to name claude-sonnet-5 whatever harness was
  in play, so a codex-only box defaulted to a model its harness cannot run and
  failed on the first turn naming a vendor the operator never installed
  (Flynn, 2026-08-04). Each harness names its own.
  """
  @callback default_model() :: Tightbeam.Model.t()
  @callback install_package() :: binary()
  @doc """
  The vendor CLI this harness invokes directly.

  An operator prerequisite, never something Tight Beam installs: assimilation puts
  Tight Beam's own plumbing on a satellite -- adapters, CLI, base dir -- and enabling
  a harness there presupposes this binary is already on that machine's PATH. It is
  projected on the wire so the satellite probe can check for it by name.
  """
  @callback cli_binary() :: binary()
  @callback wire_projection() :: binary()
  @callback preflight_launch(target(), String.t(), keyword()) :: preflight_result()
  @callback prepare_launch(target(), String.t(), keyword()) :: launch_plan() | launch_result()
  @callback check_launch(launch_plan(), String.t(), ([String.t()] -> {String.t(), integer()})) ::
              launch_result()
  @callback ensure_adapter(target()) :: ensure_result()
  @callback session_config(map(), binary()) :: map()
  @doc "Optional harness-owned metadata for loading an existing ACP session."
  @callback session_load_meta(map(), binary()) :: map()
  @doc "An evidenced ACP submission limit across all text parts, in Unicode scalar values."
  @callback submission_text_limit() :: pos_integer() | nil
  @doc "Optional per-thread guidance projection before the first model turn."
  @callback project_session_identity(target(), String.t(), binary()) :: :ok | {:error, term()}
  @doc "Optional verification that the projected hook ran during an adapter gate."
  @callback verify_session_identity_hook(target(), String.t()) :: :ok | {:error, term()}
  @doc "The harness-owned leaf entries of a projected home."
  @callback owned_home_entries() :: [String.t()]
  @callback reconcile_home(target(), String.t(), desired_home()) :: map()
  @callback conversation_directory() :: String.t()
  @callback materialize_skills(target(), String.t(), map()) :: map()
  @callback credential_ready?(target(), String.t()) :: boolean()
  @callback credential_live?(target(), String.t(), keyword()) :: credential_liveness()
  @doc "Materialize a supported legacy auth link before regular-file readiness is checked."
  @callback materialize_legacy_credential_link(target(), String.t()) ::
              credential_migration_result()
  @doc """
  Give the harness one real run against a freshly banked credential.

  Some harnesses learn what an account is entitled to only by ASKING the server, and cache
  the answer in their own home. Claude Code does: its extra model options -- a 1M-context
  Opus, Fable -- arrive in `additionalModelOptionsCache` on first use and are absent from a
  cold home, so a catalog derived before anything has run reports a subset and reports it as
  the truth.

  That is a deadlock, not a delay: an incomplete catalog means no model can be placed, so no
  session spawns, so the cache never fills, so the catalog stays incomplete. Nothing about it
  self-heals. One run at onboarding, when the credential has just been proven anyway, is what
  breaks it.

  Optional: a harness that keeps no such state need not implement it.
  """
  @callback warm_home(target(), String.t()) :: :ok | {:error, term()}

  @callback install_cli_projection(String.t()) :: :ok
  @callback probe_cli(target()) ::
              {:ok, %{bin: String.t(), version: String.t()}}
              | {:error, :not_found | {:exec_failed, String.t()} | launch_refusal()}
  @type failure_context :: %{
          required(:origin) => :turn | :compactor,
          required(:model) => String.t() | nil,
          required(:observed_at) => integer(),
          optional(:stage) => term()
        }
  @type provider_failure_evidence :: %{
          optional(:class) => String.t(),
          optional(:authoritative?) => boolean(),
          optional(:adapter_retry?) => boolean(),
          optional(:reset_at) => integer() | nil
        }

  @doc "Interpret the registered provider's terminal error, without changing durable state."
  @callback failure_evidence(term(), failure_context()) :: provider_failure_evidence()
  @callback reset_deadline(term(), integer()) :: integer() | nil
  @callback recovery_probe(String.t(), GenServer.server(), map(), integer()) ::
              {:succeeded | :failed | :inconclusive | :uncheckable, String.t() | nil}
  @callback classify_auth_event(map()) :: :terminal | :transient | :unknown
  @callback classify_subagent_event(map()) ::
              {:subagent_start | :subagent_stop, map()} | :skip
  @doc "Fetch one catalog. A positive omission count marks a usable but incomplete listing."
  @callback fetch_catalog(map()) ::
              {:ok, [map()]} | {:ok, [map()], pos_integer()} | {:error, term()}

  @callback records_tool_calls?() :: boolean()
  @doc "Whether a running turn accepts model tuning without replacing its conversation."
  @callback running_model_tuning_supported?() :: boolean()

  @optional_callbacks legacy_credential_names: 2,
                      runtime_credential_providers: 0,
                      persisted_credential_provider: 1,
                      session_adapter_key: 2,
                      adapter_identity_scope: 1,
                      runtime_launch_opts: 3,
                      route_credential_providers: 1,
                      historical_credential_provider: 1,
                      route_credential_names: 3,
                      failure_evidence: 2,
                      reset_deadline: 2,
                      recovery_probe: 4,
                      conversation_directory: 0,
                      preflight_launch: 3,
                      check_launch: 3,
                      warm_home: 2,
                      materialize_legacy_credential_link: 2,
                      records_tool_calls?: 0,
                      running_model_tuning_supported?: 0,
                      submission_text_limit: 0,
                      session_load_meta: 2,
                      project_session_identity: 3,
                      verify_session_identity_hook: 2

  @spec preflight_launch(module(), target(), String.t(), keyword()) :: preflight_result()
  def preflight_launch(module, target, home, opts) do
    if function_exported?(module, :preflight_launch, 3),
      do: module.preflight_launch(target, home, opts),
      else: {:ok, opts}
  end

  @spec prepare_launch(module(), target(), String.t(), keyword()) :: launch_result()
  def prepare_launch(module, target, home, opts) do
    case module.prepare_launch(target, home, opts) do
      {:ok, plan} when is_list(plan) ->
        {:ok, plan}

      {:error, %{code: code, message: message} = refusal}
      when is_binary(code) and is_binary(message) ->
        {:error, refusal}

      plan when is_list(plan) ->
        {:ok, plan}
    end
  end

  @doc "Check a completed launch plan before the coordinator starts an adapter."
  def check_launch(module, opts, host, run) do
    if function_exported?(module, :check_launch, 3),
      do: module.check_launch(opts, host, run),
      else: {:ok, opts}
  end

  @spec ensure_adapter(module(), target()) :: ensure_result()
  def ensure_adapter(module, target), do: module.ensure_adapter(target)

  @spec session_load_meta(atom() | module(), map(), binary()) :: map()
  def session_load_meta(harness, session, guidance) do
    module = module!(harness)
    Code.ensure_loaded!(module)

    if function_exported?(module, :session_load_meta, 2),
      do: module.session_load_meta(session, guidance),
      else: module.session_config(session, guidance).meta
  end

  @spec materialize_legacy_credential_link(module(), target(), String.t()) ::
          credential_migration_result()
  def materialize_legacy_credential_link(module, target, home) do
    if function_exported?(module, :materialize_legacy_credential_link, 2),
      do: module.materialize_legacy_credential_link(target, home),
      else: :ok
  end

  @spec probe_cli(module(), target()) :: probe_result()
  def probe_cli(module, target), do: module.probe_cli(target)

  @doc "Resolve the registered receiver's text limit; nil claims no fixed ACP text maximum."
  def submission_text_limit(nil), do: nil

  def submission_text_limit(harness) when is_binary(harness) do
    module =
      Enum.find(known(), &(&1.wire_name() == harness)) ||
        raise ArgumentError, "unknown harness: #{inspect(harness)}"

    submission_text_limit(module)
  end

  def submission_text_limit(harness) when is_atom(harness) do
    module = module!(harness)
    Code.ensure_loaded!(module)

    if function_exported?(module, :submission_text_limit, 0),
      do: module.submission_text_limit(),
      else: nil
  end

  def records_tool_calls?(harness) do
    module = module!(harness)
    Code.ensure_loaded!(module)
    function_exported?(module, :records_tool_calls?, 0) and module.records_tool_calls?()
  end

  @spec running_model_tuning_supported?(atom() | binary()) :: boolean()
  def running_model_tuning_supported?(harness) do
    case Enum.find(known(), fn module ->
           harness in [module, module.id(), module.wire_name()]
         end) do
      nil ->
        false

      module ->
        Code.ensure_loaded!(module)

        function_exported?(module, :running_model_tuning_supported?, 0) and
          module.running_model_tuning_supported?()
    end
  end

  @callback conformance_vectors() :: %{
              required(String.t()) => [
                %{
                  required(:case) => String.t(),
                  required(:expected) => term(),
                  required(:input) => map(),
                  required(:support) => :supported | {:unsupported, String.t()}
                }
              ]
            }

  @doc "The ordered harness registry. Its order is the product fallback order."
  @spec all() :: [module()]
  def all do
    enabled_dormant = Application.get_env(:tightbeam, :enabled_dormant_harnesses, [])

    @production_registry ++
      Enum.filter(@dormant_registry, &dormant_enabled?(&1, enabled_dormant)) ++
      if(@fixture_harness?, do: [Fixture], else: [])
  end

  defp dormant_enabled?(Tightbeam.Harness.Antigravity, _enabled),
    do: Tightbeam.Harness.Antigravity.configured?()

  defp dormant_enabled?(module, enabled), do: module.id() in enabled

  @doc false
  def npm_adapter?(module),
    do: module not in [Tightbeam.Harness.Cursor, Tightbeam.Harness.Antigravity]

  @doc "Whether a harness may be absent from a host without indicating a setup problem."
  @spec optional?(module()) :: boolean()
  def optional?(Tightbeam.Harness.Pi), do: true
  def optional?(_module), do: false

  @doc false
  @spec optional_unconfigured?(module(), (atom() -> term())) :: boolean()
  def optional_unconfigured?(module, credential_status) when is_function(credential_status, 1) do
    if optional?(module) do
      Enum.all?(configuration_providers(module), fn provider ->
        credential_status.(provider) == {:needs_onboarding, :missing}
      end)
    else
      false
    end
  end

  defp configuration_providers(module) do
    if Tightbeam.FeatureFlags.registry_routes?(),
      do: credential_providers(module),
      else: runtime_credential_providers(module)
  end

  @doc "Providers whose credentials control the placement runtime, in lookup order."
  def runtime_credential_providers(module) do
    if Code.ensure_loaded?(module) and
         function_exported?(module, :runtime_credential_providers, 0),
       do: module.runtime_credential_providers(),
       else: [module.credential_provider()]
  end

  @doc "Enabled adapters that use this provider for placement runtime lifecycle."
  def harnesses_for_provider_runtime(provider) do
    Enum.filter(all(), &(provider in runtime_credential_providers(&1)))
  end

  @doc "Resolve a stored credential owner using the harness's retained vocabulary."
  def session_credential_provider(harness, session) do
    with %{provider: provider} <- session,
         module when not is_nil(module) <- registered_module(harness),
         true <- function_exported?(module, :persisted_credential_provider, 1) do
      module.persisted_credential_provider(provider)
    else
      _ -> parse!(harness).credential_provider()
    end
  end

  @doc "Read the credential filenames used by the pre-registry route."
  def legacy_credential_names(provider, model) do
    with module when not is_nil(module) <- Map.get(@provider_modules, provider),
         true <-
           Code.ensure_loaded?(module) and function_exported?(module, :legacy_credential_names, 2) do
      module.legacy_credential_names(provider, model)
    else
      _ -> nil
    end
  end

  @doc "Resolve a credential onboarding command, including registered dormant adapters."
  def onboarding_provider(command) do
    Map.get(@onboarding_providers, command) ||
      if @fixture_harness?, do: Fixture.onboarding_provider(command)
  end

  @doc false
  def onboarding_kind("opencode-go-key", "apiKey"), do: {:ok, :api_key}
  def onboarding_kind("opencode-go-key", _kind), do: {:error, :api_key_only}
  def onboarding_kind("named-openai-endpoint", "subscription"), do: {:error, :api_key_only}
  def onboarding_kind("named-openai-endpoint", _kind), do: {:ok, :api_key}
  def onboarding_kind(_ceremony, nil), do: {:ok, :subscription}
  def onboarding_kind(_ceremony, "subscription"), do: {:ok, :subscription}
  def onboarding_kind(_ceremony, "apiKey"), do: {:ok, :api_key}
  def onboarding_kind(_ceremony, _unknown), do: :error

  @doc false
  def onboarding_source(_ceremony, _phase, _kind, nil), do: {:ok, :interactive}

  def onboarding_source("anthropic-oauth", phase, :subscription, "nativeCli")
      when phase in ["begin", "finish", "cancel"],
      do: {:ok, :native_cli}

  def onboarding_source("opencode-go-key", "begin", _kind, "daemonCredential"),
    do: {:ok, :daemon_credential}

  def onboarding_source(_ceremony, _phase, _kind, "daemonCredential"),
    do:
      {:error,
       {:credential_source, "daemon credential delivery is supported only for opencode-go begin"}}

  def onboarding_source(_ceremony, _phase, _kind, _source),
    do: {:error, :unknown_credential_source}

  @doc "The runtime adapter for a session on the named host."
  def session_adapter_key(module, session) do
    if session_adapter_scope?(module),
      do: module.session_adapter_key(session.session_key, session.host),
      else: {module.id(), "shared", session.host}
  end

  def session_adapter_key(module, session_key, host),
    do: session_adapter_key(module, %{session_key: session_key, host: host})

  @doc "Whether sessions run in dedicated adapters under placement readiness."
  def session_adapter_scope?(harness) do
    module = registered_module(harness) || harness

    is_atom(module) and Code.ensure_loaded?(module) and
      function_exported?(module, :session_adapter_key, 2)
  end

  @doc "Identify the scope of an existing adapter key without rewriting it."
  def adapter_key_scope({harness, identity, _host}) do
    module = if is_atom(harness), do: registered_module(harness)

    cond do
      module && function_exported?(module, :adapter_identity_scope, 1) ->
        module.adapter_identity_scope(identity)

      identity == "shared" ->
        :shared

      true ->
        :none
    end
  end

  def adapter_key_scope(_key), do: :none

  @doc false
  def runtime_launch_opts(module, opts, host, identity) do
    if function_exported?(module, :runtime_launch_opts, 3),
      do: module.runtime_launch_opts(opts, host, identity),
      else: opts
  end

  defp registered_module(harness) when is_binary(harness), do: known_module(harness)

  defp registered_module(harness) do
    case Map.get(@registered_modules, harness) do
      nil -> nil
      module -> Code.ensure_loaded!(module)
    end
  end

  @doc "Credential providers that may own a route on the registered adapter."
  def credential_providers(module, model \\ nil) do
    if Code.ensure_loaded?(module) and function_exported?(module, :route_credential_providers, 1),
      do: module.route_credential_providers(model),
      else: [module.credential_provider()]
  end

  @doc "Infer a credential owner from retained adapter and model evidence alone."
  def historical_credential_provider(module, family) do
    if function_exported?(module, :historical_credential_provider, 1) do
      module.historical_credential_provider(family)
    else
      case credential_providers(module) do
        [provider] -> provider
        _ -> nil
      end
    end
  end

  @doc false
  def route_credential_names(module, model, provider, evidence) do
    if function_exported?(module, :route_credential_names, 3),
      do: module.route_credential_names(model, provider, evidence),
      else: {:ok, []}
  end

  @doc "All known harness modules, including dormant entries used by onboarding."
  @spec known() :: [module()]
  def known do
    @production_registry ++ @dormant_registry ++ if(@fixture_harness?, do: [Fixture], else: [])
  end

  @doc "Resolve a retained wire name, including adapters that are currently disabled."
  def known_module(wire_name) when is_binary(wire_name) do
    Enum.find(known(), &(&1.wire_name() == wire_name))
  end

  @doc false
  def recovery_probe_adapter(wire_name) when is_binary(wire_name) do
    case known_module(wire_name) do
      nil -> nil
      module -> if function_exported?(module, :recovery_probe, 4), do: module
    end
  end

  def recovery_probe_adapter(_wire_name), do: nil

  @doc "Resolve an enabled wire name, ID, or module for a new route."
  @spec enabled_module(term()) :: module() | nil
  def enabled_module(value) when is_binary(value) do
    Enum.find(all(), &(&1.wire_name() == value))
  end

  def enabled_module(value) when is_atom(value) do
    Enum.find(all(), &(&1 == value or &1.id() == value))
  end

  def enabled_module(_value), do: nil

  @doc "Whether the registered harness accepts inline image attachments in turn prompts."
  @spec inline_attachments?(atom() | binary()) :: boolean()
  def inline_attachments?(harness) do
    original_file_attachments?(harness)
  end

  @doc "Whether the existing original-file workspace route is covered for this harness."
  @spec original_file_attachments?(atom() | binary()) :: boolean()
  def original_file_attachments?(harness) do
    Enum.any?(known(), fn module ->
      module in [Tightbeam.Harness.Claude, Tightbeam.Harness.Codex] and
        harness in [module, module.id(), module.wire_name()]
    end)
  end

  @doc "The configured default harness module, or the first registry entry."
  @spec default() :: module()
  def default do
    case Application.get_env(:tightbeam, :default_harness) do
      nil -> hd(all())
      value when is_atom(value) -> module!(value)
      value when is_binary(value) -> parse!(value)
    end
  end

  @doc "Resolve a harness id or module, raising at every unknown boundary."
  @spec module!(atom() | module()) :: module()
  def module!(value) when is_atom(value) do
    Enum.find(known(), &(&1 == value or &1.id() == value)) ||
      raise ArgumentError, "unknown harness: #{inspect(value)}"
  end

  @doc false
  def assess_failure(harness, reason, context) do
    FailureEvidence.assess(failure_adapter(harness), reason, context)
  end

  @doc false
  def legacy_reset_deadline(harness, cause, observed_at) when is_binary(cause) do
    with {:ok, evidence} <-
           cause |> String.split(" reason=", parts: 2) |> List.last() |> JSON.decode() do
      module = failure_adapter(harness)

      deadline =
        if module && function_exported?(module, :reset_deadline, 2) do
          module.reset_deadline(evidence, observed_at)
        end

      # Older model holds can carry typed Claude reset evidence under any harness.
      deadline || Tightbeam.Harness.Claude.reset_deadline(evidence, observed_at)
    else
      _ -> nil
    end
  end

  def legacy_reset_deadline(_harness, _cause, _at), do: nil

  defp failure_adapter(harness) do
    Enum.find(known(), fn module ->
      module == harness or module.id() == harness or module.wire_name() == harness
    end)
  end

  @doc "Serialize the CLI registry for both the live route and the boot cache."
  def cli_registry do
    all()
    |> Enum.map(fn module ->
      projection = module.wire_projection() |> JSON.decode!()

      case Enum.find(@registry_rows, &(&1["id"] == Atom.to_string(module.id()))) do
        %{"providers" => providers} ->
          Map.put(projection, "providers", Enum.map(providers, &Map.delete(&1, "setup")))

        _ ->
          projection
      end
    end)
    |> JSON.encode!()
  end

  @doc "Parse a wire harness name, raising instead of selecting another harness."
  @spec parse!(binary()) :: module()
  def parse!(wire_name) when is_binary(wire_name) do
    enabled_module(wire_name) ||
      raise ArgumentError,
            "unknown harness #{inspect(wire_name)}; expected one of: " <>
              Enum.map_join(all(), ", ", & &1.wire_name())
  end
end
