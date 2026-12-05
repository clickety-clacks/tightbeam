defmodule Tightbeam.Harness.Antigravity do
  @moduledoc """
  Antigravity ACP discovery and the opt-in interactive profile.
  """

  @behaviour Tightbeam.Harness
  alias Tightbeam.Harness.Support
  alias Tightbeam.Harness.Antigravity.Target

  @external_resource Path.expand("../../../priv/antigravity/pre_invocation.py", __DIR__)
  @identity_hook File.read!(@external_resource)

  @cli_settings %{
    "agentMode" => "",
    "allowNonWorkspaceAccess" => false,
    "enableTerminalSandbox" => false,
    "toolPermission" => "strict"
  }
  @interactive_version "1.5.21"
  @release_manifest Path.expand("../../../priv/antigravity/releases.json", __DIR__)
  @external_resource @release_manifest
  @releases @release_manifest |> File.read!() |> JSON.decode!()
  @cli_pins Map.new(@releases, &{&1["sha256"], Map.take(&1, ~w(platform version args))})
  @managed_releases Map.new(
                      Enum.filter(@releases, &Map.has_key?(&1, "url")),
                      &{&1["platform"], &1}
                    )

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
    Tightbeam.FeatureFlags.antigravity_interactive?() and
      case explicit_paths() do
        {nil, nil} -> true
        {binary, home} -> absolute?(binary) and absolute?(home)
      end
  end

  defp explicit_paths do
    {explicit_path(:antigravity_cli), explicit_path(:antigravity_native_home)}
  end

  defp explicit_path(setting) do
    case Application.get_env(:tightbeam, setting) do
      "" -> nil
      configured -> configured
    end
  end

  defp absolute?(path),
    do: is_binary(path) and Path.type(path) == :absolute and Path.expand(path) == path

  def managed_paths(base) do
    root = Path.join(base, "antigravity")
    %{binary: Path.join(root, "agy"), home: Path.join(root, "home")}
  end

  def binary_path(base) do
    explicit_path(:antigravity_cli) || managed_paths(base).binary
  end

  defp execution_platform do
    architecture = :erlang.system_info(:system_architecture) |> to_string()
    runtime_platform(:os.type(), architecture)
  end

  @doc false
  def runtime_platform(os, architecture) do
    case {os, String.split(architecture, "-", parts: 2) |> hd()} do
      {{:unix, :darwin}, cpu} when cpu in ["aarch64", "arm64"] -> :darwin_arm64
      {{:unix, :linux}, cpu} when cpu in ["aarch64", "arm64"] -> :linux_arm64
      {{:unix, :linux}, cpu} when cpu in ["x86_64", "amd64"] -> :linux_x86_64
      _ -> nil
    end
  end

  @impl true
  def ensure_adapter(target) do
    with {:ok, %{bin: bin}} <- probe_cli(target), do: {:ok, bin}
  end

  @impl true
  def probe_cli(target) do
    platform = execution_platform()

    cond do
      not Tightbeam.FeatureFlags.antigravity_interactive?() ->
        launch_refusal(:antigravity_interactive_disabled)

      not configured?() ->
        launch_refusal(:unverified_antigravity_runtime)

      not Support.local?(target) ->
        probe_satellite(target)

      not is_nil(platform) ->
        binary = target_configuration(target).binary

        case runtime(:cli, binary) do
          {:ok, %{platform: ^platform, version: version}} ->
            {:ok, %{bin: binary, version: version}}

          _ ->
            launch_refusal(:unverified_antigravity_runtime)
        end

      true ->
        launch_refusal(:unsupported_antigravity_interactive_runtime)
    end
  end

  defp probe_satellite(target) do
    config = target_configuration(target)

    with :ok <- configured_native_home(config.home),
         true <- is_binary(config.binary) and Path.type(config.binary) == :absolute,
         {:ok, %{"version" => version}} when is_binary(version) <-
           Target.run(
             config.destination,
             "probe",
             target_request(config),
             Map.get(target, :sh, &Support.system_cmd_out/1)
           ) do
      {:ok, %{bin: config.binary, version: version}}
    else
      _ -> launch_refusal(:unverified_antigravity_target)
    end
  end

  @doc false
  def native_ready(target) do
    with {:ok, _} <- probe_cli(target),
         %{home: home} <- target_configuration(target),
         :ok <- configured_native_home(home),
         :ok <- if(Support.local?(target), do: inspect_cli_home(home), else: :ok) do
      :ok
    else
      {:error, %{code: _}} = refusal -> refusal
      _ -> launch_refusal(:unverified_antigravity_native_home)
    end
  end

  @doc false
  def native_account_kind, do: :subscription

  @impl true
  def owned_home_entries, do: []

  @impl true
  def reconcile_home(_target, home, _desired), do: %{home_path: home}

  @impl true
  def credential_ready?(target, _home), do: native_ready(target) == :ok

  @impl true
  def credential_live?(_target, _home, _opts), do: {:unknown, :native_antigravity_sign_in}

  @impl true
  def install_cli_projection(_cli_bin), do: :ok

  @impl true
  def fetch_catalog(state), do: Tightbeam.Harness.Antigravity.Catalog.fetch(state)

  @impl true
  def conformance_vectors do
    disabled =
      {:error,
       %{
         code: "antigravity_interactive_disabled",
         message: "Antigravity cannot launch on this placement."
       }}

    Support.conformance_vectors(__MODULE__, %{
      native_disabled: true,
      wire_name: wire_name(),
      provider: credential_provider(),
      adapter_bin: "agy",
      adapter_package: "agy",
      adapter_bundle: "fixture.js",
      adapter_version: adapter_version(),
      source: "unmanaged native fixture",
      stock_adapter: true,
      cli_name: "agy",
      cli_version: adapter_version(),
      skills_path: ".agents/skills",
      rails: %{},
      credential_file: "synthetic-only.json",
      credential_live: :unsupported,
      credential_live_unknown_reason: :native_antigravity_sign_in,
      credential_live_divergence: "DIV-ANTIGRAVITY-NATIVE-SIGN-IN",
      session_meta: %{},
      auth_events: [
        %{
          case: "positive",
          envelope: %{},
          expected: :unknown,
          divergence: "DIV-ANTIGRAVITY-NATIVE-AUTH-EVENT"
        },
        %{case: "negative", envelope: %{}, expected: :unknown}
      ],
      subagent_events: [
        %{
          case: "positive_start",
          envelope: %{},
          expected: :skip,
          divergence: "DIV-ANTIGRAVITY-SUBAGENT-EVENTS"
        },
        %{
          case: "positive_stop",
          envelope: %{},
          expected: :skip,
          divergence: "DIV-ANTIGRAVITY-SUBAGENT-EVENTS"
        },
        %{case: "negative", envelope: %{}, expected: :skip}
      ],
      catalog_state: fn _case, base ->
        %{base_dir: base, host_config: %{base_dir: base, ssh: nil}}
      end,
      catalog_expected: %{
        "valid" => disabled,
        "valid_api_key" => disabled,
        "malformed" => disabled,
        "unavailable" => disabled
      },
      wire_projection: %{
        "id" => "antigravity",
        "wire_name" => "antigravity",
        "install_package" => "agy",
        "cli_binary" => "agy",
        "process_markers" => ["agy acp"]
      }
    })
  end

  def identity_hook_source, do: @identity_hook

  def identity_digest(guidance) when is_binary(guidance),
    do: Base.encode16(:crypto.hash(:sha256, guidance), case: :lower)

  def project_identity(home, cwd, guidance, opts \\ [])

  def project_identity(home, cwd, guidance, opts)
      when is_binary(home) and is_binary(cwd) and is_binary(guidance) do
    digest = identity_digest(guidance)

    wiring = %{
      identity_wiring(home, cwd)
      | python: Keyword.get(opts, :python, "/usr/bin/python3")
    }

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
  def session_config(_session, guidance) do
    # Guidance reaches Antigravity only through the PreInvocation identity
    # hook, so it is returned here but not placed in the ACP session meta.
    %{
      guidance: guidance,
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
    cli:
      Enum.map(@releases, fn row ->
        %{
          platform: String.to_atom(row["platform"]),
          version: row["version"],
          sha256: row["sha256"],
          args: row["args"]
        }
      end),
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
    platform = execution_platform()

    with true <- Tightbeam.FeatureFlags.antigravity_interactive?(),
         :ok <- configured_native_home(home),
         {:ok, %{platform: ^platform, argv: argv}} <- runtime(:cli, binary),
         :ok <- prepare_cli_home(home) do
      environment =
        launch_environment(home, cli_bin)
        |> Enum.map(fn {key, value} -> "#{key}=#{value}" end)

      {:ok, cmd: ["/usr/bin/env", "-i"] ++ environment ++ argv ++ ["--disable-telemetry"]}
    else
      false -> {:error, :antigravity_interactive_disabled}
      {:error, _reason} = error -> error
      _ -> {:error, :unsupported_antigravity_interactive_runtime}
    end
  end

  def interactive_cli_launch(_binary, _home, _cli_bin),
    do: {:error, :unverified_antigravity_runtime}

  defp launch_environment(home, cli_bin) do
    path = Enum.join(Enum.filter([cli_bin, "/usr/bin:/bin:/usr/sbin:/sbin"], &is_binary/1), ":")

    [
      {"PATH", path},
      {"HOME", home},
      {"XDG_CONFIG_HOME", Path.join(home, "config")},
      {"XDG_CACHE_HOME", Path.join(home, "cache")},
      {"XDG_STATE_HOME", Path.join(home, "state")},
      {"XDG_DATA_HOME", Path.join(home, "data")},
      {"AGY_CLI_DISABLE_AUTO_UPDATE", "true"},
      {"LANG", "en_US.UTF-8"},
      {"TERM", "xterm-256color"}
    ]
  end

  defp target_configuration(target) do
    paths =
      case explicit_paths() do
        {nil, nil} -> managed_paths(target.host_config[:base_dir] || target[:base_dir] || "")
        {binary, home} -> %{binary: binary, home: home}
      end

    Map.merge(paths, %{
      destination: target.host_config.ssh,
      cli_bin: target.host_config[:cli_bin] || target[:cli_bin]
    })
  end

  defp target_request(config) do
    %{binary: config.binary, home: config.home, pins: @cli_pins, settings: @cli_settings}
  end

  defp ensure_managed(target) do
    cond do
      not configured?() ->
        launch_refusal(
          if(Tightbeam.FeatureFlags.antigravity_interactive?(),
            do: :unverified_antigravity_runtime,
            else: :antigravity_interactive_disabled
          )
        )

      explicit_paths() != {nil, nil} ->
        :ok

      not absolute?(target.host_config[:base_dir] || target[:base_dir]) ->
        launch_refusal(:unverified_antigravity_target)

      true ->
        config = target_configuration(target)
        request = Map.put(target_request(config), :releases, @managed_releases)
        provision = Map.get(target, :antigravity_provision, &Target.provision/2)

        case provision.(config.destination, request) do
          {:ok, _} -> :ok
          _ -> launch_refusal(:antigravity_provision_failed)
        end
    end
  end

  @doc false
  def native_onboarding(target) do
    with :ok <- ensure_managed(target),
         :ok <- native_ready(target),
         config <- target_configuration(target),
         :ok <- prepare_login_profile(target, config) do
      {:ok, %{status: "native_login", binary: config.binary, home: config.home}}
    else
      {:error, %{code: _}} = error -> error
      _ -> launch_refusal(:unverified_antigravity_native_home)
    end
  end

  defp prepare_login_profile(target, config) do
    if Support.local?(target) do
      prepare_cli_home(config.home)
    else
      case Target.run(config.destination, "prepare_login", target_request(config), target.sh) do
        {:ok, _} -> :ok
        error -> error
      end
    end
  end

  @doc false
  def satellite_command(%{destination: destination} = config) when is_binary(destination) do
    request =
      Map.put(
        target_request(config),
        :environment,
        Map.new(launch_environment(config.home, config.cli_bin))
      )

    Target.launch(destination, request)
  end

  defp configured_native_home(home) when is_binary(home) do
    configured = explicit_path(:antigravity_native_home)

    if absolute?(home) and configured in [nil, home] do
      :ok
    else
      {:error, :unverified_antigravity_native_home}
    end
  end

  defp configured_native_home(_home), do: {:error, :unverified_antigravity_native_home}

  @impl true
  def preflight_launch(target, _home, opts) do
    with :ok <- native_ready(target), do: {:ok, opts}
  end

  @impl true
  def prepare_launch(target, _home, _opts) do
    %{binary: runtime_path, home: native_home, cli_bin: cli_bin} = target_configuration(target)

    cond do
      not Tightbeam.FeatureFlags.antigravity_interactive?() ->
        launch_refusal(:antigravity_interactive_disabled)

      not configured?() ->
        launch_refusal(:unverified_antigravity_runtime)

      not Support.local?(target) ->
        config = target_configuration(target)

        with :ok <- native_ready(target) do
          {:ok, cmd: satellite_command(config), antigravity_cli: config}
        end

      not is_nil(execution_platform()) ->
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

      true ->
        launch_refusal(:unsupported_antigravity_interactive_runtime)
    end
  end

  defp launch_refusal(reason) do
    message =
      case reason do
        :antigravity_provision_failed ->
          "Could not provision the pinned Antigravity CLI on the execution host. Check platform support and access to the Google download, then retry."

        :unverified_antigravity_target ->
          "Antigravity requires a verified runtime and private profile on the execution host."

        :unverified_antigravity_native_home ->
          "Antigravity requires a dedicated private native profile."

        _ ->
          "Antigravity cannot launch on this placement."
      end

    {:error, %{code: Atom.to_string(reason), message: message}}
  end

  @impl true
  def materialize_skills(target, cwd, snapshot),
    do: Tightbeam.Identity.materialize_for_harness!(target, snapshot, cwd, ".agents/skills")

  @doc "Create the launch settings in a dedicated native home or verify the existing settings."
  def prepare_cli_home(home) when is_binary(home) do
    config = Path.join([home, ".gemini", "antigravity-cli"])
    settings = Path.join(config, "settings.json")

    with :absolute <- Path.type(home),
         :ok <- private_native_home(home),
         :ok <- write_or_check_cli_settings(settings) do
      :ok
    else
      _ -> {:error, :antigravity_cli_settings_unverified}
    end
  end

  def prepare_cli_home(_home), do: {:error, :antigravity_cli_settings_unverified}

  defp inspect_cli_home(home) do
    settings = Path.join([home, ".gemini", "antigravity-cli", "settings.json"])

    with :ok <- private_native_home(home) do
      case File.lstat(settings) do
        {:error, :enoent} -> :ok
        {:ok, _} -> check_cli_settings(settings)
        _ -> :error
      end
    end
  end

  @doc false
  def discard_moved_identity_hook(target, source, cwd) do
    request = %{
      home: target_configuration(target).home,
      source: source,
      cwd: cwd,
      hook: @identity_hook
    }

    stream = Map.get(target, :stream, &Target.stream/3)

    case stream.(target.host_config.ssh, "discard_moved_hook", request) do
      {:ok, _} -> :ok
      _ -> {:error, "Antigravity could not rebind the moved workspace identity."}
    end
  end

  defp private_native_home(home) do
    gemini = Path.join(home, ".gemini")

    with :ok <- private_directory(home),
         :ok <- private_directory(gemini),
         do: private_directory(Path.join(gemini, "antigravity-cli"))
  end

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
    if Tightbeam.FeatureFlags.antigravity_interactive?(),
      do: :ok,
      else: {:error, {:antigravity_unavailable, profile(turn)}}
  end
end
