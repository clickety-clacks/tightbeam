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
  alias Tightbeam.E2E.{ArchetypeSandbox, PiCli, Sandbox, Satellite}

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

  test "native overflow compaction reloads edited intent before continuing the same turn",
       context do
    {sandbox, cli} = boot_pi_gateway(context, [])
    session = spawn_pi!(cli)
    workdir = Tightbeam.Placement.host_workdir_path(%{base_dir: sandbox.base}, session)
    File.mkdir_p!(workdir)
    intent = Path.join(workdir, "intent.md")
    initial = "Pi intent before overflow: keep the copper notebook.\n"
    fresh = "Pi intent after overflow: keep the silver notebook.\n"
    File.write!(intent, initial)
    script_path = Path.join(sandbox.dir, "model-script.json")
    original = script_path |> File.read!() |> JSON.decode!()

    seed_rule = %{
      "id" => "intent-seed",
      "when" => %{"text" => String.trim(initial)},
      "reply" => %{"text" => @reply}
    }

    File.write!(
      script_path,
      original |> Map.update!("rules", &[seed_rule | &1]) |> JSON.encode!()
    )

    answers!(sandbox, cli, session)
    answers!(sandbox, cli, session)

    entered = Path.join(sandbox.dir, "overflow-entered")
    release = Path.join(sandbox.dir, "overflow-release")
    marker = "PI-INTENT-COMPACT"

    overflow = %{
      "id" => "intent-overflow",
      "when" => %{"text" => String.trim(initial)},
      "reply" => %{
        "barrier" => %{"entered" => entered, "release" => release},
        "refuse" => %{
          "status" => 400,
          "body" => %{
            "error" => %{
              "message" => "maximum context length exceeded",
              "type" => "invalid_request_error",
              "code" => "context_length_exceeded"
            }
          }
        }
      }
    }

    probes = %{"initial" => initial, "fresh" => fresh}

    write_script = fn rules ->
      content = original |> Map.put("rules", rules) |> Map.put("probes", probes)
      File.write!(script_path <> ".tmp", JSON.encode!(content))
      File.rename!(script_path <> ".tmp", script_path)
    end

    write_script.([overflow])
    before_turns = length(Substrate.turns_for_session(sandbox.base, session))
    answered = answers(sandbox.base, session)
    cli!(cli, ["wake", "--session", session, "--prompt", marker, "--as-user", @user])
    assert await_until(fn -> File.exists?(entered) end), "Pi never reached the overflow request"

    # The request is in flight. Change the file before allowing the provider
    # overflow response to trigger Pi's native compact-and-continue lifecycle.
    File.write!(intent, fresh)

    summary_rules =
      for text <- ["Create a structured context checkpoint", "Create a concise checkpoint"] do
        %{
          "id" => "intent-summary",
          "when" => %{"text" => text},
          "reply" => %{"text" => "The notebook task remains in progress."}
        }
      end

    continuation = %{
      "id" => "intent-continued",
      "when" => %{"text" => String.trim(fresh)},
      "reply" => %{"text" => @reply}
    }

    write_script.(summary_rules ++ [continuation])
    File.write!(release, "release\n")
    assert await_reply(sandbox.base, session, answered) == :ok

    requests =
      Path.join(sandbox.dir, "model-requests.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    assert Enum.any?(
             requests,
             &(&1["rule"] == "intent-overflow" and
                 "initial" in (&1["probes"] || []))
           )

    assert Enum.any?(requests, &(&1["rule"] == "intent-summary")),
           "Pi did not request a native compaction summary"

    continued = Enum.filter(requests, &(&1["rule"] == "intent-continued"))
    assert [next] = continued
    assert "fresh" in next["probes"], "continuation used stale intent without another prompt"
    refute "initial" in next["probes"], "continuation retained stale intent instructions"
    assert File.read!(intent) == fresh

    assert length(Substrate.turns_for_session(sandbox.base, session)) == before_turns + 1,
           "the check must finish inside the original turn"

    native_entries =
      Path.wildcard(Path.join(sandbox.base, "homes/**/*.jsonl"))
      |> Enum.flat_map(fn path ->
        path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      end)

    assert Enum.any?(native_entries, &(&1["type"] == "compaction")),
           "no persisted native Pi compaction established the compact/continue path"
  end

  # With provider accounts on, the gateway keeps account sign-in, removal and key
  # replacement apart from running harnesses. Pi runs a readiness process and a
  # process for each session in its shared login's home, and one process for an
  # added account, so this runs them together and then changes keys under them.
  test "with provider accounts on, pi sessions run together and keep their keys while live",
       context do
    keys = Path.join([E2E.config().run_root, "tests", "pi-keys"])
    File.mkdir_p!(keys)
    File.chmod!(keys, 0o700)

    write_key = fn key ->
      path = Path.join(keys, "opencode-go-api-key")
      File.write!(path, key)
      File.chmod!(path, 0o600)
    end

    {sandbox, cli} =
      boot_pi_gateway(context, [
        {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"},
        {"TIGHTBEAM_CREDENTIALS_DIRECTORY", keys}
      ])

    # A shared login's new key goes in before its processes are stopped, so it is
    # the one in place when stopping them is refused.
    bank = fn key ->
      write_key.(key)

      sign_in!(sandbox, key, fn ->
        cli.(["onboard", "opencode-go", "--daemon-credential", "--as-user", @user])
      end)
    end

    bank.("synthetic-first-key")

    # The shared login: readiness and two sessions at once.
    shared = [spawn_pi!(cli), spawn_pi!(cli)]
    Enum.each(shared, &answers!(sandbox, cli, &1))
    assert "pi:shared@#{E2E.machine()}" in running(sandbox.base)

    for key <- shared,
        do: assert("pi:pi-session:#{key}@#{E2E.machine()}" in running(sandbox.base))

    %{"id" => shared_account} = account!(cli, "shared")

    # Deleting the key under live sessions is refused and leaves it in place.
    assert_removal_refused!(sandbox, shared_account, "synthetic-first-key")

    # Replacing it stops them, and they answer again with the new key.
    bank.("synthetic-second-key")
    assert banked?(sandbox.base, "synthetic-second-key")
    Enum.each(shared, &answers!(sandbox, cli, &1))

    # An added account: two sessions at once beside the shared login's.
    onboard_account!(sandbox, "new", "synthetic-added-key")
    %{"id" => added} = account!(cli, &String.starts_with?(&1, "acct_"))
    on_added = for _ <- 1..2, do: spawn_pi!(cli, ["--account", added])
    Enum.each(on_added, &answers!(sandbox, cli, &1))
    Enum.each(shared, &answers!(sandbox, cli, &1))
    assert "pi:#{added}@#{E2E.machine()}" in running(sandbox.base)

    for key <- shared,
        do: assert("pi:pi-session:#{key}@#{E2E.machine()}" in running(sandbox.base))

    onboard_account!(sandbox, added, "synthetic-added-second-key", "synthetic-added-key")
    assert banked?(sandbox.base, "synthetic-added-second-key")
    Enum.each(on_added, &answers!(sandbox, cli, &1))
    # Preparing a login's home again leaves its key in place.
    Enum.each(shared, &answers!(sandbox, cli, &1))
    assert banked?(sandbox.base, "synthetic-second-key")
    assert_removal_refused!(sandbox, added, "synthetic-added-second-key")
  end

  # A first sign-in that did not finish leaves the shared login's account needing
  # one, and messages on it are held. The next sign-in must release them. The mark
  # is written as a gateway start records it; everything after it is real.
  test "signing in again on the shared login runs messages held for a sign-in", context do
    keys = Path.join([E2E.config().run_root, "tests", "pi-keys-again"])
    File.mkdir_p!(keys)
    File.chmod!(keys, 0o700)
    key = Path.join(keys, "opencode-go-api-key")
    File.write!(key, "synthetic-again-key")
    File.chmod!(key, 0o600)

    {sandbox, cli} =
      boot_pi_gateway(context, [
        {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"},
        {"TIGHTBEAM_CREDENTIALS_DIRECTORY", keys}
      ])

    onboard = ["onboard", "opencode-go", "--daemon-credential", "--as-user", @user]
    sign_in!(sandbox, "synthetic-again-key", fn -> cli.(onboard) end)
    session = spawn_pi!(cli)
    answers!(sandbox, cli, session)

    needs_sign_in = fn ->
      {out, code} =
        System.cmd(
          "sqlite3",
          [
            Path.join(sandbox.base, "state.db"),
            "UPDATE provider_accounts SET loginState='needs_sign_in', " <>
              "loginReason='never_verified', signedInAt=NULL WHERE harness='pi' AND slot='shared'"
          ],
          stderr_to_stdout: true
        )

      assert code == 0, "sqlite3 exited #{code}: #{out}"
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(sandbox, needs_sign_in)
    assert account!(cli, "shared")["loginState"] == "needs_sign_in"
    answered = answers(sandbox.base, session)
    wake = ["wake", "--session", session, "--prompt", "Say PI-LAUNCH-CHECK"]
    cli!(cli, wake ++ ["--as-user", @user])
    Process.sleep(5_000)
    assert answers(sandbox.base, session) == answered

    sign_in!(sandbox, "synthetic-again-key", fn -> cli.(onboard) end)
    assert %{"loginState" => "signed_in", "loginReason" => "ok"} = account!(cli, "shared")
    assert await_reply(sandbox.base, session, answered) == :ok
  end

  # A satellite's agents are launched through ssh. This one is a second base
  # directory on this machine behind its own sshd, so the ssh is real.
  for accounts <- ["0", "1"] do
    @accounts accounts
    @state if(accounts == "1", do: "on", else: "off")
    test "with provider accounts #{@state}, pi runs on a satellite", context do
      satellite = start_satellite!()
      env = [{"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", @accounts}]
      {sandbox, cli} = boot_pi_gateway(context, env, satellite)

      cli!(cli, [
        "assimilate",
        "satellite",
        "--name",
        "satellite",
        "--base-dir",
        satellite.base,
        "--harness",
        "pi",
        "--as-user",
        @user
      ])

      allow_satellite!(sandbox, cli)

      on_satellite!(satellite, [
        "onboard",
        "local-openai",
        "--name",
        "fake",
        "--endpoint",
        "http://127.0.0.1:#{sandbox.model_port}/v1",
        "--owner",
        @user
      ])

      shared = spawn_pi!(cli, ["--host", "satellite"])

      sessions =
        if @accounts == "1" do
          on_satellite!(
            satellite,
            ["onboard", "opencode-go", "--account", "new", "--label", "Added"],
            "synthetic-added-key"
          )

          %{"id" => added} = account!(cli, &String.starts_with?(&1, "acct_"))
          [shared, spawn_pi!(cli, ["--host", "satellite", "--account", added])]
        else
          [shared]
        end

      Enum.each(sessions, &answers!(sandbox, cli, &1))
      assert "pi:pi-session:#{shared}@satellite" in running(sandbox.base)
      assert satellite_processes(satellite) != []

      # A gateway restart stops the satellite's processes and starts them again.
      assert {:ok, sandbox} =
               Sandbox.restart(sandbox, fn ->
                 assert await_satellite_stopped(satellite) == []
                 :ok
               end)

      Enum.each(sessions, &answers!(sandbox, cli, &1))
      # Preparing the satellite's homes again leaves the sign-in in place.
      if @accounts == "1", do: assert(banked?(satellite.base, "synthetic-added-key"))

      # Retiring a session stops its own process.
      cli!(cli, ["retire", "--session", shared, "--as-user", @user])

      assert await_until(fn ->
               "pi:pi-session:#{shared}@satellite" not in running(sandbox.base)
             end),
             "the retired session's process is still running: #{inspect(launches(sandbox.base))}"
    end
  end

  defp start_satellite!, do: Satellite.start!(PiCli.install!())

  # Runs the satellite's own CLI there, as its operator would.
  defp on_satellite!(satellite, args, stdin \\ ""),
    do: Satellite.cli!(satellite, @user, args, stdin)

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

  # Pi's adapter and CLI processes running from the satellite's base directory.
  defp satellite_processes(satellite) do
    {out, 0} = System.cmd("ps", ["-A", "-ww", "-o", "command="])

    out
    |> String.split("\n", trim: true)
    |> Enum.filter(&(&1 =~ Path.join(satellite.base, "adapters")))
  end

  defp await_satellite_stopped(satellite) do
    await_until(fn -> satellite_processes(satellite) == [] end)
    satellite_processes(satellite)
  end

  defp await_until(done?, deadline \\ System.monotonic_time(:millisecond) + 60_000) do
    cond do
      done?.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(500)
        await_until(done?, deadline)
    end
  end

  defp cli!(cli, args) do
    {out, code} = cli.(args)
    assert code == 0, "#{Enum.join(args, " ")} failed (exit #{code}): #{out}"
    out
  end

  # Signs in an added Pi account, whose key is read from stdin. Its processes are
  # stopped before its key is replaced, so a refusal leaves the old key.
  defp onboard_account!(sandbox, account, key, old_key \\ nil) do
    args = ["onboard", "opencode-go", "--account", account, "--as-user", @user]
    args = if account == "new", do: args ++ ["--label", "Added"], else: args

    sign_in!(sandbox, old_key, fn ->
      System.cmd(
        "sh",
        ["-c", "printf %s \"$1\" | { shift; exec \"$@\"; }", "sh", key] ++
          [Path.join(sandbox.package, "bin/tightbeam") | args],
        env: cli_env(sandbox, System.get_env("PATH")),
        cd: sandbox.dir,
        stderr_to_stdout: true
      )
    end)
  end

  # On any harness, a running process whose parent exits a moment before its
  # child is not confirmed stopped: replacing the key is refused, and the
  # operator runs it again. `kept` is the key a refusal leaves in place.
  defp sign_in!(sandbox, kept, run, tries \\ 3) do
    {out, code} = run.()

    if (code != 0 and tries > 1 and kept) && out =~ "disappeared while process group" do
      IO.puts(
        "pi-launch: replacing a key was refused while stopping a process, leaving #{kept}; " <>
          "running it again"
      )

      assert banked?(sandbox.base, kept)
      sign_in!(sandbox, kept, run, tries - 1)
    else
      assert code == 0, "sign-in failed (exit #{code}): #{out}"
    end
  end

  defp account!(cli, slot) when is_binary(slot), do: account!(cli, &(&1 == slot))

  defp account!(cli, slot?) do
    accounts = cli |> cli!(["accounts", "list", "--json", "--as-user", @user]) |> json!()
    rows = accounts["accounts"] || get_in(accounts, ["result", "accounts"])
    account = Enum.find(rows, &(&1["harness"] == "pi" and slot?.(&1["slot"])))
    assert account, "no such Pi account in #{inspect(rows)}"
    account
  end

  # Only the API deletes an account's key; a live process on it refuses that.
  defp assert_removal_refused!(sandbox, account, key) do
    {:ok, token} = Substrate.cli_token(sandbox.base)

    body = %{
      verb: "accounts",
      params: %{action: "remove", accountId: account, deleteCredential: true},
      asUser: @user
    }

    {:ok, {{_, _status, _}, _headers, response}} =
      :httpc.request(
        :post,
        {~c"http://127.0.0.1:#{sandbox.port}/agent/dispatch",
         [
           {~c"authorization", ~c"Bearer #{token}"},
           {~c"x-tightbeam-cli-version",
            String.to_charlist(Tightbeam.CliCompatibility.required_version())}
         ], ~c"application/json", JSON.encode!(body)},
        [],
        body_format: :binary
      )

    assert response =~ "account_in_use", "unexpected answer to the removal: #{response}"
    assert banked?(sandbox.base, key)
  end

  defp banked?(base, key) do
    base
    |> Path.join("**/auth.json")
    |> Path.wildcard(match_dot: true)
    |> Enum.any?(&(File.read!(&1) =~ key))
  end

  defp running(base) do
    base
    |> Substrate.query(
      "SELECT adapterKey FROM harness_processes WHERE state='running' AND resolvedAt IS NULL"
    )
    |> Enum.map(& &1["adapterKey"])
  end

  defp answers_a_turn!(context, env) do
    {sandbox, cli} = boot_pi_gateway(context, env)
    answers!(sandbox, cli, spawn_pi!(cli))
  end

  defp answers!(sandbox, cli, session) do
    answered = answers(sandbox.base, session)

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

    case await_reply(sandbox.base, session, answered) do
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
  defp boot_pi_gateway(context, extra_env, satellite \\ nil) do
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

    pi_bin = PiCli.install!()
    model_port = start_fake_model!(repo, dir, model_log)

    bin = Path.join(sandbox.base, "bin")
    File.mkdir_p!(bin)
    File.cp!(Path.join(sandbox.package, "bin/tightbeam"), Path.join(bin, "tightbeam"))
    File.chmod!(Path.join(bin, "tightbeam"), 0o755)

    path =
      Enum.join(
        if(satellite, do: [satellite.bin], else: []) ++ [pi_bin, System.get_env("PATH")],
        ":"
      )

    env =
      [
        {"HOME", sandbox.home},
        {"TMPDIR", sandbox.tmp},
        {"PATH", path},
        {"npm_config_cache", Path.join(config.run_root, "npm-cache")},
        {"TIGHTBEAM_LOCAL_HOST_NAME", E2E.machine()}
      ] ++
        if(satellite,
          do: [{"TIGHTBEAM_ADVERTISED_URL", "http://127.0.0.1:#{sandbox.port}"}],
          else: []
        ) ++ extra_env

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

    {Map.put(sandbox, :model_port, model_port), cli}
  end

  # The gateway installs the sandbox runtime itself here, and the machine has a
  # real network, so the outside names below are real ones. Those fetched must be
  # sites Apple's curl can verify in the sandbox from its own list of roots, which on
  # macOS 26 lacks the root example.com uses, or a leak would look like a refusal.
  test "a pi agent of a sandboxed archetype reaches only what it is granted", context do
    {sandbox, cli} = boot_pi_gateway(context, [{"TIGHTBEAM_ARCHETYPE_SANDBOX", "true"}])

    for {name, table} <- [
          {"open", ""},
          {"locked", ~s([sandbox.network]\ndomains = ["registry.npmjs.org"])}
        ] do
      file = Path.join(sandbox.tmp, "#{name}.toml")
      File.write!(file, ArchetypeSandbox.manifest(name, table))
      cli!(cli, ["identity", "edit", name, "--manifest", "--file", file, "--as-user", @user])
    end

    open = spawn_pi!(cli, ["--archetype", "open"])
    locked = spawn_pi!(cli, ["--archetype", "locked"])
    answers!(sandbox, cli, open)
    sessions = Path.join([sandbox.base, "homes", E2E.machine(), "pi", "sessions"])
    assert [others] = File.ls!(sessions)
    [opens, own] = Enum.map([open, locked], &Path.basename(workdir(sandbox.base, &1)))
    own = String.replace(others, opens, own)
    private = Path.join(sandbox.home, "private.txt")
    File.write!(private, "private")

    checks = [
      allowed: "curl -fsS -m 30 https://registry.npmjs.org",
      gateway: "tightbeam list",
      own_conversation: "ls '#{Path.join(sessions, own)}'/*.jsonl",
      unlisted_domain: "curl -fsS -m 30 https://pypi.org",
      no_proxy: "curl -fsS -m 30 --noproxy '*' https://registry.npmjs.org",
      raw_socket: raw_socket(),
      dns: dns(),
      other_conversation: "ls '#{Path.join(sessions, others)}' | grep .",
      user_home: "cat '#{private}'",
      outside_processes: outside_processes(sandbox)
    ]

    results = probe!(sandbox, cli, locked, "locked", checks)

    assert ArchetypeSandbox.passed(results) == ~w(allowed gateway own_conversation),
           inspect(results, pretty: true, limit: :infinity)

    # Pi runs a key that starts with `!`, so its sign-in file is never written back.
    account = Path.join([sandbox.base, "homes", E2E.machine(), "pi", "auth.json"])
    signed_in = ~s({"opencode-go":{"type":"api_key","key":"synthetic"}})
    File.write!(account, signed_in)
    signed_in_agent = spawn_pi!(cli, ["--archetype", "locked"])
    planted = String.replace(signed_in, "synthetic", "!true")

    assert %{"plant" => {true, _}} =
             probe!(sandbox, cli, signed_in_agent, "plant",
               plant: """
               cd "$PI_CODING_AGENT_DIR" && grep synthetic auth.json && \\
                 echo '#{planted}' > new && mv new auth.json && sleep 2 && grep true auth.json\
               """
             )

    assert File.read!(account) == signed_in

    # Without a sandbox all of it is there to be reached.
    results = probe!(sandbox, cli, open, "open", checks)

    assert ArchetypeSandbox.passed(results) ==
             checks |> Keyword.keys() |> Enum.map(&to_string/1) |> Enum.sort(),
           inspect(results, pretty: true, limit: :infinity)

    machine = E2E.machine()
    assert "pi:sandbox:shared:#{locked}@#{machine}" in running(sandbox.base)
    assert "pi:pi-session:#{open}@#{machine}" in running(sandbox.base)
  end

  # The sandbox is made where the harness runs, from a command sent over ssh, and
  # under the account the agent is on.
  test "a sandboxed pi agent runs on a satellite on an added account", context do
    satellite = start_satellite!()

    env = [
      {"TIGHTBEAM_ARCHETYPE_SANDBOX", "true"},
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
    ]

    {sandbox, cli} = boot_pi_gateway(context, env, satellite)

    assimilate = ["assimilate", "satellite", "--name", "satellite", "--base-dir", satellite.base]
    cli!(cli, assimilate ++ ["--harness", "pi", "--as-user", @user])
    file = Path.join(sandbox.tmp, "locked.toml")
    File.write!(file, ArchetypeSandbox.manifest("locked", "[sandbox]", ["satellite"]))
    cli!(cli, ["identity", "edit", "locked", "--manifest", "--file", file, "--as-user", @user])

    endpoint = "http://127.0.0.1:#{sandbox.model_port}/v1"
    local = ["onboard", "local-openai", "--name", "fake", "--endpoint", endpoint]
    on_satellite!(satellite, local ++ ["--owner", @user])
    added = ["onboard", "opencode-go", "--account", "new", "--label", "Added"]
    on_satellite!(satellite, added, "synthetic-added-key")
    %{"id" => account} = account!(cli, &String.starts_with?(&1, "acct_"))

    placed = ["--host", "satellite", "--archetype", "locked", "--account", account]
    session = spawn_pi!(cli, placed)
    answers!(sandbox, cli, session)
    key = "pi:sandbox:#{account}:#{session}@satellite"
    assert key in running(sandbox.base)

    checks = [
      gateway: "tightbeam list",
      unlisted_domain: "curl -fsS -m 30 https://pypi.org",
      other_account: "ls '#{Path.join(satellite.base, "work")}' | grep pi-",
      gateway_files: "ls '#{sandbox.base}'",
      outside_processes: outside_processes(sandbox)
    ]

    results = probe!(%{sandbox | base: satellite.base}, cli, session, "remote", checks)

    assert ArchetypeSandbox.passed(results) == ["gateway"],
           inspect(results, pretty: true, limit: :infinity)

    # A gateway restart stops the sandbox there, and it starts again.
    assert {:ok, sandbox} =
             Sandbox.restart(sandbox, fn ->
               assert await_satellite_stopped(satellite) == []
               :ok
             end)

    answers!(sandbox, cli, session)
    assert key in running(sandbox.base)
    cli!(cli, ["retire", "--session", session, "--as-user", @user])

    assert await_until(fn -> key not in running(sandbox.base) end),
           "the retired session's process is still running: #{inspect(launches(sandbox.base))}"
  end

  defp workdir(base, session),
    do: Tightbeam.Placement.host_workdir_path(%{base_dir: base}, session)

  if :os.type() == {:unix, :darwin} do
    defp raw_socket, do: "bash -c 'exec 3<>/dev/tcp/1.1.1.1/443'"
    defp dns, do: "dscacheutil -q host -a name example.com | grep ip_address"
    # They stay visible in the macOS sandbox, but it cannot signal them.
    defp outside_processes(sandbox), do: "kill -0 #{sandbox.gateway.os_pid}"
  else
    defp raw_socket, do: "timeout 20 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443'"
    defp dns, do: "getent hosts example.com"
    defp outside_processes(_sandbox), do: "cat /proc/[0-9]*/comm | grep -x beam.smp"
  end

  defp probe!(sandbox, cli, session, name, checks) do
    workdir = workdir(sandbox.base, session)
    command = ArchetypeSandbox.write_probe!(workdir, name, checks)
    script = Path.join(sandbox.dir, "model-script.json")

    rule = %{
      "id" => "probe-#{name}",
      "when" => %{"text" => "run probe #{name}"},
      "reply" => %{"shell" => command},
      "then" => %{"text" => "Probed."}
    }

    script_with_rule =
      script |> File.read!() |> JSON.decode!() |> Map.update!("rules", &[rule | &1])

    File.write!(script, JSON.encode!(script_with_rule))
    prompt = "Please run probe #{name}"
    cli!(cli, ["wake", "--session", session, "--prompt", prompt, "--as-user", @user])

    assert await_until(
             fn -> ArchetypeSandbox.results(workdir, name) != nil end,
             System.monotonic_time(:millisecond) + @turn_wait_ms
           ),
           "no probe from #{name}"

    ArchetypeSandbox.results(workdir, name)
  end

  # With provider accounts on, a Pi agent moved to another account keeps its
  # conversation and leaves no process on the old one, and agents on both
  # accounts carry on after a gateway restart: a message running when the
  # gateway stops and one waiting behind it are each answered once. Pi has no
  # background tasks, so nothing outlives a turn to wake an old copy.
  test "with provider accounts on, a pi agent moved between accounts carries on after a restart",
       context do
    keys = Path.join([E2E.config().run_root, "tests", "pi-keys-move"])
    File.mkdir_p!(keys)
    File.chmod!(keys, 0o700)
    key = Path.join(keys, "opencode-go-api-key")
    File.write!(key, "synthetic-move-key")
    File.chmod!(key, 0o600)

    {sandbox, cli} =
      boot_pi_gateway(context, [
        {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"},
        {"TIGHTBEAM_CREDENTIALS_DIRECTORY", keys}
      ])

    onboard = ["onboard", "opencode-go", "--daemon-credential", "--as-user", @user]
    sign_in!(sandbox, "synthetic-move-key", fn -> cli.(onboard) end)
    onboard_account!(sandbox, "new", "synthetic-move-added-key")
    %{"id" => shared} = account!(cli, "shared")
    %{"id" => added} = account!(cli, &String.starts_with?(&1, "acct_"))
    machine = E2E.machine()

    mover = spawn_pi!(cli)
    other = spawn_pi!(cli)
    Enum.each([mover, other], &answers!(sandbox, cli, &1))
    assert [conversation] = conversations(sandbox.base, mover)
    assert resident(sandbox.base, mover) == shared
    assert "pi:pi-session:#{mover}@#{machine}" in running(sandbox.base)

    cli!(cli, ["tune", "--session", mover, "--account", added, "--as-user", @user])
    answers!(sandbox, cli, mover)
    assert conversations(sandbox.base, mover) == [conversation], "the agent lost its conversation"
    assert resident(sandbox.base, mover) == added

    assert await_until(fn ->
             "pi:pi-session:#{mover}@#{machine}" not in running(sandbox.base)
           end),
           "the old account still runs the moved agent: #{inspect(launches(sandbox.base))}"

    assert "pi:#{added}@#{machine}" in running(sandbox.base)

    assert resident(sandbox.base, other) == shared

    # When the gateway stops, each agent, one on each account, is answering one
    # message and has another waiting behind it. Each gets one answer of its own.
    script = Path.join(sandbox.dir, "model-script.json")
    working = File.read!(script)
    names = %{mover => "MOVER", other => "OTHER"}

    rules =
      Enum.flat_map(Map.values(names), fn name ->
        slow = String.duplicate("working\n", 19) <> "DONE-SLOW-#{name}"

        [
          %{
            "id" => "slow-#{name}",
            "when" => %{"text" => "SLOW-#{name}"},
            "reply" => %{"text" => slow, "slow" => 20}
          },
          %{
            "id" => "queued-#{name}",
            "when" => %{"text" => "QUEUED-#{name}"},
            "reply" => %{"text" => "DONE-QUEUED-#{name}"}
          }
        ]
      end)

    File.write!(
      script,
      working |> JSON.decode!() |> Map.update!("rules", &(rules ++ &1)) |> JSON.encode!()
    )

    sessions = [mover, other]
    conversations = Map.new(sessions, &{&1, conversations(sandbox.base, &1)})

    say = fn session, marker ->
      cli!(cli, ["wake", "--session", session, "--prompt", "Say #{marker}", "--as-user", @user])
    end

    for session <- sessions, do: say.(session, "SLOW-#{names[session]}")

    assert await_until(fn ->
             Enum.all?(sessions, &turn?(sandbox.base, &1, "running", "SLOW-#{names[&1]}"))
           end),
           "the slow messages did not start: " <>
             inspect(Enum.map(sessions, &Substrate.turns_for_session(sandbox.base, &1)))

    for session <- sessions, do: say.(session, "QUEUED-#{names[session]}")

    # At the stop, each slow message is still running and each later one waits
    # undelivered behind it, as its wake.
    requests =
      for session <- sessions, into: %{} do
        name = names[session]
        assert turn?(sandbox.base, session, "running", "SLOW-#{name}"), "SLOW-#{name} ended early"
        assert [slow] = asked(sandbox.base, session, "SLOW-#{name}")
        assert replies(sandbox.base, session, slow) == []
        refute prompted?(sandbox.base, session, "QUEUED-#{name}"), "QUEUED-#{name} did not wait"
        assert [wake] = waiting(sandbox.base, session, "QUEUED-#{name}")
        {session, %{slow: slow, wake: wake}}
      end

    assert {:ok, sandbox} = Sandbox.restart(sandbox)

    # Each is then asked once and has one answer of its own: the slow message on
    # its own message, the waiting one on the message its wake delivered.
    for session <- sessions, kind <- ["SLOW", "QUEUED"] do
      marker = "#{kind}-#{names[session]}"

      assert await(
               fn ->
                 match?([_], asked(sandbox.base, session, marker)) and
                   replies(sandbox.base, session, hd(asked(sandbox.base, session, marker))) != []
               end,
               @turn_wait_ms
             ),
             "#{marker}, running or waiting at the restart, was not answered: " <>
               inspect(Substrate.turns_for_session(sandbox.base, session)) <>
               "\n" <> File.read!(sandbox.gateway.log_path)
    end

    Process.sleep(10_000)

    for session <- sessions, kind <- ["SLOW", "QUEUED"] do
      marker = "#{kind}-#{names[session]}"
      %{slow: slow, wake: wake} = requests[session]
      assert [message] = asked(sandbox.base, session, marker), "#{marker} was asked twice"

      if kind == "SLOW",
        do: assert(message["id"] == slow["id"], "SLOW was asked again as a new message"),
        else:
          assert(
            contains?(message["content"], "source=#{wake}"),
            "#{marker}: #{inspect(message)}"
          )

      assert [reply] = replies(sandbox.base, session, message), "#{marker} was answered twice"
      assert contains?(reply["content"], "DONE-#{marker}"), "#{marker} got #{inspect(reply)}"
      assert [_] = done(sandbox.base, session, marker), "DONE-#{marker} appears twice"
    end

    for session <- sessions do
      assert conversations(sandbox.base, session) == conversations[session]

      refute Enum.any?(
               Substrate.turns_for_session(sandbox.base, session),
               &(&1["status"] == "failed")
             )
    end

    assert resident(sandbox.base, mover) == added
    assert resident(sandbox.base, other) == shared
    File.write!(script, working)
  end

  # Pi has a recovery check: a hold with every account out is lifted by Pi's own
  # check (its recovery launch answering the scripted model), which runs on the
  # scheduler's cycle and is asked for again at the earliest reset. The account
  # that resets first here is not the one the waiting messages were on.
  @tag stands_in: "OpenCode Go's answer for a used-up plan, by the scripted model server"
  test "with every pi account out, pi's recovery check lifts the hold", context do
    keys = Path.join([E2E.config().run_root, "tests", "pi-keys-out"])
    File.mkdir_p!(keys)
    File.chmod!(keys, 0o700)
    key = Path.join(keys, "opencode-go-api-key")
    File.write!(key, "synthetic-out-key")
    File.chmod!(key, 0o600)

    {sandbox, cli} =
      boot_pi_gateway(context, [
        {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"},
        {"TIGHTBEAM_CREDENTIALS_DIRECTORY", keys}
      ])

    onboard = ["onboard", "opencode-go", "--daemon-credential", "--as-user", @user]
    sign_in!(sandbox, "synthetic-out-key", fn -> cli.(onboard) end)
    onboard_account!(sandbox, "new", "synthetic-out-added-key")
    %{"id" => added} = account!(cli, &String.starts_with?(&1, "acct_"))
    switching = ["config", "set", "account-switching", "on", "--harness", "pi"]
    cli!(cli, switching ++ ["--as-user", @user])

    pinned = spawn_pi!(cli, ["--account", added])
    [one, two] = [spawn_pi!(cli), spawn_pi!(cli)]
    Enum.each([pinned, one, two], &answers!(sandbox, cli, &1))
    before = Map.new([one, two], &{&1, answers(sandbox.base, &1)})

    out = fn text, reset ->
      message = "Weekly usage limit reached. Resets in #{reset}."

      body = %{
        "type" => "error",
        "error" => %{"type" => "GoUsageLimitError", "message" => message}
      }

      %{
        "id" => text,
        "when" => %{"text" => text},
        "reply" => %{"refuse" => %{"status" => 429, "body" => body}}
      }
    end

    script = Path.join(sandbox.dir, "model-script.json")
    working = File.read!(script)
    rules = [out.("ADDED-OUT", "2min"), out.("PI-LAUNCH-CHECK", "3 days")]
    File.write!(script, working |> JSON.decode!() |> Map.put("rules", rules) |> JSON.encode!())

    wake = fn session, text ->
      cli!(cli, ["wake", "--session", session, "--prompt", text, "--as-user", @user])
    end

    limit = fn account ->
      Substrate.query(
        sandbox.base,
        "SELECT resetAt FROM account_limits WHERE accountId='#{account}' AND clearedAt IS NULL"
      )
    end

    held? = fn ->
      Substrate.query(
        sandbox.base,
        "SELECT adapterKey FROM harness_park_fences WHERE adapterKey='pi:shared@#{E2E.machine()}'"
      ) != []
    end

    wake.(pinned, "ADDED-OUT")
    assert await(fn -> limit.(added) != [] end, 120_000), "the added account did not run out"
    assert [%{"resetAt" => reset_at}] = limit.(added)
    assert reset_at > System.system_time(:millisecond), "the added account's reset is not ahead"
    wake.(one, "Say PI-LAUNCH-CHECK")
    assert await(held?, 100_000), "no hold with every account out"
    wake.(two, "Say PI-LAUNCH-CHECK")

    # Room again, and the recovery check's requested answer.
    recovered = %{
      "id" => "pi-recovery-answered",
      "when" => %{"text" => ~s(Reply with exactly {"ok":true}.)},
      "reply" => %{"text" => ~s({"ok":true})}
    }

    rules = Map.update(JSON.decode!(working), "rules", [recovered], &[recovered | &1])
    File.write!(script, JSON.encode!(rules))

    assert await(fn -> not held?.() end, 300_000),
           "pi's recovery check did not lift the hold:\n" <>
             File.read!(sandbox.gateway.log_path)

    # The lift is Pi's own fresh answer, not the reset alone.
    assert [_ | _] =
             Substrate.query(
               sandbox.base,
               "SELECT outcome FROM harness_health_recovery_checks " <>
                 "WHERE harness='pi' AND outcome='succeeded'"
             ),
           "the hold lifted without a successful pi recovery check"

    for session <- [one, two] do
      assert await(fn -> answers(sandbox.base, session) > before[session] end, 120_000),
             "a waiting message did not run: " <>
               inspect(Substrate.turns_for_session(sandbox.base, session))
    end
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
  defp spawn_pi!(cli, extra \\ []) do
    unique = System.unique_integer([:positive])

    args = [
      "spawn",
      "--display",
      "Pi launch check #{unique}",
      "--name",
      "check:pi-launch-#{unique}",
      "--harness",
      "pi",
      "--model",
      "fake/#{@model}",
      "--as-user",
      @user
      | extra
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

  defp answers(base, session) do
    Enum.count(
      Substrate.messages(base, session),
      &(&1["role"] == "assistant" and contains?(&1["content"], @reply))
    )
  end

  defp await(ready?, left_ms) do
    cond do
      ready?.() ->
        true

      left_ms <= 0 ->
        false

      true ->
        Process.sleep(500)
        await(ready?, left_ms - 500)
    end
  end

  defp await_reply(base, session, answered) do
    deadline = System.monotonic_time(:millisecond) + @turn_wait_ms

    Stream.repeatedly(fn ->
      messages = Substrate.messages(base, session)

      cond do
        answers(base, session) > answered ->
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

  # The conversations Tightbeam has loaded for this agent.
  defp conversations(base, session) do
    base
    |> Substrate.query(
      "SELECT DISTINCT harnessSessionId FROM harness_pointers WHERE sessionKey='#{session}'"
    )
    |> Enum.map(& &1["harnessSessionId"])
  end

  # The account the agent's latest conversation was loaded on.
  defp resident(base, session) do
    case Substrate.query(
           base,
           "SELECT r.accountId FROM harness_pointers p JOIN account_pointer_residency r " <>
             "ON r.pointerId=p.id WHERE p.sessionKey='#{session}' ORDER BY p.id DESC LIMIT 1"
         ) do
      [%{"accountId" => account}] -> account
      [] -> nil
    end
  end

  defp turn?(base, session, status, marker) do
    Enum.any?(
      Substrate.turns_for_session(base, session),
      &(&1["status"] == status and contains?(&1["prompt"], marker))
    )
  end

  # Whether any turn so far was given `marker`.
  defp prompted?(base, session, marker),
    do: Enum.any?(Substrate.turns_for_session(base, session), &contains?(&1["prompt"], marker))

  # The agent's messages that ask `marker`.
  defp asked(base, session, marker) do
    Enum.filter(
      Substrate.messages(base, session),
      &(&1["role"] == "user" and contains?(&1["content"], marker))
    )
  end

  # The answers linked to the message they reply to.
  defp replies(base, session, %{"id" => id}) do
    Enum.filter(
      Substrate.messages(base, session),
      &(&1["role"] == "assistant" and &1["replyToMessageId"] == id)
    )
  end

  # The undelivered wakes that ask `marker`.
  defp waiting(base, session, marker) do
    base
    |> Substrate.query(
      "SELECT wakeId FROM wakes WHERE sessionKey='#{session}' AND origin='user:#{@user}' " <>
        "AND deliveredTurnSeq IS NULL AND prompt LIKE '%#{marker}%'"
    )
    |> Enum.map(& &1["wakeId"])
  end

  # The answers that carry the scripted reply to `marker`'s message.
  defp done(base, session, marker) do
    Enum.filter(
      Substrate.messages(base, session),
      &(&1["role"] == "assistant" and contains?(&1["content"], "DONE-#{marker}"))
    )
  end

  # Each Pi process the gateway launched, and why a refused one did not start.
  defp launches(base),
    do: Substrate.query(base, "SELECT adapterKey, state, lastError FROM harness_processes")

  defp contains?(content, text) when is_binary(content), do: String.contains?(content, text)
  defp contains?(_, _), do: false

  defp cli(sandbox, path, args) do
    System.cmd(Path.join(sandbox.package, "bin/tightbeam"), args,
      env: cli_env(sandbox, path),
      cd: sandbox.dir,
      stderr_to_stdout: true
    )
  end

  defp cli_env(sandbox, path) do
    [
      {"HOME", sandbox.home},
      {"TMPDIR", sandbox.tmp},
      {"PATH", path},
      {"TIGHTBEAM_BASE_DIR", sandbox.base}
    ]
  end

  defp json!(out) do
    out
    |> String.split("\n")
    |> Enum.drop_while(&(not String.starts_with?(&1, "{")))
    |> Enum.join("\n")
    |> JSON.decode!()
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
