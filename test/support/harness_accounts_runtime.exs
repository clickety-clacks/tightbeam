ExUnit.start(autorun: false)

# Every harness signs in, serves and manages its accounts through the shared
# adapter API. Each signs in through the real `tightbeam` CLI, which runs the
# step its adapter names against a stand-in for the vendor's sign-in.
# Antigravity's step runs through its pinned-runtime verifier, with the
# stand-in binary pinned for this test.
# Stands in for the vendors' model-list endpoints the CLI checks an API key
# against before it stages the key.
defmodule HarnessAccountsRuntime.FakeModels do
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"data":[]}))
end

defmodule HarnessAccountsRuntime do
  import ExUnit.Assertions

  alias Tightbeam.{CliCompatibility, Credentials, DB, Devices, Gateway, Homes}
  alias Tightbeam.{Org, Placement, ProviderAccounts, Rules, Schema}
  alias Tightbeam.Wire.Router

  @harnesses [
    {"anthropic", "claude"},
    {"openai", "codex"},
    {"opencode-go", "pi"},
    {"antigravity", "antigravity"}
  ]

  def run do
    for app <- [:bandit, :inets], do: {:ok, _} = Application.ensure_all_started(app)

    Tightbeam.GuardGatewayFixture.run!(fn %{db: db, config: config, base: base} ->
      Devices.add_user(db, "synthetic-admin", true)
      Rules.load!(Path.join(base, "no-rules"), Map.keys(Gateway.handlers(config)))
      :ok = Schema.ensure_all(db, provider_accounts_enabled: true)
      :ok = Tightbeam.Capacity.Store.ensure_schema(db)
      bin = install_vendor_doubles!(base)
      configure_antigravity!(base, bin)
      accounts(config, db, base, bin)
    end)
  end

  defp accounts(config, db, base, bin) do
    machine = Placement.local_host_name()
    fake_claude = Path.join(bin, "claude")

    select_claude = fn argv ->
      assert Enum.any?(argv, &String.contains?(&1, "claude-agent-acp"))
      {JSON.encode!(%{"pinned" => true, "supported" => true, "command" => [fake_claude]}), 0}
    end

    {:ok, server} =
      Credentials.start_link(
        name: Credentials,
        base_dir: base,
        machine: machine,
        provider_accounts_db: db
      )

    config =
      Map.merge(config, %{
        provider_accounts_enabled: true,
        cli_bin: Path.expand("cli/target/release"),
        sh_out: select_claude,
        account_credential_transport: fn _target, _request -> {:ok, %{status: 200}} end
      })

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
      cli = cli_runner(base, bin, machine, port)
      ctx = %{cli: cli, port: port, db: db, config: config, machine: machine}

      refused_sign_in_keeps_no_account!(ctx)

      signed_in =
        for {provider, harness} <- @harnesses do
          [first, second] =
            for label <- ["First", "Second"] do
              sign_in!(ctx, provider, harness, label)
            end

          refute first == second
          {provider, harness, first, second}
        end

      assert {:ok, [["antigravity", 2], ["claude", 2], ["codex", 2], ["pi", 2]]} =
               DB.query(
                 db,
                 "SELECT harness,count(*) FROM provider_accounts WHERE loginState='signed_in' GROUP BY harness ORDER BY harness"
               )

      assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM account_writer_leases")

      for {_provider, harness, first, second} <- signed_in do
        assert %{"id" => ^first} = account_row!(cli, first)
        cli.(["accounts", "use", second], [])
        assert %{"accountId" => ^second} = ProviderAccounts.serving(db, harness, machine)
      end

      launch_options_on_second_accounts(config, machine, signed_in)
      turns_on_second_accounts(config, machine, signed_in)
      manage(ctx, signed_in)
      antigravity_machine_default_signs_in_to_a_login_home!(ctx)
      antigravity_refuses_an_api_key!(ctx)
      cursor_key_is_checked_with_basic_auth!(ctx)
      api_keys_staged_by_adapter_steps!(ctx, base)
    after
      Supervisor.stop(listener)
      GenServer.stop(server)
    end
  end

  # One sign-in through the harness's own step, into a fresh login home.
  defp sign_in!(%{cli: cli, db: db, machine: machine} = ctx, provider, harness, label) do
    output =
      cli.(["onboard", provider, "--account", "new", "--label", label],
        env: [{"FAKE_VENDOR_ACCOUNT", label}],
        stdin: "synthetic-opencode-go-key-#{label}"
      )

    assert output =~ ~s("status": "onboarded")

    assert {:ok, [[id]]} =
             DB.query(
               db,
               "SELECT id FROM provider_accounts WHERE harness=?1 AND label=?2 AND loginState='signed_in'",
               [harness, label]
             )

    assert %{path: home} = ProviderAccounts.committed_home(db, machine, harness_atom(harness), id)

    assert_signed_in!(ctx, harness, id, label, home)
  end

  defp assert_signed_in!(%{db: db, config: config, machine: machine}, harness, id, label, home) do
    harness_id = Tightbeam.Harness.parse!(harness).id()

    assert %{"loginState" => "signed_in", "enabled" => true, "slot" => ^id, "label" => ^label} =
             ProviderAccounts.get(db, id)

    slot_home = Homes.home_path(config.base_dir, machine, harness_id, id)

    assert %{epoch: epoch, path: ^home} =
             ProviderAccounts.committed_home(db, machine, harness_id, id)

    assert home == Homes.login_home(slot_home, epoch)

    module = Tightbeam.Harness.parse!(harness)

    for entry <- module.account_credential_entries() do
      assert File.regular?(Path.join(home, entry)), "#{harness} #{label}: #{entry}"
    end

    credential = Path.join(home, hd(module.account_credential_entries()))

    case harness do
      "claude" -> assert File.read!(Path.join(home, "native-fixture-marker")) == home <> "\n"
      "codex" -> assert File.read!(credential) =~ "synthetic-#{label}"
      "pi" -> assert File.read!(credential) =~ "synthetic-opencode-go-key-#{label}"
      "antigravity" ->
        assert File.read!(credential) == "synthetic-antigravity-token"

        for dir <- [home, Path.join(home, ".gemini"), Path.join([home, ".gemini", "antigravity-cli"])] do
          assert File.stat!(dir).mode |> Bitwise.band(0o777) == 0o700
        end
    end

    # Logins of one harness share its conversations.
    {:ok, target} = Placement.account_target(config, machine)

    for {relative, shared} <- module.account_shared_entries(target, machine) do
      link = Path.join(home, relative)
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link), "#{harness}: #{relative}"
      assert Path.expand(File.read_link!(link), Path.dirname(link)) == shared
    end

    id
  end

  # Placement builds the real launch options for Claude's and Codex's second
  # accounts: the adapter runs in that account's login home. Pi's launch
  # needs its ACP adapter package installed and Antigravity's a pinned vendor
  # binary, neither of which this sandbox has, so their launches are not
  # covered here.
  @launch_home_env %{"claude" => "CLAUDE_CONFIG_DIR", "codex" => "CODEX_HOME"}

  # Claude's adapter lookup is answered by the stand-in; every other host
  # command a launch needs runs for real.
  defp real_sh_out(config) do
    fn argv ->
      if Enum.any?(argv, &String.contains?(&1, "claude-agent-acp")),
        do: config.sh_out.(argv),
        else: System.cmd(hd(argv), tl(argv), stderr_to_stdout: true)
    end
  end

  defp launch_options_on_second_accounts(config, machine, signed_in) do
    for {_provider, harness, _first, second} <- signed_in,
        Map.has_key?(@launch_home_env, harness) do
      harness_id = Tightbeam.Harness.parse!(harness).id()
      %{path: home} = ProviderAccounts.committed_home(config.db, machine, harness_id, second)

      assert {:ok, opts} =
               Placement.adapter_opts(
                 Map.put(config, :sh_out, real_sh_out(config)),
                 {harness_id, second, machine}
               )

      assert opts[:home] == home
      assert {@launch_home_env[harness], home} in opts[:env]
    end
  end

  # A turn on each harness runs on the account the harness serves.
  defp turns_on_second_accounts(config, machine, signed_in) do
    alias Tightbeam.{Acp.Adapter, LaneManager}
    alias Tightbeam.GatewayTurnFixture.CoordinatorStub

    db = config.db
    base = config.base_dir

    {:ok, registry} = Registry.start_link(keys: :unique, name: Tightbeam.LaneRegistry)

    {:ok, lane_sup} =
      DynamicSupervisor.start_link(strategy: :one_for_one, name: Tightbeam.LaneSupervisor)

    {:ok, tasks} = Task.Supervisor.start_link(name: Tightbeam.TurnTaskSupervisor)
    {:ok, episodes} = Tightbeam.RailEpisodes.start_link(name: Tightbeam.RailEpisodes)
    {:ok, observations} = Tightbeam.TurnObservations.start_link(name: Tightbeam.TurnObservations)
    {:ok, hub} = Tightbeam.Firehose.Hub.start_link(name: Tightbeam.Firehose.Hub)
    {:ok, adapters} = Agent.start_link(fn -> %{} end)

    # The ACP double accepts only homes inside a marked arena.
    File.write!(Path.join(base, ".soak-arena"), "tightbeam recovery acceptance arena v1\n")
    {:ok, target} = Placement.account_target(config, machine)

    checkout = fn {harness_id, slot, ^machine} = key ->
      Agent.get_and_update(adapters, fn started ->
        case started do
          %{^key => adapter} ->
            {{:ok, adapter, 1}, started}

          _ ->
            # The same home resolution Placement uses for this adapter key.
            home = Credentials.resolved_home(config, target, harness_id, slot)
            File.write!(Path.join(home, "fixture.json"), "fixture-provider-credential")
            harness = Tightbeam.Harness.module!(harness_id).wire_name()

            fixture_cmd = [
              System.find_executable("node"),
              Path.expand("test/support/recovery_acp_fixture.js")
            ]

            fixture_env = [
              {"RECOVERY_FIXTURE_ARENA", base},
              {"FIXTURE_HOME", home},
              {"RECOVERY_FIXTURE_ACCOUNT_HARNESS", harness},
              {"RECOVERY_FIXTURE_MODEL", fixture_model(harness).family},
              {"RECOVERY_FIXTURE_EXHAUSTED", "0"}
              | effort_option(harness)
            ]

            launch =
              if harness_id == :codex do
                # Codex's adapter starts from the launch options Placement
                # builds for this account (home, CODEX_HOME, environment,
                # writer lock); only the vendor program is the ACP stand-in,
                # which does not answer the launch's model wiring check.
                {:ok, opts} = Placement.adapter_opts(Map.put(config, :sh_out, real_sh_out(config)), key)
                assert opts[:home] == home
                assert {"CODEX_HOME", home} in opts[:env]

                opts
                |> Keyword.put(:cmd, fixture_cmd)
                |> Keyword.delete(:probe_cwd)
                |> Keyword.update!(:env, &(&1 ++ fixture_env))
              else
                [harness: harness_id, cmd: fixture_cmd, home: home, cwd: base, env: fixture_env]
              end

            {:ok, adapter} = Adapter.start_link(launch)

            {{:ok, adapter, 1}, Map.put(started, key, adapter)}
        end
      end)
    end

    {:ok, coordinator} = CoordinatorStub.start_link({checkout, self()})

    {LaneManager, opts} =
      config
      |> Gateway.children()
      |> Enum.find(&match?({LaneManager, _}, &1))

    parent = self()
    run_turn = Keyword.fetch!(opts, :runner)

    lane_opts =
      Keyword.merge(opts,
        on_terminal: fn _key, _seq -> :ok end,
        runner: fn turn ->
          send(parent, {:fixture_claim, turn.message_id, turn[:account_id], turn[:account_slot]})
          run_turn.(turn)
        end
      )

    {:ok, manager} = LaneManager.start_link(lane_opts)

    try do
      for {provider, harness, _first, second} <- signed_in do
        key = "harness-account-#{harness}"
        harness_id = Tightbeam.Harness.parse!(harness).id()

        Org.create(db, %{
          session_key: key,
          display_name: key,
          owner_user_id: "synthetic-admin",
          origin: "user:synthetic-admin",
          archetype: "default",
          host: machine,
          harness: harness,
          provider: provider,
          model: fixture_model(harness)
        })

        message = enqueue_prompt(db, key, "hello from the second account")
        :ok = LaneManager.ensure_lane(manager, key)
        await_turn!(db, message, second, "delivered")

        assert_received {:fixture_claim, ^message, ^second, ^second}
        assert_received {:adapter_key, {^harness_id, ^second, ^machine}}
      end
    after
      GenServer.stop(manager)
      Supervisor.stop(lane_sup)
      Supervisor.stop(tasks)
      GenServer.stop(registry)
      GenServer.stop(coordinator)
      Agent.get(adapters, &Map.values/1) |> Enum.each(&GenServer.stop/1)
      Agent.stop(adapters)
      GenServer.stop(hub)
      GenServer.stop(observations)
      GenServer.stop(episodes)
    end
  end

  # List, show, rename, disable, enable, verify, sign in again and remove,
  # the same on every harness.
  defp manage(%{cli: cli, port: port, db: db, machine: machine}, signed_in) do
    listed =
      cli.(["accounts", "list", "--json"], [])
      |> JSON.decode!()
      |> Map.fetch!("accounts")
      |> Enum.map(& &1["id"])

    for {provider, harness, first, second} <- signed_in do
      assert first in listed and second in listed

      cli.(["accounts", "rename", first, "Renamed #{harness}"], [])
      assert %{"label" => "Renamed " <> ^harness} = ProviderAccounts.get(db, first)

      cli.(["accounts", "disable", first], [])
      assert %{"enabled" => false} = ProviderAccounts.get(db, first)
      cli.(["accounts", "enable", first], [])
      assert %{"enabled" => true} = ProviderAccounts.get(db, first)

      verification =
        cli.(["accounts", "verify", second], []) |> JSON.decode!() |> Map.fetch!("verification")

      case harness do
        # Its liveness is the provider's answer through the credential transport.
        "pi" ->
          assert verification == "live"

        # Antigravity's readiness checks the pinned release, absent here.
        "antigravity" ->
          assert verification in ["unknown", "file_unavailable"]

        _ ->
          assert verification in ["live", "unknown", "file_unavailable", "rejected_by_provider"]
      end

      # Signing an existing account in again replaces its login home.
      %{path: old_home} =
        ProviderAccounts.committed_home(db, machine, harness_atom(harness), first)

      resign!(cli, port, provider, first)

      assert %{path: new_home} =
               ProviderAccounts.committed_home(db, machine, harness_atom(harness), first)

      refute new_home == old_home
      assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, first)

      credential =
        Path.join(new_home, hd(Tightbeam.Harness.parse!(harness).account_credential_entries()))

      assert File.regular?(credential)

      case Tightbeam.Harness.account_credential_removal(Tightbeam.Harness.parse!(harness)) do
        :files ->
          assert {200, %{"result" => %{"account" => %{"id" => ^first}}}} =
                   request(
                     port,
                     %{action: "remove", accountId: first, deleteCredential: true},
                     "synthetic-admin",
                     "accounts"
                   )

          refute File.exists?(credential)

        {:refuse, reason} ->
          # The vendor may keep this login outside the login home, so the
          # gateway refuses to claim it deleted it and keeps the account.
          code = Atom.to_string(reason)

          assert {_status, %{"error" => %{"code" => ^code}}} =
                   request(
                     port,
                     %{action: "remove", accountId: first, deleteCredential: true},
                     "synthetic-admin",
                     "accounts"
                   )

          assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, first)
          assert File.regular?(credential)

          assert {200, %{"result" => %{"account" => %{"id" => ^first}}}} =
                   request(port, %{action: "remove", accountId: first}, "synthetic-admin", "accounts")
      end

      assert %{"loginState" => "removed"} = ProviderAccounts.get(db, first)
      assert %{"accountId" => ^second} = ProviderAccounts.serving(db, harness, machine)
    end

    assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM account_writer_leases")
  end

  # Antigravity's machine-default sign-in runs the adapter's own step into a
  # fresh login home for the shared login, as Claude's does.
  defp antigravity_machine_default_signs_in_to_a_login_home!(%{
         cli: cli,
         db: db,
         machine: machine
       }) do
    output = cli.(["onboard", "antigravity"], [])
    assert output =~ ~s("status": "onboarded")

    assert %{path: home} = ProviderAccounts.committed_home(db, machine, :antigravity, "shared")
    assert Tightbeam.Homes.login_home?(home)

    assert File.read!(Path.join(home, ".gemini/antigravity-cli/antigravity-oauth-token")) ==
             "synthetic-antigravity-token"

    assert %{"loginState" => "signed_in"} =
             ProviderAccounts.for_slot(db, machine, :antigravity, "shared")
  end

  defp antigravity_refuses_an_api_key!(%{cli: cli}) do
    output =
      cli.(["onboard", "antigravity", "--api-key"], stdin: "synthetic-key", expect_failure: true)

    assert output =~ "antigravity takes no API key"
  end

  # Cursor's own URL is not redirected in tests, so the request it is asked to
  # make is read from the gateway's begin.
  defp cursor_key_is_checked_with_basic_auth!(%{port: port}) do
    params = %{provider: "cursor", kind: "apiKey", phase: "begin"}

    assert {200, %{"result" => %{"signIn" => %{"validate" => check}, "leaseId" => lease}}} =
             request(port, params)

    assert %{
             "method" => "GET",
             "url" => "https://api.cursor.com/v0/me",
             "headers" => %{"authorization" => "Basic {{secretBasic}}"}
           } = check

    assert {200, _} = request(port, %{params | phase: "cancel"} |> Map.put(:leaseId, lease))
  end

  # A machine's API key is staged by the step its adapter names: Claude's is
  # written through a template, Codex's is handed to `codex login
  # --with-api-key` on stdin. The CLI checks each key against a stand-in for
  # the vendor's model list first.
  defp api_keys_staged_by_adapter_steps!(%{cli: cli}, base) do
    {:ok, models} =
      Bandit.start_link(
        plug: HarnessAccountsRuntime.FakeModels,
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    try do
      {:ok, {_address, port}} = ThousandIsland.listener_info(models)
      origin = "http://127.0.0.1:#{port}"
      env = [{"TIGHTBEAM_TEST_PROVIDER_BASE_URLS", "anthropic=#{origin},openai=#{origin}"}]

      for {provider, key, file, bytes} <- [
            {"anthropic", "sk-ant-synthetic-key", ".credentials.json", "sk-ant-synthetic-key"},
            {"openai", "sk-synthetic-key", "auth.json", ~s({"OPENAI_API_KEY":"sk-synthetic-key"})}
          ] do
        output = cli.(["onboard", provider, "--api-key"], env: env, stdin: key)
        assert output =~ ~s("status": "onboarded"), output
        refute output =~ key

        candidates = Path.wildcard(Path.join([base, "**", file]), match_dot: true)
        staged = Enum.filter(candidates, &(String.trim(File.read!(&1)) == bytes))

        assert staged != [],
               "#{provider}: no #{file} holds the staged key; found " <>
                 inspect(Enum.map(candidates, &{Path.relative_to(&1, base), File.read!(&1)}))
      end
    after
      Supervisor.stop(models)
    end
  end

  # A harness that cannot start a sign-in (Cursor has no subscription
  # accounts) refuses before any account exists, so the label stays free and
  # the same command gives the same answer again.
  defp refused_sign_in_keeps_no_account!(%{port: port, db: db}) do
    params = %{
      provider: "cursor",
      kind: "subscription",
      phase: "begin",
      account: "new",
      label: "Work"
    }

    for _attempt <- 1..2 do
      assert {_status, %{"error" => %{"code" => code}}} = request(port, params)
      refute code == "account_label_taken"
    end

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM provider_accounts WHERE harness = 'cursor' AND loginState != 'removed'"
             )
  end

  defp resign!(cli, _port, provider, id) do
    output =
      cli.(["onboard", provider, "--account", id],
        env: [{"FAKE_VENDOR_ACCOUNT", "First"}],
        stdin: "synthetic-opencode-go-key-again"
      )

    assert output =~ ~s("status": "onboarded")
  end

  defp account_row!(cli, id) do
    cli.(["accounts", "show", id, "--json"], []) |> JSON.decode!()
  end

  # Pi and Antigravity name their effort option thought_level; Pi runs in
  # its medium permission mode.
  defp effort_option("pi"),
    do: [{"RECOVERY_FIXTURE_EFFORT_ID", "thought_level"}, {"RECOVERY_FIXTURE_MODE_ID", "medium"}]

  defp effort_option("antigravity"), do: [{"RECOVERY_FIXTURE_EFFORT_ID", "thought_level"}]

  defp effort_option(_harness), do: []

  defp harness_atom(harness), do: Tightbeam.Harness.parse!(harness).id()

  defp fixture_model("claude"), do: Tightbeam.Model.new("claude-sonnet-5", effort: "medium")
  defp fixture_model("codex"), do: Tightbeam.Model.new("gpt-fixture", effort: "medium")
  defp fixture_model("pi"), do: Tightbeam.Model.new("opencode-go/fixture", effort: "medium")
  defp fixture_model("antigravity"), do: Tightbeam.Model.new("gemini-fixture", effort: "medium")

  # Stand-ins for each vendor's own sign-in program.
  defp install_vendor_doubles!(base) do
    bin = Path.join(base, "vendor-bin")
    File.mkdir_p!(bin)

    write_executable!(Path.join(bin, "claude"), ~S"""
    #!/bin/sh
    set -eu
    case "$*" in
      "auth login --claudeai")
        printf '%s\n' "$CLAUDE_CONFIG_DIR" > "$CLAUDE_CONFIG_DIR/native-fixture-marker"
        printf '{"claudeAiOauth":{"accessToken":"synthetic-%s"}}' "$FAKE_VENDOR_ACCOUNT" > "$CLAUDE_CONFIG_DIR/.credentials.json"
        ;;
      "auth status --json")
        test -f "$CLAUDE_CONFIG_DIR/native-fixture-marker"
        printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","configDirectory":"%s"}\n' "$CLAUDE_CONFIG_DIR"
        ;;
      *)
        echo "unexpected Claude fixture arguments" >&2
        exit 64
        ;;
    esac
    """)

    write_executable!(Path.join(bin, "codex"), ~S"""
    #!/bin/sh
    set -eu
    case "$*" in
      "login --device-auth")
        printf '{"tokens":{"account_id":"synthetic-%s","access_token":"synthetic-access","refresh_token":"synthetic-refresh"}}' "$FAKE_VENDOR_ACCOUNT" > "$CODEX_HOME/auth.json"
        ;;
      "login --with-api-key")
        printf '{"OPENAI_API_KEY":"%s"}' "$(cat)" > "$CODEX_HOME/auth.json"
        ;;
      *)
        exit 64
        ;;
    esac
    """)

    # Antigravity's `--login` signs in to Google; the stand-in writes the
    # token where agy keeps it, under the HOME the runtime verifier sets.
    write_executable!(Path.join(bin, "agy"), ~S"""
    #!/bin/sh
    set -eu
    test "$*" = "--login --disable-telemetry"
    printf '%s' synthetic-antigravity-token > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
    """)
    bin
  end

  defp configure_antigravity!(base, bin) do
    native = Path.join(base, "antigravity-native")
    File.mkdir_p!(Path.join([native, ".gemini", "antigravity-cli"]))
    Application.put_env(:tightbeam, :antigravity_interactive, true)
    Application.put_env(:tightbeam, :antigravity_cli, Path.join(bin, "agy"))
    Application.put_env(:tightbeam, :antigravity_native_home, native)

    agy = Path.join(bin, "agy")
    digest = :crypto.hash(:sha256, File.read!(agy)) |> Base.encode16(case: :lower)

    {platform, 0} =
      System.cmd("/usr/bin/python3", [
        "-I",
        "-c",
        "import platform; m = platform.machine().lower(); " <>
          "c = {'aarch64': 'arm64', 'arm64': 'arm64', 'amd64': 'x86_64'}.get(m, m); " <>
          "print(platform.system().lower() + '_' + c)"
      ])

    Application.put_env(:tightbeam, :antigravity_cli_pins, %{
      digest => %{"platform" => String.trim(platform), "version" => "stand-in", "args" => []}
    })
  end

  defp write_executable!(path, body) do
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end

  defp cli_runner(base, bin, machine, port) do
    executable = Path.expand("cli/target/release/tightbeam")
    path = bin <> ":" <> System.fetch_env!("PATH")

    fn args, opts ->
      env =
        [
          {"PATH", path},
          {"TIGHTBEAM_BASE_DIR", base},
          {"TIGHTBEAM_MACHINE", machine},
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
          {"TIGHTBEAM_TOKEN", "synthetic-wire-token"}
        ] ++ Keyword.get(opts, :env, [])

      # stdin is a pipe, never a terminal, as for an operator piping a key.
      script = ~S(printf '%s' "$CLI_STDIN" | exec "$@")
      # Account reads take the gateway's own read visibility.
      actor =
        if match?(["accounts", read | _] when read in ["list", "show"], args),
          do: [],
          else: ["--as-user", "synthetic-admin"]

      argv = [executable | args] ++ actor

      {output, status} =
        System.cmd("/bin/sh", ["-c", script, "sh" | argv],
          env: [{"CLI_STDIN", Keyword.get(opts, :stdin, "")} | env],
          stderr_to_stdout: true
        )

      if Keyword.get(opts, :expect_failure, false),
        do: refute(status == 0, "tightbeam #{Enum.join(args, " ")} succeeded: #{output}"),
        else: assert(status == 0, "tightbeam #{Enum.join(args, " ")}: #{output}")

      output
    end
  end

  defp enqueue_prompt(db, key, text) do
    {:appended, message} =
      Tightbeam.Projection.append(db, %{
        session_key: key,
        role: "user",
        content: text,
        sender: "user:synthetic-admin"
      })

    {:ok, _seq} =
      Tightbeam.Ledger.enqueue(db, %{
        session_key: key,
        message_id: message.id,
        origin: "user:synthetic-admin",
        prompt: text
      })

    message.id
  end

  defp await_turn!(db, message, account, status, attempts \\ 600) do
    case DB.query(db, "SELECT accountId,status FROM turns WHERE messageId=?1 ORDER BY seq", [
           message
         ]) do
      {:ok, [[^account, ^status]]} ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(25)
        await_turn!(db, message, account, status, attempts - 1)

      rows ->
        errors = DB.query(db, "SELECT status,error FROM turns WHERE messageId=?1", [message])
        flunk("expected #{account} #{status}, got #{inspect(rows)} #{inspect(errors)}")
    end
  end

  defp request(port, params, actor \\ "synthetic-admin", verb \\ "onboard") do
    body = JSON.encode!(%{verb: verb, asUser: actor, params: params})

    headers = [
      {~c"authorization", ~c"Bearer synthetic-wire-token"},
      {~c"x-tightbeam-cli-version", String.to_charlist(CliCompatibility.required_version())}
    ]

    assert {:ok, {{_, status, _}, _, response}} =
             :httpc.request(
               :post,
               {~c"http://127.0.0.1:#{port}/agent/dispatch", headers, ~c"application/json", body},
               [timeout: 15_000],
               body_format: :binary
             )

    {status, JSON.decode!(response)}
  end
end

HarnessAccountsRuntime.run()
IO.puts("harness-accounts: ok")
