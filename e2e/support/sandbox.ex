defmodule Tightbeam.E2E.Sandbox do
  @moduledoc """
  One throwaway Tightbeam installation per test.

  Each test gets its own directory with a scratch `home/`, `tmp/` and `base/`
  (the `TIGHTBEAM_BASE_DIR`) and a reserved loopback port. The gateway is the
  package under test, started with `bin/tightbeam-gateway` from the extracted
  package, and stopped with the packaged `tightbeam-gateway stop` against the
  sandbox base. Inherited `TIGHTBEAM_*` and `RELEASE_*` variables were removed
  from the whole run before it started; `RELEASE_NODE` and `TIGHTBEAM_NODE`
  are also unset for each gateway.

  The ACP adapters are not copied in: the gateway installs them with npm at
  boot, as it does for a user. A run-wide npm cache only avoids downloading
  the same tarballs once per test.

  The model source decides what goes into the sandbox's harness home: a
  real leg gets the harness's test credential from `TB_E2E_KEYS` (same host;
  only a refreshed Claude, Codex or Antigravity sign-in is copied back, and real legs
  on one run one at a time so two copies never refresh the same token). A real
  Antigravity leg runs the pinned agy with Antigravity turned on and the
  sign-in in a private native home; a
  scripted leg gets the scripted model server's placeholder
  credential, environment and seeded files (`Tightbeam.E2E.ModelSource`).
  Evidence of a failed test is kept by `Tightbeam.E2E.Recorder`; a passed test's directory is removed.
  """

  alias Tightbeam.ClientE2E.{LegGateway, SimClient}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Harnesses, ModelSource}

  @table :tightbeam_e2e_sandboxes

  @doc "Creates the run-wide sandbox registry. Called once by e2e/run.exs."
  def init_registry, do: :ets.new(@table, [:named_table, :public, :set])

  @doc "The registry key for a test: {module, test name, harness, model source}."
  def key(module, name, harness, source), do: {module, name, harness, source}

  @doc "The sandbox registered for `key`, or nil."
  def lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, sandbox}] -> sandbox
      [] -> nil
    end
  end

  @doc """
  Creates the sandbox for the running test, boots the packaged gateway in it,
  and waits until the gateway says the harness can run turns (`await_ready/3`).
  Registers teardown with `on_exit`.

  `prepare` runs just before that first boot, with everything else in place, and
  returns gateway environment variables to add.

  `opts` may start another package than the one under test: `:package`, its
  extracted directory, and `:scripted`, the scripted source prepared from it.

  Returns the sandbox map, with `:gateway` set when boot succeeded. A failed
  boot raises after the sandbox is registered, so its evidence is kept.
  """
  def start!(context, prepare \\ fn _sandbox -> [] end, opts \\ []) do
    config = E2E.config()
    config = if opts[:scripted], do: %{config | scripted: opts[:scripted]}, else: config
    harness = E2E.harness!(context.harness)
    source = context.source
    key = key(context.module, context.test, harness.name, source)
    slug = slug(context.module, context.test, harness.name, source)
    # A short directory name: the slug can be long, and sockets inside the
    # sandbox must stay under the Unix socket path limit. Evidence and results
    # are still named by the slug.
    dir =
      Path.join([config.run_root, "tests", "t#{System.unique_integer([:positive, :monotonic])}"])

    if File.exists?(dir), do: raise("sandbox #{dir} already exists")

    for sub <- ~w(home tmp base), do: File.mkdir_p!(Path.join(dir, sub))
    File.chmod!(dir, 0o700)

    sandbox = %{
      key: key,
      slug: slug,
      dir: dir,
      home: Path.join(dir, "home"),
      tmp: Path.join(dir, "tmp"),
      base: Path.join(dir, "base"),
      port: reserve_port(),
      device_id: "e2e-#{System.unique_integer([:positive])}",
      harness: harness,
      source: source,
      package: Keyword.get(opts, :package, config.package.dir),
      gateway: nil,
      scripted: nil,
      credential_holder: nil,
      source_env: [],
      wrap: [],
      logs: []
    }

    :ets.insert(@table, {key, sandbox})
    ExUnit.Callbacks.on_exit({:sandbox, key}, fn -> stop(key) end)

    sandbox = place_model_source!(sandbox, config, context)
    place_cli!(sandbox)
    env = prepare.(sandbox)

    boot_opts = [
      package_dir: sandbox.package,
      repo_root: dir,
      env: gateway_env(sandbox, config) ++ env,
      wrap: sandbox.wrap,
      boot_timeout_ms: 180_000
    ]

    case LegGateway.boot(sandbox.base, sandbox.port, boot_opts) do
      {:ok, gateway} ->
        sandbox = put_gateway(sandbox, gateway)

        case await_ready(sandbox, harness.name, timeout_ms: 900_000) do
          :ok ->
            sandbox

          {:error, {:not_ready, detail}} when source == "scripted" ->
            # In the network sandbox the gateway's catalog lookups are blocked,
            # so boot never confirms readiness from a catalog. That gap alone
            # is expected; any other gap still fails the test.
            if Tightbeam.E2E.Scripted.only_catalog_blocked?(
                 detail,
                 "#{harness.name} on #{E2E.machine()}"
               ),
               do: sandbox,
               else:
                 raise("gateway is not ready to run #{harness.name} turns (not_ready): #{detail}")

          {:error, {kind, detail}} ->
            raise "gateway is not ready to run #{harness.name} turns (#{kind}): #{detail}"
        end

      {:error, reason, gateway} ->
        put_gateway(sandbox, gateway)
        raise "packaged gateway did not come up on port #{sandbox.port}: #{inspect(reason)}"
    end
  end

  @doc """
  Waits until the sandbox's gateway says `harness` can run turns, and returns
  what `LegGateway.await_runnable/4` returns.

  The gateway prints its boot summary once, after waiting at most 10 seconds
  for the harnesses' model lists. A harness whose list was still being read
  then is reported as `:catalog_not_derived_yet`, which is not a verdict on it.
  In that case only, the gateway's live readiness is read until the list has
  been read or `:timeout_ms` is over; the gateway's last answer is returned.

  The live read needs a device token. `:token` is one the test already holds.
  Without it the sandbox's own device is enrolled, the one `journey_ctx/1`
  enrolls again for the test's client.
  """
  def await_ready(sandbox, harness, opts) do
    timeout_ms = Keyword.fetch!(opts, :timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    result =
      LegGateway.await_runnable(sandbox.gateway, harness, E2E.machine(),
        timeout_ms: timeout_ms,
        progress: fn _ -> :ok end
      )

    if catalog_pending?(result, harness) do
      token = opts[:token] || device_token!(sandbox)
      await_catalog(sandbox, harness, token, deadline, result)
    else
      result
    end
  end

  defp await_catalog(sandbox, harness, token, deadline, last) do
    result =
      case SimClient.get(
             %{host: "127.0.0.1", port: sandbox.port, token: token},
             "/api/setup-readiness"
           ) do
        {200, %{"lines" => lines}} -> LegGateway.leg_verdict(lines, harness, E2E.machine())
        _unanswered -> last
      end

    cond do
      not catalog_pending?(result, harness) ->
        result

      System.monotonic_time(:millisecond) >= deadline ->
        result

      true ->
        Process.sleep(1_000)
        await_catalog(sandbox, harness, token, deadline, result)
    end
  end

  defp catalog_pending?({:error, {:not_ready, detail}}, harness),
    do: detail =~ "for #{harness} on #{E2E.machine()} (:catalog_not_derived_yet)"

  defp catalog_pending?(_result, _harness), do: false

  defp device_token!(sandbox) do
    {:ok, %{token: token}} = pair(sandbox)
    token
  end

  @doc "Enrolls the sandbox's device, or gives it a new token if it is enrolled."
  def pair(sandbox) do
    SimClient.pair("127.0.0.1", sandbox.port, device_id: sandbox.device_id, claimed_name: "e2e")
  end

  @doc "Records the gateway handle currently running in the sandbox."
  def put_gateway(sandbox, gateway) do
    sandbox = %{sandbox | gateway: gateway}
    :ets.insert(@table, {sandbox.key, sandbox})
    sandbox
  end

  @doc """
  Restarts the sandbox gateway with the packaged lifecycle: `stop`, wait for
  the process to exit, then start the same package on the same base and port.
  `while_stopped` runs after the stop and before the start, for a test that
  changes the stopped store. `env` adds gateway environment variables from
  this start on, for a test that changes the installation's configuration.
  `package` starts another extracted package instead, with its CLI, as an
  upgrade does.
  Returns `{:ok, sandbox}` with the new gateway, or `{:error, reason}`.
  """
  def restart(sandbox, while_stopped \\ fn -> :ok end, env \\ [], package \\ nil) do
    old = sandbox.gateway

    # An upgrade's authorization (`upgrade_env/2`) is for that one start.
    boot_opts =
      Keyword.update!(old.boot_opts, :env, fn kept ->
        List.keydelete(kept, "TIGHTBEAM_LIVE_BASE_TRANSITION", 0) ++ env
      end)

    with :ok <- packaged_stop(sandbox),
         :ok <- while_stopped.() do
      {sandbox, boot_opts} =
        if package do
          sandbox = %{sandbox | package: package}
          place_cli!(sandbox)
          {sandbox, Keyword.put(boot_opts, :package_dir, package)}
        else
          {sandbox, boot_opts}
        end

      case LegGateway.boot(sandbox.base, sandbox.port, boot_opts) do
        {:ok, gateway} ->
          sandbox = put_gateway(sandbox, gateway)

          cond do
            gateway.os_pid == old.os_pid -> {:error, {:same_pid, old.os_pid}}
            true -> {:ok, sandbox}
          end

        {:error, reason, gateway} ->
          put_gateway(sandbox, gateway)
          {:error, {:restart_boot_failed, reason}}
      end
    end
  end

  @doc """
  The gateway environment for starting `package` on the sandbox's base in an
  upgrade (`restart/4`). Only a candidate or tag carries the release provenance
  that lets a package take over an existing base by itself; any other build
  needs the operator to authorize the exact transition: this base, from the
  build that owns it to `package`'s build.
  """
  def upgrade_env(_sandbox, %{release_evidence: true}), do: []

  def upgrade_env(sandbox, package) do
    {base, 0} = System.cmd("pwd", ["-P"], cd: sandbox.base)
    owner = sandbox.base |> Path.join("build-owner.json") |> File.read!() |> JSON.decode!()

    [manifest] =
      Path.wildcard(Path.join(package.dir, "release/lib/tightbeam-*/build-manifest.json"))

    [
      {"TIGHTBEAM_LIVE_BASE_TRANSITION",
       JSON.encode!(%{
         "base" => String.trim(base),
         "source" => owner["buildIdentity"],
         "target" => manifest |> File.read!() |> JSON.decode!() |> Map.fetch!("buildIdentity")
       })}
    ]
  end

  @doc "Stops the sandbox gateway (test teardown). The directory is left for the recorder."
  def stop(key) do
    case lookup(key) do
      %{gateway: nil} = sandbox ->
        try do
          ModelSource.stop(sandbox.scripted)
        after
          return_credential(sandbox)
        end

        :ok

      %{gateway: _} = sandbox ->
        # The credential is written back and its lock released even when
        # stopping raises.
        try do
          result = packaged_stop(sandbox)
          ModelSource.stop(sandbox.scripted)

          File.write!(
            Path.join(sandbox.dir, "teardown.txt"),
            "packaged stop: #{inspect(result)}\n"
          )
        after
          return_credential(sandbox)
        end

        :ok

      nil ->
        :ok
    end
  end

  # `tightbeam-gateway stop` against the sandbox base, then the adapters the
  # gateway started (they do not exit with it). Falls back to the leg
  # gateway's identity-gated SIGTERM if the packaged stop refuses.
  defp packaged_stop(%{gateway: gateway} = sandbox) do
    descendants =
      if LegGateway.ours?(gateway), do: LegGateway.capture_tree(gateway.os_pid), else: []

    {out, code} =
      System.cmd(Path.join(sandbox.package, "bin/tightbeam-gateway"), ["stop"],
        env: [
          {"HOME", sandbox.home},
          {"TMPDIR", sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", sandbox.base},
          {"RELEASE_NODE", nil},
          {"TIGHTBEAM_NODE", nil}
        ],
        cd: sandbox.dir,
        stderr_to_stdout: true
      )

    result =
      if code == 0 do
        await_exit(gateway, 60_000)
      else
        {:error, {:packaged_stop_refused, code, String.trim(out)}}
      end

    result =
      case result do
        :ok ->
          :ok

        error ->
          # Still alive after the packaged stop: signal it by its captured
          # identity so the sandbox never outlives its test.
          _ = LegGateway.teardown(gateway, remove: false)
          error
      end

    if gateway.port_ref && Port.info(gateway.port_ref), do: Port.close(gateway.port_ref)
    # Only the adapters still running; most exit with the gateway.
    descendants
    |> Enum.filter(fn {pid, command} -> LegGateway.process_command(pid) == command end)
    |> LegGateway.reap_descendants(10_000)

    result
  end

  defp await_exit(gateway, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      cond do
        not LegGateway.ours?(gateway) -> :ok
        System.monotonic_time(:millisecond) > deadline -> {:error, :still_running}
        true -> Process.sleep(250) && nil
      end
    end)
    |> Enum.find(& &1)
  end

  # Provider accounts are on, as a working installation runs them. A test that
  # needs them off sets the variable to "0".
  defp gateway_env(sandbox, config) do
    h = sandbox.harness

    [
      {"HOME", sandbox.home},
      {"TMPDIR", sandbox.tmp},
      {"npm_config_cache", Path.join(config.run_root, "npm-cache")},
      {"TIGHTBEAM_LOCAL_HOST_NAME", E2E.machine()},
      {"TIGHTBEAM_DEFAULT_HARNESS", h.name},
      {"TIGHTBEAM_DEFAULT_MODEL", h.model},
      {"TIGHTBEAM_DEFAULT_EFFORT", h.effort},
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
    ] ++ sandbox.source_env ++ Enum.to_list(config.selection.flag_env)
  end

  # A real leg gets the harness's test credential (and the recorder's
  # environment, when the scripted component provides one). A scripted leg
  # gets the scripted component's template base, network sandbox and model
  # server, started before the gateway boots.
  defp place_model_source!(%{source: "real", harness: h} = sandbox, config, _context) do
    sandbox = %{sandbox | credential_holder: hold_credential(h)}
    :ets.insert(@table, {sandbox.key, sandbox})

    env =
      place_credential!(
        sandbox,
        Path.join(h.keys_dir, Harnesses.credential_file(h.name)),
        h.kind
      ) ++
        ModelSource.real_leg_env(config.scripted, %{
          dir: sandbox.dir,
          harness: h.name,
          test: sandbox.slug
        })

    %{sandbox | source_env: env}
  end

  defp place_model_source!(%{source: "scripted", harness: h} = sandbox, config, context) do
    opts = %{
      dir: sandbox.dir,
      base: sandbox.base,
      port: sandbox.port,
      harness: h.name,
      area: context[:area],
      test: sandbox.slug
    }

    case ModelSource.start(config.scripted, opts) do
      {:ok, handle, %{env: env, wrap: wrap, logs: logs}} ->
        sandbox = %{sandbox | scripted: handle, source_env: env, wrap: wrap, logs: logs}
        :ets.insert(@table, {sandbox.key, sandbox})
        sandbox

      {:error, reason} ->
        raise "scripted model source did not start: #{inspect(reason)}"
    end
  end

  # Antigravity's sign-in lives in its native profile, not the credential
  # store: a private native home beside the base, used by the pinned agy.
  # Returns the gateway environment that turns Antigravity on there.
  defp place_credential!(%{harness: %{name: "antigravity"}} = sandbox, source_file, _kind) do
    native = antigravity_home(sandbox)

    for dir <- [
          native,
          Path.join(native, ".gemini"),
          Path.join(native, ".gemini/antigravity-cli")
        ] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    target = Path.join(native, Harnesses.credential_path("antigravity"))
    File.cp!(source_file, target)
    File.chmod!(target, 0o600)

    [
      {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"},
      {"TIGHTBEAM_ANTIGRAVITY_CLI", Tightbeam.E2E.Antigravity.install!()},
      {"TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME", native}
    ]
  end

  # homes/<machine>/<harness>/<credential file> plus the same home's metadata,
  # which records the credential kind (docs/ONBOARDING.md).
  defp place_credential!(%{harness: h, base: base}, source_file, kind) do
    home = Path.join([base, "homes", E2E.machine(), h.name])
    File.mkdir_p!(Path.join(home, ".tightbeam"))
    target = Path.join(home, Harnesses.credential_file(h.name))
    File.cp!(source_file, target)
    File.chmod!(target, 0o600)

    File.write!(
      Path.join([home, ".tightbeam", "credential.json"]),
      JSON.encode!(%{"onboarded" => true, "kind" => kind})
    )

    []
  end

  defp antigravity_home(sandbox), do: Path.expand(Path.join(sandbox.dir, "antigravity-home"))

  # A Codex ChatGPT sign-in's refresh token is single-use, so real Codex legs
  # on one take turns: the holder process keeps a run-wide lock from placement
  # until the sandbox's copy has been written back at teardown. Claude and
  # Antigravity sign-ins are written back under the same lock.
  defp hold_credential(%{name: name, kind: "subscription"})
       when name in ["claude", "codex", "antigravity"] do
    parent = self()

    holder =
      spawn(fn ->
        :global.set_lock({{:tightbeam_e2e_sign_in, name}, self()})
        send(parent, {:credential_held, self()})

        receive do
          :release -> :global.del_lock({{:tightbeam_e2e_sign_in, name}, self()})
        end
      end)

    receive do
      {:credential_held, ^holder} -> holder
    end
  end

  defp hold_credential(_harness), do: nil

  defp return_credential(%{credential_holder: nil}), do: :ok

  defp return_credential(%{credential_holder: holder, harness: h} = sandbox) do
    Harnesses.write_back_credential(h, used_credential(sandbox))
  after
    send(holder, :release)
  end

  defp used_credential(%{harness: %{name: "antigravity"}} = sandbox),
    do: Path.join(antigravity_home(sandbox), Harnesses.credential_path("antigravity"))

  defp used_credential(%{harness: h, base: base}),
    do: Path.join([base, "homes", E2E.machine(), h.name, Harnesses.credential_file(h.name)])

  # The packaged CLI, where the gateway's catalog preflight looks for it.
  defp place_cli!(%{base: base, package: package}) do
    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)
    File.cp!(Path.join(package, "bin/tightbeam"), Path.join(bin, "tightbeam"))
    File.chmod!(Path.join(bin, "tightbeam"), 0o755)
  end

  defp reserve_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  @doc "A filesystem-safe id for one test on one leg."
  def slug(module, name, harness, source) do
    area =
      module
      |> Module.split()
      |> List.last()
      |> Macro.underscore()

    test =
      name
      |> to_string()
      |> String.replace_prefix("test ", "")
      |> String.replace(~r/[^A-Za-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 60)

    "#{area}-#{test}-#{harness}-#{source}"
  end
end
