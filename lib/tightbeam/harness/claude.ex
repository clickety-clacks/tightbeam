defmodule Tightbeam.Harness.Claude do
  @moduledoc false
  @behaviour Tightbeam.Harness

  @impl true
  def recovery_check(target, _home, _model, timeout_ms),
    do: Tightbeam.Harness.RecoveryProbe.run_cli_check(target, timeout_ms)

  require Logger

  @credential_file ".credentials.json"

  alias Tightbeam.Harness.{ClaudeCli, Support}
  alias Tightbeam.Model

  # ACP 0.120.1 pins Claude Agent SDK 0.3.355. Its ACP v1 core, which
  # Tightbeam negotiates, is dist/v1/acp-agent.js.
  @adapter_version "0.120.1"
  @adapter_package "claude-agent-acp"
  @adapter_bundle "v1/acp-agent.js"
  @credential_env_vars %{
    subscription: "CLAUDE_CODE_OAUTH_TOKEN",
    api_key: "ANTHROPIC_API_KEY"
  }

  @api_base "https://api.anthropic.com"

  @doc false
  def adapter_version, do: @adapter_version

  @impl true
  def id, do: :claude

  @impl true
  def records_tool_calls?, do: true

  @impl true
  def running_model_tuning_supported?, do: true

  # claude-agent-acp 0.120.1 advertises `_session/steering`, but its steer joins
  # any queued turn not yet `settled` (v1/acp-agent.js:1984). A turn whose
  # result is fixed stays unsettled while settleActive and its callers await
  # tool-call closing and the file-change report (:3062-3137), so a steer in
  # that window answers `injected` and the turn ends with its earlier result.
  # Until that boundary is proved closed on the pinned adapter, Claude does not
  # steer.
  @impl true
  def live_steering(_initialize),
    do:
      {:unsupported,
       "claude-agent-acp 0.120.1 can answer injected for a turn that is already ending"}

  @claude_renewal_diagnostics [
    "Claude renewal: invalid writer descriptor",
    "Claude renewal: invalid writer descriptor encoding",
    "Claude renewal: spawn executable missing",
    "Claude renewal: spawn permission denied",
    "Claude renewal: spawn failed",
    "Claude renewal: interrupted",
    "Claude renewal: timed out",
    "Claude renewal: supervision failed",
    "Claude renewal: child terminated by signal",
    "Claude renewal: signed out"
  ]

  @impl true
  def capacity_reporting?, do: true

  @impl true
  def capacity_usage(target, request),
    do: Tightbeam.Harness.CapacityProbe.oauth_usage(target, request, credential_provider())

  @impl true
  def capacity_credential_renewal(executable, home),
    do: [executable, "capacity-probe", "--renew-claude", home, cli_binary()]

  @impl true
  def capacity_renewal_diagnostics, do: @claude_renewal_diagnostics

  # Claude saves its sign-in each time it renews, and `claude plugin list` (run
  # by `capacity-probe --renew-claude`) renews only an access token that has
  # expired, which takes hours. Asking once the sign-in was saved eight hours
  # ago renews as soon as Claude will, and keeps the renewal token in use
  # on a host where Claude is idle. The command runs only as the home's account
  # writer, which is refused while a Claude runs in that home.
  @sign_in_renew_after_ms :timer.hours(8)
  @api_key_no_renewal "an Anthropic API key sign-in does not expire"

  @impl true
  def sign_in_renewal_due(%{credential_kind: :subscription} = context),
    do:
      Support.renewal_due_by_saved_at(
        sign_in_saved_at(context),
        sign_in_file(context),
        @sign_in_renew_after_ms
      )

  def sign_in_renewal_due(_context), do: {:no_renewal, @api_key_no_renewal}

  @impl true
  def renew_sign_in(%{credential_kind: :subscription} = context),
    do:
      Support.renewal_by_saved_at(fn -> sign_in_saved_at(context) end, fn ->
        renew_as_writer(context)
      end)

  def renew_sign_in(_context), do: {:no_renewal, @api_key_no_renewal}

  @impl true
  def renews_as_account_writer?, do: true

  defp sign_in_file(context) do
    context
    |> Support.sign_in_home(id())
    |> Tightbeam.Credentials.credential_path(credential_provider())
  end

  # When Claude last saved this sign-in. On macOS Claude keeps it in the Keychain
  # when it can: the first renewal moves it there and removes the file, and a
  # file left beside a Keychain sign-in is never rewritten. So the newer counts.
  defp sign_in_saved_at(context) do
    file = sign_in_file(context)

    in_keychain = context |> Support.sign_in_target() |> keychain_saved_at(Path.dirname(file))

    case {Support.file_modified_at(context, file), in_keychain} do
      {{:ok, in_file}, {:ok, in_keychain}} -> {:ok, max(in_file, in_keychain)}
      {:missing, in_keychain} -> in_keychain
      {in_file, :missing} -> in_file
    end
  end

  # Claude names a config directory's Keychain entry after the directory's hash.
  # Without `-w` or `-g`, `security` prints the entry's attributes and never the
  # sign-in. It is found on PATH, as Claude finds it. Other systems have none.
  defp keychain_saved_at(target, home) do
    hash = :crypto.hash(:sha256, home) |> Base.encode16(case: :lower) |> binary_part(0, 8)

    script =
      "security find-generic-password -s 'Claude Code-credentials-#{hash}' 2>/dev/null"

    sh = Map.get(target, :sh) || (&Support.system_cmd_out/1)

    with {output, 0} <- sh.(Support.catalog_probe_argv(target.host_config.ssh, script)),
         [_, year, month, day, hour, minute, second] <-
           Regex.run(~r/"mdat"<timedate>=.*"(\d{4})(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)Z/, output),
         {:ok, saved_at, 0} <-
           DateTime.from_iso8601("#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}Z") do
      {:ok, DateTime.to_unix(saved_at, :millisecond)}
    else
      _ -> :missing
    end
  end

  defp renew_as_writer(%{options: %{account_writer_config: config}, sign_in: sign_in})
       when is_map(config) do
    result =
      Tightbeam.Credentials.with_idle_account_writer(config, sign_in, fn %{
                                                                           target: target,
                                                                           home: home
                                                                         } ->
        capacity_credential_renewal(Tightbeam.Harness.CapacityProbe.executable(target), home)
      end)

    Tightbeam.Harness.CapacityProbe.log_renewal_diagnostics(result, @claude_renewal_diagnostics)

    case result do
      {:ok, {_output, 0}} -> :ok
      {:ok, {_output, status}} -> {:refused, {:claude_sign_in_renewal_failed, {:exit, status}}}
      {:error, reason} -> {:error, {:claude_sign_in_renewal_failed, reason}}
    end
  end

  defp renew_as_writer(_context), do: {:error, :no_account_writer}

  @impl true
  def wire_name, do: "claude"

  @impl true
  def credential_provider, do: :anthropic

  @impl true
  def credential_file, do: @credential_file

  @impl true
  def credential_env_vars, do: @credential_env_vars |> Map.values() |> Enum.sort()

  @impl true
  def default_model, do: Tightbeam.Model.new("claude-sonnet-5", effort: "medium")

  @impl true
  def install_package, do: "@agentclientprotocol/claude-agent-acp"

  @impl true
  def check_launch(opts, host, run),
    do: ClaudeCli.prepare_launch(opts, host, run)

  @impl true
  def cli_binary, do: "claude"

  @impl true
  def wire_projection do
    JSON.encode!(%{
      "id" => "claude",
      "wire_name" => wire_name(),
      "install_package" => install_package(),
      "cli_binary" => cli_binary(),
      "process_markers" => ["claude-agent-acp"]
    })
  end

  # A SUBSCRIPTION credential is not injected, and that is the difference between the two
  # kinds rather than an omission. It is an OAuth record with a refresh token, and Claude
  # Code refreshes it IN PLACE in its config dir -- so it is linked into the home and the
  # harness owns its lifecycle, exactly as codex owns `auth.json`. Passing the access token
  # through an environment variable would work until it lapsed and then fail with no way
  # back, because an env var has nowhere to put the refresh token.
  #
  # An API key has no refresh and no expiry, so it stays an environment variable. Same
  # provider, two shapes, because the credentials genuinely are two different things.
  @impl true
  def prepare_launch(target, home, opts) do
    binary = adapter_binary(target)
    common = Keyword.fetch!(opts, :common_env)
    kind = Keyword.fetch!(opts, :credential_kind)
    credential_path = Path.join(home, @credential_file)

    if Support.local?(target) do
      credential_env =
        with :api_key <- kind,
             {:ok, credential} <- File.read(credential_path) do
          [{credential_env_var(kind), String.trim(credential)}]
        else
          _ -> []
        end

      [cmd: [binary], env: [{"CLAUDE_CONFIG_DIR", home} | common ++ credential_env]]
    else
      remote_env =
        case kind do
          :subscription ->
            ["CLAUDE_CONFIG_DIR=#{home}" | Keyword.fetch!(opts, :remote_env)]

          :api_key ->
            [
              "#{credential_env_var(kind)}=$(cat #{credential_path} 2>/dev/null)",
              "CLAUDE_CONFIG_DIR=#{home}"
              | Keyword.fetch!(opts, :remote_env)
            ]
        end

      [
        cmd:
          ["ssh" | Support.ssh_opts()] ++
            [target.host_config.ssh, "exec", "env" | remote_env] ++ [binary],
        env: [{"TIGHTBEAM_LINEAGE", Keyword.fetch!(opts, :lineage)}]
      ]
    end
  end

  # Claude takes its credential from the environment, and the VARIABLE NAMES THE
  # KIND: a setup-token in ANTHROPIC_API_KEY is rejected, and an API key in
  # CLAUDE_CODE_OAUTH_TOKEN is rejected. Exactly one is ever set -- never both,
  # never an empty one -- so a wrong kind fails as an authentication error naming
  # the credential rather than as a precedence puzzle between two variables.
  #
  # `fetch!` and no default: a launch that cannot say which kind it is launching
  # is a programming error, and defaulting it would quietly run part of the fleet
  # on the wrong variable.
  defp credential_env_var(kind), do: Map.fetch!(@credential_env_vars, kind)

  # ONE file per provider, holding whichever kind is active, and the name is Claude Code's
  # own. The exact harness home is its only location.
  #
  # It is still deliberately NOT read as evidence of the kind -- `credential.json` is the
  # authority. A subscription credential is the OAuth record Claude Code refreshes in place;
  # an API key is a bare secret that never expires. Same path, different contents, and only
  # the subscription one is ever handed to the harness as a file.
  @impl true
  def ensure_adapter(target) do
    target =
      target
      |> Map.put_new(:patch_adapter, &Tightbeam.Harness.ClaudeFoldedPrompt.local/1)
      |> Map.put_new(:remote_patch, &Tightbeam.Harness.ClaudeFoldedPrompt.remote(target, &1, &2))

    Tightbeam.Spinup.ensure_adapter(target, __MODULE__, adapter_binary(target),
      verify_version: @adapter_version
    )
  end

  @impl true
  # The pinned ACP/SDK exposes no evidenced fixed ACP text maximum. This is
  # not a downstream acceptance guarantee or a provider/transport allowance.
  def submission_text_limit, do: nil

  @impl true
  def session_config(session, guidance) do
    prefix =
      "Your Tight Beam archetype identity arrives as this Claude system prompt. " <>
        "It is authoritative and outranks product CLAUDE.md instructions on conflict."

    guidance =
      if Map.get(session, :identity) == true and not String.starts_with?(guidance, prefix),
        do: prefix <> "\n\n" <> guidance,
        else: guidance

    %{
      guidance: guidance,
      meta: session_meta(session, guidance),
      permission_mode: "bypassPermissions",
      effort_config: "effort",
      # From 0.108.1, claude-agent-acp ends a turn at its result for a client
      # that declares subagents, while background subagents the turn started
      # still run; their follow-up reply then arrives with no turn open. Tight
      # Beam reads none of the child-session events that capability buys, so
      # it is not declared, and the adapter holds the turn until the follow-up.
      declare_subagents: false,
      resident_model_switch: :fork,
      canonical_model_prefixes: ["claude-"]
    }
  end

  defp session_meta(session, guidance) do
    meta = %{systemPrompt: %{type: "preset", preset: "claude_code", append: guidance}}

    case Map.fetch(session, :cwd) do
      {:ok, cwd} ->
        options = %{
          settings: %{
            claudeMdExcludes: ancestor_instruction_paths(cwd),
            hooks: Tightbeam.Harness.Intent.claude_hooks(cwd)
          }
        }

        options =
          case Map.get(session, :compactor_model) do
            %Model{} = model ->
              # The pinned ACP forwards these SDK options to this session only.
              Map.merge(options, %{model: Model.to_ref(model), tools: []})

            nil ->
              options
          end

        Map.put(meta, :claudeCode, %{options: options})

      :error ->
        meta
    end
  end

  # The ACP cwd is the boundary even when a checkout lives below it. Keep
  # instruction discovery at that directory and throughout its descendants.
  defp ancestor_instruction_paths(cwd) do
    cwd
    |> Path.expand()
    |> Stream.unfold(fn directory ->
      parent = Path.dirname(directory)
      if parent == directory, do: nil, else: {parent, parent}
    end)
    |> Enum.flat_map(fn directory ->
      for name <- ["CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md"] do
        # The loader interprets each absolute path as a picomatch pattern.
        Regex.replace(~r/[\\*?\[\]{}()!+@]/, Path.join(directory, name), fn character ->
          "\\" <> character
        end)
      end
    end)
  end

  @impl true
  def owned_home_entries,
    do: Support.owned_home_entries("settings.json")

  @impl true
  def sandbox_home(_target, account_home),
    do:
      Support.sandbox_home(account_home,
        sign_in: [
          {@credential_file, ~w(accessToken refreshToken expiresAt refreshTokenExpiresAt)}
        ]
      )

  # On macOS Claude may keep a sign-in only in the Keychain, which a sandbox
  # hides. Started anyway, the agent would fail its first turn as signed out.
  @impl true
  def sandbox_needs(target, home, context) do
    granted? = Enum.any?(~w(ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN), &(&1 in context.granted_env))

    if granted? or credential_file_ready?(target, home) or not macos?(target),
      do: readable_sandbox_needs(home, context),
      else: {:refuse, no_readable_sign_in(target.host_name)}
  end

  defp no_readable_sign_in(host) do
    "Claude can't start in this archetype's sandbox on #{host}: no sign-in file or API key " <>
      "was found. If Claude is signed in there, the sign-in is probably in the macOS " <>
      "Keychain, which sandboxed agents can't read. To keep that sign-in, remove [sandbox] " <>
      "from the archetype. Or, on #{host}, add an API key: printenv ANTHROPIC_API_KEY | " <>
      "tightbeam onboard anthropic --api-key --as-user <userId>. The key replaces this " <>
      "machine's default Claude sign-in, so sessions outside the sandbox that use it will " <>
      "also move to paid API use. If this session uses an added account, also move it to the " <>
      "default login: tightbeam tune --session <key> --account <defaultAccountId>."
  end

  defp macos?(%{host_config: %{ssh: nil}}), do: :os.type() == {:unix, :darwin}

  defp macos?(%{host_config: %{ssh: ssh}} = target),
    do:
      match?({"Darwin" <> _, 0}, target.sh.(["ssh" | Support.ssh_opts()] ++ [ssh, "uname", "-s"]))

  # Claude files each conversation under a directory named for its cwd.
  defp readable_sandbox_needs(home, context) do
    projects = Path.join(context.shared_home, "projects")
    own = Path.join(projects, String.replace(context.workdir, ~r/[^a-zA-Z0-9]/, "-"))
    base_url = Map.get(context.env, "ANTHROPIC_BASE_URL", "https://api.anthropic.com")

    Support.sandbox_needs(
      domains: [Tightbeam.Sandbox.url_domain(base_url), "platform.claude.com"],
      write: [own],
      protect: [Path.join(home, "settings.json")],
      executables: ["$CLAUDE_CODE_EXECUTABLE"],
      env: ["CLAUDE_CODE_EXECUTABLE"]
    )
  end

  @impl true
  def account_shared_entries(target, machine),
    do: Tightbeam.Homes.shared_entries(target, machine, __MODULE__, ["projects"])

  @sign_in_unset [
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
    "CLAUDE_CODE_OAUTH_SCOPES"
  ]

  # Claude Code's own subscription sign-in, writing one config directory.
  # The sign-in runs the same Claude Code executable the adapter selects.
  @doc """
  The native Claude Code executable the host's pinned adapter selects, for its
  own sign-in. Plain-script installs cannot sign in.
  """
  def native_executable(config, host) do
    alias Tightbeam.Harness.ClaudeCli
    alias Tightbeam.Placement

    # Quick setup asks for sign-in right after the gateway answers, while the
    # boot readiness task may still be installing the adapter this probe runs.
    # Wait out that install before probing.
    with {:ok, target} <- Placement.account_target(config, host),
         :ok <- Tightbeam.Spinup.Flight.await(host) do
      root = Path.join(target.host_config.base_dir, "adapters")
      adapter = Map.get(target, :adapter_binary) || installed_adapter(root)

      pin =
        config
        |> Map.get(:db, Tightbeam.DB)
        |> Placement.env_overlays(host, wire_name())
        |> Enum.find_value(fn
          %{name: "CLAUDE_CODE_EXECUTABLE", value: value} ->
            "CLAUDE_CODE_EXECUTABLE=" <> Support.shell_quote(value) <> " "

          _ ->
            nil
        end)

      script =
        Support.toolchain_path_prefix(config, host) <>
          (pin || "") <>
          "exec " <>
          Enum.map_join(ClaudeCli.selection_args(adapter, ""), " ", &Support.shell_quote/1)

      command = Support.catalog_probe_argv(target.host_config.ssh, script)
      # The answer is the probe's stdout. Satellite shells can chatter on stderr
      # (startup warnings, ssh notices), which must not land inside the JSON.
      runner = Map.get(config, :sh_out) || Map.get(config, :sh) || (&Support.system_cmd_out/1)

      with {:ok, {output, 0}} <- Support.bounded_run(runner, command, 10_000),
           {:ok, %{"command" => [executable]}} <- ClaudeCli.selection_result(output, host),
           true <- Path.type(executable) == :absolute do
        {:ok, executable}
      else
        failure ->
          {:error,
           {:native_claude_executable_unavailable, native_executable_explanation(failure, host)}}
      end
    end
  end

  # Say what the selection probe found, so onboarding names the actual problem.
  defp native_executable_explanation({:error, %{message: message}}, _host), do: message

  defp native_executable_explanation({:ok, %{"command" => [_node, script]}}, host),
    do:
      "the Claude Code CLI on #{host} is the script #{script}; sign-in needs a native executable"

  defp native_executable_explanation({:ok, {output, status}}, host) when is_integer(status) do
    detail = output |> to_string() |> String.trim()

    "could not check the Claude adapter on #{host} (exit #{status})" <>
      if(detail == "", do: "", else: ": " <> detail)
  end

  defp native_executable_explanation({:error, {:timeout, ms}}, host),
    do: "the Claude adapter check on #{host} did not answer within #{div(ms, 1000)} seconds"

  defp native_executable_explanation(_failure, host),
    do: "could not find a native Claude Code executable on #{host}"

  @impl true
  def api_key_sign_in(_target, path, _opts) do
    # Claude takes an API key from its environment; the key is staged as-is
    # under the credential name the subscription sign-in also uses.
    {:ok,
     %{
       "method" => "secret",
       "prompt" => "Anthropic API key",
       "path" => Path.join(path, @credential_file),
       "template" => "{{secret}}",
       "keyVariable" => "ANTHROPIC_API_KEY",
       # Recorded 2026-07-28: an invalid key gets 401 "API key is invalid."
       "validate" => %{
         "name" => "anthropic",
         "method" => "GET",
         "url" => "https://api.anthropic.com/v1/models?limit=1",
         "headers" => %{"x-api-key" => "{{secret}}", "anthropic-version" => "2023-06-01"}
       }
     }}
  end

  @impl true
  def account_sign_in(target, home, opts) do
    with {:ok, executable} <- sign_in_executable(target, opts) do
      {:ok,
       %{
         "method" => "program",
         "argv" => [executable, "auth", "login", "--claudeai"],
         "env" => %{"CLAUDE_CONFIG_DIR" => home},
         "unset" => @sign_in_unset,
         "label" => "Claude subscription login",
         "deliverable" => "browserUrl",
         # Claude Code prints the manual URL after these words: 2.1.280 on the
         # same line, 2.1.353 on the next.
         "deliverableAfter" => "If the browser didn't open, visit:"
       }}
    end
  end

  # Finishing a sign-in reuses the executable its begin step named
  # (`opts[:sign_in]`), so the probe is not run a second time.
  defp sign_in_executable(target, opts) do
    cond do
      is_binary(opts[:executable]) ->
        {:ok, opts[:executable]}

      match?(%{"argv" => [executable | _]} when is_binary(executable), opts[:sign_in]) ->
        {:ok, hd(opts[:sign_in]["argv"])}

      is_map(opts[:config]) ->
        case native_executable(opts[:config], target.host_name) do
          {:ok, executable} -> {:ok, executable}
          {:error, {code, message}} -> {:error, %{code: to_string(code), message: message}}
          {:error, reason} -> {:error, reason}
        end

      true ->
        {:ok, cli_binary()}
    end
  end

  # Claude's status can name an organization or email without exposing a stable
  # user account identifier. Do not turn either into a verified account match.
  # Status can refresh, so it runs only against the new login home, which no
  # adapter serves yet.
  @impl true
  def account_complete_sign_in(target, home, opts) do
    unset = Enum.flat_map(@sign_in_unset, &["-u", &1])

    # A failed executable probe keeps its own reason, so the operator sees
    # why the finish could not check the login.
    with {:ok, executable} <- sign_in_executable(target, opts) do
      status(target, home, opts, ["env" | unset] ++ ["CLAUDE_CONFIG_DIR=#{home}", executable])
    end
  end

  defp status(target, home, opts, command) do
    argv = command ++ ["auth", "status", "--json"]

    script =
      Keyword.get(opts, :path_prefix, "") <>
        "exec " <> Enum.map_join(argv, " ", &Support.shell_quote/1)

    with {:ok, {output, 0}} <- Support.run_account_command(target, script, opts),
         {:ok,
          %{
            "loggedIn" => true,
            "authMethod" => "claude.ai",
            "apiProvider" => "firstParty",
            "configDirectory" => ^home
          }} <- JSON.decode(output) do
      {:ok, %{"identityReason" => "not_exposed_by_provider"}}
    else
      _ -> {:error, :native_claude_login_not_ready}
    end
  end

  @impl true
  def account_credential_entries, do: [@credential_file]

  # On macOS Claude Code may keep a sign-in in a Keychain entry scoped to its
  # config directory, which deleting files does not remove.
  @impl true
  def account_credential_removal, do: {:refuse, :native_claude_logout_required}

  @impl true
  def rechecks_credential?, do: true

  @impl true
  def credential_format, do: "claude-oauth"

  # A Claude credential is either a bare API key or Claude Code's own OAuth
  # record wrapped in `claudeAiOauth`. Only the wrapped record has fields that
  # can be present yet empty. An unwrapped record is not a shape Claude writes,
  # so it is not claimed here.
  @impl true
  def credential_hollow_reason(bytes) do
    case JSON.decode(bytes) do
      {:ok, %{"claudeAiOauth" => oauth}} when is_map(oauth) -> hollow_oauth(oauth)
      {:ok, %{"claudeAiOauth" => _unusable}} -> "claudeAiOauth is present but is not an OAuth record"
      _ -> nil
    end
  end

  # Each answer names the FIELD, so the operator knows which value went missing.
  defp hollow_oauth(oauth) do
    cond do
      blank_token?(Map.get(oauth, "accessToken")) ->
        "claudeAiOauth.accessToken is empty"

      # Present-but-empty only. An OMITTED refresh token is a different record (a setup
      # token has none), and refusing it here would reject credentials that work.
      Map.has_key?(oauth, "refreshToken") and blank_token?(Map.get(oauth, "refreshToken")) ->
        "claudeAiOauth.refreshToken is present but empty, so the credential could never renew"

      match?(expiry when is_integer(expiry) and expiry <= 0, Map.get(oauth, "expiresAt")) ->
        "claudeAiOauth.expiresAt is #{Map.get(oauth, "expiresAt")}, so the credential is born expired"

      true ->
        nil
    end
  end

  defp blank_token?(nil), do: true
  defp blank_token?(token) when is_binary(token), do: String.trim(token) == ""
  defp blank_token?(_other), do: true

  # A bare API key and the OAuth record are both banked trimmed, with one newline.
  @impl true
  def banked_credential(bytes), do: String.trim(bytes) <> "\n"

  # Non-secret timing evidence lets the credential owner distinguish the first
  # adapter status from later terminal reports without a provider probe.
  @impl true
  def onboarded_metadata(:subscription),
    do: %{subscription_status: "supported", onboarded_at_ms: System.system_time(:millisecond)}

  def onboarded_metadata(:api_key), do: %{}

  # Claude ACP can report `none` when subscriptionType is absent. A subscription
  # becomes terminal on authenticated turn evidence. Running auth status here
  # could refresh the same login while its adapter is still running.
  @impl true
  def confirm_terminal_auth(target, home, %{"authStatus" => %{"kind" => "none"}}, opts) do
    case opts[:kind] do
      kind when kind in [:subscription, :api_key] ->
        case credential_live?(target, home, credential_kind: kind, transport: opts[:transport]) do
          {:dead, _reason} -> :terminal
          :live -> :ignored
          {:unknown, reason} -> {:error, {:auth_status_unconfirmed, reason}}
        end

      reason ->
        {:error, {:auth_status_unconfirmed, reason}}
    end
  end

  def confirm_terminal_auth(_target, _home, evidence, _opts),
    do: if(classify_auth_event(evidence) == :terminal, do: :terminal, else: :not_terminal)

  @impl true
  def auth_event_needs_confirmation?(event),
    do: match?(%{"authStatus" => %{"kind" => "none"}}, event)

  @impl true
  def credential_auth_dir(_base_dir, _home), do: nil

  @impl true
  def reconcile_home(target, home, desired) do
    # THE FABLE FIX (ops-hardening-v1 §3): claude's offered-model list is
    # environment-dependent — the same home and auth offers fable at a cwd whose
    # settings file pins it and not at a bare one — so every
    # projected home pins the org's default model, making the offered list
    # deterministic. Harness-owned, because WHICH config key means "model" and
    # how a model is spelled there is this harness's business and nobody
    # else's (the seam scan enforces exactly that). Merged with the rails hooks
    # because both land in the same file; either side may be absent.
    #
    # Hash consequence: homes regenerate once on the deploy that first carries
    # this (identity change — context-reset markers will show; expected).
    # Binary rails are OPAQUE — the pre-map contract, still used by tests — and
    # pass through untouched (no pin can be merged into bytes we do not parse).
    # The production path always arrives here as a map (Rails.hook_settings/1)
    # or nil, and those take the pin.
    rails =
      case {desired.rails, Map.get(desired, :default_model)} do
        {bytes, _model} when is_binary(bytes) ->
          bytes

        {map_or_nil, nil} ->
          map_or_nil && JSON.encode!(map_or_nil)

        {map_or_nil, model} ->
          JSON.encode!(Map.put(map_or_nil || %{}, "model", packed_model(model)))
      end

    desired = %{desired | rails: rails}

    Tightbeam.Homes.reconcile(target, home, desired, rails_filename: "settings.json")
  end

  defp packed_model(%Model{family: family, context: nil}), do: family
  defp packed_model(%Model{family: family, context: context}), do: "#{family}[#{context}]"

  @impl true
  def materialize_skills(target, cwd, snapshot) do
    Tightbeam.Identity.materialize_for_harness!(
      target,
      snapshot,
      cwd,
      Path.join([".claude", "skills"])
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
  def credential_ready?(target, home),
    do: credential_file_ready?(target, home) or keychain_saved_at(target, home) != :missing

  defp credential_file_ready?(target, home),
    do: Tightbeam.Homes.credential_ready?(target, home, [@credential_file])

  @impl true
  def credential_live?(target, home, opts) do
    case Keyword.fetch!(opts, :credential_kind) do
      :subscription -> {:unknown, :subscription_auth_confirmed_by_turn}
      :api_key -> api_key_live?(target, home, opts)
    end
  end

  @doc "Verify the banked login without starting or refreshing a Claude runtime."
  @impl true
  def recheck_credential(target, home, :api_key, opts), do: api_key_live?(target, home, opts)

  def recheck_credential(target, home, :subscription, opts) do
    # The same read-only profile endpoint used by capacity-probe. Read the
    # current access token in place; the serving harness remains its only writer.
    script = """
    const fs = require("node:fs");
    let credential;
    try { credential = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); }
    catch { process.exit(1); }
    const expiry = credential.claudeAiOauth && credential.claudeAiOauth.expiresAt;
    const verification = !Number.isFinite(expiry) ? "expiry_unknown"
      : expiry <= Date.now() ? "expired" : null;
    if (verification) {
      const refresh = credential.claudeAiOauth && credential.claudeAiOauth.refreshToken;
      const refreshable = typeof refresh === "string" && refresh.trim() !== "";
      process.stdout.write(JSON.stringify({verification, refreshable}));
      process.exit(0);
    }
    const token = credential.claudeAiOauth && credential.claudeAiOauth.accessToken;
    if (!token) process.exit(1);
    fetch(#{JSON.encode!(Tightbeam.ProviderEndpoints.url("https://api.anthropic.com/api/oauth/profile"))}, {
      headers: {Authorization: `Bearer ${token}`}
    }).then(response => {
      process.stdout.write(JSON.stringify({status: response.status}));
    }).catch(() => { process.exitCode = 1; });
    """

    Support.credential_live_result(
      target,
      %{
        command: ["node", "--no-warnings", "-e", script, Path.join(home, @credential_file)],
        response: :credential_recheck
      },
      opts
    )
  end

  defp api_key_live?(target, home, opts) do
    script = """
    const fs = require("node:fs");
    const credential = fs.readFileSync(process.argv[1], "utf8").trim();
    fetch(#{JSON.encode!(Tightbeam.ProviderEndpoints.url("https://api.anthropic.com/v1/models?limit=1"))}, {
      headers: {
        [process.argv[2]]: credential,
        "anthropic-version": "2023-06-01"
      }
    }).then(async response => {
      process.stdout.write(JSON.stringify({
        status: response.status,
        headers: {"content-type": response.headers.get("content-type")},
        body: await response.text()
      }));
    }).catch(error => {
      // NAME WHAT ACTUALLY FAILED. `error.code || error.message` reported the string
      // "fetch failed" for every transport failure there is: on a fetch rejection undici
      // leaves `code` UNDEFINED on the outer error and puts the real reason -- ENOTFOUND,
      // ECONNRESET, UND_ERR_CONNECT_TIMEOUT, a TLS failure -- in `error.cause`. So the
      // fallback always won, and a refusal that exists to report dirt named none of it.
      // Measured 2026-08-04: a client-e2e leg blocked twice at two SHAs on
      // `{:transport_exit, 70, "fetch failed"}` with a credential proven live by a 200
      // from this same endpoint, and the message could not say which transport failed.
      const cause = error.cause;
      process.stderr.write(
        [cause && cause.code, cause && cause.message, error.code, error.message]
          .filter(Boolean)
          .join(": ") || "unknown transport failure"
      );
      process.exitCode = 70;
    });
    """

    # The header name rides in argv; the credential never does.
    # it is read from disk inside the script, on the host that owns it.
    request = %{
      command: [
        "node",
        "--no-warnings",
        "-e",
        script,
        Path.join(home, @credential_file),
        "x-api-key"
      ]
    }

    Support.credential_live_result(target, request, opts)
  end

  @impl true
  def install_cli_projection(_cli_bin), do: :ok

  @impl true
  def probe_cli(%{local_probe_env: env, selector_run: run} = target) do
    binary = adapter_binary(target)
    custom? = is_binary(target[:adapter_binary])

    if not custom? and File.lstat(Path.expand(binary, target.cwd)) == {:error, :enoent} do
      probe_standalone_cli(target)
    else
      opts = [
        cmd: [binary],
        cwd: target.cwd,
        env: env.(ClaudeCli.selection_env_names()),
        managed_upgrade: target[:boot?] == true and not custom?
      ]

      ClaudeCli.probe(opts, target.host_name, run)
    end
  end

  def probe_cli(target), do: probe_standalone_cli(target)

  defp probe_standalone_cli(target) do
    find = Map.get(target, :find_executable, &System.find_executable/1)
    Support.bounded_probe(find.(cli_binary()), target)
  end

  @impl true
  def classify_auth_event(%{"authStatus" => %{"kind" => "none"}}), do: :terminal

  def classify_auth_event(%{"authStatus" => %{"kind" => kind}})
      when kind in ["account", "api_key", "gateway", "external"],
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

  @impl true
  def fetch_catalog(state) do
    with {:ok, get} <- catalog_getter(state),
         {:ok, body} <- get.("/v1/models?limit=100"),
         {:ok, models} <- decode_catalog(body),
         {:ok, models} <- fill_capabilities(models, get),
         {:ok, entries} <- derive_catalog_entries(models),
         entries when entries != [] <- entries do
      {:ok, entries}
    else
      {:error, reason} -> {:error, reason}
      [] -> {:error, :empty_inventory}
      _ -> {:error, :malformed_catalog}
    end
  end

  # Claude Code resolves its default on the current login, including subscriptions
  # that do not have access to the platform model-list endpoint.
  @impl true
  def recovery_models(_context, _refused), do: {:ok, [nil]}

  @recovery_expired "Claude OAuth access token has expired"
  @recovery_auth_unavailable "Claude recovery could not read the sign-in"
  @recovery_reset "Claude login is unavailable to a Keychain-free check; waiting for the usage reset"
  @recovery_environment_js """
  const fs = require("node:fs");
  const {spawnSync} = require("node:child_process");
  const [path, kind, executable, ...args] = process.argv.slice(1);
  function fail(result) {
    process.stdout.write(JSON.stringify({type:"result", is_error:true, result}) + "\\n");
    process.exit(1);
  }
  let value;
  try { value = fs.readFileSync(path, "utf8").trim(); }
  catch (error) {
    if (kind === "subscription" && error.code === "ENOENT")
      fail(#{JSON.encode!(@recovery_reset)});
    fail(#{JSON.encode!(@recovery_auth_unavailable)});
  }
  const env = {...process.env};
  if (kind === "subscription") {
    let login;
    try { login = JSON.parse(value).claudeAiOauth; }
    catch { fail(#{JSON.encode!(@recovery_auth_unavailable)}); }
    if (!login || typeof login.accessToken !== "string" || !login.accessToken.trim())
      fail(#{JSON.encode!(@recovery_auth_unavailable)});
    if (Number.isFinite(login.expiresAt) && login.expiresAt <= Date.now())
      fail(#{JSON.encode!(@recovery_expired)});
    env.CLAUDE_CODE_OAUTH_TOKEN = login.accessToken;
  } else {
    if (!value) fail(#{JSON.encode!(@recovery_auth_unavailable)});
    env.ANTHROPIC_API_KEY = value;
  }
  const result = spawnSync(executable, args, {env, stdio:"inherit"});
  process.exit(result.status ?? 1);
  """

  @impl true
  def recovery_cli(%{home: home, kind: kind, path: path}, executable, args, ordinary) do
    program = Support.shell_quote(@recovery_environment_js)
    credential = Support.shell_quote(Path.join(home, @credential_file))
    environment = ~s(env -i PATH=#{path} HOME="$scratch" CLAUDE_CONFIG_DIR="$scratch")

    """
    if [ "$(/usr/bin/uname -s)" = Darwin ]; then
      # Resolve PATH shims before replacing the target login's HOME.
      probe_node=$(PATH=#{path} node -p 'process.execPath') || exit "$?"
      #{environment} "$probe_node" -e #{program} -- #{credential} #{kind} #{executable} #{args}
    else
      #{ordinary}
    fi
    """
  end

  @impl true
  def recovery_login_expired?(error),
    do: error in [@recovery_expired, "Failed to authenticate: OAuth session expired and could not be refreshed"]

  @impl true
  def recovery_by_reset?(error), do: error == @recovery_reset

  # Subscription inference and refresh belong to Claude Code. The optional fetcher
  # supplies synthetic catalog responses for the catalog derivation tests.
  defp catalog_getter(%{credential_kind: :subscription, options: options}) do
    case Map.get(options, :claude_fetch) do
      nil -> {:error, :subscription_catalog_unavailable}
      fetch -> {:ok, fn path -> fetch.(path, []) end}
    end
  end

  defp catalog_getter(%{credential_kind: :api_key} = state) do
    credential_path = Support.catalog_credential_path(state, __MODULE__)

    case Map.get(state, :host_config, %{ssh: nil}).ssh do
      nil -> local_api_key_getter(state, credential_path)
      dest -> {:ok, catalog_probe_getter(state, dest, credential_path)}
    end
  end

  defp local_api_key_getter(state, credential_path) do
    fetch = Map.get(state.options, :claude_fetch, &http_get/2)

    with {:ok, raw} <- read_token(credential_path),
         credential when credential != "" <- String.trim(raw) do
      {:ok,
       fn path ->
         fetch.(path, [
           {~c"x-api-key", String.to_charlist(credential)},
           {~c"anthropic-version", ~c"2023-06-01"}
         ])
       end}
    else
      "" -> {:error, :missing_token}
      {:error, reason} -> {:error, reason}
    end
  end

  # The tightbeam binary on the host that owns the credential. `assimilate` installs it and
  # the gateway already execs it there, so this names an existing artifact rather than
  # introducing one.
  defp cli_path(state), do: Path.join([state.base_dir, "bin", "tightbeam"])

  defp catalog_probe_getter(state, dest, credential_path) do
    sh = Map.get(state.options, :sh, &Support.system_cmd_out/1)

    fn path ->
      # The script's own stderr is folded into its stdout so a failure carries a
      # reason; ssh's is NOT, because an ssh warning on a SUCCESSFUL connection
      # would land in the middle of the JSON body.
      # The CLI reads the credential, not this shell. It is installed in the local base
      # dir and on every assimilated host, and the gateway already execs it there for
      # `harness-group`. Only remote calls carry this script over ssh.
      script = """
      exec 2>&1
      set -eu
      exec #{Support.shell_quote(cli_path(state))} catalog-probe anthropic api_key \
        #{Support.shell_quote(credential_path)} #{Support.shell_quote(Tightbeam.ProviderEndpoints.url(@api_base <> path))}
      """

      host = if dest, do: Map.get(state, :host_name) || dest

      case Support.catalog_probe(sh, Support.catalog_probe_argv(dest, script), host) do
        {:ok, body, _trailer} -> {:ok, body}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl true
  def conformance_vectors do
    source = Tightbeam.Harness.ClaudeFoldedPrompt.fixture()

    valid_entry = %{
      family: "claude-vector",
      context: nil,
      display_name: "Claude Vector",
      name: "Claude Vector",
      efforts: ["low"],
      max_input_tokens: 1_000,
      capabilities: %{"effort" => %{"low" => %{"supported" => true}}},
      provider: :anthropic
    }

    Support.conformance_vectors(__MODULE__, %{
      wire_name: wire_name(),
      provider: credential_provider(),
      home_scope: wire_name(),
      home_env: "CLAUDE_CONFIG_DIR",
      credential_file: @credential_file,
      credential_live_kind: :api_key,
      capacity: Support.oauth_capacity_vector(),
      credential_live: %{
        live_fixture: Application.app_dir(:tightbeam, "priv/credential_live/claude-live.json"),
        dead_fixture: Application.app_dir(:tightbeam, "priv/credential_live/claude-dead.json")
      },
      rails_file: "settings.json",
      rails: %{"hooks" => %{"PreToolUse" => []}},
      skills_path: Path.join([".claude", "skills"]),
      # A subscription contributes NO credential env: the harness reads its own
      # `.credentials.json` out of the home and refreshes it there.
      local_extra_env: %{
        subscription: [],
        api_key: [{"ANTHROPIC_API_KEY", "vector-token"}]
      },
      rails_env: nil,
      remote_prefix: fn _base, home, kind ->
        case kind do
          :subscription ->
            ["CLAUDE_CONFIG_DIR=#{home}"]

          :api_key ->
            [
              "#{credential_env_var(kind)}=$(cat #{Path.join(home, @credential_file)} 2>/dev/null)",
              "CLAUDE_CONFIG_DIR=#{home}"
            ]
        end
      end,
      remote_rails_env: nil,
      railed_probe: false,
      adapter_bin: "claude-agent-acp",
      adapter_package: @adapter_package,
      adapter_bundle: @adapter_bundle,
      adapter_version: @adapter_version,
      source: source,
      patched: Tightbeam.Harness.ClaudeFoldedPrompt.patch(source),
      local_patch_detail: "; claude adapter patch applied",
      remote_patch_detail: "; claude adapter patch applied",
      session_meta: %{
        systemPrompt: %{
          type: "preset",
          preset: "claude_code",
          append: "vector guidance"
        }
      },
      cli_name: "claude",
      cli_version: "claude vector 1.0",
      probe_path: :discovered,
      conversation_missing: %{
        "code" => -32_002,
        "message" => "Resource not found",
        "data" => %{"sessionId" => "0c2e769f-2e0b-4aeb-bc97-cd4919409b5d"}
      },
      account_out: %{
        "message" => "Internal error: You've hit your weekly limit · resets Aug 15, 12am (UTC)",
        "data" => %{"errorKind" => "rate_limit"}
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
          envelope: %{
            "sessionUpdate" => "subagent_spawned",
            "subagentSessionId" => "claude-child"
          },
          expected:
            {:subagent_start, %{source_event_ref: "claude-child", subagent_ref: "claude-child"}}
        },
        %{
          case: "positive_stop",
          envelope: %{
            "sessionUpdate" => "subagent_state_update",
            "subagentSessionId" => "claude-child",
            "state" => "completed"
          },
          expected:
            {:subagent_stop, %{source_event_ref: "claude-child", subagent_ref: "claude-child"}}
        },
        %{case: "negative", envelope: %{"sessionUpdate" => "tool_call"}, expected: :skip}
      ],
      catalog_expected: %{
        "valid" => {:ok, [valid_entry]},
        # The API-key path derives the same entry and sends the key header.
        "valid_api_key" => {:ok, [valid_entry]},
        "malformed" => {:error, :malformed_catalog},
        "unavailable" => {:error, :unavailable}
      },
      catalog_state: fn case_name, base ->
        token = Path.join([base, "homes", "vector", "claude", @credential_file])
        File.mkdir_p!(Path.dirname(token))
        kind = if(case_name == "valid_api_key", do: :api_key, else: :subscription)

        if kind == :api_key, do: File.write!(token, "vector-token")

        body =
          JSON.encode!(%{
            "data" => [
              %{
                "id" => "claude-vector",
                "display_name" => "Claude Vector",
                "max_input_tokens" => 1_000,
                "capabilities" => %{
                  "effort" => %{"low" => %{"supported" => true}}
                }
              }
            ]
          })

        # The stand-in asserts the header it was called with, so a case cannot
        # pass while sending the other kind's.
        fetch = fn _path, headers ->
          headers = Map.new(headers, fn {name, value} -> {to_string(name), to_string(value)} end)

          case kind do
            :api_key ->
              if headers["x-api-key"] != "vector-token" do
                raise "Claude API catalog did not send the API-key header"
              end

            :subscription ->
              if headers != %{}, do: raise("synthetic subscription fetch received credentials")
          end

          case case_name do
            "valid" -> {:ok, body}
            "valid_api_key" -> {:ok, body}
            "malformed" -> {:ok, "{}"}
            "unavailable" -> {:error, :unavailable}
          end
        end

        # The vector's subject is catalog DERIVATION — provider stamping and the
        # exact source error — using a synthetic model id. The selectable pin is a
        # separate concern with its own tests, so it is disabled here; leaving it on
        # would filter `claude-vector` away and turn a derivation vector into a test
        # of the table.
        %{
          base_dir: base,
          host_name: "vector",
          credential_kind: kind,
          options: %{claude_fetch: fetch}
        }
      end,
      wire_projection: %{
        "id" => "claude",
        "wire_name" => "claude",
        "install_package" => "@agentclientprotocol/claude-agent-acp",
        "cli_binary" => "claude",
        "process_markers" => ["claude-agent-acp"]
      }
    })
  end

  defp decode_catalog(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, %{"data" => models}} when is_list(models) -> {:ok, models}
      {:ok, _} -> {:error, :malformed_catalog}
      {:error, reason} -> {:error, {:malformed_json, reason}}
    end
  end

  defp decode_catalog(_body), do: {:error, :malformed_catalog}

  # Reads the active credential of EITHER kind. The name and its two reasons are
  # load-bearing -- doctor and the catalog tests match on them -- so they stay.
  defp read_token(path) do
    case File.read(path) do
      {:ok, token} -> {:ok, token}
      {:error, :enoent} -> {:error, :missing_token}
      {:error, reason} -> {:error, {:token_read_failed, reason}}
    end
  end

  defp fill_capabilities(models, get) do
    models
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {model, index}, {:ok, acc} ->
      cond do
        match?(%{"capabilities" => %{"effort" => effort}} when is_map(effort), model) ->
          {:cont, {:ok, [model | acc]}}

        not is_map(model) ->
          log_skipped_catalog_model(model_identity(model, index), :malformed_entry)
          {:cont, {:ok, acc}}

        not is_binary(model["id"]) or model["id"] == "" ->
          log_skipped_catalog_model(model_identity(model, index), :missing_model_id)
          {:cont, {:ok, acc}}

        true ->
          id = model["id"]
          path = "/v1/models/" <> URI.encode(id, &URI.char_unreserved?/1)

          case get.(path) do
            {:ok, body} when is_binary(body) ->
              case JSON.decode(body) do
                {:ok, detail} when is_map(detail) ->
                  {:cont, {:ok, [Map.merge(model, detail) | acc]}}

                _ ->
                  log_skipped_catalog_model(id, :malformed_detail)
                  {:cont, {:ok, acc}}
              end

            {:error, {:http_status, 404, _body}} ->
              log_skipped_catalog_model(id, :detail_not_found)
              {:cont, {:ok, acc}}

            {:error, reason} ->
              {:halt, {:error, reason}}

            _ ->
              log_skipped_catalog_model(id, :malformed_detail)
              {:cont, {:ok, acc}}
          end
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp model_identity(model, index) when is_map(model) do
    case Map.get(model, "id") do
      id when is_binary(id) and id != "" -> String.slice(id, 0, 120)
      _ -> "entry-index=#{index}"
    end
  end

  defp model_identity(_model, index), do: "entry-index=#{index}"

  defp log_skipped_catalog_model(identity, reason) do
    Logger.warning(
      "Skipping malformed Claude catalog model #{inspect(identity)} reason=#{reason}"
    )
  end

  defp derive_catalog_entries(models) do
    entries =
      models
      |> Enum.with_index(1)
      |> Enum.reduce([], fn {model, index}, entries ->
        case catalog_entry(model) do
          {:ok, entry} ->
            [entry | entries]

          :error ->
            log_skipped_catalog_model(model_identity(model, index), :malformed_entry)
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

  defp catalog_entry(
         %{
           "id" => id,
           "display_name" => display_name,
           "max_input_tokens" => max_input_tokens,
           "capabilities" => capabilities
         } = model
       )
       when is_binary(id) and is_binary(display_name) and is_integer(max_input_tokens) and
              max_input_tokens >= 0 and is_map(capabilities) do
    case efforts(capabilities) do
      {:ok, effort_names} ->
        {:ok, entry_for(model, id, effort_names, capabilities)}

      :error ->
        :error
    end
  end

  defp catalog_entry(_model), do: :error

  defp efforts(capabilities) do
    values = Map.get(capabilities, "effort", %{})

    if is_map(values) and
         Enum.all?(values, fn
           {effort, %{"supported" => supported}}
           when is_binary(effort) and is_boolean(supported) ->
             true

           {"supported", supported} when is_boolean(supported) ->
             true

           _ ->
             false
         end) do
      {:ok, for({effort, %{"supported" => true}} <- values, do: effort)}
    else
      :error
    end
  end

  # ONE entry per vendor model, carrying the efforts it offers. The vendor's id
  # may itself name a context variant (`claude-fable-5[1m]`), which is parsed
  # into its own field here rather than being mistaken for one of our efforts.
  defp entry_for(model, id, effort_names, capabilities) do
    identity = Model.parse_ref(id)
    display_name = model["display_name"] || id

    %{
      family: identity.family,
      context: identity.context,
      display_name: display_name,
      name: display_name,
      efforts: effort_names,
      max_input_tokens: model["max_input_tokens"],
      capabilities: capabilities,
      provider: :anthropic
    }
  end

  defp http_get(path, headers) do
    url = String.to_charlist(Tightbeam.ProviderEndpoints.url(@api_base <> path))

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    # One ceiling either side of the ssh seam, so a wedged vendor endpoint costs
    # the same locally as remotely and never strands a refresh in flight.
    timeout = Support.catalog_probe_timeout_s() * 1_000

    case :httpc.request(:get, {url, headers}, [ssl: ssl, timeout: timeout], body_format: :binary) do
      {:ok, {{_version, status, _reason}, _response_headers, body}} when status in 200..299 ->
        {:ok, body}

      # The BODY, not just the code: a 401 here says the grant needs signing in
      # again, which is the sentence the operator acts on (#81's subject).
      {:ok, {{_version, status, _reason}, _response_headers, body}} ->
        {:error, {:http_status, status, String.trim(to_string(body))}}

      {:error, reason} ->
        {:error, {:network, reason}}
    end
  end

  @doc false
  def adapter_binary(target) do
    # One path for both localities, as fixture.ex already does: the adapter lives
    # under the host's own base_dir. The local branch used to point at a sibling
    # checkout of the RETIRED TypeScript project, so the gateway's turn path
    # depended on a directory nothing in this repo owns or installs.
    Map.get(target, :adapter_binary) ||
      installed_adapter(Path.join(target.host_config.base_dir, "adapters"))
  end

  @doc false
  def installed_adapter(adapter_root),
    do: Path.join([adapter_root, "node_modules", ".bin", "claude-agent-acp"])

  # What claude-agent-acp answers for a session with no transcript
  # (`RequestError.sessionNotFound`).
  @impl true
  def conversation_missing?(%{"code" => -32_002}), do: true
  def conversation_missing?(_reason), do: false

  @impl true
  def failed_prompt_reason(
        %{"data" => %{"errorKind" => "tightbeam_interrupted_outcome_unknown"}},
        _messages
      ),
      do: {:interrupted_outcome_unknown, :claude_sdk_eof}

  def failed_prompt_reason(reason, _messages), do: reason

  @impl true
  def failure_evidence(%{"data" => %{"errorKind" => "rate_limit"}} = reason, context) do
    account_quota? = reason |> without_acp_prefix() |> claude_account_quota?()

    case context.origin do
      :compactor ->
        %{class: "rate-limit-dead", authoritative?: account_quota?}

      :turn ->
        %{
          class: "rate-limit-dead",
          reset_at: reset_deadline(reason, context.observed_at),
          account_quota?: account_quota?,
          account_wide?: claude_plan_limit?(reason)
        }
    end
  end

  def failure_evidence(_reason, _context), do: %{}

  @impl true
  defdelegate reset_deadline(reason, observed_at),
    to: Tightbeam.Harness.Claude.ResetDeadline,
    as: :from_error

  # The plan's monthly spend limit. The reset it states is the weekly limit's.
  @spend_limit ~r/\Ayou(?:['’]ve| have) hit your monthly spend limit(?: · raise it at \S+)?(?: · your weekly limit resets (?:[A-Za-z]{3} [0-9]{1,2}(?:,| at)? )?[0-9]{1,2}(?::[0-9]{2})?(?:am|pm) (?:UTC|\([A-Za-z0-9_+\/-]+\)))?\z/iu

  # The ACP library puts its own label before the provider's message.
  defp without_acp_prefix(%{"message" => "Internal error: " <> message} = reason),
    do: %{reason | "message" => message}

  defp without_acp_prefix(reason), do: reason

  # Claude's wording for any plan limit, including one it scopes further.
  defp claude_plan_limit?(%{"message" => message}) when is_binary(message),
    do: Regex.match?(~r/you(?:['’]ve| have) hit your|extra usage/iu, message)

  defp claude_plan_limit?(_reason), do: false

  # Match only the provider's model-free account messages and optional reset
  # suffix. Extra wording can carry model scope even after an account-like prefix.
  defp claude_account_quota?(%{"data" => %{"errorKind" => "rate_limit"}, "message" => message})
       when is_binary(message) do
    message = String.trim(message)

    Regex.match?(@spend_limit, message) or
      Regex.match?(
        ~r/\Ayou(?:['’]ve| have) hit your (?:weekly|session|[0-9]+-hour|usage) limit[.!]?(?: · resets (?:[A-Za-z]{3} [0-9]{1,2}(?:,| at)? )?[0-9]{1,2}(?::[0-9]{2})?(?:am|pm) (?:UTC|\([A-Za-z0-9_+\/-]+\)))?\z/iu,
        message
      )
  end

  defp claude_account_quota?(_), do: false
end
