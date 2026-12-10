defmodule Tightbeam.Harness.CodexCli do
  @moduledoc false

  alias Tightbeam.Harness.Support

  @timeout_ms 10_000
  # Ordinary harness-exec removes inherited writer context on the destination,
  # before executing the local adapter or the remote env assignments. Do not
  # read or forward that inherited descriptor during best-effort attribution.
  @launcher_scrub ~S(unset TIGHTBEAM_ACCOUNT_WRITER_FD; exec "$@")
  # codex-acp 2.13.0 starts its adapter-relative bundle with process.execPath
  # when CODEX_PATH is absent or empty. A PATH codex is a different selection.
  # The ordinary installed entry uses /usr/bin/env node, so use that same Node
  # and resolve from the real adapter entry, just as import.meta.url does.
  @probe_script ~S"""
  const fs = require("node:fs");
  const path = require("node:path");
  const {createRequire} = require("node:module");
  const {spawnSync} = require("node:child_process");
  function executable(name) {
    const paths = name.includes("/") ? [name] :
      (process.env.PATH || "").split(path.delimiter).map(dir => path.join(dir, name));
    for (const candidate of paths) {
      try {
        fs.accessSync(candidate, fs.constants.X_OK);
        if (fs.statSync(candidate).isFile()) return path.resolve(candidate);
      } catch (_) {}
    }
    throw new Error("executable unavailable");
  }
  try {
    // Custom Node loaders/options can change the entry's module resolution.
    // Do not attribute a launch whose selection this probe cannot establish.
    if (process.env.NODE_OPTIONS) process.exit(1);
    if (fs.realpathSync(executable("node")) !== fs.realpathSync(process.execPath))
      process.exit(1);
    const adapter = fs.realpathSync(executable(process.argv[1]));
    if (!fs.readFileSync(adapter, "utf8").startsWith("#!/usr/bin/env node\n"))
      process.exit(1);
    const root = path.resolve(path.dirname(adapter), "..");
    const pkg = JSON.parse(fs.readFileSync(path.join(root, "package.json"), "utf8"));
    if (pkg.name !== "@agentclientprotocol/codex-acp" || pkg.version !== "2.13.0" ||
        path.resolve(root, pkg.bin?.["codex-acp"] || "") !== adapter) process.exit(1);
    const override = process.env.CODEX_PATH;
    const selected = override ? executable(override) :
      createRequire(adapter).resolve("@openai/codex/bin/codex.js");
    const command = override || process.execPath;
    const args = override ? ["--version"] : [selected, "--version"];
    // 2.13.0 startAcpServer passes process.env plus providerStartupConfig.env.
    // Only string http_headers become new environment assignments, in order.
    // Keep values in child process options; never print or persist them.
    const config = (process.env.CODEX_CONFIG ? JSON.parse(process.env.CODEX_CONFIG) : null) ?? {};
    const configured = typeof config.model_provider === "string" ? config.model_provider : null;
    const provider = process.env.MODEL_PROVIDER ?? configured;
    const object = value => value !== null && typeof value === "object" && !Array.isArray(value);
    const providers = config.model_providers;
    const definition = object(providers) ? providers[provider] : undefined;
    const env = {...process.env};
    if (provider !== null && object(definition) && object(definition.http_headers)) {
      let index = 0;
      for (const value of Object.values(definition.http_headers)) {
        if (typeof value === "string") env[`CODEX_ACP_PROVIDER_HEADER_${index++}`] = value;
      }
    }
    const result = spawnSync(command, args, {
      env, encoding: "utf8", timeout: 10000, stdio: ["ignore", "pipe", "ignore"]
    });
    if (result.error || result.status !== 0) process.exit(1);
    process.stdout.write(JSON.stringify({executable: selected, output: result.stdout}));
  } catch (_) {
    process.exit(1);
  }
  """

  @doc false
  def prepare_launch(opts, host, run) do
    if Tightbeam.FeatureFlags.harness_version_seen?() do
      case probe(opts, run) do
        {:ok, executable, version} ->
          {:ok,
           Keyword.put(opts, :harness_version_observation, %{
             harness: "codex",
             version: version,
             host: host,
             executable: executable
           })}

        _ ->
          {:ok, opts}
      end
    else
      {:ok, opts}
    end
  end

  defp probe(opts, run) do
    with {:ok, command} <- command(opts),
         {:ok, env} <- launch_env(opts),
         {:ok, {output, 0}} when is_binary(output) <-
           Support.bounded_run(run, {:harness_launch_probe, command, env}, @timeout_ms),
         {:ok, executable, version} <- parse_output(output) do
      {:ok, executable, version}
    else
      _ -> :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp command(opts) do
    if Keyword.get(opts, :process_ssh) do
      remote_command(opts)
    else
      local_command(opts)
    end
  end

  defp local_command(opts) do
    # The environment-aware runner mirrors Conn's shell and process cwd.
    # opts[:cwd] is ACP session state, not a process cd.
    case Keyword.get(opts, :cmd) do
      [adapter] when is_binary(adapter) ->
        {:ok, ["/bin/sh", "-c", @launcher_scrub, "sh", "node", "-e", @probe_script, adapter]}

      _ ->
        :unavailable
    end
  end

  defp remote_command(opts) do
    command = Keyword.fetch!(opts, :cmd)
    {ssh, rest} = Enum.split_while(command, &(&1 != "exec"))

    case rest do
      ["exec", "env" | env_and_adapter] when length(env_and_adapter) >= 2 ->
        adapter = List.last(env_and_adapter)

        # These are the ordinary remote assignments, including CODEX_HOME and
        # all host/harness overlays. Keep their order and shell quoting intact.
        # The adapter's /usr/bin/env node entry chooses Node from this same env.
        env = Enum.drop(env_and_adapter, -1)
        probe = ["node", "-e", Support.shell_quote(@probe_script), Support.shell_quote(adapter)]
        # harness-exec precedes `env` on the destination. Scrub there, keeping
        # explicit remote assignments in their original post-launcher order.
        scrub = ["/bin/sh", "-c", Support.shell_quote(@launcher_scrub), "sh", "env"]
        {:ok, ssh ++ ["exec" | scrub ++ env ++ probe]}

      _ ->
        :unavailable
    end
  end

  defp launch_env(opts) do
    provided = Keyword.get(opts, :env, [])

    if Enum.all?(provided, fn {name, value} -> is_binary(name) and is_binary(value) end) do
      # Match Conn's Port env: scrub inherited production identity first, then
      # apply every explicit launch overlay unchanged. Values stay in process
      # options; never serialize them into probe argv, files or diagnostics.
      scrub =
        for {name, _value} <- System.get_env(),
            Tightbeam.ProductionIdentityEnv.production_identity?(name),
            do: {name, nil}

      {:ok, scrub ++ provided}
    else
      :unavailable
    end
  end

  defp parse_output(output) do
    case JSON.decode(output) do
      {:ok, %{"executable" => executable, "output" => version_output}}
      when is_binary(executable) and is_binary(version_output) ->
        version = codex_version(String.trim(version_output))

        if absolute_path?(executable) and is_binary(version),
          do: {:ok, executable, version},
          else: :unavailable

      _ ->
        :unavailable
    end
  end

  defp codex_version(output) do
    case Regex.run(
           ~r/\A(?:codex-cli|codex) (\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)\z/,
           output,
           capture: :all_but_first
         ) do
      [version] -> version
      _ -> nil
    end
  end

  defp absolute_path?(path), do: String.starts_with?(path, "/") and String.valid?(path)
end
