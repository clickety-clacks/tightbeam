defmodule Tightbeam.DecisionRelayTest do
  # The relay is the real CLI started by Tightbeam.DecisionRelay against an
  # in-process gateway endpoint, with requests filed through the coordinator
  # hold filing path. The Harklight side is a stand-in (stands_in: Harklight
  # Agent and Server, test/support/fixtures/decision_relay/harklight-agent)
  # unless DECISION_RELAY_REAL_HARKLIGHT names a JSON file describing a real
  # Agent and Server with two synthetic enrolled identities of one person:
  # {"agent", "identity_dir", "person_identity_dir", "ca_file", "device_port",
  # "restart", "reports_answer_author", "reports_answer_input"}. "identity_dir"
  # is Tightbeam's connection and "person_identity_dir" the person's own
  # client; "restart" is a shell command that restarts the Server;
  # "reports_answer_author" says whether the Server reports who entered an
  # answer (0.2.54 and later), and "reports_answer_input" whether it reports
  # a tapped choice apart from written text (0.2.56 and later). "second"
  # holds the same keys for another Server and person, the named account.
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
    # Retiring a session and acting on a retry ruling read the archetypes.
    Tightbeam.Archetypes.load!(base)

    ctx =
      %{db: db, base: base, tmp: tmp, handlers: handlers, credential: "tbc_synthetic_relay"}
      |> Map.put(:relay_dir, owner_dir(base))
      |> listen(:listener)

    for key <- [:harklight_accounts, :decision_relay_harklight_account] do
      previous = Application.fetch_env(:tightbeam, key)
      Application.delete_env(:tightbeam, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, key, value)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)
    end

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
    assert body =~ "tap one of the choices"
    assert body =~ "Typed replies do not record a Tightbeam answer."
    assert body =~ "If the request is still open after you tap, your tap was not recorded"
    assert message["sender"] == "app:tightbeam/decision-request-relay"
    assert message["message"]["message_type"] == "request"
    assert choices(message) == ["Wait", @retry]

    # Relay stopped while a request is filed: catch-up sends it.
    stop_supervised!(DecisionRelay)
    second = file(ctx, @owner, "second", ["Wait"])
    start_relay(ctx)
    [second_message] = await(fn -> sent(ctx, second) end)
    assert second_message["message"]["body"] =~ "No retry choice is currently available."

    # Relay and Agent state lost: the derived operation finds the sent messages.
    stop_relay_and_lose_state(ctx)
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

  test "a watch that ends is subscribed again without restarting the relay", ctx do
    start_relay(ctx)
    before = file(ctx, @owner, "before-retirement")
    await(fn -> sent(ctx, before) end)
    relay = relay_port()

    # Retiring a session the owner holds leaves the owner's change feeds open.
    retiring = session(ctx, "retiring")
    Org.retire(ctx.db, retiring.session_key, "user:" <> @owner)
    retired = file(ctx, @owner, "after-retirement")
    assert [_] = await(fn -> sent(ctx, retired) end)

    log =
      capture_log(fn ->
        # The watch ends, as when the gateway closes it.
        {_, 0} = System.cmd("kill", [watch_pid(relay)])
        later = file(ctx, @owner, "after-watch-ended")
        assert [_] = await(fn -> sent(ctx, later) end)
      end)

    assert log =~ "decision watch ended; subscribing again"
    refute log =~ "exited"
    assert relay_port() == relay
    assert length(sent(ctx, before)) == 1
  end

  test "a request that is not a coordinator hold is set aside, not retried", ctx do
    start_relay(ctx)
    # The watch is live once a hold has gone out; catch-up covers only holds.
    hold = file(ctx, @owner, "before-agent-requests")
    await(fn -> sent(ctx, hold) end)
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

    later = file(ctx, @owner, "after-agent-requests")
    await(fn -> sent(ctx, later) end)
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

  test "a person's tap on an exact choice is recorded once as the ruling", ctx do
    start_relay(ctx)
    id = file(ctx, @owner, "tapped")
    [message] = await(fn -> sent(ctx, id) end)
    item = message["item_id"]
    tap(ctx, item, @retry)

    if reports_author?(ctx) do
      await(fn -> status(ctx, id) == "ruled" end)
      answered_at = read_message(ctx, item)["terminal"]["at_ms"]
      answered_at = answered_at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      rationale =
        "Passed on by the program decision-request-relay, with no agent, from a Harklight " <>
          "answer. Harklight recorded the exact choice \"#{@retry}\" from the owner, on message " <>
          "#{item} revision 1, at #{answered_at}. The relay did not interpret typed text."

      assert %{
               "status" => "ruled",
               "decision" => @retry,
               "rationale" => ^rationale,
               "rulingAttribution" => %{
                 "onBehalfOf" => "user:" <> @owner,
                 "performer" => %{
                   "principal" => %{
                     "state" => "known",
                     "value" => "process:decision-request-relay"
                   }
                 }
               }
             } = detail(ctx, id)

      # Harklight hears that the choice was applied; the message stays answered.
      await(fn -> get_in(read_message(ctx, item), ["result", "status"]) == "applied" end)
      await(fn -> match?(%{"phase" => "closed"}, tracked(ctx, id)) end)
      assert read_message(ctx, item)["terminal"]["state"] == "answered"
      ruled = row(ctx, id)

      # Once: a restarted relay changes nothing.
      stop_supervised!(DecisionRelay)
      start_relay(ctx)
      after_restart = file(ctx, @owner, "after-restart")
      await(fn -> sent(ctx, after_restart) end)
      assert row(ctx, id) == ruled

      # A tap made while the relay was down, after it lost its state, is
      # still recorded, against the request's own options.
      second = file(ctx, @owner, "tapped-while-down")
      [%{"item_id" => second_item}] = await(fn -> sent(ctx, second) end)
      stop_relay_and_lose_state(ctx)
      tap(ctx, second_item, "Wait")
      start_relay(ctx)
      await(fn -> status(ctx, second) == "ruled" end)
      assert detail(ctx, second)["decision"] == "Wait"
      await(fn -> get_in(read_message(ctx, second_item), ["result", "status"]) == "applied" end)
      assert row(ctx, id) == ruled
      assert get_in(read_message(ctx, item), ["result", "status"]) == "applied"
    else
      # This Server does not say who answered: the tap is not recorded.
      await(fn -> ignored?(ctx, id, "answer-author-missing") end)
      assert status(ctx, id) == "open"
      assert read_message(ctx, item)["result"] == nil
    end
  end

  test "a tap is still recorded after the Harklight listener ends", ctx do
    start_relay(ctx)
    id = file(ctx, @owner, "listener-ended")
    [%{"item_id" => item}] = await(fn -> sent(ctx, id) end)
    relay = relay_port()

    # Only the listener ends; the decision watch stays up and nothing else happens in Tightbeam.
    {_, 0} = System.cmd("kill", [listener_pid(relay)])
    await(fn -> match?(%{"listener_ends" => _}, tracked(ctx, id)) end)
    tap(ctx, item, "Wait")

    if reports_author?(ctx) do
      await(fn -> status(ctx, id) == "ruled" end)
      assert %{"decision" => "Wait"} = detail(ctx, id)
      await(fn -> get_in(read_message(ctx, item), ["result", "status"]) == "applied" end)
    else
      await(fn -> ignored?(ctx, id, "answer-author-missing") end)
    end

    assert relay_port() == relay
  end

  test "answers that are not a person's exact choice leave the request to the command", ctx do
    start_relay(ctx)
    typed = file(ctx, @owner, "typed")
    [message] = await(fn -> sent(ctx, typed) end)
    # Typed text, even when it matches a choice, is never read.
    type_answer(ctx, message["item_id"], "Wait")

    typed_reason =
      cond do
        not reports_author?(ctx) -> "answer-author-missing"
        reports_input?(ctx) -> "answer-input-written"
        true -> "answer-not-an-exact-choice"
      end

    expected = [{typed, typed_reason}]

    # Writing a choice's hidden value makes it that choice in Harklight; a
    # Server that reports how the answer was entered says it was written.
    expected =
      if reports_input?(ctx) do
        id = file(ctx, @owner, "written-value")
        [%{"item_id" => item} = sent_message] = await(fn -> sent(ctx, id) end)
        type_answer(ctx, item, choice_value(sent_message, "Wait"))
        assert %{"outcome" => %{"kind" => "choice"}} = read_message(ctx, item)["terminal"]
        [{id, "answer-input-written"} | expected]
      else
        expected
      end

    # Authors a released Server reports for answers no person entered; the
    # stand-in uses the Server's recorded shapes (see the fixture).
    expected =
      if ctx.harklight.stand_in do
        for author <- ["agent", "unknown", "missing"], reduce: expected do
          acc ->
            id = file(ctx, @owner, "author-" <> author)
            [%{"item_id" => item}] = await(fn -> sent(ctx, id) end)
            tap(ctx, item, "Wait", author)
            [{id, "answer-author-" <> author} | acc]
        end
      else
        expected
      end

    # A reported input that is not a string is not a tapped choice.
    expected =
      if ctx.harklight.stand_in do
        id = file(ctx, @owner, "input-null")
        [%{"item_id" => item}] = await(fn -> sent(ctx, id) end)
        tap(ctx, item, "Wait", "person", "null")
        [{id, "answer-input-other"} | expected]
      else
        expected
      end

    for {id, reason} <- expected do
      await(fn -> ignored?(ctx, id, reason) end)
      assert status(ctx, id) == "open"
      [%{"item_id" => item}] = sent(ctx, id)
      assert read_message(ctx, item)["result"] == nil
    end

    # The command still answers it, and the relay then closes its record.
    assert %{} =
             Escalation.operator_rule(ctx.db, %{
               origin: "user:" <> @owner,
               principal: {:user, @owner},
               params: %{request_id: typed, decision: "Wait"}
             })

    await(fn -> match?(%{"phase" => "closed"}, tracked(ctx, typed)) end)
    assert %{"status" => "ruled", "decision" => "Wait"} = detail(ctx, typed)
  end

  test "a tap is recorded when Harklight does not say how the answer was entered", ctx do
    # A Server before 0.2.56 leaves answer_input out; the stand-in does the
    # same on request. A real Server is run in whichever shape it has.
    start_relay(ctx)
    id = file(ctx, @owner, "input-missing")
    [%{"item_id" => item}] = await(fn -> sent(ctx, id) end)
    tap(ctx, item, "Wait", "person", "missing")

    if ctx.harklight.stand_in,
      do: refute(Map.has_key?(read_message(ctx, item)["terminal"], "answer_input"))

    if reports_author?(ctx) do
      await(fn -> status(ctx, id) == "ruled" end)
      assert %{"decision" => "Wait"} = detail(ctx, id)
      await(fn -> get_in(read_message(ctx, item), ["result", "status"]) == "applied" end)
    else
      await(fn -> ignored?(ctx, id, "answer-author-missing") end)
    end
  end

  test "a tap on a request that is no longer open is refused and changes nothing", ctx do
    start_relay(ctx)
    id = file(ctx, @owner, "closed-before-tap")
    [%{"item_id" => item}] = await(fn -> sent(ctx, id) end)

    # The request closes while the relay is down, before the message comes down.
    stop_supervised!(DecisionRelay)

    {:ok, _} =
      DB.transaction(ctx.db, fn txn -> Escalation.withdraw_coordinator_hold_in_txn(txn, id) end)

    tap(ctx, item, "Wait")
    closed = row(ctx, id)
    start_relay(ctx)

    if reports_author?(ctx) do
      await(fn -> get_in(read_message(ctx, item), ["result", "status"]) == "refused" end)

      # The relay saves that it reported the result after Harklight records it.
      await(fn ->
        match?(%{"answer" => %{"state" => "refused", "reported" => true}}, tracked(ctx, id))
      end)

      assert %{"answer" => %{"refusal" => "not_open"}} = tracked(ctx, id)
    else
      await(fn -> ignored?(ctx, id, "answer-author-missing") end)
    end

    await(fn -> match?(%{"phase" => "closed"}, tracked(ctx, id)) end)
    assert row(ctx, id) == closed
    assert status(ctx, id) == "withdrawn"
  end

  test "a named account carries every Harklight call of the relay", ctx do
    second = second_account(ctx)
    use_account("second")
    start_relay(ctx)

    tapped = file(ctx, @owner, "named-tapped")
    [%{"item_id" => item}] = await(fn -> sent(second, tapped) end)
    tap(second, item, "Wait")
    await(fn -> status(ctx, tapped) == "ruled" end)
    await(fn -> get_in(read_message(second, item), ["result", "status"]) == "applied" end)

    withdrawn = file(ctx, @owner, "named-withdrawn")
    await(fn -> sent(second, withdrawn) end)
    withdraw(ctx, withdrawn)
    await(fn -> retracted?(second, withdrawn) end)

    if ctx.harklight.stand_in do
      used = second |> calls() |> Enum.map(&hd/1) |> MapSet.new()

      for command <- ~w(journal-id messages send listen message-get result retract),
          do: assert(command in used)

      # Nothing at all reached the default connection, which is also connected.
      assert calls(ctx) == []
    end

    assert sent(ctx, tapped) == []
    assert sent(ctx, withdrawn) == []
    assert [_only] = Map.keys(:sys.get_state(DecisionRelay).relays)
  end

  test "off when the named account is not connected, and the default is not used instead", ctx do
    assert DecisionRelay.configured?(ctx.base)
    identity = Path.join(ctx.tmp, "not-connected")
    File.mkdir_p!(identity)

    Application.put_env(:tightbeam, :harklight_accounts, %{
      "new" => %{"HARKLIGHT_IDENTITY_DIR" => identity}
    })

    for name <- ["new", "absent"] do
      use_account(name)
      refute DecisionRelay.configured?(ctx.base)

      log = capture_log(fn -> assert DecisionRelay.start_link(relay_opts(ctx)) == :ignore end)
      assert log =~ "Decision-request relay is off"
      assert log =~ inspect(name)
    end

    refute Tightbeam.DecisionRelayAllowlist.allowed?("decision-request-relay")
  end

  test "an open request moves to the new account once and its old message comes down", ctx do
    start_relay(ctx)
    open = file(ctx, @owner, "open-during-move")
    tapped = file(ctx, @owner, "tapped-before-move")
    await(fn -> sent(ctx, open) end)
    [%{"item_id" => tapped_item}] = await(fn -> sent(ctx, tapped) end)
    stop_supervised!(DecisionRelay)
    tap(ctx, tapped_item, @retry)

    # The new account cannot be reached yet: the old message keeps asking, and
    # a tap already made on an old message is still the ruling.
    second = second_account(ctx, %{"HARKLIGHT_DEVICE_PORT" => "1"})
    use_account("second")
    start_relay(ctx)
    await(fn -> status(ctx, tapped) == "ruled" end)
    assert detail(ctx, tapped)["decision"] == @retry
    await(fn -> get_in(read_message(ctx, tapped_item), ["result", "status"]) == "applied" end)
    # A request filed meanwhile waits for the new account.
    filed = file(ctx, @owner, "filed-during-move")
    Process.sleep(8_000)
    refute retracted?(ctx, open)
    assert sent(ctx, filed) == []
    stop_supervised!(DecisionRelay)

    second_account(ctx)
    start_relay(ctx)
    [%{"item_id" => item}] = await(fn -> sent(second, open) end)
    await(fn -> sent(second, filed) end)
    await(fn -> retracted?(ctx, open) end)

    # The relay on the old connection ends, and is not started again.
    await(fn -> Map.keys(:sys.get_state(DecisionRelay).relays) == [second.relay_dir] end)
    Process.sleep(1_000)
    assert Map.keys(:sys.get_state(DecisionRelay).relays) == [second.relay_dir]

    stop_supervised!(DecisionRelay)
    start_relay(ctx)
    tap(second, item, "Wait")
    await(fn -> status(ctx, open) == "ruled" end)
    await(fn -> get_in(read_message(second, item), ["result", "status"]) == "applied" end)

    assert [_] = sent(ctx, open)
    assert [_] = sent(second, open)
    assert [_] = sent(second, filed)
    assert sent(ctx, filed) == []
    assert sent(second, tapped) == []
  end

  test "a tap that beats the old message's removal is still the ruling", ctx do
    if ctx.harklight.stand_in do
      second = second_account(ctx)
      start_relay(ctx)
      id = file(ctx, @owner, "tap-beats-removal")
      [%{"item_id" => item}] = await(fn -> sent(ctx, id) end)
      stop_supervised!(DecisionRelay)
      File.write!(Path.join(ctx.harklight.server, "tap-before-retract"), "")

      use_account("second")
      start_relay(ctx)
      await(fn -> status(ctx, id) == "ruled" end)
      assert detail(ctx, id)["decision"] == "Wait"
      refute File.exists?(Path.join(ctx.harklight.server, "tap-before-retract"))
      await(fn -> get_in(read_message(ctx, item), ["result", "status"]) == "applied" end)
      # The new account had the request too; its message comes down.
      await(fn -> retracted?(second, id) end)
    end
  end

  test "the old relay keeps trying while Harklight refuses to remove its message", ctx do
    if ctx.harklight.stand_in do
      second = second_account(ctx)
      start_relay(ctx)
      id = file(ctx, @owner, "removal-refused")
      await(fn -> sent(ctx, id) end)
      stop_supervised!(DecisionRelay)
      refuse = Path.join(ctx.harklight.server, "refuse-retract")
      File.write!(refuse, "")

      use_account("second")

      log =
        capture_log(fn ->
          start_relay(ctx)
          await(fn -> sent(second, id) end)
          await(fn -> Enum.any?(calls(ctx), &(hd(&1) == "retract")) end)
          Process.sleep(1_000)
        end)

      refute log =~ "nothing left to take down"
      refute retracted?(ctx, id)
      assert Map.has_key?(:sys.get_state(DecisionRelay).relays, ctx.relay_dir)

      File.rm!(refuse)
      await(fn -> retracted?(ctx, id) end)
      await(fn -> Map.keys(:sys.get_state(DecisionRelay).relays) == [second.relay_dir] end)
      refute retracted?(second, id)
    end
  end

  test "an open request follows the relay back to an account it left", ctx do
    second = second_account(ctx)
    start_relay(ctx)
    whole = file(ctx, @owner, "there-and-back")
    cut = file(ctx, @owner, "there-and-back-cut-short")
    ids = [whole, cut]
    first = for id <- ids, do: hd(await(fn -> sent(ctx, id) end))["item_id"]
    stop_supervised!(DecisionRelay)

    use_account("second")
    start_relay(ctx)
    for id <- ids, do: await(fn -> sent(second, id) end)
    for id <- ids, do: await(fn -> retracted?(ctx, id) end)
    await(fn -> Map.keys(:sys.get_state(DecisionRelay).relays) == [second.relay_dir] end)
    stop_supervised!(DecisionRelay)

    # What is on disk when the relay stops after Harklight took the message
    # down and before the relay saved that.
    path = Path.join(relay_dir(ctx), "relay.json")
    state = path |> File.read!() |> JSON.decode!()
    assert %{"phase" => "closed", "unsure" => true} = state["requests"][cut]
    File.write!(path, JSON.encode!(put_in(state, ["requests", cut, "phase"], "sent")))

    use_account(nil)
    start_relay(ctx)
    for id <- ids, do: await(fn -> retracted?(second, id) end)
    again = fn id -> Enum.reject(sent(ctx, id), &(&1["item_id"] in first)) end
    [%{"item_id" => whole_item}] = await(fn -> again.(whole) end)
    [%{"item_id" => cut_item}] = await(fn -> again.(cut) end)

    # Restarted, and then with all its state lost, the relay still follows
    # the live message and not the one taken down.
    stop_supervised!(DecisionRelay)
    start_relay(ctx)
    tap(ctx, whole_item, "Wait")
    await(fn -> status(ctx, whole) == "ruled" end)
    await(fn -> get_in(read_message(ctx, whole_item), ["result", "status"]) == "applied" end)
    stop_relay_and_lose_state(ctx)
    start_relay(ctx)
    await(fn -> match?(%{"item_id" => ^cut_item, "phase" => "sent"}, tracked(ctx, cut)) end)
    tap(ctx, cut_item, "Wait")
    await(fn -> status(ctx, cut) == "ruled" end)
    await(fn -> get_in(read_message(ctx, cut_item), ["result", "status"]) == "applied" end)

    for id <- ids do
      assert [_] = again.(id)
      assert [_] = sent(second, id)
    end
  end

  test "a request whose only reply was typed still follows the relay back", ctx do
    second = second_account(ctx)
    start_relay(ctx)
    id = file(ctx, @owner, "typed-then-moved")
    [%{"item_id" => first}] = await(fn -> sent(ctx, id) end)
    type_answer(ctx, first, "Not now")
    await(fn -> match?(%{"answer" => %{"state" => "ignored"}}, tracked(ctx, id)) end)
    move_to_second(ctx, second, id)

    use_account(nil)
    start_relay(ctx)
    again = fn -> Enum.reject(sent(ctx, id), &(&1["item_id"] == first)) end
    [%{"item_id" => item}] = await(again)
    stop_relay_and_lose_state(ctx)
    start_relay(ctx)
    await(fn -> match?(%{"item_id" => ^item, "phase" => "sent"}, tracked(ctx, id)) end)
    tap(ctx, item, "Wait")
    await(fn -> status(ctx, id) == "ruled" end)
    assert [_] = again.()
  end

  test "a request never sent on an account is sent there once after coming back", ctx do
    if ctx.harklight.stand_in do
      second = second_account(ctx)
      File.mkdir_p!(ctx.harklight.server)
      failing = Path.join(ctx.harklight.server, "fail-execute-once")
      File.write!(failing, "")
      start_relay(ctx)
      id = file(ctx, @owner, "unsent-then-moved")
      await(fn -> not File.exists?(failing) end)
      stop_supervised!(DecisionRelay)
      assert sent(ctx, id) == []
      move_to_second(ctx, second, id)

      use_account(nil)
      start_relay(ctx)
      await(fn -> sent(ctx, id) end)
      await(fn -> retracted?(second, id) end)
      stop_relay_and_lose_state(ctx)
      start_relay(ctx)
      await(fn -> tracked_as_sent(ctx, [id]) end)
      later = file(ctx, @owner, "unsent-then-moved-later")
      await(fn -> sent(ctx, later) end)
      assert [_] = sent(ctx, id)
    end
  end

  test "a request comes back even when it cannot be read at first", ctx do
    second = second_account(ctx)
    start_relay(ctx)
    id = file(ctx, @owner, "unreadable-on-return")
    [%{"item_id" => first}] = await(fn -> sent(ctx, id) end)
    move_to_second(ctx, second, id)

    # An incomplete read, as in the test of an incomplete read after preparing.
    {:ok, [[options]]} =
      DB.query(ctx.db, "SELECT options FROM decision_requests WHERE id=?1", [id])

    {:ok, _} = DB.query(ctx.db, "UPDATE decision_requests SET options='{}' WHERE id=?1", [id])
    use_account(nil)
    start_relay(ctx)
    await(fn -> match?(%{"retry" => %{"attempts" => 1}}, tracked(ctx, id)) end)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE decision_requests SET options=?2 WHERE id=?1", [id, options])

    await(fn -> Enum.any?(sent(ctx, id), &(&1["item_id"] != first)) end)
    await(fn -> retracted?(second, id) end)
  end

  # Moves the relay to the second account and waits until the first has
  # nothing left to do, then stops it.
  defp move_to_second(ctx, second, id) do
    if Process.whereis(DecisionRelay), do: stop_supervised!(DecisionRelay)
    use_account("second")
    start_relay(ctx)
    await(fn -> sent(second, id) end)
    await(fn -> Map.keys(:sys.get_state(DecisionRelay).relays) == [second.relay_dir] end)
    stop_supervised!(DecisionRelay)
    assert tracked(ctx, id)["phase"] == "closed"
  end

  test "naming the connection already in use changes nothing for an open request", ctx do
    start_relay(ctx)
    id = file(ctx, @owner, "same-connection")
    await(fn -> sent(ctx, id) end)
    stop_supervised!(DecisionRelay)

    identity =
      System.get_env("HARKLIGHT_IDENTITY_DIR") || Path.join(ctx.base, "harklight/identity")

    Application.put_env(:tightbeam, :harklight_accounts, %{
      "same" => %{"HARKLIGHT_IDENTITY_DIR" => identity}
    })

    use_account("same")
    start_relay(ctx)
    later = file(ctx, @owner, "same-connection-later")
    await(fn -> sent(ctx, later) end)
    assert [_] = sent(ctx, id)
    refute retracted?(ctx, id)
  end

  defp use_account(name),
    do: Application.put_env(:tightbeam, :decision_relay_harklight_account, name)

  # Configures the named account "second", on a Harklight Server of its own,
  # and returns the context that reads and answers there.
  defp second_account(ctx, changes \\ %{}) do
    harklight = ctx.harklight.second
    env = Map.new(harklight.env)
    identity = env["HARKLIGHT_IDENTITY_DIR"]

    Application.put_env(:tightbeam, :harklight_accounts, %{"second" => Map.merge(env, changes)})

    key = :crypto.hash(:sha256, Path.expand(identity)) |> Base.encode16(case: :lower)
    dir = Path.join([owner_dir(ctx.base), "connections", key])
    %{ctx | harklight: harklight, relay_dir: dir}
  end

  defp withdraw(ctx, id) do
    {:ok, _} =
      DB.transaction(ctx.db, fn txn -> Escalation.withdraw_coordinator_hold_in_txn(txn, id) end)
  end

  defp relay_port do
    [{_relay, port}] = Map.values(:sys.get_state(DecisionRelay).relays)
    port
  end

  # Stopping the relay kills it, but an Agent command it started can still be
  # writing under its directory for a moment, which makes a removal fail.
  defp stop_relay_and_lose_state(ctx) do
    dir = Path.join(ctx.base, "decision-relay")
    stop_supervised!(DecisionRelay)
    await(fn -> match?({:ok, _}, File.rm_rf(dir)) end)
  end

  # The relay's decision-watch process: wrapper, then relay, then the watch.
  defp watch_pid(port), do: await(fn -> relay_child(port, "decision-watch") end)

  # The relay's Harklight listener process, which starts after the send.
  defp listener_pid(port), do: await(fn -> relay_child(port, " listen ") end)

  defp relay_child(port, text) do
    {:os_pid, wrapper} = Port.info(port, :os_pid)

    with [relay] <- children(to_string(wrapper)),
         [child] <- Enum.filter(children(relay), &(command(&1) =~ text)) do
      child
    else
      _ -> nil
    end
  end

  defp children(pid) do
    {output, _} = System.cmd("pgrep", ["-P", pid])
    String.split(output, "\n", trim: true)
  end

  # Empty for a short-lived child (an Agent command) that has already exited.
  defp command(pid) do
    {output, _} = System.cmd("ps", ["-o", "command=", "-p", pid])
    output
  end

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

  defp reports_author?(ctx), do: ctx.harklight.stand_in or ctx.harklight.reports_author
  defp reports_input?(ctx), do: ctx.harklight.stand_in or ctx.harklight.reports_input

  # The hidden value of the sent message's choice with this label.
  defp choice_value(message, label) do
    [value] =
      for %{"kind" => "value", "label" => ^label, "value" => value} <-
            message["message"]["answer_ui"]["actions"],
          do: value

    value
  end

  defp choices(message) do
    for %{"kind" => "value", "label" => label} <- message["message"]["answer_ui"]["actions"],
        do: label
  end

  defp read_message(ctx, item), do: agent(ctx, ["message-get", "--item-id", item])["message"]

  defp ignored?(ctx, id, reason) do
    match?(%{"answer" => %{"state" => "ignored", "reason" => ^reason}}, tracked(ctx, id))
  end

  # The owner's own Tightbeam read of a request, through the real CLI.
  defp detail(ctx, id) do
    {output, 0} =
      System.cmd(@cli, ["decision-request", "--request", id, "--as-user", @owner],
        env: [{"TIGHTBEAM_BASE_DIR", ctx.base}, {"TIGHTBEAM_URL", nil}, {"TIGHTBEAM_TOKEN", nil}]
      )

    JSON.decode!(output)["decisionRequest"]
  end

  # The person taps a choice in their own Harklight client.
  # On the stand-in, `author` and `input` choose what Harklight reports about
  # the answer ("missing" leaves it out); a real Server reports what it does.
  defp tap(ctx, item, label, author \\ "person", input \\ "recorded") do
    if ctx.harklight.stand_in do
      person(ctx, ["answer", "--item-id", item, "--choice", label], author, input)
    else
      actions = person(ctx, ["item-get", "--item-id", item])["item"]["message"]["answer_ui"]
      [id] = for %{"label" => ^label, "id" => id} <- actions["actions"], do: id
      person(ctx, ["answer", "--item-id", item, "--request-revision", "1", "--choice", id])
    end
  end

  # The person types an answer instead.
  defp type_answer(ctx, item, text) do
    person(ctx, ["answer", "--item-id", item, "--request-revision", "1", "--comment", text])
  end

  defp person(ctx, args, author \\ "person", input \\ "recorded") do
    env =
      if ctx.harklight.stand_in,
        do: [
          {"HARKLIGHT_STAND_IN_ANSWER_AUTHOR", author},
          {"HARKLIGHT_STAND_IN_ANSWER_INPUT", input} | ctx.harklight.env
        ],
        else:
          ctx.harklight.env
          |> Map.new()
          |> Map.put("HARKLIGHT_IDENTITY_DIR", ctx.harklight.person_identity)
          |> Map.to_list()

    {output, 0} =
      System.cmd(ctx.harklight.agent, ["--state-dir", Path.join(ctx.tmp, "person") | args],
        env: [{"HARKLIGHT_API_VERSION", Tightbeam.HarklightAccounts.api_version()} | env]
      )

    JSON.decode!(output)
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

        stand_in = %{
          agent: Path.join(@stand_in, "harklight-agent"),
          path: @stand_in,
          env: [{"HARKLIGHT_STAND_IN_SERVER", server}],
          restart: nil,
          stand_in: true,
          server: server
        }

        second_identity = Path.join(tmp, "second-identity")
        File.mkdir_p!(second_identity)
        File.write!(Path.join(second_identity, "enrollment.json"), "{}")
        second_server = Path.join(tmp, "second-harklight-server")

        Map.put(stand_in, :second, %{
          stand_in
          | server: second_server,
            env: [
              {"HARKLIGHT_STAND_IN_SERVER", second_server},
              {"HARKLIGHT_IDENTITY_DIR", second_identity}
            ]
        })

      file ->
        real = file |> File.read!() |> JSON.decode!()
        bin = Path.join(tmp, "harklight-bin")
        File.mkdir_p!(bin)
        File.ln_s!(real["agent"], Path.join(bin, "harklight-agent"))

        for {key, value} <- real_env(real) do
          previous = System.get_env(key)
          System.put_env(key, value)

          on_exit(fn ->
            if previous, do: System.put_env(key, previous), else: System.delete_env(key)
          end)
        end

        second = real["second"]

        real
        |> real_harklight(bin, [])
        |> Map.put(:second, real_harklight(second, bin, real_env(second)))
    end
  end

  defp real_env(real) do
    [
      {"HARKLIGHT_IDENTITY_DIR", real["identity_dir"]},
      {"HARKLIGHT_CA_FILE", real["ca_file"]},
      {"HARKLIGHT_DEVICE_PORT", to_string(real["device_port"])}
    ]
  end

  defp real_harklight(real, bin, env) do
    %{
      agent: real["agent"],
      path: bin,
      env: env,
      restart: real["restart"],
      stand_in: false,
      person_identity: real["person_identity_dir"],
      reports_author: real["reports_answer_author"] == true,
      reports_input: real["reports_answer_input"] == true
    }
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

  defp relay_dir(ctx), do: ctx.relay_dir

  defp owner_dir(base) do
    owner = :crypto.hash(:sha256, @owner) |> Base.encode16(case: :lower)
    Path.join([base, "decision-relay", owner])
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
