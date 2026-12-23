defmodule Tightbeam.SatelliteAdapterUpdateE2ETest do
  @moduledoc """
  End to end against real satellites reached over SSH: a satellite holding stale
  ACP adapters is refused native Claude onboarding with an explanation naming the
  versions, and `tightbeam update-clients` brings its adapters to this gateway's
  pins and reports them. A newly assimilated satellite holds those pins at once.

  Needs scratch satellites, so it runs only when `TB_E2E_SATELLITES` names them as
  comma-separated `<ssh-dest>=<absolute scratch base dir>` pairs. Each scratch base
  dir is deleted and recreated by the test; never point one at a real install.
  """
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Org, Roles}
  alias Tightbeam.Harness.{Claude, Codex, Support}
  alias Tightbeam.Model
  alias Tightbeam.Wire.Router

  @satellites (System.get_env("TB_E2E_SATELLITES") || "")
              |> String.split(",", trim: true)
              |> Enum.map(fn pair ->
                [dest, base] = String.split(pair, "=", parts: 2)
                {String.trim(dest), String.trim(base)}
              end)

  @stale_claude "0.87.0"
  @stale_codex "2.12.1"

  @moduletag timeout: 900_000
  if @satellites == [] do
    @moduletag skip: "set TB_E2E_SATELLITES to scratch satellites to run this end-to-end test"
  end

  setup_all do
    cli_dir = Path.expand("../cli", __DIR__)
    target_dir = Path.join(cli_dir, "target/satellite-adapter-e2e")

    {output, status} =
      System.cmd("cargo", ["build", "--release"],
        cd: cli_dir,
        env: [{"CARGO_TARGET_DIR", target_dir}],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("CLI build failed:\n#{output}")

    # A release package's CLI: bundled Agent build, beside its provenance.
    bundled_dir = Path.join(cli_dir, "target/satellite-adapter-e2e-bundled")

    {output, status} =
      System.cmd("cargo", ["build", "--release"],
        cd: cli_dir,
        env: [{"CARGO_TARGET_DIR", bundled_dir}, {"TIGHTBEAM_BUNDLED_HARKLIGHT_AGENT", "1"}],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("bundled CLI build failed:\n#{output}")

    {:ok,
     binary: Path.join(target_dir, "release/tightbeam"),
     bundled_binary: Path.join(bundled_dir, "release/tightbeam")}
  end

  setup %{binary: binary} do
    db = :"satellite_adapter_e2e_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    base_dir =
      Path.join(System.tmp_dir!(), "tb-adapter-e2e-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base_dir)
    on_exit(fn -> File.rm_rf!(base_dir) end)
    :ok = Tightbeam.Schema.ensure_all(db)
    register_hosts(db, %{"gateway" => %{ssh: nil, base_dir: base_dir, cli_bin: nil}})

    {:ok, _} =
      DB.query(db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1)")

    session =
      Org.create(db, %{
        session_key: "adapter-e2e",
        display_name: "Adapter E2E",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "gateway",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(db, "adapter-e2e", "carla", session.session_key)

    # Registering a satellite starts its credential server here.
    credential_supervisor =
      start_supervised!(%{
        id: :credential_supervisor,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
        type: :supervisor
      })

    config = %{
      db: db,
      credential_supervisor: credential_supervisor,
      base_dir: base_dir,
      cwd: base_dir,
      default_harness: :claude,
      default_model: Model.new("fable"),
      provider_accounts_enabled: false,
      onboarding_lease_ms: 60_000,
      wake_tick_ms: 1_000
    }

    Tightbeam.Archetypes.load!(base_dir)
    handlers = Gateway.handlers(config)

    # The test build registers a fixture harness whose package is not on npm; a
    # production gateway has no such pin, so the served answer leaves it out.
    fixture = Tightbeam.Harness.Fixture.install_package()

    handlers =
      Map.update!(handlers, "update-clients", fn handler ->
        fn call ->
          Map.update!(handler.(call), :adapters, fn pins ->
            Enum.reject(pins, &(&1.package == fixture))
          end)
        end
      end)

    Tightbeam.Rules.load!(base_dir, Map.keys(handlers))

    router =
      Router.init(
        db: db,
        base_dir: base_dir,
        handlers: handlers,
        cli_token: "tbc_adapter_e2e",
        session_status: fn _ -> nil end
      )

    bandit =
      start_supervised!(
        {Bandit, plug: {Router, router}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

    run = fn binary, args, env ->
      System.cmd(binary, args ++ ["--as-user", "carla"],
        cd: base_dir,
        env:
          [
            {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
            {"TIGHTBEAM_TOKEN", "tbc_adapter_e2e"}
          ] ++ env,
        stderr_to_stdout: true
      )
    end

    %{db: db, base_dir: base_dir, cli: &run.(binary, &1, &2), run: run}
  end

  test "stale satellite adapters are explained at onboarding and pinned by update-clients",
       ctx do
    claude = Claude.install_package()
    codex = Codex.install_package()

    hosts =
      @satellites
      |> Enum.with_index(1)
      |> Enum.map(fn {{dest, base}, index} ->
        name = "stale-sat-#{index}"
        stale_satellite!(dest, base)
        on_exit(fn -> remote!(dest, "rm -rf #{Support.shell_quote(base)}") end)

        register_hosts(ctx.db, %{
          name => %{ssh: dest, base_dir: base, cli_bin: Path.join(base, "bin")}
        })

        assert installed(dest, base) == {@stale_claude, @stale_codex}
        {name, dest, base}
      end)

    for {name, _dest, _base} <- hosts do
      {output, status} = ctx.cli.(["onboard", "anthropic"], [{"TIGHTBEAM_MACHINE", name}])
      IO.puts("\n--- TIGHTBEAM_MACHINE=#{name} onboard anthropic (exit #{status}) ---\n#{output}")
      assert status != 0
      assert output =~ "native_claude_executable_unavailable"

      assert output =~
               "the Claude adapter on #{name} is #{@stale_claude}; " <>
                 "this gateway needs #{Claude.adapter_version()}"
    end

    {output, status} = ctx.cli.(["update-clients"], [])
    IO.puts("\n--- update-clients (exit #{status}) ---\n#{output}")

    for {name, dest, base} <- hosts do
      assert [line] =
               Regex.run(~r/^\[update-clients\] #{name}: adapters updated \(.*\)$/m, output)

      assert line =~ "#{claude} #{@stale_claude} -> #{Claude.adapter_version()}"
      assert line =~ "#{codex} #{@stale_codex} -> #{Codex.adapter_version()}"

      assert installed(dest, base) == {Claude.adapter_version(), Codex.adapter_version()}
    end

    {output, status} = ctx.cli.(["update-clients"], [])
    IO.puts("\n--- update-clients again (exit #{status}) ---\n#{output}")

    for {name, _dest, _base} <- hosts do
      assert [line] =
               Regex.run(~r/^\[update-clients\] #{name}: adapters current \(.*\)$/m, output)

      assert line =~ "#{claude} #{Claude.adapter_version()}"
      assert line =~ "#{codex} #{Codex.adapter_version()}"
    end
  end

  test "assimilate installs this gateway's exact adapter pins on a new satellite", ctx do
    # Registration copies these to the satellite so its CLI can find the gateway.
    File.write!(
      Path.join(ctx.base_dir, "gateway.json"),
      JSON.encode!(%{port: 11_373, cliToken: "tbc_adapter_e2e"})
    )

    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:11373")
    on_exit(fn -> Application.delete_env(:tightbeam, :advertised_url) end)

    for {{dest, scratch}, index} <- Enum.with_index(@satellites, 1) do
      base = scratch <> "-assimilated"
      remote!(dest, "rm -rf #{Support.shell_quote(base)}")
      on_exit(fn -> remote!(dest, "rm -rf #{Support.shell_quote(base)}") end)

      {output, status} =
        ctx.cli.(
          ["assimilate", dest, "--name", "new-sat-#{index}", "--base-dir", base] ++
            ["--harness", "claude,codex"],
          []
        )

      IO.puts("\n--- assimilate (exit #{status}) ---\n#{output}")
      assert status == 0
      assert installed(dest, base) == {Claude.adapter_version(), Codex.adapter_version()}

      manifest =
        remote!(dest, "cat #{Support.shell_quote(Path.join(base, "adapters/package.json"))}")

      assert JSON.decode!(manifest)["dependencies"] == %{
               Claude.install_package() => Claude.adapter_version(),
               Codex.install_package() => Codex.adapter_version()
             }
    end
  end

  @release_build 7393

  test "a newer release build of the same version replaces a satellite CLI; a newer one is kept",
       ctx do
    linux =
      Enum.find(@satellites, fn {dest, _base} ->
        remote!(dest, "uname -s") |> String.trim() == "Linux"
      end)

    {dest, base} = linux || flunk("build refresh needs a Linux scratch satellite")
    assert :os.type() == {:unix, :linux}, "a Linux gateway ships its own CLI to a Linux satellite"
    {version, 0} = System.cmd(ctx.binary, ["version"])
    version = String.trim(version)
    tag = "v#{version}+#{@release_build}"
    package = packaged_cli!(ctx.bundled_binary, tag)
    packaged_sha = sha256!(Path.join(package, "bin/tightbeam"))
    plain = File.read!(ctx.binary)
    plain_sha = :crypto.hash(:sha256, plain) |> Base.encode16(case: :lower)
    refute plain_sha == packaged_sha

    older = base <> "-older-build"
    newer = base <> "-newer-build"
    q = &Support.shell_quote/1

    for {sat, marker} <- [{older, nil}, {newer, "v#{version}+9999 #{plain_sha}"}] do
      remote!(dest, "rm -rf #{q.(sat)} && mkdir -p #{q.(sat <> "/bin")} #{q.(sat <> "/libexec")}")
      on_exit(fn -> remote!(dest, "rm -rf #{q.(sat)}") end)

      {_, 0} =
        System.cmd("scp", [
          "-q",
          "-o",
          "BatchMode=yes",
          ctx.binary,
          "#{dest}:#{sat}/bin/tightbeam"
        ])

      remote!(
        dest,
        "chmod +x #{q.(sat <> "/bin/tightbeam")}; printf 'old agent\\n' > #{q.(sat <> "/libexec/harklight-agent")}"
      )

      if marker,
        do: remote!(dest, "printf '%s\\n' #{q.(marker)} > #{q.(sat <> "/bin/.tightbeam-build")}")
    end

    register_hosts(ctx.db, %{
      "older-build" => %{ssh: dest, base_dir: older, cli_bin: older <> "/bin"},
      "newer-build" => %{ssh: dest, base_dir: newer, cli_bin: newer <> "/bin"}
    })

    packaged = Path.join(package, "bin/tightbeam")
    {output, status} = ctx.run.(packaged, ["update-clients"], [])
    IO.puts("\n--- packaged #{tag} update-clients (exit #{status}) ---\n#{output}")

    assert output =~ "[update-clients] older-build: updated (#{version} -> #{version}) as #{tag}"

    assert output =~
             "[update-clients] newer-build: kept (#{version}+9999, not older than #{tag})"

    assert remote_sha!(dest, older <> "/bin/tightbeam") == packaged_sha

    assert remote!(dest, "cat #{q.(older <> "/bin/.tightbeam-build")}") ==
             "#{tag} #{packaged_sha}\n"

    assert remote!(dest, "cat #{q.(older <> "/libexec/harklight-agent")}") == "packaged agent\n"
    assert remote_sha!(dest, newer <> "/bin/tightbeam") == plain_sha
    assert remote!(dest, "cat #{q.(newer <> "/libexec/harklight-agent")}") == "old agent\n"

    {output, status} = ctx.run.(packaged, ["update-clients"], [])
    IO.puts("\n--- packaged #{tag} update-clients again (exit #{status}) ---\n#{output}")
    assert output =~ "[update-clients] older-build: already current (#{version}) #{tag}"
    assert output =~ "[update-clients] newer-build: kept (#{version}+9999"
  end

  # A packaged release root: bin/tightbeam, libexec/harklight-agent, provenance.
  defp packaged_cli!(binary, tag) do
    root = Path.join(System.tmp_dir!(), "tb-packaged-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "bin"))
    File.mkdir_p!(Path.join(root, "libexec"))
    File.cp!(binary, Path.join(root, "bin/tightbeam"))
    File.chmod!(Path.join(root, "bin/tightbeam"), 0o755)
    File.write!(Path.join(root, "libexec/harklight-agent"), "packaged agent\n")
    File.chmod!(Path.join(root, "libexec/harklight-agent"), 0o755)

    File.write!(
      Path.join(root, "release-provenance.json"),
      JSON.encode!(%{
        format: "tightbeam-release-provenance/v1",
        repository: "clickety-clacks/tightbeam",
        tag: tag,
        commit: String.duplicate("a", 40)
      })
    )

    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  defp sha256!(path),
    do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  defp remote_sha!(dest, path),
    do:
      remote!(dest, "sha256sum #{Support.shell_quote(path)}")
      |> String.split()
      |> hd()

  # A satellite as an October install left it: an older CLI and stale adapters.
  defp stale_satellite!(dest, base) do
    q = &Support.shell_quote/1

    remote!(dest, """
    set -e
    rm -rf #{q.(base)}
    mkdir -p #{q.(Path.join(base, "bin"))}
    printf '#!/bin/sh\\necho 0.0.9\\n' > #{q.(Path.join(base, "bin/tightbeam"))}
    chmod +x #{q.(Path.join(base, "bin/tightbeam"))}
    npm install --prefix #{q.(Path.join(base, "adapters"))} --save-exact \
      #{q.(Claude.install_package() <> "@" <> @stale_claude)} \
      #{q.(Codex.install_package() <> "@" <> @stale_codex)} >&2
    """)
  end

  defp installed(dest, base) do
    read = fn package ->
      path = Path.join([base, "adapters/node_modules", package, "package.json"])
      remote!(dest, "cat #{Support.shell_quote(path)}") |> JSON.decode!() |> Map.fetch!("version")
    end

    {read.(Claude.install_package()), read.(Codex.install_package())}
  end

  defp remote!(dest, script) do
    {output, status} =
      System.cmd("ssh", ["-o", "BatchMode=yes", "--", dest, script])

    if status != 0, do: raise("ssh #{dest} failed (#{status}):\n#{output}")
    output
  end
end
