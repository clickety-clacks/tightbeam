defmodule Tightbeam.Harness.OpenCode do
  @moduledoc """
  OpenCode, run as `opencode acp` with a private home.

  It borrows the API keys Tightbeam already has for Anthropic, OpenAI and
  OpenCode Go, and the named local OpenAI-compatible providers. Subscription
  sign-ins stay with the harness that owns them. `priv/opencode-launcher.cjs`
  writes OpenCode's configuration and completes its ACP replies;
  `priv/opencode-plugin.js` runs the rails and carries the served identity.
  """
  @behaviour Tightbeam.Harness

  alias Tightbeam.{Credentials, Homes, Identity, Model, Sandbox}
  alias Tightbeam.Harness.OpenCode.{Catalog, Conformance, Launcher}
  alias Tightbeam.Harness.Support
  alias Tightbeam.LocalOpenAi.Providers

  @external_resource Path.expand("../../../priv/opencode-plugin.js", __DIR__)
  @plugin_template File.read!(@external_resource)

  @cli "opencode"
  @package "opencode-ai"
  # The release the end-to-end tests run against.
  @tested_version "1.19.6"
  # .cjs, so Node loads it as CommonJS whatever package.json encloses the home.
  @launcher "tightbeam-launch-opencode.cjs"
  @plugin "config/opencode/plugin/tightbeam.js"
  @credential_file "data/opencode/auth.json"

  # Not `.opencode`: OpenCode installs npm packages into a project's.
  @skills_path ".tightbeam/opencode/skills"
  @identity_skill "served-identity"
  @identity_skill_name "tightbeam-served-identity"

  @api_keys_only "OpenCode uses the API keys added to Tightbeam for Anthropic, OpenAI, OpenCode Go and local providers."
  @no_renewal "OpenCode signs in with API keys, which do not expire"
  @capacity_unsupported "OpenCode uses API keys and local endpoints that report no subscription quota."

  @default_model %Model{family: "opencode-go/gpt-5.6-luna", effort: "medium", context: nil}

  @doc false
  def identity_skill_name, do: @identity_skill_name
  @doc false
  def skills_path, do: @skills_path
  @doc false
  def launcher_name, do: @launcher
  @doc false
  def plugin_name, do: @plugin
  @doc false
  def adapter_version, do: @tested_version

  @impl true
  def id, do: :opencode

  @impl true
  def wire_name, do: "opencode"

  @impl true
  def install_package, do: @package

  @impl true
  def cli_binary, do: @cli

  @impl true
  def adapter_path(_config), do: System.find_executable(@cli) || @cli

  @impl true
  def wire_projection do
    JSON.encode!(%{
      "id" => wire_name(),
      "wire_name" => wire_name(),
      "install_package" => @package,
      "cli_binary" => @cli,
      "process_markers" => [@launcher]
    })
  end

  @impl true
  def default_model, do: @default_model

  @impl true
  def capacity_reporting?, do: false

  @impl true
  def capacity_usage(_target, _request), do: {:unsupported, @capacity_unsupported}

  # --- sign-ins, all of them another harness's ---------------------------------

  @impl true
  def credential_provider, do: :opencode_go

  @impl true
  def runtime_credential_providers, do: [:opencode_go, :anthropic, :openai, :local_openai]

  @impl true
  def named_credential_provider, do: :local_openai

  @impl true
  def fixed_credential_kind, do: :api_key

  @impl true
  def credential_file, do: @credential_file

  @impl true
  def credential_env_vars, do: []

  @impl true
  def persisted_credential_provider(provider) do
    Enum.find(runtime_credential_providers(), &(to_string(&1) == to_string(provider))) ||
      raise ArgumentError, "unsupported persisted OpenCode provider #{inspect(provider)}"
  end

  @impl true
  def route_credential_providers(nil), do: runtime_credential_providers()

  def route_credential_providers(%Model{family: family}) do
    case family && String.split(family, "/", parts: 2) do
      [name, model] when model != "" -> List.wrap(provider(name))
      _ -> [credential_provider()]
    end
  end

  defp provider(name) do
    case Launcher.providers() do
      %{^name => provider} -> provider
      _ -> if local_name(name), do: :local_openai
    end
  end

  # The local provider an OpenCode provider name stands for.
  defp local_name(id) do
    name = Launcher.local_name(id)
    if Launcher.local_id(name) == id and Providers.validate_name(name) == {:ok, name}, do: name
  end

  @impl true
  def historical_credential_provider(nil), do: nil

  # A local name needs evidence that a retained model does not have.
  def historical_credential_provider(family),
    do: Map.get(Launcher.providers(), family |> String.split("/", parts: 2) |> hd())

  @impl true
  def route_credential_names(%Model{family: family}, :local_openai, evidence)
      when is_binary(family) do
    name = family |> String.split("/", parts: 2) |> hd() |> local_name()

    if name && configured?(evidence, name),
      do: {:ok, [name <> ".json"]},
      else: :error
  end

  def route_credential_names(_model, :local_openai, _evidence), do: :error
  def route_credential_names(_model, _provider, _evidence), do: {:ok, []}

  defp configured?(:catalog, _name), do: true

  defp configured?(target, name) do
    case target.() do
      {:ok, target} -> Providers.configured?(target, name)
      {:error, _reason} -> false
    end
  end

  @impl true
  def credential_ready?(target, home),
    do: Homes.credential_ready?(target, home, [@credential_file])

  @impl true
  def credential_live?(_target, _home, _opts), do: {:unknown, :provider_harness_owns_sign_in}

  @impl true
  def account_shared_entries(_target, _machine), do: []

  @impl true
  def account_sign_in(_target, _home, _opts),
    do: {:error, %{code: "account_sign_in_unsupported", message: @api_keys_only}}

  @impl true
  def account_complete_sign_in(_target, _home, _opts), do: {:error, :account_sign_in_unsupported}

  @impl true
  def account_credential_entries, do: []

  @impl true
  def rechecks_credential?, do: false

  @impl true
  def recheck_credential(_target, _home, _kind, _opts), do: :unsupported

  @impl true
  def confirm_terminal_auth(_target, _home, _evidence, _opts), do: :not_terminal

  @impl true
  def credential_format, do: nil

  @impl true
  def credential_hollow_reason(_bytes), do: nil

  @impl true
  def banked_credential(bytes), do: bytes

  @impl true
  def onboarded_metadata(_kind), do: %{}

  @impl true
  def credential_auth_dir(_base_dir, home), do: home

  @impl true
  def sign_in_renewal_due(_context), do: {:no_renewal, @no_renewal}

  @impl true
  def renew_sign_in(_context), do: {:no_renewal, @no_renewal}

  @impl true
  def renews_as_account_writer?, do: false

  # --- launch ------------------------------------------------------------------

  @impl true
  def ensure_adapter(target) do
    script = "PATH=#{Launcher.path(target)}; export PATH; command -v #{@cli} && command -v node"

    case target.sh.(Support.catalog_probe_argv(target.host_config.ssh, script)) do
      {_output, 0} ->
        {:ok, "opencode present"}

      {_output, _exit} ->
        {:error,
         %{
           code: "host_unready",
           message:
             "host #{target.host_name} is not ready for opencode: `opencode` and `node` must " <>
               "both be on its PATH. Install OpenCode there with `npm install -g #{@package}`, " <>
               "then retry."
         }}
    end
  end

  @impl true
  def preflight_launch(target, _home, opts) do
    with {:ok, _detail} <- ensure_adapter(target), do: {:ok, opts}
  end

  @impl true
  def prepare_launch(target, home, opts) do
    case Launcher.compose(target, home) do
      {:ok, %{"providers" => [_ | _]}} ->
        {:ok, launch(target, home, opts)}

      {:ok, answer} ->
        refusal(target, "has nothing to sign in with. #{@api_keys_only} " <> remedy(answer))

      {:error, {:executable_not_found, name}} ->
        refusal(target, "cannot start: `#{name}` is not on its PATH.")

      {:error, {:launcher_failed, detail}} ->
        refusal(target, "could not be configured: #{detail}")
    end
  end

  defp remedy(%{"errors" => errors}) when map_size(errors) > 0 do
    "These local providers did not answer: " <>
      Enum.map_join(errors, "; ", fn {name, error} -> "#{name} (#{error["message"]})" end) <> "."
  end

  defp remedy(_answer) do
    "A subscription sign-in is not an API key. Add one, for example with " <>
      "`#{Credentials.onboard_command(credential_provider())}`."
  end

  defp refusal(target, detail) do
    {:error, %{code: "host_unready", message: "OpenCode on #{target.host_name} #{detail}"}}
  end

  defp launch(target, home, opts) do
    command = [Path.join(home, @launcher), "acp", JSON.encode!(%{home: home})]

    if Support.local?(target) do
      [cmd: command, env: Keyword.fetch!(opts, :common_env)]
    else
      [
        cmd:
          ["ssh" | Support.ssh_opts()] ++
            [target.host_config.ssh, "exec", "env" | Keyword.fetch!(opts, :remote_env)] ++
            Enum.map(command, &Support.shell_quote/1),
        env: [{"TIGHTBEAM_LINEAGE", Keyword.fetch!(opts, :lineage)}]
      ]
    end
  end

  @impl true
  def session_config(session, guidance) do
    %{
      guidance: guidance,
      meta: %{},
      permission_mode: "build",
      effort_config: "effort",
      resident_model_switch: :in_place,
      canonical_model_prefixes: Enum.map(provider_names(session), &(&1 <> "/"))
    }
  end

  defp provider_names(session) do
    base_dir = Map.get(session, :base_dir) || get_in(session, [:host_config, :base_dir])
    local = if is_binary(base_dir), do: Providers.list(base_dir), else: []
    Map.keys(Launcher.providers()) ++ Enum.map(local, &Launcher.local_id/1)
  end

  @impl true
  def owned_home_entries, do: Support.owned_home_entries(@plugin, [@launcher])

  @impl true
  def reconcile_home(target, home, desired) do
    rails =
      case desired.rails do
        bytes when is_binary(bytes) -> bytes
        hooks -> plugin_source(hooks || %{})
      end

    result =
      Homes.reconcile(target, home, %{desired | rails: rails}, rails_filename: @plugin)

    write_launcher!(target, home)
    result
  end

  defp plugin_source(hooks) do
    @plugin_template
    |> String.replace("__TIGHTBEAM_SETTINGS__", hooks |> JSON.encode!() |> Base.encode64())
    |> String.replace("__TIGHTBEAM_INTENT_READER__", Tightbeam.Harness.Intent.javascript())
    |> String.replace(
      "__TIGHTBEAM_IDENTITY__",
      Path.join([@skills_path, "tightbeam__#{@identity_skill}", "SKILL.md"])
    )
  end

  defp write_launcher!(target, home) do
    if Support.local?(target) do
      Support.replace_file!(home, @launcher, Launcher.source(), 0o755)
    else
      file = Support.shell_quote(Path.join(home, @launcher))

      script =
        "printf %s #{Base.encode64(Launcher.source())} | base64 -d > #{file}.new && " <>
          "chmod 755 #{file}.new && mv #{file}.new #{file}"

      Support.run!(target, Support.catalog_probe_argv(target.host_config.ssh, script))
    end
  end

  @impl true
  def materialize_skills(target, cwd, snapshot) do
    snapshot =
      if String.trim(snapshot.guidance) == "",
        do: snapshot,
        else: put_in(snapshot.skills[@identity_skill], identity_skill(snapshot.guidance))

    Identity.materialize_for_harness!(target, snapshot, cwd, @skills_path)
  end

  defp identity_skill(guidance) do
    """
    ---
    name: #{@identity_skill_name}
    description: Tightbeam's reserved served-identity carrier. Do not invoke directly.
    ---
    #{guidance}
    """
  end

  @impl true
  def install_cli_projection(_cli_bin), do: :ok

  @impl true
  def probe_cli(target) do
    find = Map.get(target, :find_executable, &System.find_executable/1)
    Support.bounded_probe(find.(@cli), target)
  end

  @impl true
  def fetch_catalog(state), do: Catalog.fetch(state)

  # OpenCode answers a tune while a turn runs; the next turn uses it.
  @impl true
  def running_model_tuning_supported?, do: true

  @impl true
  def records_tool_calls?, do: true

  # `opencode acp` 1.19.6 advertises no steering. A second session/prompt joins
  # the running loop but answers only when the whole loop is idle, and starts a
  # new turn if it arrives after the loop ended, so no acceptance is knowable.
  @impl true
  def live_steering(_initialize),
    do: {:unsupported, "OpenCode 1.19.6 ACP has no steering request with an acceptance reply"}

  @impl true
  def recovery_check(target, home, model, timeout_ms) do
    case Launcher.check(target, home, model, plugin_source(%{}), timeout_ms) do
      {:ok, %{"outcome" => "succeeded"}} -> {:succeeded, nil}
      {:ok, %{"outcome" => "failed", "error" => error}} -> {:failed, error}
      {:ok, %{"outcome" => "inconclusive", "error" => error}} -> {:inconclusive, error}
      {:ok, %{"error" => error}} -> {:uncheckable, error}
      {:error, {:executable_not_found, name}} -> {:uncheckable, "`#{name}` is not on its PATH"}
      {:error, {:launcher_failed, detail}} -> {:inconclusive, detail}
    end
  end

  # --- sandbox -----------------------------------------------------------------

  # The launch writes the sign-ins and settings into the private home itself.
  @impl true
  def sandbox_home(_target, account_home) do
    Support.sandbox_home(account_home,
      keep: ["data/opencode/opencode.db*", "data/opencode/storage", "data/opencode/snapshot"]
    )
  end

  @impl true
  def sandbox_needs(target, home, _context) do
    local =
      case Providers.read_all_target(target) do
        {:ok, records} -> Enum.map(records, &Sandbox.url_domain(&1.endpoint))
        {:error, _reason} -> []
      end

    Support.sandbox_needs(
      domains: ["api.anthropic.com", "api.openai.com", "opencode.ai", "models.dev" | local],
      protect: Enum.map(["config", @launcher], &Path.join(home, &1)),
      executables: [@cli],
      # `opencode acp` talks to a server it starts on the loopback address.
      switches: ["allowLocalBinding"]
    )
  end

  # --- what OpenCode says ------------------------------------------------------

  @impl true
  def classify_auth_event(_event), do: :unknown

  @impl true
  def classify_subagent_event(_event), do: :skip

  # The launcher gives this answer once OpenCode's server has none by that name.
  @impl true
  def conversation_missing?(%{
        "code" => -32_602,
        "message" => "Invalid params: session not found: " <> _
      }),
      do: true

  def conversation_missing?(_reason), do: false

  # OpenCode retries a request itself, so none of these is sent again.
  @impl true
  def failure_evidence(
        %{"data" => %{"errorKind" => "opencode_provider_limit"} = data},
        %{origin: :turn}
      ) do
    %{
      class: "rate-limit-dead",
      account_quota?: true,
      adapter_retry?: true,
      reset_at: data["resetAt"]
    }
  end

  def failure_evidence(
        %{"data" => %{"errorKind" => "opencode_turn_failed"} = data},
        %{origin: :turn}
      ) do
    body = "#{data["finalError"]} #{data["responseBody"]}"
    %{adapter_retry?: true, account_wide?: String.contains?(body, "insufficient_quota")}
  end

  def failure_evidence(_reason, _context), do: %{}

  @impl true
  def reset_deadline(%{"data" => %{"resetAt" => at}}, _observed_at) when is_integer(at), do: at
  def reset_deadline(_reason, _observed_at), do: nil

  @impl true
  def conformance_vectors, do: Conformance.vectors()
end
