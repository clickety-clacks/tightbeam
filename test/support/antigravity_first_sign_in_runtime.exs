ExUnit.start(autorun: false)

# Antigravity's first sign-in through the real `tightbeam` CLI, on this machine
# and on a satellite, with nothing of Antigravity's on disk yet or with the
# folders a failed attempt left behind. Provisioning runs its real host helper.
# Stood in for: Google's download (a local archive of a stand-in `agy`, pinned
# for this test) and `ssh` (runs the remote command here, in the satellite's
# own base directory).
defmodule AntigravityFirstSignInRuntime do
  import Bitwise
  import ExUnit.Assertions

  alias Tightbeam.{Credentials, DB, Devices, Gateway, Homes, Placement}
  alias Tightbeam.{ProviderAccounts, Rules, Schema}
  alias Tightbeam.Harness.Antigravity
  alias Tightbeam.Harness.Antigravity.Target
  alias Tightbeam.Wire.Router

  @token ".gemini/antigravity-cli/antigravity-oauth-token"

  def run do
    for app <- [:bandit, :inets], do: {:ok, _} = Application.ensure_all_started(app)

    Tightbeam.GuardGatewayFixture.run!(fn %{db: db, config: config, base: base} ->
      Devices.add_user(db, "synthetic-admin", true)
      Rules.load!(Path.join(base, "no-rules"), Map.keys(Gateway.handlers(config)))
      :ok = Schema.ensure_all(db, provider_accounts_enabled: true)
      :ok = Tightbeam.Capacity.Store.ensure_schema(db)
      Application.put_env(:tightbeam, :antigravity_interactive, true)

      satellite_base = Path.join(Path.dirname(base), "satellite-base")
      File.mkdir_p!(satellite_base)
      release = release!(base)
      install_ssh!(base)
      local = Placement.local_host_name()

      {:ok, _} =
        DB.query(
          db,
          "INSERT INTO hosts(name, ssh, baseDir) VALUES('satellite', 'satellite.invalid', ?1)",
          [satellite_base]
        )

      config =
        Map.merge(config, %{
          provider_accounts_enabled: true,
          cli_bin: Path.expand("cli/target/release"),
          harness_target_overrides: %{
            antigravity_provision: fn destination, request ->
              Target.provision(destination, %{request | releases: release})
            end
          }
        })

      servers = [
        credentials!(db, local, base: base),
        credentials!(db, "satellite",
          base: satellite_base,
          ssh: "satellite.invalid",
          staging_base_dir: base
        )
      ]

      opts =
        Router.init(
          db: db,
          base_dir: base,
          handlers: Gateway.handlers(config),
          cli_token: "synthetic-wire-token",
          provider_accounts_enabled: true
        )

      {:ok, listener} =
        Bandit.start_link(plug: {Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

      try do
        {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

        for {machine, machine_base} <- [{local, base}, {"satellite", satellite_base}],
            route <- [:added_account, :machine_default],
            before <- [:nothing, :failed_attempt] do
          signs_in!(db, port, machine, machine_base, route, before)
          if route == :machine_default, do: lists_models!(config, machine, machine_base)
        end
      after
        Supervisor.stop(listener)
        Enum.each(servers, &GenServer.stop/1)
      end
    end)
  end

  defp credentials!(db, machine, opts) do
    {base, opts} = Keyword.pop!(opts, :base)

    {:ok, server} =
      Credentials.start_link(
        [
          name: Credentials.server(machine),
          base_dir: base,
          machine: machine,
          provider_accounts_db: db
        ] ++ opts
      )

    server
  end

  defp signs_in!(db, port, machine, base, route, before) do
    root = Path.join(base, "antigravity")
    profile = Path.join([root, "home", ".gemini", "antigravity-cli"])
    File.rm_rf!(root)

    if before == :failed_attempt do
      # What the fault left: the linked conversation folders at the umask.
      for entry <- ["conversations", "brain"], do: File.mkdir_p!(Path.join(profile, entry))
      assert mode(root) == 0o755
    end

    label = "#{machine} #{before}"

    args =
      case route do
        :added_account -> ["--account", "new", "--label", label]
        :machine_default -> []
      end

    assert cli!(port, machine, base, args) =~ ~s("status": "onboarded")

    slot =
      case route do
        :machine_default ->
          "shared"

        :added_account ->
          {:ok, [[id]]} =
            DB.query(db, "SELECT id FROM provider_accounts WHERE label=?1 AND host=?2", [
              label,
              machine
            ])

          id
      end

    assert %{"loginState" => "signed_in"} =
             ProviderAccounts.for_slot(db, machine, :antigravity, slot)

    %{path: home} = ProviderAccounts.committed_home(db, machine, :antigravity, slot)
    assert Homes.login_home?(home)
    assert File.read!(Path.join(home, @token)) == "synthetic-antigravity-token"

    for entry <- ["conversations", "brain"] do
      assert File.read_link!(Path.join([home, ".gemini", "antigravity-cli", entry])) ==
               Path.join(profile, entry)
    end

    for directory <- [root, Path.join(root, "home"), Path.dirname(profile), profile],
        do: assert(mode(directory) == 0o700, "#{directory} is #{inspect(mode(directory))}")
  end

  # The machine's own model-list check names no account. It must read the login
  # home the sign-in above wrote to: the native profile holds no token.
  defp lists_models!(config, machine, base) do
    refute File.exists?(Path.join([base, "antigravity", "home", @token]))
    ssh = if machine == "satellite", do: "satellite.invalid"

    probe = %{
      base_dir: base,
      host_name: machine,
      host_config: %{base_dir: base, ssh: ssh, cli_bin: config.cli_bin},
      options: %{account_writer_config: config}
    }

    assert {:ok, [%{family: "gemini-4-neon", efforts: ["low", "high"]}]} =
             Antigravity.fetch_catalog(probe)
  end

  defp mode(path), do: File.stat!(path).mode &&& 0o777

  defp cli!(port, machine, base, args) do
    argv =
      [Path.expand("cli/target/release/tightbeam"), "onboard", "antigravity"] ++
        args ++ ["--as-user", "synthetic-admin"]

    {output, status} =
      System.cmd("/bin/sh", ["-c", ~S("$@" </dev/null), "sh" | argv],
        env: [
          {"TIGHTBEAM_BASE_DIR", base},
          {"TIGHTBEAM_MACHINE", machine},
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
          {"TIGHTBEAM_TOKEN", "synthetic-wire-token"}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, "onboard antigravity on #{machine} #{inspect(args)}: #{output}"
    output
  end

  # The archive Google would serve, holding a stand-in `agy` whose `--login`
  # leaves a token where the real one does. Otherwise it answers ACP as agy
  # 1.5.22 does: no session without the token, and with it the model options
  # (cut down here to one model).
  defp release!(base) do
    dir = Path.join(base, "release")
    File.mkdir_p!(dir)
    agy = Path.join(dir, "antigravity")

    File.write!(agy, ~S"""
    #!/usr/bin/python3 -I
    import json, os, sys
    token = os.path.join(os.environ["HOME"], ".gemini/antigravity-cli/antigravity-oauth-token")
    if sys.argv[1:] == ["--login", "--disable-telemetry"]:
        with open(token, "w") as stream:
            stream.write("synthetic-antigravity-token")
        sys.exit()
    assert sys.argv[1:] == ["--disable-telemetry"], sys.argv
    session = {
        "sessionId": "synthetic-session",
        "models": {"availableModels": [
            {"modelId": "gemini-4-neon-high", "name": "Gemini Neon (High)"},
            {"modelId": "gemini-4-neon-low", "name": "Gemini Neon (Low)"}]},
        "configOptions": [
            {"id": "model", "type": "select", "currentValue": "gemini-4-neon",
             "options": [{"value": "gemini-4-neon", "name": "Gemini Neon"}]},
            {"id": "thought_level", "type": "select", "currentValue": "high",
             "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]}]}
    for line in sys.stdin:
        message = json.loads(line)
        if "id" not in message:
            continue
        reply = {"jsonrpc": "2.0", "id": message["id"], "result": {}}
        if message["method"] == "initialize":
            reply["result"] = {"protocolVersion": 1, "agentCapabilities": {
                "sessionCapabilities": {"close": {}}}}
        elif message["method"] == "session/new" and os.path.exists(token):
            reply["result"] = session
        elif message["method"] == "session/new":
            del reply["result"]
            reply["error"] = {"code": -32000, "message": "Authentication required"}
        print(json.dumps(reply), flush=True)
    """)

    File.chmod!(agy, 0o755)
    archive = Path.join(dir, "release.tar.gz")
    {_, 0} = System.cmd("tar", ["-czf", archive, "-C", dir, "antigravity"])

    {platform, 0} =
      System.cmd("/usr/bin/python3", [
        "-I",
        "-c",
        "import platform; m = platform.machine().lower(); " <>
          "c = {'aarch64': 'arm64', 'arm64': 'arm64', 'amd64': 'x86_64'}.get(m, m); " <>
          "print(platform.system().lower() + '_' + c)"
      ])

    platform = String.trim(platform)
    digest = hash(:sha256, agy)

    Application.put_env(:tightbeam, :antigravity_cli_pins, %{
      digest => %{"platform" => platform, "version" => "stand-in", "args" => []}
    })

    %{
      platform => %{
        "url" => "file://" <> archive,
        "sha512" => hash(:sha512, archive),
        "sha256" => digest,
        "version" => "stand-in"
      }
    }
  end

  defp hash(kind, path),
    do: :crypto.hash(kind, File.read!(path)) |> Base.encode16(case: :lower)

  defp install_ssh!(base) do
    path = Path.join(base, "fixture-bin/ssh")

    File.write!(path, ~S"""
    #!/bin/sh
    while [ "$1" != satellite.invalid ]; do shift; done
    shift
    exec /bin/sh -c "$*"
    """)

    File.chmod!(path, 0o755)
  end
end

AntigravityFirstSignInRuntime.run()
IO.puts("antigravity-first-sign-in: ok")
