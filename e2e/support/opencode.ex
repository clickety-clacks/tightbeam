defmodule Tightbeam.E2E.OpenCode do
  @moduledoc """
  A packaged gateway for OpenCode's tests, on this machine's own network, with a
  scripted model server beside it.

  OpenCode is a program the user installs, so these tests install the release the
  adapter names from npm, once per run, and choose for each gateway whether it is
  on `PATH`. The model server is onboarded as the local provider `fake`, and
  answers for Anthropic and OpenAI when a test asks for that.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, on_exit: 2]

  alias Tightbeam.ClientE2E.{LegGateway, SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{ArchetypeSandbox, Sandbox}

  @models %{
    "openai" => ["e2e-echo", "e2e-second"],
    "anthropic" => ["claude-haiku-5-5", "claude-sonnet-5-5"]
  }
  @wait_ms 180_000

  @doc """
  Boots the gateway and returns the test's sandbox with `:client`, `:user`,
  `:model_port` and `:path` added.

    * `:env` - gateway environment variables to add.
    * `:path` - its `PATH`. OpenCode and then this run's own by default.
    * `:providers` - vendors the model server also answers for.
    * `:advertise` - whether satellites are told the gateway's address.
    * `:local` - whether to onboard the model server as `fake`. True by default.
  """
  def boot!(context, opts \\ []) do
    config = E2E.config()

    dir =
      Path.join([config.run_root, "tests", "t#{System.unique_integer([:positive, :monotonic])}"])

    for sub <- ~w(home tmp base/bin), do: File.mkdir_p!(Path.join(dir, sub))
    File.chmod!(dir, 0o700)
    key = Sandbox.key(context.module, context.test, context[:harness], context[:source])
    log = Path.join(dir, "model-requests.jsonl")

    sandbox = %{
      key: key,
      slug:
        Sandbox.slug(
          context.module,
          context.test,
          context[:harness] || "opencode",
          context[:source] || "fake"
        ),
      dir: dir,
      home: Path.join(dir, "home"),
      tmp: Path.join(dir, "tmp"),
      base: Path.join(dir, "base"),
      port: free_port(),
      device_id: "e2e-#{System.unique_integer([:positive])}",
      package: config.package.dir,
      gateway: nil,
      scripted: nil,
      credential_holder: nil,
      logs: [log]
    }

    # Registered so the recorder keeps the gateway log and state.db on failure.
    :ets.insert(:tightbeam_e2e_sandboxes, {key, sandbox})
    on_exit({:sandbox, key}, fn -> Sandbox.stop(key) end)

    File.cp!(Path.join(sandbox.package, "bin/tightbeam"), Path.join(dir, "base/bin/tightbeam"))
    File.chmod!(Path.join(dir, "base/bin/tightbeam"), 0o755)
    model_port = start_model!(dir, log)

    path =
      Keyword.get_lazy(opts, :path, fn -> Enum.join([install!(), System.get_env("PATH")], ":") end)

    vendor_urls = vendor_urls(opts[:providers] || [], model_port)

    env =
      [
        {"HOME", sandbox.home},
        {"TMPDIR", sandbox.tmp},
        {"PATH", path},
        {"npm_config_cache", Path.join(config.run_root, "npm-cache")},
        {"TIGHTBEAM_LOCAL_HOST_NAME", E2E.machine()}
      ] ++
        if(opts[:advertise],
          do: [{"TIGHTBEAM_ADVERTISED_URL", "http://127.0.0.1:#{sandbox.port}"}],
          else: []
        ) ++ vendor_urls ++ Keyword.get(opts, :env, [])

    boot_opts = [
      package_dir: sandbox.package,
      repo_root: dir,
      env: env,
      boot_timeout_ms: 180_000
    ]

    gateway =
      case LegGateway.boot(sandbox.base, sandbox.port, boot_opts) do
        {:ok, gateway} ->
          gateway

        {:error, reason, gateway} ->
          Sandbox.put_gateway(sandbox, gateway)
          flunk("packaged gateway did not come up: #{inspect(reason)}")
      end

    sandbox = Sandbox.put_gateway(sandbox, gateway)
    {:ok, %{token: token, user_id: user}} = Sandbox.pair(sandbox)
    {:ok, client} = connect(sandbox, token)

    gw =
      Map.merge(sandbox, %{
        client: client,
        user: user,
        model_port: model_port,
        path: path,
        vendor_urls: vendor_urls
      })

    if Keyword.get(opts, :local, true), do: onboard_local!(gw)
    gw
  end

  defp vendor_urls([], _port), do: []

  defp vendor_urls(providers, port) do
    urls = Enum.map_join(providers, ",", &"#{&1}=http://127.0.0.1:#{port}")
    [{"TIGHTBEAM_TEST_PROVIDER_BASE_URLS", urls}]
  end

  defp connect(sandbox, token),
    do: SimClient.connect("127.0.0.1", sandbox.port, token, device_id: sandbox.device_id)

  @doc """
  Restarts the gateway, with `env` added, and reconnects the client.
  `while_stopped` runs in between.
  """
  def restart!(gw, env \\ [], while_stopped \\ fn -> :ok end) do
    SimClient.disconnect(gw.client)
    assert {:ok, gw} = Sandbox.restart(gw, while_stopped, env)
    {:ok, client} = connect(gw, gw.client.token)
    %{gw | client: client}
  end

  @doc "Signs the model server in as the local provider `fake`."
  def onboard_local!(gw) do
    endpoint = "http://127.0.0.1:#{gw.model_port}/v1"
    cli!(gw, ["onboard", "local-openai", "--name", "fake", "--endpoint", endpoint])
  end

  @doc "Signs a provider in with an API key, which the CLI reads from stdin."
  def onboard_key!(gw, provider, key, args \\ ["--api-key"]) do
    {out, code} =
      System.cmd(
        "sh",
        ["-c", "printf %s \"$E2E_KEY\" | { unset E2E_KEY; exec \"$@\"; }", "sh"] ++
          [Path.join(gw.package, "bin/tightbeam"), "onboard", provider | args] ++
          ["--as-user", gw.user],
        env: [{"E2E_KEY", key} | cli_env(gw)],
        cd: gw.dir,
        stderr_to_stdout: true
      )

    assert code == 0, "onboard #{provider} failed (exit #{code}): #{out}"
  end

  @doc "Runs the packaged CLI as the user."
  def cli(gw, args) do
    System.cmd(Path.join(gw.package, "bin/tightbeam"), args ++ ["--as-user", gw.user],
      env: cli_env(gw),
      cd: gw.dir,
      stderr_to_stdout: true
    )
  end

  def cli!(gw, args) do
    {out, code} = cli(gw, args)
    assert code == 0, "#{Enum.join(args, " ")} failed (exit #{code}): #{out}"
    out
  end

  defp cli_env(gw) do
    [
      {"HOME", gw.home},
      {"TMPDIR", gw.tmp},
      {"PATH", gw.path},
      {"TIGHTBEAM_BASE_DIR", gw.base}
    ] ++ gw.vendor_urls
  end

  @doc "The JSON object in the CLI's output."
  def json!(out) do
    out
    |> String.split("\n")
    |> Enum.drop_while(&(not String.starts_with?(&1, "{")))
    |> Enum.join("\n")
    |> JSON.decode!()
  end

  @doc """
  Spawns an agent and returns its session key. The gateway reads each harness's
  model list after it starts, and refuses a spawn until it has one.
  """
  def spawn!(gw, args) do
    unique = System.unique_integer([:positive])

    args =
      ["spawn", "--display", "OpenCode check #{unique}", "--name", "check:opencode-#{unique}"] ++
        args

    assert await(fn -> match?({_, 0}, spawned(gw, args)) end),
           "spawn failed: #{elem(Process.get(:spawned), 0)}\n#{log(gw)}"

    {out, 0} = Process.get(:spawned)
    out |> json!() |> Map.fetch!("sessionKey")
  end

  defp spawned(gw, args), do: gw |> cli(args) |> tap(&Process.put(:spawned, &1))

  @doc "Spawns an agent on OpenCode with a model of the local provider."
  def spawn_opencode!(gw, args \\ []),
    do: spawn!(gw, ["--harness", "opencode", "--model", "fake/e2e-echo" | args])

  @doc "Adds an archetype with this `[sandbox]` table. Needs `ArchetypeSandbox.flag/0`."
  def archetype!(gw, name, table, hosts \\ []) do
    file = Path.join(gw.tmp, "#{name}.toml")
    File.write!(file, ArchetypeSandbox.manifest(name, table, hosts))
    cli!(gw, ["identity", "edit", name, "--manifest", "--file", file])
  end

  @doc "Sends the agent a message."
  def wake!(gw, session, text), do: cli!(gw, ["wake", "--session", session, "--prompt", text])

  @doc "Sends the agent a message and returns its turn once that has ended."
  def turn!(gw, session, text) do
    before = turns(gw, session)
    wake!(gw, session, text)

    assert await(fn -> ended(gw, session, before) != nil end),
           "no turn ended on #{session}: #{inspect(turns(gw, session))}\n#{log(gw)}"

    ended(gw, session, before)
  end

  defp ended(gw, session, before) do
    now = Enum.drop(turns(gw, session), length(before))

    if now != [] and Enum.all?(now, &(&1["status"] in ~w(delivered failed canceled))),
      do: List.last(now)
  end

  @doc "Sends the agent a message, requires its turn to succeed and returns the answers it added."
  def answer!(gw, session, text) do
    before = answers(gw, session)
    turn = turn!(gw, session, text)
    assert turn["status"] == "delivered", "#{text}: #{inspect(turn)}\n#{log(gw)}"
    Enum.drop(answers(gw, session), length(before))
  end

  def turns(gw, session) do
    query(
      gw,
      "SELECT seq, status, harness, error, startedAt, endedAt FROM turns " <>
        "WHERE sessionKey='#{session}' ORDER BY seq"
    )
  end

  @doc "What the agent has said, in order."
  def answers(gw, session) do
    for %{"role" => "assistant", "content" => content} <- Substrate.messages(gw.base, session),
        do: to_string(content)
  end

  @doc "The OpenCode conversations Tightbeam has loaded for this agent."
  def conversations(gw, session) do
    gw
    |> query(
      "SELECT DISTINCT harnessSessionId FROM harness_pointers WHERE sessionKey='#{session}'"
    )
    |> Enum.map(& &1["harnessSessionId"])
  end

  @doc "The harness processes the gateway has running, by key."
  def running(gw) do
    gw
    |> query(
      "SELECT adapterKey FROM harness_processes WHERE state='running' AND resolvedAt IS NULL"
    )
    |> Enum.map(& &1["adapterKey"])
  end

  def workdir(gw, session),
    do: Tightbeam.Placement.host_workdir_path(%{base_dir: gw.base}, session)

  def query(gw, sql), do: Substrate.query(gw.base, sql)

  def log(gw), do: gw.gateway.log_path |> File.read!() |> String.slice(-1_500, 1_500)

  @doc "Puts these rules before the ones the model server has."
  def rules!(gw, rules) do
    file = Path.join(gw.dir, "model-script.json")
    script = file |> File.read!() |> JSON.decode!() |> Map.update!("rules", &(rules ++ &1))
    write_script!(file, script)
  end

  @doc "What the model server does with a request no rule matches."
  def default!(gw, reply) do
    file = Path.join(gw.dir, "model-script.json")
    write_script!(file, file |> File.read!() |> JSON.decode!() |> Map.put("default", reply))
  end

  @doc "Has the model server note which requests contain each named text."
  def probe!(gw, probes) do
    file = Path.join(gw.dir, "model-script.json")
    write_script!(file, file |> File.read!() |> JSON.decode!() |> Map.put("probes", probes))
  end

  # The server reads the file on every request.
  defp write_script!(file, script) do
    File.write!(file <> ".new", JSON.encode!(script))
    File.rename!(file <> ".new", file)
  end

  @doc "The model requests that matched this rule."
  def requests(gw, rule) do
    gw.logs
    |> hd()
    |> File.stream!()
    |> Enum.map(&JSON.decode!/1)
    |> Enum.filter(&(&1["rule"] == rule))
  end

  @doc "Whether `check` becomes true in time."
  def await(check, timeout_ms \\ @wait_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      cond do
        check.() -> true
        System.monotonic_time(:millisecond) > deadline -> false
        true -> Process.sleep(500) && nil
      end
    end)
    |> Enum.find(&is_boolean/1)
  end

  @doc "Installs OpenCode once per run and returns the folder its program is in."
  def install! do
    run_root = System.get_env("TB_E2E_RUN_ROOT") || E2E.config().run_root
    package = Tightbeam.Harness.OpenCode.install_package()
    version = Tightbeam.Harness.OpenCode.adapter_version()
    dir = Path.join(run_root, "opencode-cli")
    program = Path.join(dir, "node_modules/.bin/opencode")
    ready = Path.join(dir, "ready")

    :global.trans({{__MODULE__, :install}, self()}, fn ->
      unless File.exists?(ready) do
        home = Path.join(dir, "home")
        File.mkdir_p!(home)
        opts = [env: [{"HOME", home}], stderr_to_stdout: true]

        # Its install script is run here, because npm can be set not to run any.
        for {command, args} <- [
              {"npm", ["install", "--ignore-scripts", "--prefix", dir, "#{package}@#{version}"]},
              {"node", [Path.join(dir, "node_modules/#{package}/postinstall.mjs")]}
            ] do
          {out, code} = System.cmd(command, args, opts)
          assert code == 0, "could not install #{package}@#{version}: #{out}"
        end

        {out, code} = System.cmd(program, ["--version"], opts)
        assert {String.trim(out), code} == {version, 0}, "OpenCode did not run: #{out}"
        # It is large, and a gateway starting while it is written out can time out.
        System.cmd("sync", [])
        File.write!(ready, "")
      end
    end)

    Path.dirname(program)
  end

  defp start_model!(dir, log) do
    port = free_port()
    script = Path.join(dir, "model-script.json")

    write_script!(script, %{
      "models" => @models,
      "rules" => [],
      "default" => %{"text" => "OK"}
    })

    server = Path.expand("../fake_model/fake_model.py", __DIR__)

    model =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-I", server, "--port", "#{port}", "--script", script, "--log", log]
      ])

    {:os_pid, os_pid} = Port.info(model, :os_pid)
    on_exit(fn -> System.cmd("kill", ["#{os_pid}"], stderr_to_stdout: true) end)

    listening? = fn ->
      case :gen_tcp.connect(~c"127.0.0.1", port, [], 500) do
        {:ok, socket} -> :gen_tcp.close(socket) == :ok
        _ -> false
      end
    end

    assert await(listening?, 30_000), "the scripted model server did not listen"
    port
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
