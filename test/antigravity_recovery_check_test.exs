defmodule Tightbeam.AntigravityRecoveryCheckTest do
  # Antigravity's recovery check against a stand-in `agy acp`. The reply shapes
  # are the recorded `agy acp` ones the quota fence test uses: an exhausted
  # quota arrives as an ordinary `end_turn` reply whose only message is the
  # individual-quota notice, or as a -32000 error carrying RESOURCE_EXHAUSTED.
  use ExUnit.Case, async: true

  alias Tightbeam.Acp.Conn
  alias Tightbeam.Harness.Antigravity.Recovery

  @quota_notice "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 27m52s.\n"

  @fake_acp ~S"""
  const fs = require("node:fs");
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const scenario = process.env.SCENARIO;
  const quotaNotice = process.env.QUOTA_NOTICE;
  const record = (entry) => fs.appendFileSync(process.env.CAPTURE_PATH, JSON.stringify(entry) + "\n");
  const send = (obj) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...obj }) + "\n");
  const chunk = (sid, text, messageId) =>
    send({
      method: "session/update",
      params: {
        sessionId: sid,
        update: { sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text } }
      }
    });

  rl.on("line", (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line);
    if (msg.id === undefined) return;
    record({ method: msg.method, params: msg.params });

    if (msg.method === "initialize") {
      send({
        id: msg.id,
        result: {
          protocolVersion: 1,
          agentCapabilities: {
            loadSession: true,
            sessionCapabilities: scenario === "no_close" ? {} : { close: {} },
            _meta: { antigravity: { systemPrompt: { append: true } } }
          }
        }
      });
    } else if (msg.method === "session/new") {
      if (scenario === "signed_out") {
        send({ id: msg.id, error: { code: -32000, message: "Authentication required" } });
        return;
      }
      send({
        id: msg.id,
        result: {
          sessionId: "agy-sess-1",
          configOptions: [
            {
              id: "model",
              currentValue: "gemini-default",
              options: [
                { value: "gemini-default", name: "Gemini Default" },
                { value: "gemini-held", name: "Gemini Held" }
              ]
            }
          ]
        }
      });
      if (scenario === "announced") {
        // The conversation announces its settings when it opens, before any
        // selection or request.
        send({
          method: "session/update",
          params: {
            sessionId: "agy-sess-1",
            update: {
              sessionUpdate: "config_option_update",
              configOptions: [{ id: "model", currentValue: "gemini-default", options: [] }]
            }
          }
        });
      }
    } else if (msg.method === "session/set_config_option" && scenario === "wrong_model") {
      send({
        id: msg.id,
        result: { configOptions: [{ id: "model", currentValue: "gemini-default", options: [] }] }
      });
    } else if (msg.method === "session/set_config_option" && scenario === "no_readback") {
      send({ id: msg.id, result: {} });
    } else if (msg.method === "session/set_config_option" && scenario === "update_readback") {
      // ACP leaves configOptions optional in the reply; the agent may report
      // the change as a config_option_update instead.
      send({
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: {
            sessionUpdate: "config_option_update",
            configOptions: [{ id: "model", currentValue: msg.params.value, options: [] }]
          }
        }
      });
      send({ id: msg.id, result: {} });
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
                { value: "gemini-held", name: "Gemini Held" }
              ]
            }
          ]
        }
      });
    } else if (msg.method === "session/close") {
      send({ id: msg.id, result: {} });
    } else if (msg.method === "session/prompt") {
      const sid = msg.params.sessionId;
      if (scenario === "recovered" || scenario === "update_readback" || scenario === "announced") {
        chunk(sid, '{"ok":', "m1");
        chunk(sid, "true}", "m1");
        send({ id: msg.id, result: { stopReason: "end_turn" } });
      } else if (scenario === "switch_during_prompt") {
        send({
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "config_option_update",
              configOptions: [{ id: "model", currentValue: "gemini-default", options: [] }]
            }
          }
        });
        chunk(sid, '{"ok":true}', "m1");
        send({ id: msg.id, result: { stopReason: "end_turn" } });
      } else if (scenario === "quota_reply") {
        chunk(sid, quotaNotice);
        send({ id: msg.id, result: { stopReason: "end_turn" } });
      } else if (scenario === "quota_after_answer") {
        chunk(sid, '{"ok":true}', "m1");
        chunk(sid, quotaNotice, "m2");
        send({ id: msg.id, result: { stopReason: "end_turn" } });
      } else if (scenario === "quota_error") {
        send({
          id: msg.id,
          error: {
            code: -32000,
            message: "⚠ Individual quota reached. Resets in 27m52s.",
            data: { errorKind: "rate_limit", reason: "RESOURCE_EXHAUSTED" }
          }
        });
      } else if (scenario === "other_reply") {
        chunk(sid, "I cannot do that right now.");
        send({ id: msg.id, result: { stopReason: "end_turn" } });
      } else if (scenario === "tool_call") {
        send({
          method: "session/update",
          params: { sessionId: sid, update: { sessionUpdate: "tool_call", toolCallId: "t1", title: "shell" } }
        });
        chunk(sid, '{"ok":true}');
        send({ id: msg.id, result: { stopReason: "end_turn" } });
      } else if (scenario === "cut_short") {
        chunk(sid, '{"ok":true}');
        send({ id: msg.id, result: { stopReason: "max_tokens" } });
      } else if (scenario === "silent") {
        // Never answers: the check's own deadline must end it.
      }
    } else {
      send({ id: msg.id, error: { code: -32601, message: "Method not found" } });
    }
  });
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "tb-agy-recovery-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    script = Path.join(dir, "fake_agy_acp.js")
    File.write!(script, @fake_acp)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, script: script}
  end

  defp check(ctx, scenario, model \\ "gemini-held", timeout_ms \\ 10_000) do
    capture = Path.join(ctx.dir, "#{scenario}.jsonl")

    {:ok, conn} =
      Conn.start_link(
        cmd: [System.find_executable("node"), ctx.script],
        env: [
          {"SCENARIO", scenario},
          {"CAPTURE_PATH", capture},
          {"QUOTA_NOTICE", @quota_notice}
        ],
        callback_policy: :refuse_unhandled,
        subscriber: self()
      )

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    try do
      {Recovery.probe(conn, ctx.dir, model, deadline), requests(capture)}
    after
      Conn.close(conn)
    end
  end

  defp requests(path) do
    case File.read(path) do
      {:ok, body} -> body |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  defp methods(requests), do: Enum.map(requests, & &1["method"])

  test "an ordinary answer on the held model passes and closes the conversation", ctx do
    {outcome, requests} = check(ctx, "recovered")

    assert outcome == {:succeeded, nil}

    assert methods(requests) == [
             "initialize",
             "session/new",
             "session/set_config_option",
             "session/prompt",
             "session/close"
           ]

    assert Enum.at(requests, 2)["params"] == %{
             "sessionId" => "agy-sess-1",
             "configId" => "model",
             "value" => "gemini-held"
           }
  end

  test "the held model already selected is not set again", ctx do
    {outcome, requests} = check(ctx, "recovered", "gemini-default")

    assert outcome == {:succeeded, nil}
    refute "session/set_config_option" in methods(requests)
  end

  test "the quota notice Antigravity sends as an ordinary reply fails the check", ctx do
    assert {{:failed, excerpt}, requests} = check(ctx, "quota_reply")
    assert excerpt =~ "Individual quota reached"
    assert List.last(methods(requests)) == "session/close"
  end

  test "a quota notice after an answer still fails the check", ctx do
    assert {{:failed, excerpt}, _requests} = check(ctx, "quota_after_answer")
    assert excerpt =~ "Individual quota reached"
  end

  test "a quota error fails the check", ctx do
    assert {{:failed, excerpt}, _requests} = check(ctx, "quota_error")
    assert excerpt =~ "Individual quota reached"
  end

  test "a reply that is not the requested answer leaves the hold", ctx do
    assert {{:inconclusive, _}, _requests} = check(ctx, "other_reply")
  end

  test "a reply that ran a tool leaves the hold", ctx do
    assert {{:inconclusive, _}, _requests} = check(ctx, "tool_call")
  end

  test "a reply cut short leaves the hold", ctx do
    assert {{:inconclusive, _}, _requests} = check(ctx, "cut_short")
  end

  test "no answer within the check's time leaves the hold", ctx do
    assert {{:inconclusive, _}, _requests} = check(ctx, "silent", "gemini-held", 1_500)
  end

  test "a model the held login does not offer cannot be checked", ctx do
    assert {{:uncheckable, reason}, requests} = check(ctx, "recovered", "gemini-retired")
    assert reason =~ "gemini-retired"
    refute "session/prompt" in methods(requests)
    assert List.last(methods(requests)) == "session/close"
  end

  test "a selection Antigravity reports as another model cannot be checked", ctx do
    assert {{:uncheckable, reason}, requests} = check(ctx, "wrong_model")
    assert reason =~ "gemini-default"
    refute "session/prompt" in methods(requests)
  end

  test "a selection read back in a config update passes", ctx do
    assert {{:succeeded, nil}, _requests} = check(ctx, "update_readback")
  end

  test "settings announced before the request are not read as a switch", ctx do
    assert {{:succeeded, nil}, requests} = check(ctx, "announced")
    assert "session/set_config_option" in methods(requests)
  end

  test "a model switch reported during the request leaves the hold", ctx do
    assert {{:inconclusive, reason}, _requests} = check(ctx, "switch_during_prompt")
    assert reason =~ "gemini-default"
  end

  test "a selection Antigravity does not read back leaves the hold", ctx do
    assert {{:inconclusive, reason}, requests} = check(ctx, "no_readback")
    assert reason =~ "gemini-held"
    refute "session/prompt" in methods(requests)
    assert List.last(methods(requests)) == "session/close"
  end

  test "a signed-out login fails the check before any request", ctx do
    assert {{:failed, _}, requests} = check(ctx, "signed_out")
    refute "session/prompt" in methods(requests)
  end

  test "a CLI that cannot close a conversation is not checked", ctx do
    assert {{:uncheckable, _}, requests} = check(ctx, "no_close")
    refute "session/new" in methods(requests)
  end
end
