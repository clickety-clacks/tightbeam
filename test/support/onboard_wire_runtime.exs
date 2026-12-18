ExUnit.start(autorun: false)

defmodule OnboardWireRuntime do
  import ExUnit.Assertions
  alias Tightbeam.{CliCompatibility, Credentials, DB, Devices, Gateway, Rules}
  alias Tightbeam.Wire.Router

  def run do
    for app <- [:bandit, :inets], do: {:ok, _} = Application.ensure_all_started(app)

    Tightbeam.GuardGatewayFixture.run!(fn %{db: db, config: config, base: base} ->
      :ok = Tightbeam.ProviderAccounts.ensure_schema(db)
      :ok = Tightbeam.ProviderAccounts.ensure_home_schema(db)
      :ok = Tightbeam.AccountWriter.ensure_schema(db)
      Devices.add_user(db, "synthetic-admin", true)
      Devices.add_user(db, "synthetic-member", false)
      handlers = Gateway.handlers(Map.put(config, :provider_accounts_enabled, true))
      Rules.load!(Path.join(base, "no-rules"), Map.keys(handlers))

      opts =
        Router.init(db: db, base_dir: base, handlers: handlers, cli_token: "synthetic-wire-token")

      {:ok, listener} =
        Bandit.start_link(plug: {Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

      try do
        {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

        # The payload's real Router/Dispatch/Gateway sees JSON strings; the command
        # renderer keeps its existing atom API and required CLI flags.
        for {wire, atom, command} <- [
              {"anthropic", :anthropic, "tightbeam onboard anthropic"},
              {"openai", :openai, "tightbeam onboard openai"},
              {"cursor", :cursor, "tightbeam onboard cursor --api-key"},
              {"opencode-go", :opencode_go, "tightbeam onboard opencode-go --api-key"},
              {"local-openai", :local_openai,
               "tightbeam onboard local-openai --endpoint <endpoint-url> --name <provider-name>"}
            ] do
          assert Credentials.onboard_command(atom) == command

          assert {400, %{"error" => %{"code" => "interactive_required", "message" => message}}} =
                   request(port, wire)

          assert message == "run #{command} from a terminal on this machine"
        end

        unknown = "untrusted-provider-#{System.unique_integer([:positive])}"
        assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end

        for provider <- [
              unknown,
              "Anthropic",
              "local_openai",
              "opencode_go",
              "github",
              "",
              nil,
              7
            ] do
          assert {400,
                  %{
                    "error" => %{
                      "code" => "invalid_message",
                      "message" => "unsupported onboarding provider"
                    }
                  }} =
                   request(port, provider)
        end

        assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end

        for provider <- ["anthropic", unknown] do
          assert {403, %{"error" => %{"code" => "forbidden", "message" => "admin required"}}} =
                   request(port, provider, "synthetic-member")
        end

        # No ceremony phase was requested: no credential server, auth directory,
        # provider process or turn may be created by merely rendering a hint.
        assert Process.whereis(Credentials) == nil
        refute File.exists?(Path.join(base, "auth"))
        refute File.exists?(Path.join(base, "homes"))
        assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM turns")

        {:ok, credential_server} =
          Credentials.start_link(
            name: Credentials,
            base_dir: base,
            machine: "testhost",
            gate: fn _provider -> :ok end,
            stop: fn :anthropic -> :ok end,
            start: fn :anthropic, :api_key -> :ok end,
            resume: fn _provider -> :ok end,
            capture_sessions: fn _provider -> [] end,
            publish_sessions: fn _captured, _transition -> :ok end,
            sh: fn _argv -> {"", 0} end
          )

        try do
          for phase <- ["begin", "finish"] do
            assert {400, %{"error" => %{"code" => "invalid_message"}}} =
                     request(port, %{provider: "anthropic", phase: phase, kind: "subscription"})
          end

          assert {200,
                  %{
                    "result" => %{
                      "status" => "ready",
                      "stagingPath" => staging,
                      "leaseId" => lease_id
                    }
                  }} =
                   request(port, %{provider: "anthropic", phase: "begin", kind: "apiKey"})

          File.write!(Path.join(staging, ".credentials.json"), "sk-ant-api03-fixture")

          assert {200,
                  %{
                    "result" => %{
                      "status" => "onboarded",
                      "credentialKind" => "apiKey"
                    }
                  }} =
                   request(port, %{
                     provider: "anthropic",
                     phase: "finish",
                     kind: "apiKey",
                     leaseId: lease_id
                   })

          assert {200, %{"result" => %{"accountId" => account_id, "leaseId" => account_lease}}} =
                   request(port, %{
                     provider: "openai",
                     phase: "begin",
                     kind: "subscription",
                     account: "new",
                     label: "Second"
                   })

          assert "acct_" <> _ = account_id

          assert {200, %{"result" => %{"status" => "canceled", "accountId" => ^account_id}}} =
                   request(port, %{
                     provider: "openai",
                     phase: "cancel",
                     kind: "subscription",
                     account: account_id,
                     leaseId: account_lease
                   })

          assert [%{"id" => ^account_id, "loginState" => "needs_sign_in"}] =
                   Tightbeam.ProviderAccounts.list(db)

          rename = %{action: "rename", accountId: account_id, label: "Renamed"}

          assert {403, _} = request(port, rename, "synthetic-member", "accounts")

          assert {200, %{"result" => %{"account" => %{"label" => "Renamed"}}}} =
                   request(port, rename, "synthetic-admin", "accounts")

          assert {200, %{"result" => %{"verification" => "file_unavailable"}}} =
                   request(
                     port,
                     %{action: "verify", accountId: account_id},
                     "synthetic-admin",
                     "accounts"
                   )

          assert Credentials.status(:anthropic, Credentials) == :onboarded
        after
          GenServer.stop(credential_server)
        end
      after
        Supervisor.stop(listener)
      end

      native_shared_login(config, db, base)
    end)
  end

  def run_managed do
    for app <- [:bandit, :inets], do: {:ok, _} = Application.ensure_all_started(app)

    Tightbeam.GuardGatewayFixture.run!(fn %{db: db, config: config, base: base} ->
      Devices.add_user(db, "synthetic-admin", true)
      Rules.load!(Path.join(base, "no-rules"), Map.keys(Gateway.handlers(config)))
      install_fake_claude!(base)
      managed_logins(config, db, base)
    end)
  end

  defp install_fake_claude!(base) do
    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)
    fake_claude = Path.join(bin, "claude")

    File.write!(fake_claude, ~S"""
    #!/bin/sh
    set -eu
    case "$*" in
      "auth login --claudeai")
        printf '%s\n' "$CLAUDE_CONFIG_DIR" > "$CLAUDE_CONFIG_DIR/native-fixture-marker"
        if [ -n "${NATIVE_FIXTURE_WRITES_LOGIN:-}" ]; then
          printf '{"claudeAiOauth":{"accessToken":"fixture-token"}}' > "$CLAUDE_CONFIG_DIR/.credentials.json"
        fi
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

    File.chmod!(fake_claude, 0o700)
    fake_claude
  end

  defp native_shared_login(config, db, base) do
    alias Tightbeam.{Homes, Placement, TerminalCredentialFailure}

    machine = Placement.local_host_name()
    fake_claude = install_fake_claude!(base)
    path = Path.dirname(fake_claude) <> ":" <> System.fetch_env!("PATH")
    operator_path = Path.join(base, "fixture-bin") <> ":" <> path
    run = fn [command | args] -> System.cmd(command, args, env: [{"PATH", path}]) end

    {:ok, server} =
      Credentials.start_link(
        name: Credentials,
        base_dir: base,
        machine: machine,
        gate: fn :anthropic -> :ok end,
        stop: fn :anthropic -> :ok end,
        resume: fn :anthropic -> :ok end,
        sh: run,
        sh_out: run,
        on_native_claude_present: Gateway.native_claude_present_hook(db, machine)
      )

    select_claude = fn argv ->
      assert Enum.any?(argv, &String.contains?(&1, "claude-agent-acp"))
      {JSON.encode!(%{"pinned" => true, "supported" => true, "command" => [fake_claude]}), 0}
    end

    config = Map.merge(config, %{provider_accounts_enabled: false, sh_out: select_claude})
    handlers = Gateway.handlers(config)

    router =
      Router.init(db: db, base_dir: base, handlers: handlers, cli_token: "synthetic-wire-token")

    {:ok, listener} =
      Bandit.start_link(plug: {Router, router}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

    try do
      {:ok, {_address, port}} = ThousandIsland.listener_info(listener)
      url = "http://127.0.0.1:#{port}"

      assert {:opened, incident} =
               TerminalCredentialFailure.open(db, %{
                 host: machine,
                 harness: "claude",
                 provider: "anthropic",
                 correlation_id: "native-replacement",
                 source_kind: "catalog-final-401",
                 principal: "process:tightbeam/model-catalog"
               })

      {output, status} =
        System.cmd(
          Path.expand("cli/target/release/tightbeam"),
          ["onboard", "anthropic", "--as-user", "synthetic-admin"],
          env: [
            {"PATH", operator_path},
            {"TIGHTBEAM_BASE_DIR", base},
            {"TIGHTBEAM_MACHINE", machine},
            {"TIGHTBEAM_URL", url},
            {"TIGHTBEAM_TOKEN", "synthetic-wire-token"}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, output
      assert output =~ ~s("status": "onboarded")
      assert Credentials.status(:anthropic, server) == :onboarded
      refute TerminalCredentialFailure.open?(db, machine, "claude")

      assert {:ok, [["native-claude-login-confirmed", nil]]} =
               DB.query(
                 db,
                 "SELECT sourceKind, outcomeClass FROM terminal_credential_observations WHERE incidentId=?1 AND kind='resolution'",
                 [incident.id]
               )

      canonical = Homes.home_path(base, machine, :claude)
      metadata = Path.join([canonical, ".tightbeam", "credential.json"])

      assert %{"nativeHome" => %{"epoch" => epoch, "path" => home}} =
               metadata |> File.read!() |> JSON.decode!()

      assert home == Homes.claude_epoch_home(canonical, epoch)
      assert File.read!(Path.join(home, "native-fixture-marker")) == home <> "\n"
      refute File.exists?(Path.join(home, ".credentials.json"))
      assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM turns")
    after
      Supervisor.stop(listener)
      GenServer.stop(server)
    end

    sign_in_then_start_claude(config, db, base, machine, operator_path, run)
  end

  # A fresh install with provider accounts off: the Claude sign-in made through
  # Tightbeam lands in its own login home, and starting a Claude agent finds it.
  # A second sign-in moves to a new login home, and a Claude agent still starts.
  defp sign_in_then_start_claude(config, db, base, machine, operator_path, run) do
    alias Tightbeam.{Archetypes, Homes}

    base = Path.join(base, "claude-first-use")
    File.mkdir_p!(base)
    install_fixture_adapters!(base)
    Archetypes.load!(base)

    {:ok, server} =
      Credentials.start_link(
        name: Credentials,
        base_dir: base,
        machine: machine,
        gate: fn :anthropic -> :ok end,
        stop: fn :anthropic -> :ok end,
        resume: fn :anthropic -> :ok end,
        sh: run,
        sh_out: run
      )

    config =
      Map.merge(config, %{
        base_dir: base,
        provider_accounts_enabled: false,
        default_harness: :claude,
        default_model: Tightbeam.Model.new("claude-fable-5"),
        patch_adapter: fn _harness, _path -> :ok end
      })

    handlers = Gateway.handlers(config)

    router =
      Router.init(db: db, base_dir: base, handlers: handlers, cli_token: "synthetic-wire-token")

    {:ok, listener} =
      Bandit.start_link(plug: {Router, router}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

    spawn_claude = fn key ->
      handlers["spawn"].(%{
        origin: "user:synthetic-admin",
        session_key: nil,
        params: %{display_name: "Claude first use #{key}", harness: "claude", idempotency_key: key}
      })
    end

    sign_in = fn ->
      {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

      {output, status} =
        System.cmd(
          Path.expand("cli/target/release/tightbeam"),
          ["onboard", "anthropic", "--as-user", "synthetic-admin"],
          env: [
            {"PATH", operator_path},
            {"TIGHTBEAM_BASE_DIR", base},
            {"TIGHTBEAM_MACHINE", machine},
            {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
            {"TIGHTBEAM_TOKEN", "synthetic-wire-token"},
            {"NATIVE_FIXTURE_WRITES_LOGIN", "1"}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, output
      assert output =~ ~s("status": "onboarded")

      canonical = Homes.home_path(base, machine, :claude)

      %{"nativeHome" => %{"path" => home}} =
        Path.join([canonical, ".tightbeam", "credential.json"]) |> File.read!() |> JSON.decode!()

      # The login is in its own login home, not at the Claude home root.
      assert File.regular?(Path.join(home, ".credentials.json"))
      refute File.exists?(Path.join(canonical, ".credentials.json"))
      home
    end

    try do
      assert %{code: "placement_denied", message: message} =
               spawn_claude.("claude-before-sign-in")

      assert message =~ "Tightbeam has no credential for anthropic"

      first_home = sign_in.()
      assert %{session_key: first} = spawn_claude.("claude-first-sign-in")
      assert Tightbeam.Org.get(db, first).harness == "claude"

      second_home = sign_in.()
      assert second_home != first_home
      assert %{session_key: second} = spawn_claude.("claude-second-sign-in")
      assert second != first
    after
      Supervisor.stop(listener)
      GenServer.stop(server)
      :persistent_term.erase(Archetypes)
    end
  end

  defp install_fixture_adapters!(base) do
    module = Tightbeam.Harness.Claude
    root = Path.join([base, "adapters", "node_modules"])
    adapter = Path.join([root, ".bin", "claude-agent-acp"])
    manifest = Path.join([root, module.install_package(), "package.json"])
    File.mkdir_p!(Path.dirname(manifest))
    File.write!(manifest, JSON.encode!(%{"version" => module.adapter_version()}))
    File.mkdir_p!(Path.dirname(adapter))
    File.write!(adapter, "#!/bin/sh\nexit 0\n")
    File.chmod!(adapter, 0o755)
  end

  defp managed_logins(config, db, base) do
    alias Tightbeam.{Homes, Placement, ProviderAccounts, Schema}

    System.put_env("TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1")
    runtime = Config.Reader.read!("config/runtime.exs", env: :prod)
    assert Keyword.fetch!(runtime[:tightbeam], :provider_accounts_enabled)
    :ok = Schema.ensure_all(db, provider_accounts_enabled: true)

    machine = Placement.local_host_name()
    fake_claude = Path.join([base, "bin", "claude"])
    cli_bin = Path.expand("cli/target/release")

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
        cli_bin: cli_bin,
        sh_out: select_claude
      })

    opts =
      Router.init(
        db: db,
        base_dir: base,
        handlers: Gateway.handlers(config),
        cli_token: "synthetic-wire-token"
      )

    {:ok, listener} =
      Bandit.start_link(plug: {Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

    try do
      {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

      accounts =
        for {provider, harness, source} <- [
              {"anthropic", "claude", "nativeCli"},
              {"openai", "codex", nil}
            ] do
          ids =
            for label <- ["First", "Second"] do
              params = %{provider: provider, kind: "subscription"}
              params = if source, do: Map.put(params, :source, source), else: params

              assert {200,
                      %{
                        "result" => %{"accountId" => id, "leaseId" => lease, "stagingPath" => home}
                      }} =
                       request(port, Map.merge(params, %{phase: "begin", account: "new", label: label}))

              if harness == "claude" do
                assert {_, 0} =
                         System.cmd(fake_claude, ["auth", "login", "--claudeai"],
                           env: [{"CLAUDE_CONFIG_DIR", home}]
                         )
              else
                stage_codex_login!(home, label)
              end

              assert {200, %{"result" => %{"status" => "onboarded", "accountId" => ^id}}} =
                       request(
                         port,
                         Map.merge(params, %{phase: "finish", account: id, leaseId: lease})
                       )

              assert %{"loginState" => "signed_in", "enabled" => true, "slot" => ^id} =
                       ProviderAccounts.get(db, id)

              if harness == "claude" do
                canonical = Homes.home_path(base, machine, :claude, id)
                assert %{epoch: epoch, path: ^home} =
                         ProviderAccounts.committed_claude_home(db, machine, id)

                assert home == Homes.claude_epoch_home(canonical, epoch)
                assert File.read!(Path.join(home, "native-fixture-marker")) == home <> "\n"
              end

              id
            end

          assert [first, second] = ids
          refute first == second

          assert {200, %{"result" => %{"account" => %{"id" => ^first}}}} =
                   request(port, %{action: "use", accountId: first}, "synthetic-admin", "accounts")

          assert %{"accountId" => ^first} = ProviderAccounts.serving(db, harness, machine)
          assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, second)

          setting = %{setting: "account-switching", harness: harness}

          assert {200, %{"result" => %{"value" => %{^harness => "off"}}}} =
                   request(port, Map.put(setting, :action, "get"), "synthetic-admin", "config")

          assert {200,
                  %{
                    "result" => %{
                      "value" => %{^harness => "on"},
                      "warnings" => [%{"code" => "provider_agreement"}]
                    }
                  }} =
                   request(
                     port,
                     Map.merge(setting, %{action: "set", value: "on"}),
                     "synthetic-admin",
                     "config"
                   )

          {provider, harness, first, second}
        end

      assert {:ok, [["claude", 2], ["codex", 2]]} =
               DB.query(
                 db,
                 "SELECT harness,count(*) FROM provider_accounts WHERE loginState='signed_in' GROUP BY harness ORDER BY harness"
               )

      assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM account_writer_leases")
      quota_turns(config, machine, accounts, port)
    after
      Supervisor.stop(listener)
      GenServer.stop(server)
    end
  end

  defp quota_turns(config, machine, accounts, port) do
    alias Tightbeam.{Acp.Adapter, LaneManager, Org, ProviderAccounts}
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

    config =
      Map.put(config, :account_credential_transport, fn target, %{command: command} ->
        assert target.host_name == machine
        assert Path.basename(List.last(command)) == "auth.json"
        {:ok, %{status: 401}}
      end)

    {LaneManager, opts} =
      config
      |> Gateway.children()
      |> Enum.find(&match?({LaneManager, _}, &1))

    assert Keyword.fetch!(opts, :provider_accounts_enabled)

    arena = Path.join(base, "account-turn-arena")
    File.mkdir_p!(arena)
    File.write!(Path.join(arena, ".soak-arena"), "tightbeam recovery acceptance arena v1\n")

    adapters =
      for {_provider, harness, first, second} <- accounts, id <- [first, second], into: %{} do
        model = fixture_model(harness)
        home = Path.join(arena, id)
        File.mkdir_p!(home)
        File.write!(Path.join(home, "fixture.json"), "fixture-provider-credential")

        {:ok, adapter} =
          Adapter.start_link(
            harness: Tightbeam.Harness.parse!(harness).id(),
            cmd: [System.find_executable("node"), Path.expand("test/support/recovery_acp_fixture.js")],
            home: home,
            cwd: base,
            env: [
              {"RECOVERY_FIXTURE_ARENA", arena},
              {"FIXTURE_HOME", home},
              {"RECOVERY_FIXTURE_ACCOUNT_HARNESS", harness},
              {"RECOVERY_FIXTURE_MODEL", model.family},
              {"RECOVERY_FIXTURE_EXHAUSTED", if(id == first, do: "1", else: "0")}
            ]
          )

        {{Tightbeam.Harness.parse!(harness).id(), id, machine}, adapter}
      end

    checkout = fn key ->
      case Map.fetch(adapters, key) do
        {:ok, adapter} -> {:ok, adapter, 1}
        :error -> {:error, :fixture_route_unavailable}
      end
    end

    {:ok, coordinator} = CoordinatorStub.start_link({checkout, self()})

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
      for {provider, harness, first, second} <- accounts do
        key = "account-quota-#{harness}"
        assert %{"accountId" => ^first} = ProviderAccounts.serving(db, harness, machine)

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

        assert %{harness: ^harness, host: ^machine} = Org.get(db, key)

        failed = enqueue_fixture_prompt(db, key, "ACCOUNT_QUOTA")
        queued = enqueue_fixture_prompt(db, key, "queued after quota")
        :ok = LaneManager.ensure_lane(manager, key)

        await_deliveries!(db, key, 600)

        assert %{"accountId" => ^second} = ProviderAccounts.serving(db, harness, machine)
        assert {:ok,
                [
                  [^failed, ^first, "failed"],
                  [^queued, ^second, "delivered"],
                  [^failed, ^second, "delivered"]
                ]} =
                 DB.query(
                   db,
                   "SELECT messageId,accountId,status FROM turns WHERE sessionKey=?1 ORDER BY seq",
                   [key]
                 )

        partial = enqueue_fixture_prompt(db, key, "ACCOUNT_MID_PROMPT")
        :ok = LaneManager.ensure_lane(manager, key)
        await_turn!(db, partial, second, "failed")

        assert {:ok, [[1]]} =
                 DB.query(
                   db,
                   "SELECT count(*) FROM turns t JOIN turn_lifecycle_events e ON e.turnSeq=t.seq WHERE t.messageId=?1 AND e.kind='prompt_dispatched'",
                   [partial]
                 )

        assert {:ok, [[0]]} =
                 DB.query(
                   db,
                   "SELECT count(*) FROM health_redelivery_attempts WHERE sourceMessageId=?1",
                   [partial]
                 )

        assert %{"accountId" => ^second} = ProviderAccounts.serving(db, harness, machine)

        all_out = enqueue_fixture_prompt(db, key, "ACCOUNT_ALL_OUT")
        :ok = LaneManager.ensure_lane(manager, key)
        await_turn!(db, all_out, second, "failed")
        harness_id = Tightbeam.Harness.parse!(harness).id()
        assert_receive {:fixture_route_park, ^harness_id, ^machine}, 2_000
        assert Tightbeam.HarnessProcess.route_parked?(db, {harness_id, "shared", machine})

        at = System.system_time(:millisecond)
        due = Tightbeam.CoordinatorHoldDecisions.reconcile(db, fn -> at end, true)

        # The earlier harness can have filed an outage within the shared floor.
        # Advance only the decision clock to the scheduler's actual due time.
        decision_at = max(at, due || at)
        clock = fn -> decision_at end
        Tightbeam.CoordinatorHoldDecisions.reconcile(db, clock, true)
        Tightbeam.CoordinatorHoldDecisions.reconcile(db, clock, true)

        assert {:ok, [[decision_id]]} =
                 DB.query(
                   db,
                   "SELECT id FROM decision_requests WHERE actionKey LIKE 'account-outage:%' AND status='open'"
                 )

        # A successful probe and the next prompt must see the same quota state.
        restored_quota = Path.join([arena, second, "quota-restored"])
        File.write!(restored_quota, "synthetic quota restored")
        recover_fixture_route!(db, harness, machine, second)
        :ok = LaneManager.ensure_lane(manager, key)
        await_turn_rows!(db, all_out, [[second, "failed"], [second, "delivered"]], 600)
        Tightbeam.CoordinatorHoldDecisions.reconcile(db, clock, true)

        assert {:ok, [["withdrawn"]]} =
                 DB.query(db, "SELECT status FROM decision_requests WHERE id=?1", [decision_id])

        [limit] = Enum.filter(ProviderAccounts.limits(db, first), &is_nil(&1["clearedAt"]))
        assert {:ok, :ok} =
                 DB.transaction(
                   db,
                   &Tightbeam.AccountSelection.clear_limit_in_txn(
                     &1,
                     limit["id"],
                     System.system_time(:millisecond),
                     "probe_succeeded"
                   )
                 )

        sticky = enqueue_fixture_prompt(db, key, "delivery after both accounts recovered")
        :ok = LaneManager.ensure_lane(manager, key)
        await_turn!(db, sticky, second, "delivered")
        assert %{"accountId" => ^second} = ProviderAccounts.serving(db, harness, machine)

        serving =
          if harness == "codex" do
            reject_codex_login!(db, manager, machine, arena, port, first, second)
            first
          else
            second
          end

        assert {200, %{"result" => %{"value" => %{^harness => "off"}}}} =
                 request(
                   port,
                   %{action: "set", setting: "account-switching", value: "off", harness: harness},
                   "synthetic-admin",
                   "config"
                 )

        assert "off" == Org.get_setting(db, "account-switching:#{harness}")

        assert %{"accountId" => ^serving, "revision" => revision} =
                 ProviderAccounts.serving(db, harness, machine)

        File.rm!(restored_quota)
        disabled = enqueue_fixture_prompt(db, key, "ACCOUNT_ALL_OUT")
        :ok = LaneManager.ensure_lane(manager, key)

        assert_receive {:fixture_claim, ^disabled, claimed_account, claimed_slot}, 5_000
        assert {claimed_account, claimed_slot} == {serving, serving}

        await_turn!(db, disabled, serving, "failed")

        assert %{"accountId" => ^serving, "revision" => ^revision} =
                 ProviderAccounts.serving(db, harness, machine)
        assert {:ok, [[^serving, "failed"]]} =
                 DB.query(db, "SELECT accountId,status FROM turns WHERE messageId=?1", [disabled])
      end
    after
      GenServer.stop(manager)
      Supervisor.stop(lane_sup)
      Supervisor.stop(tasks)
      GenServer.stop(registry)
      GenServer.stop(coordinator)
      Enum.each(Map.values(adapters), &GenServer.stop/1)
      GenServer.stop(hub)
      GenServer.stop(observations)
      GenServer.stop(episodes)
    end
  end

  defp reject_codex_login!(db, manager, machine, arena, port, first, second) do
    alias Tightbeam.{LaneManager, Org, ProviderAccounts}

    marker = Path.join([arena, second, "reject-login"])
    File.write!(marker, "synthetic rejection")
    key = "account-dead-codex"

    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: "synthetic-admin",
      origin: "user:synthetic-admin",
      archetype: "default",
      host: machine,
      harness: "codex",
      provider: "openai",
      model: fixture_model("codex")
    })

    failed = enqueue_fixture_prompt(db, key, "pre-inference login failure")
    :ok = LaneManager.ensure_lane(manager, key)

    assert_receive {:fixture_claim, ^failed, claimed_account, claimed_slot}, 5_000
    assert {claimed_account, claimed_slot} == {second, second}

    rejection = Path.join([arena, second, "login-rejected"])

    receive do
      {:fixture_dead_account_park, {:codex, ^second, ^machine}, ^second} -> :ok
    after
      5_000 ->
        flunk(
          "claimed Codex slot was not parked; synthetic ACP 401 observed: #{File.exists?(rejection)}"
        )
    end

    await_turn_rows!(db, failed, [[second, "failed"], [first, "delivered"]], 600)

    assert File.exists?(rejection)

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM turns t JOIN turn_lifecycle_events e ON e.turnSeq=t.seq WHERE t.messageId=?1 AND t.accountId=?2 AND e.kind='prompt_dispatched'",
               [failed, second]
             )

    assert %{"loginState" => "needs_sign_in", "loginReason" => "rejected_by_provider"} =
             ProviderAccounts.get(db, second)

    assert %{"accountId" => ^first, "reason" => "login_unusable"} =
             ProviderAccounts.serving(db, "codex", machine)

    File.rm!(marker)
    params = %{provider: "openai", kind: "subscription", account: second}
    assert {200, %{"result" => %{"leaseId" => lease, "stagingPath" => home}}} =
             request(port, Map.put(params, :phase, "begin"))

    stage_codex_login!(home, "Second")

    assert {200, %{"result" => %{"status" => "onboarded", "accountId" => ^second}}} =
             request(port, Map.merge(params, %{phase: "finish", leaseId: lease}))

    assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, second)
    assert %{"accountId" => ^first} = ProviderAccounts.serving(db, "codex", machine)
  end

  defp stage_codex_login!(home, label) do
    File.write!(
      Path.join(home, "auth.json"),
      JSON.encode!(%{
        tokens: %{
          account_id: "synthetic-#{label}",
          access_token: "synthetic-access",
          refresh_token: "synthetic-refresh"
        }
      })
    )
  end

  defp enqueue_fixture_prompt(db, key, text) do
    {:appended, message} =
      Tightbeam.Projection.append(db, %{
        session_key: key, role: "user", content: text, sender: "user:synthetic-admin"
      })

    {:ok, _seq} =
      Tightbeam.Ledger.enqueue(db, %{
        session_key: key, message_id: message.id, origin: "user:synthetic-admin", prompt: text
      })

    message.id
  end

  defp await_turn!(db, message, account, status),
    do: await_turn_rows!(db, message, [[account, status]], 600)

  defp await_turn_rows!(db, message, expected, attempts) do
    case DB.query(db, "SELECT accountId,status FROM turns WHERE messageId=?1 ORDER BY seq", [message]) do
      {:ok, ^expected} ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(25)
        await_turn_rows!(db, message, expected, attempts - 1)

      rows ->
        flunk("expected turn rows #{inspect(expected)}, got #{inspect(rows)}")
    end
  end

  defp recover_fixture_route!(db, harness, host, account) do
    alias Tightbeam.{AccountSelection, HarnessHealth, HarnessProcess, Wakes}
    alias Tightbeam.DB.Txn
    alias Tightbeam.HarnessHealth.RecoveryCheck

    assert {:ok, [[incident]]} =
             DB.query(
               db,
               "SELECT id FROM harness_health_incidents WHERE harness=?1 AND host=?2 AND state='open'",
               [harness, host]
             )

    assert {:ok, {:resolved, _, correlation}} =
             DB.transaction(db, fn txn ->
               now = System.system_time(:millisecond)
               :ok = AccountSelection.request_probe_in_txn(txn, account, now)
               hold = Tightbeam.RowReactions.Snapshot.harness_health_hold(txn, incident)
               cycle = "synthetic-gateway-recovery"
               [route] = RecoveryCheck.cycle_routes_in_txn(txn, hold, cycle)
               assert route["accountId"] == account
               key = RecoveryCheck.route_key(route)

               # Supply offline probe evidence to the normal recovery resolver.
               Txn.q(
                 txn,
                 """
                 INSERT INTO harness_health_recovery_checks
                   (holdId,cycleId,routeKey,routeJson,harness,host,sharedAccount,model,startedAt,
                    finishedAt,outcome,eventId,org)
                 VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?9,'succeeded',?10,'fixture')
                 """,
                 [incident, cycle, key, JSON.encode!(route), harness, host, route["sharedAccount"],
                  route["model"], now, "fixture:#{incident}:#{key}"]
               )

               HarnessHealth.resolve_recovery_cycle_in_txn(txn, incident, cycle, now)
             end)

    refute HarnessProcess.route_parked?(db, {Tightbeam.Harness.parse!(harness).id(), "shared", host})
    :ok = Wakes.redeliver_cycle_release(db, correlation, harness, host)
  end

  defp fixture_model("claude"), do: Tightbeam.Model.new("claude-sonnet-5", effort: "medium")
  defp fixture_model("codex"), do: Tightbeam.Model.new("gpt-fixture", effort: "medium")

  defp await_deliveries!(db, key, attempts) do
    case DB.query(db, "SELECT count(*) FROM turns WHERE sessionKey=?1 AND status='delivered'", [key]) do
      {:ok, [[2]]} ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(25)
        await_deliveries!(db, key, attempts - 1)

      _ ->
        rows = DB.query(db, "SELECT status,error FROM turns WHERE sessionKey=?1 ORDER BY seq", [key])
        flunk("two deliveries did not settle: #{inspect(rows)}")
    end
  end

  defp request(port, provider_or_params, actor \\ "synthetic-admin", verb \\ "onboard") do
    params =
      if is_map(provider_or_params),
        do: provider_or_params,
        else: %{provider: provider_or_params}

    body = JSON.encode!(%{verb: verb, asUser: actor, params: params})

    headers = [
      {~c"authorization", ~c"Bearer synthetic-wire-token"},
      {~c"x-tightbeam-cli-version", String.to_charlist(CliCompatibility.required_version())}
    ]

    assert {:ok, {{_, status, _}, _, response}} =
             :httpc.request(
               :post,
               {~c"http://127.0.0.1:#{port}/agent/dispatch", headers, ~c"application/json", body},
               [timeout: 5_000],
               body_format: :binary
             )

    {status, JSON.decode!(response)}
  end
end

case System.argv() do
  [payload, base, "managed"] ->
    System.argv([payload, base])
    OnboardWireRuntime.run_managed()
    IO.puts("onboard-wire-managed-accounts: ok")

  [_payload, _base] ->
    OnboardWireRuntime.run()
    IO.puts("onboard-wire-supported-unsupported-actor: ok")
end
