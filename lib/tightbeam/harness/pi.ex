defmodule Tightbeam.Harness.Pi do
  @moduledoc false
  @behaviour Tightbeam.Harness

  @impl true
  def recovery_check(target, home, model, timeout_ms),
    do: Tightbeam.Harness.AcpRecovery.check(__MODULE__, target, home, model, timeout_ms)


  require Logger

  alias Tightbeam.ErrorDiagnostic
  alias Tightbeam.Harness.Support
  alias Tightbeam.Model
  alias Tightbeam.LocalOpenAi.Providers
  alias Tightbeam.PiProvider
  alias Tightbeam.PiProvider.OpenCodeGo

  @models_json "models.json"
  # The .cjs extension makes Node load the launcher as CommonJS whatever
  # package.json encloses the base directory; an extensionless file under a
  # "type": "module" package is loaded as an ES module and cannot `require`.
  @launcher "tightbeam-launch-pi.cjs"
  @external_resource Path.expand("../../../priv/pi-launcher.cjs", __DIR__)
  @launcher_template File.read!(@external_resource)

  @doc false
  def launcher_source do
    String.replace(
      @launcher_template,
      "__TIGHTBEAM_OWNED_SKILLS__",
      JSON.encode!(Tightbeam.Homes.baseline_skill_names())
    )
  end

  @adapter_version "0.0.36"
  @adapter_package "pi-acp"
  @adapter_bundle "index.js"

  # pi-acp 0.0.36 rejects a failed turn with an untyped internal error: the
  # final assistant error, an exhausted auto-retry and a rejected RPC prompt
  # all reach the client as a plain message, with the raw provider text. These
  # replacements make that rejection a typed JSON-RPC error with Pi's attempt
  # count and a redacted, bounded final error.
  @pi_turn_failure_helpers ~S"""
  // Tightbeam: Pi retries a failed provider request itself and reports the
  // outcome as events. A failed turn reaches the ACP client as a typed JSON-RPC
  // error carrying Pi's logical attempt count, never as end_turn. Transport
  // retries below Pi and provider billing are not observable here.
  // Port of Tightbeam.ErrorDiagnostic.redact_text/1; harness_pi_test keeps the
  // two equal. Redaction runs before whitespace collapse and the length bound.
  function tightbeamPiFailuresEnabled() {
    return process.env.PI_ACP_TIGHTBEAM_TURN_FAILURES === "1";
  }
  function tightbeamPiMaskValue(value) {
    if (value[0] === '"' || value[0] === "'") return `${value[0]}[REDACTED:secret_field]${value[0]}`;
    const scheme = /^(bearer|basic|token)(\s+)/i.exec(value);
    return scheme ? `${scheme[1]}${scheme[2]}[REDACTED:secret_field]` : "[REDACTED:secret_field]";
  }
  function tightbeamPiRedact(text) {
    return text
      .replace(
        /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(-----END [A-Z0-9 ]*PRIVATE KEY-----|$)/gs,
        () => "[REDACTED:private_key]"
      )
      .replace(
        /\b((?:proxy[-_]?)?authorization|x[-_]api[-_]key|api[-_]?key|access[-_]?token|refresh[-_]?token|id[-_]?token|client[-_]?secret|private[-_]?key|token|password|passwd|secret|cookie)(["']?\s*(?:=>|[:=])\s*)((?:bearer|basic|token)\s+(?:\[REDACTED:secret_field\]|[^\s,;"'&}\]]+)|"(?:[^"\\]|\\(?:[\s\S]|$))*(?:"|$)|'(?:[^'\\]|\\(?:[\s\S]|$))*(?:'|$)|\[REDACTED:secret_field\]|[^\s,;&}\]"']+)/gi,
        (_all, key, separator, value) => `${key}${separator}${tightbeamPiMaskValue(value)}`
      )
      .replace(
        /\b(bearer)(\s+)[A-Za-z0-9._~+\/-]{12,}=*/gi,
        (_all, scheme, space) => `${scheme}${space}[REDACTED:token]`
      )
      .replace(
        /\b([a-zA-Z][a-zA-Z0-9+.-]*:\/\/)[^\/\s:@\[]+(?::[^\/\s@]*)?@/g,
        (_all, scheme) => `${scheme}[REDACTED:userinfo]@`
      )
      .replace(
        /\b(?:github_pat_|gh[opusr]_|sk-|sk_|xox[abprs]-|tbc_|tbs_|tbt_|tbp_)[A-Za-z0-9_-]{8,}/g,
        () => "[REDACTED:token]"
      );
  }
  function tightbeamPiSafeError(raw) {
    const text = tightbeamPiRedact(String(raw ?? ""))
      .replace(/\s+/g, " ")
      .replace(/[\u0000-\u001f\u007f]/g, "")
      .trim();
    if (!text) return "unknown error";
    return text.length > 300 ? `${text.slice(0, 300)}...` : text;
  }
  function tightbeamPiTurnError(errorKind, piAttempts, raw) {
    const finalError = tightbeamPiSafeError(raw);
    const attempts = piAttempts === null ? "" : ` after ${piAttempts} attempts`;
    const message =
      errorKind === "pi_retry_exhausted"
        ? `pi retry exhausted${attempts}: ${finalError}`
        : `pi turn failed: ${finalError}`;
    return RequestError.internalError(
      { errorKind, piAttempts, transportAttempts: "unobserved", finalError },
      message
    );
  }
  function formatAutoRetryMessage(ev) {
  """

  @pi_prompt_rejected ~S"""
          const error = toPromptError(err);
          this.settleTurns(this.cancelRequested ? void 0 : error);
  """

  @pi_prompt_rejected_patched ~S"""
          let error = toPromptError(err);
          // Pi refused the prompt before its run started: no provider request.
          // An authentication refusal keeps pi-acp's own authRequired error.
          if (tightbeamPiFailuresEnabled() && error.code !== RequestError.authRequired().code) {
            error = tightbeamPiTurnError("pi_turn_failed", 0, err?.message ?? err);
          }
          this.settleTurns(this.cancelRequested ? void 0 : error);
  """

  @pi_assistant_error ~S"""
          if (reason === "error") this.pendingTurn.error = toPromptError(stringProp(message, "errorMessage"));
  """

  @pi_assistant_error_patched ~S"""
          if (reason === "error")
            this.pendingTurn.error = tightbeamPiFailuresEnabled()
              ? tightbeamPiTurnError("pi_turn_failed", 1, stringProp(message, "errorMessage"))
              : toPromptError(stringProp(message, "errorMessage"));
  """

  @pi_auto_retry_end ~S"""
        case "auto_retry_end": {
          if (ev.success === false) {
  """

  @pi_auto_retry_end_patched ~S"""
        case "auto_retry_end": {
          if (ev.success === false && tightbeamPiFailuresEnabled()) {
            // A later successful run (retry or compaction) clears the turn error.
            const retries = Number(ev.attempt);
            const piAttempts = Number.isInteger(retries) && retries >= 0 ? retries + 1 : null;
            if (this.pendingTurn) {
              this.pendingTurn.error = tightbeamPiTurnError("pi_retry_exhausted", piAttempts, ev.finalError);
            }
            const attempts = piAttempts === null ? "" : ` after ${piAttempts} attempts`;
            this.emit({
              sessionUpdate: "agent_message_chunk",
              content: {
                type: "text",
                text: this.cancelRequested
                  ? "Retry cancelled."
                  : `Retry exhausted${attempts}: ${tightbeamPiSafeError(ev.finalError)}`
              }
            });
            break;
          }
          if (ev.success === false) {
  """

  @pi_auto_retry_start ~S"""
            content: { type: "text", text: formatAutoRetryMessage(ev) }
  """

  # 0.0.36 appends Pi's raw error to each retry line; keep it redacted and bounded.
  @pi_auto_retry_start_patched ~S"""
            content: {
              type: "text",
              text: tightbeamPiFailuresEnabled()
                ? tightbeamPiSafeError(formatAutoRetryMessage(ev))
                : formatAutoRetryMessage(ev)
            }
  """

  @adapter_replacements [
    {"function formatAutoRetryMessage(ev) {\n", @pi_turn_failure_helpers},
    {@pi_prompt_rejected, @pi_prompt_rejected_patched},
    {@pi_assistant_error, @pi_assistant_error_patched},
    {@pi_auto_retry_start, @pi_auto_retry_start_patched},
    {@pi_auto_retry_end, @pi_auto_retry_end_patched}
  ]

  # OpenCode Go answers a request on a used-up plan with HTTP 429 and
  # `{"type":"error","error":{"type":"GoUsageLimitError","message":"Weekly usage
  # limit reached. Resets in 3 days. ..."}}`. Pi does not retry it, and its final
  # error is the status followed by that body or by the message alone.
  @plan_limit ~r/\bGoUsageLimitError\b|\b(?:5-hour|weekly|monthly) usage limit reached\. Resets in /i

  # The reset that message states: "3 days", "2hr 5min" or "12min".
  @plan_reset ~r/\bResets in (?:(?<days>\d+) days?|(?:(?<hours>\d+)hr )?(?<minutes>\d+)min)\b/i

  @credential_file "auth.json"
  @probe_model %Model{family: "opencode-go/gpt-5.6-luna", effort: "medium", context: nil}
  @identity_skill "served-identity"
  @identity_relative Path.join([
                       ".pi",
                       "skills",
                       "tightbeam__#{@identity_skill}",
                       "SKILL.md"
                     ])
  @doc false
  def adapter_version, do: @adapter_version

  @impl true
  def id, do: :pi

  @capacity_unsupported "Pi serves API-key and local endpoints that report no subscription quota."

  @impl true
  def capacity_reporting?, do: false

  @impl true
  def capacity_usage(_target, _request), do: {:unsupported, @capacity_unsupported}

  @impl true
  def wire_name, do: "pi"

  # Pi's own renewal (`pi auth print-bearer-token --min-expiry`) applies only to
  # OAuth sign-ins. Tightbeam's Pi signs in to OpenCode Go and named local
  # providers with API keys, which do not expire.
  @no_renewal "Pi signs in with API keys (OpenCode Go and local providers), which do not expire"

  @impl true
  def sign_in_renewal_due(_context), do: {:no_renewal, @no_renewal}

  @impl true
  def renew_sign_in(_context), do: {:no_renewal, @no_renewal}

  @impl true
  def renews_as_account_writer?, do: false

  @impl true
  def credential_provider, do: :opencode_go

  @impl true
  def credential_file, do: @credential_file

  @impl true
  def legacy_credential_names(:local_openai, %Model{family: family}) do
    case String.split(family, "/", parts: 2) do
      [name, _model] -> ["#{name}.json"]
      _ -> nil
    end
  end

  def legacy_credential_names(_provider, _model), do: nil

  @impl true
  def runtime_credential_providers, do: [:opencode_go, :local_openai]

  # Endpoints the operator names are local OpenAI-compatible providers.
  @impl true
  def named_credential_provider, do: :local_openai

  @impl true
  def persisted_credential_provider(provider) when provider in ["opencode_go", :opencode_go],
    do: :opencode_go

  def persisted_credential_provider(provider) when provider in ["local_openai", :local_openai],
    do: :local_openai

  def persisted_credential_provider(other) do
    raise ArgumentError, "unsupported persisted Pi credential provider #{inspect(other)}"
  end

  @session_identity_prefix "pi-session:"

  @impl true
  def session_adapter_key(session_key, host) when is_binary(session_key) and is_binary(host),
    do: {:pi, @session_identity_prefix <> session_key, host}

  @impl true
  def adapter_identity_scope("shared"), do: :readiness
  def adapter_identity_scope(@session_identity_prefix <> session_key), do: {:session, session_key}
  def adapter_identity_scope(_identity), do: :none

  @impl true
  def runtime_launch_opts(opts, host, identity) do
    opts
    |> Keyword.put(:pi_private_home, private_home(host, identity))
    |> Keyword.put(:statutes, identity == "shared" and Tightbeam.Rails.statutes?())
  end

  @doc false
  def private_home(%{base_dir: base_dir}, "shared") do
    Path.join([base_dir, "work", "pi-readiness-home"])
  end

  # Each provider account runs in its own adapter with its own private HOME.
  def private_home(%{base_dir: base_dir}, "acct_" <> _ = account_id) do
    Path.join([base_dir, "work", "pi-account-homes", account_id])
  end

  def private_home(%{base_dir: _base_dir} = host, @session_identity_prefix <> session_key) do
    Path.join([Tightbeam.Placement.host_workdir_path(host, session_key), ".tightbeam", "pi-home"])
  end

  @impl true
  def route_credential_providers(nil),
    do: Enum.map(PiProvider.all(), & &1.id()) ++ [:local_openai]

  def route_credential_providers(model) do
    case provider_route(model) do
      {:static, provider} -> [provider]
      {:local, _name} -> [:local_openai]
      :unqualified -> [credential_provider()]
      :invalid -> []
    end
  end

  @impl true
  def historical_credential_provider(family) when is_binary(family) do
    # The reserved provider namespace is durable evidence. A local name
    # needs route evidence that is absent from the retained turn model.
    case provider_route(%Model{family: family}) do
      {:static, provider} -> provider
      _ -> nil
    end
  end

  def historical_credential_provider(nil), do: nil

  @impl true
  def route_credential_names(model, :local_openai, evidence) do
    with {:local, name} <- provider_route(model),
         true <- named_route_configured?(evidence, name) do
      {:ok, [name <> ".json"]}
    else
      _ -> :error
    end
  end

  def route_credential_names(_model, _provider, _evidence), do: {:ok, []}

  defp provider_route(%Model{family: family}) when is_binary(family) do
    case String.split(family, "/", parts: 2) do
      [_model] ->
        :unqualified

      [name, model] ->
        cond do
          model == "" or String.trim(model) != model or String.starts_with?(model, "/") ->
            :invalid

          provider = Enum.find(PiProvider.all(), &(&1.model_prefix() == name <> "/")) ->
            {:static, provider.id()}

          Providers.validate_name(name) == {:ok, name} ->
            {:local, name}

          true ->
            :invalid
        end
    end
  end

  defp provider_route(_model), do: :unqualified

  defp named_route_configured?(:catalog, _name), do: true

  defp named_route_configured?(target, name) do
    case target.() do
      {:ok, target} ->
        Providers.configured?(target, name)

      {:error, reason} ->
        Logger.warning("pi named route target lookup failed (#{target_failure(reason)})")

        false
    end
  end

  # Placement refuses with a bare atom such as :unknown_host.
  defp target_failure(reason) when is_atom(reason), do: "error #{reason}"
  defp target_failure(reason), do: ErrorDiagnostic.log_summary(:error, reason)

  @impl true
  def credential_env_vars, do: []

  @impl true
  def default_model, do: @probe_model

  # pi-acp 0.0.36 advertises `_session/steering`, but decides a turn is running
  # from its own pendingTurn flag (dist/index.js:1025-1029), which stays set
  # after pi has marked the run inactive and before `agent_settled` arrives.
  # pi's `steer` RPC queues without checking for an active run, and the adapter
  # answers `injected` (:2717-2722) for a message pi then delivers with the next
  # prompt. Pi does not steer until acceptance is tied to the running run.
  @impl true
  def live_steering(_initialize),
    do:
      {:unsupported,
       "pi-acp 0.0.36 can answer injected for a message pi delivers with the next prompt"}

  @impl true
  def install_package, do: @adapter_package

  @impl true
  def cli_binary, do: "pi"

  @impl true
  def wire_projection do
    JSON.encode!(%{
      "id" => wire_name(),
      "wire_name" => wire_name(),
      "install_package" => install_package(),
      "cli_binary" => cli_binary(),
      "process_markers" => ["pi-acp"]
    })
  end

  @impl true
  def preflight_launch(target, _home, opts) do
    with {:ok, _detail} <- ensure_adapter(target), do: {:ok, opts}
  end

  @impl true
  def prepare_launch(target, home, opts) do
    binary = adapter_binary(target)

    private_home =
      Keyword.get(
        opts,
        :pi_private_home,
        Path.join(target.host_config.base_dir, "work/pi-readiness-home")
      )

    failure_flag = "1"

    controlled = [
      "HOME",
      "PI_REAL_HOME",
      "PI_CODING_AGENT_DIR",
      "PI_ACP_PI_COMMAND",
      "PI_ACP_TIGHTBEAM_TURN_FAILURES"
    ]

    if Enum.any?(Keyword.fetch!(opts, :common_env), fn {name, _} -> name in controlled end) or
         Enum.any?(Keyword.fetch!(opts, :remote_env), fn entry ->
           Enum.any?(controlled, &String.starts_with?(entry, &1 <> "="))
         end) do
      raise ArgumentError, "Pi isolation environment cannot be overridden"
    end

    ssh =
      if Support.local?(target) do
        ensure_private_home!(target, private_home)
        nil
      else
        {:ok, ssh} = absolute_executable(target, "ssh")
        ensure_private_home!(target, private_home, ssh)
        ssh
      end

    probe =
      if Keyword.fetch!(opts, :statutes) do
        probe_cwd = Path.join(target.host_config.base_dir, "work/gate-probe")

        if Support.local?(target) do
          File.rm_rf!(probe_cwd)
        else
          Support.run!(
            target,
            [ssh | Support.ssh_opts()] ++
              [target.host_config.ssh, "/bin/rm", "-rf", probe_cwd]
          )
        end

        ensure_opts = [base_dir: target.base_dir, sh: target.sh]

        ensure_opts =
          case Keyword.fetch!(opts, :sh_out) do
            nil -> Keyword.put(ensure_opts, :sh_out, target.sh)
            sh_out -> Keyword.put(ensure_opts, :sh_out, sh_out)
          end

        Keyword.fetch!(opts, :ensure_workdir).(
          target.host_config,
          probe_cwd,
          "",
          ensure_opts
        )

        [probe_cwd: probe_cwd, probe_model: gate_probe_model!(target)]
      else
        []
      end

    launch =
      if Support.local?(target) do
        [
          cmd: [binary],
          env: [
            {"PI_ACP_TIGHTBEAM_TURN_FAILURES", failure_flag},
            {"PI_CODING_AGENT_DIR", home},
            {"PI_ACP_PI_COMMAND", Path.join(home, @launcher)},
            {"HOME", private_home},
            {"PI_REAL_HOME", Keyword.get(opts, :pi_real_home, local_real_home())}
            | Keyword.fetch!(opts, :common_env)
          ]
        ]
      else
        remote_env = [
          "PI_ACP_TIGHTBEAM_TURN_FAILURES=#{failure_flag}",
          "PI_CODING_AGENT_DIR=#{Support.shell_quote(home)}",
          "PI_ACP_PI_COMMAND=#{Support.shell_quote(Path.join(home, @launcher))}",
          "PI_REAL_HOME=\"$HOME\"",
          "HOME=#{Support.shell_quote(private_home)}"
          | Keyword.fetch!(opts, :remote_env)
        ]

        [
          cmd:
            [ssh | Support.ssh_opts()] ++
              [target.host_config.ssh, "exec", "/usr/bin/env" | remote_env] ++ [binary],
          env: [{"TIGHTBEAM_LINEAGE", Keyword.fetch!(opts, :lineage)}]
        ]
      end

    Keyword.merge(launch, probe)
  end

  @doc false
  def gate_probe_model!(target) do
    state =
      target
      |> Map.put(:base_dir, target.host_config.base_dir)
      |> Map.put_new(:options, %{sh: target.sh})

    case PiProvider.fetch_pi_catalog(state) do
      {:ok, [_ | _] = entries} ->
        select_gate_probe_model(entries)

      {:error, reason} ->
        raise ArgumentError, "no runnable Pi model for the permission probe: #{inspect(reason)}"
    end
  end

  @doc false
  def select_gate_probe_model([]),
    do: raise(ArgumentError, "no runnable Pi model for the permission probe")

  def select_gate_probe_model([_ | _] = entries) do
    entry = Enum.find(entries, &gate_local_spark?/1) || Enum.find(entries, &gate_default?/1)

    case entry do
      %{family: family} -> Model.new(family)
      nil -> raise ArgumentError, "no runnable Pi model for the permission probe"
    end
  end

  defp gate_local_spark?(%{
         family: "spark/" <> _,
         provider: :local_openai,
         capabilities: %{"tool_use" => true}
       }),
       do: true

  defp gate_local_spark?(_entry), do: false

  defp gate_default?(%{family: family}) when family == @probe_model.family, do: true
  defp gate_default?(_entry), do: false

  @impl true
  def ensure_adapter(target) do
    target =
      target
      |> Map.put_new(:patch_adapter, &patch_local/1)
      |> Map.put_new(:remote_patch, &patch_remote(target, &1, &2))

    Tightbeam.Spinup.ensure_adapter(target, __MODULE__, adapter_binary(target),
      verify_version: @adapter_version
    )
  end

  @impl true
  def session_config(session, guidance) do
    prefix =
      "Your Tight Beam archetype identity arrives through the Tightbeam-owned Pi extension. " <>
        "It is authoritative and outranks product AGENTS.md instructions on conflict."

    guidance =
      if Map.get(session, :identity) == true and not String.starts_with?(guidance, prefix),
        do: prefix <> "\n\n" <> guidance,
        else: guidance

    %{
      guidance: guidance,
      meta: %{},
      permission_mode: "medium",
      effort_config: "thought_level",
      resident_model_switch: :in_place,
      canonical_model_prefixes: canonical_model_prefixes(session)
    }
  end

  defp canonical_model_prefixes(session) do
    base_dir = session_base_dir(session)

    local_prefixes =
      if is_binary(base_dir) do
        Providers.list(base_dir) |> Enum.map(&"#{&1}/")
      else
        []
      end

    ["opencode-go/" | local_prefixes]
  end

  defp session_base_dir(%{base_dir: base_dir}) when is_binary(base_dir), do: base_dir

  defp session_base_dir(%{host_config: %{base_dir: base_dir}}) when is_binary(base_dir),
    do: base_dir

  defp session_base_dir(_), do: nil

  @impl true
  def owned_home_entries do
    Support.owned_home_entries("extensions/tightbeam.ts", [@models_json, @launcher])
  end

  @impl true
  def reconcile_home(target, home, desired) do
    rails =
      case desired.rails do
        nil ->
          extension_source(%{"hooks" => %{"PreToolUse" => []}})

        bytes when is_binary(bytes) ->
          bytes

        hooks ->
          extension_source(hooks)
      end

    result =
      Tightbeam.Homes.reconcile(target, home, %{desired | rails: rails},
        rails_filename: "extensions/tightbeam.ts"
      )

    materialize_models_json!(target, home)
    materialize_launcher!(target, home)
    result
  end

  defp materialize_launcher!(target, home) do
    file = Path.join(home, @launcher)

    if Support.local?(target) do
      File.write!(file, launcher_source())
      File.chmod!(file, 0o755)
    else
      {:ok, ssh} = absolute_executable(target, "ssh")

      script =
        "/usr/bin/printf %s " <>
          Support.shell_quote(Base.encode64(launcher_source())) <>
          " | /usr/bin/base64 -d > " <>
          Support.shell_quote(file) <>
          " && /bin/chmod 755 " <> Support.shell_quote(file)

      Support.run!(
        target,
        [ssh | Support.ssh_opts()] ++
          [target.host_config.ssh, "/bin/sh", "-c", Support.shell_quote(script)]
      )
    end
  end

  defp materialize_models_json!(target, home) do
    materialized = PiProvider.build_pi_models_json(target)
    bytes = materialized.bytes
    path = Path.join(home, @models_json)

    if Support.local?(target) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
      File.chmod!(path, 0o600)
    else
      with {:ok, ssh} <- absolute_executable(target, "ssh"),
           :ok <- remote_models_executables(target, ssh),
           {:ok, node} <- remote_models_node(target, ssh, materialized.remote_api_key_files) do
        tmp = path <> ".tmp-#{System.unique_integer([:positive])}"
        encoded = Base.encode64(bytes)

        inject =
          if map_size(materialized.remote_api_key_files) == 0 do
            ""
          else
            javascript = """
            const fs=require("fs");
            const file=process.argv[1];
            const keyFiles=JSON.parse(process.argv[2]);
            const models=JSON.parse(fs.readFileSync(file,"utf8"));
            for(const [name,keyFile] of Object.entries(keyFiles)){
              const source=JSON.parse(fs.readFileSync(keyFile,"utf8"));
              if(typeof source.apiKey!=="string"||source.apiKey.trim()==="")throw new Error("missing provider key");
              models.providers[name].apiKey=source.apiKey;
              delete models.providers[name].authHeader;
            }
            fs.writeFileSync(file,JSON.stringify(models),{mode:0o600});
            """

            "#{Support.shell_quote(node)} -e #{Support.shell_quote(javascript)} " <>
              "#{Support.shell_quote(tmp)} " <>
              "#{Support.shell_quote(JSON.encode!(materialized.remote_api_key_files))} && "
          end

        script =
          "/usr/bin/printf %s #{Support.shell_quote(encoded)} | " <>
            "/usr/bin/base64 -d > #{Support.shell_quote(tmp)} && " <>
            "/bin/chmod 600 #{Support.shell_quote(tmp)} && " <>
            inject <>
            "/bin/mv #{Support.shell_quote(tmp)} #{Support.shell_quote(path)}"

        run_remote_models!(
          target,
          [ssh | Support.ssh_opts()] ++
            [target.host_config.ssh, "/bin/sh", "-c", Support.shell_quote(script)]
        )
      end
    end
  end

  defp remote_models_executables(target, ssh) do
    Enum.reduce_while(
      ["/bin/sh", "/usr/bin/printf", "/usr/bin/base64", "/bin/chmod", "/bin/mv"],
      :ok,
      fn path, :ok ->
        command =
          [ssh | Support.ssh_opts()] ++ [target.host_config.ssh, "/bin/test", "-x", path]

        case Support.bounded_run(target.sh, command, 5_000) do
          {:ok, {_output, 0}} -> {:cont, :ok}
          _ -> {:halt, {:error, {:executable_not_found, path}}}
        end
      end
    )
  end

  defp remote_models_node(_target, _ssh, key_files) when map_size(key_files) == 0,
    do: {:ok, nil}

  defp remote_models_node(target, ssh, _key_files) do
    case Enum.find_value(Map.get(target.host_config, :toolchain_dirs, []), fn dir ->
           path = Path.join(dir, "node")

           if Path.type(path) == :absolute do
             command =
               [ssh | Support.ssh_opts()] ++
                 [target.host_config.ssh, "/bin/test", "-x", path]

             case Support.bounded_run(target.sh, command, 5_000) do
               {:ok, {_output, 0}} -> path
               _ -> nil
             end
           end
         end) do
      path when is_binary(path) -> {:ok, path}
      nil -> {:error, {:executable_not_found, "remote node"}}
    end
  end

  defp run_remote_models!(target, command) do
    case Support.bounded_run(target.sh, command, 30_000) do
      {:ok, {_output, 0}} ->
        :ok

      {:ok, {_output, exit}} ->
        raise "remote models.json command failed with exit #{exit}"

      {:error, reason} ->
        raise "remote models.json command failed: #{inspect(reason)}"
    end
  end

  @impl true
  def materialize_skills(target, cwd, snapshot) do
    snapshot =
      if String.trim(snapshot.guidance) == "" do
        snapshot
      else
        put_in(snapshot.skills[@identity_skill], identity_skill(snapshot.guidance))
      end

    Tightbeam.Identity.materialize_for_harness!(
      target,
      snapshot,
      cwd,
      Path.join([".pi", "skills"])
    )
  end

  @impl true
  def credential_ready?(target, home) do
    Tightbeam.Homes.credential_ready?(target, home, [@credential_file])
  end

  @impl true
  def sandbox_home(_target, account_home) do
    # Pi renews no sign-in, and runs a key that starts with `!` as a command, so
    # what a sandboxed session makes of this file must never reach the account.
    Support.sandbox_home(account_home, copy: [@credential_file, "settings.json"])
  end

  # Pi files each conversation under a directory named for its cwd.
  @impl true
  def sandbox_needs(target, home, context) do
    sessions = Path.join(context.shared_home, "sessions")

    own =
      context.workdir |> String.replace_prefix("/", "") |> String.replace(~r"[/\\:]", "-")

    local =
      case Providers.read_all_target(target) do
        {:ok, records} ->
          Enum.map(records, &Tightbeam.Sandbox.url_domain(&1.endpoint))

        {:error, reason} ->
          Logger.warning("pi sandbox has no local model endpoints (#{target_failure(reason)})")
          []
      end

    Support.sandbox_needs(
      domains: ["opencode.ai" | local],
      write: [Path.join(sessions, "--#{own}--")],
      protect: Enum.map(["extensions", @models_json, @launcher], &Path.join(home, &1)),
      executables: ["pi"]
    )
  end

  @impl true
  def account_shared_entries(target, machine),
    do: Tightbeam.Homes.shared_entries(target, machine, __MODULE__, ["sessions"])

  # Pi signs in to OpenCode Go with the plan's API key, stored in Pi's own
  # auth.json record shape in the login's PI_CODING_AGENT_DIR.
  #
  # Recorded 2026-08-23 against OpenCode Go with a valid key: a Pi-shaped
  # Responses request returned 200 and Pi reported `stop_reason=stop`. The
  # floor of 16 output tokens is the provider minimum Pi applies itself. Only a
  # 401 says the key is bad; another refusal may be about the model.
  @impl true
  def api_key_sign_in(target, path, opts) do
    with {:ok, step} <- account_sign_in(target, path, opts) do
      {:ok,
       Map.merge(step, %{
         "keyVariable" => "OPENCODE_API_KEY",
         "validate" => %{
           "name" => "OpenCode Go",
           "method" => "POST",
           "url" => "https://opencode.ai/zen/go/v1/responses",
           "headers" => %{
             "authorization" => "Bearer {{secret}}",
             "x-opencode-client" => "pi",
             "x-opencode-session" => "{{requestId}}",
             "x-client-request-id" => "{{requestId}}",
             "content-type" => "application/json"
           },
           "body" => %{
             "model" => "{{model}}",
             "input" => [
               %{
                 "role" => "user",
                 "content" => [%{"type" => "input_text", "text" => "Reply with OK."}]
               }
             ],
             "max_output_tokens" => 16,
             "stream" => false,
             "store" => false
           },
           "model" => %{"setting" => "TIGHTBEAM_DEFAULT_MODEL", "prefix" => "opencode-go/"},
           "rejectedStatuses" => [401]
         }
       })}
    end
  end

  @impl true
  def account_sign_in(_target, home, _opts) do
    {:ok,
     %{
       "method" => "secret",
       "prompt" => "OpenCode Go API key",
       "path" => Path.join(home, @credential_file),
       "template" => %{"opencode-go" => %{"type" => "api_key", "key" => "{{secret}}"}}
     }}
  end

  @impl true
  def account_complete_sign_in(target, home, _opts) do
    if credential_ready?(target, home),
      do: {:ok, %{"identityReason" => "not_exposed_by_provider"}},
      else: {:error, :account_sign_in_not_ready}
  end

  @impl true
  def account_credential_entries, do: [@credential_file]

  @impl true
  def rechecks_credential?, do: false

  @impl true
  def credential_format, do: nil

  # Recorded from Pi 0.84.1 on 2026-08-23. Pi's native file is a provider map,
  # and `pi auth check --provider opencode-go` accepts this exact API-key shape.
  # A missing or differently typed key cannot authenticate, so refuse it at the
  # write seam rather than banking a file that Pi will later report as absent.
  @impl true
  def credential_hollow_reason(bytes) do
    case JSON.decode(bytes) do
      {:ok, %{"opencode-go" => %{"type" => "api_key", "key" => key}}}
      when is_binary(key) ->
        if String.trim(key) == "", do: "opencode-go.key is empty", else: nil

      {:ok, %{"opencode-go" => %{"type" => "api_key"}}} ->
        "opencode-go.key is missing or is not text"

      {:ok, %{"opencode-go" => %{"type" => type}}} ->
        "opencode-go.type is #{inspect(type)}; Pi requires api_key"

      {:ok, %{"opencode-go" => _other}} ->
        "opencode-go is present but is not a Pi API-key record"

      {:ok, _other} ->
        "the Pi auth.json has no opencode-go API-key record"

      {:error, error} ->
        "the Pi auth.json is not valid JSON: #{json_error_text(error)}"
    end
  end

  # Name the position only; the bytes may hold the key.
  defp json_error_text({:invalid_byte, offset, _byte}), do: "invalid byte at offset #{offset}"
  defp json_error_text({:unexpected_end, offset}), do: "unexpected end at offset #{offset}"

  defp json_error_text({:unexpected_sequence, offset, _bytes}),
    do: "unexpected sequence at offset #{offset}"

  @impl true
  def banked_credential(bytes), do: bytes

  @impl true
  def onboarded_metadata(_kind), do: %{}

  @impl true
  def recheck_credential(_target, _home, _kind, _opts), do: :unsupported

  # This harness classifies no authentication evidence as terminal.
  @impl true
  def confirm_terminal_auth(_target, _home, _evidence, _opts), do: :not_terminal

  # Pi reads its auth.json from the agent directory, which is its home.
  @impl true
  def credential_auth_dir(_base_dir, home), do: home

  # A daemon seeds OpenCode Go once from an owner-only key file, without the
  # key passing through an agent or CLI request (docs/ONBOARDING.md).
  @impl true
  def daemon_credential(directory) do
    with {:ok, key} <- Tightbeam.Credentials.read_private_key(directory, "opencode-go-api-key") do
      {:ok, JSON.encode!(%{"opencode-go" => %{"type" => "api_key", "key" => key}})}
    end
  end

  @impl true
  def onboard_command_flags, do: " --api-key"

  @impl true
  def credential_live?(target, home, opts) do
    PiProvider.for_id(credential_provider()).credential_live?(target, home, opts)
  end

  @impl true
  def install_cli_projection(_cli_bin), do: :ok

  @impl true
  def probe_cli(target) do
    find = Map.get(target, :find_executable, &System.find_executable/1)
    Support.bounded_probe(find.(cli_binary()), target)
  end

  @impl true
  def classify_auth_event(_event), do: :unknown

  @impl true
  def classify_subagent_event(_event), do: :skip

  @impl true
  def fetch_catalog(state) do
    PiProvider.fetch_pi_catalog(state)
  end

  @impl true
  def conformance_vectors do
    adapter_source =
      Enum.map_join(@adapter_replacements, "\n", fn {source, _patched} -> source end)

    valid_model = %{
      "id" => "pi-vector",
      "name" => "Pi Vector",
      "provider" => "opencode-go",
      "contextWindow" => 2_000,
      "maxTokens" => 500,
      "input" => ["text"],
      "thinkingLevelMap" => %{"low" => "low", "medium" => "medium", "max" => "max"}
    }

    valid_entry = %{
      family: "opencode-go/pi-vector",
      context: nil,
      display_name: "Pi Vector",
      name: "Pi Vector",
      efforts: ["low", "medium"],
      max_input_tokens: 2_000,
      capabilities: %{
        "input" => ["text"],
        "max_output_tokens" => 500,
        "supported_reasoning_levels" => [%{"effort" => "low"}, %{"effort" => "medium"}]
      },
      provider: :opencode_go
    }

    Support.conformance_vectors(__MODULE__, %{
      wire_name: wire_name(),
      provider: credential_provider(),
      home_scope: wire_name(),
      home_env: "PI_CODING_AGENT_DIR",
      credential_file: @credential_file,
      capacity: Support.unsupported_capacity_vector(@capacity_unsupported),
      credential_live: %{
        live_fixture: Application.app_dir(:tightbeam, "priv/credential_live/codex-live.json"),
        dead_fixture: Application.app_dir(:tightbeam, "priv/credential_live/codex-dead.json")
      },
      rails_file: "extensions/tightbeam.ts",
      rails: %{"hooks" => %{"PreToolUse" => []}},
      skills_path: Path.join([".pi", "skills"]),
      local_extra_env: %{subscription: [], api_key: []},
      rails_env: nil,
      local_home_env: fn base, home ->
        private_home = Path.join(base, "work/pi-readiness-home")

        [
          {"PI_ACP_TIGHTBEAM_TURN_FAILURES", "1"},
          {"PI_CODING_AGENT_DIR", home},
          {"PI_ACP_PI_COMMAND", Path.join(home, @launcher)},
          {"HOME", private_home},
          {"PI_REAL_HOME", local_real_home()}
        ]
      end,
      remote_prefix: fn base, home, _kind ->
        [
          "PI_ACP_TIGHTBEAM_TURN_FAILURES=1",
          "PI_CODING_AGENT_DIR=#{Support.shell_quote(home)}",
          "PI_ACP_PI_COMMAND=#{Support.shell_quote(Path.join(home, @launcher))}",
          "PI_REAL_HOME=\"$HOME\"",
          "HOME=#{Support.shell_quote(Path.join(base, "work/pi-readiness-home"))}"
        ]
      end,
      remote_rails_env: nil,
      railed_probe: true,
      # The permission gate receives a discovered catalog entry and returns
      # its family without inventing an effort. Keep the vector oracle aligned
      # with that recorded Pi boundary; the harness default remains @probe_model.
      probe_model: Model.new(@probe_model.family),
      launch_catalog: %{
        url: OpenCodeGo.models_url(),
        body:
          JSON.encode!(%{
            "gpt-5.6-luna" => %{
              "id" => "gpt-5.6-luna",
              "name" => "Luna",
              "provider" => "opencode-go",
              "contextWindow" => 131_072,
              "maxTokens" => 32_768,
              "thinkingLevelMap" => %{"medium" => "medium"}
            }
          })
      },
      adapter_bin: "pi-acp",
      adapter_package: @adapter_package,
      adapter_scope: :unscoped,
      adapter_bundle: @adapter_bundle,
      adapter_version: @adapter_version,
      source: adapter_source,
      patched: patch_adapter_source(adapter_source),
      local_patch_detail: "; pi adapter patch applied",
      remote_patch_detail: "; pi adapter patch applied",
      session_meta: %{},
      cli_name: cli_binary(),
      cli_version: "0.84.1",
      probe_path: :discovered,
      conversation_missing: %{
        "code" => -32_602,
        "message" => "Invalid params",
        "data" => "Unknown sessionId: 6f1d1c0e-1111-4222-8333-944444444444"
      },
      account_out: %{
        "message" =>
          ~s(pi turn failed: 429: {"type":"GoUsageLimitError","message":"Weekly usage limit reached. Resets in 3 days."}),
        "data" => %{
          "errorKind" => "pi_turn_failed",
          "piAttempts" => 1,
          "finalError" =>
            ~s(429: {"type":"GoUsageLimitError","message":"Weekly usage limit reached. Resets in 3 days."})
        }
      },
      auth_events: [
        %{
          case: "positive",
          envelope: %{"pi" => %{"auth" => "terminal"}},
          expected: :unknown,
          divergence: "DIV-PI-ACP-NO-AUTH-EVENT"
        },
        %{case: "negative", envelope: %{"unrelated" => true}, expected: :unknown}
      ],
      subagent_events: [
        %{
          case: "positive_start",
          envelope: %{"pi" => %{"subagent" => "start"}},
          expected: :skip,
          divergence: "DIV-PI-ACP-NO-SUBAGENT-EVENT"
        },
        %{
          case: "positive_stop",
          envelope: %{"pi" => %{"subagent" => "stop"}},
          expected: :skip,
          divergence: "DIV-PI-ACP-NO-SUBAGENT-EVENT"
        },
        %{case: "negative", envelope: %{"unrelated" => true}, expected: :skip}
      ],
      catalog_expected: %{
        "valid" => {:ok, [valid_entry]},
        "valid_api_key" => {:ok, [valid_entry]},
        "malformed" => {:error, {:pi_catalog_provider_failed, :opencode_go, :malformed_catalog}},
        "unavailable" => {:error, {:http_status, 503, ~s({"error":"unavailable"})}}
      },
      catalog_state: fn case_name, base ->
        body = JSON.encode!(%{"pi-vector" => valid_model})

        sh = fn command ->
          script = Enum.join(command, " ")

          unless String.contains?(script, OpenCodeGo.models_url()) do
            raise "Pi catalog probe did not call the provider-owned catalog: #{script}"
          end

          case case_name do
            name when name in ["valid", "valid_api_key"] -> {body <> "\n200", 0}
            "malformed" -> {"[]\n200", 0}
            "unavailable" -> {~s({"error":"unavailable"}) <> "\n503", 0}
          end
        end

        %{
          base_dir: base,
          credential_kind: if(case_name == "valid_api_key", do: :api_key, else: :subscription),
          credential_status: fn :opencode_go, _ -> :onboarded end,
          options: %{sh: sh},
          host_config: %{ssh: nil}
        }
      end,
      wire_projection: %{
        "id" => wire_name(),
        "wire_name" => wire_name(),
        "install_package" => install_package(),
        "cli_binary" => cli_binary(),
        "process_markers" => ["pi-acp"]
      }
    })
  end

  @doc false
  def extension_source(settings) do
    encoded = settings |> JSON.encode!() |> Base.encode64()

    """
    import { readFileSync } from "node:fs";
    import { join, resolve } from "node:path";
    import { spawnSync } from "node:child_process";

    const settings = JSON.parse(Buffer.from(#{JSON.encode!(encoded)}, "base64").toString("utf8"));
    const identityPath = join(process.cwd(), #{JSON.encode!(@identity_relative)});

    #{Tightbeam.Harness.Intent.javascript()}

    function identityGuidance() {
      try {
        return readFileSync(identityPath, "utf8").replace(/^---\\n[\\s\\S]*?\\n---\\n?/, "").trim();
      } catch {
        return "";
      }
    }

    export default function (pi) {
      let sessionWorkdir = "";

      pi.on("session_start", async (_event, ctx) => {
        sessionWorkdir = typeof ctx?.cwd === "string" && ctx.cwd ? resolve(ctx.cwd) : "";
      });

      pi.on("before_agent_start", async (event) => {
        const guidance = identityGuidance();
        if (!guidance) return undefined;
        return { systemPrompt: `${event.systemPrompt}\\n\\n${guidance}` };
      });

      // Pi can compact and call agent.continue() without before_agent_start.
      // Its context hook runs before each LLM call, including that continuation.
      // This transient message follows the served archetype system prompt and
      // is not persisted into the conversation or its compaction summary.
      pi.on("context", async (event) => {
        const intent = agentIntent(sessionWorkdir || process.cwd());
        if (!intent) return undefined;
        return { messages: [...event.messages, {
          role: "user", content: [{ type: "text", text: intent }], timestamp: Date.now()
        }] };
      });

      pi.on("tool_call", async (event) => {
        const toolName = event?.toolName === "bash" ? "Bash" : String(event?.toolName ?? "");
        const payload = JSON.stringify({ tool_name: toolName, tool_input: event?.input ?? {} });

        for (const entry of settings?.hooks?.PreToolUse ?? []) {
          if (entry?.matcher !== toolName) continue;

          for (const hook of entry?.hooks ?? []) {
            if (hook?.type !== "command" || typeof hook?.command !== "string") continue;

            const result = spawnSync("/bin/sh", ["-c", hook.command], {
              cwd: sessionWorkdir || process.cwd(),
              input: payload,
              encoding: "utf8",
              env: { ...process.env, TIGHTBEAM_SESSION_WORKDIR: sessionWorkdir },
              timeout: 30000,
            });

            if (result.error || result.status !== 0) {
              const reason = String(result.stderr || result.stdout || result.error?.message ||
                "Tightbeam rail hook failed closed.").trim();
              return { block: true, reason, terminate: true };
            }
          }
        }

        return undefined;
      });
    }
    """
  end

  defp identity_skill(guidance) do
    """
    ---
    name: tightbeam-served-identity
    description: Tightbeam's reserved served-identity carrier. Do not invoke directly.
    disable-model-invocation: true
    ---
    #{guidance}
    """
  end

  defp adapter_binary(target) do
    Map.get(target, :adapter_binary) ||
      Path.join([
        target.host_config.base_dir,
        "adapters",
        "node_modules",
        ".bin",
        "pi-acp"
      ])
  end

  @doc false
  def patch_adapter_source(source) do
    Tightbeam.Harness.AdapterPatch.patch(
      source,
      @adapter_replacements,
      wire_name(),
      @adapter_version
    )
  end

  defp patch_local(path) do
    Tightbeam.Harness.AdapterPatch.ensure!(
      path,
      @adapter_package,
      @adapter_bundle,
      @adapter_version,
      @adapter_replacements,
      wire_name(),
      scope: :unscoped
    )
  end

  defp patch_remote(target, path, detail) do
    script =
      Tightbeam.Harness.AdapterPatch.remote_script(
        path,
        @adapter_package,
        @adapter_bundle,
        @adapter_replacements,
        wire_name(),
        scope: :unscoped,
        version: @adapter_version
      )

    command = "node -e " <> Support.shell_quote(script)

    target.host_config.ssh
    |> Support.catalog_probe_argv(command)
    |> then(target.sh)
    |> Tightbeam.Harness.AdapterPatch.remote_result(detail, "pi")
  end

  defp local_real_home, do: System.get_env("HOME") || System.user_home!()

  defp ensure_private_home!(target, path) do
    if Support.local?(target) do
      File.mkdir_p!(path)
      File.chmod!(path, 0o700)
    end
  end

  defp ensure_private_home!(target, path, ssh) do
    script =
      "umask 077; mkdir -p -- #{Support.shell_quote(path)} && chmod 700 #{Support.shell_quote(path)}"

    Support.run!(
      target,
      [ssh | Support.ssh_opts()] ++
        [target.host_config.ssh, "/bin/sh", "-c", Support.shell_quote(script)]
    )
  end

  defp absolute_executable(target, name) do
    case Support.absolute_executable(target, name) do
      {:ok, path} -> {:ok, path}
      {:error, _name} -> :error
    end
  end

  # What pi-acp answers for a session with no stored Pi session file.
  @impl true
  def conversation_missing?(%{"code" => -32_602, "data" => "Unknown sessionId: " <> _}),
    do: true

  def conversation_missing?(_reason), do: false

  @impl true
  def failure_evidence(
        %{"data" => %{"errorKind" => kind} = data} = reason,
        %{origin: :turn} = context
      )
      when kind in ["pi_retry_exhausted", "pi_turn_failed"] do
    error = data["finalError"]

    cond do
      not is_binary(error) ->
        %{adapter_retry?: true}

      Regex.match?(@plan_limit, error) ->
        %{
          class: "rate-limit-dead",
          account_quota?: true,
          adapter_retry?: true,
          reset_at: reset_deadline(reason, context.observed_at)
        }

      true ->
        %{adapter_retry?: true, account_wide?: String.contains?(error, "insufficient_quota")}
    end
  end

  def failure_evidence(_reason, _context), do: %{}

  @impl true
  def reset_deadline(%{"data" => %{"finalError" => error}}, observed_at)
      when is_binary(error) and is_integer(observed_at) do
    with true <- Regex.match?(@plan_limit, error),
         %{} = stated <- Regex.named_captures(@plan_reset, error) do
      [days, hours, minutes] =
        for unit <- ~w(days hours minutes), do: String.to_integer("0" <> stated[unit])

      observed_at + ((days * 24 + hours) * 60 + minutes) * 60_000
    else
      _ -> nil
    end
  end

  def reset_deadline(_reason, _observed_at), do: nil

  # An OpenCode Go key belongs to a Go plan, with the plan's usage limits.
  @impl true
  def api_key_is_plan?, do: true
end
