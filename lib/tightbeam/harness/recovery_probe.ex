defmodule Tightbeam.Harness.RecoveryProbe do
  @moduledoc false

  alias Tightbeam.{Credentials, DB, ErrorDiagnostic, Placement, ProviderAccounts}
  alias Tightbeam.Harness.{Claude, ClaudeCli, Support}

  @supported_harnesses ~w(claude codex)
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
    harness = Tightbeam.Credentials.account_harness(provider)

    case DB.query(
           db,
           "SELECT id FROM harness_health_incidents WHERE harness=?1 AND host=?2 AND failureClass='rate-limit-dead' AND state='open'",
           [harness, host]
         ) do
      {:ok, rows} ->
        Enum.reduce_while(rows, :ok, fn [id], :ok ->
          case Tightbeam.HarnessHealth.RecoverySchedule.retry_now(db, id) do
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
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case route_context(base_dir, db, route) do
      {:ok, host_config, path, home, pin, harness, credential_kind} ->
        case select_binary(host_config, path, home, harness, pin, deadline) do
          {:ok, command} ->
            case preflight(harness, command, host_config, path, home, deadline) do
              {:ok, true} ->
                case remaining(deadline) do
                  timeout when timeout > 0 ->
                    execute_route(
                      harness,
                      command,
                      host_config,
                      path,
                      home,
                      credential_kind,
                      route["model"],
                      timeout
                    )

                  _ ->
                    {:inconclusive, "recovery check timed out before the route request"}
                end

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
  rescue
    error -> {:inconclusive, diagnostic(error)}
  catch
    kind, reason -> {:inconclusive, diagnostic({kind, reason})}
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
      harness in @supported_harnesses and is_binary(host) and host != "" and is_binary(model) and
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

  defp credential_context(config, host_config, %{"accountId" => id} = route) do
    config = Map.put(config, :provider_accounts_enabled, true)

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
        with %{
               "host" => ^host,
               "harness" => ^harness,
               "sharedAccount" => ^slot,
               "accountVersion" => ^version
             } <- route,
             {:ok, %{home: home}} <- Credentials.account_target(config, account) do
          context = Map.put(host_config, :recovery_account, {config, account})
          {:ok, context, home, if(kind == "api_key", do: :api_key, else: :subscription)}
        end

      _ ->
        :account_unavailable
    end
  end

  defp credential_context(config, host_config, %{"harness" => harness, "host" => host}) do
    with {:ok, kind} <- selected_credential_kind(harness, host),
         {:ok, target} <- Placement.account_target(config, host) do
      home = Credentials.resolved_home(config, target, harness_atom(harness), "shared")
      {:ok, host_config, home, kind}
    end
  end

  defp select_binary(host_config, path, home, harness, pin, deadline) do
    timeout_ms = remaining(deadline)

    if timeout_ms <= 0 do
      {:inconclusive, "recovery check timed out during binary selection"}
    else
      root = Path.join(host_config.base_dir, "adapters")
      command = selection_script(path, home, selection_command(harness, root, pin, host_config))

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

  defp selection_script(path, home, selector) do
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

  defp selection_command("codex", root, pin, _host_config) do
    node_selector(binary_selection_program("codex"), [root, "codex", pin || ""])
  end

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
      {:ok, %{"command" => command, "source" => source}}
      when is_list(command) and source in ["pin", "path", "bundle"] ->
        if command != [] and Enum.all?(command, &(is_binary(&1) and &1 != "")) do
          {:ok, command}
        else
          {:uncheckable, "the selected harness CLI is unavailable"}
        end

      _ ->
        {:uncheckable, "the selected harness CLI is unavailable"}
    end
  end

  @doc false
  def binary_selection_program("claude"), do: ClaudeCli.selection_program()

  def binary_selection_program("codex") do
    """
    const fs = require('node:fs');
    const path = require('node:path');
    const {createRequire} = require('node:module');
    const {spawnSync} = require('node:child_process');
    const [root, vendor, pin] = process.argv.slice(1);
    function bundle() {
      const adapter = createRequire(path.join(root, 'package.json'));
      const entry = adapter.resolve('@agentclientprotocol/codex-acp');
      return createRequire(entry).resolve('@openai/codex/bin/codex.js');
    }
    function lookup(name) {
      if (name.includes(path.sep)) return path.resolve(name);
      for (const directory of (process.env.PATH || '').split(path.delimiter)) {
        const candidate = path.resolve(directory, name);
        try {
          fs.accessSync(candidate, fs.constants.X_OK);
          if (!fs.statSync(candidate).isDirectory()) return candidate;
        } catch {}
      }
      return null;
    }
    function answersVersion(file, bundled) {
      const nodeBundle = bundled && vendor === 'codex';
      const result = spawnSync(nodeBundle ? process.execPath : file,
        nodeBundle ? [file, '--version'] : ['--version'],
        {encoding: 'utf8', timeout: 1200, env: process.env});
      return !result.error && result.status === 0;
    }
    let selected = pin || null;
    let source = pin ? 'pin' : 'bundle';
    let isBundle = false;
    if (!pin) {
      const candidate = lookup(vendor);
      if (candidate && answersVersion(candidate, false)) {
        selected = candidate;
        source = 'path';
      }
    }
    if (!selected) {
      try {
        selected = bundle();
        isBundle = true;
      } catch {}
    }
    if (!selected) {
      process.stdout.write(JSON.stringify({error: 'selected CLI is unavailable'}));
    } else {
      const command = isBundle && vendor === 'codex'
        ? [process.execPath, selected]
        : [selected];
      process.stdout.write(JSON.stringify({command, source}));
    }
    """
  end

  def binary_selection_program(_harness), do: raise(ArgumentError, "unsupported recovery harness")

  defp harness_atom("claude"), do: :claude
  defp harness_atom("codex"), do: :codex

  defp selected_credential_kind("codex", _host), do: {:ok, :subscription}

  defp selected_credential_kind("claude", host) do
    server = Tightbeam.Credentials.server(host)

    case GenServer.whereis(server) do
      nil ->
        # This is Placement's established fallback when the credential lifecycle
        # owner is absent: subscription is the only pre-existing credential kind.
        {:ok, :subscription}

      _pid ->
        case Tightbeam.Credentials.kind(:anthropic, server) do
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
    args = [
      "-p",
      "--tools",
      "",
      "--model",
      model,
      "--safe-mode",
      "--strict-mcp-config",
      "--no-session-persistence",
      "--output-format",
      "json",
      @prompt
    ]

    case run_cli(binary, args, "claude", host_config, path, home, @error_limit,
           timeout_ms: timeout_ms,
           credential_kind: credential_kind
         ) do
      {:ok, _bounded_stderr} -> {:succeeded, nil}
      {:exit, status, error} when status != 0 -> {:failed, error}
      {:timeout, error} -> {:inconclusive, error}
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
           capture_stdout: true
         ) do
      {:ok, _output} ->
        {:succeeded, nil}

      {:exit, status, output} when status != 0 ->
        error = codex_error(output)

        if model_not_offered?(error),
          do: {:uncheckable, error},
          else: {:failed, error}

      {:timeout, output} ->
        {:inconclusive, codex_error(output)}

      {:transport_error, output} ->
        {:inconclusive, diagnostic(output)}

      {:error, reason} ->
        {:failed, diagnostic(reason)}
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
  offer the route's model (HTTP 400 `model_not_found`).
  """
  def model_not_offered?(error) when is_binary(error) do
    case JSON.decode(error) do
      {:ok, %{"status" => 400, "error" => %{"code" => "model_not_found"}}} -> true
      _ -> false
    end
  end

  def model_not_offered?(_error), do: false

  defp binary_args(args), do: List.flatten(args)

  defp run_cli(binary, args, harness, host_config, path, home, capture_limit, opts \\ []) do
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
        credential_kind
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
         credential_kind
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

  defp sanitize_excerpt(nil), do: nil

  defp sanitize_excerpt(value) do
    value
    |> to_string()
    |> ErrorDiagnostic.redact_text()
    |> String.slice(0, @error_limit)
  end

  defp diagnostic(reason), do: reason |> inspect() |> sanitize_excerpt()
end
