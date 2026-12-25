# The satellite-cli area: the CLI copy the gateway installs in `<base>/bin`
# knows which release build it is, so `tightbeam update-clients` run from it,
# as a user does, replaces a satellite CLI on an older build of the same version.
#
# The package under test boots as a release: when it carries no release
# provenance (a `build:` package), this test gives a copy of it provenance for
# the build its setup-build.json names. The satellite is a second base
# directory on this machine behind its own sshd, so the ssh is real. Its older
# build is a stand-in that answers the same version.
#
# A satellite left on old ACP adapters is also brought to this gateway's pins by
# update-clients, and an ordinary Claude agent placed there then answers a turn
# through the updated adapter. The adapters come from npm and the Claude CLI is
# the machine's own; only the model is scripted.

defmodule Tightbeam.E2E.SatelliteCliBuildTest do
  use Tightbeam.E2E.Case, area: "satellite-cli", legs: :none

  alias Tightbeam.ClientE2E.{LegGateway, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Harnesses, Sandbox, Satellite}
  alias Tightbeam.Harness

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "the satellite's older CLI build and its codex CLI"

  @user "e2e"

  # Published versions older than any this gateway pins.
  @old_adapters %{
    Harness.Claude.install_package() => "0.87.0",
    Harness.Codex.install_package() => "2.12.1"
  }
  @reply "The updated satellite answered."
  @turn_wait_ms 300_000

  test "update-clients from the gateway's CLI copy replaces an older build of the same version",
       context do
    dir = test_dir!()
    {package, tag} = released_package!(E2E.config().package, dir)
    version = String.trim_leading(tag, "v") |> String.split("+") |> hd()

    # Assimilating for codex needs a codex CLI on the satellite; none runs here.
    stub = Path.join([dir, "stubs", "codex"])
    File.mkdir_p!(Path.dirname(stub))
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

  @tag stands_in: "the language model and Anthropic's API-key check: e2e/fake_model"
  test "update-clients brings old satellite adapters to the pins, and Claude answers there",
       context do
    dir = test_dir!()
    package = E2E.config().package.dir
    satellite = Satellite.start!(Path.dirname(System.find_executable("claude")))
    # The satellite's npm installs share the run's download cache.
    npm_cache = Path.join(E2E.config().run_root, "npm-cache")
    File.write!(Path.join(satellite.dir, "home/.npmrc"), "cache=#{npm_cache}\n")

    {wrap, provider_urls} = fake_model!(dir)
    sandbox = boot!(context, dir, package, satellite, wrap: wrap, env: [provider_urls])
    path = satellite.bin <> ":" <> System.get_env("PATH")
    cli = fn args -> run(Path.join(package, "bin/tightbeam"), sandbox, path, args) end
    as_user = ["--as-user", @user]
    cli!(cli, ["add-user", @user, "--admin"])

    assimilate = ["assimilate", "satellite", "--name", "satellite", "--base-dir", satellite.base]
    cli!(cli, assimilate ++ ["--harness", "claude"] ++ as_user)

    # The adapters an older gateway would have left there.
    old_adapters!(satellite)
    assert Map.take(installed(satellite), Map.keys(@old_adapters)) == @old_adapters

    pins =
      for module <- Harness.all(), Harness.npm_adapter?(module), into: %{} do
        {module.install_package(), module.adapter_version()}
      end

    {out, code} = cli.(["update-clients" | as_user])
    IO.puts("\n--- update-clients over old adapters (exit #{code}) ---\n#{out}")
    assert code == 0
    assert [line] = Regex.run(~r/^\[update-clients\] satellite: adapters updated \(.*\)$/m, out)

    for {adapter, old} <- @old_adapters,
        do: assert(line =~ "#{adapter} #{old} -> #{pins[adapter]}")

    assert installed(satellite) == pins

    # An ordinary Claude agent, signed in and placed on the satellite.
    onboard = ["onboard", "anthropic", "--api-key"]
    Satellite.cli!(satellite, @user, onboard, "sk-ant-e2e-placeholder", [provider_urls])
    quiet = "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
    cli!(cli, ["host-env-set", "--host", "satellite", "--harness", "claude", quiet] ++ as_user)
    allow_satellite!(sandbox, cli)
    agent = spawn_claude!(cli)
    cli!(cli, ["wake", "--session", agent, "--prompt", "Say SATELLITE-CHECK"] ++ as_user)
    answered!(sandbox, agent)

    # What answered is the adapter update-clients installed, run on the satellite:
    # a launch that finds another version there would have installed its own.
    assert installed(satellite) == pins

    refute File.read!(sandbox.gateway.log_path) =~
             ~r/installing ACP adapters into .* on satellite/

    {processes, 0} = System.cmd("ps", ["-A", "-ww", "-o", "command="])
    assert processes =~ Path.join(satellite.base, "adapters/node_modules")
  end

  defp test_dir! do
    dir =
      Path.join([E2E.config().run_root, "tests", "t#{System.unique_integer([:positive])}"])

    for sub <- ~w(home tmp base), do: File.mkdir_p!(Path.join(dir, sub))
    File.chmod!(dir, 0o700)
    dir
  end

  # The scripted model server beside the gateway, on the machine's own network,
  # which the satellite's sshd and npm need. Returns the gateway's argv prefix
  # and the setting that names the server as Anthropic.
  defp fake_model!(dir) do
    port = free_port()
    script = Path.join(dir, "model-script.json")

    File.write!(
      script,
      JSON.encode!(%{
        "models" => [claude_model()],
        "rules" => [
          %{
            "id" => "satellite",
            "when" => %{"text" => "SATELLITE-CHECK"},
            "reply" => %{"text" => @reply}
          }
        ],
        "default" => %{"text" => "OK"}
      })
    )

    wrap =
      ["bash", Path.expand("sandbox/with-fake.sh", __DIR__), "--dir", dir] ++
        ["--fake-port", Integer.to_string(port), "--fake-script", script] ++
        ["--fake-log", Path.join(dir, "model-requests.jsonl"), "--"]

    {wrap, {"TIGHTBEAM_TEST_PROVIDER_BASE_URLS", "anthropic=http://127.0.0.1:#{port}"}}
  end

  defp claude_model, do: Enum.find(Harnesses.resolve(), &(&1.name == "claude")).model

  defp old_adapters!(satellite) do
    packages = Enum.map_join(@old_adapters, " ", fn {name, version} -> "#{name}@#{version}" end)
    install = "npm install --prefix '#{satellite.base}/adapters' --save-exact #{packages}"

    {out, code} =
      System.cmd(Path.join(satellite.bin, "ssh"), ["satellite", install], stderr_to_stdout: true)

    assert code == 0, "installing the old adapters failed (exit #{code}): #{out}"
  end

  # The satellite's adapter packages and versions, read from its disk.
  defp installed(satellite) do
    for module <- Harness.all(),
        package = module.install_package(),
        manifest =
          Path.join([satellite.base, "adapters/node_modules", package, "package.json"]),
        File.exists?(manifest),
        into: %{},
        do: {package, JSON.decode!(File.read!(manifest))["version"]}
  end

  defp allow_satellite!(sandbox, cli) do
    manifest =
      [sandbox.base, "identity/archetypes/default.toml"]
      |> Path.join()
      |> File.read!()
      |> String.replace(~r/^where.*\n/m, "")

    file = Path.join(sandbox.dir, "default.toml")
    File.write!(file, ~s(where = ["#{E2E.machine()}", "satellite"]\n) <> manifest)
    cli!(cli, ["identity", "edit", "default", "--manifest", "--file", file, "--as-user", @user])
  end

  defp spawn_claude!(cli) do
    out =
      cli!(
        cli,
        ["spawn", "--display", "Satellite check", "--name", "check:satellite"] ++
          ["--harness", "claude", "--model", claude_model(), "--host", "satellite"] ++
          ["--as-user", @user]
      )

    JSON.decode!(out)["sessionKey"] || flunk("spawn returned no session: #{out}")
  end

  defp answered!(sandbox, agent, deadline \\ System.monotonic_time(:millisecond) + @turn_wait_ms) do
    messages = Substrate.messages(sandbox.base, agent)
    turns = Substrate.turns_for_session(sandbox.base, agent)

    cond do
      Enum.any?(messages, &(&1["role"] == "assistant" and to_string(&1["content"]) =~ @reply)) ->
        :ok

      Enum.any?(turns, &(&1["status"] == "failed")) or
          System.monotonic_time(:millisecond) > deadline ->
        flunk("""
        the Claude agent on the satellite did not answer
        turns: #{inspect(Enum.map(turns, &Map.take(&1, ["seq", "status"])))}
        messages: #{inspect(Enum.map(messages, &Map.take(&1, ["role", "content"])))}
        """)

      true ->
        Process.sleep(1_000)
        answered!(sandbox, agent, deadline)
    end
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
        System.cmd(
          "elixir",
          [Path.join(repo, "packaging/payload-manifest.exs"), "generate", copy],
          stderr_to_stdout: true
        )

      assert code == 0, "renewing the payload manifest failed: #{out}"
      {copy, tag}
    end
  end

  defp boot!(context, dir, package, satellite, opts \\ []) do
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
      logs: [Path.join(dir, "model-requests.jsonl"), Path.join(dir, "fake_model.out")]
    }

    # Registered so the recorder keeps the gateway log and state.db on failure.
    :ets.insert(:tightbeam_e2e_sandboxes, {key, sandbox})
    on_exit({:sandbox, key}, fn -> Sandbox.stop(key) end)

    env =
      [
        {"HOME", sandbox.home},
        {"TMPDIR", sandbox.tmp},
        {"PATH", satellite.bin <> ":" <> System.get_env("PATH")},
        {"npm_config_cache", Path.join(E2E.config().run_root, "npm-cache")},
        {"TIGHTBEAM_LOCAL_HOST_NAME", E2E.machine()},
        {"TIGHTBEAM_ADVERTISED_URL", "http://127.0.0.1:#{sandbox.port}"}
      ] ++ Keyword.get(opts, :env, [])

    case LegGateway.boot(sandbox.base, sandbox.port,
           package_dir: package,
           repo_root: dir,
           env: env,
           wrap: Keyword.get(opts, :wrap, []),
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
