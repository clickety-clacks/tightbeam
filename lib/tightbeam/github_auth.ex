defmodule Tightbeam.GithubAuth do
  @moduledoc """
  The gateway-side brain for the GitHub host capability: where the banked
  credential lives, which hostnames count as GitHub, and whether a host is
  actually live — judged against the store agents read, never the operator's
  ambient one. See docs/GITHUB-AUTH.md for the capability model.

  This deliberately mirrors the model-provider split: the Rust CLI owns the
  ceremony (`tightbeam onboard github`) and the agent-side guard
  (`tightbeam github-auth-check`), because those must run where the gateway
  does not exist — agent shells, satellites. Everything gateway-resident
  (doctor, placement, future readiness gates) asks this module instead of
  growing its own opinion. The two sides are pinned to the same spec and the
  same probe sequence; neither consults the other at runtime.
  """

  require Logger

  @doc """
  The banked GitHub CLI config dir for a base dir. One shared dir, not
  per-hostname: GH_CONFIG_DIR is single-valued while gh's hosts.yml natively
  holds every hostname.
  """
  @spec config_dir(String.t()) :: String.t()
  def config_dir(base_dir), do: Path.join([base_dir, "auth", "github", "gh"])

  @doc """
  The environment every GitHub probe and every agent process gets.
  Unconditional, banked or not: an absent dir must probe as needs_onboarding,
  never as whatever the operator shell's ambient gh config (or the login
  keychain, unreadable from daemon-descended processes) can reach.
  """
  @spec env(String.t()) :: [{String.t(), String.t()}]
  def env(base_dir), do: [{"GH_CONFIG_DIR", config_dir(base_dir)}]

  @doc """
  The GitHub hostname of a remote URL, or nil when the remote is not a
  recognized GitHub host. Currently github.com and *.github.com only — GHE
  hostnames onboard and operate through gh's native multi-host support, but
  are not yet recognized here or by the shell guard.
  """
  @spec hostname(term()) :: String.t() | nil
  def hostname(remote_url) when is_binary(remote_url) do
    cond do
      String.starts_with?(remote_url, "https://") or String.starts_with?(remote_url, "http://") ->
        remote_url |> URI.parse() |> Map.get(:host) |> known_host()

      String.starts_with?(remote_url, "ssh://") ->
        remote_url |> URI.parse() |> Map.get(:host) |> known_host()

      String.starts_with?(remote_url, "git@") ->
        case String.split(remote_url, ["@", ":"], parts: 3) do
          ["git", host, _path] -> known_host(host)
          _ -> nil
        end

      true ->
        nil
    end
  end

  def hostname(_remote_url), do: nil

  @doc """
  The live readiness probe: gh auth, gh api identity, and git ls-remote for
  the given remote, all run with the banked GH_CONFIG_DIR. Returns
  `{:ok, %{account: name, git_protocol: protocol, gh_path: path, storage: "file"}}` or
  `{:error, state, scrubbed_detail}` with the spec's state names.
  """
  @spec probe(String.t(), String.t(), String.t()) ::
          {:ok,
           %{
             account: String.t(),
             git_protocol: String.t() | nil,
             gh_path: String.t(),
             storage: String.t()
           }}
          | {:error, atom(), String.t()}
  def probe(base_dir, hostname, remote_url) do
    env = env(base_dir)

    with {:gh, path} when is_binary(path) <- {:gh, System.find_executable("gh")},
         # No --active, as in cli/src/github_auth/probe.rs: older gh rejects it.
         {:auth, {:ok, {_out, 0}}} <-
           {:auth,
            bounded_cmd("gh", ["auth", "status", "--hostname", hostname],
              stderr_to_stdout: true,
              env: env
            )},
         {:api, {:ok, {account, 0}}} <-
           {:api,
            bounded_cmd("gh", ["api", "--hostname", hostname, "user", "--jq", ".login"],
              stderr_to_stdout: true,
              env: env
            )},
         {:git, {:ok, {_out, 0}}} <-
           {:git,
            bounded_cmd("git", ["ls-remote", remote_url, "HEAD"],
              stderr_to_stdout: true,
              env: env
            )} do
      {:ok,
       %{
         account: String.trim(account),
         git_protocol: git_protocol(env),
         gh_path: path,
         storage: "file"
       }}
    else
      {:gh, nil} ->
        {:error, :missing_cli,
         "gh is missing from PATH; PATH searched: #{System.get_env("PATH") || ""}"}

      {_step, :timeout} ->
        {:error, :unknown, "GitHub readiness probe timed out"}

      {_step, :error} ->
        {:error, :unknown, "GitHub readiness probe could not run"}

      {:auth, {:ok, {detail, _status}}} ->
        # gh reports a rate-limited 403 exactly like a bad token ("The token
        # ... is invalid"), so ask GitHub how it answers this account before
        # calling the token invalid. Mirrors cli/src/github_auth/probe.rs.
        limit =
          if String.contains?(String.downcase(detail), "invalid"),
            do: rate_limit_refusal(hostname, env)

        case limit do
          nil -> {:error, :needs_onboarding, scrub_detail(detail)}
          limit -> {:error, :rate_limited, rate_limited_detail(limit)}
        end

      {:api, {:ok, {detail, _status}}} ->
        case classify_api_failure(detail) do
          :rate_limited ->
            detail =
              case rate_limit_refusal(hostname, env) do
                nil -> scrub_detail(detail)
                limit -> rate_limited_detail(limit)
              end

            {:error, :rate_limited, detail}

          state ->
            {:error, state, scrub_detail(detail)}
        end

      {:git, {:ok, {detail, _status}}} ->
        {:error, :git_unready, scrub_detail(detail)}
    end
  end

  @doc """
  Redact token material from probe output before it is surfaced anywhere.
  Held to the same width as the Rust scrubber (cli/src/github_auth/redact.rs):
  every gh token prefix — which also covers token-as-username URLs, since the
  token substring itself is redacted wherever it appears — plus user:password
  userinfo under any URL scheme, not just https.
  """
  @spec scrub_detail(term()) :: String.t()
  def scrub_detail(detail) do
    detail
    |> to_string()
    |> String.replace(~r/github_pat_[A-Za-z0-9_]+/, "[redacted]")
    |> String.replace(~r/gh[opusr]_[A-Za-z0-9_]+/, "[redacted]")
    |> String.replace(~r{([a-zA-Z][a-zA-Z0-9+.-]*://)[^/\s:@]+:[^@\s]+@}, "\\1[redacted]@")
    |> String.trim()
  end

  # Bounded like the Rust probes (bank.rs PROBE_TIMEOUT): an unbounded
  # `git ls-remote` against an unreachable host would hang doctor, and the
  # spec says a timeout is `unknown`, never live. `:brutal_kill` may leave
  # the OS child to die on its closed port — acceptable for an operator
  # diagnostic.
  @probe_timeout_ms 15_000

  defp bounded_cmd(cmd, args, opts) do
    task =
      Task.async(fn ->
        try do
          {:ok, System.cmd(cmd, args, opts)}
        rescue
          error -> {:error, probe_exit_class(error)}
        catch
          kind, reason -> {:error, "#{kind}/#{probe_exit_class(reason)}"}
        end
      end)

    case Task.yield(task, @probe_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, result}} ->
        {:ok, result}

      {:ok, {:error, class}} ->
        Logger.warning("GitHub probe command failed (#{class})")
        :error

      {:exit, reason} ->
        Logger.warning("GitHub probe command exited (#{probe_exit_class(reason)})")
        :error

      nil ->
        :timeout
    end
  end

  defp probe_exit_class({error, stacktrace}) when is_exception(error) and is_list(stacktrace),
    do: probe_exit_class(error)

  defp probe_exit_class(%ErlangError{original: reason})
       when reason in [:enoent, :eacces, :eperm, :enoexec],
       do: reason

  defp probe_exit_class(error) when is_exception(error), do: inspect(error.__struct__)

  defp probe_exit_class(reason) when reason in [:normal, :shutdown, :killed, :timeout],
    do: reason

  defp probe_exit_class(_reason), do: "exit"

  defp known_host(nil), do: nil

  defp known_host(host) do
    cond do
      host == "github.com" -> host
      String.ends_with?(host, ".github.com") -> host
      true -> nil
    end
  end

  # Whether GitHub refuses this account's API requests because its rate
  # limit is used up: `%{reset: unix_seconds | nil}`, else nil. Repeats an
  # authenticated request with -i and reads the answer's own status line,
  # headers and body: a 403 or 429 carrying x-ratelimit-remaining: 0 or
  # GitHub's "API rate limit exceeded" message is a rate limit; a bad token
  # gets 401. The rate_limit endpoint cannot decide this: it has
  # been seen to report quota left in its core bucket while GitHub refused
  # the account's requests as over the limit. Mirrors
  # cli/src/github_auth/probe.rs.
  defp rate_limit_refusal(hostname, env) do
    args = [
      "-c",
      ~s(exec "$@" 2>/dev/null),
      "gh-rate-limit",
      "gh",
      "api",
      "--hostname",
      hostname,
      "user",
      "-i"
    ]

    case bounded_cmd("/bin/sh", args, env: env) do
      {:ok, {response, _status}} -> parse_rate_limit_refusal(response)
      _ -> nil
    end
  end

  defp parse_rate_limit_refusal(response) do
    [status_line | rest] = String.split(response, ~r/\r?\n/)

    headers =
      rest
      |> Enum.take_while(&(String.trim(&1) != ""))
      |> Enum.flat_map(fn line ->
        case String.split(line, ":", parts: 2) do
          [name, value] -> [{String.downcase(String.trim(name)), String.trim(value)}]
          _ -> []
        end
      end)
      |> Map.new()

    says_rate_limited =
      headers["x-ratelimit-remaining"] == "0" or
        String.contains?(String.downcase(response), "api rate limit exceeded")

    with [_protocol, status | _] when status in ["403", "429"] <- String.split(status_line),
         true <- says_rate_limited do
      reset =
        case Integer.parse(headers["x-ratelimit-reset"] || "") do
          {reset, ""} -> reset
          _ -> nil
        end

      %{reset: reset}
    else
      _ -> nil
    end
  end

  defp rate_limited_detail(%{reset: reset}) do
    when_text =
      with reset when is_integer(reset) <- reset,
           {:ok, at} <- DateTime.from_unix(reset) do
        "It resets at #{Calendar.strftime(at, "%H:%M")} UTC, " <>
          minutes_from_now(reset - System.os_time(:second))
      else
        _ -> "GitHub did not say when it resets"
      end

    "GitHub's API rate limit for this account is used up. #{when_text}. The sign-in is fine"
  end

  defp minutes_from_now(seconds) do
    case div(seconds + 59, 60) do
      minutes when minutes <= 1 -> "in about a minute"
      minutes -> "in about #{minutes} minutes"
    end
  end

  defp git_protocol(env) do
    args = ["-c", ~s(exec "$@" 2>/dev/null), "gh-config", "gh", "config", "get", "git_protocol"]

    case bounded_cmd("/bin/sh", args, env: env) do
      {:ok, {protocol, 0}} ->
        protocol = String.trim(protocol)
        if protocol == "", do: nil, else: protocol

      {:ok, {_output, 1}} ->
        nil

      {:ok, {_output, status}} ->
        Logger.warning("GitHub protocol lookup failed (exit #{status})")
        nil

      :timeout ->
        Logger.warning("GitHub protocol lookup timed out")
        nil

      :error ->
        nil
    end
  end

  # Keyword sets are part of the cross-language contract: the Rust classifier
  # (cli/src/github_auth/probe.rs) must classify identically — "invalid oauth
  # token" and "not logged into any accounts" both mean needs_onboarding on
  # both sides. "auth" deliberately catches oauth, authentication, and
  # unauthorized. Public only for the parity test.
  @doc false
  def classify_api_failure(detail) do
    down = String.downcase(to_string(detail))

    cond do
      String.contains?(down, "rate limit") ->
        :rate_limited

      String.contains?(down, "scope") or String.contains?(down, "forbidden") or
          String.contains?(down, "403") ->
        :insufficient_scope

      String.contains?(down, "auth") or String.contains?(down, "not logged") or
          String.contains?(down, "401") ->
        :needs_onboarding

      true ->
        :unknown
    end
  end
end
