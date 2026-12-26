defmodule Tightbeam.Harness.ClaudeCli do
  @moduledoc false

  alias Tightbeam.Harness.{Claude, Support}

  # Existing standalone CLIs must meet Anthropic's minimum for Opus 5.5. This
  # floor admits the CLI an earlier managed pin boots with to reach reconciliation.
  @floor "2.1.280"
  # The pinned adapter passes a session's MCP servers and settings to Claude Code
  # over stdin, which Claude Code accepts from 2.1.328; an older executable exits
  # at session/new ("unknown option '--initialize-fields=settings'"). Launches of
  # the pin need at least this, so an older CLI on PATH falls back to the bundle.
  @pin_floor "2.1.328"
  @managed_upgrade_versions ~w(0.59.0 0.66.0 0.73.0 0.79.0)
  # Earlier managed pins whose bundled CLI meets the floor, mapped to the module
  # that exports their CLI resolver.
  @previous_bundles %{
    "0.81.0" => "dist/acp-agent.js",
    "0.102.0" => "dist/claude-cli.js",
    "0.115.1" => "dist/claude-cli.js",
    "0.118.1" => "dist/claude-cli.js",
    "0.119.0" => "dist/claude-cli.js",
    "0.119.2" => "dist/claude-cli.js"
  }
  @timeout_ms 10_000
  @selection_env_names ["PATH", "CLAUDE_CODE_EXECUTABLE"]

  @probe ~S"""
  const fs = require('node:fs');
  const path = require('node:path');
  const { spawnSync } = require('node:child_process');
  const { pathToFileURL } = require('node:url');
  const [adapter, cwd, managedUpgrade] = process.argv.slice(1);

  function lookup(name) {
    for (const directory of (process.env.PATH || '').split(path.delimiter)) {
      const candidate = path.resolve(directory, name);
      try {
        fs.accessSync(candidate, fs.constants.X_OK);
        if (fs.statSync(candidate).isFile()) return candidate;
      } catch {}
    }
  }

  function checkCli(file, source, minimum) {
    if (!file) return { problem: source };
    // The SDK invokes script overrides through Node and native CLIs directly.
    const script = /\.(?:js|mjs|tsx|ts|jsx)$/.test(file);
    const executable = script || file.includes(path.sep) ? path.resolve(file) : lookup(file);
    if (!executable) return { problem: source };

    const command = script ? [process.execPath, executable] : [executable];
    const result = spawnSync(command[0], [...command.slice(1), '--version'],
      { encoding: 'utf8', timeout: 3000 });
    const version = /^((\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)(?:\s|$)/
      .exec((result.stdout || '').trim());
    if (result.status !== 0 || !version) return { problem: source };

    const [major, minor, patch] = minimum.split('.').map(Number);
    const order = Number(version[2]) - major || Number(version[3]) - minor || Number(version[4]) - patch;
    return { source, version: version[1], executable, command, floor: minimum,
      supported: order > 0 || (order === 0 && !version[5]) };
  }

  async function checkBundle(dir, module, minimum) {
    // Import the same resolver used by the adapter, without starting ACP.
    try {
      const { claudeCliPath } = await import(pathToFileURL(path.join(dir, module)).href);
      return checkCli(await claudeCliPath(), 'bundle', minimum);
    } catch {
      return { problem: 'bundle' };
    }
  }

  async function inspectLaunch() {
    if (cwd) process.chdir(cwd);
    let entry;
    try {
      entry = fs.realpathSync(adapter);
      fs.accessSync(entry, fs.constants.X_OK);
    } catch {
      return { problem: 'adapter', adapter };
    }
    let dir = path.dirname(entry);
    while (!fs.existsSync(path.join(dir, 'package.json'))) {
      const parent = path.dirname(dir);
      if (parent === dir) return { problem: 'package' };
      dir = parent;
    }
    const pkg = JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8'));
    if (pkg.name !== packageName) return { problem: 'package', packageName: pkg.name };
    packageVersion = pkg.version;

    const override = process.env.CLAUDE_CODE_EXECUTABLE;
    const pinned = pkg.version === expected;

    // Let managed predecessors reach the existing installer at boot. Older
    // pins need a standalone CLI; earlier bundled pins have a supported bundle.
    const previousBundle = Object.hasOwn(previousBundles, pkg.version);
    if (managedUpgrade && (previousBundle || managedUpgradeVersions.includes(pkg.version)) &&
        dir === fs.realpathSync(path.join(path.dirname(adapter), '..', packageName))) {
      let cli = override !== undefined
        ? checkCli(override, 'override', floor)
        : checkCli(lookup('claude'), 'path', floor);
      if (previousBundle && override === undefined && !cli.supported) {
        cli = await checkBundle(dir, previousBundles[pkg.version], floor);
      }
      return { ...cli, pinned, managedUpgrade: true };
    }

    if (!pinned && pkg.version !== '0.59.0') return { problem: 'package' };
    const minimum = pinned ? pinFloor : floor;
    if (override !== undefined) return { ...checkCli(override, 'override', minimum), pinned };

    const cliOnPath = checkCli(lookup('claude'), 'path', minimum);
    if (cliOnPath.supported) return { ...cliOnPath, pinned };

    // The pin exports its resolver from claude-cli.js; 0.59.0 from acp-agent.js.
    return { ...await checkBundle(dir, pinned ? 'dist/claude-cli.js' : 'dist/acp-agent.js', minimum), pinned };
  }

  // The installed adapter version rides every answer so a refusal can name it.
  let packageVersion;
  inspectLaunch()
    .catch(error => ({ problem: 'probe', detail: String((error && error.message) || error) }))
    .then(result => process.stdout.write(JSON.stringify(
      packageVersion === undefined ? result : { ...result, packageVersion })));
  """

  @doc "Check and pin the executable on the launch host before the adapter is started."
  def prepare_launch(opts, host, run) do
    with {:ok, selection} <- select(opts, host, run) do
      observation = %{
        harness: "claude",
        version: selection["version"],
        host: host,
        executable: selection["executable"]
      }

      {:ok,
       opts
       |> put_executable(selection["executable"])
       |> Keyword.put(:harness_version_observation, observation)}
    end
  end

  @doc false
  def probe(opts, host, run) do
    with {:ok, selection} <- select(opts, host, run) do
      {:ok, %{bin: selection["executable"], version: selection["version"]}}
    end
  end

  @doc false
  def selection_env_names, do: @selection_env_names

  defp select(opts, host, run) do
    case Support.bounded_run(run, command(opts), @timeout_ms) do
      {:ok, {output, 0}} when is_binary(output) ->
        selection_result(output, host, Keyword.get(opts, :managed_upgrade, false))

      _ ->
        refusal(host, "could not check the Claude Code executable on the launch host")
    end
  end

  @doc false
  def selection_args(adapter, cwd),
    do: ["node", "-e", selection_program(), adapter, cwd]

  @doc false
  def selection_program do
    "const packageName = #{JSON.encode!(Claude.install_package())};\n" <>
      "const expected = #{JSON.encode!(Claude.adapter_version())};\n" <>
      "const managedUpgradeVersions = #{JSON.encode!(@managed_upgrade_versions)};\n" <>
      "const previousBundles = #{JSON.encode!(@previous_bundles)};\n" <>
      "const floor = #{JSON.encode!(@floor)};\n" <>
      "const pinFloor = #{JSON.encode!(@pin_floor)};\n" <> @probe
  end

  @doc false
  def selection_result(output, host, managed_upgrade \\ false) do
    case JSON.decode(String.trim(output)) do
      {:ok, %{"managedUpgrade" => true, "supported" => true} = selection}
      when managed_upgrade ->
        {:ok, selection}

      result ->
        check_result(result, host)
    end
  end

  defp put_executable(opts, executable) do
    if Keyword.get(opts, :process_ssh) do
      {adapter, command} = List.pop_at(Keyword.fetch!(opts, :cmd), -1)
      pin = "CLAUDE_CODE_EXECUTABLE=" <> Support.shell_quote(executable)
      Keyword.put(opts, :cmd, command ++ [pin, adapter])
    else
      env =
        Enum.reject(Keyword.get(opts, :env, []), fn {name, _} ->
          name == "CLAUDE_CODE_EXECUTABLE"
        end)

      Keyword.put(opts, :env, env ++ [{"CLAUDE_CODE_EXECUTABLE", executable}])
    end
  end

  defp command(opts) do
    cmd = Keyword.fetch!(opts, :cmd)
    adapter = List.last(cmd)

    if Keyword.get(opts, :process_ssh) do
      # Keep only the executable selection environment from the launch command.
      # Other assignments can contain credentials or command substitutions.
      {ssh, ["exec", "env" | env_and_adapter]} = Enum.split_while(cmd, &(&1 != "exec"))

      env =
        env_and_adapter
        |> Enum.drop(-1)
        |> Enum.filter(&String.starts_with?(&1, ["PATH=", "CLAUDE_CODE_EXECUTABLE="]))

      probe = Enum.map(selection_args(adapter, ""), &Support.shell_quote/1)
      ssh ++ ["exec", "env" | env ++ probe]
    else
      env =
        opts
        |> Keyword.get(:env, [])
        |> Enum.filter(fn {name, _} -> name in @selection_env_names end)
        |> Enum.map(fn {name, value} -> name <> "=" <> value end)

      args = selection_args(adapter, Keyword.fetch!(opts, :cwd))
      args = if Keyword.get(opts, :managed_upgrade), do: args ++ ["managed-upgrade"], else: args
      ["/usr/bin/env" | env ++ args]
    end
  end

  defp check_result(
         {:ok, %{"source" => source, "version" => version, "supported" => false} = result},
         host
       )
       when source in ["override", "bundle"] do
    reason =
      "#{label(source)} reports #{version}. Claude Code #{result["floor"] || @floor} or newer is required"

    refusal(
      host,
      if(result["pinned"], do: reason, else: reason <> ". " <> package_remedy(result, host))
    )
  end

  defp check_result({:ok, %{"supported" => true, "pinned" => true} = selection}, _host),
    do: {:ok, selection}

  defp check_result({:ok, %{"pinned" => false} = result}, host),
    do: refusal(host, package_remedy(result, host))

  defp check_result({:ok, %{"problem" => "package"} = result}, host),
    do: refusal(host, package_remedy(result, host))

  defp check_result({:ok, %{"problem" => "adapter"} = result}, host) do
    refusal(
      host,
      "the Claude adapter is not installed on #{host}" <>
        if(is_binary(result["adapter"]),
          do: " (nothing runnable at #{result["adapter"]})",
          else: ""
        ) <>
        "; this gateway needs #{Claude.install_package()} #{Claude.adapter_version()}"
    )
  end

  defp check_result({:ok, %{"problem" => "bundle", "pinned" => true}}, host) do
    refusal(
      host,
      "no supported Claude Code CLI was found on #{host}: `claude` on PATH is missing or " <>
        "older than #{@pin_floor}, and the adapter's bundled Claude Code could not be run"
    )
  end

  defp check_result({:ok, %{"problem" => source}}, host) when source in ["override", "bundle"],
    do: refusal(host, "could not run #{label(source)} with --version")

  defp check_result({:ok, %{"problem" => "probe", "detail" => detail}}, host)
       when is_binary(detail),
       do:
         refusal(
           host,
           "could not resolve the Claude ACP executable or its SDK on the launch host: #{detail}"
         )

  defp check_result(_, host),
    do: refusal(host, "could not resolve the Claude ACP executable or its SDK on the launch host")

  defp label("override"), do: "the CLAUDE_CODE_EXECUTABLE override"
  defp label("bundle"), do: "the bundled Claude Code executable"

  defp package_remedy(result, host) do
    expected = Claude.adapter_version()

    found =
      case result do
        %{"packageName" => name} when is_binary(name) ->
          "the Claude adapter on #{host} is the package #{name}, not #{Claude.install_package()}; "

        %{"packageVersion" => version} when is_binary(version) ->
          "the Claude adapter on #{host} is #{version}; this gateway needs #{expected}, so "

        _ ->
          ""
      end

    found <> "the Claude ACP package must be reconciled to #{expected}"
  end

  defp refusal(host, reason),
    do:
      {:error,
       %{code: "claude_cli_unready", message: "Claude is not ready on #{host}: #{reason}."}}
end
