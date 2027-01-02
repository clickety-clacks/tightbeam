defmodule Tightbeam.SessionAccountPinE2ETest do
  @moduledoc """
  A session pinned to a provider account runs on that account, and moving the
  pin moves the session's next turn to the new account with the same
  conversation. When a pinned account runs out, only the sessions pinned to it
  wait. With automatic switching on, unpinned sessions move to another account
  instead of the harness being fenced; it is fenced when no account is left.

  Codex, Claude, Pi and Antigravity each have two logins on one host. Every
  login runs in its own adapter, keyed by its slot as in production; each
  adapter is a scripted ACP process that records which login saw which call.
  Pi's and Antigravity's logins each have their own committed login home, and
  their adapters start in the home that Tightbeam resolves for the slot, so a
  pinned turn is shown to run in the pinned account's home. The gateway runs its real
  lane manager, turn runner and verb handlers: pins are set through the `tune`
  verb and the `spawn` verb, and read back through `inspect` (what
  `tightbeam list` prints) and the session status read.
  """
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    Archetypes,
    DB,
    Devices,
    Gateway,
    HarnessHealth,
    HarnessProcess,
    Identity,
    LaneManager,
    Ledger,
    Model,
    Org,
    Projection,
    ProviderAccounts,
    Schema,
    Wakes
  }

  alias Tightbeam.HarnessSwitchContext
  alias Tightbeam.HarnessHealth.{RecoveryCheck, RecoverySchedule}
  alias Tightbeam.RowReactions.Snapshot

  alias Tightbeam.Acp.Adapter
  alias Tightbeam.GatewayTurnFixture.CoordinatorStub

  @host "testhost"
  @user "tester"

  @fake_acp ~S"""
  const fs = require("node:fs");
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const capturePath = process.env.CAPTURE_PATH;
  const login = process.env.LOGIN;
  const models = JSON.parse(process.env.MODELS);
  let nextSession = 1;
  const current = {};
  // Like the real engines: a conversation is on disk, where every login of the
  // harness finds it, only once it has been prompted. Until then only the
  // process that created it has it.
  const live = new Set();
  const stored = (sid) =>
    process.env.STORE_DIR + "/" + require("node:crypto").createHash("sha256").update(sid).digest("hex");
  // An engine that meets a break file naming its login fails every request for a
  // conversation or an answer until it is restarted.
  const breakFile = process.env.STORE_DIR + "/break";
  let broken = false;
  const loadFault = process.env.STORE_DIR + "/load-fault.json";
  // A prompt that says BACKGROUND leaves a task running in the conversation. When
  // it ends, the engine starts a turn of its own there, as long as the
  // conversation is still open here.
  const background = {};
  const backgroundEnds = process.env.STORE_DIR + "/background-ends";
  const closeFault = process.env.STORE_DIR + "/close-fault";

  const send = (obj) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...obj }) + "\n");
  const record = (entry) => fs.appendFileSync(capturePath, JSON.stringify({ login, ...entry }) + "\n");
  const options = (sid) => [
    {
      id: "model",
      currentValue: current[sid] || models[0],
      options: models.map((value) => ({ value, name: value }))
    }
  ];

  rl.on("close", () => process.exit(0));

  rl.on("line", (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line);
    if (msg.id === undefined) {
      record({ method: msg.method, sessionId: msg.params.sessionId });
      return;
    }

    if (msg.method === "initialize") {
      send({
        id: msg.id,
        result: { protocolVersion: 1, agentCapabilities: { loadSession: true, sessionCapabilities: { close: {} } } }
      });
      return;
    }

    if (msg.method === "session/close") {
      const sid = msg.params.sessionId;
      record({ method: msg.method, sessionId: sid });
      if (fs.existsSync(closeFault)) return send({ id: msg.id, error: { code: -32603, message: "close failed" } });
      live.delete(sid);
      clearInterval(background[sid]);
    }

    if (msg.method === "session/new" || msg.method === "session/prompt") {
      if (fs.existsSync(breakFile) && fs.readFileSync(breakFile, "utf8") === login) {
        fs.unlinkSync(breakFile);
        broken = true;
      }
      if (broken) return send({ id: msg.id, error: { code: -32603, message: "Internal error" } });
    }

    if (msg.method === "session/new") {
      const sid = login + "-" + process.pid + "-sess-" + nextSession++;
      live.add(sid);
      record({ method: "session/new", sessionId: sid, meta: JSON.stringify(msg.params._meta || {}) });
      send({ id: msg.id, result: { sessionId: sid, configOptions: options(sid) } });
      return;
    }

    if (msg.method === "session/load") {
      record({ method: "session/load", sessionId: msg.params.sessionId });
      if (fs.existsSync(loadFault)) {
        const fault = JSON.parse(fs.readFileSync(loadFault, "utf8"));
        if (fault.once) fs.unlinkSync(loadFault);
        return send({ id: msg.id, error: fault.error });
      }
      if (!live.has(msg.params.sessionId) && !fs.existsSync(stored(msg.params.sessionId))) {
        return send({ id: msg.id, error: JSON.parse(process.env.MISSING) });
      }
      live.add(msg.params.sessionId);
      send({ id: msg.id, result: { configOptions: options(msg.params.sessionId) } });
      return;
    }

    if (msg.method === "session/set_config_option") {
      record({ method: msg.method, sessionId: msg.params.sessionId, configId: msg.params.configId, value: msg.params.value });
      // Recovery engines (STRICT_MODELS) refuse a model they do not offer.
      if (process.env.STRICT_MODELS && msg.params.configId === "model" && !models.includes(msg.params.value)) {
        return send({ id: msg.id, error: { code: -32602, message: "Invalid params: unknown model" } });
      }
      if (msg.params.configId === "model") current[msg.params.sessionId] = msg.params.value;
      send({ id: msg.id, result: { configOptions: options(msg.params.sessionId) } });
      return;
    }

    if (msg.method === "session/prompt") {
      const sid = msg.params.sessionId;
      const text = (msg.params.prompt || []).map((part) => part.text || "").join("\n");
      record({ method: "session/prompt", sessionId: sid, prompt: text });
      fs.writeFileSync(stored(sid), "");
      if (text.includes("BACKGROUND")) {
        background[sid] = setInterval(() => {
          if (!fs.existsSync(backgroundEnds)) return;
          clearInterval(background[sid]);
          record({ method: "own-turn", sessionId: sid });
        }, 20);
      }
      const quota = process.env.QUOTA_DIR + "/" + require("node:crypto").createHash("sha256").update(login).digest("hex");
      // A request small enough for what is left of the limit still runs.
      if (fs.existsSync(quota) && !text.includes("SMALL")) {
        // This login has run out: the file holds the harness's own answer, an
        // ACP error or (Antigravity) a notice in an otherwise ordinary reply.
        const out = JSON.parse(fs.readFileSync(quota, "utf8"));
        const refuse = () => {
          if (!out.notice) return send({ id: msg.id, error: out });
          send({
            method: "session/update",
            params: {
              sessionId: sid,
              update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: out.notice } }
            }
          });
          send({ id: msg.id, result: { stopReason: "end_turn" } });
        };
        if (!text.includes("SLOW")) return refuse();
        // A prompt that is still running when others fail.
        const poll = setInterval(() => {
          if (!fs.existsSync(process.env.QUOTA_DIR + "/release")) return;
          clearInterval(poll);
          refuse();
        }, 20);
        return;
      }
      // A recovery check: the requested answer, unless a test makes this
      // engine stall or answer something else.
      let reply = "done on " + login;
      if (text.includes('Reply with exactly {"ok":true}.')) {
        if (fs.existsSync(process.env.STORE_DIR + "/recovery-hang")) return;
        const other = process.env.STORE_DIR + "/recovery-reply";
        reply = fs.existsSync(other) ? fs.readFileSync(other, "utf8") : '{"ok":true}';
      }
      send({
        method: "session/update",
        params: {
          sessionId: sid,
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: reply } }
        }
      });
      send({ id: msg.id, result: { stopReason: "end_turn" } });
      return;
    }

    send({ id: msg.id, result: {} });
  });
  """

  defmodule CatalogStub do
    use GenServer

    def start_link(entries), do: GenServer.start_link(__MODULE__, entries)
    def init(entries), do: {:ok, entries}

    def handle_call({:models, host, harness}, _from, entries),
      do: {:reply, {:ok, Map.get(entries, {host, harness}, [])}, entries}

    def handle_call(_msg, _from, entries), do: {:reply, :ok, entries}
  end

  # The host catalog the runtime compactor plan reads.
  defmodule CompactorCatalog do
    use GenServer

    def start_link(inventories), do: GenServer.start_link(__MODULE__, inventories)
    def init(inventories), do: {:ok, inventories}

    def handle_call({:get, {_host, harness}}, _from, inventories),
      do: {:reply, Map.get(inventories, harness, {[], {:unavailable, :missing}}), inventories}
  end

  @harnesses %{
    "codex" => %{provider: "openai", model: "gpt-test-large", atom: :codex},
    "claude" => %{provider: "anthropic", model: "claude-test-large", atom: :claude},
    "pi" => %{provider: "opencode-go", model: "opencode-go/test-large", atom: :pi},
    "antigravity" => %{provider: "antigravity", model: "gemini-test-large", atom: :antigravity},
    # The repository's test harness: no provider-account code of its own.
    "fixture" => %{provider: "fixture_provider", model: "fixture-model", atom: :fixture}
  }

  # What each harness answers a prompt with once its account has run out.
  @account_out %{
    "codex" => %{
      code: -32_003,
      message:
        "You've hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Nov 8th, 2026 4:03 PM."
    },
    # Captured from a real session.
    "claude" =>
      Path.expand("fixtures/harness_recovery/main-wake-c2-claude.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()
      |> Map.fetch!("reason"),
    # OpenCode Go's 429 body for a used-up plan, in Pi's rendering and
    # Tightbeam's typed Pi turn error.
    "pi" => %{
      code: -32_603,
      message:
        ~s(Internal error: pi turn failed: 429: {"type":"GoUsageLimitError","message":"Weekly usage limit reached. Resets in 3 days. To continue using this model now, enable usage from your available balance: https://opencode.ai/go"}),
      data: %{
        errorKind: "pi_turn_failed",
        piAttempts: 1,
        transportAttempts: "unobserved",
        finalError:
          ~s(429: {"type":"GoUsageLimitError","message":"Weekly usage limit reached. Resets in 3 days. To continue using this model now, enable usage from your available balance: https://opencode.ai/go"})
      }
    },
    "antigravity" => %{
      notice:
        "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 27m52s."
    },
    # Core has never heard of this one: only the adapter recognises it.
    "fixture" => %{code: -32_603, message: "spent", data: %{errorKind: "fixture_account_out"}}
  }

  # What each harness answers to loading a conversation it does not have.
  @conversation_missing %{
    # Codex's and Claude's are captured from their real adapters and engines.
    # Codex's is codex-acp 2.16.1's; the Codex conformance vector carries 2.17.0's, which 2.18.0 still sends.
    "codex" => %{
      code: -32_603,
      message: "Internal error",
      data: %{details: "no rollout found for thread id gone"}
    },
    "claude" => %{code: -32_002, message: "Resource not found", data: %{sessionId: "gone"}},
    "pi" => %{code: -32_602, message: "Invalid params", data: "Unknown sessionId: gone"},
    "antigravity" => %{code: -32_002, message: "Resource not found"},
    "fixture" => %{
      code: -32_603,
      message: "gone",
      data: %{errorKind: "fixture_conversation_missing"}
    }
  }

  # Another of Claude's answers, captured the same way.
  @claude_spend_out %{
    @account_out["claude"]
    | "message" =>
        "Internal error: You've hit your monthly spend limit · raise it at clau.de/usage-credits · your weekly limit resets Dec 22, 6am (UTC)"
  }

  # A limit no adapter recognises as its provider's "this account is out".
  @unrecognised_out %{
    code: -32_603,
    message: "The usage limit for this organization was reached",
    data: %{}
  }

  # Harnesses whose logins have their own committed login homes here.
  @home_harnesses ["pi", "antigravity"]

  setup context do
    saved_env =
      for key <- [
            :base_dir,
            :autostart,
            :local_host_name,
            :provider_accounts_enabled,
            :antigravity_interactive,
            :antigravity_cli,
            :antigravity_native_home,
            :antigravity_cli_pins
          ],
          into: %{} do
        {key, Application.fetch_env(:tightbeam, key)}
      end

    nonce = System.unique_integer([:positive])
    scratch = Path.join(System.tmp_dir!(), "session-account-pin-e2e-#{nonce}")
    runtime = Tightbeam.GuardRuntimeFixture.prepare!(scratch, "session_account_pin_unused.exs")
    base = runtime.base

    on_exit(fn ->
      Enum.each(saved_env, fn
        {key, {:ok, value}} -> Application.put_env(:tightbeam, key, value)
        {key, :error} -> Application.delete_env(:tightbeam, key)
      end)

      File.rm_rf!(scratch)
    end)

    Application.put_env(:tightbeam, :provider_accounts_enabled, true)

    db_name = :"session_account_pin_db_#{nonce}"

    db =
      start_supervised!(
        {DB,
         path: Path.join(base, "state.db"),
         payload_root: runtime.payload,
         name: db_name,
         guard_inputs: []},
        id: db_name
      )

    :ok = DB.assert_base_admitted!(db, base)
    :initialized = Identity.init!(base)
    :ok = Schema.ensure_all(db, provider_accounts_enabled: true)
    _ = Archetypes.load!(base)
    Devices.add_user(db, @user, true)

    bin_dir = Path.join(base, "bin")
    File.mkdir_p!(bin_dir)

    for name <- ["claude", "codex", "cursor", "pi", "agy", "fixture"] do
      path = Path.join(bin_dir, name)
      File.write!(path, "#!/bin/sh\necho fixture-only\n")
      File.chmod!(path, 0o755)
    end

    # The installed adapter binary that host readiness checks before a spawn.
    installed_adapter = Path.join([base, "adapters", "node_modules", ".bin", "fixture-acp"])
    File.mkdir_p!(Path.dirname(installed_adapter))
    File.write!(installed_adapter, "#!/bin/sh\n")
    File.chmod!(installed_adapter, 0o755)
    # The installed ACP adapters, at the versions the harnesses pin.
    for {module, bin} <- [
          {Tightbeam.Harness.Pi, "pi-acp"},
          {Tightbeam.Harness.Claude, "claude-agent-acp"},
          {Tightbeam.Harness.Codex, "codex-acp"}
        ] do
      adapter = Path.join([base, "adapters", "node_modules", ".bin", bin])
      File.write!(adapter, "#!/bin/sh\n")
      File.chmod!(adapter, 0o755)
      package = Path.join([base, "adapters", "node_modules", module.install_package()])
      File.mkdir_p!(package)

      File.write!(
        Path.join(package, "package.json"),
        JSON.encode!(%{"version" => module.adapter_version()})
      )
    end

    # Antigravity's vendor program, pinned by its digest as a verified release.
    configure_antigravity!(base, Path.join(bin_dir, "agy"))

    # The machine's default logins, as host readiness looks for them.
    for module <- [Tightbeam.Harness.Fixture, Tightbeam.Harness.Claude, Tightbeam.Harness.Codex] do
      login = Tightbeam.Homes.home_path(base, @host, module.id())
      File.mkdir_p!(login)
      File.write!(Path.join(login, module.credential_file()), "stand-in")
    end

    fake_script = Path.join(base, "fake_acp.js")
    capture_path = Path.join(base, "captured.jsonl")
    quota_dir = Path.join(base, "quota")
    File.mkdir_p!(quota_dir)
    store_dir = Path.join(base, "conversations")
    File.mkdir_p!(store_dir)
    File.write!(fake_script, @fake_acp)

    Application.put_env(:tightbeam, :base_dir, base)
    Application.put_env(:tightbeam, :autostart, false)
    Application.put_env(:tightbeam, :local_host_name, @host)

    now = System.system_time(:millisecond)

    # Two logins per harness: the shared one (serving) and a second one.
    accounts =
      for {harness, spec} <- @harnesses, into: %{} do
        # A machine's default Pi login is an OpenCode Go key.
        shared_kind = if harness == "pi", do: :api_key, else: :subscription

        {:ok, :ok} =
          ProviderAccounts.record_existing_shared(
            db,
            @host,
            spec.provider,
            harness,
            shared_kind,
            "signed_in",
            "ok",
            now
          )

        shared = ProviderAccounts.shared_id(db, harness, @host)

        {:ok, row} =
          ProviderAccounts.onboarding_target(db, @host, spec.provider, harness, "new", "Second")

        {:ok, :ok} =
          ProviderAccounts.mark_signed_in(db, row["id"], %{"identityReason" => "not_checked"})

        if harness in @home_harnesses do
          for {id, slot, kind} <- [
                {shared, "shared", shared_kind},
                {row["id"], row["id"], :subscription}
              ] do
            slot_home = Tightbeam.Homes.home_path(base, @host, spec.atom, slot)
            epoch = "epoch-#{slot}"
            home = Tightbeam.Homes.login_home(slot_home, epoch)
            File.mkdir_p!(home)

            {:ok, :ok} =
              ProviderAccounts.mark_signed_in(
                db,
                id,
                %{"identityReason" => "not_checked"},
                kind,
                %{epoch: epoch, path: home}
              )
          end
        end

        {harness, %{shared: shared, second: row["id"]}}
      end

    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})

    lane_sup = :"session_account_pin_lane_sup_#{nonce}"
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: lane_sup})

    # One engine per login, started on first use. Pi's and Antigravity's start in
    # the home Tightbeam resolves for the routed slot, the same resolution
    # Placement launches them with, and record that home as their login.
    engine_sup = :"session_account_pin_engine_sup_#{nonce}"

    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: engine_sup},
      id: engine_sup
    )

    {:ok, engines} = start_supervised({Agent, fn -> %{} end})
    home_config = %{base_dir: base, db: db, provider_accounts_enabled: true}
    {:ok, target} = Tightbeam.Placement.account_target(home_config, @host)

    engine = fn {harness_id, identity, host} = key ->
      # Placement's slot for an adapter identity: an account's own slot, else
      # the shared login (Pi runs its shared login in a per-session adapter).
      slot = if String.starts_with?(identity, "acct_"), do: identity, else: "shared"
      {harness, spec} = Enum.find(@harnesses, fn {_, spec} -> spec.atom == harness_id end)

      {login, cwd} =
        if harness in @home_harnesses do
          home = Tightbeam.Credentials.resolved_home(home_config, target, harness_id, slot)
          {home, home}
        else
          {"#{harness}-#{if slot == "shared", do: "shared", else: "second"}", base}
        end

      login = if host == @host, do: login, else: "#{login} on #{host}"

      Agent.get_and_update(engines, fn started ->
        case started do
          %{^key => pid} ->
            {pid, started}

          _ ->
            {:ok, pid} =
              DynamicSupervisor.start_child(
                engine_sup,
                {Adapter,
                 harness: harness_id,
                 cmd: [System.find_executable("node"), fake_script],
                 env: [
                   {"CAPTURE_PATH", capture_path},
                   {"QUOTA_DIR", quota_dir},
                   {"STORE_DIR", store_dir},
                   {"MISSING", JSON.encode!(@conversation_missing[harness])},
                   {"LOGIN", login},
                   {"MODELS", JSON.encode!([spec.model])}
                 ],
                 cwd: cwd,
                 db: db}
              )

            {pid, Map.put(started, key, pid)}
        end
      end)
    end

    {:ok, closed} = start_supervised({Agent, fn -> [] end}, id: :closed_engines)

    # Stops the engine, as the real coordinator does.
    close_engine = fn key ->
      Agent.update(closed, &(&1 ++ [key]))

      with pid when is_pid(pid) <- Agent.get_and_update(engines, &Map.pop(&1, key)),
           do: :ok = DynamicSupervisor.terminate_child(engine_sup, pid)
    end

    start_supervised!({CoordinatorStub, {fn key -> {:ok, engine.(key), 1} end, close_engine}})

    entry = fn family, provider ->
      %{
        family: family,
        context: nil,
        display_name: family,
        name: family,
        efforts: [],
        max_input_tokens: 200_000,
        capabilities: %{},
        provider: provider
      }
    end

    catalog =
      start_supervised!(
        {CatalogStub,
         %{
           {@host, "codex"} => [entry.("gpt-test-large", :openai)],
           {@host, "claude"} => [entry.("claude-test-large", :anthropic)],
           {@host, "pi"} => [entry.("opencode-go/test-large", :opencode_go)],
           {@host, "antigravity"} => [entry.("gemini-test-large", :antigravity)],
           {@host, "fixture"} => [entry.("fixture-model", :fixture_provider)]
         }}
      )

    config = %{
      base_dir: base,
      cwd: base,
      db: db,
      port: 0,
      default_harness: :codex,
      default_model: Model.new("gpt-test-large"),
      max_live_sessions_per_user: 50,
      wake_tick_ms: 1_000,
      onboarding_lease_ms: 1_800_000,
      model_catalog: catalog,
      provider_accounts_enabled: true,
      harness_switch_catalog_entry: fn _host, _harness, _model -> %{max_input_tokens: 200_000} end,
      harness_switch_context_enabled: Map.get(context, :handoff_in_prompt, true),
      credential_status: fn _provider, _machine -> :onboarded end,
      patch_adapter: fn _harness, _path -> :ok end
    }

    children = Gateway.children(config)
    {LaneManager, gateway_lane_opts} = Enum.find(children, &match?({LaneManager, _}, &1))

    router = Enum.find_value(children, &router_deps/1)

    owner = self()
    on_terminal = Keyword.fetch!(gateway_lane_opts, :on_terminal)

    lane_manager =
      start_supervised!(
        {LaneManager,
         db: db,
         lane_sup: lane_sup,
         task_sup: Tightbeam.TurnTaskSupervisor,
         wake_scheduler: Tightbeam.WakeScheduler,
         runner: Keyword.fetch!(gateway_lane_opts, :runner),
         on_terminal: fn session_key, seq ->
           on_terminal.(session_key, seq)
           send(owner, {:turn_terminal, session_key, seq})
         end,
         provider_accounts_enabled: true,
         interval: 60_000,
         name: LaneManager}
      )

    for {key, harness} <- [
          {"cx-pinned", "codex"},
          {"cx-free", "codex"},
          {"cl-pinned", "claude"}
        ] do
      spec = @harnesses[harness]

      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: @user,
        origin: "user:#{@user}",
        archetype: "default",
        host: @host,
        harness: harness,
        provider: spec.provider,
        model: Model.new(spec.model)
      })
    end

    %{
      db: db,
      base: base,
      fake_script: fake_script,
      capture_path: capture_path,
      quota_dir: quota_dir,
      store_dir: store_dir,
      restart_engines: fn ->
        for {_key, pid} <- Agent.get_and_update(engines, &{&1, %{}}),
            do: :ok = DynamicSupervisor.terminate_child(engine_sup, pid)
      end,
      closed_engines: fn -> Agent.get(closed, & &1) end,
      running_engines: fn -> Agent.get(engines, &Map.keys/1) end,
      lane_manager: lane_manager,
      session_status: router.session_status,
      accounts: accounts,
      handlers: Gateway.handlers(Map.put(config, :lane_manager, lane_manager))
    }
  end

  for {session, harness} <- [{"cx-pinned", "codex"}, {"cl-pinned", "claude"}] do
    test "a #{harness} session pinned to an account runs there and moves with its conversation",
         ctx do
      session = unquote(session)
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]

      # Unpinned, the session follows the serving (shared) login.
      assert %{id: ^shared, pinned: false} = listed_account(ctx, session)
      first = send_message(ctx, session, "BEFORE_PIN")
      assert_receive {:turn_terminal, ^session, ^first}, 10_000
      assert turn(ctx.db, first) == ["delivered", nil, shared]
      assert [%{"sessionId" => conversation}] = calls(ctx, "session/new", "#{harness}-shared")

      # An agent pins it to the second login.
      assert %{ok: true, account: %{id: ^second, label: "Second", pinned: true}} =
               tune_account(ctx, session, second)

      assert %{id: ^second, pinned: true} = listed_account(ctx, session)

      assert %{id: ^second, pinned: true} =
               Gateway.session_status(session, ctx.db).display.account

      on_second = send_message(ctx, session, "ON_SECOND")
      assert_receive {:turn_terminal, ^session, ^on_second}, 10_000
      assert turn(ctx.db, on_second) == ["delivered", nil, second]
      assert prompted_by(ctx, "ON_SECOND") == ["#{harness}-second"]

      # The second login loaded the same conversation rather than starting one.
      assert [%{"sessionId" => ^conversation}] = calls(ctx, "session/load", "#{harness}-second")
      assert calls(ctx, "session/new", "#{harness}-second") == []

      # Moving the pin back moves the next turn, still the same conversation.
      assert %{ok: true, account: %{id: ^shared, pinned: true}} =
               tune_account(ctx, session, shared)

      back = send_message(ctx, session, "BACK_ON_SHARED")
      assert_receive {:turn_terminal, ^session, ^back}, 10_000
      assert turn(ctx.db, back) == ["delivered", nil, shared]
      assert [%{"sessionId" => ^conversation}] = prompts(ctx, "BACK_ON_SHARED")

      # "none" returns it to following the serving login.
      assert %{ok: true, account: %{id: ^shared, pinned: false}} =
               tune_account(ctx, session, "none")
    end
  end

  for harness <- ["pi", "antigravity"] do
    test "a #{harness} session pinned at spawn runs in the account's home and moves with its conversation",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      shared_home = home_of(ctx, harness, shared)
      second_home = home_of(ctx, harness, second)
      refute shared_home == second_home

      # Serving moves to the second login, so only the pin can put the first
      # turn on the shared one.
      use_account(ctx.db, harness, second)

      assert %{session_key: key} =
               ctx.handlers["spawn"].(%{
                 origin: "user:#{@user}",
                 session_key: nil,
                 params: %{
                   display_name: "#{harness} pinned at spawn",
                   idempotency_key: "#{harness}-pinned-at-spawn",
                   account: shared
                 }
               })

      assert %{harness: ^harness, host: @host} = Org.get(ctx.db, key)
      assert %{id: ^shared, pinned: true} = listed_account(ctx, key)

      first = send_message(ctx, key, "#{harness}_SPAWNED_PINNED")
      assert_receive {:turn_terminal, ^key, ^first}, 10_000
      assert turn(ctx.db, first) == ["delivered", nil, shared]
      assert prompted_by(ctx, "#{harness}_SPAWNED_PINNED") == [shared_home]
      assert [%{"sessionId" => conversation}] = calls(ctx, "session/new", shared_home)

      # Re-pinned to the second login, the next turn runs in its home and
      # loads the same conversation rather than starting one.
      assert %{ok: true, account: %{id: ^second, pinned: true}} = tune_account(ctx, key, second)

      moved = send_message(ctx, key, "#{harness}_REPINNED")
      assert_receive {:turn_terminal, ^key, ^moved}, 10_000
      assert turn(ctx.db, moved) == ["delivered", nil, second]
      assert prompted_by(ctx, "#{harness}_REPINNED") == [second_home]
      assert [%{"sessionId" => ^conversation}] = calls(ctx, "session/load", second_home)
      assert calls(ctx, "session/new", second_home) == []
      assert [%{"sessionId" => ^conversation}] = prompts(ctx, "#{harness}_REPINNED")
    end
  end

  test "a serving change does not move a pinned session", ctx do
    %{shared: shared, second: second} = ctx.accounts["codex"]

    assert %{ok: true} = tune_account(ctx, "cx-pinned", shared)
    use_account(ctx.db, "codex", second)

    pinned = send_message(ctx, "cx-pinned", "PINNED_AFTER_SWITCH")
    assert_receive {:turn_terminal, "cx-pinned", ^pinned}, 10_000
    assert turn(ctx.db, pinned) == ["delivered", nil, shared]

    free = send_message(ctx, "cx-free", "FREE_AFTER_SWITCH")
    assert_receive {:turn_terminal, "cx-free", ^free}, 10_000
    assert turn(ctx.db, free) == ["delivered", nil, second]

    assert %{id: ^shared, pinned: true} = listed_account(ctx, "cx-pinned")
    assert %{id: ^second, pinned: false} = listed_account(ctx, "cx-free")
  end

  test "spawn --account places and pins the new session on the account", ctx do
    # The repository's fixture harness offers no per-account homes, so its
    # pinned login is its shared one; serving moves to the other login so that
    # only the pin can put the turn on the shared login.
    %{shared: shared, second: second} = ctx.accounts["fixture"]
    use_account(ctx.db, "fixture", second)

    assert %{session_key: key} =
             ctx.handlers["spawn"].(%{
               origin: "user:#{@user}",
               session_key: nil,
               params: %{
                 display_name: "Pinned at spawn",
                 idempotency_key: "pinned-at-spawn",
                 account: shared
               }
             })

    assert %{harness: "fixture", host: @host} = Org.get(ctx.db, key)
    assert %{id: ^shared, pinned: true} = listed_account(ctx, key)

    seq = send_message(ctx, key, "SPAWNED_PINNED")
    assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    assert turn(ctx.db, seq) == ["delivered", nil, shared]
    assert prompted_by(ctx, "SPAWNED_PINNED") == ["fixture-shared"]

    # A harness or host that is not the account's is refused before anything is created.
    assert %{code: "account_route_mismatch"} =
             ctx.handlers["spawn"].(%{
               origin: "user:#{@user}",
               session_key: nil,
               params: %{
                 display_name: "Mismatched",
                 idempotency_key: "pinned-mismatch",
                 harness: "codex",
                 account: shared
               }
             })
  end

  for harness <- Map.keys(@harnesses) do
    test "with switching on, a #{harness} session moves as soon as its provider says its account is out",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      login = login_of(ctx, harness, shared)
      [key] = sessions!(ctx, harness, 1)
      conversation = start_conversation(ctx, key, shared, login)

      assert %{
               value: %{^harness => "on"},
               warnings: [%{code: "provider_agreement", message: warning}]
             } = set_switching(ctx, harness, "on")

      assert warning ==
               "Check your agreement with the #{String.capitalize(harness)} provider to see " <>
                 "whether it allows switching between accounts."

      run_out!(ctx, login, @account_out[harness])
      limited = send_message(ctx, key, "LIMITED")
      assert_receive {:turn_terminal, ^key, ^limited}, 10_000
      assert ["failed", _error, ^shared] = turn(ctx.db, limited)

      assert_moved(ctx, harness, key, "LIMITED", conversation, second)
      assert calls(ctx, "session/new", login_of(ctx, harness, second)) == []
      assert_unfenced(ctx, harness)

      # The session goes on there, and nothing sends the message again.
      next = send_message(ctx, key, "AFTER_SWITCH")
      assert_receive {:turn_terminal, ^key, ^next}, 10_000
      assert turn(ctx.db, next) == ["delivered", nil, second]
      refute_receive {:turn_terminal, ^key, _}, 1_000
      assert length(prompted_by(ctx, "LIMITED")) == 2
    end

    test "with switching off, a #{harness} session stays on the account that ran out", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      login = login_of(ctx, harness, shared)
      [key] = sessions!(ctx, harness, 1)
      start_conversation(ctx, key, shared, login)

      run_out!(ctx, login, @account_out[harness])
      limited = send_message(ctx, key, "LIMITED")
      assert_receive {:turn_terminal, ^key, ^limited}, 10_000
      assert ["failed", _error, ^shared] = turn(ctx.db, limited)

      refute_receive {:turn_terminal, ^key, _}, 1_000
      assert prompted_by(ctx, "LIMITED") == [login]
      second_login = login_of(ctx, harness, second)
      assert Enum.filter(captured(ctx), &(&1["login"] == second_login)) == []
      assert %{id: ^shared, pinned: false} = listed_account(ctx, key)
    end
  end

  test "Claude's monthly spend limit moves the session on its first failure and keeps its reset",
       ctx do
    %{shared: shared, second: second} = ctx.accounts["claude"]
    [key] = sessions!(ctx, "claude", 1)
    conversation = start_conversation(ctx, key, shared, "claude-shared")
    assert %{value: %{"claude" => "on"}} = set_switching(ctx, "claude", "on")

    run_out!(ctx, "claude-shared", @claude_spend_out)
    limited = send_message(ctx, key, "LIMITED")
    assert_receive {:turn_terminal, ^key, ^limited}, 10_000
    assert ["failed", error, ^shared] = turn(ctx.db, limited)
    assert error =~ "monthly spend limit"

    assert_moved(ctx, "claude", key, "LIMITED", conversation, second)
    assert_unfenced(ctx, "claude")

    assert [%{"resetSource" => "provider_stated", "resetAt" => reset_at}] =
             ProviderAccounts.limits(ctx.db, shared)

    assert %{month: 12, day: 22, hour: 6, minute: 0} = DateTime.from_unix!(reset_at, :millisecond)
  end

  test "a message whose own redelivery hit the limit moves with the rest", ctx do
    %{shared: shared, second: second} = ctx.accounts["codex"]
    [one, two, three] = sessions!(ctx, "codex", 3)
    conversation = start_conversation(ctx, one, shared, "codex-shared")
    assert %{value: %{"codex" => "on"}} = set_switching(ctx, "codex", "on")
    run_out!(ctx, "codex-shared", @unrecognised_out)

    first = send_message(ctx, one, "LIMITED_ONE")
    assert_receive {:turn_terminal, ^one, ^first}, 10_000

    # Another session's success sends the message again, and it fails again.
    small = send_message(ctx, three, "SMALL")
    assert_receive {:turn_terminal, ^three, ^small}, 10_000
    assert turn(ctx.db, small) == ["delivered", nil, shared]
    assert_receive {:turn_terminal, ^one, again}, 10_000
    assert ["failed", _error, ^shared] = turn(ctx.db, again)

    limited = send_message(ctx, two, "LIMITED_TWO")
    assert_receive {:turn_terminal, ^two, ^limited}, 10_000
    assert_delivered(ctx, one, second)
    assert_delivered(ctx, two, second)

    assert prompted_by(ctx, "LIMITED_ONE") == ["codex-shared", "codex-shared", "codex-second"]
    assert %{"sessionId" => ^conversation} = List.last(prompts(ctx, "LIMITED_ONE"))
    refute_receive {:turn_terminal, _, _}, 1_000
    assert_unfenced(ctx, "codex")
  end

  for harness <- Map.keys(@harnesses) do
    test "an unrecognised #{harness} limit in two sessions moves them instead of fencing", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      login = login_of(ctx, harness, shared)
      [one, two] = sessions!(ctx, harness, 2)
      conversation_one = start_conversation(ctx, one, shared, login)
      conversation_two = start_conversation(ctx, two, shared, login)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      run_out!(ctx, login, unrecognised(harness))

      # One session's failure is not yet evidence about the account.
      first = send_message(ctx, one, "LIMITED_ONE")
      assert_receive {:turn_terminal, ^one, ^first}, 10_000
      assert ["failed", _error, ^shared] = turn(ctx.db, first)
      assert %{id: ^shared} = listed_account(ctx, one)

      # The second session's failure is: both messages run on the other account.
      other = send_message(ctx, two, "LIMITED_TWO")
      assert_receive {:turn_terminal, ^two, ^other}, 10_000
      assert ["failed", _error, ^shared] = turn(ctx.db, other)

      assert_moved(ctx, harness, one, "LIMITED_ONE", conversation_one, second)
      assert_moved(ctx, harness, two, "LIMITED_TWO", conversation_two, second)
      assert_unfenced(ctx, harness)

      # Nothing is sent again after that.
      refute_receive {:turn_terminal, _, _}, 1_000

      for text <- ["LIMITED_ONE", "LIMITED_TWO"],
          do: assert(length(prompted_by(ctx, text)) == 2)
    end
  end

  test "a late failure on the account already left moves to the new one without another switch",
       ctx do
    %{shared: shared, second: second} = ctx.accounts["codex"]
    [late, one, two] = sessions!(ctx, "codex", 3)
    conversation = start_conversation(ctx, late, shared, "codex-shared")
    assert %{value: %{"codex" => "on"}} = set_switching(ctx, "codex", "on")
    run_out!(ctx, "codex-shared", @unrecognised_out)

    slow = send_message(ctx, late, "SLOW")
    wait_until(fn -> prompted_by(ctx, "SLOW") == ["codex-shared"] end)

    for key <- [one, two] do
      limited = send_message(ctx, key, "LIMITED_#{key}")
      assert_receive {:turn_terminal, ^key, ^limited}, 10_000
    end

    assert_delivered(ctx, one, second)
    assert_delivered(ctx, two, second)

    %{"accountId" => ^second, "revision" => revision} =
      ProviderAccounts.serving(ctx.db, "codex", @host)

    File.write!(Path.join(ctx.quota_dir, "release"), "")
    assert_receive {:turn_terminal, ^late, ^slow}, 10_000
    assert ["failed", _error, ^shared] = turn(ctx.db, slow)
    assert_moved(ctx, "codex", late, "SLOW", conversation, second)

    assert %{"accountId" => ^second, "revision" => ^revision} =
             ProviderAccounts.serving(ctx.db, "codex", @host)

    assert_unfenced(ctx, "codex")
  end

  test "with no other account, an unrecognised limit in two sessions fences the harness", ctx do
    %{shared: shared, second: second} = ctx.accounts["codex"]
    [one, two] = sessions!(ctx, "codex", 2)
    assert %{value: %{"codex" => "on"}} = set_switching(ctx, "codex", "on")
    {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
    run_out!(ctx, "codex-shared", @unrecognised_out)

    for key <- [one, two] do
      limited = send_message(ctx, key, "LIMITED_#{key}")
      assert_receive {:turn_terminal, ^key, ^limited}, 10_000
      assert ["failed", _error, ^shared] = turn(ctx.db, limited)
    end

    assert [%{harness: "codex", failureClass: "rate-limit-dead"}] = HarnessHealth.active(ctx.db)
    assert HarnessProcess.fenced?(ctx.db, {:codex, "shared", @host})
    assert %{"accountId" => ^shared} = ProviderAccounts.serving(ctx.db, "codex", @host)
    assert prompts(ctx, "LIMITED") |> Enum.map(& &1["login"]) == ["codex-shared", "codex-shared"]
  end

  for {harness, stated_ms} <- [
        {"claude", nil},
        {"pi", 3 * 86_400_000},
        {"antigravity", 1_672_000}
      ] do
    test "at the reset #{harness}'s provider stated, the held message runs on the account again",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      login = login_of(ctx, harness, shared)
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
      run_out!(ctx, login, @account_out[harness])

      limited = send_message(ctx, one, "LIMITED")
      assert_receive {:turn_terminal, ^one, ^limited}, 10_000
      assert ["failed", _error, ^shared] = turn(ctx.db, limited)
      assert fenced?(ctx, harness)

      assert [%{"resetSource" => "provider_stated", "resetAt" => reset_at} = limit] =
               Enum.filter(ProviderAccounts.limits(ctx.db, shared), &is_nil(&1["clearedAt"]))

      if stated = unquote(stated_ms) do
        assert_in_delta reset_at, System.system_time(:millisecond) + stated, 60_000
      end

      held = send_message(ctx, two, "HELD")
      refute_receive {:turn_terminal, ^two, _}, 500
      assert prompted_by(ctx, "HELD") == []

      File.rm!(quota_file(ctx, login))
      reach_reset!(ctx, limit)

      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, shared]
      refute fenced?(ctx, harness)
    end
  end

  # Antigravity's reset variants, kept as its reset fallback stands (its recovery
  # semantics belong to the Antigravity incident work). Claude's and Codex's
  # check lifts a hold when the reset is not enough.
  for harness <- ["antigravity"] do
    test "with every #{harness} account out, the hold lifts at the earliest reset", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")

      # The account that runs out first has room again first.
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "12min", "12m"))
      run_out!(ctx, login_of(ctx, harness, second), account_out(harness, "3 days", "72h"))
      held = hold!(ctx, harness, one, two)
      assert [first, later] = Enum.map([shared, second], &standing_limit(ctx, &1))
      assert first["resetAt"] < later["resetAt"]

      has_room!(ctx, harness, shared)
      reach_reset!(ctx, first)
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, shared]
      assert_delivered(ctx, one, shared)
      refute fenced?(ctx, harness)
    end

    test "a #{harness} account read as out, and so never tried, lifts the hold at its reset",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      reset_at = System.system_time(:millisecond) + 12 * 60_000
      read_as_out!(ctx, second, reset_at)
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "3 days", "72h"))
      held = hold!(ctx, harness, one, two)
      assert prompted_by(ctx, "LIMITED") == [login_of(ctx, harness, shared)]

      assert %{"resetAt" => ^reset_at} = limit = standing_limit(ctx, second)
      reach_reset!(ctx, limit)
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, second]
      assert_delivered(ctx, one, second)
      refute fenced?(ctx, harness)
    end

    test "a #{harness} hold with no stated reset lifts at the one Tightbeam assumed", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, nil, nil))
      held = hold!(ctx, harness, one, two)

      assert %{"resetSource" => "assumed"} = limit = standing_limit(ctx, shared)
      has_room!(ctx, harness, shared)
      reach_reset!(ctx, limit)
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, shared]
      refute fenced?(ctx, harness)
    end

    test "a #{harness} turn that fails for another reason after the reset does not hold the rest",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "12min", "12m"))
      held = hold!(ctx, harness, one, two)

      run_out!(ctx, login_of(ctx, harness, shared), %{code: -32_603, message: "boom", data: %{}})
      reach_reset!(ctx, standing_limit(ctx, shared))
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert ["failed", _error, ^shared] = turn(ctx.db, held)
      refute fenced?(ctx, harness)

      has_room!(ctx, harness, shared)
      next = send_message(ctx, two, "NEXT")
      assert_receive {:turn_terminal, ^two, ^next}, 10_000
      assert turn(ctx.db, next) == ["delivered", nil, shared]
    end

    test "with switching off, another #{harness} account's reset does not lift the hold", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two, pinned] = sessions!(ctx, harness, 3)
      assert %{ok: true} = tune_account(ctx, pinned, second)
      run_out!(ctx, login_of(ctx, harness, second), account_out(harness, "12min", "12m"))
      out = send_message(ctx, pinned, "PINNED_LIMITED")
      assert_receive {:turn_terminal, ^pinned, ^out}, 10_000
      limit = standing_limit(ctx, second)

      # The serving account's own hold: its provider's answer, met by two sessions.
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "3 days", "72h"))
      for key <- [one, two], do: send_message(ctx, key, "LIMITED")
      wait_until(fn -> fenced?(ctx, harness) end)

      has_room!(ctx, harness, second)
      reach_reset!(ctx, limit)
      assert fenced?(ctx, harness)
      assert %{"accountId" => ^shared} = ProviderAccounts.serving(ctx.db, harness, @host)
    end

    test "a #{harness} hold outlives switching being turned off, until its own account's reset",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "12min", "12m"))
      run_out!(ctx, login_of(ctx, harness, second), account_out(harness, nil, nil))
      held = hold!(ctx, harness, one, two)
      [first, later] = Enum.map([shared, second], &standing_limit(ctx, &1))
      assert %{value: %{^harness => "off"}} = set_switching(ctx, harness, "off")

      reach_reset!(ctx, first)
      assert fenced?(ctx, harness)
      has_room!(ctx, harness, second)
      reach_reset!(ctx, later)
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, second]
    end

    test "a #{harness} hold whose engines are still closing at the reset lifts once they have",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "12min", "12m"))
      held = hold!(ctx, harness, one, two)
      has_room!(ctx, harness, shared)

      closing = fn pending ->
        {:ok, _} =
          DB.query(
            ctx.db,
            "INSERT INTO harness_park_fence_owners(adapterKey,closePending) VALUES (?1,?2) " <>
              "ON CONFLICT(adapterKey) DO UPDATE SET closePending=excluded.closePending",
            ["#{harness}:shared@#{@host}", pending]
          )
      end

      closing.(1)
      wake_id = reach_reset!(ctx, standing_limit(ctx, shared), :retry)
      assert fenced?(ctx, harness)
      closing.(0)
      assert {:ok, :ok} = Tightbeam.RateLimitReset.release(ctx.db, %{wake_id: wake_id})
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, shared]
    end
  end

  # Pi now has a recovery check, like every harness. A reset
  # lifts a hold only through a trial on the serving account at a reset the
  # provider stated; any other reset asks for the check, and the check's result
  # lifts the hold. Here the check's transport is replaced by its recorded
  # outcome, committed through the real scheduler and result path (Pi's real
  # recovery launch is covered further down).
  for harness <- ["pi"] do
    test "with every #{harness} account out, the first reset or the recovery check it asks " <>
           "for puts the held message on the account with room",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")

      # The account that runs out first has room again first.
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "12min", "12m"))
      run_out!(ctx, login_of(ctx, harness, second), account_out(harness, "3 days", "72h"))
      held = hold!(ctx, harness, one, two)
      assert [first, later] = Enum.map([shared, second], &standing_limit(ctx, &1))
      assert first["resetAt"] < later["resetAt"]

      # A trial is admitted at the reset only if that account is serving;
      # otherwise the reset asks for the check.
      has_room!(ctx, harness, shared)
      reach_reset!(ctx, first, :any)
      lift_by_check!(ctx, harness, shared, [one, two], &(&1["accountId"] in [shared, nil]))
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, shared]
      assert_delivered(ctx, one, shared)
      refute fenced?(ctx, harness)
    end

    test "a #{harness} account read as out, and so never tried, gets no reset of its own; the " <>
           "hold's check finds it fresh and the held message runs there",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      read_as_out!(ctx, second, System.system_time(:millisecond) + 12 * 60_000)
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "3 days", "72h"))
      held = hold!(ctx, harness, one, two)
      assert prompted_by(ctx, "LIMITED") == [login_of(ctx, harness, shared)]

      # With a recovery check, a reading schedules no reset for the account.
      assert Enum.filter(ProviderAccounts.limits(ctx.db, second), &is_nil(&1["clearedAt"])) == []

      [%{id: hold_id}] = HarnessHealth.active(ctx.db)

      assert {:released, _} =
               run_cycle!(ctx, hold_id, second, fn route ->
                 if route["accountId"] == second, do: "succeeded", else: "failed"
               end)

      for key <- [one, two], do: :ok = LaneManager.ensure_lane(ctx.lane_manager, key)
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, second]
      assert_delivered(ctx, one, second)
      refute fenced?(ctx, harness)
    end

    test "a #{harness} hold with no stated reset is not lifted at the one Tightbeam assumed; " <>
           "the check it asks for lifts it",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, nil, nil))
      held = hold!(ctx, harness, one, two)

      assert %{"resetSource" => "assumed"} = limit = standing_limit(ctx, shared)
      has_room!(ctx, harness, shared)
      reach_reset!(ctx, limit)
      assert fenced?(ctx, harness)
      assert recovery_due(ctx, shared) != []
      refute_receive {:turn_terminal, ^two, ^held}, 300

      lift_by_check!(ctx, harness, shared, [two], fn _ -> true end)
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, shared]
      refute fenced?(ctx, harness)
    end

    test "a #{harness} reset trial that fails for another reason parks the route; " <>
           "its check then admits the next message",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "12min", "12m"))
      held = hold!(ctx, harness, one, two)

      run_out!(ctx, login_of(ctx, harness, shared), %{code: -32_603, message: "boom", data: %{}})
      reach_reset!(ctx, standing_limit(ctx, shared))
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert ["failed", _error, ^shared] = turn(ctx.db, held)

      # The trial's failure is not proof of room: the route is parked again and
      # the account's check asked for.
      wait_until(fn -> fenced?(ctx, harness) end)
      assert recovery_due(ctx, shared) != []

      has_room!(ctx, harness, shared)
      next = send_message(ctx, two, "NEXT")
      refute_receive {:turn_terminal, ^two, ^next}, 300
      lift_by_check!(ctx, harness, shared, [two], fn _ -> true end)
      assert_receive {:turn_terminal, ^two, ^next}, 10_000
      assert turn(ctx.db, next) == ["delivered", nil, shared]
    end

    test "with switching off, another #{harness} account's reset does not lift the hold", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two, pinned] = sessions!(ctx, harness, 3)
      assert %{ok: true} = tune_account(ctx, pinned, second)
      run_out!(ctx, login_of(ctx, harness, second), account_out(harness, "12min", "12m"))
      out = send_message(ctx, pinned, "PINNED_LIMITED")
      assert_receive {:turn_terminal, ^pinned, ^out}, 10_000
      limit = standing_limit(ctx, second)

      # The serving account's own hold: its provider's answer, met by two sessions.
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "3 days", "72h"))
      for key <- [one, two], do: send_message(ctx, key, "LIMITED")
      wait_until(fn -> fenced?(ctx, harness) end)

      has_room!(ctx, harness, second)
      reach_reset!(ctx, limit, :any)
      assert fenced?(ctx, harness)
      assert %{"accountId" => ^shared} = ProviderAccounts.serving(ctx.db, harness, @host)
    end

    test "a #{harness} hold outlives switching being turned off; its own account's check, " <>
           "not another account's reset, lifts it",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "12min", "12m"))
      run_out!(ctx, login_of(ctx, harness, second), account_out(harness, nil, nil))
      held = hold!(ctx, harness, one, two)
      [first, later] = Enum.map([shared, second], &standing_limit(ctx, &1))
      assert %{value: %{^harness => "off"}} = set_switching(ctx, harness, "off")

      reach_reset!(ctx, first, :any)
      assert fenced?(ctx, harness)
      has_room!(ctx, harness, second)
      reach_reset!(ctx, later)
      assert fenced?(ctx, harness)

      lift_by_check!(ctx, harness, second, [two], &(&1["accountId"] == second))
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, second]
    end

    test "a #{harness} hold whose engines are still closing at the reset is not tried; the " <>
           "check it asks for lifts it once they have closed",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [one, two] = sessions!(ctx, harness, 2)
      assert %{value: %{^harness => "on"}} = set_switching(ctx, harness, "on")
      {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
      run_out!(ctx, login_of(ctx, harness, shared), account_out(harness, "12min", "12m"))
      held = hold!(ctx, harness, one, two)
      has_room!(ctx, harness, shared)

      closing = fn pending ->
        {:ok, _} =
          DB.query(
            ctx.db,
            "INSERT INTO harness_park_fence_owners(adapterKey,closePending) VALUES (?1,?2) " <>
              "ON CONFLICT(adapterKey) DO UPDATE SET closePending=excluded.closePending",
            ["#{harness}:shared@#{@host}", pending]
          )
      end

      closing.(1)
      reach_reset!(ctx, standing_limit(ctx, shared))
      assert fenced?(ctx, harness)
      assert recovery_due(ctx, shared) != []
      refute_receive {:turn_terminal, ^two, ^held}, 300

      closing.(0)
      lift_by_check!(ctx, harness, shared, [two], fn _ -> true end)
      assert_receive {:turn_terminal, ^two, ^held}, 10_000
      assert turn(ctx.db, held) == ["delivered", nil, shared]
    end
  end

  for switching <- ["off", "on"] do
    test "a pinned account running out holds only its own session (automatic switching #{switching})",
         ctx do
      %{shared: shared, second: second} = ctx.accounts["codex"]

      if unquote(switching) == "on" do
        {:ok, _} =
          DB.transaction(ctx.db, fn txn ->
            Tightbeam.AccountSelection.set_switching_in_txn(txn, "codex", "on", false)
          end)
      end

      assert %{ok: true} = tune_account(ctx, "cx-pinned", second)
      run_out!(ctx, "codex-second", @account_out["codex"])

      limited = send_message(ctx, "cx-pinned", "PINNED_LIMITED")
      assert_receive {:turn_terminal, "cx-pinned", ^limited}, 10_000
      assert ["failed", error, ^second] = turn(ctx.db, limited)
      assert error =~ "hit your usage limit"

      # Sessions on the serving account keep running, and their turns do not
      # put the held message back on the account that ran out.
      for text <- ["FREE_AFTER_LIMIT_1", "FREE_AFTER_LIMIT_2"] do
        free = send_message(ctx, "cx-free", text)
        assert_receive {:turn_terminal, "cx-free", ^free}, 10_000
        assert turn(ctx.db, free) == ["delivered", nil, shared]
      end

      refute_receive {:turn_terminal, "cx-pinned", _}, 1_000
      assert prompted_by(ctx, "PINNED_LIMITED") == ["codex-second"]
      assert %{id: ^second, pinned: true} = listed_account(ctx, "cx-pinned")

      if unquote(switching) == "off" do
        # Pinning the session elsewhere runs the held message there.
        assert %{ok: true} = tune_account(ctx, "cx-pinned", shared)
      else
        # The account's limit clearing runs the held message on it again.
        File.rm!(quota_file(ctx, "codex-second"))
        [limit] = Enum.filter(ProviderAccounts.limits(ctx.db, second), &is_nil(&1["clearedAt"]))

        {:ok, :ok} =
          DB.transaction(
            ctx.db,
            &Tightbeam.AccountSelection.clear_limit_in_txn(
              &1,
              limit["id"],
              System.system_time(:millisecond),
              "reset_passed"
            )
          )

        :ok = LaneManager.ensure_lane(ctx.lane_manager, "cx-pinned")
      end

      assert_receive {:turn_terminal, "cx-pinned", redelivered}, 10_000
      assert redelivered != limited
      expected = if unquote(switching) == "off", do: shared, else: second
      assert turn(ctx.db, redelivered) == ["delivered", nil, expected]

      assert List.last(prompted_by(ctx, "PINNED_LIMITED")) ==
               if(unquote(switching) == "off", do: "codex-shared", else: "codex-second")
    end
  end

  for harness <- Map.keys(@harnesses) do
    test "a session moved to #{harness} starts on the account its turns use", ctx do
      harness = unquote(harness)
      {key, %{second: second}} = moved_session!(ctx, harness)

      assert ProviderAccounts.pointer_account(ctx.db, key) == second
      conversation = Org.current_pointer(ctx.db, key).harness_session_id
      assert_first_message(ctx, harness, key, second)

      # The conversation the move created is the one that answers.
      assert [%{"sessionId" => ^conversation}] = prompts(ctx, "AFTER_MOVE")
      assert [_] = calls(ctx, "session/new", login_of(ctx, harness, second))
      assert calls(ctx, "session/load", login_of(ctx, harness, second)) == []
    end

    test "a session moved to #{harness} answers when its engine restarts before the first turn",
         ctx do
      harness = unquote(harness)
      {key, %{second: second}} = moved_session!(ctx, harness)
      ctx.restart_engines.()
      assert_first_message(ctx, harness, key, second)
      assert_goes_on(ctx, harness, key, second)
    end

    test "a session moved to #{harness} answers when the account changes before the first turn",
         ctx do
      harness = unquote(harness)
      {key, %{shared: shared}} = moved_session!(ctx, harness)
      use_account(ctx.db, harness, shared)
      assert_first_message(ctx, harness, key, shared)
      assert_goes_on(ctx, harness, key, shared)
    end

    test "a session an earlier version left unable to load on #{harness} recovers on its next message",
         ctx do
      harness = unquote(harness)
      {key, %{shared: shared, second: second}} = moved_session!(ctx, harness)

      # Earlier versions created the conversation on the shared login's engine
      # and recorded no account for it.
      {:ok, _} = DB.query(ctx.db, "DELETE FROM account_pointer_residency", [])
      gone = "created-on-#{shared}"

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE harness_pointers SET harnessSessionId=?2 WHERE id=(SELECT MAX(id) FROM harness_pointers WHERE sessionKey=?1)",
          [key, gone]
        )

      assert_first_message(ctx, harness, key, second)

      assert Enum.any?(
               calls(ctx, "session/load", login_of(ctx, harness, second)),
               &(&1["sessionId"] == gone)
             )

      assert_goes_on(ctx, harness, key, second)
    end

    test "a conversation #{harness} no longer has is replaced, with the session's history", ctx do
      harness = unquote(harness)
      %{second: second} = ctx.accounts[harness]
      use_account(ctx.db, harness, second)
      [key] = sessions!(ctx, harness, 1)
      lost = start_conversation(ctx, key, second, login_of(ctx, harness, second))

      File.rm!(Path.join(ctx.store_dir, Base.encode16(:crypto.hash(:sha256, lost), case: :lower)))
      ctx.restart_engines.()

      seq = send_message(ctx, key, "AFTER_LOSS")
      assert_receive {:turn_terminal, ^key, ^seq}, 10_000
      assert turn(ctx.db, seq) == ["delivered", nil, second]
      assert [%{"sessionId" => fresh, "prompt" => prompt}] = prompts(ctx, "AFTER_LOSS")
      assert fresh != lost
      assert prompt =~ "BEFORE_LIMIT #{key}"
      assert Org.current_pointer(ctx.db, key).reason == "fallback"
      assert_goes_on(ctx, harness, key, second)
    end

    test "another failure to load on #{harness} keeps the conversation", ctx do
      harness = unquote(harness)
      %{second: second} = ctx.accounts[harness]
      use_account(ctx.db, harness, second)
      [key] = sessions!(ctx, harness, 1)
      conversation = start_conversation(ctx, key, second, login_of(ctx, harness, second))
      pointer = Org.current_pointer(ctx.db, key)
      created = length(calls(ctx, "session/new", login_of(ctx, harness, second)))

      ctx.restart_engines.()
      fault = Path.join(ctx.store_dir, "load-fault.json")

      File.write!(
        fault,
        JSON.encode!(%{
          error: %{
            code: -32_603,
            message: "Internal error",
            data: %{details: "request timed out"}
          }
        })
      )

      failed = send_message(ctx, key, "DURING_FAULT")
      assert_receive {:turn_terminal, ^key, ^failed}, 10_000
      assert ["failed", _error, ^second] = turn(ctx.db, failed)
      assert prompts(ctx, "DURING_FAULT") == []
      assert Org.current_pointer(ctx.db, key) == pointer

      File.rm!(fault)
      seq = send_message(ctx, key, "AFTER_FAULT")
      assert_receive {:turn_terminal, ^key, ^seq}, 10_000
      assert [%{"sessionId" => ^conversation}] = prompts(ctx, "AFTER_FAULT")
      assert length(calls(ctx, "session/new", login_of(ctx, harness, second))) == created
    end
  end

  test "a harness that says a conversation is missing only once keeps it", ctx do
    %{second: second} = ctx.accounts["claude"]
    use_account(ctx.db, "claude", second)
    [key] = sessions!(ctx, "claude", 1)
    conversation = start_conversation(ctx, key, second, "claude-second")
    ctx.restart_engines.()

    # Claude's adapter answers this when its program dies while starting.
    File.write!(
      Path.join(ctx.store_dir, "load-fault.json"),
      JSON.encode!(%{once: true, error: @conversation_missing["claude"]})
    )

    seq = send_message(ctx, key, "AFTER_CRASH")
    assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    assert turn(ctx.db, seq) == ["delivered", nil, second]
    assert [%{"sessionId" => ^conversation}] = prompts(ctx, "AFTER_CRASH")
  end

  @tag handoff_in_prompt: false
  test "with the handoff in the session's guidance, a replaced conversation receives it there",
       ctx do
    {key, %{second: second}} = moved_session!(ctx, "claude")
    ctx.restart_engines.()
    seq = send_message(ctx, key, "AFTER_MOVE")
    assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    assert turn(ctx.db, seq) == ["delivered", nil, second]
    assert [_] = prompts(ctx, "AFTER_MOVE")
    assert %{"meta" => meta} = List.last(calls(ctx, "session/new", "claude-second"))
    assert meta =~ "BEFORE_LIMIT #{key}"
  end

  test "a cancel reaches the account the session runs on", ctx do
    %{second: second} = ctx.accounts["claude"]
    use_account(ctx.db, "claude", second)
    [key] = sessions!(ctx, "claude", 1)
    conversation = start_conversation(ctx, key, second, "claude-second")
    run_out!(ctx, "claude-second", @account_out["claude"])

    seq = send_message(ctx, key, "SLOW")
    wait_until(fn -> prompts(ctx, "SLOW") != [] end)

    assert %{ok: true} =
             ctx.handlers["cancel"].(%{origin: "user:#{@user}", session_key: key, params: %{}})

    assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    wait_until(fn -> calls(ctx, "session/cancel", "claude-second") != [] end)

    assert Enum.all?(
             calls(ctx, "session/cancel", "claude-second"),
             &(&1["sessionId"] == conversation)
           )

    assert calls(ctx, "session/cancel", "claude-shared") == []
  end

  test "reading a session's status opens its conversation on the account it runs on", ctx do
    %{second: second} = ctx.accounts["claude"]
    use_account(ctx.db, "claude", second)
    [key] = sessions!(ctx, "claude", 1)
    conversation = start_conversation(ctx, key, second, "claude-second")
    ctx.restart_engines.()

    assert %{} = ctx.session_status.(key)

    assert [%{"sessionId" => ^conversation}] = calls(ctx, "session/load", "claude-second")
    assert calls(ctx, "session/load", "claude-shared") == []
    assert ProviderAccounts.pointer_account(ctx.db, key) == second
  end

  for harness <- Map.keys(@harnesses), action <- ["restart", "resume"] do
    test "assignment repair's #{action} restarts the #{harness} engine of the session's account",
         ctx do
      harness = unquote(harness)
      %{second: second} = ctx.accounts[harness]
      use_account(ctx.db, harness, second)
      [key] = sessions!(ctx, harness, 1)
      login = login_of(ctx, harness, second)
      conversation = start_conversation(ctx, key, second, login)

      assert_repaired(ctx, harness, key, second, unquote(action))
      assert [%{"sessionId" => ^conversation, "login" => ^login}] = prompts(ctx, "REPAIR_ME")
    end
  end

  test "assignment repair restarts the account's engine before the session has a conversation",
       ctx do
    %{second: second} = ctx.accounts["claude"]
    use_account(ctx.db, "claude", second)
    [key] = sessions!(ctx, "claude", 1)
    assert_repaired(ctx, "claude", key, second, "restart")
    assert [%{"login" => "claude-second"}] = prompts(ctx, "REPAIR_ME")
  end

  for harness <- Map.keys(@harnesses) do
    test "retiring a #{harness} session closes its conversation on its account's engine", ctx do
      harness = unquote(harness)
      %{second: second} = ctx.accounts[harness]
      use_account(ctx.db, harness, second)
      [retired, kept] = sessions!(ctx, harness, 2)
      login = login_of(ctx, harness, second)
      conversation = start_conversation(ctx, retired, second, login)
      start_conversation(ctx, kept, second, login)

      retire!(ctx, retired)
      assert [%{"sessionId" => ^conversation, "login" => ^login}] = closes(ctx)

      # The account's engine keeps serving the other session.
      refute engine_key(ctx, harness, second) in ctx.closed_engines.()
      assert_goes_on(ctx, harness, kept, second)
      assert calls(ctx, "session/load", login) == []

      # With no session left on the harness, its engine is closed too.
      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE sessions SET state='retired' WHERE harness=?1 AND sessionKey<>?2",
          [harness, kept]
        )

      retire!(ctx, kept)
      assert [_, %{"login" => ^login}] = closes(ctx)
      assert engine_key(ctx, harness, second) in ctx.closed_engines.()
    end
  end

  for harness <- Map.keys(@harnesses) do
    test "a #{harness} conversation is closed on the account it leaves, however the account changes",
         ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [key, stays] = sessions!(ctx, harness, 2)
      conversation = start_conversation(ctx, key, shared, login_of(ctx, harness, shared))
      assert %{ok: true} = tune_account(ctx, stays, shared)

      for session <- [key, stays] do
        seq = send_message(ctx, session, "BACKGROUND #{session}")
        assert_receive {:turn_terminal, ^session, ^seq}, 10_000
      end

      use_account(ctx.db, harness, second)
      assert_left(ctx, harness, key, conversation, "SERVING", shared, second)

      # The old copy's background task ended with it. The session that stayed
      # shows that one left open does start a turn of its own.
      File.write!(Path.join(ctx.store_dir, "background-ends"), "")
      wait_until(fn -> own_turns(ctx) != [] end)
      Process.sleep(200)
      stayed = Org.current_pointer(ctx.db, stays).harness_session_id
      assert [%{"sessionId" => ^stayed}] = own_turns(ctx)

      assert %{ok: true} = tune_account(ctx, key, shared)
      assert_left(ctx, harness, key, conversation, "PINNED", second, shared)

      assert %{ok: true} = tune_account(ctx, key, "none")
      assert_left(ctx, harness, key, conversation, "UNPINNED", shared, second)
      assert cleanup_events(ctx) == []
    end

    test "a status read closes a #{harness} conversation on the account it leaves", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [key] = sessions!(ctx, harness, 1)
      conversation = start_conversation(ctx, key, shared, login_of(ctx, harness, shared))
      # Residency is what a failed model change leaves unknown: the engine still
      # has the conversation, and the next status read opens it again.
      {:ok, old, _} = Tightbeam.AdapterCoordinator.adapter_for(shared_key(ctx, key))
      :ok = Adapter.forget_model_residency(old, conversation)
      use_account(ctx.db, harness, second)

      before = length(captured(ctx))
      assert %{} = ctx.session_status.(key)
      assert_closed_first(ctx, harness, key, conversation, before, shared, second)
      assert ProviderAccounts.pointer_account(ctx.db, key) == second
    end

    test "a model change closes a #{harness} conversation on the account it leaves", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [key] = sessions!(ctx, harness, 1)
      conversation = start_conversation(ctx, key, shared, login_of(ctx, harness, shared))
      use_account(ctx.db, harness, second)

      before = length(captured(ctx))

      assert %{accepted: true} =
               ctx.handlers["tune"].(%{
                 origin: "user:#{@user}",
                 session_key: key,
                 params: %{setting: "set_model", model: @harnesses[harness].model}
               })

      assert_closed_first(ctx, harness, key, conversation, before, shared, second)
      assert ProviderAccounts.pointer_account(ctx.db, key) == second
      assert_goes_on(ctx, harness, key, second)
      assert length(calls(ctx, "session/load", login_of(ctx, harness, second))) == 1
    end

    test "an engine that is down is not started to close a #{harness} conversation", ctx do
      harness = unquote(harness)
      %{shared: shared, second: second} = ctx.accounts[harness]
      [key] = sessions!(ctx, harness, 1)
      start_conversation(ctx, key, shared, login_of(ctx, harness, shared))
      ctx.restart_engines.()
      use_account(ctx.db, harness, second)

      assert_goes_on(ctx, harness, key, second)
      refute shared_key(ctx, key) in ctx.running_engines.()
      assert closes(ctx) == []
      assert cleanup_events(ctx) == []
    end
  end

  test "a close that fails does not hold the message and is recorded", ctx do
    %{shared: shared, second: second} = ctx.accounts["claude"]
    [key] = sessions!(ctx, "claude", 1)
    conversation = start_conversation(ctx, key, shared, "claude-shared")
    File.write!(Path.join(ctx.store_dir, "close-fault"), "")
    use_account(ctx.db, "claude", second)

    assert_goes_on(ctx, "claude", key, second)
    assert [%{"login" => "claude-shared"}] = closes(ctx)
    assert [[^conversation, detail]] = cleanup_events(ctx)
    assert detail =~ "close failed"
  end

  test "a conversation is closed on the host it leaves", ctx do
    [key] = sessions!(ctx, "codex", 1)
    Org.set_host(ctx.db, key, "oldhost")
    model = Model.new(@harnesses["codex"].model)
    {:ok, old, _} = Tightbeam.AdapterCoordinator.adapter_for({:codex, "shared", "oldhost"})
    {:ok, conversation} = Adapter.new_session(old, model, System.tmp_dir!(), [], "")
    {:ok, _} = Adapter.prompt(old, conversation, "BACKGROUND")
    Org.append_pointer(ctx.db, key, conversation, "created")
    Org.set_host(ctx.db, key, @host)

    before = length(captured(ctx))
    assert_goes_on(ctx, "codex", key, ctx.accounts["codex"].shared)

    assert [
             %{
               "method" => "session/close",
               "login" => "codex-shared on oldhost",
               "sessionId" => ^conversation
             },
             %{
               "method" => "session/load",
               "login" => "codex-shared",
               "sessionId" => ^conversation
             }
           ] = moves(ctx, before)

    File.write!(Path.join(ctx.store_dir, "background-ends"), "")
    Process.sleep(200)
    assert own_turns(ctx) == []
  end

  test "an account on another harness cannot be pinned", ctx do
    %{second: claude_second} = ctx.accounts["claude"]

    assert %{code: "account_route_mismatch"} = tune_account(ctx, "cx-pinned", claude_second)
    assert %{code: "unknown_account"} = tune_account(ctx, "cx-pinned", "acct_missing")
    assert %{pinned: false} = listed_account(ctx, "cx-pinned")
  end

  # Usage-limit holds opened only by a switch compactor's quota refusal.
  #
  # The producer is the real runtime compactor plan and handoff builder, with the
  # compactor's request answered by the Codex usage-limit error the existing
  # switch-context tests use. Recovery runs the real scheduler and result path:
  # cycles are started from the hold's schedule, their routes come from
  # `cycle_routes_in_txn`, and each outcome is committed through
  # `record_result_in_txn`. Only the Codex probe transport (its CLI) is replaced
  # by the recorded outcome; that transport is covered elsewhere.
  test "a compactor's quota refusal on a pinned added account holds Codex on that route; " <>
         "limited and inconclusive checks keep it despite room; its own fresh check clears it",
       ctx do
    %{shared: shared, second: second} = ctx.accounts["codex"]
    {hold_id, route} = compaction_hold!(ctx, second)

    # The hold is shared-only (docs/harness-adapter-seam-coverage.md): it fences
    # the shared login's route and parks no added account's engine. The session
    # pinned to the added account keeps running there; the shared login's
    # session waits.
    assert fenced?(ctx, "codex")
    added_key = {@harnesses["codex"].atom, route["sharedAccount"], @host}
    refute HarnessProcess.fenced?(ctx.db, added_key)
    ran_pinned = send_message(ctx, "cx-pinned", "PINNED_DURING_HOLD")
    assert_receive {:turn_terminal, "cx-pinned", ^ran_pinned}, 10_000
    assert turn(ctx.db, ran_pinned) == ["delivered", nil, second]
    held_free = send_message(ctx, "cx-free", "HELD_FREE")
    refute_receive {:turn_terminal, "cx-free", ^held_free}, 500

    # A current usage reading says the account has room. It is not evidence.
    now = System.system_time(:millisecond)

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO capacity_windows (accountId, windowId, windowScope, usedPercent, resetAt, " <>
          "observedAt, readAttemptAt, freshness) VALUES (?1,'primary','account',1,?2,?3,?3,'current')",
        [second, now + 3_600_000, now]
      )

    for outcome <- ["failed", "inconclusive"] do
      assert :ok =
               run_cycle!(ctx, hold_id, second, fn checked ->
                 assert checked == route
                 outcome
               end)

      assert hold_state(ctx, hold_id) == "open"
      assert fenced?(ctx, "codex")
      assert recovery_due(ctx, second) == []
    end

    assert prompts(ctx, "HELD_FREE") == []

    # The account's own fresh check clears its hold, and the due row the probe
    # request stored for it.
    assert {:released, %{harness: "codex", host: @host}} =
             run_cycle!(ctx, hold_id, second, fn checked ->
               assert recovery_due(ctx, second) != []
               assert checked == route
               "succeeded"
             end)

    assert hold_state(ctx, hold_id) == "resolved"
    assert recovery_due(ctx, second) == []
    refute fenced?(ctx, "codex")

    # No other account proved recovery, and the held session runs through
    # ordinary admission on its own account.
    assert checked_accounts(ctx, hold_id) == [second]

    :ok = LaneManager.ensure_lane(ctx.lane_manager, "cx-free")
    assert_receive {:turn_terminal, "cx-free", ^held_free}, 10_000
    assert turn(ctx.db, held_free) == ["delivered", nil, shared]
    assert HarnessHealth.active(ctx.db) == []
  end

  test "a compaction hold whose login is signed in again is never cleared by the old login's " <>
         "check; the sign-in renewal's fresh check clears it",
       ctx do
    %{shared: shared, second: second} = ctx.accounts["codex"]
    {hold_id, route} = compaction_hold!(ctx, second)
    # The shared-only hold's waiting session is the shared login's.
    held = send_message(ctx, "cx-free", "HELD_FREE")
    refute_receive {:turn_terminal, "cx-free", ^held}, 500

    # A check starts on the recorded login version; the login is signed in again
    # before it finishes, and that old check then succeeds.
    cycle = due_cycle!(ctx, hold_id, second)
    checks = start_checks!(ctx, hold_id, cycle)
    assert Enum.map(checks, &elem(&1, 1)) == [route]

    {:ok, :ok} =
      ProviderAccounts.mark_signed_in(ctx.db, second, %{"identityReason" => "not_checked"})

    %{"rowVersion" => renewed_version} = ProviderAccounts.get(ctx.db, second)
    assert renewed_version > route["accountVersion"]

    assert :ok = finish_checks!(ctx, hold_id, cycle, checks, fn _ -> "succeeded" end)
    assert hold_state(ctx, hold_id) == "open"
    assert fenced?(ctx, "codex")
    refute_receive {:turn_terminal, "cx-free", ^held}, 200

    # The supported return path is the sign-in renewal notification (sent in
    # production by the capacity service and model catalog). It renews the same
    # account's route at its new version, model unchanged, and asks for a check.
    :ok = RecoverySchedule.sign_in_renewed(ctx.db, ProviderAccounts.get(ctx.db, second))

    {:ok, %{"routes" => [renewed]}} =
      DB.transaction(ctx.db, &Snapshot.harness_health_hold(&1, hold_id))

    assert %{
             "accountId" => ^second,
             "model" => "gpt-6-luna",
             "accountVersion" => ^renewed_version
           } = renewed

    assert renewed["sharedAccount"] == route["sharedAccount"]

    assert {:ok, [_ | _]} =
             DB.query(
               ctx.db,
               "SELECT id FROM lifecycle_events WHERE kind='harness_health_recovery_route_renewed' AND subject=?1",
               [hold_id]
             )

    assert {:released, _} =
             run_cycle!(ctx, hold_id, nil, fn checked ->
               assert checked["accountVersion"] == renewed_version
               "succeeded"
             end)

    assert hold_state(ctx, hold_id) == "resolved"
    :ok = LaneManager.ensure_lane(ctx.lane_manager, "cx-free")
    assert_receive {:turn_terminal, "cx-free", ^held}, 10_000
    assert turn(ctx.db, held) == ["delivered", nil, shared]
  end

  # The gateway's own onboarding of the managed shared Codex login: the admin
  # "onboard" call's begin and finish phases on the real Credentials server. The
  # vendor's device-code sign-in is replaced by writing its auth.json into the
  # login home the ceremony hands out, and the host identity helper is answered
  # by a stub. Distinct from the background renewal the test above notifies.
  test "signing the managed shared Codex login in again through onboarding renews its " <>
         "compaction hold's route; the old check never lifts it and the fresh one admits",
       ctx do
    %{shared: shared} = ctx.accounts["codex"]
    {hold_id, route} = compaction_hold!(ctx, shared)
    held = send_message(ctx, "cx-free", "HELD_FREE")
    refute_receive {:turn_terminal, "cx-free", ^held}, 500

    # A check starts on the recorded login version.
    cycle = due_cycle!(ctx, hold_id, shared)
    checks = start_checks!(ctx, hold_id, cycle)
    assert Enum.map(checks, &elem(&1, 1)) == [route]

    # The shared login is signed in again through the gateway.
    assert %{status: "onboarded"} = onboard_shared_codex!(ctx)
    %{"rowVersion" => newer} = ProviderAccounts.get(ctx.db, shared)
    assert newer > route["accountVersion"]

    # Onboarding itself renewed the same account's route at the new version.
    {:ok, %{"routes" => [renewed]}} =
      DB.transaction(ctx.db, &Snapshot.harness_health_hold(&1, hold_id))

    assert Map.drop(renewed, ["accountVersion", "servingRevision"]) ==
             Map.drop(route, ["accountVersion", "servingRevision"])

    assert renewed["accountVersion"] == newer

    # The check that started before the sign-in succeeds, and is not accepted.
    finish_checks!(ctx, hold_id, cycle, checks, fn _ -> "succeeded" end)
    assert hold_state(ctx, hold_id) == "open"
    assert fenced?(ctx, "codex")
    refute_receive {:turn_terminal, "cx-free", ^held}, 200

    # The renewed route's fresh check lifts the hold, and the held turn runs
    # through ordinary admission on the shared login.
    assert {:released, %{harness: "codex"}} =
             run_cycle!(ctx, hold_id, shared, fn checked ->
               assert checked["accountVersion"] == newer
               "succeeded"
             end)

    assert hold_state(ctx, hold_id) == "resolved"
    :ok = LaneManager.ensure_lane(ctx.lane_manager, "cx-free")
    assert_receive {:turn_terminal, "cx-free", ^held}, 10_000
    assert turn(ctx.db, held) == ["delivered", nil, shared]
  end

  # Pi now has a recovery check, so its assumed reset does not lift the hold; it
  # asks for the check. The check below is the real scheduler launching Pi's
  # recovery adapter through ordinary placement (AcpRecovery); the adapter is
  # this file's scripted ACP engine, run as the installed pi-acp with the login
  # home Placement gives it.
  test "at a Pi hold's assumed reset Pi's own check runs; quota and " <>
         "unknown answers keep the hold and a fresh answer admits the held message",
       ctx do
    %{shared: shared, second: second} = ctx.accounts["pi"]
    login = login_of(ctx, "pi", shared)
    pi_recovery_adapter!(ctx)
    [one, two] = sessions!(ctx, "pi", 2)
    assert %{value: %{"pi" => "on"}} = set_switching(ctx, "pi", "on")
    {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
    run_out!(ctx, login, account_out("pi", nil, nil))
    held = hold!(ctx, "pi", one, two)
    [%{id: hold_id}] = HarnessHealth.active(ctx.db)

    assert %{"resetSource" => "assumed"} = limit = standing_limit(ctx, shared)
    reach_reset!(ctx, limit, :any)
    :ok = LaneManager.ensure_lane(ctx.lane_manager, two)

    # Still out at the assumed reset: the hold is not lifted by the reset alone,
    # and Pi's recovery check meets the same refusal.
    assert hold_open?(ctx)
    scheduled_pi_check!(ctx, hold_id, shared, "failed")
    assert hold_open?(ctx)

    # Room again, but the engine answers something other than the requested
    # reply: inconclusive, and the hold stays.
    has_room!(ctx, "pi", shared)
    File.write!(Path.join(ctx.store_dir, "recovery-reply"), "maybe")
    scheduled_pi_check!(ctx, hold_id, shared, "inconclusive")
    assert hold_open?(ctx)
    assert latest_turn(ctx, two, "HELD") |> hd() != "delivered"

    # A fresh requested answer on the held model lifts the hold, and the held
    # message runs through ordinary admission on the account.
    File.rm!(Path.join(ctx.store_dir, "recovery-reply"))
    assert fence_owner(ctx, pi_fence_key()) == [0]
    scheduled_pi_check!(ctx, hold_id, shared, "succeeded")
    wait_until(fn -> not hold_open?(ctx) end)
    :ok = LaneManager.ensure_lane(ctx.lane_manager, two)

    # The held message (or, if the reset's trial was refused, its redelivery)
    # is delivered on the account.
    wait_until(fn -> hd(latest_turn(ctx, two, "HELD")) == "delivered" end)
    assert latest_turn(ctx, two, "HELD") == ["delivered", nil, shared]
    assert prompted_by(ctx, "HELD") |> List.last() == login
    _ = held

    model = @harnesses["pi"].model

    recovery_prompts =
      Enum.filter(prompts(ctx, ~s(Reply with exactly {"ok":true}.)), &(&1["login"] == login))

    assert recovery_prompts != []

    # The recovery conversation is its own and selects only the held model.
    refute Enum.any?(recovery_prompts, &(&1["sessionId"] in pointer_conversations(ctx, two)))

    for call <- calls(ctx, "session/set_config_option", login),
        call["configId"] == "model",
        do: assert(call["value"] == model)

    assert_recovery_cleaned!(ctx)
  end

  # Pi's recovery launch (AcpRecovery) run directly on the routes the scheduler
  # starts for an open Pi hold. A recovery process is admitted only for a
  # running check on its exact route, through the hold's own quota fence.
  test "Pi's recovery launch under its hold: an unoffered model is never prompted, " <>
         "a fence whose close is pending refuses it, a stalled check times out cleaned up, " <>
         "and a fresh answer passes the ordinary quota fence and lifts the hold",
       ctx do
    %{shared: shared, second: second} = ctx.accounts["pi"]
    login = login_of(ctx, "pi", shared)
    pi_recovery_adapter!(ctx)
    [one, two] = sessions!(ctx, "pi", 2)
    assert %{value: %{"pi" => "on"}} = set_switching(ctx, "pi", "on")
    {:ok, _} = ProviderAccounts.set_enabled(ctx.db, second, false)
    run_out!(ctx, login, account_out("pi", nil, nil))
    held = hold!(ctx, "pi", one, two)
    [%{id: hold_id}] = HarnessHealth.active(ctx.db)
    has_room!(ctx, "pi", shared)

    # The hold's fence is an ordinary quota fence: owned, with no close pending.
    fence = pi_fence_key()
    assert fence_owner(ctx, fence) == [0]

    recovery = ~s(Reply with exactly {"ok":true}.)
    asked = fn -> length(prompts(ctx, recovery)) end
    probe = &Tightbeam.Harness.RecoveryProbe.run_route(ctx.base, ctx.db, &1, &2)

    cycle = due_cycle!(ctx, hold_id, shared)
    [{_key, route}] = checks = start_checks!(ctx, hold_id, cycle)
    assert route["model"] == @harnesses["pi"].model

    # A model the engine does not offer, under its own running check: never prompted.
    unoffered = Map.put(route, "model", "opencode-go/not-offered")
    unoffered_key = running_check!(ctx, hold_id, cycle, unoffered)
    before = asked.()
    assert {outcome, _} = probe.(unoffered, 15_000)
    assert outcome in [:inconclusive, :failed]
    assert asked.() == before
    assert_recovery_cleaned!(ctx)

    finish_checks!(ctx, hold_id, cycle, [{unoffered_key, unoffered}], fn _ ->
      to_string(outcome)
    end)

    assert hold_open?(ctx)

    # While a close is pending on the fence, the recovery launch is refused.
    set_close_pending!(ctx, fence, 1)
    assert {refused, _} = probe.(route, 15_000)
    refute refused == :succeeded
    assert asked.() == before
    set_close_pending!(ctx, fence, 0)
    assert_recovery_cleaned!(ctx)

    # A stalled engine: the check ends at its deadline, inconclusive, with its
    # owned process and workspace cleaned up. The hold stays.
    File.write!(Path.join(ctx.store_dir, "recovery-hang"), "")
    started = System.monotonic_time(:millisecond)
    assert {:inconclusive, _} = probe.(route, 3_000)
    assert System.monotonic_time(:millisecond) - started < 15_000
    assert asked.() == before + 1
    assert_recovery_cleaned!(ctx)
    File.rm!(Path.join(ctx.store_dir, "recovery-hang"))
    assert :ok = finish_checks!(ctx, hold_id, cycle, checks, fn _ -> "inconclusive" end)
    assert hold_open?(ctx)
    assert fence_owner(ctx, fence) == [0]

    # A fresh answer on the held model passes the ordinary quota fence, and its
    # result lifts the hold; the held message runs through ordinary admission.
    cycle = due_cycle!(ctx, hold_id, shared)
    [{_key, route}] = checks = start_checks!(ctx, hold_id, cycle)
    assert {:succeeded, nil} = probe.(route, 15_000)
    assert asked.() == before + 2
    assert_recovery_cleaned!(ctx)

    assert {:released, %{harness: "pi"}} =
             finish_checks!(ctx, hold_id, cycle, checks, fn _ -> "succeeded" end)

    refute hold_open?(ctx)
    :ok = LaneManager.ensure_lane(ctx.lane_manager, two)
    assert_receive {:turn_terminal, ^two, ^held}, 10_000
    assert turn(ctx.db, held) == ["delivered", nil, shared]

    for call <- calls(ctx, "session/set_config_option", login),
        call["configId"] == "model",
        do: assert(call["value"] in [@harnesses["pi"].model, "opencode-go/not-offered"])
  end

  @route_fields ~w(harness host sharedAccount model accountId accountVersion servingRevision)

  # Pins cx-pinned to `account` (when it is not the shared login), runs one turn
  # there, then has the runtime compactor plan compact a Sol handoff for that
  # session with its Codex compactor refused as out of usage. Returns the hold
  # and its one route.
  defp compaction_hold!(ctx, account) do
    if account != ctx.accounts["codex"].shared,
      do: assert(%{ok: true} = tune_account(ctx, "cx-pinned", account))

    first = send_message(ctx, "cx-pinned", "BEFORE_COMPACTION")
    assert_receive {:turn_terminal, "cx-pinned", ^first}, 10_000
    assert turn(ctx.db, first) == ["delivered", nil, account]

    # Nothing else is holding Codex: no incident, route park or account limit.
    assert HarnessHealth.active(ctx.db) == []
    assert route_parks(ctx) == []
    assert Enum.filter(ProviderAccounts.limits(ctx.db, account), &is_nil(&1["clearedAt"])) == []

    owner = self()

    catalog =
      start_supervised!(
        {CompactorCatalog,
         %{
           "codex" =>
             {[
                %{
                  family: "gpt-6-luna",
                  context: nil,
                  efforts: ["low"],
                  provider: :openai,
                  max_input_tokens: 272_000
                }
              ], :fresh}
         }}
      )

    config = %{
      base_dir: ctx.base,
      model_catalog: catalog,
      harness_switch_context: Application.fetch_env!(:tightbeam, :harness_switch_context),
      provider_accounts_enabled: true,
      harness_switch_credential_status: fn _, _ -> :onboarded end,
      # Only the Codex compactor makes the synthetic quota claim; any later
      # configured compactor the plan fails over to just fails, claiming nothing.
      harness_switch_compactor_call: fn compactor, _input, _instructions ->
        send(owner, {:compactor_called, compactor.model, Map.get(compactor, :account_id)})

        if compactor.model == "gpt-6-luna" do
          {:error, {:prompt_failed, %{"data" => %{"codexErrorInfo" => "usageLimitExceeded"}}}}
        else
          {:error, :synthetic_compactor_unavailable}
        end
      end
    }

    plan =
      HarnessSwitchContext.compactor_plan(ctx.db, config, %{
        host: @host,
        session_key: "cx-pinned"
      })

    result =
      HarnessSwitchContext.build_handoff(
        compaction_snapshot(),
        [
          %{
            id: "compaction-message-1",
            seq: 1,
            role: "user",
            sender: "User",
            content: String.duplicate("historical source detail ", 180),
            status: "delivered"
          }
        ],
        "current input marker",
        [],
        compaction_budget(2_500),
        plan
      )

    assert_received {:compactor_called, "gpt-6-luna", ^account}
    assert result.outcome == "fallback"
    # The Codex refusal opens the incident. The plan then fails over to the
    # other configured compactors; none of them is Codex or opens an incident.
    assert [%{harness: "codex", model: "gpt-6-luna", health: %{incident_id: hold_id}} | rest] =
             result.compaction_evidence.attempts

    for attempt <- rest do
      assert attempt.health == nil
      refute attempt.harness == "codex"
    end

    assert [%{id: ^hold_id}] = HarnessHealth.active(ctx.db)

    %{"slot" => slot, "rowVersion" => version} = ProviderAccounts.get(ctx.db, account)

    {:ok, hold} = DB.transaction(ctx.db, &Snapshot.harness_health_hold(&1, hold_id))

    assert %{"boundCompactionOnly" => true, "routesComplete" => true, "routes" => [route]} = hold

    assert %{
             "harness" => "codex",
             "host" => @host,
             "model" => "gpt-6-luna",
             "accountId" => ^account,
             "sharedAccount" => ^slot,
             "accountVersion" => ^version
           } = route

    assert is_integer(route["servingRevision"])

    # A shared-only park: the harness is fenced, no account route is parked.
    assert fenced?(ctx, "codex")
    assert route_parks(ctx) == []
    {hold_id, route}
  end

  defp compaction_snapshot do
    %{
      context_id: "compaction-context",
      session_key: "cx-pinned",
      source_harness: "codex",
      source_model: "gpt-6-sol",
      source_model_context: nil,
      source_pointer_id: 1,
      source_native_session_id: "compaction-native-session",
      source_cleared_through_seq: 0,
      processed_message_ids: ["compaction-message-1"],
      processed_window_count: 1,
      processed_window_truncated?: false,
      processed_window_starts_at_seq: nil,
      pending_message_ids: [],
      excluded_message_ids: [],
      excluded_window_count: 0,
      excluded_window_truncated?: false,
      excluded_window_starts_at_seq: nil,
      summary_reason: "no supported source summary content and durable coverage event"
    }
  end

  # The same synthetic destination allowance the switch-context tests use.
  defp compaction_budget(context_tokens) do
    reserve = 16_384
    limit = context_tokens + 80 + 40 + 75 + reserve

    %{
      catalog_input_limit_tokens: limit,
      selected_context_limit_tokens: limit,
      context_tokens: limit,
      identity_tokens_upper: 80,
      tool_definition_tokens_upper: 40,
      pending_input_tokens_upper: 75,
      reserve_tokens: reserve,
      catalog_key: "#{@host}|codex|gpt-6-sol",
      selected_context: "default",
      evidence: "synthetic exact catalog and serialized payload fixture",
      component_sources: %{
        catalog_input_limit_tokens: "synthetic exact catalog row",
        selected_context_limit_tokens: "synthetic context-cap catalog row",
        identity_tokens_upper: "synthetic serialized identity payload bytes",
        tool_definition_tokens_upper: "synthetic serialized tool payload bytes",
        pending_input_tokens_upper: "synthetic serialized current prompt and input frame",
        reserve_tokens: "v7 C4 shared output/protocol reserve"
      }
    }
  end

  # Asks for a probe of `account` (nil: a cycle is already scheduled), fires due
  # schedules and returns the hold's due cycle.
  defp due_cycle!(ctx, hold_id, account) do
    now = System.system_time(:millisecond)

    if account do
      {:ok, :ok} =
        DB.transaction(ctx.db, &Tightbeam.AccountSelection.request_probe_in_txn(&1, account, now))
    end

    RecoverySchedule.fire_due(ctx.db, now)

    assert {:ok, [[cycle_id]]} =
             DB.query(
               ctx.db,
               "SELECT cycleId FROM harness_health_recovery_schedules WHERE holdId=?1 AND status='due'",
               [hold_id]
             )

    cycle_id
  end

  # Starts the cycle's checks as the scheduler does: its routes and running rows.
  defp start_checks!(ctx, hold_id, cycle_id) do
    {:ok, checks} =
      DB.transaction(ctx.db, fn txn ->
        {:ok, schedule, hold} =
          RecoverySchedule.due_cycle_for_delivery_in_txn(
            txn,
            hold_id,
            cycle_id,
            System.system_time(:millisecond)
          )

        for route <- RecoveryCheck.cycle_routes_in_txn(txn, hold, cycle_id) do
          route = Map.take(route, @route_fields)
          org = hold["ownerUserId"] || "system"
          {insert_running!(txn, hold_id, cycle_id, schedule.started_at, org, route), route}
        end
      end)

    assert checks != []
    checks
  end

  # A running check row for `route` in the cycle, as the scheduler writes one.
  defp running_check!(ctx, hold_id, cycle_id, route) do
    {:ok, key} =
      DB.transaction(ctx.db, fn txn ->
        org = Snapshot.harness_health_hold(txn, hold_id)["ownerUserId"] || "system"
        insert_running!(txn, hold_id, cycle_id, System.system_time(:millisecond), org, route)
      end)

    key
  end

  defp insert_running!(txn, hold_id, cycle_id, started_at, org, route) do
    key = RecoveryCheck.route_key(route)

    DB.Txn.q(
      txn,
      """
      INSERT INTO harness_health_recovery_checks
        (holdId,cycleId,routeKey,routeJson,harness,host,sharedAccount,model,startedAt,
         finishedAt,outcome,errorExcerpt,eventId,org)
      VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,NULL,'running',NULL,?10,?11)
      """,
      [
        hold_id,
        cycle_id,
        key,
        JSON.encode!(route),
        route["harness"],
        route["host"],
        route["sharedAccount"],
        route["model"],
        started_at,
        "fixture-check:#{cycle_id}:#{key}",
        org
      ]
    )

    key
  end

  # The harness-wide quota fence a Pi hold puts on the shared login.
  defp pi_fence_key, do: "#{@harnesses["pi"].atom}:shared@#{@host}"

  defp fence_owner(ctx, fence) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT owner.closePending FROM harness_park_fences fence " <>
          "JOIN harness_park_fence_owners owner ON owner.adapterKey=fence.adapterKey " <>
          "WHERE fence.adapterKey=?1",
        [fence]
      )

    List.flatten(rows)
  end

  defp set_close_pending!(ctx, fence, value) do
    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE harness_park_fence_owners SET closePending=?2 WHERE adapterKey=?1",
        [fence, value]
      )

    assert fence_owner(ctx, fence) == [value]
  end

  # Commits each check's outcome through the real result path, and delivers a
  # release as the scheduler does. Returns the last result.
  defp finish_checks!(ctx, hold_id, cycle_id, checks, outcome_for) do
    checks
    |> Enum.map(fn {key, route} ->
      outcome = outcome_for.(route)

      {:ok, result} =
        DB.transaction(
          ctx.db,
          &RecoveryCheck.record_result_in_txn(
            &1,
            hold_id,
            cycle_id,
            key,
            outcome,
            "fixture #{outcome}",
            System.system_time(:millisecond)
          )
        )

      with {:released, release} <- result do
        Wakes.redeliver_cycle_release(ctx.db, release.correlation, release.harness, release.host)
      end

      result
    end)
    |> List.last()
  end

  defp run_cycle!(ctx, hold_id, account, outcome_for) do
    cycle_id = due_cycle!(ctx, hold_id, account)
    finish_checks!(ctx, hold_id, cycle_id, start_checks!(ctx, hold_id, cycle_id), outcome_for)
  end

  defp hold_state(ctx, hold_id) do
    {:ok, [[state]]} =
      DB.query(ctx.db, "SELECT state FROM harness_health_incidents WHERE id=?1", [hold_id])

    state
  end

  defp recovery_due(ctx, account) do
    {:ok, rows} =
      DB.query(ctx.db, "SELECT accountId FROM account_recovery_due WHERE accountId=?1", [account])

    rows
  end

  defp route_parks(ctx) do
    {:ok, rows} = DB.query(ctx.db, "SELECT adapterKey FROM account_route_parks", [])
    rows
  end

  defp checked_accounts(ctx, hold_id) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT DISTINCT json_extract(routeJson,'$.accountId') FROM harness_health_recovery_checks WHERE holdId=?1",
        [hold_id]
      )

    List.flatten(rows)
  end

  # Installs this file's scripted engine as the pi-acp program Placement
  # launches, naming its login by the login home Placement gives it.
  defp pi_recovery_adapter!(ctx) do
    adapter = Path.join([ctx.base, "adapters", "node_modules", ".bin", "pi-acp"])
    sq = &("'" <> String.replace(&1, "'", "'\\''") <> "'")

    File.write!(adapter, """
    #!/bin/sh
    export CAPTURE_PATH=#{sq.(ctx.capture_path)}
    export QUOTA_DIR=#{sq.(ctx.quota_dir)}
    export STORE_DIR=#{sq.(ctx.store_dir)}
    export MISSING=#{sq.(JSON.encode!(@conversation_missing["pi"]))}
    export MODELS=#{sq.(JSON.encode!([@harnesses["pi"].model]))}
    export STRICT_MODELS=1
    export LOGIN="$PI_CODING_AGENT_DIR"
    exec #{sq.(System.find_executable("node"))} #{sq.(ctx.fake_script)}
    """)

    File.chmod!(adapter, 0o755)

    # Launch preflight patches the installed pi-acp bundle, so install the
    # published 0.0.36 dist/index.js already patched, as a real host has it.
    bundle = Path.join([ctx.base, "adapters", "node_modules", "pi-acp", "dist", "index.js"])
    File.mkdir_p!(Path.dirname(bundle))
    File.write!(bundle, Tightbeam.Harness.Pi.patch_adapter_source(published_pi_acp_bundle()))
  end

  # pi-acp@0.0.36 dist/index.js exactly as published, from the Pi harness fixture.
  defp published_pi_acp_bundle do
    bundle =
      Path.expand("fixtures/pi_acp/pi-acp-0.0.36-dist-index.js.gz.b64", __DIR__)
      |> File.read!()
      |> String.replace(~r/\s+/u, "")
      |> Base.decode64!()
      |> :zlib.gunzip()

    assert Base.encode16(:crypto.hash(:sha256, bundle), case: :lower) ==
             "676fae42140b6e5a420e76a359f46156a9d9431c993570dbdbd7efbddbd2927c"

    bundle
  end

  defp hold_open?(ctx), do: HarnessHealth.active(ctx.db) != []

  # The admin onboarding call for the managed shared Codex login, begin and
  # finish, on a real Credentials server for this host. Returns the finish reply.
  defp onboard_shared_codex!(ctx) do
    Tightbeam.Devices.add_user(ctx.db, "synthetic-admin", true)

    # The host's identity helper for the staged auth.json; nothing else runs.
    helper = fn argv ->
      if Enum.any?(argv, &String.contains?(&1, "account-identity")),
        do: {~s({"identityReason":"not_checked"}), 0},
        else: {"", 1}
    end

    start_supervised!(
      {Tightbeam.Credentials,
       name: Tightbeam.Credentials,
       base_dir: ctx.base,
       machine: @host,
       provider_accounts_db: ctx.db,
       sh: helper,
       sh_out: helper},
      id: :shared_codex_onboarding
    )

    onboard =
      Tightbeam.Gateway.handlers(%{
        base_dir: ctx.base,
        db: ctx.db,
        provider_accounts_enabled: true,
        onboarding_lease_ms: 1_800_000
      })["onboard"]

    # Codex's subscription is the interactive staged sign-in (its device-code
    # login writes auth.json into the staged home), so no source is named.
    params = %{provider: "openai", kind: "subscription", machine: @host}

    call = %{
      origin: "user:synthetic-admin",
      principal: nil,
      params: Map.put(params, :phase, "begin")
    }

    assert %{status: "ready", staging_path: home, lease_id: lease} = onboard.(call)

    File.write!(
      Path.join(home, "auth.json"),
      JSON.encode!(%{tokens: %{account_id: "synthetic-shared", access_token: "synthetic"}})
    )

    onboard.(%{call | params: Map.merge(params, %{phase: "finish", lease_id: lease})})
  end

  # When the hold is still open, the check it asked for runs through the real
  # scheduler and result path: routes `fresh?` accepts answer, the rest stay
  # limited. The hold must lift, and the given sessions' lanes resume.
  defp lift_by_check!(ctx, harness, account, keys, fresh?) do
    if hold_open?(ctx) do
      assert fenced?(ctx, harness)
      [%{id: hold_id}] = HarnessHealth.active(ctx.db)

      assert {:released, %{harness: ^harness}} =
               run_cycle!(ctx, hold_id, account, fn route ->
                 if fresh?.(route), do: "succeeded", else: "failed"
               end)
    end

    for key <- keys, do: :ok = LaneManager.ensure_lane(ctx.lane_manager, key)
  end

  defp latest_turn(ctx, key, prompt) do
    {:ok, [row]} =
      DB.query(
        ctx.db,
        "SELECT status, error, accountId FROM turns WHERE sessionKey=?1 AND prompt=?2 ORDER BY seq DESC LIMIT 1",
        [key, prompt]
      )

    row
  end

  # Finished Pi checks on the hold, by their event id.
  defp finished_pi_checks(ctx, hold_id) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT eventId, cycleId, outcome, routeJson, errorExcerpt " <>
          "FROM harness_health_recovery_checks " <>
          "WHERE holdId=?1 AND harness='pi' AND outcome!='running' ORDER BY finishedAt, eventId",
        [hold_id]
      )

    for [id, cycle, outcome, route, excerpt] <- rows do
      %{id: id, cycle: cycle, outcome: outcome, route: JSON.decode!(route), excerpt: excerpt}
    end
  end

  # Asks for a probe of `account` and runs due cycles with the real scheduler
  # and Pi's recovery launch. The checks this request finished (new event ids)
  # are on the held Pi model and the account's route, the engine received the
  # recovery request on the account's login, and one check has the `expected`
  # outcome; a failure prints those checks' cycles, routes and error excerpts.
  defp scheduled_pi_check!(ctx, hold_id, account, expected) do
    # A check already running (the reset's, or an earlier request's) finishes
    # first, so its outcome is not read as this one's.
    wait_until(fn -> not pi_check_running?(ctx, hold_id) end, 1_500)
    seen = MapSet.new(finished_pi_checks(ctx, hold_id), & &1.id)
    added = fn -> Enum.reject(finished_pi_checks(ctx, hold_id), &MapSet.member?(seen, &1.id)) end
    login = login_of(ctx, "pi", account)
    recovery = ~s(Reply with exactly {"ok":true}.)
    asked = fn -> Enum.count(prompts(ctx, recovery), &(&1["login"] == login)) end
    asked_before = asked.()

    now = System.system_time(:millisecond)

    {:ok, :ok} =
      DB.transaction(ctx.db, &Tightbeam.AccountSelection.request_probe_in_txn(&1, account, now))

    :ok = RecoveryCheck.resume_due(ctx.db, ctx.base, Tightbeam.TurnTaskSupervisor)
    wait_until(fn -> added.() != [] and not pi_check_running?(ctx, hold_id) end, 1_500)
    checks = added.()

    for check <- checks do
      assert check.route["model"] == @harnesses["pi"].model, inspect(checks)
      assert check.route["accountId"] in [nil, account], inspect(checks)
    end

    assert asked.() > asked_before, inspect(checks)
    assert expected in Enum.map(checks, & &1.outcome), inspect(checks)
  end

  defp pi_check_running?(ctx, hold_id) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT 1 FROM harness_health_recovery_checks WHERE holdId=?1 AND harness='pi' AND outcome='running'",
        [hold_id]
      )

    rows != []
  end

  defp pointer_conversations(ctx, key) do
    {:ok, rows} =
      DB.query(ctx.db, "SELECT harnessSessionId FROM harness_pointers WHERE sessionKey=?1", [key])

    List.flatten(rows)
  end

  # Every recovery launch is resolved and its workspace removed.
  defp assert_recovery_cleaned!(ctx) do
    {:ok, open} =
      DB.query(
        ctx.db,
        "SELECT adapterKey FROM harness_processes WHERE adapterKey LIKE '%recovery:%' AND resolvedAt IS NULL",
        []
      )

    assert open == []
    assert Path.wildcard(Path.join(ctx.base, "work/recovery-*")) == []
  end

  defp configure_antigravity!(base, agy) do
    native = Path.join(base, "antigravity-native")
    File.mkdir_p!(Path.join([native, ".gemini", "antigravity-cli"]))

    for dir <- [
          native,
          Path.join(native, ".gemini"),
          Path.join([native, ".gemini", "antigravity-cli"])
        ],
        do: File.chmod!(dir, 0o700)

    Application.put_env(:tightbeam, :antigravity_interactive, true)
    Application.put_env(:tightbeam, :antigravity_cli, agy)
    Application.put_env(:tightbeam, :antigravity_native_home, native)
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

  defp sessions!(ctx, harness, count) do
    spec = @harnesses[harness]

    for n <- 1..count do
      key = "#{harness}-unpinned-#{n}"

      Org.create(ctx.db, %{
        session_key: key,
        display_name: key,
        owner_user_id: @user,
        origin: "user:#{@user}",
        archetype: "default",
        host: @host,
        harness: harness,
        # A session records the provider's credential name.
        provider: String.replace(spec.provider, "-", "_"),
        model: Model.new(spec.model)
      })

      key
    end
  end

  # What the gateway's HTTP listener serves requests with.
  defp router_deps({Tightbeam.Wire.Router, deps}) when is_map(deps), do: deps
  defp router_deps(term) when is_tuple(term), do: term |> Tuple.to_list() |> router_deps()
  defp router_deps([head | tail]), do: router_deps(head) || router_deps(tail)

  defp router_deps(%{start: start}), do: router_deps(start)
  defp router_deps(_term), do: nil

  # The session's engine on `account` breaks during an assignment's turn. Repair
  # restarts that engine alone, and the rerun is answered there.
  defp assert_repaired(ctx, harness, key, account, action) do
    assignment = "asg_repair"

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO assignments
          (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
        VALUES (?1,'continue held work',?2,?3,1,'open',?4,?5)
        """,
        [assignment, key, @user, harness, @harnesses[harness].provider]
      )

    File.write!(Path.join(ctx.store_dir, "break"), login_of(ctx, harness, account))

    failed = send_message(ctx, key, "REPAIR_ME", assignment)
    assert_receive {:turn_terminal, ^key, ^failed}, 10_000
    assert ["failed", _error, ^account] = turn(ctx.db, failed)

    {:opened, _incident} =
      HarnessHealth.observe(ctx.db, %{
        correlation_id: "route-#{assignment}",
        harness: harness,
        host: @host,
        failure_class: "task_crash",
        evidence_kind: "authoritative-provider",
        session_key: key,
        assignment_id: assignment,
        observed_at: System.system_time(:millisecond),
        cause: "task_crash",
        principal: "process:tightbeam"
      })

    assert %{ok: true, attemptTurnSeq: seq} =
             ctx.handlers["repair-assignment"].(%{
               origin: "user:#{@user}",
               principal: {:user, @user},
               lane_manager: ctx.lane_manager,
               params: %{
                 assignment_id: assignment,
                 action: action,
                 idempotency_key: "repair-once"
               }
             })

    assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    assert turn(ctx.db, seq) == ["delivered", nil, account]
    assert ctx.closed_engines.() == [engine_key(ctx, harness, account)]
  end

  defp retire!(ctx, key) do
    assert %{retired_session_keys: [^key]} =
             ctx.handlers["retire"].(%{
               origin: "user:#{@user}",
               principal: {:user, @user},
               session_key: key,
               params: %{}
             })
  end

  # The next message runs once, on `to`, in the same conversation, which was
  # closed on `from` before `to` loaded it.
  defp assert_left(ctx, harness, key, conversation, text, from, to) do
    before = length(captured(ctx))
    seq = send_message(ctx, key, text)
    assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    assert turn(ctx.db, seq) == ["delivered", nil, to]
    to_login = login_of(ctx, harness, to)
    assert [%{"sessionId" => ^conversation, "login" => ^to_login}] = prompts(ctx, text)
    assert_closed_first(ctx, harness, key, conversation, before, from, to)
  end

  defp assert_closed_first(ctx, harness, key, conversation, before, from, to) do
    from_login = login_of(ctx, harness, from)
    to_login = login_of(ctx, harness, to)

    load = %{"method" => "session/load", "login" => to_login, "sessionId" => conversation}

    if harness == "pi" and from == ctx.accounts["pi"].shared do
      # On the shared login a Pi session has an engine of its own, which is
      # stopped whole.
      assert moves(ctx, before) == [load]
      assert shared_key(ctx, key) in ctx.closed_engines.()
      refute shared_key(ctx, key) in ctx.running_engines.()
    else
      close = %{"method" => "session/close", "login" => from_login, "sessionId" => conversation}
      assert moves(ctx, before) == [close, load]
    end
  end

  defp moves(ctx, before) do
    ctx
    |> captured()
    |> Enum.drop(before)
    |> Enum.filter(&(&1["method"] in ["session/close", "session/load"]))
  end

  defp own_turns(ctx), do: Enum.filter(captured(ctx), &(&1["method"] == "own-turn"))

  defp shared_key(ctx, key), do: Gateway.adapter_key(Org.get(ctx.db, key))

  defp cleanup_events(ctx) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT subject, detail FROM lifecycle_events WHERE kind='runtime_cleanup_unverified'",
        []
      )

    rows
  end

  defp closes(ctx), do: Enum.filter(captured(ctx), &(&1["method"] == "session/close"))

  defp engine_key(ctx, harness, account_id) do
    {:ok, [[slot]]} =
      DB.query(ctx.db, "SELECT slot FROM provider_accounts WHERE id=?1", [account_id])

    {@harnesses[harness].atom, slot, @host}
  end

  # A session with history on another harness, moved to `harness` while an added
  # account serves it there.
  defp moved_session!(ctx, harness) do
    from = if harness == "codex", do: "claude", else: "codex"
    accounts = ctx.accounts[harness]
    use_account(ctx.db, harness, accounts.second)
    [key] = sessions!(ctx, from, 1)

    start_conversation(
      ctx,
      key,
      ctx.accounts[from].shared,
      login_of(ctx, from, ctx.accounts[from].shared)
    )

    assert %{ok: true} =
             ctx.handlers["tune"].(%{
               origin: "user:#{@user}",
               session_key: key,
               params: %{
                 setting: "set_harness",
                 harness: harness,
                 model: @harnesses[harness].model
               }
             })

    assert Org.get(ctx.db, key).harness == harness
    {key, accounts}
  end

  # The first message after the move is answered once, on `account`, and brings
  # the session's history with it.
  defp assert_first_message(ctx, harness, key, account) do
    seq = send_message(ctx, key, "AFTER_MOVE")
    assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    assert turn(ctx.db, seq) == ["delivered", nil, account]

    assert [%{"login" => login, "prompt" => prompt}] = prompts(ctx, "AFTER_MOVE")
    assert login == login_of(ctx, harness, account)
    assert prompt =~ "BEFORE_LIMIT #{key}"

    {:ok, [[replies]]} =
      DB.query(
        ctx.db,
        "SELECT COUNT(*) FROM messages reply JOIN turns t ON t.messageId=reply.replyToMessageId WHERE t.seq=?1 AND reply.role='assistant'",
        [seq]
      )

    assert replies == 1
    assert ProviderAccounts.pointer_account(ctx.db, key) == account
  end

  # The next message goes to the same conversation, without the handoff.
  defp assert_goes_on(ctx, harness, key, account) do
    conversation = Org.current_pointer(ctx.db, key).harness_session_id
    seq = send_message(ctx, key, "GOES_ON")
    assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    assert turn(ctx.db, seq) == ["delivered", nil, account]
    assert [%{"sessionId" => ^conversation, "prompt" => prompt}] = prompts(ctx, "GOES_ON")
    refute prompt =~ "BEFORE_LIMIT"
    assert Org.current_pointer(ctx.db, key).harness_session_id == conversation
    assert [_ | _] = calls(ctx, "session/prompt", login_of(ctx, harness, account))
  end

  defp start_conversation(ctx, key, account, login) do
    first = send_message(ctx, key, "BEFORE_LIMIT #{key}")
    assert_receive {:turn_terminal, ^key, ^first}, 10_000
    assert turn(ctx.db, first) == ["delivered", nil, account]

    assert [%{"sessionId" => conversation, "login" => ^login}] =
             prompts(ctx, "BEFORE_LIMIT #{key}")

    conversation
  end

  defp set_switching(ctx, harness, value) do
    ctx.handlers["config"].(%{
      origin: "user:#{@user}",
      session_key: nil,
      params: %{action: "set", setting: "account-switching", harness: harness, value: value}
    })
  end

  # From now on this login answers every prompt as its harness does when out.
  defp run_out!(ctx, login, error),
    do: File.write!(quota_file(ctx, login), JSON.encode!(error))

  defp quota_file(ctx, login),
    do: Path.join(ctx.quota_dir, Base.encode16(:crypto.hash(:sha256, login), case: :lower))

  # Pi reports every provider error through its own typed turn error.
  defp unrecognised("pi") do
    data = %{errorKind: "pi_turn_failed", piAttempts: 1, finalError: @unrecognised_out.message}
    %{@unrecognised_out | message: "pi turn failed: " <> @unrecognised_out.message, data: data}
  end

  defp unrecognised(_harness), do: @unrecognised_out

  defp assert_delivered(ctx, key, account) do
    assert_receive {:turn_terminal, ^key, seq}, 10_000
    assert turn(ctx.db, seq) == ["delivered", nil, account]
  end

  # The failed message is delivered once, on the second account, in the same
  # conversation.
  defp assert_moved(ctx, harness, key, text, conversation, second) do
    %{shared: shared} = ctx.accounts[harness]
    assert_delivered(ctx, key, second)

    assert prompted_by(ctx, text) == [
             login_of(ctx, harness, shared),
             login_of(ctx, harness, second)
           ]

    assert %{"sessionId" => ^conversation} = List.last(prompts(ctx, text))

    assert Enum.any?(
             calls(ctx, "session/load", login_of(ctx, harness, second)),
             &(&1["sessionId"] == conversation)
           )

    # It was closed on the account that ran out.
    if harness == "pi" do
      assert shared_key(ctx, key) in ctx.closed_engines.()
    else
      assert Enum.any?(
               calls(ctx, "session/close", login_of(ctx, harness, shared)),
               &(&1["sessionId"] == conversation)
             )
    end

    assert %{id: ^second, pinned: false} = listed_account(ctx, key)
  end

  defp assert_unfenced(ctx, harness) do
    assert HarnessHealth.active(ctx.db) == []
    {:ok, rows} = DB.query(ctx.db, "SELECT adapterKey FROM harness_park_fences", [])
    refute Enum.any?(rows, fn [key] -> String.starts_with?(key, harness) end)
  end

  defp fenced?(ctx, harness),
    do: HarnessProcess.fenced?(ctx.db, {@harnesses[harness].atom, "shared", @host})

  # Brings the limit's stated reset to now and fires its wake, as the scheduler does.
  defp reach_reset!(ctx, %{"id" => id, "resetAt" => reset_at}, outcome \\ :ok) do
    due_at = System.system_time(:millisecond) - 1

    {:ok, [[wake_id]]} =
      DB.query(
        ctx.db,
        "SELECT wakeId FROM wakes WHERE consumer='rate_limit_reset' AND state='pending' AND prompt=?1 AND dueAt=?2",
        [id, reset_at]
      )

    due_wake_id = String.replace(wake_id, ":#{reset_at}:", ":#{due_at}:")

    {:ok, []} =
      DB.query(ctx.db, "UPDATE wakes SET wakeId=?2,dueAt=?3 WHERE wakeId=?1", [
        wake_id,
        due_wake_id,
        due_at
      ])

    {:ok, []} = DB.query(ctx.db, "UPDATE account_limits SET resetAt=?2 WHERE id=?1", [id, due_at])
    assert {:ok, released} = Tightbeam.RateLimitReset.release(ctx.db, %{wake_id: due_wake_id})
    if outcome != :any, do: assert(released == outcome)
    due_wake_id
  end

  # One message meets the limit, and one sent during the hold waits. Returns the
  # second.
  defp hold!(ctx, harness, limited, waiting) do
    send_message(ctx, limited, "LIMITED")
    wait_until(fn -> fenced?(ctx, harness) and HarnessHealth.active(ctx.db) != [] end)
    flush_terminals(limited)
    held = send_message(ctx, waiting, "HELD")
    refute_receive {:turn_terminal, ^waiting, _}, 500
    assert prompted_by(ctx, "HELD") == []
    held
  end

  defp flush_terminals(key) do
    receive do
      {:turn_terminal, ^key, _} -> flush_terminals(key)
    after
      500 -> :ok
    end
  end

  defp has_room!(ctx, harness, account),
    do: File.rm!(quota_file(ctx, login_of(ctx, harness, account)))

  defp standing_limit(ctx, account) do
    assert [limit] =
             Enum.filter(ProviderAccounts.limits(ctx.db, account), &is_nil(&1["clearedAt"]))

    limit
  end

  # A current usage reading with nothing left until the reset.
  defp read_as_out!(ctx, account, reset_at) do
    now = System.system_time(:millisecond)

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO capacity_windows (accountId, windowId, windowScope, usedPercent, resetAt, " <>
          "observedAt, readAttemptAt, freshness) VALUES (?1,'primary','account',100,?2,?3,?3,'current')",
        [account, reset_at, now]
      )
  end

  # The harness's own answer for a used-up account, stating this reset or none.
  defp account_out("pi", reset, _) do
    stated = if reset, do: " Resets in #{reset}.", else: ""

    error =
      ~s(429: {"type":"GoUsageLimitError","message":"Weekly usage limit reached.#{stated}"})

    out = @account_out["pi"]

    %{
      out
      | message: "Internal error: pi turn failed: " <> error,
        data: %{out.data | finalError: error}
    }
  end

  defp account_out("antigravity", _, reset) do
    stated = if reset, do: " Resets in #{reset}.", else: ""

    %{
      notice:
        "⚠ Individual quota reached. Please upgrade your subscription to increase your limits.#{stated}"
    }
  end

  defp wait_until(ready?, left \\ 500) do
    cond do
      ready?.() -> :ok
      left == 0 -> flunk("condition was not met")
      true -> Process.sleep(20) && wait_until(ready?, left - 1)
    end
  end

  # The name an account's adapter records its calls under.
  defp login_of(ctx, harness, account_id) when harness in @home_harnesses,
    do: home_of(ctx, harness, account_id)

  defp login_of(ctx, harness, account_id),
    do:
      if(account_id == ctx.accounts[harness].shared,
        do: "#{harness}-shared",
        else: "#{harness}-second"
      )

  defp home_of(ctx, harness, account_id) do
    %{"slot" => slot} = ProviderAccounts.get(ctx.db, account_id)
    %{path: path} = ProviderAccounts.committed_home(ctx.db, @host, harness, slot)
    path
  end

  defp tune_account(ctx, session_key, account) do
    ctx.handlers["tune"].(%{
      origin: "user:#{@user}",
      session_key: session_key,
      params: %{setting: "set_account", account: account}
    })
  end

  defp listed_account(ctx, session_key) do
    %{sessions: sessions} =
      ctx.handlers["inspect"].(%{origin: "user:#{@user}", session_key: nil, params: %{}})

    sessions |> Enum.find(&(&1.session_key == session_key)) |> Map.fetch!(:account)
  end

  defp use_account(db, harness, account_id) do
    %{"revision" => revision} = ProviderAccounts.serving(db, harness, @host)
    assert {:ok, {:ok, _}} = ProviderAccounts.use_account(db, account_id, revision)
  end

  defp send_message(ctx, session_key, content, assignment_id \\ nil) do
    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: session_key,
        role: "user",
        sender: "user:#{@user}",
        content: content,
        attachments: []
      })

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: session_key,
        message_id: message.id,
        origin: "user:#{@user}",
        prompt: content,
        assignment_id: assignment_id
      })

    :ok = LaneManager.ensure_lane(ctx.lane_manager, session_key)
    seq
  end

  defp turn(db, seq) do
    {:ok, [row]} = DB.query(db, "SELECT status, error, accountId FROM turns WHERE seq=?1", [seq])
    row
  end

  defp captured(ctx) do
    case File.read(ctx.capture_path) do
      {:ok, body} -> body |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  defp calls(ctx, method, login),
    do: Enum.filter(captured(ctx), &(&1["method"] == method and &1["login"] == login))

  defp prompts(ctx, text),
    do:
      Enum.filter(
        captured(ctx),
        &(&1["method"] == "session/prompt" and String.contains?(&1["prompt"], text))
      )

  defp prompted_by(ctx, text), do: Enum.map(prompts(ctx, text), & &1["login"])
end
