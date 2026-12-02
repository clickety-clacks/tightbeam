defmodule Tightbeam.Harness.Antigravity do
  @moduledoc """
  Antigravity ACP discovery and the opt-in local interactive profile.
  """

  @behaviour Tightbeam.Harness
  alias Tightbeam.Harness.Support

  @external_resource Path.expand("../../../priv/antigravity/pre_invocation.py", __DIR__)
  @identity_hook File.read!(@external_resource)

  @cli_settings %{
    "agentMode" => "",
    "allowNonWorkspaceAccess" => false,
    "enableTerminalSandbox" => false,
    "toolPermission" => "strict"
  }
  @interactive_version "1.5.21"

  @impl true
  def id, do: :antigravity
  @impl true
  def wire_name, do: "antigravity"
  @impl true
  def credential_provider, do: :antigravity
  @impl true
  def credential_env_vars, do: []
  @impl true
  def default_model, do: Tightbeam.Model.new("auto")
  @impl true
  def install_package, do: "agy"
  @impl true
  def cli_binary, do: "agy"
  def adapter_version, do: @interactive_version

  @impl true
  def wire_projection do
    JSON.encode!(%{
      id: wire_name(),
      wire_name: wire_name(),
      install_package: install_package(),
      cli_binary: cli_binary(),
      process_markers: ["agy acp"],
      satellite: false
    })
  end

  def configured? do
    Tightbeam.FeatureFlags.antigravity_interactive?() and supported_platform?() and
      Enum.all?([:antigravity_cli, :antigravity_native_home], fn setting ->
        case Application.get_env(:tightbeam, setting) do
          path when is_binary(path) -> Path.type(path) == :absolute
          _ -> false
        end
      end)
  end

  defp supported_platform? do
    :os.type() == {:unix, :darwin} and
      String.starts_with?(to_string(:erlang.system_info(:system_architecture)), [
        "aarch64-",
        "arm64-"
      ])
  end

  @impl true
  def ensure_adapter(target) do
    with {:ok, %{bin: bin}} <- probe_cli(target), do: {:ok, bin}
  end

  @impl true
  def probe_cli(target) do
    if Support.local?(target) and configured?() do
      binary = Application.get_env(:tightbeam, :antigravity_cli)

      with {:ok, %{platform: :darwin_arm64, version: version}} <- runtime(:cli, binary) do
        {:ok, %{bin: binary, version: version}}
      else
        _ -> launch_refusal(:unverified_antigravity_runtime)
      end
    else
      launch_refusal(:unsupported_antigravity_interactive_runtime)
    end
  end

  @impl true
  def owned_home_entries, do: []

  @impl true
  def reconcile_home(_target, home, _desired), do: %{home_path: home}

  @impl true
  def credential_ready?(target, _home), do: Support.local?(target) and configured?()

  @impl true
  def credential_live?(_target, _home, _opts), do: {:unknown, :native_antigravity_sign_in}

  @impl true
  def install_cli_projection(_cli_bin), do: :ok

  @impl true
  def fetch_catalog(state), do: Tightbeam.Harness.Antigravity.Catalog.fetch(state)

  def identity_hook_source, do: @identity_hook

  def identity_digest(guidance) when is_binary(guidance),
    do: Base.encode16(:crypto.hash(:sha256, guidance), case: :lower)

  def project_identity(home, cwd, guidance, opts \\ [])

  def project_identity(home, cwd, guidance, opts)
      when is_binary(home) and is_binary(cwd) and is_binary(guidance) do
    digest = identity_digest(guidance)
    wiring = %{identity_wiring(home, cwd) | python: Keyword.get(opts, :python, "/usr/bin/python3")}
    hooks = Path.join([cwd, ".agents", "hooks.json"])
    directory = Path.dirname(wiring.wrapper)

    with :absolute <- Path.type(cwd),
         :absolute <- Path.type(home),
         true <- String.trim(guidance) != "",
         :ok <- private_directory(home),
         :ok <- ensure_identity_directory(Path.dirname(hooks)),
         {:ok, current} <- read_identity_hooks(hooks),
         :ok <- ensure_identity_directory(Path.dirname(directory)),
         :ok <- ensure_identity_directory(directory),
         :ok <- write_identity_entry(wiring.wrapper, @identity_hook),
         :ok <- verify_owned_identity_hook(current, cwd, wiring),
         {:ok, definition} <- identity_definition(cwd, wiring, digest),
         :ok <- replace_identity_text(wiring.identity, guidance),
         :ok <- replace_identity_hooks(hooks, current, Map.merge(current, definition)),
         :ok <- check_identity_wiring(cwd, wiring, digest) do
      :ok
    else
      _ -> {:error, :antigravity_identity_hook_unverified}
    end
  end

  def identity_wiring(home, cwd) do
    directory = Path.join([home, "tightbeam-identity", identity_digest(cwd)])

    %{
      python: "/usr/bin/python3",
      wrapper: Path.join(directory, "pre-invocation.py"),
      identity: Path.join(directory, "identity.txt")
    }
  end

  defp ensure_identity_directory(path) do
    case File.mkdir(path) do
      :ok ->
        :ok

      {:error, :eexist} ->
        with {:ok, %File.Stat{type: :directory}} <- File.lstat(path), do: :ok

      error ->
        error
    end
  end

  defp write_identity_entry(path, contents) do
    case File.write(path, contents, [:exclusive]) do
      :ok ->
        File.chmod(path, 0o600)

      {:error, :eexist} ->
        with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
             {:ok, ^contents} <- File.read(path),
             do: :ok

      error ->
        error
    end
  end

  defp read_identity_hooks(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        {:ok, %{}}

      {:ok, %File.Stat{type: :regular}} ->
        with {:ok, contents} <- File.read(path),
             {:ok, hooks} when is_map(hooks) <- JSON.decode(contents) do
          {:ok, hooks}
        else
          _ -> {:error, :antigravity_identity_hook_unverified}
        end

      _ ->
        {:error, :antigravity_identity_hook_unverified}
    end
  end

  defp verify_owned_identity_hook(hooks, cwd, wiring) do
    case Map.fetch(hooks, "tightbeam-identity") do
      :error ->
        :ok

      {:ok, %{"PreInvocation" => [%{"command" => command}]} = group} when is_binary(command) ->
        with [digest] <- Regex.run(~r/[a-f0-9]{64}\z/, command),
             {:ok, %{"tightbeam-identity" => ^group}} <-
               identity_definition(cwd, wiring, digest),
             do: :ok

      _ ->
        :error
    end
  end

  defp identity_definition(cwd, %{python: python, wrapper: wrapper, identity: identity}, digest) do
    command = [python, "-I", wrapper, "definition", python, cwd, identity, digest]

    with {:ok, {json, 0}} <-
           Support.bounded_run(fn [binary | args] -> System.cmd(binary, args) end, command, 3_000),
         {:ok, %{"tightbeam-identity" => %{"PreInvocation" => [_]}} = definition}
         when map_size(definition) == 1 <- JSON.decode(json) do
      {:ok, definition}
    else
      _ -> {:error, :antigravity_identity_hook_unverified}
    end
  end

  defp replace_identity_hooks(_path, current, current), do: :ok

  defp replace_identity_hooks(path, current, updated) do
    replace_identity_file(path, JSON.encode!(updated), fn ->
      read_identity_hooks(path) == {:ok, current}
    end)
  end

  defp replace_identity_text(path, guidance) do
    existing = File.lstat(path)

    case existing do
      {:error, :enoent} ->
        write_identity_entry(path, guidance)

      {:ok, %File.Stat{type: :regular}} ->
        if File.read(path) == {:ok, guidance},
          do: :ok,
          else: replace_identity_file(path, guidance, fn -> File.lstat(path) == existing end)

      error ->
        error
    end
  end

  defp replace_identity_file(path, bytes, unchanged?) do
    temporary = path <> ".tightbeam-#{System.unique_integer([:positive])}"

    with :ok <- write_identity_entry(temporary, bytes) do
      try do
        if unchanged?.(), do: File.rename(temporary, path), else: :error
      after
        File.rm(temporary)
      end
    end
  end

  @impl true
  def session_config(_session, _guidance) do
    %{
      meta: %{},
      effort_config: "effort",
      resident_model_switch: :in_place,
      canonical_model_prefixes: ["gemini-", "claude-"],
      confirmed_model_ids_only: true
    }
  end

  @impl true
  def classify_auth_event(_event), do: :unknown
  @impl true
  def classify_subagent_event(_event), do: :skip

  def check_identity_wiring(cwd, %{python: python, wrapper: wrapper, identity: identity}, digest)
      when is_binary(cwd) and is_binary(python) and is_binary(wrapper) and is_binary(identity) and
             is_binary(digest) do
    command = [python, "-I", wrapper, "check", python, cwd, identity, digest]

    with true <- Enum.all?([python, wrapper, cwd, identity], &(Path.type(&1) == :absolute)),
         {:ok, %{"tightbeam-identity" => _}} <-
           read_identity_hooks(Path.join([cwd, ".agents", "hooks.json"])),
         {:ok, @identity_hook} <- File.read(wrapper),
         {:ok, {_, 0}} <-
           Support.bounded_run(
             fn [binary | args] -> System.cmd(binary, args, stderr_to_stdout: true) end,
             command,
             3_000
           ) do
      :ok
    else
      _ -> {:error, :antigravity_identity_hook_unverified}
    end
  end

  def check_identity_wiring(_cwd, _wiring, _digest),
    do: {:error, :antigravity_identity_hook_unverified}

  @runtimes %{
    cli: [
      %{
        platform: :linux_x86_64,
        version: "1.5.18",
        sha256: "7c96ad8c944c1a8d195ca34d2041a3d74d5166c96662b52183b748a3c455d52f",
        args: ["acp"]
      },
      %{
        platform: :darwin_arm64,
        version: @interactive_version,
        sha256: "fcfb9a1f8858539d5614be91dd7466becaeeb7df48ef046c6bfa13594478c905",
        args: ["acp"]
      }
    ],
    registry: [
      %{
        platform: :linux_x86_64,
        version: "1.5.2",
        sha256: "f472860b79c4816a32817e589afdb01cec0ca731e5fa428eae873b14be12387f",
        args: ["--uid="]
      }
    ]
  }

  def runtime(distribution, path) when is_binary(path) do
    with [_ | _] = candidates <- Map.get(@runtimes, distribution),
         :absolute <- Path.type(path),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(path),
         true <- Bitwise.band(mode, 0o111) != 0,
         digest <- sha256(path),
         %{platform: platform, version: version, args: args} <-
           Enum.find(candidates, &(&1.sha256 == digest)) do
      {:ok,
       %{
         distribution: distribution,
         platform: platform,
         version: version,
         sha256: digest,
         argv: [path | args]
       }}
    else
      _ -> {:error, :unverified_antigravity_runtime}
    end
  rescue
    File.Error -> {:error, :unverified_antigravity_runtime}
  end

  @doc "Build a launch for the pinned interactive CLI and its dedicated native home."
  def interactive_cli_launch(binary, home, cli_bin \\ nil)

  def interactive_cli_launch(binary, home, cli_bin) when is_binary(binary) do
    with true <- Tightbeam.FeatureFlags.antigravity_interactive?(),
         :ok <- configured_native_home(home),
         {:ok, %{platform: :darwin_arm64, argv: argv}} <- runtime(:cli, binary),
         :ok <- prepare_cli_home(home) do
      path = Enum.join(Enum.filter([cli_bin, "/usr/bin:/bin:/usr/sbin:/sbin"], &is_binary/1), ":")

      environment = [
        "PATH=#{path}",
        "HOME=#{home}",
        "XDG_CONFIG_HOME=#{Path.join(home, "config")}",
        "XDG_CACHE_HOME=#{Path.join(home, "cache")}",
        "XDG_STATE_HOME=#{Path.join(home, "state")}",
        "XDG_DATA_HOME=#{Path.join(home, "data")}",
        "AGY_CLI_DISABLE_AUTO_UPDATE=true",
        "LANG=en_US.UTF-8",
        "TERM=xterm-256color"
      ]

      {:ok, cmd: ["/usr/bin/env", "-i"] ++ environment ++ argv ++ ["--disable-telemetry"]}
    else
      false -> {:error, :antigravity_interactive_disabled}
      {:error, _reason} = error -> error
      _ -> {:error, :unsupported_antigravity_interactive_runtime}
    end
  end

  def interactive_cli_launch(_binary, _home, _cli_bin), do: {:error, :unverified_antigravity_runtime}

  defp configured_native_home(home) when is_binary(home) do
    if home == Application.get_env(:tightbeam, :antigravity_native_home) and
         Path.type(home) == :absolute and Path.expand(home) == home do
      :ok
    else
      {:error, :unverified_antigravity_native_home}
    end
  end

  defp configured_native_home(_home), do: {:error, :unverified_antigravity_native_home}

  @impl true
  def prepare_launch(target, _home, _opts) do
    runtime_path = Application.get_env(:tightbeam, :antigravity_cli)
    native_home = Application.get_env(:tightbeam, :antigravity_native_home)
    cli_bin = target[:cli_bin]

    if Support.local?(target) and supported_platform?() do
      case interactive_cli_launch(runtime_path, native_home, cli_bin) do
        {:ok, launch} ->
          {:ok,
           Keyword.put(launch, :antigravity_cli, %{
             binary: runtime_path,
             home: native_home,
             cli_bin: cli_bin
           })}

        {:error, reason} ->
          launch_refusal(reason)
      end
    else
      launch_refusal(:unsupported_antigravity_interactive_runtime)
    end
  end

  defp launch_refusal(reason) do
    {:error, %{code: Atom.to_string(reason), message: "Antigravity cannot launch on this placement."}}
  end

  @impl true
  def materialize_skills(target, cwd, snapshot),
    do: Tightbeam.Identity.materialize_for_harness!(target, snapshot, cwd, ".agents/skills")

  @doc "Create the launch settings in a dedicated native home or verify the existing settings."
  def prepare_cli_home(home) when is_binary(home) do
    config = Path.join([home, ".gemini", "antigravity-cli"])
    settings = Path.join(config, "settings.json")

    with :absolute <- Path.type(home),
         :ok <- private_directory(home),
         :ok <- private_directory(Path.dirname(config)),
         :ok <- private_directory(config),
         :ok <- write_or_check_cli_settings(settings) do
      :ok
    else
      _ -> {:error, :antigravity_cli_settings_unverified}
    end
  end

  def prepare_cli_home(_home), do: {:error, :antigravity_cli_settings_unverified}

  defp private_directory(path) do
    with {:ok, %File.Stat{type: :directory, mode: mode}} <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077) do
      :ok
    else
      _ -> :error
    end
  end

  defp write_or_check_cli_settings(path) do
    case File.write(path, JSON.encode!(@cli_settings), [:exclusive]) do
      :ok -> :ok
      {:error, :eexist} -> check_cli_settings(path)
      error -> error
    end
  end

  defp check_cli_settings(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, settings} when settings == @cli_settings <- JSON.decode(bytes),
         do: :ok
  end

  defp sha256(path) do
    path
    |> File.stream!(64 * 1024)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  def capabilities(%{"protocolVersion" => 1, "agentCapabilities" => capabilities})
      when is_map(capabilities) do
    sessions = Map.get(capabilities, "sessionCapabilities")
    extensions = Map.get(capabilities, "_meta")
    vendor = if is_map(extensions), do: Map.get(extensions, "antigravity")
    prompt = if is_map(vendor), do: Map.get(vendor, "systemPrompt")

    {:ok,
     %{
       load: capabilities["loadSession"] == true,
       close: is_map(sessions) and is_map(sessions["close"]),
       resume: is_map(sessions) and is_map(sessions["resume"]),
       append_system_prompt: is_map(prompt) and prompt["append"] == true
     }}
  end

  def capabilities(_response), do: {:error, :invalid_antigravity_initialize}

  def profile(%{
        trigger_source: "human",
        direct_device_post: true,
        wake_id: nil,
        assignment_id: nil,
        job_ref: nil,
        request_ref: nil,
        origin: "user:" <> user
      })
      when byte_size(user) > 0,
      do: :interactive

  def profile(_turn), do: :background

  def admit_live(turn) do
    profile = profile(turn)

    if profile == :interactive and Tightbeam.FeatureFlags.antigravity_interactive?(),
      do: :ok,
      else: {:error, {:antigravity_unavailable, profile}}
  end
end
