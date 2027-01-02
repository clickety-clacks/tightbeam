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

  alias Tightbeam.Acp.Adapter
  alias Tightbeam.GatewayTurnFixture.CoordinatorStub
  alias Tightbeam.HarnessHealth.AccountLogin

  @host "testhost"
  @user "tester"
  @model "gemini-test"
  @adapter_key {:antigravity, "shared", @host}
  @quota_chunk "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 27m52s.\n"

  @executor_error "⚠ agent executor error: generating and executing: A response attempt was discarded due to an unspecified provider stop reason\nOutput retries exhausted after 4 attempts"

  @fake_acp ~S"""
  const fs = require("node:fs");
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const capturePath = process.env.CAPTURE_PATH;
  const quotaChunk = process.env.QUOTA_CHUNK;
  const executorError = process.env.EXECUTOR_ERROR;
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
              currentValue: "gemini-test",
              options: [{ value: "gemini-test", name: "Gemini Test" }]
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
              currentValue: "gemini-test",
              options: [{ value: "gemini-test", name: "Gemini Test" }]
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

      if (promptText.includes("TRIGGER_ORDINARY_CANCEL")) {
        if (promptText.includes("WITH_WORK")) {
          send({method: "session/update", params: {sessionId: sid, update: {
            sessionUpdate: "tool_call", toolCallId: "completed-before-cancel",
            title: "shell", status: "completed"
          }}});
          send({method: "session/update", params: {sessionId: sid, update: {
            sessionUpdate: "agent_message_chunk",
            content: {type: "text", text: "Useful partial report before cancellation."}
          }}});
        }
        send({ id: msg.id, result: { stopReason: "cancelled" } });
        return;
      }

      if (promptText.includes("TRIGGER_PERMISSION_REFUSED")) {
        send({id: 900, method: "session/request_permission", params: {
          sessionId: sid,
          toolCall: {kind: "execute", rawInput: {CommandLine: "true"}},
          options: [{optionId: "allow-once", kind: "allow_once"}]
        }});
        const permissionReply = (line) => {
          const response = JSON.parse(line);
          if (response.id !== 900 || !response.result?.outcome) return;
          rl.off("line", permissionReply);
          record({permissionOutcome: response.result.outcome});
          if (promptText.includes("WITH_REPLY")) {
            send({method: "session/update", params: {sessionId: sid, update: {
              sessionUpdate: "agent_message_chunk",
              content: {type: "text", text: "The command was refused. Here is the source review."}
            }}});
          }
          send({id: msg.id, result: {stopReason: "end_turn"}});
        };
        rl.on("line", permissionReply);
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
            :antigravity_native_home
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
           {"EXECUTOR_ERROR", @executor_error}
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
               display_name: "Gemini Test",
               name: "Gemini Test",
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
      lane_manager: lane_manager
    }
  end

  # This scripted peer checks only Tightbeam's settlement/recovery contract.
  # It is not evidence of a provider's permission semantics or incident frames.
  test "ordinary Antigravity cancellation cannot settle as an empty delivered turn", ctx do
    {seq, assignment} = dispatch_review(ctx, "TRIGGER_ORDINARY_CANCEL")
    assert_receive {:turn_terminal, "agy-1", ^seq}, 10_000

    assert {:ok, [["failed_unknown", error]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [seq])

    assert is_binary(error)
    assert error =~ "cancel"
    messages = Projection.list_after(ctx.db, "agy-1", nil, 50)
    refute Enum.any?(messages, &(&1.role == "assistant" and &1.content == ""))
    assert Enum.any?(messages, &String.starts_with?(&1.content, "[turn failed]"))
    assert_recovery_and_no_replay(ctx, seq, assignment, "TRIGGER_ORDINARY_CANCEL")
  end

  test "cancellation retains useful output and preceding work without claiming delivery", ctx do
    {seq, assignment} = dispatch_review(ctx, "TRIGGER_ORDINARY_CANCEL_WITH_WORK")

    assert_receive {:turn_terminal, "agy-1", ^seq}, 10_000

    assert {:ok, [["failed_unknown"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    messages = Projection.list_after(ctx.db, "agy-1", nil, 50)
    assert Enum.any?(messages, &(&1.content == "Useful partial report before cancellation."))
    assert Enum.any?(messages, &String.starts_with?(&1.content, "[turn failed]"))
    assert_recovery_and_no_replay(ctx, seq, assignment, "TRIGGER_ORDINARY_CANCEL_WITH_WORK")
  end

  test "refused permission followed by an empty end_turn fails, while a useful reply survives",
       ctx do
    {seq, assignment} = dispatch_review(ctx, "TRIGGER_PERMISSION_REFUSED")
    assert_receive {:turn_terminal, "agy-1", ^seq}, 10_000

    assert {:ok, [["failed_unknown", error]]} =
             DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [seq])

    assert error =~ "permission_refused"
    assert_recovery_and_no_replay(ctx, seq, assignment, "TRIGGER_PERMISSION_REFUSED")

    assert Enum.any?(captured_prompts(ctx.capture_path), fn entry ->
             entry["permissionOutcome"] == %{"outcome" => "cancelled"}
           end)

    seq =
      enqueue_and_dispatch(
        ctx.db,
        ctx.lane_manager,
        "agy-2",
        "TRIGGER_PERMISSION_REFUSED_WITH_REPLY"
      )

    assert_receive {:turn_terminal, "agy-2", ^seq}, 10_000

    assert {:ok, [["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert Enum.any?(
             Projection.list_after(ctx.db, "agy-2", nil, 50),
             &(&1.content == "The command was refused. Here is the source review.")
           )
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

    # Marking the login signed in, after a usage read or a new sign-in, must not
    # take the hold off its timer: Antigravity has no recovery check to end it.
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

  defp dispatch_review(ctx, prompt) do
    assignment = "review-#{System.unique_integer([:positive])}"

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignments
                 (id, subject, holderKey, openedBySession, openedAt, state, holderHarness, holderProvider)
               VALUES (?1, 'Independent source review', 'agy-1', 'agy-2', 1, 'open',
                       'antigravity', 'antigravity')
               """,
               [assignment]
             )

    seq = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", prompt, assignment)
    {seq, assignment}
  end

  defp assert_recovery_and_no_replay(ctx, seq, assignment, prompt) do
    notice = fn ->
      DB.query(
        ctx.db,
        """
        SELECT sessionKey, assignmentId, prompt FROM wakes
        WHERE origin='health-redelivery-parent' AND prompt LIKE ?1
        """,
        ["%Source turn: #{seq};%"]
      )
    end

    assert {:ok, [["agy-2", ^assignment, recovery]]} = notice.()
    assert recovery =~ "No automatic retry was queued"
    assert recovery =~ "Should the original message be redelivered?"
    assert recovery =~ prompt

    # A successful later turn must neither erase custody nor release a replay.
    control = enqueue_and_dispatch(ctx.db, ctx.lane_manager, "agy-1", "COMPLETED_CONTROL")
    assert_receive {:turn_terminal, "agy-1", ^control}, 10_000

    assert {:ok, [["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [control])

    assert {:ok, [["open", "agy-1", "agy-2"]]} =
             DB.query(
               ctx.db,
               "SELECT state, holderKey, openedBySession FROM assignments WHERE id=?1",
               [assignment]
             )

    assert {:ok, [["failed_unknown"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert {:ok, [["agy-2", nil]]} =
             DB.query(
               ctx.db,
               """
               SELECT parentSessionKey, redeliveryTurnSeq FROM health_redelivery_attempts
               WHERE sourceTurnSeq=?1
               """,
               [seq]
             )

    assert {:ok, [["agy-2", ^assignment, ^recovery]]} = notice.()

    assert Enum.count(captured_prompts(ctx.capture_path), fn entry ->
             String.contains?(entry["prompt"] || "", prompt)
           end) == 1
  end

  defp enqueue_and_dispatch(db, lane_manager, session_key, content, assignment \\ nil) do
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
        prompt: content,
        assignment_id: assignment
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
