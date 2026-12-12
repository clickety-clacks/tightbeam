defmodule Tightbeam.AccountModelRefusalE2ETest do
  @moduledoc """
  A turn whose model the serving provider account cannot serve is kept, not lost.

  Two Codex logins serve one host. The first (the shared login) offers the
  session's model. The second's plan does not: its adapter answers the model
  selection with JSON-RPC Invalid params, before any prompt is sent, which is
  what a lower plan's Codex login returned in production. The operator moves
  the route onto the second login and a message arrives for the session. That
  turn fails. The message must stay pending, must not be retried while the
  refusing login still serves the route, and must run as soon as a login that
  serves the model is selected again, with no other wake needed.

  The gateway runs its real lane manager, turn runner and ACP adapters; each
  login's adapter is a scripted ACP process.
  """
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    Archetypes,
    ConnRegistry,
    DB,
    Devices,
    Gateway,
    Identity,
    LaneManager,
    Ledger,
    Model,
    Org,
    Projection,
    ProviderAccounts,
    Schema
  }

  alias Tightbeam.Acp.Adapter
  alias Tightbeam.GatewayTurnFixture.CoordinatorStub

  @host "testhost"
  @user "tester"
  @model "gpt-test-large"
  @other_model "gpt-test-mini"
  # Refused by the second login in wording that classifies as model_unavailable.
  @xl "gpt-test-xl"
  # Refused by every login: a wrongly configured model.
  @typo "gpt-test-typo"
  # The second login serves the default context of this family but not its 1M variant.
  @wide "gpt-test-wide"

  # PLAN=limited refuses the large model at selection time, as the lower plan did.
  @fake_acp ~S"""
  const fs = require("node:fs");
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const capturePath = process.env.CAPTURE_PATH;
  const plan = process.env.PLAN;
  let nextSession = 1;
  const current = {};

  const send = (obj) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...obj }) + "\n");
  const record = (entry) => fs.appendFileSync(capturePath, JSON.stringify({ plan, ...entry }) + "\n");
  const options = (sid) => [
    {
      id: "model",
      currentValue: current[sid] || "gpt-test-mini",
      options: [
        { value: "gpt-test-large", name: "Large" },
        { value: "gpt-test-mini", name: "Mini" },
        { value: "gpt-test-xl", name: "XL" },
        { value: "gpt-test-typo", name: "Typo" },
        { value: "gpt-test-wide", name: "Wide" },
        { value: "gpt-test-wide[1m]", name: "Wide 1M" }
      ]
    }
  ];

  rl.on("line", (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line);
    if (msg.id === undefined) return;

    if (msg.method === "initialize") {
      send({
        id: msg.id,
        result: { protocolVersion: 1, agentCapabilities: { loadSession: true, sessionCapabilities: { close: {} } } }
      });
      return;
    }

    if (msg.method === "session/new") {
      const sid = plan + "-sess-" + nextSession++;
      send({ id: msg.id, result: { sessionId: sid, configOptions: options(sid) } });
      return;
    }

    if (msg.method === "session/load") {
      send({ id: msg.id, result: { configOptions: options(msg.params.sessionId) } });
      return;
    }

    if (msg.method === "session/set_config_option") {
      const sid = msg.params.sessionId;
      if (msg.params.configId === "model") {
        record({ method: "set_model", sessionId: sid, value: msg.params.value });
        if (plan === "limited" && msg.params.value === "gpt-test-large") {
          send({ id: msg.id, error: { code: -32602, message: "Invalid params" } });
          return;
        }
        if (plan === "limited" && msg.params.value === "gpt-test-xl") {
          send({ id: msg.id, error: { code: -32602, message: "model is not available: gpt-test-xl" } });
          return;
        }
        if (plan === "limited" && msg.params.value === "gpt-test-wide[1m]") {
          send({ id: msg.id, error: { code: -32602, message: "Invalid params" } });
          return;
        }
        if (msg.params.value === "gpt-test-typo") {
          send({ id: msg.id, error: { code: -32602, message: "Invalid params" } });
          return;
        }
        current[sid] = msg.params.value;
      }
      send({ id: msg.id, result: { configOptions: options(sid) } });
      return;
    }

    if (msg.method === "session/prompt") {
      const sid = msg.params.sessionId;
      const text = (msg.params.prompt || []).map((part) => part.text || "").join("\n");
      record({ method: "session/prompt", sessionId: sid, prompt: text });
      send({
        method: "session/update",
        params: {
          sessionId: sid,
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "done on " + plan } }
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

  setup do
    saved_env =
      for key <- [:base_dir, :autostart, :local_host_name, :provider_accounts_enabled],
          into: %{} do
        {key, Application.fetch_env(:tightbeam, key)}
      end

    nonce = System.unique_integer([:positive])
    scratch = Path.join(System.tmp_dir!(), "account-model-refusal-e2e-#{nonce}")
    runtime = Tightbeam.GuardRuntimeFixture.prepare!(scratch, "account_model_refusal_unused.exs")
    base = runtime.base

    on_exit(fn ->
      Enum.each(saved_env, fn
        {key, {:ok, value}} -> Application.put_env(:tightbeam, key, value)
        {key, :error} -> Application.delete_env(:tightbeam, key)
      end)

      File.rm_rf!(scratch)
    end)

    Application.put_env(:tightbeam, :provider_accounts_enabled, true)

    db_name = :"account_model_refusal_db_#{nonce}"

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

    for name <- ["claude", "codex", "cursor", "pi", "fixture"] do
      path = Path.join(bin_dir, name)
      File.write!(path, "#!/bin/sh\necho fixture-only\n")
      File.chmod!(path, 0o755)
    end

    fake_script = Path.join(base, "fake_codex_acp.js")
    capture_path = Path.join(base, "captured.jsonl")
    File.write!(fake_script, @fake_acp)

    Application.put_env(:tightbeam, :base_dir, base)
    Application.put_env(:tightbeam, :autostart, false)
    Application.put_env(:tightbeam, :local_host_name, @host)

    # The shared login offers every model; the second login's plan does not.
    now = System.system_time(:millisecond)

    {:ok, :ok} =
      ProviderAccounts.record_existing_shared(
        db,
        @host,
        "openai",
        "codex",
        "subscription",
        "signed_in",
        "ok",
        now
      )

    full = ProviderAccounts.shared_id(db, "codex", @host)
    {:ok, row} = ProviderAccounts.onboarding_target(db, @host, "openai", "codex", "new", "Second")
    limited = row["id"]

    {:ok, :ok} =
      ProviderAccounts.mark_signed_in(db, limited, %{"identityReason" => "not_checked"})

    start_supervised!({ConnRegistry, name: ConnRegistry})
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})

    lane_sup = :"account_model_refusal_lane_sup_#{nonce}"
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: lane_sup})

    adapter = fn plan, id ->
      start_supervised!(
        {Adapter,
         harness: :codex,
         cmd: [System.find_executable("node"), fake_script],
         env: [{"CAPTURE_PATH", capture_path}, {"PLAN", plan}],
         cwd: base,
         db: db},
        id: id
      )
    end

    full_adapter = adapter.("full", :full_adapter)
    limited_adapter = adapter.("limited", :limited_adapter)

    # Each login runs in its own adapter, keyed by its slot as in production.
    start_supervised!(
      {CoordinatorStub,
       fn
         {:codex, "shared", @host} -> {:ok, full_adapter, 1}
         {:codex, ^limited, @host} -> {:ok, limited_adapter, 1}
       end}
    )

    entry = fn family ->
      %{
        family: family,
        context: nil,
        display_name: family,
        name: family,
        efforts: [],
        max_input_tokens: 200_000,
        capabilities: %{},
        provider: :openai
      }
    end

    catalog =
      start_supervised!(
        {CatalogStub, %{{@host, "codex"} => Enum.map([@model, @other_model, @xl, @typo], entry)}}
      )

    config = %{
      base_dir: base,
      cwd: base,
      db: db,
      port: 0,
      default_harness: :codex,
      default_model: Model.new(@model),
      max_live_sessions_per_user: 50,
      wake_tick_ms: 1_000,
      onboarding_lease_ms: 1_800_000,
      model_catalog: catalog,
      provider_accounts_enabled: true,
      credential_status: fn _provider, _machine -> :onboarded end,
      patch_adapter: fn _harness, _path -> :ok end
    }

    {LaneManager, gateway_lane_opts} =
      config
      |> Gateway.children()
      |> Enum.find(&match?({LaneManager, _}, &1))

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

    for {key, model} <- [
          {"cx-large", Model.new(@model)},
          {"cx-mini", Model.new(@other_model)},
          {"cx-xl-1", Model.new(@xl)},
          {"cx-xl-2", Model.new(@xl)},
          {"cx-typo", Model.new(@typo)},
          {"cx-wide", Model.new(@wide)},
          {"cx-wide-1m", Model.new(@wide, context: "1m")}
        ] do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: @user,
        origin: "user:#{@user}",
        archetype: "default",
        host: @host,
        harness: "codex",
        provider: "openai",
        model: model
      })
    end

    %{
      db: db,
      capture_path: capture_path,
      lane_manager: lane_manager,
      full: full,
      limited: limited
    }
  end

  test "a message refused by the serving login's plan runs once a login that serves its model is selected",
       ctx do
    # Baseline: the shared login serves the large model.
    first = send_message(ctx, "cx-large", "BEFORE_SWITCH")
    assert_receive {:turn_terminal, "cx-large", ^first}, 10_000
    assert turn(ctx.db, first) == ["delivered", nil, ctx.full]

    # The operator moves Codex on this host to the second login.
    use_account(ctx.db, ctx.limited)

    refused = send_message(ctx, "cx-large", "WORK_AFTER_SWITCH")
    assert_receive {:turn_terminal, "cx-large", ^refused}, 10_000
    assert turn(ctx.db, refused) == ["failed", "Invalid params", ctx.limited]
    refute prompted?(ctx.capture_path, "WORK_AFTER_SWITCH")

    # The message is kept for redelivery.
    assert [[_key, "model_unavailable", nil]] = redelivery_sources(ctx.db, refused)

    # A turn the second login can serve succeeds on it. That success must not
    # send the held message back to a login that already refused its model.
    mini = send_message(ctx, "cx-mini", "MINI_ON_SECOND")
    assert_receive {:turn_terminal, "cx-mini", ^mini}, 10_000
    assert turn(ctx.db, mini) == ["delivered", nil, ctx.limited]
    assert [[_key, "model_unavailable", nil]] = redelivery_sources(ctx.db, refused)
    refute_receive {:turn_terminal, "cx-large", _}, 500

    # Selecting a login that serves the model releases the held message with
    # no other wake: it runs on that login and is answered.
    use_account(ctx.db, ctx.full)

    assert_receive {:turn_terminal, "cx-large", redelivered}, 10_000
    assert redelivered > refused
    assert turn(ctx.db, redelivered) == ["delivered", nil, ctx.full]
    assert [[_key, "model_unavailable", ^redelivered]] = redelivery_sources(ctx.db, refused)
    assert prompted?(ctx.capture_path, "WORK_AFTER_SWITCH", "full")

    assert Enum.any?(
             Projection.list_after(ctx.db, "cx-large", nil, 50),
             &(&1.role == "assistant" and &1.content == "done on full")
           )

    # Delivered once.
    refute_receive {:turn_terminal, "cx-large", _}, 500
    assert count_prompts(ctx.capture_path, "WORK_AFTER_SWITCH") == 1
  end

  test "refusals that open the model-unavailable incident stay held on the refusing login and run after a switch",
       ctx do
    # The shared login served the XL model on this route.
    first = send_message(ctx, "cx-xl-1", "XL_BEFORE_SWITCH")
    assert_receive {:turn_terminal, "cx-xl-1", ^first}, 10_000
    assert turn(ctx.db, first) == ["delivered", nil, ctx.full]

    use_account(ctx.db, ctx.limited)

    refused =
      for key <- ["cx-xl-1", "cx-xl-2"] do
        seq = send_message(ctx, key, "XL_WORK_" <> key)
        assert_receive {:turn_terminal, ^key, ^seq}, 10_000
        assert ["failed", _error, limited] = turn(ctx.db, seq)
        assert limited == ctx.limited
        assert [[_key, "model_unavailable", nil]] = redelivery_sources(ctx.db, seq)
        seq
      end

    assert [[incident_id]] = open_incidents(ctx.db, "model_unavailable")

    # A model the second login serves succeeds on it and resolves the incident.
    # The held messages must not go back to the login that refused them.
    mini = send_message(ctx, "cx-mini", "MINI_ON_SECOND")
    assert_receive {:turn_terminal, "cx-mini", ^mini}, 10_000
    assert turn(ctx.db, mini) == ["delivered", nil, ctx.limited]
    assert Tightbeam.HarnessHealth.get(ctx.db, incident_id).state == "resolved"
    refute_receive {:turn_terminal, "cx-xl-" <> _, _}, 500

    for seq <- refused,
        do: assert([[_, "model_unavailable", nil]] = redelivery_sources(ctx.db, seq))

    # The switch back releases both, once each, on the shared login.
    use_account(ctx.db, ctx.full)

    for key <- ["cx-xl-1", "cx-xl-2"] do
      assert_receive {:turn_terminal, ^key, seq}, 10_000
      assert turn(ctx.db, seq) == ["delivered", nil, ctx.full]
      assert count_prompts(ctx.capture_path, "XL_WORK_" <> key) == 1
    end

    refute_receive {:turn_terminal, "cx-xl-" <> _, _}, 500
  end

  test "a switch releases held refusals while their incident is still open", ctx do
    first = send_message(ctx, "cx-xl-1", "XL_BEFORE_SWITCH")
    assert_receive {:turn_terminal, "cx-xl-1", ^first}, 10_000

    use_account(ctx.db, ctx.limited)

    for key <- ["cx-xl-1", "cx-xl-2"] do
      seq = send_message(ctx, key, "XL_WORK_" <> key)
      assert_receive {:turn_terminal, ^key, ^seq}, 10_000
    end

    assert [[_incident_id]] = open_incidents(ctx.db, "model_unavailable")

    use_account(ctx.db, ctx.full)

    for key <- ["cx-xl-1", "cx-xl-2"] do
      assert_receive {:turn_terminal, ^key, seq}, 10_000
      assert turn(ctx.db, seq) == ["delivered", nil, ctx.full]
    end
  end

  test "a model no login served keeps the wrong-model behavior: no replay, even across switches",
       ctx do
    refused = send_message(ctx, "cx-typo", "TYPO_WORK")
    assert_receive {:turn_terminal, "cx-typo", ^refused}, 10_000
    assert turn(ctx.db, refused) == ["failed", "Invalid params", ctx.full]
    assert redelivery_sources(ctx.db, refused) == []

    use_account(ctx.db, ctx.limited)
    use_account(ctx.db, ctx.full)

    refute_receive {:turn_terminal, "cx-typo", _}, 1_000
    assert redelivery_sources(ctx.db, refused) == []
    refute prompted?(ctx.capture_path, "TYPO_WORK")
  end

  test "evidence is per context variant: a refused 1M variant is held even when the refusing login served the default",
       ctx do
    # The shared login served the 1M variant.
    first = send_message(ctx, "cx-wide-1m", "WIDE_1M_BEFORE_SWITCH")
    assert_receive {:turn_terminal, "cx-wide-1m", ^first}, 10_000
    assert turn(ctx.db, first) == ["delivered", nil, ctx.full]

    use_account(ctx.db, ctx.limited)

    # The second login serves the default variant of the same family...
    default = send_message(ctx, "cx-wide", "WIDE_DEFAULT_ON_SECOND")
    assert_receive {:turn_terminal, "cx-wide", ^default}, 10_000
    assert turn(ctx.db, default) == ["delivered", nil, ctx.limited]

    # ...and refuses the 1M variant, which the shared login last served.
    refused = send_message(ctx, "cx-wide-1m", "WIDE_1M_WORK")
    assert_receive {:turn_terminal, "cx-wide-1m", ^refused}, 10_000
    assert turn(ctx.db, refused) == ["failed", "Invalid params", ctx.limited]
    assert [[_key, "model_unavailable", nil]] = redelivery_sources(ctx.db, refused)

    use_account(ctx.db, ctx.full)

    assert_receive {:turn_terminal, "cx-wide-1m", redelivered}, 10_000
    assert turn(ctx.db, redelivered) == ["delivered", nil, ctx.full]
    assert count_prompts(ctx.capture_path, "WIDE_1M_WORK") == 1
  end

  defp open_incidents(db, failure_class) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT id FROM harness_health_incidents WHERE state='open' AND failureClass=?1",
        [failure_class]
      )

    rows
  end

  defp use_account(db, account_id) do
    %{"revision" => revision} = ProviderAccounts.serving(db, "codex", @host)
    assert {:ok, {:ok, _}} = ProviderAccounts.use_account(db, account_id, revision)
  end

  defp send_message(ctx, session_key, content) do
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
        prompt: content
      })

    :ok = LaneManager.ensure_lane(ctx.lane_manager, session_key)
    seq
  end

  defp turn(db, seq) do
    {:ok, [row]} = DB.query(db, "SELECT status, error, accountId FROM turns WHERE seq=?1", [seq])
    row
  end

  defp redelivery_sources(db, seq) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT idempotencyKey, failureClass, redeliveryTurnSeq
        FROM health_redelivery_attempts WHERE sourceTurnSeq=?1
        """,
        [seq]
      )

    rows
  end

  defp captured(path) do
    case File.read(path) do
      {:ok, body} -> body |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  defp prompts(path, text),
    do:
      Enum.filter(
        captured(path),
        &(&1["method"] == "session/prompt" and String.contains?(&1["prompt"], text))
      )

  defp prompted?(path, text), do: prompts(path, text) != []
  defp prompted?(path, text, plan), do: Enum.any?(prompts(path, text), &(&1["plan"] == plan))
  defp count_prompts(path, text), do: length(prompts(path, text))
end
