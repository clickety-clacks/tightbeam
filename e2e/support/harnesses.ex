defmodule Tightbeam.E2E.Harnesses do
  @moduledoc """
  Which harnesses this host can test, and with what.

  Test credentials live in one owner-only directory named by `TB_E2E_KEYS`:

      $TB_E2E_KEYS/claude/.credentials.json   Claude Code credential
      $TB_E2E_KEYS/claude/kind                subscription | api_key
      $TB_E2E_KEYS/codex/auth.json            Codex credential
      $TB_E2E_KEYS/codex/kind                 subscription | api_key

  Before a run with real legs (`full`), each harness with credentials makes
  one tiny real request through its own CLI. That request checks the outside dependency, not
  Tightbeam: a harness whose credential is missing, rejected or out of quota
  is reported `not_run` with the CLI's own words and does not fail the run.
  The request also lets the CLI renew a subscription login in place in the
  keys directory, so the copies each test sandbox receives start fresh.

  Pi and Cursor are excluded from testing by operator ruling; see
  `e2e/areas.toml` (`manual:pi`, `manual:cursor`).
  """

  alias Tightbeam.ClientE2E.LegGateway

  @tested ~w(claude codex)

  # Cheapest model each harness can run a turn with. Override per host with
  # TB_E2E_MODEL_<HARNESS> / TB_E2E_EFFORT_<HARNESS>.
  @defaults %{
    "claude" => {"claude-haiku-5-5", "medium"},
    "codex" => {"gpt-5.6-luna", "medium"}
  }

  @credential_file %{"claude" => ".credentials.json", "codex" => "auth.json"}

  @probe_timeout_ms 180_000

  @doc "The harnesses the e2e suite tests."
  def tested, do: @tested

  @doc "Credential file name inside a harness home."
  def credential_file(name), do: Map.fetch!(@credential_file, name)

  @doc """
  Copies a used Codex ChatGPT sign-in back to `$TB_E2E_KEYS/codex/auth.json`
  when it changed. Codex refresh tokens are single-use: once a copy refreshes,
  the stored file's refresh token is spent and the next run cannot sign in.
  The replace is atomic and the file stays mode 0600. Any other harness or
  credential kind is left alone.
  """
  def write_back_credential(%{name: "codex", kind: "subscription", keys_dir: dir}, used)
      when is_binary(dir) do
    stored = Path.join(dir, credential_file("codex"))

    with {:ok, new} <- File.read(used),
         {:ok, old} <- File.read(stored),
         false <- new == old do
      tmp = "#{stored}.#{System.unique_integer([:positive])}.tmp"
      File.write!(tmp, "")
      File.chmod!(tmp, 0o600)
      File.write!(tmp, new)
      File.rename!(tmp, stored)
    end

    :ok
  end

  def write_back_credential(_harness, _used), do: :ok

  @doc """
  Every tested harness with `:name`, `:cli_version`, `:model`, `:effort` and
  `:keys_dir`, plus `:available` (`:ok` or `{:not_run, reason}`): whether
  this host can run it at all (CLI on PATH, not excluded).
  """
  def resolve do
    keys = System.get_env("TB_E2E_KEYS")
    only = System.get_env("TB_E2E_HARNESSES")

    for name <- @tested do
      {model, effort} = model(name)

      h = %{
        name: name,
        model: model,
        effort: effort,
        cli_version: cli_version(name),
        kind: nil,
        keys_dir: keys && Path.join(keys, name)
      }

      Map.put(h, :available, with(:ok <- wanted(name, only), do: cli_present(h)))
    end
  end

  @doc """
  Whether `harness` can run a real leg: its test credential is present and one
  minimal request through its own CLI succeeds. Returns `{:ok, kind}` or
  `{:not_run, reason}`.
  """
  def real_credential(harness, scratch) do
    with {:ok, kind} <- credentials(harness),
         :ok <- probe(%{harness | kind: kind}, scratch) do
      {:ok, kind}
    end
  end

  defp wanted(_name, nil), do: :ok

  defp wanted(name, only) do
    if name in String.split(only, ",", trim: true),
      do: :ok,
      else: {:not_run, "excluded by TB_E2E_HARNESSES=#{only}"}
  end

  defp cli_present(%{cli_version: nil, name: name}),
    do: {:not_run, "`#{name}` CLI is not on PATH"}

  defp cli_present(_), do: :ok

  defp credentials(%{keys_dir: nil}), do: {:not_run, "TB_E2E_KEYS is not set on this host"}

  defp credentials(%{keys_dir: dir, name: name}) do
    file = Path.join(dir, credential_file(name))

    cond do
      not File.regular?(file) ->
        {:not_run, "no test credential at $TB_E2E_KEYS/#{name}/#{credential_file(name)}"}

      true ->
        case File.read(Path.join(dir, "kind")) do
          {:ok, kind} when kind in ["subscription\n", "subscription", "api_key\n", "api_key"] ->
            {:ok, String.trim(kind)}

          _ ->
            {:not_run, "$TB_E2E_KEYS/#{name}/kind must say subscription or api_key"}
        end
    end
  end

  # One minimal real request through the harness's own CLI.
  defp probe(harness, scratch) do
    work = Path.join(scratch, "probe-#{harness.name}")
    File.mkdir_p!(work)
    {cmd, args, env} = probe_command(harness, work)

    # stdin is closed: `codex exec` otherwise waits on it for more prompt.
    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", ~s(exec "$@" < /dev/null), "probe", cmd | args],
        env: Enum.map(env, fn {k, v} -> {to_charlist(k), if(v, do: to_charlist(v), else: false)} end),
        cd: work
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    case collect(port, "", System.monotonic_time(:millisecond) + @probe_timeout_ms) do
      {:exit, _out, 0} ->
        :ok

      {:exit, out, code} ->
        {:not_run,
         "credential check through `#{harness.name}` failed (exit #{code}): #{tail(out)}"}

      :timeout ->
        # Stop the CLI before its credential is written back, so a refresh it
        # makes later cannot be lost.
        tree = [{os_pid, LegGateway.process_command(os_pid)} | LegGateway.capture_tree(os_pid)]
        LegGateway.reap_descendants(tree, 10_000)
        if Port.info(port), do: Port.close(port)

        {:not_run,
         "credential check through `#{harness.name}` did not answer within #{div(@probe_timeout_ms, 1000)}s"}
    end
  after
    work = Path.join(scratch, "probe-#{harness.name}")
    write_back_credential(harness, Path.join([work, "config", credential_file(harness.name)]))
    File.rm_rf(work)
  end

  defp collect(port, out, deadline) do
    receive do
      {^port, {:data, data}} -> collect(port, out <> data, deadline)
      {^port, {:exit_status, code}} -> {:exit, out, code}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end

  # The probe runs with a scratch HOME and TMPDIR, and the CLI's config
  # directory is a scratch copy holding only the credential, so the CLI's
  # working state never lands in $TB_E2E_KEYS. Only a refreshed Codex sign-in
  # is copied back (`write_back_credential/2`).
  defp probe_command(h, work) do
    home = Path.join(work, "home")
    tmp = Path.join(work, "tmp")
    config = Path.join(work, "config")
    for dir <- [home, tmp, config], do: File.mkdir_p!(dir)
    base = [{"HOME", home}, {"TMPDIR", tmp}]
    {cmd, args, env} = probe_cli(h, config)
    {cmd, args, base ++ env}
  end

  defp probe_cli(%{name: "claude", kind: "api_key"} = h, config) do
    key = h.keys_dir |> Path.join(credential_file("claude")) |> File.read!() |> String.trim()

    {"claude", ["-p", "Reply with the single word OK.", "--model", h.model],
     [{"CLAUDE_CONFIG_DIR", config}, {"ANTHROPIC_API_KEY", key}, {"CLAUDE_CODE_OAUTH_TOKEN", nil}]}
  end

  defp probe_cli(%{name: "claude"} = h, config) do
    copy_credential!(h, config)

    {"claude", ["-p", "Reply with the single word OK.", "--model", h.model],
     [
       {"CLAUDE_CONFIG_DIR", config},
       {"ANTHROPIC_API_KEY", nil},
       {"CLAUDE_CODE_OAUTH_TOKEN", nil}
     ]}
  end

  defp probe_cli(%{name: "codex"} = h, config) do
    copy_credential!(h, config)

    {"codex", ["exec", "--skip-git-repo-check", "-m", h.model, "Reply with the single word OK."],
     [{"CODEX_HOME", config}, {"OPENAI_API_KEY", nil}]}
  end

  defp copy_credential!(h, config) do
    file = credential_file(h.name)
    target = Path.join(config, file)
    File.cp!(Path.join(h.keys_dir, file), target)
    File.chmod!(target, 0o600)
  end

  defp tail(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.take(-6)
    |> Enum.join(" / ")
    |> String.slice(0, 600)
  end

  defp model(name) do
    {model, effort} = Map.fetch!(@defaults, name)
    upper = String.upcase(name)

    {System.get_env("TB_E2E_MODEL_#{upper}") || model,
     System.get_env("TB_E2E_EFFORT_#{upper}") || effort}
  end

  @doc "`<cli> --version`, or nil when the CLI is absent."
  def cli_version(cli) do
    case System.find_executable(cli) do
      nil ->
        nil

      path ->
        case System.cmd(path, ["--version"], stderr_to_stdout: true) do
          {out, 0} ->
            out |> String.split("\n", trim: true) |> List.first() |> to_string() |> String.trim()

          {out, code} ->
            "unknown (exit #{code}: #{tail(out)})"
        end
    end
  rescue
    error -> "unknown (#{Exception.message(error)})"
  end
end
