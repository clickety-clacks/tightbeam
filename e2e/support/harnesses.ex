defmodule Tightbeam.E2E.Harnesses do
  @moduledoc """
  Which harnesses this host can test, and with what.

  Test credentials live in one owner-only directory named by `TB_E2E_KEYS`:

      $TB_E2E_KEYS/claude/.credentials.json   Claude Code credential
      $TB_E2E_KEYS/claude/kind                subscription | api_key
      $TB_E2E_KEYS/codex/auth.json            Codex credential
      $TB_E2E_KEYS/codex/kind                 subscription | api_key
      $TB_E2E_KEYS/antigravity/antigravity-oauth-token
                                              Antigravity's Google sign-in, as the
                                              pinned agy saves it (no `kind`: it
                                              has only this one kind of sign-in)
      $TB_E2E_KEYS/opencode/anthropic-api-key
      $TB_E2E_KEYS/opencode/openai-api-key    The bare API keys OpenCode's legs use.
                                              Without one, that leg uses the claude
                                              or codex credential if it is an API key

  Antigravity has a real leg only: its CLI is the pinned agy release
  (`Tightbeam.E2E.Antigravity.install!/1`), not one on PATH, and it has no
  scripted leg (`scripted?/1`).

  OpenCode has a real leg for each of two providers, named
  `opencode-<provider>`. It is the release its adapter names, installed for the
  run (`Tightbeam.E2E.OpenCode.install!/0`), and its scripted tests take no leg.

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

  @opencode ~w(opencode-anthropic opencode-openai)
  @tested ~w(claude codex antigravity) ++ @opencode

  # Harnesses with a real leg and no scripted one.
  @real_only ~w(antigravity) ++ @opencode

  # Cheapest model each harness can run a turn with. Override per host with
  # TB_E2E_MODEL_<HARNESS> / TB_E2E_EFFORT_<HARNESS>.
  @defaults %{
    "claude" => {"claude-haiku-5-5", "medium"},
    "codex" => {"gpt-5.6-luna", "medium"},
    "antigravity" => {"gemini-helium", "medium"},
    "opencode-anthropic" => {"anthropic/claude-haiku-5-5", "medium"},
    "opencode-openai" => {"openai/gpt-5.6-luna", "medium"}
  }

  @credential_file %{
    "claude" => ".credentials.json",
    "codex" => "auth.json",
    "antigravity" => "antigravity-oauth-token"
  }

  # Where each CLI keeps its credential inside its home.
  @credential_path %{
    "claude" => ".credentials.json",
    "codex" => "auth.json",
    "antigravity" => ".gemini/antigravity-cli/antigravity-oauth-token"
  }

  @probe_timeout_ms 180_000

  @doc "The harnesses the e2e suite tests."
  def tested, do: @tested

  @doc "Whether `name` has scripted legs. Antigravity and OpenCode have only real ones."
  def scripted?(name), do: name not in @real_only

  @doc "Credential file name in `$TB_E2E_KEYS/<harness>/`."
  def credential_file(name), do: Map.fetch!(@credential_file, name)

  @doc "Where the credential lives inside the CLI's own home."
  def credential_path(name), do: Map.fetch!(@credential_path, name)

  @doc """
  The credential kind of a harness's test credential: Antigravity's is always
  a subscription sign-in; the others say theirs in `$TB_E2E_KEYS/<harness>/kind`.
  Nil when that file is missing.
  """
  def kind(%{name: "antigravity"}), do: "subscription"
  def kind(%{name: name}) when name in @opencode, do: "api_key"

  def kind(%{keys_dir: dir}) do
    case File.read(Path.join(dir, "kind")) do
      {:ok, kind} -> String.trim(kind)
      _ -> nil
    end
  end

  @doc """
  Copies a used Claude, Codex ChatGPT, or Antigravity Google sign-in back
  to `$TB_E2E_KEYS` when it changed. Codex refresh tokens are single-use: once
  a copy refreshes, the stored file's refresh token is spent and the next run
  cannot sign in. agy rewrites its sign-in file when it refreshes it, so a
  rotated token is kept the same way. The replace is atomic and the file stays
  mode 0600. Claude copies must contain nonempty access and refresh tokens
  and a future expiry in their OAuth record. Invalid copies, other harnesses
  and API-key credentials are left alone.
  """
  def write_back_credential(%{name: name, kind: "subscription", keys_dir: dir}, used)
      when name in ["claude", "codex", "antigravity"] and is_binary(dir) do
    stored = Path.join(dir, credential_file(name))

    with {:ok, new} <- File.read(used),
         {:ok, old} <- File.read(stored),
         false <- new == old,
         true <- valid_write_back?(name, new) do
      tmp = "#{stored}.#{System.unique_integer([:positive])}.tmp"
      File.write!(tmp, "")
      File.chmod!(tmp, 0o600)
      File.write!(tmp, new)
      File.rename!(tmp, stored)
    end

    :ok
  end

  def write_back_credential(_harness, _used), do: :ok

  defp valid_write_back?("claude", bytes) do
    with {:ok,
          %{
            "claudeAiOauth" => %{
              "accessToken" => access,
              "refreshToken" => refresh,
              "expiresAt" => expiry
            }
          }} <- JSON.decode(bytes),
         true <- is_binary(access) and is_binary(refresh) and is_integer(expiry) do
      String.trim(access) != "" and String.trim(refresh) != "" and
        expiry > System.system_time(:millisecond)
    else
      _ -> false
    end
  end

  defp valid_write_back?(_name, _bytes), do: true

  @doc """
  Every tested harness with `:name`, `:cli_version`, `:model`, `:effort` and
  `:keys_dir`, plus `:available` (`:ok` or `{:not_run, reason}`): whether
  this host can run it at all (CLI on PATH, or for Antigravity a pinned agy
  release for this platform; not excluded).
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
        cli_version: version(name),
        kind: nil,
        keys_dir: keys && Path.join(keys, if(name in @opencode, do: "opencode", else: name))
      }

      Map.put(h, :available, with(:ok <- wanted(name, only), do: cli_present(h)))
    end
  end

  @doc """
  Whether `harness` can run a real leg: its test credential is present and one
  minimal request through its own CLI succeeds. Returns `{:ok, kind}`,
  `{:not_run, reason}` for a missing, rejected or out-of-quota credential, or
  `{:error, reason}` when the pinned release could not be installed.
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

  defp cli_present(%{cli_version: nil, name: "antigravity"}),
    do: {:not_run, "no pinned agy release with a download for this platform"}

  defp cli_present(%{cli_version: nil, name: name}),
    do: {:not_run, "`#{name}` CLI is not on PATH"}

  defp cli_present(_), do: :ok

  defp credentials(%{keys_dir: nil}), do: {:not_run, "TB_E2E_KEYS is not set on this host"}

  defp credentials(%{name: name} = h) when name in @opencode do
    if api_key(h),
      do: {:ok, "api_key"},
      else:
        {:not_run,
         "no API key at $TB_E2E_KEYS/opencode/#{provider(name)}-api-key, and the " <>
           "#{key_owner(name)} test credential is not one"}
  end

  defp credentials(%{keys_dir: dir, name: name}) do
    file = Path.join(dir, credential_file(name))

    cond do
      not File.regular?(file) ->
        {:not_run, "no test credential at $TB_E2E_KEYS/#{name}/#{credential_file(name)}"}

      name == "antigravity" ->
        {:ok, "subscription"}

      true ->
        case File.read(Path.join(dir, "kind")) do
          {:ok, kind} when kind in ["subscription\n", "subscription", "api_key\n", "api_key"] ->
            {:ok, String.trim(kind)}

          _ ->
            {:not_run, "$TB_E2E_KEYS/#{name}/kind must say subscription or api_key"}
        end
    end
  end

  @doc "The provider of an OpenCode leg."
  def provider("opencode-" <> provider), do: provider

  defp key_owner("opencode-anthropic"), do: "claude"
  defp key_owner("opencode-openai"), do: "codex"

  @doc "The API key of an OpenCode leg, or nil."
  def api_key(%{name: name, keys_dir: dir}) do
    owner = Path.join(Path.dirname(dir), key_owner(name))

    with {:error, _} <- File.read(Path.join(dir, "#{provider(name)}-api-key")),
         "api_key" <- kind(%{name: key_owner(name), keys_dir: owner}),
         {:ok, bytes} <- File.read(Path.join(owner, credential_file(key_owner(name)))) do
      case JSON.decode(bytes) do
        {:ok, %{"OPENAI_API_KEY" => key}} -> key
        _ -> String.trim(bytes)
      end
    else
      {:ok, key} -> String.trim(key)
      _ -> nil
    end
  end

  # One minimal real request through the harness's own CLI.
  defp probe(harness, scratch) do
    work = Path.join(scratch, "probe-#{harness.name}")
    File.mkdir_p!(work)
    {cmd, args, env} = probe_command(harness, work, scratch)

    # stdin is closed: `codex exec` otherwise waits on it for more prompt.
    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", ~s(exec "$@" < /dev/null), "probe", cmd | args],
        env:
          Enum.map(env, fn {k, v} -> {to_charlist(k), if(v, do: to_charlist(v), else: false)} end),
        cd: work
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    case collect(port, "", System.monotonic_time(:millisecond) + @probe_timeout_ms) do
      {:exit, _out, 0} ->
        :ok

      {:exit, out, code} ->
        {:not_run,
         "credential check through `#{harness.name}` failed (exit #{code}): " <>
           failure_detail(harness, out, work)}

      :timeout ->
        # Stop the CLI before its credential is written back, so a refresh it
        # makes later cannot be lost.
        tree = [{os_pid, LegGateway.process_command(os_pid)} | LegGateway.capture_tree(os_pid)]
        LegGateway.reap_descendants(tree, 10_000)
        if Port.info(port), do: Port.close(port)

        {:not_run,
         "credential check through `#{harness.name}` did not answer within #{div(@probe_timeout_ms, 1000)}s"}
    end
  rescue
    # The pinned release could not be fetched or verified: not a credential
    # problem, so the leg fails instead of being skipped.
    error in ExUnit.AssertionError ->
      {:error, "its pinned release could not be installed: #{error.message}"}
  after
    work = Path.join(scratch, "probe-#{harness.name}")

    if harness.name not in @opencode,
      do:
        write_back_credential(harness, Path.join([work, "config", credential_path(harness.name)]))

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
  # working state never lands in $TB_E2E_KEYS. Only refreshed subscription
  # sign-ins are copied back (`write_back_credential/2`).
  defp probe_command(h, work, scratch) do
    home = Path.join(work, "home")
    tmp = Path.join(work, "tmp")
    config = Path.join(work, "config")
    for dir <- [home, tmp, config], do: File.mkdir_p!(dir)
    {cmd, args, env} = probe_cli(h, config, scratch)
    base = Enum.reject([{"HOME", home}, {"TMPDIR", tmp}], &List.keymember?(env, elem(&1, 0), 0))
    {cmd, args, base ++ env}
  end

  defp probe_cli(%{name: "claude", kind: "api_key"} = h, config, _scratch) do
    key = h.keys_dir |> Path.join(credential_file("claude")) |> File.read!() |> String.trim()

    {"claude", ["-p", "Reply with the single word OK.", "--model", h.model],
     [{"CLAUDE_CONFIG_DIR", config}, {"ANTHROPIC_API_KEY", key}, {"CLAUDE_CODE_OAUTH_TOKEN", nil}]}
  end

  defp probe_cli(%{name: "claude"} = h, config, _scratch) do
    copy_credential!(h, config)

    {"claude", ["-p", "Reply with the single word OK.", "--model", h.model],
     [
       {"CLAUDE_CONFIG_DIR", config},
       {"ANTHROPIC_API_KEY", nil},
       {"CLAUDE_CODE_OAUTH_TOKEN", nil}
     ]}
  end

  defp probe_cli(%{name: "codex"} = h, config, _scratch) do
    copy_credential!(h, config)

    {"codex", ["exec", "--skip-git-repo-check", "-m", h.model, "Reply with the single word OK."],
     [{"CODEX_HOME", config}, {"OPENAI_API_KEY", nil}]}
  end

  # The pinned agy in print mode, with the scratch config directory as its home
  # and its sign-in read from file storage, as the gateway runs it. Its log
  # goes beside the probe, for the provider's answer to a refused sign-in.
  defp probe_cli(%{name: "antigravity"} = h, config, scratch) do
    for dir <- [".gemini", ".gemini/antigravity-cli"] do
      File.mkdir_p!(Path.join(config, dir))
      File.chmod!(Path.join(config, dir), 0o700)
    end

    File.chmod!(config, 0o700)
    copy_credential!(h, config)

    {Tightbeam.E2E.Antigravity.install!(scratch),
     [
       "-p",
       "Reply with the single word OK.",
       "--model",
       h.model,
       "--log-file",
       Path.join(Path.dirname(config), "agy.log")
     ],
     [
       {"HOME", config},
       {"AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "true"},
       {"AGY_CLI_DISABLE_AUTO_UPDATE", "true"}
     ]}
  end

  # OpenCode with only this key, which it reads from the environment.
  defp probe_cli(%{name: name} = h, config, _scratch) when name in @opencode do
    variable = String.upcase(provider(name)) <> "_API_KEY"

    {Path.join(Tightbeam.E2E.OpenCode.install!(), "opencode"),
     ["run", "--model", h.model, "Reply with the single word OK."],
     [{"HOME", config}, {"OPENCODE_TEST_HOME", config}, {variable, api_key(h)}] ++
       for(dir <- ~w(CONFIG DATA STATE CACHE), do: {"XDG_#{dir}_HOME", Path.join(config, dir)})}
  end

  defp copy_credential!(h, config) do
    target = Path.join(config, credential_path(h.name))
    File.cp!(Path.join(h.keys_dir, credential_file(h.name)), target)
    File.chmod!(target, 0o600)
  end

  # agy answers a refused sign-in by offering an interactive one, so its
  # output is the sign-in link and a timeout; the provider's answer is in its
  # log.
  defp failure_detail(%{name: "antigravity"}, out, work) do
    printed = out |> String.split("\n") |> Enum.reject(&(&1 =~ "https://")) |> Enum.join("\n")

    provider =
      case File.read(Path.join(work, "agy.log")) do
        {:ok, log} ->
          Regex.scan(
            ~r/\] ((?:token refresh failed|keyringAuth: saved token invalid|Unknown auth method)[^\n]*)/,
            log,
            capture: :all_but_first
          )
          |> List.flatten()
          |> List.last()

        _ ->
          nil
      end

    if(provider, do: "agy log: " <> provider <> " / ", else: "") <> tail(printed)
  end

  defp failure_detail(_harness, out, _work), do: tail(out)

  defp tail(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.take(-6)
    |> Enum.join(" / ")
    |> String.slice(0, 600)
  end

  defp model(name) do
    {model, effort} = Map.fetch!(@defaults, name)
    upper = name |> String.upcase() |> String.replace("-", "_")

    {System.get_env("TB_E2E_MODEL_#{upper}") || model,
     System.get_env("TB_E2E_EFFORT_#{upper}") || effort}
  end

  defp version("antigravity"), do: agy_version()

  defp version(name) when name in @opencode,
    do: "opencode #{Tightbeam.Harness.OpenCode.adapter_version()} (installed for the run)"

  defp version(name), do: cli_version(name)

  defp agy_version do
    case Tightbeam.E2E.Antigravity.pinned() do
      %{"version" => version} -> "agy #{version} (pinned)"
      nil -> nil
    end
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
