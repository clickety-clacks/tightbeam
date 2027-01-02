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

  alias Tightbeam.FeatureFlags

  require Logger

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

  # As everywhere Tightbeam reaches out: a host that does not answer fails.
  @ssh_opts ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]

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

  @doc "The adapter key of a sandboxed session on one account slot."
  @spec adapter_key(module(), String.t(), String.t(), String.t()) ::
          {atom(), String.t(), String.t()}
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

  @doc """
  A sandboxed session's own directory on its host: the harness `home`, `tmp` and
  `identity` in it are the session's to write. The directory itself is not, so an
  agent cannot replace one of them with a link before its next launch.
  """
  @spec root(map(), String.t()) :: String.t()
  def root(host_config, session_key) do
    digest = :crypto.hash(:sha256, session_key) |> Base.encode16(case: :lower)
    Path.join([host_config.base_dir, "sandboxes", binary_part(digest, 0, 16)])
  end

  @doc "The session's private home for one harness."
  def home_dir(host_config, session_key, harness),
    do: Path.join([root(host_config, session_key), "home", to_string(harness)])

  @doc "Where the session's private temporary files live."
  def temp_dir(host_config, session_key), do: Path.join(root(host_config, session_key), "tmp")

  @doc "Where a harness that reads its session's instructions from a file finds them."
  def identity_dir(host_config, session_key),
    do: Path.join(root(host_config, session_key), "identity")

  @doc """
  Start a sandboxed session's private home afresh for a launch: whatever the agent
  left there goes, except what `c:Tightbeam.Harness.sandbox_home/2` keeps, and the
  account's sign-in and settings are copied in from the home it names.
  """
  @spec reset_home(map(), module(), String.t(), String.t()) :: String.t()
  def reset_home(target, module, account_home, session_key) do
    root = root(target.host_config, session_key)
    home = home_dir(target.host_config, session_key, module.id())
    contents = module.sandbox_home(target, account_home)
    q = &shell_quote/1

    # What is kept, and the real folders it is in, stay where they are.
    kept = Enum.map_join(contents.keep, " ", &"-path #{q.("./" <> &1)} -prune -o")

    above =
      contents.keep
      |> Enum.flat_map(fn path ->
        path |> Path.dirname() |> Path.split() |> Enum.scan(&Path.join(&2, &1))
      end)
      |> Enum.reject(&(&1 == "."))
      |> Enum.uniq()
      |> Enum.map_join(" ", &"-type d -path #{q.("./" <> &1)} -o")

    copies =
      for {entry, source} <- copies(contents) do
        to = Path.join(home, entry)

        "if [ -f #{q.(source)} ]; then mkdir -p #{q.(Path.dirname(to))}; " <>
          "cp -p #{q.(source)} #{q.(to)}; fi\n"
      end

    # A folder that would not go could still hold a link, and `cp` follows links.
    cleared =
      contents
      |> copies()
      |> Enum.flat_map(fn {entry, _source} ->
        [name | above] = entry |> Path.split() |> Enum.scan(&Path.join(&2, &1)) |> Enum.reverse()
        [{"-e", name} | Enum.map([name | above], &{"-L", &1})]
      end)
      |> Enum.uniq()
      |> Enum.map_join("\n", fn {test, name} ->
        path = Path.join(home, name)
        "if [ #{test} #{q.(path)} ]; then echo #{q.("cannot clear #{path}")}; exit 1; fi"
      end)

    script = """
    set -eu
    mkdir -p #{q.(home)} #{q.(Path.join(root, "tmp"))} #{q.(Path.join(root, "identity"))}
    chmod 700 #{q.(home)} 2>/dev/null || :
    chmod 1777 #{q.(Path.join(root, "tmp"))}
    #{open_folders(home)}
    (cd #{q.(home)} && find . -mindepth 1 #{kept} #{above} -prune -exec rm -rf -- {} +) 2>/dev/null || :
    #{cleared}
    # Antigravity refuses a profile that others can read.
    umask 077
    #{copies}
    """

    {output, status} = target.sh.(host_script(target, script))

    if status != 0,
      do: raise("could not prepare the sandbox home #{home} (exit #{status}): #{output}")

    home
  end

  @doc """
  Remove a private directory `reset_home/4` made for `session_key`, with
  everything in it. For a short-lived home that nothing is kept from.
  """
  @spec discard(map(), String.t()) :: :ok | {:error, String.t()}
  def discard(target, session_key) do
    root = root(target.host_config, session_key)
    path = shell_quote(root)
    script = "set -eu\n#{open_folders(root)}\nrm -rf -- #{path}\n"

    case target.sh.(host_script(target, script)) do
      {_output, 0} -> :ok
      {output, status} -> {:error, "could not remove #{root} (exit #{status}): #{output}"}
    end
  end

  @doc "Every file a private home starts with, and where it comes from."
  def copies(contents),
    do:
      Enum.map(contents.sign_in, fn {entry, source, _renews} -> {entry, source} end) ++
        contents.copy

  # An agent can close a folder of its own, and `rm` needs it open. On macOS it can
  # also mark a file unchangeable. This follows no link, so it changes nothing
  # outside.
  defp open_folders(directory) do
    path = shell_quote(directory)

    "changeable=\n" <>
      "if command -v chflags >/dev/null; then " <>
      "changeable='( -flags +uchg,uappnd -exec chflags -h nouchg,nouappnd {} ; -o -true )'; fi\n" <>
      "find #{path} $changeable -type d ! -perm -700 -exec chmod u+rwx {} \\; 2>/dev/null || :"
  end

  @doc """
  Remove links a sandboxed agent made at folders Tightbeam writes in, in its
  workdir. Tightbeam writes from outside the sandbox and would follow them. The
  files themselves go in by a rename (`Harness.Support.replace_file!/4`), which
  follows none. Name a folder before what is in it.
  """
  @spec unlink(map(), String.t(), [String.t()]) :: :ok
  def unlink(target, directory, names) do
    script =
      Enum.map_join(names, "\n", fn name ->
        path = shell_quote(Path.join(directory, name))
        "if [ -L #{path} ]; then rm -f -- #{path}; fi"
      end)

    {output, status} = target.sh.(host_script(target, "set -e\n" <> script))
    if status != 0, do: raise("could not clear links in #{directory}: #{output}")
    :ok
  end

  # A harness names a conversation folder after the directory it finds itself in,
  # which for a workdir that is a link is where the link leads.
  defp real_path(target, directory) do
    case target.sh.(host_script(target, "cd #{shell_quote(directory)} && pwd -P")) do
      {"/" <> _ = path, 0} -> String.trim_trailing(path, "\n")
      _ -> directory
    end
  end

  defp host_script(%{host_config: %{ssh: nil}}, script), do: ["/bin/sh", "-c", script]

  defp host_script(%{host_config: %{ssh: ssh}}, script),
    do: ["ssh" | @ssh_opts] ++ [ssh, "sh", "-c", shell_quote(script)]

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  @doc "The model a session's private home was last pinned to, for its next launch."
  def pinned_model(session_key), do: :persistent_term.get({__MODULE__, :model, session_key}, nil)

  @doc "Forget a retired session's model."
  def unpin_model(session_key), do: :persistent_term.erase({__MODULE__, :model, session_key})

  def pin_model(session_key, model) do
    if pinned_model(session_key) != model,
      do: :persistent_term.put({__MODULE__, :model, session_key}, model)

    :ok
  end

  @doc """
  The spec of a sandboxed launch, or the harness's refusal. `plan` is the
  harness's own launch plan. `launch` has the session's `session_key`, `workdir`
  and `grants`, the installed `runtime`, the `shared_home` of the harness on the
  host, the `account_home` the account's unsandboxed sessions use, and `log`, the
  file the harness writes its errors to.
  """
  @spec spec(map(), map(), module(), map(), String.t(), keyword()) ::
          {:ok, String.t()} | {:refuse, String.t()}
  def spec(config, launch, module, target, home, plan) do
    launch_env = launch_env(plan)

    context = %{
      workdir: real_path(target, launch.workdir),
      shared_home: launch.shared_home,
      env: launch_env,
      granted_env: launch.grants.credential_env
    }

    with %{} = needs <- module.sandbox_needs(target, home, context),
         do: {:ok, JSON.encode!(spec(config, launch, module, target, home, launch_env, needs))}
  end

  defp spec(config, launch, module, target, home, launch_env, needs) do
    host_config = target.host_config
    base_dir = host_config.base_dir
    %{session_key: session_key, grants: grants} = launch

    sign_in =
      for {entry, source, renews} <- module.sandbox_home(target, launch.account_home).sign_in,
          do: %{inside: entry, outside: source, renews: renews}

    # On the gateway's host the harness writes its errors straight to this file.
    log = if target.host_config.ssh == nil, do: [launch.log], else: []

    %{
      version: 1,
      runtime: launch.runtime,
      workdir: launch.workdir,
      temp: temp_dir(host_config, session_key),
      home: home,
      sign_in: sign_in,
      write: Enum.uniq([home, identity_dir(host_config, session_key) | needs.write]),
      protect:
        Enum.uniq([Path.join(home, ".tightbeam"), Path.join(home, "skills") | needs.protect]),
      read:
        Enum.uniq(
          [
            Path.join(base_dir, "bin"),
            Path.join(base_dir, "adapters")
          ] ++
            List.wrap(host_config[:cli_bin]) ++
            Map.get(host_config, :toolchain_dirs, []) ++
            shipped_skills(target) ++ log ++ needs.read
        ),
      switches: needs.switches,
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
    if target.host_config.ssh == nil,
      do: [Application.app_dir(:tightbeam, "priv/skills")],
      else: []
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
