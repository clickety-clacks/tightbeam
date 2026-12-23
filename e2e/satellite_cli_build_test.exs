# The satellite-cli area: the CLI copy the gateway installs in `<base>/bin`
# knows which release build it is, so `tightbeam update-clients` run from it,
# as a user does, replaces a satellite CLI on an older build of the same version.
#
# The package under test boots as a release: when it carries no release
# provenance (a `build:` package), this test gives a copy of it provenance for
# the build its setup-build.json names. The satellite is a second base
# directory on this machine behind its own sshd, so the ssh is real. Its older
# build is a stand-in that answers the same version.

defmodule Tightbeam.E2E.SatelliteCliBuildTest do
  use Tightbeam.E2E.Case, area: "satellite-cli", legs: :none

  alias Tightbeam.ClientE2E.LegGateway
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Satellite}

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "the satellite's older CLI build and its codex CLI"

  @user "e2e"

  test "update-clients from the gateway's CLI copy replaces an older build of the same version",
       context do
    config = E2E.config()
    dir = Path.join([config.run_root, "tests", "t#{System.unique_integer([:positive])}"])
    for sub <- ~w(home tmp base stubs), do: File.mkdir_p!(Path.join(dir, sub))
    File.chmod!(dir, 0o700)

    {package, tag} = released_package!(config.package, dir)
    version = String.trim_leading(tag, "v") |> String.split("+") |> hd()

    # Assimilating for codex needs a codex CLI on the satellite; none runs here.
    stub = Path.join([dir, "stubs", "codex"])
    File.write!(stub, "#!/bin/sh\nexit 0\n")
    File.chmod!(stub, 0o755)
    satellite = Satellite.start!(Path.dirname(stub))

    sandbox = boot!(context, dir, package, satellite)
    path = satellite.bin <> ":" <> System.get_env("PATH")
    gateway_cli = Path.join(sandbox.base, "bin/tightbeam")
    copy_sha = sha256!(gateway_cli)
    assert copy_sha == sha256!(Path.join(package, "bin/tightbeam"))

    assert File.read!(Path.join(sandbox.base, "bin/.tightbeam-build")) ==
             "#{tag} #{copy_sha}\n"

    cli = fn args -> run(gateway_cli, sandbox, path, args) end
    cli!(cli, ["add-user", @user, "--admin"])

    cli!(cli, [
      "assimilate",
      "satellite",
      "--name",
      "satellite",
      "--base-dir",
      satellite.base,
      "--harness",
      "codex",
      "--as-user",
      @user
    ])

    satellite_cli = Path.join(satellite.base, "bin/tightbeam")
    satellite_marker = Path.join(satellite.base, "bin/.tightbeam-build")
    assert sha256!(satellite_cli) == copy_sha
    assert File.read!(satellite_marker) == "#{tag} #{copy_sha}\n"

    # An older release build of the same version, as an earlier update left it.
    File.rm!(satellite_cli)
    File.write!(satellite_cli, "#!/bin/sh\necho #{version}\n")
    File.chmod!(satellite_cli, 0o755)
    File.write!(satellite_marker, "v#{version}+1 #{sha256!(satellite_cli)}\n")

    {out, code} = cli.(["update-clients", "--as-user", @user])
    IO.puts("\n--- update-clients from the gateway's CLI copy (exit #{code}) ---\n#{out}")
    assert out =~ "[update-clients] satellite: updated (#{version} -> #{version}) as #{tag}"
    assert sha256!(satellite_cli) == copy_sha
    assert File.read!(satellite_marker) == "#{tag} #{copy_sha}\n"

    {out, code} = cli.(["update-clients", "--as-user", @user])
    IO.puts("\n--- update-clients again (exit #{code}) ---\n#{out}")
    assert out =~ "[update-clients] satellite: already current (#{version}) #{tag}"
  end

  # The package as a release: itself when it has provenance, else a copy given
  # provenance for its setup-build.json tag, with its payload manifest renewed.
  defp released_package!(package, dir) do
    provenance = Path.join(package.dir, "release-provenance.json")

    if File.regular?(provenance) do
      {package.dir, JSON.decode!(File.read!(provenance))["tag"]}
    else
      %{"commit" => commit, "tag" => tag} =
        JSON.decode!(File.read!(Path.join(package.dir, "setup-build.json")))

      copy = Path.join(dir, "package")
      {out, 0} = System.cmd("cp", ["-R", package.dir, copy], stderr_to_stdout: true)
      assert out == ""

      File.write!(
        Path.join(copy, "release-provenance.json"),
        JSON.encode!(%{
          format: "tightbeam-release-provenance/v1",
          repository: "clickety-clacks/tightbeam",
          tag: tag,
          commit: commit
        })
      )

      repo = Path.expand("..", __DIR__)

      {out, code} =
        System.cmd("elixir", [Path.join(repo, "packaging/payload-manifest.exs"), "generate", copy],
          stderr_to_stdout: true
        )

      assert code == 0, "renewing the payload manifest failed: #{out}"
      {copy, tag}
    end
  end

  defp boot!(context, dir, package, satellite) do
    key = Sandbox.key(context.module, context.test, nil, nil)

    sandbox = %{
      key: key,
      slug: Sandbox.slug(context.module, context.test, "none", "none"),
      dir: dir,
      home: Path.join(dir, "home"),
      tmp: Path.join(dir, "tmp"),
      base: Path.join(dir, "base"),
      port: free_port(),
      package: package,
      gateway: nil,
      scripted: nil,
      credential_holder: nil,
      logs: []
    }

    # Registered so the recorder keeps the gateway log and state.db on failure.
    :ets.insert(:tightbeam_e2e_sandboxes, {key, sandbox})
    on_exit({:sandbox, key}, fn -> Sandbox.stop(key) end)

    env = [
      {"HOME", sandbox.home},
      {"TMPDIR", sandbox.tmp},
      {"PATH", satellite.bin <> ":" <> System.get_env("PATH")},
      {"npm_config_cache", Path.join(E2E.config().run_root, "npm-cache")},
      {"TIGHTBEAM_LOCAL_HOST_NAME", E2E.machine()},
      {"TIGHTBEAM_ADVERTISED_URL", "http://127.0.0.1:#{sandbox.port}"}
    ]

    case LegGateway.boot(sandbox.base, sandbox.port,
           package_dir: package,
           repo_root: dir,
           env: env,
           boot_timeout_ms: 180_000
         ) do
      {:ok, gateway} ->
        Sandbox.put_gateway(sandbox, gateway)

      {:error, reason, gateway} ->
        Sandbox.put_gateway(sandbox, gateway)
        flunk("packaged gateway did not come up: #{inspect(reason)}")
    end
  end

  defp run(binary, sandbox, path, args) do
    System.cmd(binary, args,
      env: [
        {"HOME", sandbox.home},
        {"TMPDIR", sandbox.tmp},
        {"PATH", path},
        {"TIGHTBEAM_BASE_DIR", sandbox.base}
      ],
      cd: sandbox.dir,
      stderr_to_stdout: true
    )
  end

  defp cli!(cli, args) do
    {out, code} = cli.(args)
    assert code == 0, "#{Enum.join(args, " ")} failed (exit #{code}): #{out}"
    out
  end

  defp sha256!(path),
    do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
