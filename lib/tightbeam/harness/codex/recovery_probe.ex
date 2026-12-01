defmodule Tightbeam.Harness.Codex.RecoveryProbe do
  @moduledoc false

  alias Tightbeam.Harness.{Codex, RecoveryProbe}

  @help_options ~w(--ephemeral --ignore-user-config --ignore-rules --skip-git-repo-check
                   -C -m -s -c --disable --output-schema --json)
  @schema_text """
  {"type":"object",
   "properties":{"ok":{"type":"boolean","enum":[true]}},
   "required":["ok"],
   "additionalProperties":false}
  """
  @prompt ~s(Reply with exactly {"ok":true}.)
  @features ~w(
    shell_tool unified_exec code_mode_host multi_agent apps plugins hooks browser_use
    browser_use_external computer_use in_app_browser image_generation view_image sleep_tool
    goals tool_suggest skill_search memories workspace_dependencies skill_mcp_dependency_install
  )
  @disable_args Enum.flat_map(@features, &["--disable", &1])

  def run(base_dir, db, route, deadline) do
    with {:ok, context} <- RecoveryProbe.route_context(base_dir, db, route, Codex, "CODEX_PATH"),
         environment = [{"CODEX_HOME", context.home}],
         {:ok, binary} <-
           RecoveryProbe.select_binary(
             context,
             deadline,
             &RecoveryProbe.node_selector(binary_selection_program(), [
               &1,
               "codex",
               context.pin || ""
             ]),
             &decode_selected_binary/1
           ),
         :ok <-
           RecoveryProbe.inspect_options(
             context,
             binary,
             ["exec", "--help"],
             @help_options,
             deadline,
             environment
           ),
         :ok <- inspect_features(context, binary, deadline, environment) do
      args = [
        "exec",
        "--ephemeral",
        "--ignore-user-config",
        "--ignore-rules",
        "--skip-git-repo-check",
        "-C",
        :scratch,
        "-m",
        route["model"],
        "-s",
        "read-only",
        "-c",
        "approval_policy=\"never\"",
        "-c",
        "web_search=\"disabled\"",
        "-c",
        "features.daemon_auto_start=false",
        @disable_args,
        "--output-schema",
        :schema,
        "--json",
        @prompt
      ]

      RecoveryProbe.request(context, binary, List.flatten(args), deadline,
        env: environment,
        schema: @schema_text
      )
    end
  end

  defp decode_selected_binary(output) do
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

  defp inspect_features(context, binary, deadline, environment) do
    case RecoveryProbe.remaining(deadline) do
      0 ->
        {:inconclusive, "recovery check timed out during Codex capability inspection"}

      timeout_ms ->
        case RecoveryProbe.inspect_cli(
               context,
               binary,
               ["features", "list"],
               timeout_ms,
               environment
             ) do
          {:ok, output} ->
            if Enum.all?(@features, &listed_feature?(output, &1)),
              do: :ok,
              else: {:uncheckable, RecoveryProbe.diagnostic(:missing_feature)}

          {:transport_error, output} ->
            {:inconclusive, RecoveryProbe.diagnostic(output)}

          {:timeout, output} ->
            {:inconclusive, RecoveryProbe.diagnostic(output)}

          {:exit, status, output} ->
            {:uncheckable, RecoveryProbe.diagnostic({:features_exit, status, output})}

          {:error, reason} ->
            {:uncheckable, RecoveryProbe.diagnostic(reason)}
        end
    end
  end

  defp listed_feature?(output, feature) do
    Regex.match?(~r/(?<![A-Za-z0-9_])#{Regex.escape(feature)}(?![A-Za-z0-9_])/, output)
  end

  @doc false
  def binary_selection_program do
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
end
