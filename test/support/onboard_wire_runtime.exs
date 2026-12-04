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
      managed_logins(config, db, base)
    end)
  end

  defp native_shared_login(config, db, base) do
    alias Tightbeam.{Homes, Placement, TerminalCredentialFailure}

    machine = Placement.local_host_name()
    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)
    fake_claude = Path.join(bin, "claude")

    File.write!(fake_claude, ~S"""
    #!/bin/sh
    set -eu
    case "$*" in
      "auth login --claudeai")
        printf '%s\n' "$CLAUDE_CONFIG_DIR" > "$CLAUDE_CONFIG_DIR/native-fixture-marker"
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
    path = bin <> ":" <> System.fetch_env!("PATH")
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

      assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM account_writer_leases")
      quota_turns(config, machine, accounts)
    after
      Supervisor.stop(listener)
      GenServer.stop(server)
    end
  end

  defp quota_turns(config, machine, accounts) do
    alias Tightbeam.{Acp.Adapter, LaneManager, Ledger, Org, Projection, ProviderAccounts}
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

    {LaneManager, opts} =
      config
      |> Gateway.children()
      |> Enum.find(&match?({LaneManager, _}, &1))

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

    {:ok, coordinator} =
      CoordinatorStub.start_link(fn key -> {:ok, Map.fetch!(adapters, key), 1} end)

    {:ok, manager} =
      LaneManager.start_link(Keyword.put(opts, :on_terminal, fn _key, _seq -> :ok end))

    try do
      for {provider, harness, first, second} <- accounts do
        key = "account-quota-#{harness}"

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

        messages =
          for text <- ["ACCOUNT_QUOTA", "queued after quota"] do
            {:appended, message} =
              Projection.append(db, %{
                session_key: key, role: "user", content: text, sender: "user:synthetic-admin"
              })

            {:ok, _seq} =
              Ledger.enqueue(db, %{
                session_key: key, message_id: message.id, origin: "user:synthetic-admin", prompt: text
              })

            message.id
          end

        [failed, queued] = messages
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

OnboardWireRuntime.run()
IO.puts("onboard-wire-supported-unsupported-actor: ok")
