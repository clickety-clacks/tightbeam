defmodule Tightbeam.AntigravityQuotaFenceE2ETest do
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
    RateLimitReset,
    Schema,
    Wakes
  }

  alias Tightbeam.Harness.Antigravity
  alias Tightbeam.HarnessHealth.{RecoveryCheck, RecoverySchedule}

  alias Tightbeam.Acp.Adapter
  alias Tightbeam.GatewayTurnFixture.CoordinatorStub
  alias Tightbeam.HarnessHealth.AccountLogin

  @host "testhost"
  @user "tester"
  # The model the shared Neon route held in the incident (wi_9a60805c).
  @model "gemini-4-neon"
  @adapter_key {:antigravity, "shared", @host}
  @quota_chunk "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 27m52s.\n"

  @executor_error "⚠ agent executor error: generating and executing: A response attempt was discarded due to an unspecified provider stop reason\nOutput retries exhausted after 4 attempts"

  @fake_acp ~S"""
  const fs = require("node:fs");
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const capturePath = process.env.CAPTURE_PATH;
  const quotaChunk = process.env.QUOTA_CHUNK;
  const executorError = process.env.EXECUTOR_ERROR;
  const heldModel = process.env.HELD_MODEL;
  const providerStatePath = process.env.PROVIDER_STATE_PATH;
  let nextSession = 1;

  const send = (obj) => {
    process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...obj }) + "\n");
  };

  const record = (entry) => {
    fs.appendFileSync(capturePath, JSON.stringify(entry) + "\n");
  };

  rl.on("line", (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line);
    if (msg.id === undefined) return;

    if (msg.method === "initialize") {
      send({
        id: msg.id,
        result: {
          protocolVersion: 1,
          agentCapabilities: {
            loadSession: true,
            sessionCapabilities: { close: {} },
            _meta: { antigravity: { systemPrompt: { append: true } } }
          }
        }
      });
      return;
    }

    if (msg.method === "session/new") {
      const sid = "agy-sess-" + nextSession++;
      send({
        id: msg.id,
        result: {
          sessionId: sid,
          configOptions: [
            {
              id: "model",
              currentValue: heldModel,
              options: [{ value: heldModel, name: heldModel }]
            }
          ]
        }
      });
      return;
    }

    if (msg.method === "session/load") {
      send({
        id: msg.id,
        result: {
          configOptions: [
            {
              id: "model",
              currentValue: heldModel,
              options: [{ value: heldModel, name: heldModel }]
            }
          ]
        }
      });
      return;
    }

    if (msg.method === "session/set_config_option" || msg.method === "session/close") {
      send({ id: msg.id, result: {} });
      return;
    }

    if (msg.method === "session/prompt") {
      const sid = msg.params.sessionId;
      const promptText = (msg.params.prompt || [])
        .map((part) => part.text || "")
        .join("\n");
      record({ method: "session/prompt", sessionId: sid, prompt: promptText });

      // One provider account: it answers with its quota notice until the shared
      // provider state says it has recovered.
      if (promptText.includes("NEON_PROVIDER_TURN")) {
        const state = fs.readFileSync(providerStatePath, "utf8").trim();
        const text = state === "recovered" ? "delivered after recovery" : quotaChunk;
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } }
          }
        });
        send({ id: msg.id, result: { stopReason: "end_turn" } });
        return;
      }

      if (promptText.includes("TRIGGER_TOOL_THEN_QUOTA")) {
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "tool_call",
              toolCallId: "tc-side-effect",
              title: "shell",
              status: "completed"
            }
          }
        });
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: quotaChunk }
            }
          }
        });
        send({ id: msg.id, result: { stopReason: "end_turn" } });
        return;
      }

      if (promptText.includes("TRIGGER_NON_END_TURN_QUOTA")) {
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: quotaChunk }
            }
          }
        });
        send({ id: msg.id, result: { stopReason: "max_tokens" } });
        return;
      }

      if (promptText.includes("TRIGGER_MULTI_MESSAGE_QUOTA")) {
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              messageId: "msg-1",
              content: { type: "text", text: "" }
            }
          }
        });
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              messageId: "msg-2",
              content: { type: "text", text: quotaChunk }
            }
          }
        });
        send({ id: msg.id, result: { stopReason: "end_turn" } });
        return;
      }

      if (promptText.includes("TRIGGER_QUOTA_WARNING")) {
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: quotaChunk }
            }
          }
        });
        send({ id: msg.id, result: { stopReason: "end_turn" } });
        return;
      }

      if (promptText.includes("TRIGGER_EXECUTOR_ERROR_PROSE")) {
        const prose =
          "The upstream log said:\n" +
          executorError +
          "\nThat means the provider discarded the attempt; retrying is reasonable.";
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: prose }
            }
          }
        });
        send({ id: msg.id, result: { stopReason: "end_turn" } });
        return;
      }

      if (promptText.includes("TRIGGER_EXECUTOR_ERROR_LIVE_BYTES")) {
        // The bytes a live Antigravity session stored as its reply: one
        // message wrapped in newlines. Streamed as two chunks split mid-line.
        const live = "\n" + executorError + "\n";
        const cut = live.indexOf("generating");
        for (const text of [live.slice(0, cut), live.slice(cut)]) {
          send({
            method: "session/update",
            params: {
              sessionId: sid,
              update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } }
            }
          });
        }
        send({ id: msg.id, result: { stopReason: "end_turn" } });
        return;
      }

      if (promptText.includes("TRIGGER_EXECUTOR_ERROR")) {
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: executorError }
            }
          }
        });
        send({ id: msg.id, result: { stopReason: "end_turn" } });
        return;
      }

      if (promptText.includes("TRIGGER_JSONRPC_QUOTA_ERROR")) {
        send({
          id: msg.id,
          error: {
            code: -32000,
            message: "RESOURCE_EXHAUSTED: Individual quota reached. Resets in 1h2m3s."
          }
        });
        return;
      }

      if (promptText.includes("TRIGGER_PROSE_MENTION")) {
        const prose =
          "I checked the logs and saw:\n" +
          quotaChunk.trim() +
          "\nThat message comes from an upstream quota limit.";
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: prose }
            }
          }
        });
        send({ id: msg.id, result: { stopReason: "end_turn" } });
        return;
      }

      send({
        method: "session/update",
        params: {
          sessionId: sid,
          update: {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: "delivered after reset" }
          }
        }
      });
      send({ id: msg.id, result: { stopReason: "end_turn" } });
      return;
    }

    send({ id: msg.id, result: {} });
  });
  """

  # The Antigravity CLI the recovery check launches, standing in for the pinned
  # `agy acp` on the same provider account as the adapter above, with the
  # initialize, session/new, session/set_config_option (reading the selected
  # model back), session/prompt and session/close shapes of
  # test/antigravity_recovery_check_test.exs. It records every request with the
  # HOME it was started in and the sign-in token and settings it found there,
  # and answers the
  # check from the shared provider state: `exhausted` gives the quota notice,
  # `unclear` gives a reply that is not the requested answer, and `recovered`
  # gives exactly {"ok":true}.
  @recovery_acp ~S"""
  const fs = require("node:fs");
  const [capturePath, statePath, heldModel] = process.argv.slice(2);
  const tokenPath = require("node:path").join(
    process.env.HOME,
    ".gemini",
    "antigravity-cli",
    "antigravity-oauth-token"
  );
  const token = fs.existsSync(tokenPath) ? fs.readFileSync(tokenPath, "utf8") : null;
  const settingsPath = require("node:path").join(
    process.env.HOME,
    ".gemini",
    "antigravity-cli",
    "settings.json"
  );
  const settings = fs.existsSync(settingsPath) ? fs.readFileSync(settingsPath, "utf8") : null;
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const quotaNotice =
    "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 27m52s.\n";
  const send = (obj) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...obj }) + "\n");
  const record = (msg) =>
    fs.appendFileSync(
      capturePath,
      JSON.stringify({
        method: msg.method,
        params: msg.params,
        home: process.env.HOME,
        token,
        settings,
        args: process.argv.slice(5)
      }) + "\n"
    );
  const chunk = (sessionId, text) =>
    send({
      method: "session/update",
      params: {
        sessionId,
        update: { sessionUpdate: "agent_message_chunk", messageId: "m1", content: { type: "text", text } }
      }
    });

  rl.on("line", (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line);
    if (msg.id === undefined) return;
    record(msg);

    if (msg.method === "initialize") {
      send({
        id: msg.id,
        result: {
          protocolVersion: 1,
          agentCapabilities: {
            loadSession: true,
            sessionCapabilities: { close: {} },
            _meta: { antigravity: { systemPrompt: { append: true } } }
          }
        }
      });
    } else if (msg.method === "authenticate") {
      send({ id: msg.id, result: {} });
    } else if (msg.method === "session/new") {
      send({
        id: msg.id,
        result: {
          sessionId: "agy-recovery-" + process.pid,
          configOptions: [
            {
              id: "model",
              currentValue: "gemini-default",
              options: [
                { value: "gemini-default", name: "Gemini Default" },
                { value: heldModel, name: heldModel }
              ]
            }
          ]
        }
      });
    } else if (msg.method === "session/set_config_option") {
      // ACP answers with the session's config options, the model now current.
      send({
        id: msg.id,
        result: {
          configOptions: [
            {
              id: "model",
              currentValue: msg.params.value,
              options: [
                { value: "gemini-default", name: "Gemini Default" },
                { value: heldModel, name: heldModel }
              ]
            }
          ]
        }
      });
    } else if (msg.method === "session/close") {
      send({ id: msg.id, result: {} });
    } else if (msg.method === "session/prompt") {
      const sid = msg.params.sessionId;
      const state = fs.readFileSync(statePath, "utf8").trim();
      if (state === "recovered") chunk(sid, '{"ok":true}');
      else if (state === "unclear") chunk(sid, "I cannot do that right now.");
      else chunk(sid, quotaNotice);
      send({ id: msg.id, result: { stopReason: "end_turn" } });
    } else {
      send({ id: msg.id, error: { code: -32601, message: "Method not found" } });
    }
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
      for key <- [
            :base_dir,
            :autostart,
            :local_host_name,
            :antigravity_interactive,
            :antigravity_cli,
            :antigravity_native_home,
            :antigravity_cli_pins
          ],
          into: %{} do
        {key, Application.fetch_env(:tightbeam, key)}
      end

    nonce = System.unique_integer([:positive])
    scratch = Path.join(System.tmp_dir!(), "antigravity-quota-e2e-#{nonce}")
    runtime = Tightbeam.GuardRuntimeFixture.prepare!(scratch, "antigravity_quota_unused.exs")
    base = runtime.base

    on_exit(fn ->
      Enum.each(saved_env, fn
        {key, {:ok, value}} -> Application.put_env(:tightbeam, key, value)
        {key, :error} -> Application.delete_env(:tightbeam, key)
      end)

      File.rm_rf!(scratch)
    end)

    db_name = :"agy_quota_e2e_db_#{nonce}"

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

    fake_script = Path.join(base, "fake_antigravity_acp.js")
    capture_path = Path.join(base, "captured_prompts.jsonl")
    provider_state = Path.join(base, "provider_state")
    File.write!(provider_state, "exhausted")
    File.write!(fake_script, @fake_acp)

    Application.put_env(:tightbeam, :base_dir, base)
    Application.put_env(:tightbeam, :autostart, false)
    Application.put_env(:tightbeam, :local_host_name, @host)
    Application.put_env(:tightbeam, :antigravity_interactive, true)
    Application.put_env(:tightbeam, :antigravity_cli, "/fixture/agy")
    Application.put_env(:tightbeam, :antigravity_native_home, "/fixture/antigravity/home")

    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})

    lane_sup = :"agy_quota_lane_sup_#{nonce}"
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: lane_sup})

    adapter =
      start_supervised!(
        {Adapter,
         harness: :antigravity,
         cmd: [System.find_executable("node"), fake_script],
         env: [
           {"CAPTURE_PATH", capture_path},
           {"QUOTA_CHUNK", @quota_chunk},
           {"EXECUTOR_ERROR", @executor_error},
           {"HELD_MODEL", @model},
           {"PROVIDER_STATE_PATH", provider_state}
         ],
         cwd: base,
         db: db}
      )

    start_supervised!({CoordinatorStub, adapter})

    catalog =
      start_supervised!(
        {CatalogStub,
         %{
           {@host, "antigravity"} => [
             %{
               family: @model,
               context: nil,
               display_name: "Gemini 4 Neon",
               name: "Gemini 4 Neon",
               efforts: [],
               max_input_tokens: 200_000,
               capabilities: %{},
               provider: :antigravity
             }
           ]
         }}
      )

    config = %{
      base_dir: base,
      cwd: base,
      db: db,
      provider_accounts_enabled: true,
      port: 0,
      default_harness: :antigravity,
      default_model: Model.new(@model),
      max_live_sessions_per_user: 50,
      wake_tick_ms: 1_000,
      onboarding_lease_ms: 1_800_000,
      model_catalog: catalog,
      credential_status: fn _provider, _machine -> :onboarded end,
      patch_adapter: fn _harness, _path -> :ok end
    }

    {Tightbeam.LaneManager, gateway_lane_opts} =
      config
      |> Gateway.children()
      |> Enum.find(&match?({Tightbeam.LaneManager, _}, &1))

    runner = Keyword.fetch!(gateway_lane_opts, :runner)
    on_terminal = Keyword.fetch!(gateway_lane_opts, :on_terminal)

    owner = self()

    lane_manager =
      start_supervised!(
        {LaneManager,
         db: db,
         lane_sup: lane_sup,
         task_sup: Tightbeam.TurnTaskSupervisor,
         wake_scheduler: Tightbeam.WakeScheduler,
         runner: runner,
         on_terminal: fn session_key, seq ->
           on_terminal.(session_key, seq)
           send(owner, {:turn_terminal, session_key, seq})
         end,
         interval: 60_000,
         name: Tightbeam.LaneManager}
      )

    for key <- ["agy-1", "agy-2"] do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: @user,
        origin: "user:#{@user}",
        archetype: "default",
        host: @host,
        harness: "antigravity",
        provider: "antigravity",
        model: Model.new(@model)
      })
    end

    %{
      db: db,
      base: base,
      capture_path: capture_path,
      provider_state: provider_state,
      lane_manager: lane_manager
    }
  end

  test "quota warning chunk fails the turn, fences Antigravity until reset, and normal prose mentioning quota delivers without fencing",
       ctx do
    # 1. Negative case: normal assistant prose discussing "Individual quota reached"
    # delivers cleanly and must NOT raise a fence or schedule a reset wake.
    prose_seq = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", "TRIGGER_PROSE_MENTION")
    assert_receive {:turn_terminal, "agy-1", ^prose_seq}, 10_000

    assert {:ok, [["delivered", nil]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [prose_seq])

    assert Enum.any?(
             Projection.list_after(ctx.db, "agy-1", nil, 50),
             &(&1.role == "assistant" and String.contains?(&1.content, "Individual quota reached"))
           )

    refute HarnessProcess.parked?(ctx.db, @adapter_key)
    assert open_incidents(ctx.db) == []
    assert rate_limit_reset_wakes(ctx.db) == []

    # 2. Positive case: Antigravity streams only the "⚠ Individual quota reached..."
    # warning chunk with stopReason "end_turn". The adapter must convert it to a typed
    # rate-limit failure, open an authoritative incident, fence the adapter, and
    # schedule RateLimitReset at observed_at + 27m52s.
    delivered_replies_before =
      ctx.db
      |> Projection.list_after("agy-1", nil, 50)
      |> Enum.count(
        &(&1.role == "assistant" and not String.starts_with?(&1.content, "[turn failed]"))
      )

    quota_seq = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", "TRIGGER_QUOTA_WARNING")
    assert_receive {:turn_terminal, "agy-1", ^quota_seq}, 10_000

    assert {:ok, [["failed", error]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [quota_seq])

    assert is_binary(error)
    assert error =~ "Individual quota reached"
    assert error =~ "Resets in 27m52s."

    messages_after = Projection.list_after(ctx.db, "agy-1", nil, 50)

    delivered_replies_after =
      Enum.count(
        messages_after,
        &(&1.role == "assistant" and not String.starts_with?(&1.content, "[turn failed]"))
      )

    assert delivered_replies_after == delivered_replies_before

    assert Enum.any?(
             messages_after,
             &(String.starts_with?(&1.content, "[turn failed]") and
                 String.contains?(&1.content, "Individual quota reached"))
           )

    assert [[incident_id, "antigravity", @host, "rate-limit-dead", "open"]] =
             open_incidents(ctx.db)

    assert {:ok, [["authoritative-provider", observed_at]]} =
             DB.query(
               ctx.db,
               """
               SELECT evidenceKind, observedAt FROM harness_health_observations
               WHERE incidentId=?1
               """,
               [incident_id]
             )

    expected_reset_at = observed_at + (27 * 60 + 52) * 1_000
    assert HarnessProcess.parked?(ctx.db, @adapter_key)

    assert [[wake_id, "pending", ^expected_reset_at]] = rate_limit_reset_wakes(ctx.db)

    assert {:ok, {:deferred, :before_reset}} =
             RateLimitReset.release(ctx.db, %{wake_id: wake_id})

    assert HarnessProcess.parked?(ctx.db, @adapter_key)

    # 3. Subsequent turns on Antigravity must stay queued and NOT dispatch into the
    # fenced ACP adapter before reset.
    prompt_count_before_hold = length(captured_prompts(ctx.capture_path))

    queued_seq = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-2", "AFTER_RESET_WORK")
    [{lane_pid, _}] = Registry.lookup(Tightbeam.LaneRegistry, "agy-2")
    _ = :sys.get_state(lane_pid)

    assert {:ok, [["queued"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [queued_seq])

    assert length(captured_prompts(ctx.capture_path)) == prompt_count_before_hold

    # Marking the login signed in, after a usage read or a new sign-in, does not
    # lift the hold by itself: only a recovery check that reaches the provider
    # (covered below) or the scheduled reset ends it.
    assert {:ok, :ok} =
             ProviderAccounts.record_existing_shared(
               ctx.db,
               @host,
               :antigravity,
               :antigravity,
               :subscription,
               "unknown",
               "never_verified",
               nil,
               nil,
               serving: false
             )

    login = fn -> ProviderAccounts.for_slot(ctx.db, @host, "antigravity", "shared") end
    assert {:ok, :ok} = AccountLogin.mark_found_login_working(ctx.db, login.())
    assert %{"loginState" => "signed_in", "signedInAt" => nil} = login.()

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(ctx.db, login.()["id"], %{
               "identityReason" => "not_checked"
             })

    refute HarnessProcess.route_parked?(ctx.db, @adapter_key)
    assert HarnessProcess.parked?(ctx.db, @adapter_key)

    # 4. Once the scheduled reset deadline arrives, the wake releases the fence,
    # the queued turn dispatches and delivers, and the open incident resolves.
    past = System.system_time(:millisecond) - 1_000

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE wakes SET dueAt=?1 WHERE wakeId=?2", [past, wake_id])

    start_supervised!(
      {Wakes,
       db: ctx.db,
       name: Tightbeam.WakeScheduler,
       deliver: fn _ -> :retry end,
       internal_consumers: %{"rate_limit_reset" => &RateLimitReset.release(ctx.db, &1)}}
    )

    assert_receive {:turn_terminal, "agy-2", ^queued_seq}, 10_000

    refute HarnessProcess.parked?(ctx.db, @adapter_key)
    assert [[wake_id, "fired", past]] == rate_limit_reset_wakes(ctx.db)

    assert {:ok, [["delivered", nil]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [queued_seq])

    assert Enum.any?(
             Projection.list_after(ctx.db, "agy-2", nil, 50),
             &(&1.role == "assistant" and &1.content == "delivered after reset")
           )

    assert HarnessHealth.get(ctx.db, incident_id).state == "resolved"
  end

  # Incident regression (wi_4286991d), synthetic: the provider, the Antigravity
  # CLI and the reset clock are stand-ins and no credential is used. This is not
  # a live canary; it proves what Tightbeam does with each answer, not that the
  # provider answers this way. A quota-shaped refusal on an ordinary Neon turn
  # fences the exact Antigravity route. While the provider is still out, or its
  # answer is unclear, the operator's retry (the harness-health-retry path)
  # really asks the provider through the pinned CLI and keeps the same fence and
  # the same scheduled reset. Once the provider answers the check, the fence
  # lifts before the reset and ordinary Neon turns run again, as Codex and
  # Claude holds do.
  test "a recovery check that reaches the recovered provider lifts the Antigravity fence before its reset, and a quota or unclear answer keeps it",
       ctx do
    # 1. An ordinary Neon turn gets the provider's quota notice: the turn fails,
    # the exact route is fenced and the provider's reset is scheduled.
    held_seq = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", "NEON_PROVIDER_TURN held")
    assert_receive {:turn_terminal, "agy-1", ^held_seq}, 10_000

    assert {:ok, [["failed", error]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [held_seq])

    assert error =~ "Individual quota reached"

    assert [[incident_id, "antigravity", @host, "rate-limit-dead", "open"]] =
             open_incidents(ctx.db)

    assert {:ok, [[observed_at]]} =
             DB.query(
               ctx.db,
               "SELECT observedAt FROM harness_health_observations WHERE incidentId=?1",
               [incident_id]
             )

    reset_at = observed_at + (27 * 60 + 52) * 1_000
    assert HarnessProcess.parked?(ctx.db, @adapter_key)
    assert [[reset_wake, "pending", ^reset_at]] = rate_limit_reset_wakes(ctx.db)

    # The hold's recovery is scheduled, as a Codex or Claude hold's is.
    assert {:ok, [[_cycle, _due_at]]} =
             DB.query(
               ctx.db,
               "SELECT cycleId,dueAt FROM harness_health_recovery_schedules WHERE holdId=?1",
               [incident_id]
             )

    # Another Neon session's message waits behind the fence.
    queued_seq =
      enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-2", "NEON_PROVIDER_TURN queued")

    [{lane_pid, _}] = Registry.lookup(Tightbeam.LaneRegistry, "agy-2")
    _ = :sys.get_state(lane_pid)

    assert {:ok, [["queued"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [queued_seq])

    adapter_prompts = length(captured_prompts(ctx.capture_path))
    recovery = configure_recovery_agy!(ctx.base)
    task_sup = start_supervised!(Task.Supervisor)

    # 2. Still exhausted: the check reaches the provider and gets the quota
    # notice. The check fails; the fence and the reset stay exactly as they were.
    assert [{route, "failed", excerpt}] = retry_cycle!(ctx, task_sup, incident_id)
    assert excerpt =~ "Individual quota reached"
    assert_held_route(ctx, route, incident_id, reset_wake, reset_at, queued_seq)
    assert_checked_provider(recovery, 1)

    # 3. An unclear answer is not room: the check is inconclusive and the fence
    # and the reset stay as they were.
    File.write!(ctx.provider_state, "unclear")
    assert [{route, "inconclusive", excerpt}] = retry_cycle!(ctx, task_sup, incident_id)
    assert excerpt =~ "not the requested answer"
    assert_held_route(ctx, route, incident_id, reset_wake, reset_at, queued_seq)
    assert_checked_provider(recovery, 2)

    # Nothing reached the fenced adapter while the route was held.
    assert length(captured_prompts(ctx.capture_path)) == adapter_prompts

    # 4. The provider has room again, well before the scheduled reset. The check
    # gets exactly {"ok":true}, the hold resolves and the exact fence lifts.
    File.write!(ctx.provider_state, "recovered")
    assert [{route, "succeeded", nil}] = retry_cycle!(ctx, task_sup, incident_id)
    assert_route(route)
    assert_checked_provider(recovery, 3)

    released_at = System.system_time(:millisecond)
    assert released_at < reset_at
    assert HarnessHealth.get(ctx.db, incident_id).state == "resolved"
    refute HarnessProcess.parked?(ctx.db, @adapter_key)

    # The reset did not lift it: its wake has not fired.
    refute Enum.any?(rate_limit_reset_wakes(ctx.db), &match?([^reset_wake, "fired", _], &1))

    # 5. The message that waited runs, and a new ordinary Neon turn succeeds.
    assert_receive {:turn_terminal, "agy-2", ^queued_seq}, 15_000

    assert {:ok, [["delivered", nil]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [queued_seq])

    assert "delivered after recovery" in delivered_replies(ctx.db, "agy-2")

    after_seq =
      enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", "NEON_PROVIDER_TURN after recovery")

    assert_receive {:turn_terminal, "agy-1", ^after_seq}, 15_000

    assert {:ok, [["delivered", nil]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [after_seq])

    assert "delivered after recovery" in delivered_replies(ctx.db, "agy-1")
    assert open_incidents(ctx.db) == []
    refute HarnessProcess.parked?(ctx.db, @adapter_key)
  end

  # Runs one operator retry cycle to its end and returns each route check as
  # {route, outcome, errorExcerpt}.
  defp retry_cycle!(ctx, task_sup, incident_id) do
    assert {:ok, cycle_id} = RecoverySchedule.retry_now(ctx.db, incident_id)

    assert Enum.any?(
             RecoverySchedule.fire_due(ctx.db, System.system_time(:millisecond)),
             &(&1["cycle_id"] == cycle_id)
           )

    assert :ok = RecoveryCheck.start_cycle(ctx.db, ctx.base, task_sup, incident_id, cycle_id)

    # The check records its outcome before its task exits.
    for check <- Task.Supervisor.children(task_sup) do
      ref = Process.monitor(check)
      assert_receive {:DOWN, ^ref, :process, ^check, _reason}, 60_000
    end

    {:ok, rows} =
      DB.query(
        ctx.db,
        """
        SELECT routeJson, outcome, errorExcerpt FROM harness_health_recovery_checks
        WHERE holdId=?1 AND cycleId=?2 ORDER BY routeKey
        """,
        [incident_id, cycle_id]
      )

    for [route_json, outcome, excerpt] <- rows, do: {JSON.decode!(route_json), outcome, excerpt}
  end

  # The check asked about the exact route the incident fenced.
  defp assert_route(route) do
    assert %{
             "harness" => "antigravity",
             "host" => @host,
             "sharedAccount" => "shared",
             "model" => @model
           } = route
  end

  defp assert_held_route(ctx, route, incident_id, reset_wake, reset_at, queued_seq) do
    assert_route(route)

    assert [[^incident_id, "antigravity", @host, "rate-limit-dead", "open"]] =
             open_incidents(ctx.db)

    assert HarnessProcess.parked?(ctx.db, @adapter_key)
    assert [[^reset_wake, "pending", ^reset_at]] = rate_limit_reset_wakes(ctx.db)

    assert {:ok, [["queued"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [queued_seq])
  end

  # The `count`th check really reached the provider: the pinned CLI started in a
  # private home of its own holding the held login's sign-in, not in the login's
  # profile, opened a conversation in a throwaway workspace there, selected the
  # held model, sent the check's request and closed the conversation. The
  # private home is gone afterwards, and every check had a fresh one.
  defp assert_checked_provider(recovery, count) do
    requests = recovery_requests(recovery.capture)
    assert Enum.all?(requests, &(&1["args"] == ["--disable-telemetry"]))
    assert Enum.all?(requests, &(&1["token"] == recovery.token))
    assert Enum.all?(requests, &(&1["settings"] == recovery.settings))

    launched = launches(requests)
    assert length(launched) == count
    homes = Enum.map(launched, fn [%{"home" => home} | _] -> home end)
    assert length(Enum.uniq(homes)) == count
    check = List.last(launched)
    home = List.last(homes)
    assert Enum.all?(check, &(&1["home"] == home))
    assert ["antigravity", "home", _digest, "sandboxes" | _] = Enum.reverse(Path.split(home))
    refute home == recovery.native
    refute File.exists?(home |> Path.dirname() |> Path.dirname())
    steps = ~w(session/new session/set_config_option session/prompt session/close)
    assert check |> Enum.map(& &1["method"]) |> Enum.filter(&(&1 in steps)) == steps

    assert [%{"params" => %{"cwd" => workspace}}] =
             Enum.filter(check, &(&1["method"] == "session/new"))

    assert Path.dirname(workspace) == home
    assert Path.basename(workspace) =~ ~r/\Acatalog-recovery-/

    assert [%{"params" => %{"configId" => "model", "value" => @model}}] =
             Enum.filter(check, &(&1["method"] == "session/set_config_option"))

    assert [%{"params" => %{"prompt" => [%{"type" => "text", "text" => text}]}}] =
             Enum.filter(check, &(&1["method"] == "session/prompt"))

    assert text == ~s(Reply with exactly {"ok":true}.)
  end

  # The recorded requests of each CLI launch, in order: a launch starts with
  # initialize.
  defp launches(requests) do
    requests
    |> Enum.reduce([], fn
      %{"method" => "initialize"} = request, acc -> [[request] | acc]
      request, [launch | acc] -> [launch ++ [request] | acc]
    end)
    |> Enum.reverse()
  end

  # Pins a stand-in `agy` for the recovery check, as the verified release the
  # gateway accepts, with a private native profile signed in with a placeholder.
  defp configure_recovery_agy!(base) do
    native = Path.join(base, "antigravity-native")
    profile = Path.join([native, ".gemini", "antigravity-cli"])
    File.mkdir_p!(profile)
    for dir <- [native, Path.join(native, ".gemini"), profile], do: File.chmod!(dir, 0o700)
    token = ~s({"access_token":"placeholder-#{System.unique_integer([:positive])}"})
    token_path = Path.join(profile, "antigravity-oauth-token")
    File.write!(token_path, token)
    File.chmod!(token_path, 0o600)
    # The profile's settings, as Tightbeam writes them before a launch.
    :ok = Antigravity.prepare_cli_home(native)
    settings = File.read!(Path.join(profile, "settings.json"))

    script = Path.join(base, "recovery_acp.js")
    capture = Path.join(base, "recovery_requests.jsonl")
    File.write!(script, @recovery_acp)

    agy = Path.join(base, "agy")

    # The launch clears the environment, so the stand-in names everything itself.
    File.write!(agy, """
    #!/bin/sh
    exec '#{System.find_executable("node")}' '#{script}' '#{capture}' '#{Path.join(base, "provider_state")}' '#{@model}' "$@"
    """)

    File.chmod!(agy, 0o755)

    platform =
      Antigravity.runtime_platform(
        :os.type(),
        to_string(:erlang.system_info(:system_architecture))
      )

    digest = :crypto.hash(:sha256, File.read!(agy)) |> Base.encode16(case: :lower)

    Application.put_env(:tightbeam, :antigravity_cli, agy)
    Application.put_env(:tightbeam, :antigravity_native_home, native)

    Application.put_env(:tightbeam, :antigravity_cli_pins, %{
      digest => %{"platform" => Atom.to_string(platform), "version" => "stand-in", "args" => []}
    })

    %{native: native, capture: capture, token: token, settings: settings}
  end

  defp recovery_requests(path) do
    case File.read(path) do
      {:ok, body} -> body |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  test "executor error message fails the turn without an assistant reply, and prose quoting it is delivered",
       ctx do
    prose_seq =
      enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", "TRIGGER_EXECUTOR_ERROR_PROSE")

    assert_receive {:turn_terminal, "agy-1", ^prose_seq}, 10_000

    assert {:ok, [["delivered", nil]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [prose_seq])

    assert Enum.any?(
             Projection.list_after(ctx.db, "agy-1", nil, 50),
             &(&1.role == "assistant" and String.contains?(&1.content, "agent executor error"))
           )

    replies_before = delivered_replies(ctx.db, "agy-1")
    failed_marker = "[turn failed]\n\nThe agent could not answer the message above: "

    for trigger <- ["TRIGGER_EXECUTOR_ERROR", "TRIGGER_EXECUTOR_ERROR_LIVE_BYTES"] do
      markers_before = turn_failed_markers(ctx.db, "agy-1")
      seq = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", trigger)
      assert_receive {:turn_terminal, "agy-1", ^seq}, 10_000

      assert {:ok, [["failed", error]]} =
               DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [seq])

      # The recorded reason renders as the notice itself, trimmed, with no
      # error-map or code residue.
      assert Gateway.recorded_turn_failure_sentence(error) == @executor_error

      assert [marker] = turn_failed_markers(ctx.db, "agy-1") -- markers_before
      assert String.starts_with?(marker, failed_marker <> @executor_error)
      refute marker =~ "-32000"
      refute marker =~ "%{"

      # No assistant reply was posted for the failed turn.
      assert delivered_replies(ctx.db, "agy-1") == replies_before
    end
  end

  defp delivered_replies(db, session_key) do
    db
    |> Projection.list_after(session_key, nil, 200)
    |> Enum.filter(
      &(&1.role == "assistant" and not String.starts_with?(&1.content, "[turn failed]"))
    )
    |> Enum.map(& &1.content)
  end

  defp turn_failed_markers(db, session_key) do
    db
    |> Projection.list_after(session_key, nil, 200)
    |> Enum.filter(&String.starts_with?(&1.content, "[turn failed]"))
    |> Enum.map(& &1.content)
  end

  test "direct ACP JSON-RPC quota error fences Antigravity and schedules reset from relative duration",
       ctx do
    seq = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", "TRIGGER_JSONRPC_QUOTA_ERROR")
    assert_receive {:turn_terminal, "agy-1", ^seq}, 10_000

    assert {:ok, [["failed", error]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [seq])

    assert error =~ "RESOURCE_EXHAUSTED"
    assert error =~ "Resets in 1h2m3s."

    assert [[incident_id, "antigravity", @host, "rate-limit-dead", "open"]] =
             open_incidents(ctx.db)

    assert {:ok, [["authoritative-provider", observed_at]]} =
             DB.query(
               ctx.db,
               """
               SELECT evidenceKind, observedAt FROM harness_health_observations
               WHERE incidentId=?1
               """,
               [incident_id]
             )

    expected_reset_at = observed_at + (1 * 3_600 + 2 * 60 + 3) * 1_000
    assert HarnessProcess.parked?(ctx.db, @adapter_key)
    assert [[_wake_id, "pending", ^expected_reset_at]] = rate_limit_reset_wakes(ctx.db)
  end

  test "turn with prior tool execution, non-end_turn stop_reason, or multiple messages is not converted into a replayable rate-limit failure",
       ctx do
    for prompt <- [
          "TRIGGER_TOOL_THEN_QUOTA",
          "TRIGGER_NON_END_TURN_QUOTA",
          "TRIGGER_MULTI_MESSAGE_QUOTA"
        ] do
      seq = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", prompt)
      assert_receive {:turn_terminal, "agy-1", ^seq}, 10_000

      assert {:ok, [["delivered", nil]]} =
               DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [seq])
    end

    refute HarnessProcess.parked?(ctx.db, @adapter_key)
    assert open_incidents(ctx.db) == []
    assert rate_limit_reset_wakes(ctx.db) == []
  end

  defp enqueue_and_dispatch(db, lane_manager, session_key, content) do
    {:appended, message} =
      Projection.append(db, %{
        session_key: session_key,
        role: "user",
        sender: "user:#{@user}",
        content: content,
        attachments: []
      })

    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: message.id,
        origin: "user:#{@user}",
        prompt: content
      })

    :ok = LaneManager.ensure_lane(lane_manager, session_key)
    seq
  end

  defp open_incidents(db) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT id, harness, host, failureClass, state
        FROM harness_health_incidents
        WHERE state='open'
        ORDER BY openedAt ASC, id ASC
        """
      )

    rows
  end

  defp rate_limit_reset_wakes(db) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT wakeId, state, dueAt
        FROM wakes
        WHERE consumer='rate_limit_reset'
        ORDER BY createdAt ASC, wakeId ASC
        """
      )

    rows
  end

  defp captured_prompts(path) do
    case File.read(path) do
      {:ok, body} ->
        body
        |> String.split("\n", trim: true)
        |> Enum.map(&JSON.decode!/1)

      {:error, :enoent} ->
        []
    end
  end
end
