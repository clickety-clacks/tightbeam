defmodule Tightbeam.Harness.CodexCli do
  @moduledoc false

  alias Tightbeam.Harness.Support

  @override "CODEX_PATH"
  @version_timeout_ms 1_200
  @probe_overhead_ms 200

  # Stock codex-acp uses CODEX_PATH or its package-local dependency. Choose the
  # native executable in the target's launch environment before starting ACP.
  @selection ~S"""
  tightbeam_codex_discovery_version=
  if [ "${CODEX_PATH+x}" != x ]; then
    selected=$(command -v codex 2>/dev/null || :)
    if [ -n "$selected" ]; then
      case "$selected" in
        /*) ;;
        *) selected="$PWD/$selected" ;;
      esac
      if [ -f "$selected" ] && [ -x "$selected" ]; then
        if [ ! -x "$tightbeam_codex_adapter" ]; then
          export CODEX_PATH="$selected"
        else
          if tightbeam_codex_discovery_version=$(node -e '
            const {spawnSync} = require("node:child_process");
            const result = spawnSync(process.argv[1], ["--version"],
              {encoding: "utf8", stdio: ["ignore", "pipe", "ignore"],
               timeout: Number(process.argv[2]), killSignal: "SIGKILL"});
            if (result.status !== 0 || !result.stdout.trim()) process.exit(1);
            process.stdout.write(result.stdout);
          ' "$selected" "$tightbeam_codex_discovery_timeout" 2>/dev/null); then
            export CODEX_PATH="$selected"
          fi
        fi
      fi
    fi
  fi
  """

  @native_command ~S"""
  function nativeCommand(adapter) {
    if (process.env.CODEX_PATH) return [process.env.CODEX_PATH];
    const entry = require("node:fs").realpathSync(adapter);
    const bundled = require("node:module").createRequire(entry).resolve("@openai/codex/bin/codex.js");
    return [process.execPath, bundled];
  }
  """

  @bundle_version ~S"""
  let command;
  try { command = nativeCommand(process.argv[1]); }
  catch { console.error("bundled Codex executable could not be resolved"); process.exit(69); }
  const [binary, ...args] = command;
  const result = require("node:child_process").spawnSync(binary, [...args, "--version"],
    {encoding: "utf8", stdio: ["ignore", "pipe", "pipe"],
     timeout: Number(process.argv[3]), killSignal: "SIGKILL"});
  if (result.status !== 0 || !result.stdout.trim()) {
    process.stderr.write(result.stderr || "bundled Codex executable failed to report its version");
    process.exit(result.status || 69);
  }
  if (process.argv[2] === "report-path") process.stdout.write(args[0] + "\n");
  process.stdout.write(result.stdout);
  """

  def env_names, do: ["PATH", @override]

  def launch_command(adapter, remote?, empty_override? \\ false) do
    # The port environment drops empty values. Restore the configured empty pin
    # in the launch shell so it continues to bypass automatic discovery.
    override = if empty_override?, do: "export CODEX_PATH=''\n", else: ""
    script = override <> selection(~S("$1"), @version_timeout_ms) <> ~s(exec "$@")
    args = [script, "tightbeam-codex", adapter]
    ["/bin/sh", "-c" | if(remote?, do: Enum.map(args, &Support.shell_quote/1), else: args)]
  end

  def selection_script(adapter),
    do: selection(Support.shell_quote(adapter), @version_timeout_ms)

  defp selection(adapter, discovery_timeout) do
    "tightbeam_codex_adapter=#{adapter}\n" <>
      "tightbeam_codex_discovery_timeout=#{discovery_timeout}\n" <> @selection
  end

  def native_command_program, do: @native_command

  def version_script(adapter), do: version_script(adapter, false, @version_timeout_ms)

  defp version_script(adapter, report_path?, bundle_timeout) do
    report = if report_path?, do: "report-path", else: "version"
    bundle = Support.shell_quote(@native_command <> @bundle_version)

    native =
      if report_path? do
        ~S"""
        if [ -n "$tightbeam_codex_discovery_version" ]; then
          printf '%s\n%s\n' "$CODEX_PATH" "$tightbeam_codex_discovery_version"
        elif version=$("$CODEX_PATH" --version 2>&1); then
          printf '%s\n%s\n' "$CODEX_PATH" "$version"
        else
          status=$?
          printf '%s\n' "$version"
          exit "$status"
        fi
        """
      else
        ~S("$CODEX_PATH" --version)
      end

    ~s"""
    if [ -n "${CODEX_PATH:-}" ]; then
      #{native}
    elif [ -x #{Support.shell_quote(adapter)} ]; then
      node -e #{bundle} #{Support.shell_quote(adapter)} #{report} #{bundle_timeout}
    else
      exit 127
    fi
    """
  end

  def probe(adapter, target, env) do
    cwd = Support.shell_quote(target.cwd)

    deadline = System.monotonic_time(:millisecond) + target.timeout
    discovery_timeout = min(@version_timeout_ms, max(target.timeout - @probe_overhead_ms, 1))
    enter_cwd = "if [ -d #{cwd} ]; then cd #{cwd} || exit 69; fi\n"
    adapter_path = Support.shell_quote(adapter)

    script =
      enter_cwd <>
        selection(adapter_path, discovery_timeout) <>
        ~s"""
        if [ -z "${CODEX_PATH:-}" ] && [ -x #{adapter_path} ]; then exit 125; fi
        exec 2>&1
        """ <> version_script(adapter, true, @version_timeout_ms)

    env = Enum.map(env, fn {key, value} -> key <> "=" <> value end)
    result = run_probe(target, env, script, target.timeout)

    result =
      case result do
        {:ok, {"", 125}} -> probe_bundle(adapter, target, env, enter_cwd, deadline)
        result -> result
      end

    case result do
      {:ok, {output, 0}} when is_binary(output) ->
        case String.split(output, "\n", parts: 2) do
          [bin, version] when byte_size(version) > 0 ->
            {:ok, %{bin: bin, version: String.trim(version)}}

          _ ->
            {:error, {:exec_failed, "invalid Codex version output"}}
        end

      {:ok, {"", 127}} ->
        {:error, :not_found}

      {:ok, {output, status}} when is_binary(output) and is_integer(status) ->
        detail = output |> String.trim() |> Tightbeam.ErrorDiagnostic.redact_text()
        {:error, {:exec_failed, "exit=#{status} output=#{inspect(detail)}"}}

      {:error, {:timeout, ms}} ->
        {:error, {:exec_failed, "timed out after #{ms}ms"}}

      _ ->
        {:error, {:exec_failed, "could not execute the selected Codex CLI"}}
    end
  end

  defp probe_bundle(adapter, target, env, enter_cwd, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      timeout = min(@version_timeout_ms, max(remaining - @probe_overhead_ms, 1))
      script = enter_cwd <> "exec 2>&1\n" <> version_script(adapter, true, timeout)
      run_probe(target, env, script, remaining)
    else
      {:error, {:timeout, target.timeout}}
    end
  end

  defp run_probe(target, env, script, timeout) do
    argv = ["/usr/bin/env" | env ++ ["/bin/sh", "-c", script]]
    Support.bounded_run(target.run, argv, timeout)
  end
end
