defmodule Tightbeam.SatelliteAdapterUpdateE2ETest do
  @moduledoc """
  End to end against real satellites reached over SSH: a satellite holding stale
  ACP adapters is refused native Claude onboarding with an explanation naming the
  versions, and `tightbeam update-clients` brings its adapters to this gateway's
  pins and reports them.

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
    {:ok, binary: Path.join(target_dir, "release/tightbeam")}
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

    config = %{
      db: db,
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

    cli = fn args, env ->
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

    %{db: db, cli: cli}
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
