# The pi-launch area: a Pi agent starts and answers a turn when the gateway's
# base directory sits under a package.json that says "type": "module".
#
# The gateway writes Pi's launcher into the base directory and Node runs it.
# Node reads the nearest package.json above a script to decide how to load it,
# so an enclosing package (a checkout of a JavaScript project, for example)
# can change how the launcher loads. This test puts the packaged gateway's base
# under such a package.json and drives one turn through a real Pi agent.
#
# The language model is the e2e fake model (e2e/fake_model) on Tightbeam's
# local-model provider, so no credential or harness leg is needed. The pi CLI
# is the package the Harklight compatibility harness pins.

defmodule Tightbeam.E2E.PiLaunchTest do
  use Tightbeam.E2E.Case, area: "pi-launch", legs: :none

  alias Tightbeam.ClientE2E.{LegGateway, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @moduletag stands_in: "language model: e2e/fake_model on Tightbeam's local-model provider"
  @moduletag timeout: 30 * 60_000

  @user "e2e"
  @model "e2e-echo"
  @reply "Pi launched and answered."
  @turn_wait_ms 600_000

  test "a pi agent answers a turn from a base under a type:module package.json", context do
    answers_a_turn!(context, [])
  end

  # A Pi session runs beside Pi's readiness process, and both use Pi's one
  # sign-in home. Sign-in renewal takes a lock on the homes it writes in, for
  # as long as a harness runs there, so it must not take one on Pi's.
  test "a pi agent answers a turn with sign-in renewal on", context do
    answers_a_turn!(context, [{"TIGHTBEAM_SIGN_IN_RENEWAL", "true"}])
  end

  defp answers_a_turn!(context, env) do
    {sandbox, cli} = boot_pi_gateway(context, env)

    session = spawn_pi!(cli)

    {out, code} =
      cli.([
        "wake",
        "--session",
        session,
        "--prompt",
        "Say PI-LAUNCH-CHECK",
        "--as-user",
        @user
      ])

    assert code == 0, "wake failed (exit #{code}): #{out}"

    case await_reply(sandbox.base, session) do
      :ok ->
        :ok

      {:timeout, messages} ->
        flunk("""
        the Pi agent did not answer (turn failed, or no answer within #{div(@turn_wait_ms, 1000)}s)
        turns: #{inspect(Substrate.turns_for_session(sandbox.base, session) |> Enum.map(&Map.take(&1, ["seq", "status"])))}
        messages: #{inspect(Enum.map(messages, &Map.take(&1, ["role", "content"])))}
        launches: #{inspect(launches(sandbox.base))}
        """)
    end
  end

  # Boots the packaged gateway with a real Pi CLI and the e2e fake model
  # onboarded as Pi's local-model provider. Returns the sandbox and a CLI runner.
  defp boot_pi_gateway(context, extra_env) do
    config = E2E.config()
    repo = Path.expand("..", __DIR__)

    dir =
      Path.join([config.run_root, "tests", "t#{System.unique_integer([:positive, :monotonic])}"])

    for sub <- ~w(home tmp base), do: File.mkdir_p!(Path.join(dir, sub))
    File.chmod!(dir, 0o700)
    # The one condition under test: the base directory is inside a package
    # whose package.json makes Node treat extensionless and .js files as ES
    # modules.
    File.write!(Path.join(dir, "package.json"), ~s({"type": "module"}\n))

    key = Sandbox.key(context.module, context.test, nil, nil)
    model_log = Path.join(dir, "model-requests.jsonl")

    sandbox = %{
      key: key,
      slug: Sandbox.slug(context.module, context.test, "pi", "fake"),
      dir: dir,
      home: Path.join(dir, "home"),
      tmp: Path.join(dir, "tmp"),
      base: Path.join(dir, "base"),
      port: free_port(),
      package: config.package.dir,
      gateway: nil,
      scripted: nil,
      credential_holder: nil,
      logs: [model_log]
    }

    # Registered so the recorder keeps the gateway log and state.db on failure.
    :ets.insert(:tightbeam_e2e_sandboxes, {key, sandbox})
    on_exit({:sandbox, key}, fn -> Sandbox.stop(key) end)

    pi_bin = install_pi!(config.run_root, repo)
    model_port = start_fake_model!(repo, dir, model_log)

    bin = Path.join(sandbox.base, "bin")
    File.mkdir_p!(bin)
    File.cp!(Path.join(sandbox.package, "bin/tightbeam"), Path.join(bin, "tightbeam"))
    File.chmod!(Path.join(bin, "tightbeam"), 0o755)

    path = Enum.join([pi_bin, System.get_env("PATH")], ":")

    env =
      [
        {"HOME", sandbox.home},
        {"TMPDIR", sandbox.tmp},
        {"PATH", path},
        {"npm_config_cache", Path.join(config.run_root, "npm-cache")},
        {"TIGHTBEAM_LOCAL_HOST_NAME", E2E.machine()}
      ] ++ extra_env

    gateway =
      case LegGateway.boot(sandbox.base, sandbox.port,
             package_dir: sandbox.package,
             repo_root: dir,
             env: env,
             boot_timeout_ms: 180_000
           ) do
        {:ok, gateway} ->
          gateway

        {:error, reason, gateway} ->
          Sandbox.put_gateway(sandbox, gateway)
          flunk("packaged gateway did not come up: #{inspect(reason)}")
      end

    sandbox = Sandbox.put_gateway(sandbox, gateway)

    cli = fn args -> cli(sandbox, path, args) end

    {out, code} = cli.(["add-user", @user, "--admin"])
    assert code == 0, "add-user failed (exit #{code}): #{out}"

    {out, code} =
      cli.([
        "onboard",
        "local-openai",
        "--name",
        "fake",
        "--endpoint",
        "http://127.0.0.1:#{model_port}/v1",
        "--owner",
        @user,
        "--as-user",
        @user
      ])

    assert code == 0, "onboard local-openai failed (exit #{code}): #{out}"

    {sandbox, cli}
  end

  # Sign-in renewal is part of every harness adapter. Pi signs in with API
  # keys, which do not expire, so its adapter answers that it has nothing to
  # renew, and the gateway records that answer. No real Pi account is used.
  test "pi's adapter reports that its sign-in has nothing to renew", context do
    {sandbox, _cli} = boot_pi_gateway(context, [{"TIGHTBEAM_SIGN_IN_RENEWAL", "true"}])

    expected =
      "sign-in renewal for pi on #{E2E.machine()}: nothing to renew: " <>
        "Pi signs in with API keys"

    assert await_log(sandbox.gateway.log_path, expected),
           "the gateway did not record Pi's answer:\n" <> File.read!(sandbox.gateway.log_path)
  end

  defp await_log(path, text, deadline \\ System.monotonic_time(:millisecond) + 300_000) do
    cond do
      File.read!(path) =~ text ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(1_000)
        await_log(path, text, deadline)
    end
  end

  # The gateway's pi preflight and adapter install can still be settling right
  # after boot; spawn retries while the gateway refuses it.
  defp spawn_pi!(cli) do
    args = [
      "spawn",
      "--display",
      "Pi launch check",
      "--name",
      "check:pi-launch",
      "--harness",
      "pi",
      "--model",
      "fake/#{@model}",
      "--as-user",
      @user
    ]

    Enum.reduce_while(1..48, nil, fn attempt, _ ->
      case cli.(args) do
        {out, 0} ->
          {:halt, out |> json!() |> Map.fetch!("sessionKey")}

        {out, code} ->
          if attempt == 48, do: flunk("spawn --harness pi failed (exit #{code}): #{out}")
          Process.sleep(5_000)
          {:cont, nil}
      end
    end)
  end

  defp await_reply(base, session) do
    deadline = System.monotonic_time(:millisecond) + @turn_wait_ms

    Stream.repeatedly(fn ->
      messages = Substrate.messages(base, session)

      cond do
        Enum.any?(messages, &(&1["role"] == "assistant" and contains?(&1["content"], @reply))) ->
          :ok

        System.monotonic_time(:millisecond) > deadline or
            Enum.any?(Substrate.turns_for_session(base, session), &(&1["status"] == "failed")) ->
          {:timeout, messages}

        true ->
          Process.sleep(2_000)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  # Each Pi process the gateway launched, and why a refused one did not start.
  defp launches(base),
    do: Substrate.query(base, "SELECT adapterKey, state, lastError FROM harness_processes")

  defp contains?(content, text) when is_binary(content), do: String.contains?(content, text)
  defp contains?(_, _), do: false

  defp cli(sandbox, path, args) do
    System.cmd(Path.join(sandbox.package, "bin/tightbeam"), args,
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

  defp json!(out) do
    out
    |> String.split("\n")
    |> Enum.drop_while(&(not String.starts_with?(&1, "{")))
    |> Enum.join("\n")
    |> JSON.decode!()
  end

  # The pi CLI, installed once per run from the compatibility harness's pin
  # and run once so its first start is warm.
  defp install_pi!(run_root, repo) do
    dir = Path.join(run_root, "pi-launch-cli")
    pi = Path.join(dir, "node_modules/.bin/pi")

    :global.trans({__MODULE__, :install_pi}, fn ->
      unless File.exists?(pi) do
        [_, package] =
          Regex.run(
            ~r/^PI_PACKAGE = "([^"]+)"/m,
            File.read!(Path.join(repo, "compat/harklight/harness.py"))
          )

        home = Path.join(dir, "home")
        File.mkdir_p!(home)

        {out, code} =
          System.cmd("npm", ["install", "--prefix", dir, package],
            env: [{"HOME", home}],
            stderr_to_stdout: true
          )

        if code != 0,
          do:
            raise("could not install #{package} (exit #{code}): #{String.slice(out, -800, 800)}")

        {out, code} = System.cmd(pi, ["--version"], env: [{"HOME", home}], stderr_to_stdout: true)
        if code != 0, do: raise("the installed pi CLI did not run (exit #{code}): #{out}")
      end
    end)

    Path.dirname(pi)
  end

  defp start_fake_model!(repo, dir, log) do
    port = free_port()
    script = Path.join(dir, "model-script.json")

    File.write!(
      script,
      JSON.encode!(%{
        "models" => [@model],
        "rules" => [
          %{
            "id" => "pi-launch",
            "when" => %{"text" => "PI-LAUNCH-CHECK"},
            "reply" => %{"text" => @reply}
          }
        ],
        "default" => %{"text" => "OK"}
      })
    )

    model =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [
          "-I",
          Path.join(repo, "e2e/fake_model/fake_model.py"),
          "--port",
          Integer.to_string(port),
          "--script",
          script,
          "--log",
          log
        ]
      ])

    {:os_pid, os_pid} = Port.info(model, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(os_pid)], stderr_to_stdout: true) end)
    await_listening!(port, 30_000)
    port
  end

  defp await_listening!(port, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      case :gen_tcp.connect(~c"127.0.0.1", port, [], 500) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          :ok

        _ ->
          if System.monotonic_time(:millisecond) > deadline,
            do: raise("the fake model did not listen on #{port}")

          Process.sleep(200)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
