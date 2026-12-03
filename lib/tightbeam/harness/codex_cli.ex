defmodule Tightbeam.Harness.CodexCli do
  @moduledoc false

  alias Tightbeam.Harness.Support

  @override "CODEX_PATH"

  # Stock codex-acp uses CODEX_PATH or its package-local dependency. Choose the
  # native executable in the target's launch environment before starting ACP.
  @selection ~S"""
  if [ "${CODEX_PATH+x}" != x ]; then
    selected=$(command -v codex 2>/dev/null || :)
    if [ -n "$selected" ]; then
      case "$selected" in
        /*) ;;
        *) selected="$PWD/$selected" ;;
      esac
      if [ -f "$selected" ] && [ -x "$selected" ]; then
        export CODEX_PATH="$selected"
      fi
    fi
  fi
  """

  def env_names, do: ["PATH", @override]

  def launch_command(adapter, remote?) do
    args = [@selection <> ~s(exec "$@"), "tightbeam-codex", adapter]
    ["/bin/sh", "-c" | if(remote?, do: Enum.map(args, &Support.shell_quote/1), else: args)]
  end

  def selection_script, do: @selection

  def version_script(adapter) do
    ~s"""
    if [ -n "${CODEX_PATH:-}" ]; then
      "$CODEX_PATH" --version
    else
      #{Support.shell_quote(adapter)} cli --version
    fi
    """
  end

  def probe(adapter, target, env) do
    cwd = Support.shell_quote(target.cwd)

    script =
      "if [ -d #{cwd} ]; then cd #{cwd} || exit 69; fi\n" <>
        @selection <>
        ~s"""
        if [ -n "${CODEX_PATH:-}" ]; then
          bin="$CODEX_PATH"
        elif [ -x #{Support.shell_quote(adapter)} ]; then
          bin=#{Support.shell_quote(adapter <> " cli")}
        else
          exit 127
        fi
        if version=$(exec 2>&1; #{version_script(adapter)}); then
          printf '%s\n%s\n' "$bin" "$version"
        else
          status=$?
          printf '%s\n' "$version"
          exit "$status"
        fi
        """

    env = Enum.map(env, fn {key, value} -> key <> "=" <> value end)
    argv = ["/usr/bin/env" | env ++ ["/bin/sh", "-c", script]]

    case Support.bounded_run(target.selector_run, argv, target.timeout) do
      {:ok, {output, 0}} ->
        case String.split(output, "\n", parts: 2) do
          [bin, version] when byte_size(version) > 0 ->
            {:ok, %{bin: bin, version: String.trim(version)}}

          _ ->
            {:error, {:exec_failed, "invalid Codex version output"}}
        end

      {:ok, {"", 127}} ->
        {:error, :not_found}

      {:ok, {output, status}} ->
        detail = output |> String.trim() |> Tightbeam.ErrorDiagnostic.redact_text()
        {:error, {:exec_failed, "exit=#{status} output=#{inspect(detail)}"}}

      {:error, {:timeout, ms}} ->
        {:error, {:exec_failed, "timed out after #{ms}ms"}}

      _ ->
        {:error, {:exec_failed, "could not execute the selected Codex CLI"}}
    end
  end
end
