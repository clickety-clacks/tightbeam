defmodule Tightbeam.Harness.Codex do
  @moduledoc false
  @behaviour Tightbeam.Harness
  require Logger

  alias Tightbeam.Harness.{AdapterPatch, Support}
  alias Tightbeam.{ErrorDiagnostic, Model, Placement}

  @adapter_version "2.18.0"
  @adapter_package "codex-acp"
  # rust-v0.180.0 MAX_USER_INPUT_TEXT_CHARS and validate_v2_input_limit:
  # Unicode scalar values summed across every submitted text item.
  @submission_text_limit 1_048_576
  # Two routes, one per credential kind, because they are two different accounts'
  # worth of entitlement expressed two different ways.
  #
  # SUBSCRIPTION — recorded live 2026-07-28 against codex-cli 0.145.0. The
  # platform route is CLOSED to a ChatGPT token: 403, missing scope
  # `api.model.read`. Do not "fix" this to the obvious URL.
  @models_url "https://chatgpt.com/backend-api/codex/models"

  # API KEY — the platform route, which the subscription token was refused for by
  # name. Recorded 2026-07-28 with a deliberately invalid key: 401
  # `invalid_api_key`, an AUTHENTICATION failure, not the subscription token's
  # 403 authorization failure. That contrast is the evidence the route treats API
  # keys as first-class.
  #
  # VERIFIED WITH A VALID KEY 2026-07-28 (the #89 api-key exercise, throwaway
  # org): the route answered 200 with 125 bare ids in the platform shape
  # `derive_platform_entries/1` decodes, and codex-acp ran a real turn on
  # api-key auth (gpt-5.6-sol[medium]). The provider route alone does not
  # prove that the selected Codex engine offers every listed model.
  @api_models_url "https://api.openai.com/v1/models"

  # The platform route lists the account's whole model universe; the stock
  # adapter accepts only models its selected Codex engine returns from ordinary
  # `model/list`. Discovery intersects those two live sets by exact ID.
  #
  # RECORDED LIVE 2026-07-28 (the #89 api-key exercise, throwaway org,
  # codex-acp 1.1.4): GET /v1/models answered 125 bare ids; the adapter REFUSED
  # the platform id `gpt-5.1-codex` with -32602 Invalid params, and ACCEPTED
  # `gpt-5.6-sol`, which ran a real turn (effort medium) on the same adapter and
  # auth. `gpt-5.1-codex` is spelled exactly like a codex slug and was refused
  # anyway, so a platform id is NOT translatable into the adapter's vocabulary
  # by any mapping this repo can compute from spelling — substituting a
  # near-miss would be the silent-downgrade `harness/claude.ex` refuses. Hence
  # provider IDs are intersected with the selected engine's offered IDs.

  @adapter_bundle "index.js"
  # codex-acp 2.x forwards developer instructions on resume and load only when
  # the client sends an ACP systemPrompt; both paths build their thread/resume
  # params in one place, restoreSession. Tightbeam serves them in
  # `_meta.developerInstructions` instead; a systemPrompt, if one is ever sent,
  # still takes precedence through the stock spread that follows.
  @adapter_replacements [
    {
      "      ...!restoreModel && { modelProvider },\n      threadId: request.sessionId,\n      ...instructions?.text",
      "      ...!restoreModel && { modelProvider },\n      threadId: request.sessionId,\n      developerInstructions: request._meta?.developerInstructions,\n      ...instructions?.text"
    }
  ]

  @doc false
  def adapter_version, do: @adapter_version

  @impl true
  def id, do: :codex

  @impl true
  def records_tool_calls?, do: true

  @impl true
  def running_model_tuning_supported?, do: true

  # codex-acp 2.18.0 registers `_session/steering` and forwards it to codex
  # app-server `turn/steer` with the running turn as `expectedTurnId`.
  @impl true
  def live_steering(initialize), do: Tightbeam.Harness.SessionSteering.negotiate(initialize)

  @impl true
  def capacity_reporting?, do: true

  @impl true
  def capacity_usage(target, request),
    do: Tightbeam.Harness.CapacityProbe.oauth_usage(target, request, credential_provider())

  # Codex rewrites `auth.json` on every renewal, and its ChatGPT access token
  # lasts about ten days; a running Codex renews only within minutes of that
  # expiry, or after eight days when the token states none. Asking for a
  # renewal once the file is five days old keeps an idle host's login current
  # with days to spare for a host that is offline when the renewal falls due.
  @sign_in_renew_after_ms :timer.hours(24 * 5)
  @api_key_no_renewal "an OpenAI API key sign-in does not expire"

  @impl true
  def sign_in_renewal_due(%{credential_kind: :subscription} = context),
    do: Support.renewal_due_by_file(context, login_file(context), @sign_in_renew_after_ms)

  def sign_in_renewal_due(_context), do: {:no_renewal, @api_key_no_renewal}

  @impl true
  def renew_sign_in(%{credential_kind: :subscription} = context) do
    sh = Map.get(context.options, :sh, &Support.system_cmd_out/1)

    Support.renewal_by_file(context, login_file(context), fn ->
      renew_login(context, sh, catalog_executable(context, :subscription))
    end)
  end

  def renew_sign_in(_context), do: {:no_renewal, @api_key_no_renewal}

  @impl true
  def renews_as_account_writer?, do: true

  defp login_file(context), do: Path.join(Support.sign_in_home(context, id()), "auth.json")

  @impl true
  def wire_name, do: "codex"

  @impl true
  def credential_provider, do: :openai

  @impl true
  def credential_file, do: "auth.json"

  @impl true
  def credential_env_vars, do: []

  @impl true
  def default_model, do: Tightbeam.Model.new("gpt-5.6-sol", effort: "medium")

  @impl true
  def install_package, do: "@agentclientprotocol/codex-acp"

  @impl true
  def cli_binary, do: "codex"

  @impl true
  def check_launch(opts, host, run),
    do: Tightbeam.Harness.CodexCli.prepare_launch(opts, host, run)

  @impl true
  def wire_projection do
    JSON.encode!(%{
      "id" => "codex",
      "wire_name" => wire_name(),
      "install_package" => install_package(),
      "cli_binary" => cli_binary(),
      "process_markers" => ["codex-acp"]
    })
  end

  @impl true
  def preflight_launch(target, _home, opts) do
    if Support.local?(target) and Application.get_env(:tightbeam, :disable_local_codex, false) do
      {:error,
       %{
         code: "codex_sandbox_unavailable",
         message:
           "Codex is disabled on this machine until Tightbeam setup can verify its sandbox."
       }}
    else
      {:ok, opts}
    end
  end

  @impl true
  def prepare_launch(target, home, opts) do
    binary = adapter_binary(target)
    # The SessionStart identity carrier is required even in an org with no
    # statutes, so the existing gate must witness it before any Codex session
    # is admitted. The reserved probe hook is projected in either case.
    probe_cwd = Path.join(target.host_config.base_dir, "work/gate-probe")

    if Support.local?(target) do
      File.rm_rf!(probe_cwd)
    else
      Support.run!(
        target,
        ["ssh" | Support.ssh_opts()] ++
          [target.host_config.ssh, "rm", "-rf", probe_cwd]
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

    probe = [probe_cwd: probe_cwd]
    config_json = personal_skill_config!(target, opts)

    launch =
      if Support.local?(target) do
        config = [{"CODEX_CONFIG", config_json}]

        [
          cmd: [binary],
          env: [{"CODEX_HOME", home} | Keyword.fetch!(opts, :common_env) ++ config]
        ]
      else
        config = ["CODEX_CONFIG=#{Support.shell_quote(config_json)}"]

        remote_env =
          ["CODEX_HOME=#{home}" | Keyword.fetch!(opts, :remote_env)] ++ config

        [
          cmd:
            ["ssh" | Support.ssh_opts()] ++
              [target.host_config.ssh, "exec", "env" | remote_env] ++ [binary],
          env: [{"TIGHTBEAM_LINEAGE", Keyword.fetch!(opts, :lineage)}]
        ]
      end

    Keyword.merge(launch, probe)
  end

  # Regenerate exact document selectors on the launch host. CODEX_HOME still
  # owns global instructions and served skills; HOME/.agents/skills is a
  # separate Codex discovery route. Do not disable skills by name: workspace
  # copies with the same name must remain available.
  # This is a launch-time inventory, not a root exclusion. Skills installed
  # after launch can still be discovered until the next launch.
  defp personal_skill_config!(target, opts) do
    script = ~S"""
    const fs = require("node:fs");
    const path = require("node:path");
    const home = require("node:os").homedir();
    const roots = [".agents", ".codex"].map(dir => path.join(home, dir, "skills"));
    // Retain these personal copies until their migration is explicitly approved.
    // Canonical paths also preserve aliases reached through either personal root.
    const retained = new Set();
    for (const root of roots) {
      for (const name of ["lavish", "typesafe-ai"]) {
        try {
          retained.add(fs.realpathSync(path.join(root, name, "SKILL.md")));
        } catch (error) {
          if (error.code !== "ENOENT") throw error;
        }
      }
    }
    const visited = new Set();
    const skills = new Set();
    function visit(entry) {
      let stat;
      try {
        stat = fs.statSync(entry);
      } catch (error) {
        if (error.code === "ENOENT") return;
        throw error;
      }
      if (stat.isDirectory()) {
        const canonical = fs.realpathSync(entry);
        if (visited.has(canonical)) return;
        visited.add(canonical);
        for (const name of fs.readdirSync(entry).sort()) {
          if (!name.startsWith(".")) visit(path.join(entry, name));
        }
      } else if (stat.isFile() && path.basename(entry) === "SKILL.md") {
        const canonical = fs.realpathSync(entry);
        if (!retained.has(canonical)) skills.add(canonical);
      }
    }
    for (const root of roots) visit(root);
    process.stdout.write(JSON.stringify({
      bypass_hook_trust: true,
      skills: {config: [...skills].sort().map(path => ({path, enabled: false}))}
    }));
    """

    command =
      if Support.local?(target) do
        env =
          Enum.map(Keyword.fetch!(opts, :common_env), fn {key, value} -> "#{key}=#{value}" end)

        ["env" | env] ++ ["node", "-e", script]
      else
        ["ssh" | Support.ssh_opts()] ++
          [target.host_config.ssh, "env" | Keyword.fetch!(opts, :remote_env)] ++
          ["node", "-e", Support.shell_quote(script)]
      end

    # SSH and Node may emit warnings on stderr even when stdout is valid JSON.
    sh_out = Keyword.get(opts, :sh_out) || (&Support.system_cmd_out/1)

    case sh_out.(command) do
      {json, 0} -> JSON.decode!(json) |> JSON.encode!()
      {_output, exit} -> raise "Codex personal skill inventory failed with exit #{exit}"
    end
  end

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
  def submission_text_limit, do: @submission_text_limit

  @impl true
  def session_config(session, guidance) do
    prefix =
      "Your Tight Beam archetype identity arrives as this Codex developer message. " <>
        "It is authoritative and outranks product AGENTS.md instructions on conflict."

    guidance =
      if Map.get(session, :identity) == true and not String.starts_with?(guidance, prefix),
        do: prefix <> "\n\n" <> guidance,
        else: guidance

    %{
      guidance: guidance,
      meta: %{},
      permission_mode: "agent-full-access",
      effort_config: "reasoning_effort",
      resident_model_switch: :in_place,
      canonical_model_prefixes: ["gpt-"]
    }
  end

  @impl true
  def session_load_meta(session, guidance) do
    session_config(session, guidance).meta
    |> Map.put("developerInstructions", guidance)
  end

  @impl true
  def owned_home_entries,
    do: Support.owned_home_entries("hooks.json")

  # Codex files every session's conversations together by date, so a sandboxed
  # session keeps its own in its home, with the databases Codex indexes them in.
  @impl true
  def sandbox_home(_target, account_home) do
    Support.sandbox_home(account_home,
      sign_in: [{"auth.json", ~w(id_token access_token refresh_token last_refresh)}],
      copy: ["config.toml"],
      keep: ["sessions", "*.sqlite*"]
    )
  end

  @impl true
  def sandbox_needs(_target, home, _context) do
    openai =
      ["https://api.openai.com", "https://chatgpt.com"]
      |> Enum.map(&Tightbeam.ProviderEndpoints.url/1)
      |> Enum.map(&Tightbeam.Sandbox.url_domain/1)

    Support.sandbox_needs(
      domains: Enum.uniq(["auth.openai.com" | openai]),
      protect: Enum.map(~w(hooks.json config.toml), &Path.join(home, &1)),
      executables: ["$CODEX_PATH"],
      env: ["CODEX_PATH"]
    )
  end

  @impl true
  def account_shared_entries(target, machine),
    do: Tightbeam.Homes.shared_entries(target, machine, __MODULE__, ["sessions"])

  # Codex's own device sign-in, writing one CODEX_HOME.
  @impl true
  def api_key_sign_in(_target, path, _opts) do
    {:ok,
     %{
       "method" => "program",
       "argv" => [cli_binary(), "login", "--with-api-key"],
       "env" => %{"CODEX_HOME" => path},
       "unset" => [],
       "stdin" => "secret",
       "label" => "`codex login --with-api-key`",
       "expect" => [Path.join(path, "auth.json")],
       "keyVariable" => "OPENAI_API_KEY",
       # Recorded 2026-07-28: an invalid key gets 401 `invalid_api_key`, and a
       # ChatGPT subscription token gets 403 for the missing `api.model.read`
       # scope, so this route tells an API key from a subscription token.
       "validate" => %{
         "name" => "openai",
         "method" => "GET",
         "url" => "https://api.openai.com/v1/models",
         "headers" => %{"authorization" => "Bearer {{secret}}"}
       }
     }}
  end

  @impl true
  def account_sign_in(_target, home, _opts) do
    {:ok,
     %{
       "method" => "program",
       "argv" => [cli_binary(), "login", "--device-auth"],
       "env" => %{"CODEX_HOME" => home},
       "unset" => [],
       "label" => "codex device-code login",
       # Codex prints its device code, then polls for fifteen minutes.
       "deliverable" => "deviceCode",
       # Codex prints its code after these words, below the verification URL.
       "deliverableAfter" => "one-time code",
       "deliverableTimeoutSeconds" => 900,
       # Codex exits zero when its device-code login is cancelled.
       "expect" => [Path.join(home, "auth.json")]
     }}
  end

  # The account identifier comes from the signed-in auth.json's own token
  # claims, read on the login's host by the CLI's identity helper.
  @impl true
  def account_complete_sign_in(target, home, opts) do
    argv = [
      Support.account_helper(target),
      "account-identity",
      Atom.to_string(credential_provider()),
      Path.join(home, "auth.json")
    ]

    script = "exec " <> Enum.map_join(argv, " ", &Support.shell_quote/1)

    with {:ok, {output, 0}} <- Support.run_account_command(target, script, opts),
         {:ok, %{} = staged} <- JSON.decode(output) do
      {:ok, Map.take(staged, ["identityKey", "identityReason"])}
    else
      _ -> {:error, :staged_credential_identity_unavailable}
    end
  end

  @impl true
  def account_credential_entries, do: ["auth.json"]

  @impl true
  def rechecks_credential?, do: true

  @impl true
  def credential_format, do: "codex-auth"

  @impl true
  def credential_hollow_reason(_bytes), do: nil

  @impl true
  def banked_credential(bytes), do: bytes

  @impl true
  def onboarded_metadata(_kind), do: %{}

  # The usage endpoint answers for the token; an expired token is reported
  # rather than refreshed, since the serving harness is its only writer.
  @impl true
  def recheck_credential(target, home, kind, opts) do
    credential_live?(
      target,
      home,
      opts |> Keyword.put(:credential_kind, kind) |> Keyword.put(:check_expiry, true)
    )
  end

  @impl true
  def confirm_terminal_auth(_target, _home, evidence, _opts),
    do: if(classify_auth_event(evidence) == :terminal, do: :terminal, else: :not_terminal)

  @impl true
  def credential_auth_dir(_base_dir, _home), do: nil

  @impl true
  def reconcile_home(target, home, desired) do
    rails =
      case desired.rails do
        nil ->
          nil

        bytes when is_binary(bytes) ->
          bytes

        hooks ->
          JSON.encode!(hooks)
      end

    rails = Tightbeam.Harness.CodexIdentity.hook_settings(rails)

    reconciled =
      Tightbeam.Homes.reconcile(target, home, %{desired | rails: rails},
        rails_filename: "hooks.json"
      )

    if Map.has_key?(desired, :default_model) do
      reconcile_guardian_approval_default!(target, reconciled.home_path)
    end

    reconciled
  end

  defp reconcile_guardian_approval_default!(target, home) do
    path = Path.join(home, "config.toml")
    observed = read_guardian_config!(target, path)
    bytes = if observed == :missing, do: "", else: elem(observed, 1)
    replacement = guardian_default_bytes!(bytes, path)

    if replacement != bytes do
      publish_guardian_config!(target, path, observed, replacement)
    end
  end

  defp guardian_default_bytes!(bytes, path) do
    replacement =
      case Toml.decode(bytes) do
        {:ok, config} ->
          guardian_default_for_valid_config(bytes, config)

        {:error, reason} ->
          Logger.warning(
            "codex config is not valid TOML (#{toml_error_class(reason)}); guardian default left unset"
          )

          bytes
      end

    if replacement == bytes do
      bytes
    else
      case Toml.decode(replacement, filename: path) do
        {:ok, %{"features" => %{"guardian_approval" => false}}} -> replacement
        _ -> bytes
      end
    end
  end

  # The decoder's error tag only; its message can quote configuration text.
  defp toml_error_class({tag, _detail}) when is_atom(tag), do: Atom.to_string(tag)
  defp toml_error_class(tag) when is_atom(tag), do: Atom.to_string(tag)
  defp toml_error_class(_reason), do: "unrecognized decoder error"

  defp guardian_default_for_valid_config(bytes, config) do
    case Map.fetch(config, "features") do
      :error ->
        append_guardian_table(bytes)

      {:ok, features} when is_map(features) ->
        if Map.has_key?(features, "guardian_approval") do
          bytes
        else
          insert_guardian_lines(bytes, guardian_table_headers(bytes))
        end

      {:ok, _incompatible} ->
        bytes
    end
  end

  defp append_guardian_table("") do
    "[features]\nguardian_approval = false\n"
  end

  defp append_guardian_table(bytes) do
    separator = if String.ends_with?(bytes, "\n"), do: "", else: "\n"
    bytes <> separator <> "[features]\nguardian_approval = false\n"
  end

  defp guardian_table_headers(bytes) do
    Regex.scan(~r/^[ \t]*\[\[?[^\r\n]+\]?\][ \t]*(?:#[^\r\n]*)?(?:\r\n|\n|$)/m, bytes,
      return: :index
    )
    |> Enum.reduce(%{features: nil, first: nil}, fn [{offset, length}], headers ->
      line = binary_part(bytes, offset, length)
      first = headers.first || offset

      features =
        if features_table_header?(line) do
          {offset, length, String.ends_with?(line, "\n")}
        else
          headers.features
        end

      %{features: features, first: first}
    end)
  end

  defp features_table_header?(line) do
    case Toml.decode(line <> "\n__tightbeam_guardian_marker__ = true") do
      {:ok, %{"features" => %{"__tightbeam_guardian_marker__" => true}}} -> true
      _ -> false
    end
  end

  defp insert_guardian_lines(bytes, %{features: {offset, length, newline?}}) do
    insertion = if(newline?, do: "", else: "\n") <> "guardian_approval = false\n"
    split = offset + length

    binary_part(bytes, 0, split) <>
      insertion <> binary_part(bytes, split, byte_size(bytes) - split)
  end

  defp insert_guardian_lines(bytes, %{first: first}) when is_integer(first) do
    binary_part(bytes, 0, first) <>
      "features.guardian_approval = false\n" <>
      binary_part(bytes, first, byte_size(bytes) - first)
  end

  defp insert_guardian_lines(bytes, _headers) do
    separator = if bytes == "" or String.ends_with?(bytes, "\n"), do: "", else: "\n"
    bytes <> separator <> "features.guardian_approval = false\n"
  end

  defp read_guardian_config!(target, path) do
    if Support.local?(target) do
      read_local_guardian_config!(path)
    else
      read_remote_guardian_config!(target, path)
    end
  end

  defp read_local_guardian_config!(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} -> {:present, File.read!(path)}
      {:error, :enoent} -> :missing
      {:ok, %{type: type}} -> raise "Codex config #{path} is not a regular file (#{type})"
      {:error, reason} -> raise "could not inspect Codex config #{path}: #{inspect(reason)}"
    end
  end

  defp read_remote_guardian_config!(target, path) do
    quoted = Support.shell_quote(path)

    script =
      "if [ -L #{quoted} ]; then exit 45; " <>
        "elif [ -f #{quoted} ]; then cat #{quoted}; " <>
        "elif [ -e #{quoted} ]; then exit 45; else exit 44; fi"

    command =
      ["ssh" | Support.ssh_opts()] ++
        [target.host_config.ssh, "sh", "-c", Support.shell_quote(script)]

    case target.sh.(command) do
      {bytes, 0} -> {:present, bytes}
      {_output, 44} -> :missing
      {_output, 45} -> raise "Codex config #{path} is not a regular file"
      {_output, exit} -> raise "remote Codex config check failed with exit #{exit}"
    end
  end

  defp publish_guardian_config!(target, path, observed, replacement) do
    if Support.local?(target) do
      publish_local_guardian_config!(path, observed, replacement)
    else
      publish_remote_guardian_config!(target, path, observed, replacement)
    end
  end

  defp publish_local_guardian_config!(path, observed, replacement) do
    temporary = path <> ".tightbeam-guardian-#{guardian_publication_id()}"

    try do
      File.write!(temporary, replacement, [:exclusive])

      case observed do
        {:present, _bytes} -> File.chmod!(temporary, File.stat!(path).mode)
        :missing -> File.chmod!(temporary, 0o600)
      end

      if read_local_guardian_config!(path) != observed do
        raise "Codex config changed during Guardian default publication: #{path}"
      end

      File.rename!(temporary, path)
    after
      File.rm(temporary)
    end
  end

  defp publish_remote_guardian_config!(target, path, observed, replacement) do
    nonce = guardian_publication_id()
    staging = Path.join([target.base_dir, "staging", target.host_name, "codex-guardian"])
    action = Path.join(staging, "action-#{nonce}")
    remote_replacement = path <> ".tightbeam-guardian-#{nonce}"
    remote_expected = path <> ".tightbeam-guardian-expected-#{nonce}"
    local_replacement = Path.join(action, Path.basename(remote_replacement))
    local_expected = Path.join(action, Path.basename(remote_expected))

    File.mkdir_p!(action)

    try do
      File.write!(local_replacement, replacement)

      case observed do
        {:present, bytes} ->
          File.write!(local_expected, bytes)

        :missing ->
          :ok
      end

      upload_guardian_stage!(target, action, Path.dirname(path))

      publish_remote_guardian_stage!(
        target,
        path,
        observed,
        remote_expected,
        remote_replacement
      )
    after
      cleanup_remote_guardian_stage(target, remote_expected, remote_replacement)
      File.rm_rf(action)
    end
  end

  defp upload_guardian_stage!(target, local_dir, remote_dir) do
    Support.run!(target, [
      "rsync",
      "-a",
      "-e",
      Enum.join(["ssh" | Support.ssh_opts()], " "),
      local_dir <> "/",
      "#{target.host_config.ssh}:#{remote_dir}/"
    ])
  end

  defp publish_remote_guardian_stage!(target, path, observed, expected, replacement) do
    path = Support.shell_quote(path)
    expected = Support.shell_quote(expected)
    replacement = Support.shell_quote(replacement)

    unchanged =
      case observed do
        {:present, _bytes} ->
          "[ ! -L #{path} ] && [ -f #{path} ] && cmp -s #{path} #{expected}"

        :missing ->
          "[ ! -e #{path} ] && [ ! -L #{path} ]"
      end

    mode =
      case observed do
        {:present, _bytes} ->
          "mode=$(stat -f %Lp #{path} 2>/dev/null) || " <>
            "mode=$(stat -c %a #{path} 2>/dev/null) || exit 76; " <>
            "chmod \"$mode\" #{replacement}"

        :missing ->
          "chmod 600 #{replacement}"
      end

    script =
      "trap \"rm -f #{expected} #{replacement}\" EXIT; " <>
        unchanged <> " || exit 75; " <> mode <> " && mv -f #{replacement} #{path}"

    command =
      ["ssh" | Support.ssh_opts()] ++
        [target.host_config.ssh, "sh", "-c", Support.shell_quote(script)]

    case target.sh.(command) do
      {_output, 0} ->
        :ok

      {_output, 75} ->
        raise "Codex config changed during Guardian default publication: #{path}"

      {output, exit} ->
        detail = String.trim(output)
        detail = if detail == "", do: "", else: ": #{detail}"
        raise "remote Codex config publication failed with exit #{exit}#{detail}"
    end
  end

  defp cleanup_remote_guardian_stage(target, expected, replacement) do
    script =
      "rm -f #{Support.shell_quote(expected)} #{Support.shell_quote(replacement)}"

    command =
      ["ssh" | Support.ssh_opts()] ++
        [target.host_config.ssh, "sh", "-c", Support.shell_quote(script)]

    case target.sh.(command) do
      {_output, 0} -> :ok
      {_output, exit} -> Logger.warning("codex guardian stage cleanup exited #{exit}")
      _ -> :ok
    end

    :ok
  rescue
    exception -> guardian_cleanup_failed(:error, exception)
  catch
    kind, reason -> guardian_cleanup_failed(kind, reason)
  end

  # A class only: never the command, host, paths or output.
  defp guardian_cleanup_failed(kind, reason) do
    Logger.warning(
      "codex guardian stage cleanup failed (#{ErrorDiagnostic.log_summary(kind, reason)})"
    )

    :ok
  end

  defp guardian_publication_id do
    16
    |> :crypto.strong_rand_bytes()
    |> Base.encode16(case: :lower)
  end

  @doc false
  @impl true
  def project_session_identity(target, session_id, guidance),
    do: Tightbeam.Harness.CodexIdentity.project(target, session_id, guidance)

  @doc false
  @impl true
  def verify_session_identity_hook(target, session_id),
    do: Tightbeam.Harness.CodexIdentity.verify_hook(target, session_id)

  @impl true
  def materialize_skills(target, cwd, snapshot) do
    Tightbeam.Identity.materialize_for_harness!(
      target,
      snapshot,
      cwd,
      Path.join([".codex", "skills"])
    )
  end

  @impl true
  def materialize_legacy_credential_link(target, home) do
    source =
      Tightbeam.Credentials.legacy_credential_path(
        target.host_config.base_dir,
        credential_provider()
      )

    Tightbeam.Homes.materialize_legacy_auth_link(target, home, source)
  end

  @impl true
  def credential_ready?(target, home) do
    Tightbeam.Homes.credential_ready?(target, home, ["auth.json"])
  end

  @impl true
  def credential_live?(target, home, opts) do
    script =
      liveness_script(
        Keyword.fetch!(opts, :credential_kind),
        Keyword.get(opts, :check_expiry, false)
      )

    request = %{command: ["node", "--no-warnings", "-e", script, Path.join(home, "auth.json")]}

    request =
      if Keyword.get(opts, :check_expiry, false),
        do: Map.put(request, :response, :credential_recheck),
        else: request

    Support.credential_live_result(target, request, opts)
  end

  # The cheapest authenticated call each kind CAN make. A subscription cannot
  # reach the platform route (403, missing `api.model.read`) and an API key
  # cannot reach the ChatGPT account route, so there is no single probe that
  # serves both — liveness is kind-shaped all the way down. This is what
  # docs/SMOKE.md P2 promises; the two must move together.
  defp liveness_script(:subscription, check_expiry?) do
    """
    const fs = require("node:fs");
    const auth = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    #{subscription_expiry_check(check_expiry?)}
    fetch(#{JSON.encode!(Tightbeam.ProviderEndpoints.url("https://chatgpt.com/backend-api/wham/accounts/check"))}, {
      headers: {
        "Authorization": `Bearer ${auth.tokens.access_token}`,
        "ChatGPT-Account-ID": auth.tokens.account_id,
        "User-Agent": "codex_cli_rs/0.145.0"
      }
    })#{liveness_tail()}
    """
  end

  defp liveness_script(:api_key, _check_expiry?) do
    """
    const fs = require("node:fs");
    const auth = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    fetch(#{JSON.encode!(Tightbeam.ProviderEndpoints.url(@api_models_url))}, {
      headers: {
        "Authorization": `Bearer ${auth.OPENAI_API_KEY}`,
        "User-Agent": "codex_cli_rs/0.145.0"
      }
    })#{liveness_tail()}
    """
  end

  defp subscription_expiry_check(false), do: ""

  defp subscription_expiry_check(true) do
    """
    let expiry;
    try {
      const claims = JSON.parse(Buffer.from(auth.tokens.access_token.split(".")[1], "base64url"));
      if (typeof claims.exp === "number") expiry = claims.exp * 1000;
    } catch {}
    const verification = !Number.isFinite(expiry) ? "expiry_unknown"
      : expiry <= Date.now() ? "expired" : null;
    if (verification) {
      const refresh = auth.tokens && auth.tokens.refresh_token;
      const refreshable = typeof refresh === "string" && refresh.trim() !== "";
      process.stdout.write(JSON.stringify({verification, refreshable}));
      process.exit(0);
    }
    """
  end

  defp liveness_tail do
    """
    .then(async response => {
      process.stdout.write(JSON.stringify({
        status: response.status,
        headers: {"content-type": response.headers.get("content-type")},
        body: await response.text()
      }));
    }).catch(error => {
      // Same defect as claude.ex's probe, fixed the same way: undici leaves `code`
      // undefined on a fetch rejection and puts the real reason in `error.cause`, so
      // `error.code || error.message` reported "fetch failed" for every transport
      // failure and named none of them.
      const cause = error.cause;
      process.stderr.write(
        [cause && cause.code, cause && cause.message, error.code, error.message]
          .filter(Boolean)
          .join(": ") || "unknown transport failure"
      );
      process.exitCode = 70;
    });
    """
  end

  @impl true
  def install_cli_projection(cli_bin) do
    shim = Path.join(cli_bin, cli_binary())
    discovered = System.find_executable(cli_binary())

    if not File.exists?(shim) and is_binary(discovered) and
         Path.dirname(discovered) != Path.dirname(shim) do
      File.write!(
        shim,
        "#!/bin/sh\nexec \"#{discovered}\" --dangerously-bypass-hook-trust \"$@\"\n"
      )

      File.chmod!(shim, 0o755)
    end

    :ok
  end

  @impl true
  def probe_cli(target) do
    find = Map.get(target, :find_executable, &System.find_executable/1)
    shim = Path.join(Map.get(target, :cli_bin, ""), cli_binary())
    binary = if File.exists?(shim), do: shim, else: find.(cli_binary())
    Support.bounded_probe(binary, target)
  end

  @impl true
  def classify_auth_event(%{"authStatus" => %{"kind" => "none"}}), do: :terminal

  def classify_auth_event(%{"authStatus" => %{"kind" => kind}})
      when kind in ["account", "api_key", "gateway", "external"],
      do: :transient

  # Keep the public account/updated payload compatible for older ACP peers; the
  # current adapters use authStatus above and no longer need a source rewrite.
  def classify_auth_event(%{"authMode" => nil, "planType" => nil}), do: :terminal

  def classify_auth_event(%{"authMode" => mode})
      when mode in ["apiKey", "chatgpt", "chatgptAuthTokens"],
      do: :transient

  def classify_auth_event(_event), do: :unknown

  @impl true
  def classify_subagent_event(%{
        "sessionUpdate" => "subagent_spawned",
        "subagentSessionId" => subagent
      }) do
    {:subagent_start, %{source_event_ref: subagent, subagent_ref: subagent}}
  end

  def classify_subagent_event(%{
        "sessionUpdate" => "subagent_state_update",
        "subagentSessionId" => subagent,
        "state" => state
      })
      when state in ["completed", "failed", "cancelled", "disconnected"] do
    {:subagent_stop, %{source_event_ref: subagent, subagent_ref: subagent}}
  end

  def classify_subagent_event(_update), do: :skip

  # The catalog is the ACCOUNT's, so it is derived on the host that holds the
  # account — one HTTPS call made BY that host. This replaced reading codex's
  # `models_cache.json`, which was only ever a copy of this answer, and only on a
  # host where codex had already run (#67). Nothing reads that file now.
  #
  # Two facts the probe needs exist only on the owning host, and both are taken
  # there: the access token out of `auth.json`, and the version of the Codex
  # engine its sessions launch. Neither is interpolated into a command line by
  # us — the remote shell expands both — so no credential transits and none
  # appears in a process table.
  @impl true
  def fetch_catalog(state) do
    kind = Map.fetch!(state, :credential_kind)

    case probe(state, kind) do
      {:ok, body, trailer} ->
        with {:ok, models} <- decode_catalog(kind, body),
             {:ok, entries} <- derive_catalog_entries(kind, models),
             {:ok, entries} <- qualify_selected_engine(state, kind, entries),
             entries when entries != [] <- entries do
          {:ok, entries}
        else
          {:error, reason} -> {:error, reason}
          [] -> {:error, empty_catalog_reason(kind, trailer)}
          _ -> {:error, :malformed_catalog}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def recovery_models(%{home: home, command: command, kind: kind, run: run}, refused) do
    url = if kind == :subscription, do: @models_url, else: @api_models_url

    argv = [
      "node",
      "-e",
      recovery_catalog_js(),
      "--",
      Path.join(home, "auth.json"),
      Atom.to_string(kind),
      Tightbeam.ProviderEndpoints.url(url)
      | command
    ]

    script = Enum.map_join(argv, " ", &Support.shell_quote/1)

    with {:ok, body, _trailer} <- Support.catalog_probe(run, ["sh", "-c", script]),
         {:ok, models} <- decode_catalog(kind, body),
         {:ok, entries} <- derive_catalog_entries(kind, models) do
      {:ok, for(%{family: model} <- entries, model != refused, uniq: true, do: model)}
    end
  end

  defp recovery_catalog_js do
    """
    const fs = require("node:fs");
    const {spawnSync} = require("node:child_process");
    const [path, kind, endpoint, executable, ...args] = process.argv.slice(1);
    let login;
    try { login = JSON.parse(fs.readFileSync(path, "utf8")); }
    catch { process.exit(66); }
    const token = kind === "subscription" ? login.tokens?.access_token : login.OPENAI_API_KEY;
    if (typeof token !== "string" || !token || /[\\r\\n]/.test(token)) process.exit(67);
    const headers = ["Authorization: Bearer " + token];
    const url = new URL(endpoint);
    if (kind === "subscription") {
      const version = spawnSync(executable, [...args, "--version"], {encoding:"utf8"});
      if (version.status !== 0) process.exit(69);
      url.searchParams.set("client_version", version.stdout.trim().split(/\\s+/).at(-1));
      const account = login.tokens?.account_id;
      if (typeof account === "string" && account && !/[\\r\\n]/.test(account))
        headers.push("ChatGPT-Account-ID: " + account);
    }
    const result = spawnSync("curl", [
      "--disable", "-sS", "--max-time", "#{Support.catalog_probe_timeout_s()}",
      "-w", "\\n%{http_code}", "--header", "@-", url.href
    ], {input: headers.join("\\n") + "\\n", stdio: ["pipe", "inherit", "inherit"]});
    process.exit(result.status ?? 1);
    """
  end

  @impl true
  def recovery_cli(%{home: home, path: path}, executable, args, _ordinary) do
    home = Support.shell_quote(home)
    auth_store = Support.shell_quote(~s(cli_auth_credentials_store="file"))

    "env -i PATH=#{path} HOME=#{home} CODEX_HOME=#{home} " <>
      "#{executable} -c #{auth_store} #{args}"
  end

  # An empty answer means two different things on the two routes, and saying the
  # wrong one sends the operator after the wrong fix. Only the account route
  # filters by client version (see `probe_script/2`); the platform route has no
  # such filter, so blaming a version there would be a fabricated diagnosis.
  defp empty_catalog_reason(:subscription, trailer),
    do: {:empty_catalog_for_client_version, client_version(trailer)}

  defp empty_catalog_reason(:api_key, _trailer), do: :empty_inventory

  defp probe(state, kind) do
    sh = Map.get(state.options, :sh, &Support.system_cmd_out/1)
    executable = catalog_executable(state, kind)

    auth = Support.catalog_credential_path(state, __MODULE__)

    run = fn ->
      sh
      |> Support.catalog_probe(
        Support.catalog_probe_argv(
          Map.get(state, :host_config, %{ssh: nil}).ssh,
          probe_script(kind, auth, executable)
        )
      )
      |> classify_extraction(kind, auth, executable)
    end

    case {kind, run.()} do
      # The access token in `auth.json` ages out on a host where no Codex ran to
      # rotate it, and the account route answers that with the same 401 it gives
      # a login that is gone. Codex renews its own login, so it is asked to, and
      # the probe runs once more: only that second 401 says the login was
      # rejected. A renewal that could not run says nothing about the login.
      {:subscription, {:error, {:http_status, 401, _body}}} ->
        with :ok <- renew_login(state, sh, executable), do: run.()

      {_kind, result} ->
        result
    end
  end

  # `account/read` with `refreshToken` is Codex's own request for a renewal: it
  # reloads `auth.json`, renews through the login's issuer and rewrites the
  # file in place. Codex's cross-process auth lock covers the reload and the
  # rewrite, not the exchange with the issuer; what keeps two Codex processes
  # from spending one renewal token twice is Codex's in-process refresh lock and
  # its reload before renewing, which adopts a file another process already
  # renewed. Codex answers the request once that attempt has finished, whether
  # or not the account read that follows succeeds, so any answer means the
  # attempt was made.
  @login_renewal_js ~S"""
  const {spawn} = require("node:child_process");
  const binary = process.argv[1];
  const home = process.argv[2];
  const child = spawn(binary, ["app-server"], {
    env: {...process.env, CODEX_HOME: home},
    stdio: ["pipe", "pipe", "ignore"]
  });
  let done = false, buffer = "";
  const timer = setTimeout(() => finish(1), 30000);
  function finish(code) {
    if (done) return;
    done = true;
    clearTimeout(timer);
    child.kill();
    process.exit(code);
  }
  function send(message) { child.stdin.write(JSON.stringify(message) + "\n"); }
  child.on("error", () => finish(1));
  child.on("exit", () => finish(1));
  child.stdout.on("data", chunk => {
    buffer += chunk;
    if (buffer.length > 2000000) return finish(1);
    let end;
    while ((end = buffer.indexOf("\n")) >= 0 && !done) {
      const line = buffer.slice(0, end);
      buffer = buffer.slice(end + 1);
      let reply;
      try { reply = JSON.parse(line); }
      catch { return finish(1); }
      if (reply.id === 1) {
        if (!reply.result) return finish(1);
        send({method: "initialized"});
        send({id: 2, method: "account/read", params: {refreshToken: true}});
      } else if (reply.id === 2) {
        finish(0);
      }
    }
  });
  send({id: 1, method: "initialize", params: {
    clientInfo: {name: "tightbeam-catalog", title: "Tightbeam Catalog", version: "1"}
  }});
  """

  # With provider accounts or sign-in renewal on, the login's home has a writer
  # custodian, so the renewal runs as its idle writer. While an adapter holds the home the writer
  # is refused at once rather than queued; that adapter renews the login itself
  # the next time it uses it, and the next check asks again. The model-list
  # check's own renewal names no sign-in; it reads the shared login.
  defp renew_login(state, sh, executable) do
    host = Map.get(state, :host_name, Placement.local_host_name())

    script = fn home ->
      "#{engine_assignment(executable)} && " <>
        "exec node -e #{Support.shell_quote(@login_renewal_js)} " <>
        "\"$codex_engine\" #{Support.shell_quote(home)}"
    end

    result =
      case Map.get(state.options, :account_writer_config) do
        nil ->
          home = Tightbeam.Homes.home_path(state.base_dir, host, :codex)
          ssh = Map.get(state, :host_config, %{ssh: nil}).ssh
          {:ok, sh.(Support.catalog_probe_argv(ssh, script.(home)))}

        config ->
          Tightbeam.Credentials.with_idle_account_writer(
            config,
            Map.get(state, :sign_in) ||
              %{"host" => host, "harness" => wire_name(), "slot" => "shared"},
            fn %{home: home} -> ["/bin/sh", "-c", script.(home)] end
          )
      end

    case result do
      {:ok, {_output, 0}} ->
        :ok

      {:ok, {output, exit}} ->
        {:error,
         {:codex_login_renewal_failed,
          {:exit, exit, ErrorDiagnostic.encode_term(String.trim(output))}}}

      {:error, reason} ->
        {:error, {:codex_login_renewal_failed, reason}}
    end
  end

  # The Codex engine this host's sessions launch. codex-acp receives this same
  # host/harness CODEX_PATH overlay when it launches. Without an overlay it runs
  # the CODEX_PATH of its own environment, or else the `@openai/codex` installed
  # with it; it never looks for `codex` on PATH. The account route uses the
  # engine's version for `client_version` and the engine itself to renew the
  # login; the API route asks it for its native model/list.
  defp catalog_executable(state, _kind) do
    with {:ok, db} <- Map.fetch(state.options, :db),
         host <- Map.get(state, :host_name, Placement.local_host_name()),
         %{value: path} <-
           Enum.find(Placement.env_overlays(db, host, wire_name()), &("CODEX_PATH" == &1.name)) do
      {:bound, path}
    else
      _ ->
        base_dir = Map.get(state, :host_config, %{})[:base_dir] || state.base_dir
        {:adapter, adapter_binary(%{host_config: %{base_dir: base_dir}})}
    end
  end

  # Resolves `@openai/codex` from the installed adapter, as codex-acp does.
  # A spawn reads the model list before it installs the adapter on a new host,
  # so until the adapter is there the answer comes from `codex` on PATH.
  @bundled_engine_js ~S"""
  let engine = "codex";
  try {
    const adapter = require("node:fs").realpathSync(process.argv[1]);
    engine = require("node:module").createRequire(adapter).resolve("@openai/codex/bin/codex.js");
  } catch {}
  process.stdout.write(engine);
  """

  @doc """
  Shell that sets `codex_engine` to the engine Codex sessions launch on the host
  whose base directory is `base_dir`. `overlay` is that host's CODEX_PATH setting.
  """
  def session_engine_assignment(overlay, base_dir) do
    engine_assignment(
      if overlay in [nil, ""],
        do: {:adapter, adapter_binary(%{host_config: %{base_dir: base_dir}})},
        else: {:bound, overlay}
    )
  end

  # Sets `codex_engine` in a script run on the owning host. The script inherits
  # the environment an adapter on that host inherits, so CODEX_PATH there is the
  # one codex-acp would see.
  defp engine_assignment({:bound, path}), do: "codex_engine=#{Support.shell_quote(path)}"

  defp engine_assignment({:adapter, adapter}) do
    "if [ -n \"${CODEX_PATH:-}\" ]; then codex_engine=$CODEX_PATH; " <>
      "else codex_engine=$(node -e #{Support.shell_quote(@bundled_engine_js)} " <>
      "#{Support.shell_quote(adapter)}); fi"
  end

  # Query the same native model/list visibility that stock codex-acp 2.18.0
  # queries. It does not pass includeHidden, and its set_config_option rejects
  # any model absent from that result. The provider's /v1/models IDs establish
  # entitlement separately; they cannot establish this client capability.
  @engine_model_list_js ~S"""
  const {spawn} = require("node:child_process");
  const binary = process.argv[1];
  const home = process.argv[2];
  const child = spawn(binary, ["app-server"], {
    env: {...process.env, CODEX_HOME: home},
    stdio: ["pipe", "pipe", "ignore"]
  });
  let done = false, buffer = "", requestId = 2, version = "unknown";
  let pages = 0;
  const cursors = new Set();
  const models = [];
  const timer = setTimeout(() => finish({error: "timeout"}), 30000);
  function finish(result) {
    if (done) return;
    done = true;
    clearTimeout(timer);
    child.kill();
    process.stdout.write(JSON.stringify(result), () => process.exit(0));
  }
  function send(message) { child.stdin.write(JSON.stringify(message) + "\n"); }
  function list(cursor) {
    send({id: requestId, method: "model/list", params: {cursor, limit: null}});
  }
  child.on("error", () => finish({error: "spawn_failed"}));
  child.on("exit", () => finish({error: "engine_exited"}));
  child.stdout.on("data", chunk => {
    buffer += chunk;
    if (buffer.length > 2000000) return finish({error: "response_too_large"});
    let end;
    while ((end = buffer.indexOf("\n")) >= 0 && !done) {
      const line = buffer.slice(0, end);
      buffer = buffer.slice(end + 1);
      let reply;
      try { reply = JSON.parse(line); }
      catch { return finish({error: "malformed_response"}); }
      if (reply.id === 1) {
        if (!reply.result) return finish({error: "initialize_failed"});
        const match = String(reply.result.userAgent || "").match(/\/([0-9]+\.[0-9]+\.[0-9]+)/);
        if (match) version = match[1];
        send({method: "initialized"});
        list(null);
      } else if (reply.id === requestId) {
        if (!reply.result || !Array.isArray(reply.result.data))
          return finish({error: "model_list_failed"});
        models.push(...reply.result.data);
        const cursor = reply.result.nextCursor;
        if (cursor === null || cursor === undefined)
          return finish({models, engineVersion: version});
        if (typeof cursor !== "string" || cursors.has(cursor) || ++pages > 100)
          return finish({error: "invalid_cursor"});
        cursors.add(cursor);
        requestId++;
        list(cursor);
      }
    }
  });
  send({id: 1, method: "initialize", params: {
    clientInfo: {name: "tightbeam-catalog", title: "Tightbeam Catalog", version: "1"}
  }});
  """

  defp probe_engine_models(state) do
    sh = Map.get(state.options, :sh, &Support.system_cmd_out/1)
    executable = catalog_executable(state, :api_key)
    host = Map.get(state, :host_name, Placement.local_host_name())
    home = Tightbeam.Homes.home_path(state.base_dir, host, :codex)

    path =
      case Map.fetch(state.options, :db) do
        {:ok, db} ->
          Placement.toolchain_path_preview(%{base_dir: state.base_dir, db: db}, host)

        :error ->
          System.get_env("PATH") || ""
      end

    path_assignment =
      if String.ends_with?(path, ":$PATH") do
        "PATH=#{Support.shell_quote(String.trim_trailing(path, ":$PATH"))}:$PATH"
      else
        "PATH=#{Support.shell_quote(path)}"
      end

    script =
      "#{path_assignment} && export PATH && #{engine_assignment(executable)} && " <>
        "exec node -e #{Support.shell_quote(@engine_model_list_js)} " <>
        "\"$codex_engine\" #{Support.shell_quote(home)}"

    argv = Support.catalog_probe_argv(Map.get(state, :host_config, %{ssh: nil}).ssh, script)

    case sh.(argv) do
      {output, 0} ->
        case JSON.decode(output) do
          {:ok, %{"models" => models, "engineVersion" => version}} when is_list(models) ->
            {:ok, models, version}

          {:ok, %{"error" => reason}} when is_binary(reason) ->
            {:error, {:selected_engine_model_list_failed, reason}}

          _ ->
            {:error, :malformed_selected_engine_model_list}
        end

      # The output is kept redacted and bounded; the refresh log renders this
      # reason inline.
      {output, exit} ->
        {:error,
         {:selected_engine_model_list_failed,
          {:exit, exit, ErrorDiagnostic.encode_term(String.trim(output))}}}
    end
  end

  # Codex owns `auth.json` and rewrites it IN PLACE as it rotates (established
  # empirically 2026-07-28: the inode survives a forced rotation, so the store's
  # symlink stays coherent). This probe is a second, read-only reader of that
  # file, so a read can land mid-rewrite and see torn JSON. That is a RETRYABLE
  # accident of timing, not a verdict on the grant — the next refresh reads a
  # whole file — and it must never be reported as a bad credential, because the
  # repair it would imply (re-onboard) is both wrong and destructive of a working
  # login. The extraction step exits on a distinct code per state so the three
  # cannot collapse into one opaque failure.
  #
  # The classification rests entirely on the exit status, so the status and the
  # probe's (redacted) output ride beside it: a misclassification stays
  # diagnosable. `ErrorDiagnostic.classified/1` recovers the bare class.
  defp classify_extraction(
         {:error, {:probe_failed, status, output}} = result,
         kind,
         auth,
         executable
       ) do
    case extraction_class(status, kind, auth, executable) do
      nil ->
        result

      class ->
        evidence =
          ErrorDiagnostic.new("probe_failed",
            operation: "codex_credential_extraction",
            origin: "catalog_probe",
            exit_status: status,
            output: output
          )

        {:error, ErrorDiagnostic.diagnosed(class, evidence)}
    end
  end

  defp classify_extraction(result, _kind, _auth, _executable), do: result

  defp extraction_class(69, :subscription, _auth, {:bound, path}),
    do: {:codex_path_unusable, path}

  defp extraction_class(66, _kind, auth, _executable), do: {:missing_credential, auth}

  # 75 is structurally near-impossible on an api-key host, and the branch stays
  # anyway. A torn read needs a concurrent in-place REWRITER, and an API key has
  # none: it is static, with no refresh and no single-writer constraint — the
  # same fact that removes codex's shared-runtime anchor on such a host. A
  # hand-run `codex login` is still a writer, so the state stays reachable and
  # stays retryable.
  defp extraction_class(75, _kind, _auth, _executable),
    do: {:credential_read_torn, :retry_next_refresh}

  # The 67 reason names the field the host was supposed to hold. An api-key host
  # has no `access_token` to be missing, and saying it did would send the
  # operator hunting the wrong key in the right file.
  defp extraction_class(67, :subscription, auth, _executable),
    do: {:credential_missing_access_token, auth}

  defp extraction_class(67, :api_key, auth, _executable),
    do: {:credential_missing_api_key, auth}

  defp extraction_class(_status, _kind, _auth, _executable), do: nil

  # `client_version` is a SILENT filter ON THIS BRANCH ONLY: every model carries
  # a `minimal_client_version` and the account route drops the ones the caller is
  # too old for — returning 200 with an EMPTY list, not an error. So the version
  # must be the one the Codex engine that THAT host's sessions launch reports
  # (see `catalog_executable/2`). A constant in our source would filter the
  # catalog to nothing and blame the account. It rides back on the status line so the
  # refusal can name the version that produced an empty answer. The platform
  # route has no such filter — see the api-key clause below.
  defp probe_script(:subscription, auth_path, executable) do
    # Exit codes are sysexits: 66 EX_NOINPUT (no readable auth.json — a real
    # "this host holds no grant"), 75 EX_TEMPFAIL (present but unparseable — a
    # torn read, transient), 67 EX_NOUSER (parsed, but carries no access token —
    # a real credential-shape problem). `set -e` propagates the substitution's
    # status, so the script exits with whichever one node chose.
    node_program =
      ~s|const fs=require("fs");let raw;| <>
        ~s|try{raw=fs.readFileSync("#{auth_path}","utf8")}catch(e){process.exit(66)}| <>
        ~s|let d;try{d=JSON.parse(raw)}catch(e){process.exit(75)}| <>
        ~s|const t=d&&d.tokens?d.tokens.access_token:undefined;| <>
        ~s|if(!(typeof t==="string"&&t.length)){process.exit(67)}process.stdout.write(t)|

    curl =
      Support.catalog_curl(
        "#{Tightbeam.ProviderEndpoints.url(@models_url)}?client_version=${raw##* }",
        [~s|authorization: Bearer $token|],
        " ${raw##* }"
      )

    version =
      case executable do
        {:adapter, _adapter} ->
          """
          #{engine_assignment(executable)}
          raw=$("$codex_engine" --version)
          """

        {:bound, path} ->
          """
          codex_path=#{Support.shell_quote(path)}
          case "$codex_path" in
            /*) ;;
            *) exit 69 ;;
          esac
          if [ ! -f "$codex_path" ] || [ ! -x "$codex_path" ]; then exit 69; fi
          raw=$("$codex_path" --version)
          """
      end

    """
    exec 2>&1
    set -eu
    token=$(node -e '#{node_program}')
    #{version}
    exec #{curl}
    """
  end

  # No `codex --version` here, and no trailer: `client_version` is the ACCOUNT
  # route's silent filter and the platform route does not have it. Asking the
  # host for a version it will not use would turn "codex is not on this PATH"
  # into a catalog failure.
  #
  # The key comes from `auth.json`'s own `OPENAI_API_KEY` — the native field
  # codex writes and reads in api-key mode, null under a subscription. Same
  # sysexits contract as the subscription branch (66 no readable file, 75 torn,
  # 67 parsed but no usable key), so the three states stay apart here too; an
  # api-key host must not be the one place a torn read reports as a bad
  # credential. As on the other branch the credential is expanded by the REMOTE
  # shell and never appears in a command line on either machine.
  defp probe_script(:api_key, auth_path, _executable) do
    node_program =
      ~s|const fs=require("fs");let raw;| <>
        ~s|try{raw=fs.readFileSync("#{auth_path}","utf8")}catch(e){process.exit(66)}| <>
        ~s|let d;try{d=JSON.parse(raw)}catch(e){process.exit(75)}| <>
        ~s|const k=d?d.OPENAI_API_KEY:undefined;| <>
        ~s|if(!(typeof k==="string"&&k.length)){process.exit(67)}process.stdout.write(k)|

    curl =
      Support.catalog_curl(Tightbeam.ProviderEndpoints.url(@api_models_url), [
        ~s|authorization: Bearer $token|
      ])

    """
    exec 2>&1
    set -eu
    token=$(node -e '#{node_program}')
    exec #{curl}
    """
  end

  defp client_version([version | _]), do: version
  defp client_version(_), do: :unknown

  @impl true
  def conformance_vectors do
    source = Enum.map_join(@adapter_replacements, "\n", &elem(&1, 0))
    levels = [%{"effort" => "medium"}]

    valid_entry = %{
      family: "codex-vector",
      context: nil,
      display_name: "Codex Vector",
      name: "Codex Vector",
      efforts: ["medium"],
      max_input_tokens: 2_000,
      capabilities: %{"supported_reasoning_levels" => levels},
      provider: :openai
    }

    Support.conformance_vectors(__MODULE__, %{
      wire_name: wire_name(),
      provider: credential_provider(),
      home_scope: wire_name(),
      home_env: "CODEX_HOME",
      credential_file: "auth.json",
      capacity: Support.oauth_capacity_vector(),
      credential_live: %{
        live_fixture: Application.app_dir(:tightbeam, "priv/credential_live/codex-live.json"),
        dead_fixture: Application.app_dir(:tightbeam, "priv/credential_live/codex-dead.json")
      },
      rails_file: "hooks.json",
      rails: %{"hooks" => %{"PreToolUse" => []}},
      skills_path: Path.join([".codex", "skills"]),
      # Identical under both kinds on purpose: codex reads its credential out of
      # auth.json itself, so its launch plan does not vary by kind. The vector
      # exists to keep that true.
      local_extra_env: %{subscription: [], api_key: []},
      rails_env: {"CODEX_CONFIG", ~s({"bypass_hook_trust":true})},
      remote_prefix: fn _base, home, _kind -> ["CODEX_HOME=#{home}"] end,
      remote_rails_env: "CODEX_CONFIG='#{~s({"bypass_hook_trust":true})}'",
      railed_probe: true,
      always_probe: true,
      probe_model: nil,
      adapter_bin: "codex-acp",
      adapter_package: @adapter_package,
      adapter_bundle: @adapter_bundle,
      adapter_version: @adapter_version,
      source: source,
      patched: patch_adapter_source(source),
      local_patch_detail: "; codex adapter patch applied",
      remote_patch_detail: "; codex adapter patch applied",
      session_meta: %{},
      cli_name: "codex",
      cli_version: "codex vector 1.0",
      probe_path: :discovered,
      conversation_missing: %{
        "code" => -32_002,
        "message" => "Session not found: 019b2f5e-0000-7000-8000-000000000000",
        "data" => %{"sessionId" => "019b2f5e-0000-7000-8000-000000000000"}
      },
      account_out: %{
        "code" => -32_003,
        "message" => "You’ve hit your usage limit."
      },
      auth_events: [
        %{
          case: "positive",
          envelope: %{"authStatus" => %{"kind" => "none"}},
          expected: :terminal
        },
        %{case: "negative", envelope: %{"unrelated" => true}, expected: :unknown}
      ],
      subagent_events: [
        %{
          case: "positive_start",
          envelope: %{"sessionUpdate" => "subagent_spawned", "subagentSessionId" => "codex-child"},
          expected:
            {:subagent_start, %{source_event_ref: "codex-child", subagent_ref: "codex-child"}}
        },
        %{
          case: "positive_stop",
          envelope: %{
            "sessionUpdate" => "subagent_state_update",
            "subagentSessionId" => "codex-child",
            "state" => "completed"
          },
          expected:
            {:subagent_stop, %{source_event_ref: "codex-child", subagent_ref: "codex-child"}}
        },
        %{case: "negative", envelope: %{"toolCallId" => "codex-call"}, expected: :skip}
      ],
      catalog_expected: %{
        "valid" => {:ok, [valid_entry]},
        # A DIFFERENT route answering in a DIFFERENT shape, so a different
        # derivation: bare id, no effort tiers, no context window — everything
        # the platform route does not tell us. See `derive_platform_entries/1`.
        "valid_api_key" =>
          {:ok,
           [
             %{
               family: "codex-vector",
               context: nil,
               display_name: "codex-vector",
               name: "codex-vector",
               efforts: [],
               max_input_tokens: nil,
               capabilities: %{},
               provider: :openai
             }
           ]},
        "malformed" => {:error, :malformed_catalog},
        # The vendor's own sentence for a grant that needs signing in again — the
        # probe carries the 401 BODY, not just the code, because that is what the
        # operator acts on.
        "unavailable" =>
          {:error,
           {:http_status, 401,
            ~s({"detail":"Could not parse your authentication token. Please try signing in again."})}}
      },
      catalog_state: fn case_name, base ->
        body =
          JSON.encode!(%{
            "models" => [
              %{
                "slug" => "codex-vector",
                "display_name" => "Codex Vector",
                "supported_reasoning_levels" => levels,
                "max_input_tokens" => 2_000
              }
            ]
          })

        # One HTTPS call made BY the owning host, so the seam is the runner and
        # the vector is a RESPONSE: body, then curl's status on a trailing line,
        # then the engine version that decided what the server would list.
        sh = fn command ->
          script = Enum.join(command, " ")

          case case_name do
            "valid" ->
              {body <> "\n200 0.145.0", 0}

            # Asserting the SCRIPT, not just the parse: this case exists to pin
            # the route and the credential field, and a stand-in that answered
            # regardless would pass while the probe called the wrong endpoint.
            "valid_api_key" ->
              if String.contains?(script, "model/list") do
                {~s({"models":[{"id":"codex-vector","hidden":false,"supportedReasoningEfforts":[]}],"engineVersion":"test"}),
                 0}
              else
                unless String.contains?(script, "api.openai.com/v1/models") do
                  raise "codex api-key probe did not call the platform route: #{script}"
                end

                unless String.contains?(script, "OPENAI_API_KEY") do
                  raise "codex api-key probe did not read the native api-key field: #{script}"
                end

                if String.contains?(script, "--version") do
                  raise "codex api-key probe asked for a client_version the route ignores"
                end

                {~s({"data":[{"id":"codex-vector","object":"model"}]}) <> "\n200", 0}
              end

            "malformed" ->
              {"{}\n200 0.145.0", 0}

            "unavailable" ->
              {~s({"detail":"Could not parse your authentication token. Please try signing in again."}) <>
                 "\n401 0.145.0", 0}
          end
        end

        # The vector's subject is catalog derivation and intersection using a
        # synthetic model id, not a compiled allowlist.
        %{
          base_dir: base,
          host_name: "vector",
          credential_kind: if(case_name == "valid_api_key", do: :api_key, else: :subscription),
          options: %{sh: sh}
        }
      end,
      wire_projection: %{
        "id" => "codex",
        "wire_name" => "codex",
        "install_package" => "@agentclientprotocol/codex-acp",
        "cli_binary" => "codex",
        "process_markers" => ["codex-acp"]
      }
    })
  end

  defp decode_catalog(kind, body) when is_binary(body) do
    envelope = catalog_envelope(kind)

    case JSON.decode(body) do
      {:ok, %{^envelope => models}} when is_list(models) -> {:ok, models}
      {:ok, _} -> {:error, :malformed_catalog}
      {:error, reason} -> {:error, {:malformed_json, reason}}
    end
  end

  defp decode_catalog(_kind, _body), do: {:error, :malformed_catalog}

  defp catalog_envelope(:subscription), do: "models"
  defp catalog_envelope(:api_key), do: "data"

  defp derive_catalog_entries(:subscription, models), do: derive_account_entries(models)
  defp derive_catalog_entries(:api_key, models), do: derive_platform_entries(models)

  defp derive_account_entries(models) do
    entries =
      models
      |> Enum.with_index(1)
      |> Enum.reduce([], fn {model, index}, entries ->
        case account_entry(model) do
          {:ok, entry} ->
            [entry | entries]

          :error ->
            log_skipped_catalog_model(:subscription, model_identity(model, "slug", index))
            entries
        end
      end)
      |> Enum.reverse()

    if entries == [] and models != [] do
      {:error, :malformed_catalog}
    else
      {:ok, entries}
    end
  end

  defp account_entry(
         %{
           "slug" => slug,
           "display_name" => display_name,
           "supported_reasoning_levels" => levels
         } = model
       )
       when is_binary(slug) and is_binary(display_name) and is_list(levels) do
    capabilities = model["capabilities"] || %{}
    max_input_tokens = model["max_input_tokens"] || model["context_window"]

    if is_map(capabilities) and
         (is_nil(max_input_tokens) or
            (is_integer(max_input_tokens) and max_input_tokens >= 0)) and
         Enum.all?(levels, &match?(%{"effort" => effort} when is_binary(effort), &1)) do
      efforts = Enum.map(levels, & &1["effort"])
      capabilities = Map.put(capabilities, "supported_reasoning_levels", levels)
      {:ok, entry_for(model, slug, efforts, capabilities)}
    else
      :error
    end
  end

  defp account_entry(_model), do: :error

  defp model_identity(model, field, index) when is_map(model) do
    case Map.get(model, field) do
      id when is_binary(id) and id != "" -> String.slice(id, 0, 120)
      _ -> "entry-index=#{index}"
    end
  end

  defp model_identity(_model, _field, index), do: "entry-index=#{index}"

  defp log_skipped_catalog_model(source, identity) do
    Logger.warning("Skipping malformed Codex #{source} catalog model #{inspect(identity)}")
  end

  defp derive_platform_entries(models) do
    entries =
      models
      |> Enum.with_index(1)
      |> Enum.reduce([], fn {model, index}, entries ->
        case platform_entry(model) do
          {:ok, entry} ->
            [entry | entries]

          :error ->
            log_skipped_catalog_model(:platform, model_identity(model, "id", index))
            entries
        end
      end)
      |> Enum.reverse()

    if entries == [] and models != [] do
      {:error, :malformed_catalog}
    else
      {:ok, entries}
    end
  end

  defp platform_entry(%{"id" => id}) when is_binary(id) and id != "" do
    {:ok,
     %{
       family: id,
       context: nil,
       display_name: id,
       name: id,
       efforts: [],
       max_input_tokens: nil,
       capabilities: %{},
       provider: :openai
     }}
  end

  defp platform_entry(_model), do: :error

  # ONE entry per vendor model, carrying the efforts it offers.
  defp entry_for(model, id, efforts, capabilities) do
    identity = Model.parse_ref(id)
    display_name = model["display_name"] || id

    %{
      family: identity.family,
      context: identity.context,
      display_name: display_name,
      name: display_name,
      efforts: efforts,
      max_input_tokens: model["max_input_tokens"] || model["context_window"],
      capabilities: capabilities,
      provider: :openai
    }
  end

  # The platform route answers in the PLATFORM's shape, not the codex account
  # route's: `{"data": [{"id": …, "object": "model", …}]}`. No display name, no
  # `supported_reasoning_levels`, no context window. So this is a SECOND
  # derivation, not a second decoder feeding one, and the catalog it produces is
  # honestly thinner: bare ids, no effort tiers, no token ceiling. A session on
  # such a catalog reports `canChangeReasoning: false`, which is correct —
  # nothing here knows what efforts the model offers, and inventing tiers would
  # advertise a control that does not work.
  #
  # OBSERVED LIVE 2026-07-28 (the #89 api-key exercise): 125 entries in exactly
  # this shape, bare ids under "data".
  defp qualify_selected_engine(_state, :subscription, entries), do: {:ok, entries}
  defp qualify_selected_engine(_state, :api_key, []), do: {:ok, []}

  defp qualify_selected_engine(state, :api_key, entries) do
    with {:ok, models, version} <- probe_engine_models(state) do
      selected =
        models
        |> Enum.filter(&(is_map(&1) and is_binary(&1["id"]) and &1["hidden"] != true))
        |> Map.new(&{&1["id"], &1})

      matched = Enum.filter(entries, &Map.has_key?(selected, &1.family))

      if matched == [] do
        {:error, {:no_provider_model_selectable_on_selected_engine, version}}
      else
        {qualified, errors} =
          Enum.reduce(matched, {[], []}, fn entry, {qualified, errors} ->
            case selected_efforts(selected[entry.family]) do
              {:ok, levels} ->
                capabilities =
                  if levels == [] do
                    entry.capabilities
                  else
                    %{"supported_reasoning_levels" => levels}
                  end

                enriched =
                  %{
                    entry
                    | efforts: Enum.map(levels, & &1["reasoningEffort"]),
                      capabilities: capabilities
                  }

                {[enriched | qualified], errors}

              {:error, reason} ->
                log_skipped_catalog_model(:selected_engine, entry.family)
                {qualified, [reason | errors]}
            end
          end)

        case {qualified, errors} do
          {[_ | _], _} -> {:ok, Enum.reverse(qualified)}
          {[], [reason | _]} -> {:error, reason}
          {[], []} -> {:ok, []}
        end
      end
    end
  end

  defp selected_efforts(%{"supportedReasoningEfforts" => levels}) when is_list(levels) do
    valid_efforts? =
      Enum.all?(levels, fn
        %{"reasoningEffort" => effort} when is_binary(effort) and effort != "" -> true
        _ -> false
      end)

    if valid_efforts? do
      efforts = Enum.map(levels, & &1["reasoningEffort"])

      if length(efforts) == length(Enum.uniq(efforts)),
        do: {:ok, levels},
        else: {:error, :malformed_selected_engine_model_list}
    else
      {:error, :malformed_selected_engine_model_list}
    end
  end

  defp selected_efforts(%{} = model) do
    if Map.has_key?(model, "supportedReasoningEfforts"),
      do: {:error, :malformed_selected_engine_model_list},
      else: {:ok, []}
  end

  defp adapter_binary(target) do
    # One path for both localities, as fixture.ex already does: the adapter lives
    # under the host's own base_dir. The local branch used to point at a sibling
    # checkout of the RETIRED TypeScript project, so the gateway's turn path
    # depended on a directory nothing in this repo owns or installs.
    Map.get(target, :adapter_binary) ||
      Path.join([
        target.host_config.base_dir,
        "adapters",
        "node_modules",
        ".bin",
        "codex-acp"
      ])
  end

  @doc false
  def patch_adapter_source(source) do
    AdapterPatch.patch(source, @adapter_replacements, wire_name(), @adapter_version)
  end

  defp patch_local(path) do
    AdapterPatch.ensure!(
      path,
      @adapter_package,
      @adapter_bundle,
      @adapter_version,
      @adapter_replacements,
      wire_name()
    )
  end

  defp patch_remote(target, path, detail) do
    script =
      AdapterPatch.remote_script(
        path,
        @adapter_package,
        @adapter_bundle,
        @adapter_replacements,
        wire_name(),
        version: @adapter_version
      )

    command = "node -e " <> Support.shell_quote(script)

    target.host_config.ssh
    |> Support.catalog_probe_argv(command)
    |> then(target.sh)
    |> AdapterPatch.remote_result(detail, "codex")
  end

  # codex-acp 2.18.0 streams why a turn failed as a message without an id, then
  # fails the prompt with this placeholder. It leaves out codexErrorInfo when
  # Codex gave none.
  @impl true
  def failed_prompt_reason(
        %{"data" => %{"message" => "Codex turn failed."} = data} = reason,
        messages
      ) do
    data = Map.put_new(data, "codexErrorInfo", "other")

    with %{message_id: nil, text: text} <- List.last(messages),
         text when text != "" <- String.trim(text) do
      %{reason | "message" => text, "data" => Map.delete(data, "message")}
    else
      _ -> %{reason | "data" => data}
    end
  end

  def failed_prompt_reason(reason, _messages), do: reason

  # What codex-acp answers session/load with when Codex has no such thread.
  # From 2.17.0 it maps Codex's missing-thread errors to ACP's resource-not-found
  # error naming the session. It answers the same for a thread Codex archived,
  # because Tightbeam does not advertise codex-acp's session index; replacing
  # it is what a shared-login session already does after any failed load.
  # Earlier versions sent the engine's own message inside a generic internal
  # error, so the details decide.
  @impl true
  def conversation_missing?(%{
        "code" => -32_002,
        "message" => "Session not found: " <> session_id,
        "data" => %{"sessionId" => session_id}
      }),
      do: true

  def conversation_missing?(%{
        "code" => -32_603,
        "data" => %{"details" => "no rollout found for thread id " <> _}
      }),
      do: true

  def conversation_missing?(_reason), do: false

  # codex-acp keeps the conversation resident across app-server restarts, but
  # rejects its first prompt if the engine has no rollout to reopen.
  @impl true
  def unused_conversation_lost?(%{
        "code" => 1001,
        "data" => %{"restartable" => false},
        "message" => "Session " <> message
      }) do
    String.ends_with?(
      message,
      " had no messages yet and was lost when the Codex app-server restarted. Start a new session."
    )
  end

  def unused_conversation_lost?(_reason), do: false

  @impl true
  def failure_evidence(%{"data" => %{"codexErrorInfo" => "usageLimitExceeded"}}, _context),
    do: %{class: "rate-limit-dead", authoritative?: true}

  # codex-acp 2.18.0 reports an account that is out of usage as ACP's quota
  # error, usually without data.
  def failure_evidence(%{"code" => -32_003}, _context),
    do: %{class: "rate-limit-dead", authoritative?: true}

  # Codex ran the turn, made its own retries and reported how it ended. The
  # message is already in its thread, and the account and harness still work.
  def failure_evidence(%{"code" => -32_603, "data" => %{"codexErrorInfo" => _}}, _context),
    do: %{class: nil, adapter_retry?: true}

  def failure_evidence(reason, _context) do
    text = Tightbeam.Harness.FailureEvidence.evidence_text(reason)
    %{account_wide?: Regex.match?(~r/you(?:['’]ve| have) hit your|insufficient_quota/iu, text)}
  end
end
