defmodule Tightbeam.Harness.RecoveryProbe do
  @moduledoc false

  alias Tightbeam.{Credentials, DB, ErrorDiagnostic, Harness, Placement, ProviderAccounts}
  alias Tightbeam.Harness.{Claude, ClaudeCli, Codex, Support}

  @reset_lift_harnesses ~w(antigravity)
  @error_limit 512
  @help_output_limit 65_536
  @selection_output_limit 4_096
  @node_unavailable_exit 69
  @node_ready "tightbeam-node-ready\n"
  @schema_text """
  {"type":"object",
   "properties":{"ok":{"type":"boolean","enum":[true]}},
   "required":["ok"],
   "additionalProperties":false}
  """
  @prompt ~s(Reply with exactly {"ok":true}.)
  @codex_features ~w(
    shell_tool unified_exec code_mode_host multi_agent apps plugins hooks browser_use
    browser_use_external computer_use in_app_browser image_generation view_image sleep_tool
    goals tool_suggest skill_search memories workspace_dependencies skill_mcp_dependency_install
  )
  @codex_disable_args Enum.flat_map(@codex_features, &["--disable", &1])

  @doc "Recheck open usage-limit holds after the harness credential changes."
  def credential_changed(db, provider, host) when is_atom(provider) and is_binary(host) do
    owner = Tightbeam.Credentials.account_harness(provider)

    borrowers =
      for module <- Harness.known(),
          Harness.borrows_sign_ins?(module),
          provider in Harness.runtime_credential_providers(module),
          do: module.wire_name()

    case DB.query(
           db,
           "SELECT id FROM harness_health_incidents WHERE harness IN (SELECT value FROM json_each(?1)) AND host=?2 AND failureClass='rate-limit-dead' AND state='open'",
           [JSON.encode!([owner | borrowers]), host]
         ) do
      {:ok, rows} ->
        Enum.reduce_while(rows, :ok, fn [id], :ok ->
          result =
            with {:ok, _renewed?} <-
                   DB.transaction(db, fn txn ->
                     Tightbeam.HarnessHealth.RecoveryCheck.renew_compactor_routes_in_txn(txn, id)
                   end) do
              Tightbeam.HarnessHealth.RecoverySchedule.retry_now(db, id)
            end

          case result do
            {:ok, _} -> {:cont, :ok}
            {:already_running, _} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  def credential_changed(_db, _provider, _host), do: :ok

  def run_route(base_dir, db, route, timeout_ms) do
    if supported_route?(route) do
      run_own_check(Harness.known_module(route["harness"]), base_dir, db, route, timeout_ms)
    else
      {:uncheckable, "the constituent route cannot be resolved"}
    end
  rescue
    error -> {:inconclusive, diagnostic(error)}
  catch
    kind, reason -> {:inconclusive, diagnostic({kind, reason})}
  end

  defp run_own_check(module, base_dir, db, route, timeout_ms) do
    config = %{
      base_dir: base_dir,
      db: db,
      sh: &Support.system_cmd_out/1,
      provider_accounts_enabled: ProviderAccounts.enabled?()
    }

    case own_check_home(config, module, route) do
      {:ok, target, home} ->
        target = Map.put(target, :recovery_context, %{base_dir: base_dir, db: db, route: route})
        module.recovery_check(target, home, route["model"], timeout_ms)

      _unresolved ->
        {:uncheckable, "the constituent route cannot be resolved"}
    end
  end

  @doc false
  def run_cli_check(%{recovery_context: context}, timeout_ms) do
    run_shared_check(context.base_dir, context.db, context.route, timeout_ms)
  end

  # An account's route is checked only with that account as the route names it,
  # under the same rules as the shared check.
  defp own_check_home(config, _module, %{"accountId" => _id} = route) do
    with {:ok, account} <- routed_account(config, route),
         {:ok, %{target: target, home: home}} <-
           Credentials.account_target(Map.put(config, :provider_accounts_enabled, true), account) do
      {:ok, target, home}
    end
  end

  defp own_check_home(config, module, route) do
    with {:ok, target} <- Placement.account_target(config, route["host"]) do
      {:ok, target,
       Credentials.resolved_home(config, target, module.id(), route["sharedAccount"])}
    end
  end

  defp run_shared_check(base_dir, db, route, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case route_context(base_dir, db, route) do
      {:ok, host_config, path, home, pin, harness, credential_kind} ->
        case select_binary(host_config, path, home, harness, pin, deadline) do
          {:ok, command} ->
            case preflight(harness, command, host_config, path, home, deadline) do
              {:ok, true} ->
                run = fn model ->
                  case remaining(deadline) do
                    timeout when timeout > 0 ->
                      execute_route(
                        harness,
                        command,
                        host_config,
                        path,
                        home,
                        credential_kind,
                        model,
                        timeout
                      )

                    _ ->
                      {:inconclusive, "recovery check timed out before the route request"}
                  end
                end

                recover_with_model(
                  Harness.parse!(harness),
                  %{home: home, command: command, kind: credential_kind},
                  &run_catalog(host_config, path, &1, deadline),
                  route["model"],
                  run
                )

              {:uncheckable, reason} ->
                {:uncheckable, reason}

              {:inconclusive, reason} ->
                {:inconclusive, reason}

              {:ok, false} ->
                {:uncheckable, "required harness options are unavailable"}
            end

          {:uncheckable, reason} ->
            {:uncheckable, reason}

          {:inconclusive, reason} ->
            {:inconclusive, reason}
        end

      {:uncheckable, reason} ->
        {:uncheckable, reason}
    end
  end

  @doc """
  Whether a provider reset still lifts this harness's holds the way it lifts a
  harness with no check: resets scheduled from usage readings, an all-accounts
  hold lifted at the earliest reset, a failed reset trial resuming the queue.
  Antigravity keeps these alongside its own check, which can lift a hold
  earlier.
  """
  def reset_lifts?(harness),
    do: not supported_harness?(harness) or harness in @reset_lift_harnesses

  @doc "Whether this harness has a recovery check at all."
  def supported_harness?(harness),
    do: Harness.known_module(harness) != nil

  defp recover_with_model(module, context, catalog, model, run) do
    case run.(model) do
      {:model_unavailable, error} ->
        case module.recovery_models(Map.put(context, :run, catalog), model) do
          {:ok, replacements} ->
            Enum.reduce_while(replacements, {:uncheckable, error}, fn replacement, _outcome ->
              case run.(replacement) do
                {:model_unavailable, error} -> {:cont, {:uncheckable, error}}
                outcome -> {:halt, outcome}
              end
            end)

          {:error, _reason} ->
            {:uncheckable, error}
        end

      outcome ->
        outcome
    end
  end

  defp run_catalog(host, path, ["sh", "-c", script], deadline) do
    script = "export PATH=#{shell_path_assignment(path)}\n" <> script

    case port_command(host, script, remaining(deadline), :infinity, stderr_to_stdout: false) do
      {:exit, status, output} -> {output, status}
      {:timeout, output} -> {output, 124}
      {:transport_error, output} -> {output, 255}
      {:error, reason} -> {diagnostic(reason), 1}
    end
  end

  @doc false
  def supported_route?(%{"accountId" => account_id, "sharedAccount" => slot} = route) do
    is_binary(account_id) and is_integer(route["accountVersion"]) and
      is_binary(slot) and slot != "" and valid_route?(route)
  end

  def supported_route?(
        %{
          "sharedAccount" => "shared"
        } = route
      ),
      do: valid_route?(route)

  def supported_route?(_route), do: false

  defp valid_route?(%{"harness" => harness, "host" => host, "model" => model}),
    do:
      supported_harness?(harness) and is_binary(host) and host != "" and is_binary(model) and
        model != ""

  defp valid_route?(_route), do: false

  defp route_context(base_dir, db, route) do
    config = %{
      base_dir: base_dir,
      db: db,
      provider_accounts_enabled: Tightbeam.ProviderAccounts.enabled?()
    }

    with true <- supported_route?(route),
         %{"harness" => harness, "host" => host} <- route,
         {:ok, host_config} <- Map.fetch(Placement.hosts(base_dir, db), host),
         path when is_binary(path) and path != "" <-
           Placement.toolchain_path_preview(%{base_dir: base_dir, db: db}, host),
         {:ok, host_config, home, credential_kind} <-
           credential_context(config, host_config, route) do
      pin_name = if harness == "codex", do: "CODEX_PATH", else: "CLAUDE_CODE_EXECUTABLE"

      pin =
        Enum.find_value(Placement.env_overlays(db, host, harness), fn
          %{name: ^pin_name, value: value} -> value
          _ -> nil
        end)

      {:ok, host_config, path, home, pin, harness, credential_kind}
    else
      _ -> {:uncheckable, "the constituent route cannot be resolved"}
    end
  end

  defp credential_context(config, host_config, %{"accountId" => _id} = route) do
    config = Map.put(config, :provider_accounts_enabled, true)

    with {:ok, %{"kind" => kind} = account} <- routed_account(config, route),
         {:ok, %{home: home}} <- Credentials.account_target(config, account) do
      context = Map.put(host_config, :recovery_account, {config, account})
      {:ok, context, home, if(kind == "api_key", do: :api_key, else: :subscription)}
    end
  end

  defp credential_context(config, host_config, %{"harness" => harness, "host" => host}) do
    with {:ok, kind} <- selected_credential_kind(harness, host),
         {:ok, target} <- Placement.account_target(config, host) do
      home = Credentials.resolved_home(config, target, harness_atom(harness), "shared")
      {:ok, host_config, home, kind}
    end
  end

  # The account a route names, while it is still the enabled, signed-in login at
  # the host, harness, slot and version the route recorded.
  defp routed_account(config, %{"accountId" => id} = route) do
    case ProviderAccounts.get(config.db, id) do
      %{
        "host" => host,
        "harness" => harness,
        "slot" => slot,
        "rowVersion" => version,
        "enabled" => true,
        "loginState" => "signed_in",
        "kind" => kind
      } = account
      when kind == "subscription" or (kind == "api_key" and slot == "shared") ->
        case route do
          %{
            "host" => ^host,
            "harness" => ^harness,
            "sharedAccount" => ^slot,
            "accountVersion" => ^version
          } ->
            {:ok, account}

          _ ->
            :account_unavailable
        end

      _ ->
        :account_unavailable
    end
  end

  defp select_binary(host_config, path, home, harness, pin, deadline) do
    timeout_ms = remaining(deadline)

    if timeout_ms <= 0 do
      {:inconclusive, "recovery check timed out during binary selection"}
    else
      root = Path.join(host_config.base_dir, "adapters")
      prelude = selection_prelude(harness, pin, host_config)
      selector = selection_command(harness, root, pin, host_config)
      command = selection_script(path, home, prelude, selector)

      case port_command(host_config, command, timeout_ms, @selection_output_limit,
             stderr_to_stdout: false
           ) do
        {:exit, 0, @node_ready <> output} ->
          decode_selected_binary(harness, output)

        {:exit, _status, @node_ready <> _output} ->
          {:uncheckable, "the selected harness CLI is unavailable"}

        {:exit, _status, _output} ->
          {:uncheckable, "Node.js is unavailable for the recovery check"}

        {:timeout, output} ->
          {:inconclusive, diagnostic(output)}

        {:transport_error, output} ->
          {:inconclusive, diagnostic(output)}

        {:error, reason} ->
          {:uncheckable, diagnostic(reason)}
      end
    end
  end

  defp selection_script(path, home, prelude, selector) do
    env = ~s(env -i PATH="$probe_path" HOME=#{Support.shell_quote(home)})

    # Resolve through the host's configured PATH while HOME still belongs to
    # the account running the shell. The selector itself confirms Node started.
    """
    probe_path=#{shell_path_assignment(path)}
    probe_node=$(PATH="$probe_path" node -p 'process.execPath') || exit #{@node_unavailable_exit}
    case "$probe_node" in
      /*) ;;
      *) exit #{@node_unavailable_exit} ;;
    esac
    [ -x "$probe_node" ] || exit #{@node_unavailable_exit}
    #{prelude}
    exec #{env} #{selector}
    """
  end

  defp selection_command("claude", root, pin, host_config) do
    override =
      if is_nil(pin) do
        ~S(${CLAUDE_CODE_EXECUTABLE+CLAUDE_CODE_EXECUTABLE="$CLAUDE_CODE_EXECUTABLE"} )
      else
        "CLAUDE_CODE_EXECUTABLE=#{Support.shell_quote(pin)} "
      end

    cwd = if host_config.ssh, do: "", else: Application.get_env(:tightbeam, :cwd, File.cwd!())

    ["node", "-e", script | args] =
      ClaudeCli.selection_args(Claude.installed_adapter(root), cwd)

    override <> node_selector(script, args)
  end

  # `selection_script/4` has put the engine this host's sessions launch in
  # `codex_engine`. Run the bundled one with the Node already resolved.
  defp selection_command("codex", _root, _pin, _host_config) do
    script = """
    const engine = process.argv[1];
    const command = engine.endsWith('/@openai/codex/bin/codex.js')
      ? [process.execPath, engine]
      : [engine];
    process.stdout.write(JSON.stringify({command}));
    """

    node_selector(script, []) <> ~s( "$codex_engine")
  end

  defp selection_prelude("codex", pin, host_config) do
    assignment = Codex.session_engine_assignment(pin, host_config.base_dir)

    ~s|codex_engine=$(PATH="$probe_path"; export PATH; #{assignment}; printf %s "$codex_engine")|
  end

  defp selection_prelude("claude", _pin, _host_config), do: ""

  defp node_selector(script, args) do
    # This prefix distinguishes Node startup failures from selector failures
    # without spawning another Node process to check the scrubbed environment.
    script = "process.stdout.write(#{JSON.encode!(@node_ready)});\n" <> script
    ~s("$probe_node" -e ) <> Enum.map_join([script | args], " ", &Support.shell_quote/1)
  end

  defp decode_selected_binary("claude", output) do
    case ClaudeCli.selection_result(output, "the recovery route host") do
      {:ok, %{"command" => command}} -> {:ok, command}
      {:error, %{message: message}} -> {:uncheckable, message}
    end
  end

  defp decode_selected_binary("codex", output) do
    case JSON.decode(String.trim(output)) do
      {:ok, %{"command" => command}} when is_list(command) ->
        if command != [] and Enum.all?(command, &(is_binary(&1) and &1 != "")) do
          {:ok, command}
        else
          {:uncheckable, "the selected harness CLI is unavailable"}
        end

      _ ->
        {:uncheckable, "the selected harness CLI is unavailable"}
    end
  end

  defp harness_atom("claude"), do: :claude
  defp harness_atom("codex"), do: :codex

  defp selected_credential_kind(harness, host) do
    provider = Harness.parse!(harness).credential_provider()
    server = Credentials.server(host)

    case GenServer.whereis(server) do
      nil ->
        # This is Placement's established fallback when the credential lifecycle
        # owner is absent: subscription is the only pre-existing credential kind.
        {:ok, :subscription}

      _pid ->
        case Credentials.kind(provider, server) do
          :api_key -> {:ok, :api_key}
          :subscription -> {:ok, :subscription}
          :none -> {:ok, :subscription}
          reason -> {:error, reason}
        end
    end
  rescue
    error -> {:error, error}
  end

  defp remaining(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp preflight(harness, binary, host_config, path, home, deadline) do
    timeout_ms = remaining(deadline)

    if timeout_ms <= 0 do
      {:inconclusive, "recovery check timed out during capability inspection"}
    else
      preflight_with_deadline(harness, binary, host_config, path, home, timeout_ms, deadline)
    end
  end

  defp preflight_with_deadline(harness, binary, host_config, path, home, timeout_ms, deadline) do
    help_args = if harness == "codex", do: ["exec", "--help"], else: ["--help"]

    with {:ok, help} <-
           run_cli(binary, help_args, harness, host_config, path, home, @help_output_limit,
             timeout_ms: timeout_ms,
             capture_stdout: true
           ),
         true <- options_present?(harness, help),
         :ok <-
           preflight_features(
             harness,
             binary,
             host_config,
             path,
             home,
             remaining(deadline)
           ) do
      {:ok, true}
    else
      false -> {:ok, false}
      {:timeout, output} -> {:inconclusive, diagnostic(output)}
      {:transport_error, output} -> {:inconclusive, diagnostic(output)}
      {:exit, status, output} -> {:uncheckable, diagnostic({:help_exit, status, output})}
      {:error, reason} -> {:uncheckable, diagnostic(reason)}
      {:uncheckable, reason} -> {:uncheckable, reason}
      {:inconclusive, reason} -> {:inconclusive, reason}
    end
  end

  defp preflight_features("claude", _binary, _host_config, _path, _home, _timeout_ms), do: :ok

  defp preflight_features("codex", binary, host_config, path, home, timeout_ms) do
    if timeout_ms <= 0 do
      {:inconclusive, "recovery check timed out during Codex capability inspection"}
    else
      case run_cli(
             binary,
             ["features", "list"],
             "codex",
             host_config,
             path,
             home,
             @help_output_limit,
             timeout_ms: timeout_ms,
             capture_stdout: true
           ) do
        {:ok, output} ->
          if Enum.all?(@codex_features, &listed_feature?(output, &1)),
            do: :ok,
            else: {:error, :missing_feature}

        {:error, reason} ->
          {:error, reason}

        {:transport_error, output} ->
          {:inconclusive, diagnostic(output)}

        {:exit, status, output} ->
          {:error, {:features_exit, status, output}}

        {:timeout, output} ->
          {:inconclusive, diagnostic(output)}
      end
    end
  end

  defp options_present?("claude", help) do
    options_present?(help, [
      "-p",
      "--tools",
      "--model",
      "--safe-mode",
      "--strict-mcp-config",
      "--no-session-persistence",
      "--output-format"
    ])
  end

  defp options_present?("codex", help) do
    options_present?(help, [
      "--ephemeral",
      "--ignore-user-config",
      "--ignore-rules",
      "--skip-git-repo-check",
      "-C",
      "-m",
      "-s",
      "-c",
      "--disable",
      "--output-schema",
      "--json"
    ])
  end

  defp options_present?(help, required) do
    listed =
      Regex.scan(~r/(?<![A-Za-z0-9_-])--?[A-Za-z0-9][A-Za-z0-9-]*/, help)
      |> List.flatten()
      |> MapSet.new()

    Enum.all?(required, &MapSet.member?(listed, &1))
  end

  defp listed_feature?(output, feature) do
    Regex.match?(~r/(?<![A-Za-z0-9_])#{Regex.escape(feature)}(?![A-Za-z0-9_])/, output)
  end

  defp execute_route(
         "claude",
         binary,
         host_config,
         path,
         home,
         credential_kind,
         model,
         timeout_ms
       ) do
    model_args = if model, do: ["--model", model], else: []

    args =
      ["-p", "--tools", ""] ++
        model_args ++
        [
          "--safe-mode",
          "--strict-mcp-config",
          "--no-session-persistence",
          "--output-format",
          "json",
          @prompt
        ]

    case run_cli(binary, args, "claude", host_config, path, home, @help_output_limit,
           timeout_ms: timeout_ms,
           capture_stdout: true,
           recovery_auth: true,
           credential_kind: credential_kind
         ) do
      {:ok, output} -> claude_outcome(0, output)
      {:exit, status, output} -> claude_outcome(status, output)
      {:timeout, output} -> {:inconclusive, output}
      {:transport_error, output} -> {:inconclusive, diagnostic(output)}
      {:error, reason} -> {:failed, diagnostic(reason)}
    end
  end

  defp execute_route(
         "codex",
         binary,
         host_config,
         path,
         home,
         _credential_kind,
         model,
         timeout_ms
       ) do
    args = [
      "exec",
      "--ephemeral",
      "--ignore-user-config",
      "--ignore-rules",
      "--skip-git-repo-check",
      "-C",
      :scratch,
      "-m",
      model,
      "-s",
      "read-only",
      "-c",
      "approval_policy=\"never\"",
      "-c",
      "web_search=\"disabled\"",
      "-c",
      "features.daemon_auto_start=false",
      @codex_disable_args,
      "--output-schema",
      :schema,
      "--json",
      @prompt
    ]

    # `codex exec --json` reports a failed request as JSON events on stdout;
    # stderr carries only progress notes. Capture both to find the error.
    case run_cli(binary, binary_args(args), "codex", host_config, path, home, @help_output_limit,
           timeout_ms: timeout_ms,
           schema: @schema_text,
           recovery_auth: true,
           capture_stdout: true
         ) do
      {:ok, _output} ->
        {:succeeded, nil}

      {:exit, status, output} when status != 0 ->
        error = codex_error(output)

        if model_not_offered?(error),
          do: {:model_unavailable, error},
          else: {:failed, error}

      {:timeout, output} ->
        {:inconclusive, codex_error(output)}

      {:transport_error, output} ->
        {:inconclusive, diagnostic(output)}

      {:error, reason} ->
        {:failed, diagnostic(reason)}
    end
  end

  # Claude can print `subtype: "success"` with `is_error: true`. The
  # provider's printable result is on stdout even when the CLI exits nonzero.
  defp claude_outcome(status, output) do
    result =
      output
      |> String.split("\n")
      |> Enum.find_value(fn line ->
        case JSON.decode(String.trim(line)) do
          {:ok, %{"type" => "result", "is_error" => true, "result" => error}}
          when is_binary(error) ->
            error

          _ ->
            nil
        end
      end)

    cond do
      is_binary(result) ->
        message = String.downcase(result)

        cond do
          Claude.recovery_by_reset?(result) ->
            {:uncheckable, result}

          String.contains?(message, "model") and
              String.contains?(message, [
                "model_not_found",
                "not found",
                "may not exist",
                "do not have access"
              ]) ->
            {:model_unavailable, result}

          true ->
            {:failed, result}
        end

      status == 0 ->
        {:succeeded, nil}

      String.trim(output) == "" ->
        {:failed, "Claude exited with status #{status} without an error message"}

      true ->
        {:failed, output}
    end
  end

  # The last error event's message, else the last line that is not an event.
  defp codex_error(output) do
    lines = output |> String.split(["\r\n", "\n"]) |> Enum.map(&String.trim/1)

    event_error =
      lines
      |> Enum.flat_map(fn line ->
        case JSON.decode(line) do
          {:ok, %{"type" => "turn.failed", "error" => %{"message" => message}}}
          when is_binary(message) ->
            [message]

          {:ok, %{"type" => "error", "message" => message}} when is_binary(message) ->
            [message]

          _ ->
            []
        end
      end)
      |> List.last()

    event_error ||
      lines
      |> Enum.reject(&(&1 == "" or match?({:ok, %{"type" => _}}, JSON.decode(&1))))
      |> List.last() || output
  end

  @doc """
  Whether a recorded Codex error says the account's model catalog does not
  offer the route's model. Codex can emit the subscription error as structured
  JSON or as the provider's plain message. Its platform HTTP 404 displays the
  provider's message after the status.
  """
  def model_not_offered?("unexpected status 404 Not Found: " <> message) do
    Regex.match?(
      ~r/\AThe model `[^`\r\n]+` does not exist or you do not have access to it\.(?:, |\z)/,
      message
    )
  end

  def model_not_offered?(error) when is_binary(error) do
    case JSON.decode(error) do
      {:ok, %{"status" => 400, "error" => %{"code" => "model_not_found"}}} -> true
      _ -> subscription_model_refusal?(error)
    end
  end

  def model_not_offered?(_error), do: false

  defp subscription_model_refusal?(error) do
    Regex.match?(
      ~r/\AThe (?:'[^'\r\n]+' model|model) is not supported when using Codex with a ChatGPT account\.\z/,
      error
    )
  end

  defp binary_args(args), do: List.flatten(args)

  defp run_cli(binary, args, harness, host_config, path, home, capture_limit, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 30_000)
    schema = Keyword.get(opts, :schema)
    capture_stdout? = Keyword.get(opts, :capture_stdout, false)
    credential_kind = Keyword.get(opts, :credential_kind, :subscription)

    script =
      cli_script(
        binary,
        args,
        harness,
        path,
        home,
        capture_limit,
        schema,
        capture_stdout?,
        credential_kind,
        opts[:recovery_auth]
      )

    case run_command(host_config, script, timeout_ms, capture_limit) do
      {:ok, output} -> {:ok, output}
      {:exit, status, output} when status == 0 -> {:ok, output}
      {:exit, status, output} -> {:exit, status, output}
      {:timeout, output} -> {:timeout, output}
      {:transport_error, output} -> {:transport_error, output}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_command(%{recovery_account: {config, account}} = host, script, timeout_ms, limit) do
    runner = fn argv -> port_argv(argv, timeout_ms, limit, is_binary(host.ssh)) end

    case Credentials.with_idle_account_writer(
           config,
           account,
           fn _context -> ["/bin/sh", "-c", without_stdin(script)] end,
           run_command: runner
         ) do
      {:ok, result} -> result
      {:error, reason} -> {:transport_error, reason}
    end
  end

  defp run_command(host, script, timeout_ms, limit),
    do: port_command(host, script, timeout_ms, limit)

  defp cli_script(
         binary,
         args,
         harness,
         path,
         home,
         _capture_limit,
         schema,
         capture_stdout?,
         credential_kind,
         recovery_auth?
       ) do
    schema_setup =
      if schema do
        "schema=$(mktemp \"${TMPDIR:-/tmp}/tightbeam-hhrc-schema.XXXXXX\") || exit 70\n" <>
          "printf %s #{Support.shell_quote(schema)} > \"$schema\" || exit 70\n"
      else
        ""
      end

    args =
      Enum.map_join(args, " ", fn
        :scratch -> "\"$scratch\""
        :schema -> "\"$schema\""
        value -> Support.shell_quote(value)
      end)

    codex_env = if harness == "codex", do: " CODEX_HOME=#{Support.shell_quote(home)}", else: ""

    claude_env =
      if harness == "claude",
        do: " CLAUDE_CONFIG_DIR=#{Support.shell_quote(home)}",
        else: ""

    credential_env =
      if harness == "claude" and credential_kind == :api_key do
        credential_path = Path.join(home, ".credentials.json")
        " ANTHROPIC_API_KEY=\"$(cat #{Support.shell_quote(credential_path)} 2>/dev/null)\""
      else
        ""
      end

    path_assignment = shell_path_assignment(path)

    executable =
      binary
      |> List.wrap()
      |> Enum.map_join(" ", &Support.shell_quote/1)

    command =
      "env -i PATH=#{path_assignment} HOME=#{Support.shell_quote(home)}#{codex_env}#{claude_env}#{credential_env} " <>
        executable <> " " <> args

    command =
      if recovery_auth? do
        Harness.parse!(harness).recovery_cli(
          %{home: home, kind: credential_kind, path: path_assignment},
          executable,
          args,
          command
        )
      else
        command
      end

    stdout_redirect = if capture_stdout?, do: "", else: " >/dev/null"

    "set -f\nscratch=$(mktemp -d \"${TMPDIR:-/tmp}/tightbeam-hhrc.XXXXXX\") || exit 70\n" <>
      "trap 'rm -rf \"$scratch\" >/dev/null 2>&1 || :; " <>
      "if [ -n \"${schema:-}\" ]; then rm -f \"$schema\"; fi' EXIT HUP INT TERM\n" <>
      schema_setup <>
      "cd \"$scratch\" || exit 70\n" <>
      command <> stdout_redirect <> "\n"
  end

  defp shell_path_assignment(path) do
    if String.ends_with?(path, ":$PATH") do
      prefix = String.trim_trailing(path, ":$PATH")
      Support.shell_quote(prefix) <> ":\"$PATH\""
    else
      Support.shell_quote(path)
    end
  end

  defp port_command(host_config, script, timeout_ms, capture_limit, opts \\ []) do
    local? = is_nil(host_config.ssh)
    script = without_stdin(script)

    {executable, args} =
      if local? do
        {"/bin/sh", ["-c", script]}
      else
        ssh = System.find_executable("ssh") || "ssh"
        {ssh, Support.ssh_opts() ++ [host_config.ssh, "sh", "-c", Support.shell_quote(script)]}
      end

    port_argv([executable | args], timeout_ms, capture_limit, not local?, opts)
  end

  # The child gets no stdin. `codex exec` otherwise waits for end of input on the
  # open pipe. The redirect is inside the script, so ssh's remote shell gets it too.
  defp without_stdin(script), do: "exec </dev/null\n" <> script

  defp port_argv([command | args], timeout_ms, capture_limit, remote?, opts \\ []) do
    executable = System.find_executable(command) || command

    # Selection results are structured. Leave transport diagnostics on stderr.
    port_opts = [:binary, :exit_status, :hide, {:args, args}]

    port_opts =
      if opts[:stderr_to_stdout] == false, do: port_opts, else: [:stderr_to_stdout | port_opts]

    port = Port.open({:spawn_executable, executable}, port_opts)

    result =
      collect_port(port, System.monotonic_time(:millisecond) + timeout_ms, capture_limit, "")

    case result do
      {:exit, 255, output} when remote? -> {:transport_error, output}
      other -> other
    end
  rescue
    error -> {:error, error}
  end

  defp collect_port(port, deadline, limit, captured) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        captured = append_bounded(captured, data, limit)
        collect_port(port, deadline, limit, captured)

      {^port, {:exit_status, status}} ->
        {:exit, status, captured}
    after
      remaining ->
        close_port(port)
        {:timeout, captured}
    end
  end

  defp append_bounded(existing, data, :infinity), do: existing <> data

  defp append_bounded(existing, data, limit) do
    remaining = max(limit - byte_size(existing), 0)

    if remaining == 0,
      do: existing,
      else: existing <> binary_part(data, 0, min(remaining, byte_size(data)))
  end

  defp close_port(port) do
    try do
      Port.close(port)
    rescue
      _ -> :ok
    end
  end

  def sanitize_excerpt(nil), do: nil

  def sanitize_excerpt(value) do
    value
    |> to_string()
    |> ErrorDiagnostic.redact_text()
    |> String.slice(0, @error_limit)
  end

  def diagnostic(reason), do: reason |> inspect() |> sanitize_excerpt()
end
