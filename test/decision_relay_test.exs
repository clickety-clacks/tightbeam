defmodule Tightbeam.DecisionRelayTest do
  # The relay is the real CLI started by Tightbeam.DecisionRelay against an
  # in-process gateway endpoint, with requests filed through the coordinator
  # hold filing path. The Harklight side is a stand-in (stands_in: Harklight
  # Agent and Server, test/support/fixtures/decision_relay/harklight-agent)
  # unless DECISION_RELAY_REAL_HARKLIGHT names a JSON file describing a real
  # Agent and Server with a synthetic enrolled identity:
  # {"agent", "identity_dir", "ca_file", "device_port", "restart"}, where
  # "restart" is a shell command that restarts the Server.
  use Tightbeam.TestCase, async: false
  @moduletag :tmp_dir

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, DecisionRelay, Devices, Escalation, Gateway, Model, Org, Rules, Schema}
  alias Tightbeam.Firehose.Hub
  alias Tightbeam.Wire.Router

  @owner "relay-owner"
  @other "other-owner"
  @cli Path.expand("../cli/target/release/tightbeam", __DIR__)
  @stand_in Path.expand("support/fixtures/decision_relay", __DIR__)
  @retry "Capacity is restored, retry now"
  @question "Every Tightbeam coordinator is held by provider usage limits. What should Tightbeam do?"

  setup %{tmp_dir: tmp} do
    db = :decision_relay_db
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Hub, name: Hub})
    :ok = Schema.ensure_all(db)
    Devices.add_user(db, @owner, true)
    Devices.add_user(db, @other, false)

    base = Path.join(tmp, "base")
    File.mkdir_p!(base)
    handlers = Gateway.handlers(%{db: db, base_dir: base, port: 0})
    Rules.load!(base, Map.keys(handlers))
    on_exit(fn -> Rules.load!(base, []) end)

    ctx =
      %{db: db, base: base, tmp: tmp, handlers: handlers, credential: "tbc_synthetic_relay"}
      |> listen(:listener)

    previous_enabled = Application.fetch_env(:tightbeam, :decision_request_relay_enabled)
    Application.delete_env(:tightbeam, :decision_request_relay_enabled)

    on_exit(fn ->
      case previous_enabled do
        {:ok, value} -> Application.put_env(:tightbeam, :decision_request_relay_enabled, value)
        :error -> Application.delete_env(:tightbeam, :decision_request_relay_enabled)
      end
    end)

    {:ok, Map.put(ctx, :harklight, harklight(tmp, base))}
  end

  test "off when Tightbeam has no Harklight connection", ctx do
    previous = System.get_env("HARKLIGHT_IDENTITY_DIR")
    System.delete_env("HARKLIGHT_IDENTITY_DIR")
    on_exit(fn -> if previous, do: System.put_env("HARKLIGHT_IDENTITY_DIR", previous) end)
    File.rm_rf!(Path.join(ctx.base, "harklight"))

    refute DecisionRelay.configured?(ctx.base)
    assert DecisionRelay.start_link(relay_opts(ctx)) == :ignore
    refute Tightbeam.DecisionRelayAllowlist.allowed?("decision-request-relay")

    id = file(ctx, @owner, "unconfigured")
    Process.sleep(2_000)
    refute File.exists?(Path.join(ctx.base, "decision-relay"))
    refute File.exists?(Path.join(ctx.base, "harklight-children"))
    assert status(ctx, id) == "open"
  end

  test "sends once per request across restarts and takes the message down when it closes",
       ctx do
    assert DecisionRelay.configured?(ctx.base)
    start_relay(ctx)
    assert Tightbeam.DecisionRelayAllowlist.allowed?("decision-request-relay")
    refute Tightbeam.DecisionRelayAllowlist.allowed?("other-relay")

    first = file(ctx, @owner, "first")
    foreign = file(ctx, @other, "foreign")
    [message] = await(fn -> sent(ctx, first) end)
    body = message["message"]["body"]
    assert body =~ "This is Tightbeam's own decision request"
    assert body =~ "No agent or model is involved."
    assert body =~ @question
    assert body =~ "tightbeam operator-rule #{first} --decision '#{@retry}' --as-user #{@owner}"
    assert body =~ "Replies here do not record a Tightbeam answer."
    assert message["sender"] == "app:tightbeam/decision-request-relay"

    # Relay stopped while a request is filed: catch-up sends it.
    stop_supervised!(DecisionRelay)
    second = file(ctx, @owner, "second", ["Wait"])
    start_relay(ctx)
    [second_message] = await(fn -> sent(ctx, second) end)
    assert second_message["message"]["body"] =~ "No retry choice is currently available."

    # Relay and Agent state lost: the derived operation finds the sent messages.
    stop_supervised!(DecisionRelay)
    File.rm_rf!(Path.join(ctx.base, "decision-relay"))
    start_relay(ctx)
    await(fn -> tracked_as_sent(ctx, [first, second]) end)

    # Gateway endpoint restart with a request filed while it was down.
    ctx = restart_listener(ctx)
    third = file(ctx, @owner, "third")
    await(fn -> sent(ctx, third) end)

    # Harklight Server restart (real Server only).
    if ctx.harklight.restart do
      {_, 0} = System.cmd("sh", ["-c", ctx.harklight.restart])
    end

    fourth = file(ctx, @owner, "fourth")
    await(fn -> sent(ctx, fourth) end)

    for id <- [first, second, third, fourth], do: assert(length(sent(ctx, id)) == 1)
    assert sent(ctx, foreign) == []

    # Withdrawn and answered requests stop asking.
    {:ok, _} =
      DB.transaction(ctx.db, fn txn -> Escalation.withdraw_coordinator_hold_in_txn(txn, first) end)

    await(fn -> retracted?(ctx, first) end)

    assert %{} =
             Escalation.operator_rule(ctx.db, %{
               origin: "user:" <> @owner,
               principal: {:user, @owner},
               params: %{request_id: second, decision: "Wait"}
             })

    await(fn -> retracted?(ctx, second) end)
    refute retracted?(ctx, third)
    assert status(ctx, second) == "ruled"
    assert status(ctx, third) == "open"
  end

  test "a failing relay leaves the decision request untouched", ctx do
    start_relay(ctx, [{"HARKLIGHT_DEVICE_PORT", "1"}])
    id = file(ctx, @owner, "unreachable")
    filed = row(ctx, id)
    await(fn -> File.exists?(relay_dir(ctx)) end)
    attempts = agent_calls(ctx)
    Process.sleep(5_000)

    # The gateway keeps starting the failed relay again (stand-in records each call).
    if ctx.harklight.stand_in, do: assert(agent_calls(ctx) > attempts + 2)

    assert row(ctx, id) == filed
    assert status(ctx, id) == "open"
    assert sent(ctx, id) == []

    # Once Harklight is reachable the same request is sent once.
    stop_supervised!(DecisionRelay)
    start_relay(ctx)
    await(fn -> sent(ctx, id) end)
    assert row(ctx, id) == filed
  end

  test "a pending send is retried with the same operation while the watch stays idle", ctx do
    if ctx.harklight.stand_in do
      server = ctx.harklight.server
      File.mkdir_p!(server)
      File.write!(Path.join(server, "fail-execute-once"), "")
      start_relay(ctx)
      id = file(ctx, @owner, "transient")

      [message] = await(fn -> sent(ctx, id) end)
      refute File.exists?(Path.join(server, "fail-execute-once"))

      calls = calls(ctx)

      op =
        Enum.find_value(calls, fn [cmd | args] ->
          cmd == "send" and "--prepare" in args and op_id(args)
        end)

      assert Enum.any?(calls, fn [cmd | args] -> cmd == "retry" and op_id(args) == op end)
      # One relay process the whole time: the retry ran on the idle watch, not a restart.
      assert Enum.count(calls, &(hd(&1) == "journal-id")) == 1
      assert message["sender"] == "app:tightbeam/decision-request-relay"
    end
  end

  test "an owner's session retiring does not restart the relay", ctx do
    start_relay(ctx)
    before = file(ctx, @owner, "before-retirement")
    await(fn -> sent(ctx, before) end)
    relay = relay_port()
    retiring = session(ctx, "retiring")

    log =
      capture_log(fn ->
        # Retiring any session the owner holds closes the owner's change feeds.
        Org.retire(ctx.db, retiring.session_key, "user:" <> @owner)
        later = file(ctx, @owner, "after-retirement")
        assert [_] = await(fn -> sent(ctx, later) end)
      end)

    assert log =~ "decision-watch: gateway policy closed the connection"
    assert log =~ "decision watch ended; subscribing again"
    refute log =~ "exited"
    assert relay_port() == relay
    assert length(sent(ctx, before)) == 1
  end

  test "a request that is not a coordinator hold is set aside, not retried", ctx do
    start_relay(ctx)
    raiser = session(ctx, "raiser")
    asked = session(ctx, "asked")
    answered = ask(ctx, raiser, asked, "Which build should I use?")
    withdrawn = ask(ctx, raiser, asked, "Which host should I use?")

    refute match?(
             %{code: _},
             Escalation.answer(ctx.db, %{
               verb: "answer",
               origin: "session:" <> asked.session_key,
               principal: {:session, asked.session_key},
               session_key: nil,
               params: %{request_id: answered, answer: "The current build"}
             })
           )

    refute match?(
             %{code: _},
             Escalation.withdraw(ctx.db, %{
               verb: "withdraw",
               origin: "session:" <> raiser.session_key,
               principal: {:session, raiser.session_key},
               session_key: nil,
               params: %{request_id: withdrawn, reason: "No longer needed"}
             })
           )

    assert status(ctx, answered) == "answered"
    assert status(ctx, withdrawn) == "withdrawn"

    # Both are read once and settled; nothing is left waiting to retry.
    await(fn ->
      Enum.all?([answered, withdrawn], fn id ->
        case tracked(ctx, id) do
          %{"phase" => "ignored"} = record -> not Map.has_key?(record, "retry")
          _ -> false
        end
      end)
    end)

    hold = file(ctx, @owner, "after-agent-requests")
    await(fn -> sent(ctx, hold) end)
    assert sent(ctx, answered) == []
    assert sent(ctx, withdrawn) == []
  end

  test "an incomplete read after preparing leaves the send pending", ctx do
    if ctx.harklight.stand_in do
      server = ctx.harklight.server
      File.mkdir_p!(server)
      File.write!(Path.join(server, "hold-prepare"), "")
      start_relay(ctx)
      id = file(ctx, @owner, "incomplete-read")
      await(fn -> File.exists?(Path.join(server, "prepare-waiting")) end)

      # The send's own read of the request, after preparing, comes back
      # without usable options. (A hold is never stored without options;
      # this stands in for an incomplete response.)
      {:ok, [[options]]} =
        DB.query(ctx.db, "SELECT options FROM decision_requests WHERE id=?1", [id])

      {:ok, _} = DB.query(ctx.db, "UPDATE decision_requests SET options='{}' WHERE id=?1", [id])
      File.rm!(Path.join(server, "hold-prepare"))

      await(fn ->
        Enum.any?(calls(ctx), fn [cmd | args] -> cmd == "send" and "--prepare" in args end) and
          match?(%{"phase" => "prepared", "retry" => _}, tracked(ctx, id))
      end)

      refute Enum.any?(calls(ctx), fn [cmd | args] -> cmd == "send" and "--execute" in args end)

      # A complete read again: the same prepared operation is sent, once.
      {:ok, _} =
        DB.query(ctx.db, "UPDATE decision_requests SET options=?2 WHERE id=?1", [id, options])

      [message] = await(fn -> sent(ctx, id) end)
      assert message["sender"] == "app:tightbeam/decision-request-relay"

      [prepared] =
        for [cmd | args] <- calls(ctx), cmd == "send", "--prepare" in args, do: op_id(args)

      assert Enum.any?(calls(ctx), fn [cmd | args] ->
               cmd == "send" and "--execute" in args and op_id(args) == prepared
             end)
    end
  end

  defp relay_port, do: :sys.get_state(DecisionRelay).relays[@owner]

  defp session(ctx, name) do
    Org.create(ctx.db, %{
      session_key: "agent:#{name}:app",
      display_name: name,
      owner_user_id: @owner,
      origin: "user:#{@owner}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end

  defp ask(ctx, raiser, asked, question) do
    %{id: id} =
      Escalation.ask(ctx.db, %{
        verb: "ask",
        origin: "session:" <> raiser.session_key,
        principal: {:session, raiser.session_key},
        session_key: asked.session_key,
        params: %{question: question}
      })

    id
  end

  defp tracked(ctx, id) do
    with {:ok, text} <- File.read(Path.join(relay_dir(ctx), "relay.json")),
         {:ok, %{"requests" => requests}} <- JSON.decode(text) do
      requests[id]
    else
      _ -> nil
    end
  end

  defp calls(ctx) do
    case File.read(Path.join(ctx.harklight.server, "calls.log")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      _ -> []
    end
  end

  defp agent_calls(ctx), do: if(ctx.harklight.stand_in, do: length(calls(ctx)), else: 0)

  defp op_id(args) do
    case Enum.drop_while(args, &(&1 != "--op-id")) do
      ["--op-id", op | _] -> op
      _ -> nil
    end
  end

  defp listen(ctx, id) do
    opts =
      Router.init(
        db: ctx.db,
        base_dir: ctx.base,
        handlers: ctx.handlers,
        cli_token: ctx.credential,
        firehose_hub: Hub
      )

    server =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: {Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false},
          id: id
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    File.write!(
      Path.join(ctx.base, "gateway.json"),
      JSON.encode!(%{port: port, cliToken: ctx.credential})
    )

    Map.put(ctx, :listener, id)
  end

  defp restart_listener(ctx) do
    stop_supervised!(ctx.listener)
    listen(ctx, :restarted_listener)
  end

  defp harklight(tmp, base) do
    case System.get_env("DECISION_RELAY_REAL_HARKLIGHT") do
      nil ->
        identity = Path.join(base, "harklight/identity")
        File.mkdir_p!(identity)
        File.write!(Path.join(identity, "enrollment.json"), "{}")
        server = Path.join(tmp, "harklight-server")

        %{
          agent: Path.join(@stand_in, "harklight-agent"),
          path: @stand_in,
          env: [{"HARKLIGHT_STAND_IN_SERVER", server}],
          restart: nil,
          stand_in: true,
          server: server
        }

      file ->
        real = file |> File.read!() |> JSON.decode!()
        bin = Path.join(tmp, "harklight-bin")
        File.mkdir_p!(bin)
        File.ln_s!(real["agent"], Path.join(bin, "harklight-agent"))

        for {key, value} <- [
              {"HARKLIGHT_IDENTITY_DIR", real["identity_dir"]},
              {"HARKLIGHT_CA_FILE", real["ca_file"]},
              {"HARKLIGHT_DEVICE_PORT", to_string(real["device_port"])}
            ] do
          previous = System.get_env(key)
          System.put_env(key, value)

          on_exit(fn ->
            if previous, do: System.put_env(key, previous), else: System.delete_env(key)
          end)
        end

        %{agent: real["agent"], path: bin, env: [], restart: real["restart"], stand_in: false}
    end
  end

  defp relay_opts(ctx, env \\ []) do
    [
      db: ctx.db,
      base_dir: ctx.base,
      cli: @cli,
      restart_after: 200,
      env:
        [{"PATH", ctx.harklight.path <> ":" <> System.get_env("PATH")} | ctx.harklight.env] ++ env
    ]
  end

  defp start_relay(ctx, env \\ []), do: start_supervised!({DecisionRelay, relay_opts(ctx, env)})

  defp file(ctx, owner, episode, choices \\ ["Wait", @retry]) do
    {:ok, request} =
      DB.transaction(ctx.db, fn txn ->
        Escalation.file_coordinator_hold_in_txn(
          txn,
          owner,
          episode,
          @question,
          choices,
          System.os_time(:millisecond)
        )
      end)

    request.id
  end

  defp row(ctx, id) do
    {:ok, rows} = DB.query(ctx.db, "SELECT * FROM decision_requests WHERE id=?1", [id])
    rows
  end

  defp status(ctx, id) do
    {:ok, [[status]]} = DB.query(ctx.db, "SELECT status FROM decision_requests WHERE id=?1", [id])
    status
  end

  defp relay_dir(ctx) do
    owner = :crypto.hash(:sha256, @owner) |> Base.encode16(case: :lower)
    Path.join([ctx.base, "decision-relay", owner])
  end

  defp tracked_as_sent(ctx, ids) do
    with {:ok, text} <- File.read(Path.join(relay_dir(ctx), "relay.json")),
         {:ok, %{"requests" => requests}} <- JSON.decode(text) do
      Enum.all?(ids, &(get_in(requests, [&1, "phase"]) == "sent"))
    else
      _ -> false
    end
  end

  # Read the Harklight side the way a person's own Agent would, with its own journal.
  defp agent(ctx, args) do
    observer = Path.join(ctx.tmp, "observer")

    {output, 0} =
      System.cmd(ctx.harklight.agent, ["--state-dir", observer | args],
        env: [
          {"HARKLIGHT_API_VERSION", Tightbeam.HarklightAccounts.api_version()} | ctx.harklight.env
        ]
      )

    JSON.decode!(output)
  end

  defp messages(ctx, page \\ nil) do
    result = agent(ctx, ["messages" | if(page, do: ["--page", page], else: [])])

    case result["next_page"] do
      next when is_binary(next) and next != "" -> result["messages"] ++ messages(ctx, next)
      _ -> result["messages"]
    end
  end

  defp sent(ctx, id) do
    Enum.filter(messages(ctx), fn message ->
      ("Tightbeam request ID: " <> id) in String.split(message["message"]["body"] || "", "\n")
    end)
  end

  defp retracted?(ctx, id) do
    case sent(ctx, id) do
      [%{"item_id" => item}] ->
        get_in(agent(ctx, ["message-get", "--item-id", item]), ["message", "terminal", "state"]) ==
          "retracted"

      _ ->
        false
    end
  end

  defp await(check, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    case check.() do
      result when result not in [nil, false, []] ->
        result

      _ ->
        if System.monotonic_time(:millisecond) > deadline, do: flunk("condition not reached")
        Process.sleep(250)
        await(check, deadline)
    end
  end
end
