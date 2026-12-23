defmodule Tightbeam.Sandbox do
  @moduledoc """
  Archetype `[sandbox]`: what a manifest may grant, which process a sandboxed
  session runs in, and the launch spec its host turns into an enforced sandbox.

  A sandboxed session always has its own harness process, whatever the harness,
  under an adapter key whose identity is `sandbox:<account slot>:<session key>`.
  Its parent is the adapter the account's unsandboxed sessions use: account
  parks, credential writes and readiness are decided there.

  The spec is JSON handed to `tightbeam sandbox-exec` on the host where the
  harness runs, placed in front of the harness binary. The host resolves paths,
  writes the sandbox-runtime settings and starts the harness inside, or refuses.
  This module never matches on a harness: each one declares its needs through
  `c:Tightbeam.Harness.sandbox_needs/3`. See `docs/SANDBOX.md`.
  """

  alias Tightbeam.{Archetypes, DB, FeatureFlags, Harness, Org, Placement}
  alias Tightbeam.Harness.Support

  @package "@anthropic-ai/sandbox-runtime"
  @version "0.0.84"

  @tables %{
    "files" => ["read", "write", "deny"],
    "network" => ["domains"],
    "credentials" => ["env", "files"]
  }

  # What a process needs to find programs, its user and its language. LC_* is
  # matched by prefix on the host.
  @base_env ~w(PATH HOME USER LOGNAME SHELL LANG LANGUAGE LC_* TZ TERM COLORTERM)

  @identity_prefix "sandbox:"

  @typedoc "What a manifest's `[sandbox]` grants beyond the locked-down default."
  @type grants :: %{
          read: [String.t()],
          write: [String.t()],
          deny: [String.t()],
          domains: [String.t()],
          credential_env: [String.t()],
          credential_files: [String.t()]
        }

  @doc "The npm package that enforces sandboxes, and the exact version Tightbeam runs."
  def package, do: @package
  def version, do: @version

  @doc false
  def parse_manifest!(nil, _name, _path), do: nil

  def parse_manifest!(raw, name, path) do
    unless FeatureFlags.archetype_sandbox?() do
      raise ArgumentError,
            "archetype #{name} declares [sandbox], and archetype sandboxes are off; " <>
              "start the gateway with TIGHTBEAM_ARCHETYPE_SANDBOX=true to use it: #{path}"
    end

    refuse_unknown!(raw, Map.keys(@tables), "sandbox", path)

    values =
      for {table, keys} <- @tables, into: %{} do
        section = Map.get(raw, table, %{})
        refuse_unknown!(section, keys, "sandbox.#{table}", path)
        {table, Map.new(keys, &{&1, strings!(section, &1, "sandbox.#{table}", path)})}
      end

    files = values["files"]
    credentials = values["credentials"]

    for {field, paths} <- [
          {"sandbox.files.read", files["read"]},
          {"sandbox.files.write", files["write"]},
          {"sandbox.files.deny", files["deny"]},
          {"sandbox.credentials.files", credentials["files"]}
        ],
        entry <- paths,
        do: path!(entry, field, path)

    Enum.each(values["network"]["domains"], &domain!(&1, path))

    %{
      read: files["read"],
      write: files["write"],
      deny: files["deny"],
      domains: values["network"]["domains"],
      credential_env: credentials["env"],
      credential_files: credentials["files"]
    }
  end

  defp refuse_unknown!(table, allowed, where, path) when is_map(table) do
    case Enum.sort(Map.keys(table) -- allowed) do
      [] ->
        :ok

      unknown ->
        raise ArgumentError, "unknown #{where} keys in #{path}: #{Enum.join(unknown, ", ")}"
    end
  end

  defp refuse_unknown!(_value, _allowed, where, path),
    do: raise(ArgumentError, "archetype #{where} must be a table: #{path}")

  defp strings!(section, key, where, path) do
    value = Map.get(section, key, [])

    unless is_list(value) and Enum.all?(value, &(is_binary(&1) and &1 != "")) do
      raise ArgumentError, "archetype #{where}.#{key} must be a list of strings: #{path}"
    end

    value
  end

  defp path!(entry, field, path) do
    if String.contains?(entry, ["*", "?", "["]) do
      raise ArgumentError,
            "archetype #{field} does not take globs, got #{inspect(entry)}: #{path}"
    end

    if String.starts_with?(entry, "~") and entry != "~" and not String.starts_with?(entry, "~/") do
      raise ArgumentError,
            "archetype #{field} paths are absolute, ~/... or relative to the workdir, " <>
              "got #{inspect(entry)}: #{path}"
    end
  end

  defp domain!(entry, path) do
    host = String.replace(entry, ~r/:[1-9][0-9]{0,4}$/, "")
    name = String.replace_prefix(host, "*.", "")

    if name == "" or String.contains?(name, ["*", "/", " "]) do
      raise ArgumentError,
            "archetype sandbox.network.domains entries are host, *.host or host:port, " <>
              "got #{inspect(entry)}: #{path}"
    end
  end

  @doc "Whether this session runs sandboxed. A refused `[sandbox]` still counts."
  @spec sandboxed?(map()) :: boolean()
  def sandboxed?(%{archetype: archetype}) when is_binary(archetype),
    do: Archetypes.sandbox(archetype) != nil

  def sandboxed?(_session), do: false

  @doc "The adapter key of a sandboxed session on one account slot."
  @spec adapter_key(module(), String.t(), String.t(), String.t()) :: Placement.adapter_key()
  def adapter_key(module, slot, session_key, host),
    do: {module.id(), @identity_prefix <> slot <> ":" <> session_key, host}

  @doc "The account slot and session of a sandboxed adapter identity, or nil."
  @spec parse_identity(term()) :: {String.t(), String.t()} | nil
  def parse_identity(@identity_prefix <> rest) do
    case String.split(rest, ":", parts: 2) do
      [slot, session_key] when slot != "" and session_key != "" -> {slot, session_key}
      _ -> nil
    end
  end

  def parse_identity(_identity), do: nil

  @doc "The identity the harness itself would use for this adapter unsandboxed."
  @spec harness_identity(module(), String.t(), String.t()) :: String.t()
  def harness_identity(module, identity, host) do
    case parse_identity(identity) do
      nil ->
        identity

      {slot, session_key} ->
        if Harness.session_adapter_scope?(module),
          do: module.session_adapter_key(session_key, host) |> elem(1),
          else: slot
    end
  end

  @doc "Where a sandboxed session's private temporary files live."
  @spec temp_dir(map(), String.t()) :: String.t()
  def temp_dir(host_config, session_key),
    do: Path.join([Placement.host_workdir_path(host_config, session_key), ".tightbeam", "tmp"])

  @doc """
  Turn a harness's launch plan into the sandboxed launch for this key. Other keys
  return the plan as it is.
  """
  @spec prepare(map(), Placement.adapter_key(), module(), map(), String.t(), keyword()) ::
          {:ok, keyword()} | {:error, Harness.launch_refusal()}
  def prepare(config, {_harness, identity, host}, module, target, home, plan) do
    case parse_identity(identity) do
      nil ->
        {:ok, plan}

      {slot, session_key} ->
        with {:ok, grants} <- grants(config, session_key),
             {:ok, runtime} <- Tightbeam.Spinup.ensure_sandbox_runtime(target) do
          # The parent adapter ran the permission probe in this home.
          plan = Keyword.drop(plan, [:probe_cwd, :probe_model])
          launch = %{slot: slot, session_key: session_key, host: host, runtime: runtime}
          spec = spec(config, launch, grants, module, target, home, plan)
          {:ok, Keyword.put(plan, :sandbox_spec, JSON.encode!(spec))}
        end
    end
  end

  defp grants(config, session_key) do
    with %{archetype: archetype} <- Org.get(Map.get(config, :db, DB), session_key),
         {:ok, grants} <- Archetypes.sandbox(archetype) do
      {:ok, grants}
    else
      {:refused, message} ->
        refusal("archetype_sandbox_refused", "This session's archetype is sandboxed: #{message}")

      # Launching without grants would run outside the sandbox this key names.
      nil ->
        refusal(
          "archetype_sandbox_changed",
          "This session's archetype no longer declares [sandbox]. Retry the turn."
        )
    end
  end

  defp refusal(code, message), do: {:error, %{code: code, message: message}}

  defp spec(config, launch, grants, module, target, home, plan) do
    host_config = target.host_config
    base_dir = host_config.base_dir
    workdir = Placement.host_workdir_path(host_config, launch.session_key)
    launch_env = launch_env(plan)

    needs =
      module.sandbox_needs(target, home, %{
        workdir: workdir,
        shared_home: Tightbeam.Homes.home_path(base_dir, launch.host, module.id()),
        env: launch_env
      })

    %{
      version: 1,
      runtime: launch.runtime,
      workdir: workdir,
      temp: temp_dir(host_config, launch.session_key),
      write: Enum.uniq([home | needs.write]),
      read:
        Enum.uniq(
          [
            Path.join(base_dir, "bin"),
            Path.join(base_dir, "adapters")
          ] ++
            List.wrap(host_config[:cli_bin]) ++
            Map.get(host_config, :toolchain_dirs, []) ++ shipped_skills(target) ++ needs.read
        ),
      hide: needs.hide,
      executables: needs.executables,
      grants: %{
        read: grants.read,
        write: grants.write,
        deny: grants.deny,
        credentials: grants.credential_files
      },
      domains: Enum.uniq([gateway(config, host_config) | needs.domains] ++ grants.domains),
      env: Enum.uniq(@base_env ++ Map.keys(launch_env) ++ needs.env ++ grants.credential_env)
    }
  end

  # Homes link the skills Tightbeam ships from the installed release.
  defp shipped_skills(target) do
    if Support.local?(target), do: [Application.app_dir(:tightbeam, "priv/skills")], else: []
  end

  # The address `Placement.holder_workdir/2` writes for the session's CLI.
  defp gateway(config, %{ssh: nil}), do: "127.0.0.1:#{config.port}"

  defp gateway(_config, _host_config),
    do: :tightbeam |> Application.fetch_env!(:advertised_url) |> url_domain()

  @doc "The allowlist entry for a URL: its host and port."
  @spec url_domain(String.t()) :: String.t()
  def url_domain(url) do
    uri = URI.parse(url)
    host = if String.contains?(uri.host, ":"), do: "[#{uri.host}]", else: uri.host
    port = uri.port || if(uri.scheme in ["wss", "https"], do: 443, else: 80)
    "#{host}:#{port}"
  end

  # Variables the plan sets, on its port or as an `env NAME=value` prefix. A
  # remote value keeps its shell quoting; harnesses read only URLs from it.
  defp launch_env(plan) do
    {_command, assignments, _binary} = split_env(Keyword.fetch!(plan, :cmd))

    prefix =
      Map.new(assignments, fn assignment ->
        [name, value] = String.split(assignment, "=", parts: 2)
        {name, String.trim(value, "'")}
      end)

    plan |> Keyword.get(:env, []) |> Map.new() |> Map.merge(prefix)
  end

  @doc """
  Put the sandbox in front of the harness binary in a host command.

  It goes after any `env NAME=value` prefix, so those values stay out of the
  long-lived command line and the sandbox sees the finished environment. An
  `env -i` loses its `-i`: the sandbox itself drops every name not allowed.
  """
  @spec wrap_command([String.t()], String.t(), String.t() | nil, (String.t() -> String.t())) ::
          [String.t()]
  def wrap_command(command, helper_path, spec, quote \\ & &1)
  def wrap_command(command, _helper_path, nil, _quote), do: command

  def wrap_command(command, helper_path, spec, quote) do
    {before, assignments, binary} = split_env(command)
    before ++ assignments ++ [helper_path, "sandbox-exec", quote.(spec), "--" | binary]
  end

  defp split_env(command) do
    case Enum.find_index(command, &(Path.basename(&1) == "env")) do
      nil ->
        {[], [], command}

      index ->
        {before, [env | rest]} = Enum.split(command, index)
        rest = if List.first(rest) == "-i", do: tl(rest), else: rest

        {assignments, binary} =
          Enum.split_while(rest, &Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*=/, &1))

        {before ++ [env], assignments, binary}
    end
  end
end
