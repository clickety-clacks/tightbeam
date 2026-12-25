defmodule Tightbeam.Spinup do
  @moduledoc """
  Live host readiness at placement time.

  Each call asks the target machine directly, idempotently ensures the
  org-owned directories and remote adapters, detects credentials without
  changing them, and records the result as lifecycle history.
  """

  require Logger

  alias Tightbeam.{Credentials, EventLog, Harness, Homes, Placement}
  alias Tightbeam.Harness.Support
  alias Tightbeam.LocalOpenAi.Providers

  @type denial :: %{code: String.t(), message: String.t()}

  @spec ensure_ready(map(), atom(), String.t(), keyword()) ::
          :ok | {:error, denial()}
  def ensure_ready(config, harness, host_name, opts \\ []) do
    db = Keyword.get(opts, :db, Tightbeam.DB)
    sh = Keyword.get(opts, :sh, &system_cmd/1)
    module = Harness.module!(harness)
    credential_provider = Keyword.get(opts, :credential_provider, module.credential_provider())
    credential_names = Keyword.get(opts, :credential_names)
    slot = Keyword.get(opts, :account_slot, "shared")

    {result, detail} =
      case Map.fetch(Placement.hosts(config.base_dir, db), host_name) do
        :error ->
          denial = Placement.unknown_host_denial(host_name, module.wire_name())
          {{:error, denial}, "DENIED: #{denial.message}"}

        {:ok, host} ->
          target = %{
            base_dir: config.base_dir,
            host_config: host,
            host_name: host_name,
            sh: sh
          }

          target =
            case Keyword.fetch(opts, :patch_adapter) do
              {:ok, patch} -> Map.put(target, :patch_adapter, &patch.(module.id(), &1))
              :error -> target
            end

          ensure_host(target, module, credential_provider, credential_names, slot, config, db)
      end

    :ok = EventLog.lifecycle(db, "spinup", "#{harness}@#{host_name}", detail)
    result
  end

  @doc false
  def ensure_adapter(target, module, path, opts \\ []) do
    expected_version = Keyword.get(opts, :verify_version)

    if Support.local?(target) do
      if File.exists?(path) and adapter_version_matches?(target, module, expected_version, :local) do
        maybe_patch_local(target, module, path, "adapters present")
      else
        provision_adapter(target, module, path, :local, expected_version)
      end
    else
      check = remote_command(target.host_config.ssh, "test -x #{shell_quote(path)}")

      case target.sh.(check) do
        {_output, 0} ->
          if adapter_version_matches?(target, module, expected_version, :remote) do
            maybe_patch_remote(target, path, "adapters present")
          else
            provision_adapter(target, module, path, {:remote, check}, expected_version)
          end

        {_output, _exit} ->
          provision_adapter(target, module, path, {:remote, check}, expected_version)
      end
    end
  end

  @doc """
  Install the pinned sandbox runtime on a host that is missing it, and return the
  path of its command. It has a directory of its own because `npm install` removes
  packages it was not asked for.
  """
  @spec ensure_sandbox_runtime(map()) :: {:ok, String.t()} | {:error, map()}
  def ensure_sandbox_runtime(target) do
    install_dir = Path.join(target.host_config.base_dir, "adapters/sandbox-runtime")
    package = Path.join([install_dir, "node_modules", Tightbeam.Sandbox.package()])

    if sandbox_runtime_installed?(target, package) do
      {:ok, Path.join(package, "dist/cli.js")}
    else
      Tightbeam.Spinup.Flight.run(target.host_name, fn ->
        install_sandbox_runtime(target, install_dir, package)
      end)
    end
  end

  defp install_sandbox_runtime(target, install_dir, package) do
    pinned = "#{Tightbeam.Sandbox.package()}@#{Tightbeam.Sandbox.version()}"
    Logger.info("installing #{pinned} into #{install_dir} on #{target.host_name}")

    script =
      "mkdir -p #{shell_quote(install_dir)} && " <>
        "npm install --prefix #{shell_quote(install_dir)} --no-save #{pinned}"

    {output, status} = target.sh.(host_script(target, script))

    if status == 0 and sandbox_runtime_installed?(target, package) do
      {:ok, Path.join(package, "dist/cli.js")}
    else
      # npm quotes registry replies, which read like a provider's in an error.
      Logger.warning("installing #{pinned} on #{target.host_name} failed: #{String.trim(output)}")

      {:error,
       %{
         code: "sandbox_unavailable",
         message:
           "host #{target.host_name} cannot run sandboxed archetypes: npm could not install " <>
             "#{pinned} into #{install_dir} (exit #{status}); the gateway log has its output"
       }}
    end
  end

  defp sandbox_runtime_installed?(target, package) do
    manifest = Path.join(package, "package.json")

    contents =
      if Support.local?(target) do
        File.read(manifest)
      else
        case target.sh.(host_script(target, "cat #{shell_quote(manifest)}")) do
          {contents, 0} -> {:ok, contents}
          _ -> :error
        end
      end

    package_version_matches?(contents, Tightbeam.Sandbox.version())
  end

  defp host_script(target, script) do
    if Support.local?(target),
      do: ["/bin/sh", "-c", script],
      else: remote_command(target.host_config.ssh, script)
  end

  # One provisioning mechanism for both localities. The gateway host used to be the only
  # machine that could not supply its own adapters — it refused and told the operator to
  # go install them by hand, on the host tightbeam is standing on. The asymmetry made
  # sense while "local" meant a developer's clone, whose node_modules belong to the
  # developer; it stopped making sense the moment tightbeam became something installed
  # on a machine with a bare base_dir, which is every production host.
  #
  # The two localities differ in exactly two places: how a command reaches the host, and
  # how presence is observed. Everything downstream — the pinned package set, the
  # re-check after installing, the failure remedies — is shared, so a fix to either one
  # cannot drift to only one side.
  defp provision_adapter(target, module, path, locality, expected_version) do
    # SINGLE-FLIGHT PER HOST (Tightbeam.Spinup.Flight): the adapters dir is
    # shared across harnesses and npm rewrites node_modules while it works —
    # two concurrent provisions interleave in one directory, and either can
    # momentarily unlink a binary the other harness already installed
    # (SMOKE §11 step 43 caught a launch exec'ing into that window).
    Tightbeam.Spinup.Flight.run(target.host_name, fn ->
      provision_adapter_in_flight(target, module, path, locality, expected_version)
    end)
  end

  defp provision_adapter_in_flight(target, module, path, locality, expected_version) do
    install_dir = Path.join(target.host_config.base_dir, "adapters")
    command = install_command(target, module, install_dir, locality)

    # A start line AND a closing line, deliberately: a cold-cache npm install is
    # minutes of silence, and a gateway that says nothing while it runs reads
    # exactly like a broken one (#102). The client-e2e driver's readiness wait
    # also names an open install by these lines.
    Logger.info(
      "installing ACP adapters into #{install_dir} on #{target.host_name} — " <>
        "npm can take minutes on a cold cache"
    )

    case target.sh.(command) do
      {_output, 0} ->
        Logger.info("ACP adapter install into #{install_dir} on #{target.host_name} complete")
        confirm_adapter(target, module, path, locality, expected_version)

      {output, _exit} ->
        Logger.warning("ACP adapter install into #{install_dir} on #{target.host_name} failed")

        {:error,
         host_unready(
           "host #{target.host_name} is not ready for #{module.wire_name()}: adapter deployment failed: #{String.trim(output)}" <>
             " " <> adapter_deployment_remedy(output, install_dir, target.host_name)
         )}
    end
  end

  # `name@version`, not a bare name: npm resolves a bare name to LATEST, so every
  # provision pulled whatever was published that day while @adapter_version documented a
  # pin nothing enforced. Measured before that change, BOTH adapters had drifted past
  # their pins. The patch anchors and the local patcher's exact-version check are
  # written against the pinned release, so the install has to land that release — an
  # unpinned tree is reported and skipped rather than patched blindly. Versions stay in
  # the harness modules; this seam only asks each of them for its own.
  defp install_command(target, module, install_dir, locality) do
    packages =
      (Harness.all() ++ [module])
      |> Enum.uniq()
      |> Enum.filter(&Harness.npm_adapter?/1)
      |> Enum.map_join(" ", &"#{&1.install_package()}@#{&1.adapter_version()}")

    # `--no-save`, because npm records a CARET RANGE for a version it installed
    # exactly: `npm install pkg@1.1.4` writes `"^1.1.4"` into package.json, so the
    # pin held only until the next bare `npm install` in that directory floated it
    # forward. The directory is ours and nothing else installs there, so there is
    # no manifest worth writing — the pin lives in the harness module, and the only
    # record that matters is what is on disk.
    script = "npm install --prefix #{shell_quote(install_dir)} --no-save " <> packages

    case locality do
      :local -> ["/bin/sh", "-c", script]
      {:remote, _check} -> remote_command(target.host_config.ssh, script)
    end
  end

  defp confirm_adapter(target, module, path, :local, expected_version) do
    if File.exists?(path) and
         adapter_version_matches?(target, module, expected_version, :local) do
      maybe_patch_local(target, module, path, "deployed adapters")
    else
      {:error, host_unready(still_missing(target, module, path, ""))}
    end
  end

  defp confirm_adapter(target, module, path, {:remote, check}, expected_version) do
    case target.sh.(check) do
      {_output, 0} ->
        if adapter_version_matches?(target, module, expected_version, :remote) do
          maybe_patch_remote(target, path, "deployed adapters")
        else
          {:error,
           host_unready(
             "host #{target.host_name} is not ready for #{module.wire_name()}: installed adapter package version does not match #{expected_version}"
           )}
        end

      {output, _exit} ->
        {:error, host_unready(still_missing(target, module, path, String.trim(output)))}
    end
  end

  defp adapter_version_matches?(_target, _module, nil, _locality), do: true

  defp adapter_version_matches?(target, module, expected, :local) do
    target
    |> package_version_path(module)
    |> File.read()
    |> package_version_matches?(expected)
  end

  defp adapter_version_matches?(target, module, expected, :remote) do
    path = package_version_path(target, module)

    case target.sh.(remote_command(target.host_config.ssh, "cat #{shell_quote(path)}")) do
      {contents, 0} -> package_version_matches?({:ok, contents}, expected)
      _ -> false
    end
  end

  defp package_version_path(target, module) do
    Path.join([
      target.host_config.base_dir,
      "adapters",
      "node_modules",
      module.install_package(),
      "package.json"
    ])
  end

  defp package_version_matches?({:ok, contents}, expected) do
    case JSON.decode(contents) do
      {:ok, %{"version" => ^expected}} -> true
      _ -> false
    end
  end

  defp package_version_matches?(_result, _expected), do: false

  defp maybe_patch_local(target, module, path, detail) do
    case Map.get(target, :patch_adapter) do
      nil ->
        {:ok, detail}

      patch ->
        result = patch.(path)
        {:ok, Support.adapter_patch_detail(detail, module.wire_name(), result)}
    end
  end

  defp maybe_patch_remote(target, path, detail) do
    case Map.get(target, :remote_patch) do
      nil -> {:ok, detail}
      patch -> patch.(path, detail)
    end
  end

  defp still_missing(target, module, path, output) do
    "host #{target.host_name} is not ready for #{module.wire_name()}: adapter still missing at #{path} after deployment: #{output}" <>
      " (reinstall the ACP adapters on #{target.host_name}, then verify the ACP adapter installation on #{target.host_name} produced an executable at #{path})"
  end

  defp ensure_host(target, Tightbeam.Harness.Antigravity, _provider, _names, _slot, _config, _db) do
    case Tightbeam.Harness.Antigravity.native_ready(target) do
      :ok -> {:ok, "verified Antigravity executable and dedicated profile on the execution host"}
      {:error, denial} -> {{:error, denial}, "DENIED: #{denial.message}"}
    end
  end

  defp ensure_host(target, module, credential_provider, credential_names, slot, config, db) do
    host = target.host_config

    reachability =
      if Support.local?(target) do
        {:ok, ""}
      else
        case target.sh.(["ssh" | Support.ssh_opts()] ++ [host.ssh, "true"]) do
          {_output, 0} -> {:ok, ""}
          {output, _exit} -> {:error, String.trim(output)}
        end
      end

    case reachability do
      {:ok, _} ->
        dirs = [
          Homes.home_path(host.base_dir, target.host_name, module.id()),
          Path.join(host.base_dir, "work"),
          Path.join(host.base_dir, "homes")
        ]

        dirs_result =
          if Support.local?(target) do
            Enum.reduce_while(dirs, :ok, fn path, :ok ->
              case File.mkdir_p(path) do
                :ok -> {:cont, :ok}
                {:error, reason} -> {:halt, {:error, path, reason}}
              end
            end)
          else
            script = "mkdir -p " <> Enum.map_join(dirs, " ", &shell_quote/1)

            case target.sh.(remote_command(host.ssh, script)) do
              {_output, 0} -> :ok
              {output, _exit} -> {:error, nil, String.trim(output)}
            end
          end

        case dirs_result do
          {:error, path, reason} when is_binary(path) ->
            location = " at #{path}"

            message =
              "host #{target.host_name} is not ready for #{module.wire_name()}: directory setup failed#{location}: #{:file.format_error(reason)} " <>
                local_directory_remedy(reason, path, target.host_name)

            {{:error, host_unready(message)}, "reached; DENIED: #{message}"}

          {:error, nil, reason} ->
            message =
              "host #{target.host_name} is not ready for #{module.wire_name()}: directory setup failed: #{reason} " <>
                remote_directory_remedy(reason, host.base_dir, target.host_name)

            {{:error, host_unready(message)}, "reached; DENIED: #{message}"}

          :ok ->
            home = Homes.home_path(host.base_dir, target.host_name, module.id())

            case Harness.ensure_adapter(module, target) do
              {:error, denial} ->
                {{:error, denial}, "reached; directories ensured; DENIED: #{denial.message}"}

              {:ok, adapter_detail} ->
                case Harness.materialize_legacy_credential_link(module, target, home) do
                  :ok ->
                    # A Claude subscription sign-in banks its login in the
                    # home the sign-in committed, not the slot root. As in
                    # credential status, a verified committed sign-in home is
                    # the login: on macOS it may be a Keychain entry with no
                    # file. Otherwise check the file where a launch reads it.
                    credential_home =
                      Credentials.resolved_home(
                        Map.put_new(config, :db, db),
                        target,
                        module.id(),
                        slot
                      )

                    if credential_home != home or
                         credential_ready?(
                           Map.put_new(config, :db, db),
                           target,
                           module,
                           credential_home,
                           credential_provider,
                           credential_names
                         ) do
                      {:ok,
                       "reached; directories ensured; #{adapter_detail}; credentials present"}
                    else
                      auth_dir = module.credential_auth_dir(host.base_dir, home)

                      credential_location =
                        cond do
                          auth_dir not in [nil, home] ->
                            "Tightbeam keeps its own credential under #{auth_dir}."

                          credential_provider == :local_openai ->
                            auth_dir = Providers.providers_dir(host.base_dir)
                            "The credential belongs only in #{auth_dir}."

                          true ->
                            "The credential belongs only in #{home}."
                        end

                      message =
                        "host #{target.host_name} is not ready for #{module.wire_name()}: " <>
                          "Tightbeam has no credential for #{credential_provider} on " <>
                          "#{target.host_name}. It does not use or import your normal " <>
                          "#{module.wire_name()} CLI login. #{credential_location} " <>
                          "Run on #{target.host_name}: " <>
                          Credentials.onboard_command(credential_provider)

                      {{:error, host_unready(message)},
                       "reached; directories ensured; #{adapter_detail}; DENIED: #{message}"}
                    end

                  {:error, %{path: path, source: source, reason: reason}} ->
                    message =
                      "host #{target.host_name} is not ready for #{module.wire_name()}: " <>
                        "Tightbeam could not safely materialize the linked credential at " <>
                        "#{path} from #{source} (#{migration_reason(reason)}). The auth store " <>
                        "was left intact; repair the link or filesystem condition and retry."

                    {{:error, host_unready(message)},
                     "reached; directories ensured; #{adapter_detail}; DENIED: #{message}"}
                end
            end
        end

      {:error, output} ->
        message =
          "host #{target.host_name} is unreachable: #{output} " <>
            ssh_remedy(output, target.host_name)

        {{:error, host_unready(message)}, "DENIED: #{message}"}
    end
  end

  # A borrowed sign-in is ready when its owner's is.
  defp credential_ready?(config, target, module, home, provider, names) do
    if provider != :local_openai and Harness.borrows_sign_ins?(module) do
      home = Credentials.borrowed_home(config, target, provider)
      home != nil and Harness.account_module(provider).credential_ready?(target, home)
    else
      route_credential_ready?(target, module, home, provider, names)
    end
  end

  # A registry-validated local route always names its endpoint file.
  defp route_credential_ready?(target, _module, _home, :local_openai, [_ | _] = names),
    do:
      Homes.credential_ready?(
        target,
        Providers.providers_dir(target.host_config.base_dir),
        names
      )

  defp route_credential_ready?(_target, _module, _home, :local_openai, _names), do: false

  defp route_credential_ready?(target, module, home, _provider, _names),
    do: module.credential_ready?(target, home)

  defp migration_reason(:source_missing), do: "the expected auth file is missing"
  defp migration_reason(:source_not_regular), do: "the expected auth entry is not a regular file"
  defp migration_reason(:source_unreadable), do: "the expected auth file is unreadable"

  defp migration_reason(:unsafe_access_mode),
    do: "the expected auth file does not grant owner read access"

  defp migration_reason(:source_changed), do: "the auth file changed during migration"
  defp migration_reason(:destination_changed), do: "the home link changed during migration"

  defp migration_reason(:unsupported_destination),
    do: "the home entry is not a regular file or link"

  defp migration_reason(:unsafe_or_unreadable_link),
    do: "the link is unreadable or leaves the installation boundary"

  defp migration_reason(:staging_failed), do: "a private migration stage could not be created"
  defp migration_reason(:promotion_failed), do: "the staged regular file could not be installed"
  defp migration_reason(_reason), do: "the remote migration could not be completed safely"

  defp remote_command(destination, script) do
    ["ssh" | Support.ssh_opts()] ++ [destination, "sh", "-c", shell_quote(script)]
  end

  defp ssh_remedy(output, host_name) do
    output = String.downcase(output)

    cond do
      String.contains?(output, "connection refused") ->
        "(start or restore the SSH service for #{host_name}, then check SSH access to #{host_name})"

      String.contains?(output, "permission denied") or String.contains?(output, "publickey") ->
        "(authorize the gateway's SSH key on #{host_name}, then check SSH access to #{host_name})"

      String.contains?(output, "could not resolve") or
          String.contains?(output, "name or service not known") ->
        "(correct the SSH destination or DNS for #{host_name}, then check SSH access to #{host_name})"

      String.contains?(output, "no route to host") or String.contains?(output, "timed out") or
          String.contains?(output, "timeout") ->
        "(restore network reachability to #{host_name}, then check SSH access to #{host_name})"

      true ->
        "(restore non-interactive SSH access to #{host_name}, then check SSH access to #{host_name})"
    end
  end

  defp local_directory_remedy(reason, path, host_name) when reason in [:eacces, :eperm] do
    "(grant the Tightbeam process search and write permission for #{path} on #{host_name})"
  end

  defp local_directory_remedy(:enospc, path, host_name) do
    "(free disk space on #{host_name}, then retry creating #{path})"
  end

  defp local_directory_remedy(:enotdir, path, host_name) do
    "(remove or rename the non-directory component blocking #{path} on #{host_name}; fix directory permissions on #{host_name} only if the replacement still lacks write access)"
  end

  defp local_directory_remedy(reason, path, host_name) do
    "(resolve the #{:file.format_error(reason)} filesystem condition at #{path} on #{host_name}, then retry placement)"
  end

  defp remote_directory_remedy(output, base_dir, host_name) do
    output = String.downcase(output)

    cond do
      String.contains?(output, "permission denied") ->
        "(fix directory permissions on #{host_name} so Tightbeam can create directories under #{base_dir}, then retry placement)"

      String.contains?(output, "not a directory") ->
        "(remove or rename the non-directory component blocking #{base_dir} on #{host_name}, then retry placement)"

      String.contains?(output, "no space left") ->
        "(free disk space on #{host_name}, then retry creating directories under #{base_dir})"

      String.contains?(output, "read-only file system") ->
        "(make the filesystem containing #{base_dir} writable on #{host_name}, then retry placement)"

      true ->
        "(correct the reported mkdir failure under #{base_dir} on #{host_name}, then retry placement)"
    end
  end

  defp adapter_deployment_remedy(output, install_dir, host_name) do
    output = String.downcase(output)

    cond do
      String.contains?(output, "command not found") ->
        "(install Node.js/npm and the ACP adapters on #{host_name})"

      String.contains?(output, "permission denied") or String.contains?(output, "eacces") ->
        "(grant npm write access to #{install_dir} on #{host_name}, then rerun the ACP adapter installation)"

      String.contains?(output, "no space left") or String.contains?(output, "enospc") ->
        "(free disk space on #{host_name}, then rerun the ACP adapter installation)"

      String.contains?(output, "network") or String.contains?(output, "econn") or
          String.contains?(output, "enotfound") ->
        "(restore npm registry access on #{host_name}, then rerun the ACP adapter installation)"

      true ->
        "(correct the reported npm failure in #{install_dir} on #{host_name}, then rerun the ACP adapter installation)"
    end
  end

  defp host_unready(message), do: %{code: "host_unready", message: message}

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp system_cmd([command | args]), do: System.cmd(command, args, stderr_to_stdout: true)
end
