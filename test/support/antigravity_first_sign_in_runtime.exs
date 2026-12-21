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
  # leaves a token where the real one does.
  defp release!(base) do
    dir = Path.join(base, "release")
    File.mkdir_p!(dir)
    agy = Path.join(dir, "antigravity")

    File.write!(agy, ~S"""
    #!/bin/sh
    set -eu
    test "$*" = "--login --disable-telemetry"
    printf '%s' synthetic-antigravity-token > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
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
