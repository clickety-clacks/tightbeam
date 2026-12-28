# Steer Current Turn (docs/steer-current-turn.md): a person adds a message to
# the turn their agent is already running, through the wire Chat uses, and that
# same turn carries on with it. An ordinary post sent meanwhile still waits.
#
# The packaged gateway, the real claude and codex CLIs and the ACP adapters the
# gateway pins are real; the language model is the scripted server. Claude
# (through the pinned turn-end guard) and Codex steer; OpenCode reports it
# unsupported and refuses a steer before anything reaches the harness. Each turn
# is held at a shell tool call that waits on a gate file, so every steer below
# arrives while the turn is running, at a point the harness takes input in.
# Steering is on by default. Every steer is sent as Chat sends it: the
# operator bearer with `asUser`, not the device bearer.

defmodule Tightbeam.E2E.Steer do
  @moduledoc "What the Steer Current Turn tests share."

  alias Tightbeam.ClientE2E.SimClient

  @wait_ms 180_000

  # As Chat sends it: the operator bearer, acting as the person with `asUser`.
  def steer(ctx, key, seq, content, attachments \\ [], submitter \\ nil, id \\ nil) do
    id = id || "c_steer_#{System.unique_integer([:positive, :monotonic])}"

    body =
      %{
        "asUser" => ctx.client.user_id,
        "sessionKey" => key,
        "action" => "steer_current_run",
        "turnSeq" => seq,
        "content" => content,
        "attachments" => attachments,
        "deviceId" => ctx.client.device_id,
        "clientMessageId" => id
      }
      |> then(&if(submitter, do: Map.put(&1, "submitter", submitter), else: &1))

    {200, reply} =
      SimClient.post_json_as(ctx.client, ctx.client.cli_token, "/api/session-control", body)

    %{id: id, body: reply}
  end

  def await(check, timeout_ms \\ @wait_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      cond do
        check.() -> true
        System.monotonic_time(:millisecond) > deadline -> false
        true -> Process.sleep(250) && nil
      end
    end)
    |> Enum.find(&is_boolean/1)
  end

  @doc """
  Prints the Codex binaries the running Codex adapters launched (`codex
  app-server`) and their versions, so a run records which Codex steered.
  """
  def report_codex_binaries(_ctx) do
    {out, _} = System.cmd("pgrep", ["-a", "-f", "codex.* app-server"])

    # Evidence only: what it cannot read it says, and it never fails a test.
    out
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      line |> String.split(" ", trim: true) |> tl() |> Enum.take_while(&(&1 != "app-server"))
    end)
    |> Enum.uniq()
    |> Enum.each(fn [bin | args] = command ->
      version =
        try do
          {version, _} = System.cmd(bin, args ++ ["--version"], stderr_to_stdout: true)
          String.trim(version)
        rescue
          error -> "unreadable (#{Exception.message(error)})"
        end

      IO.puts("e2e: codex binary #{version} (#{Enum.map_join(command, " ", &Path.basename/1)})")
    end)
  end
end

defmodule Tightbeam.E2E.SteerCurrentTurnTest do
  use Tightbeam.E2E.Case, area: "steer-current-turn"

  alias Tightbeam.ClientE2E.{Journeys, SimClient, Substrate}
  alias Tightbeam.E2E.{ModelSource, Scripted}

  import Tightbeam.E2E.Steer

  @moduletag timeout: 15 * 60_000
  @wait_ms 180_000

  @steer "STEER-MARKER-ALPHA"

  test "a steered message joins the running turn; a post sent meanwhile still queues",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    key = ctx.main_key
    gate = Path.join(ctx.sandbox.dir, "steer-gate")
    image = Journeys.image()

    ModelSource.script!(ctx.sandbox.scripted, %{
      "rules" =>
        [
          %{
            "id" => "steer work",
            "when" => %{"text" => "STEER-JOURNEY begin"},
            "reply" => %{
              "shell" => "while [ ! -e '#{gate}' ]; do sleep 0.2; done; echo gate-opened"
            },
            "then" => %{"text" => "WORK FINISHED"}
          },
          # Codex takes a steer in at once, so the work it asks for waits on
          # the gate too and the turn is still running for the next steer.
          %{
            "id" => "steered",
            "when" => %{"text" => @steer},
            "reply" => %{
              "shell" => "while [ ! -e '#{gate}' ]; do sleep 0.2; done; echo steered-work"
            },
            "then" => %{"text" => "STEERED"}
          },
          %{
            "id" => "queued",
            "when" => %{"text" => "say QUEUED-AFTER"},
            "reply" => %{"text" => "QUEUED-AFTER"}
          },
          # A last step with no tool call: the final answer, streamed slowly.
          %{
            "id" => "terminal",
            "when" => %{"text" => "TERMINAL-BOUNDARY"},
            "reply" => %{"text" => Enum.map_join(1..8, "\n", &"line #{&1}"), "slow" => 8}
          },
          %{
            "id" => "terminal steered",
            "when" => %{"text" => "STEER-MARKER-TERMINAL"},
            "reply" => %{"text" => "TERMINAL STEERED"}
          },
          %{
            "id" => "after terminal",
            "when" => %{"text" => "say AFTER-TERMINAL"},
            "reply" => %{"text" => "AFTER-TERMINAL"}
          }
        ] ++ Journeys.fake_model_rules(["J0"]),
      "default" => %{"text" => "OK"},
      # Each request's log line names which of these it carried.
      "probes" => %{
        "steer" => @steer,
        "image" => Base.encode64(image),
        "never" => "STEER-MARKER-NEVER",
        "terminal" => "STEER-MARKER-TERMINAL"
      }
    })

    # The person asks for work; the agent starts a command that waits.
    {:ok, client, work_id} =
      SimClient.post(ctx.client, key, "STEER-JOURNEY begin: run the scripted command.")

    ctx = %{ctx | client: client}

    assert await(fn -> requests(ctx, "steer work", "shell") != [] end),
           "the agent never started its command: #{inspect(Scripted.requests(ctx.sandbox.scripted))}"

    assert await(fn -> match?(%{"status" => "running"}, turn(ctx, work_id)) end)
    %{"seq" => seq} = turn(ctx, work_id)

    # Chat reads whether it can steer and which turn is running.
    {200, status} = SimClient.get(ctx.client, "/api/session-status", [{"sessionKey", key}])

    assert %{"supported" => true, "attachmentsSupported" => true} =
             status["capabilities"]["steerCurrentRun"]

    assert status["run"]["turnSeq"] == seq

    # An ordinary post sent now waits for the turn, as before.
    {:ok, client, queued_id} = SimClient.post(ctx.client, key, "say QUEUED-AFTER")
    ctx = %{ctx | client: client}
    assert await(fn -> Substrate.queued_post_sources(ctx.base_dir, key, queued_id) != [] end)

    # A steer aimed at another turn is refused and changes nothing.
    wrong = steer(ctx, key, seq + 1000, "STEER-MARKER-NEVER wrong turn")
    assert %{"ok" => false, "code" => "steer_turn_ended"} = wrong.body, inspect(wrong.body)
    assert Substrate.human_post_rows(ctx.base_dir, key, wrong.id) == []
    assert [_] = Substrate.human_post_rows(ctx.base_dir, key, queued_id)

    [%{"sender" => sender}] =
      Enum.filter(Substrate.messages(ctx.base_dir, key), &(&1["clientMessageId"] == queued_id))

    # The person steers: text, then a picture on its own.
    watermark = SimClient.mark(ctx.client)
    submitter = %{"identity" => ctx.client.user_id, "displayName" => "Steering Person"}
    text = "#{@steer} also narrow the change to the parser."
    # A definite refusal released the wrong-turn steer's IDs, so they may be reused.
    first = steer(ctx, key, seq, text, [], submitter, wrong.id)
    {:ok, asset} = SimClient.upload(ctx.client, "steer.png", "image/png", image)
    second = steer(ctx, key, seq, "", [asset], submitter)

    sent_steers = [{first, text, []}, {second, "", [asset]}]

    ctx =
      Enum.reduce(sent_steers, ctx, fn {sent, content, attachments}, ctx ->
        body = sent.body
        assert %{"ok" => true, "action" => "steer_current_run"} = body, inspect(body)
        assert body["sessionKey"] == key
        assert body["turnSeq"] == seq
        assert body["deviceId"] == ctx.client.device_id
        assert body["clientMessageId"] == sent.id
        assert is_binary(body["messageId"])
        refute body["replayed"]

        # The Firehose carries it as the canonical transcript message, in the turn.
        upsert? = fn frame ->
          m = SimClient.message(frame)
          m && m["id"] == body["messageId"]
        end

        assert {:ok, frame, client} = SimClient.await(ctx.client, watermark, upsert?, @wait_ms)
        ctx = %{ctx | client: client}
        message = SimClient.message(frame)
        assert frame["op"] == "upsert", inspect(frame)
        assert message["role"] == "user"
        assert message["turnSeq"] == seq
        assert message["deviceId"] == ctx.client.device_id
        assert message["clientMessageId"] == sent.id
        assert message["content"] == content
        assert Enum.map(message["attachments"] || [], & &1["assetId"]) ==
                 Enum.map(attachments, & &1["assetId"])

        assert message["submitter"]["displayName"] == "Steering Person"
        # Attributed to the person, as their ordinary post is.
        assert message["sender"] == sender, inspect(message)
        ctx
      end)

    # The same request again returns the first receipt; reusing its IDs for
    # another message is refused. Neither reaches the harness.
    again = steer(ctx, key, seq, text, [], submitter, first.id)
    assert again.body["ok"] == true
    assert again.body["replayed"] == true
    assert again.body["messageId"] == first.body["messageId"]

    conflict = steer(ctx, key, seq, "STEER-MARKER-NEVER other text", [], submitter, first.id)
    assert %{"ok" => false, "code" => "client_message_conflict"} = conflict.body

    # An ordinary post cannot take a steer's IDs either.
    {post_status, post_body} =
      SimClient.post_json_as(ctx.client, ctx.client.cli_token, "/agent/dispatch", %{
        "verb" => "post",
        "sessionKey" => key,
        "asUser" => ctx.client.user_id,
        "params" => %{
          "clientMessageId" => first.id,
          "deviceId" => ctx.client.device_id,
          "content" => "STEER-MARKER-NEVER as a post",
          "attachments" => []
        }
      })

    assert post_status != 200 and inspect(post_body) =~ "client_message_conflict",
           inspect({post_status, post_body})

    # Let the commands finish. The same turn goes on with the steered messages.
    File.write!(gate, "")
    assert {:ok, ended} = Substrate.await_turn_terminal(ctx.base_dir, work_id, @wait_ms)
    assert ended["status"] == "delivered", inspect(ended)

    after_gate =
      Scripted.requests(ctx.sandbox.scripted)
      |> Enum.drop_while(&(&1["rule"] != "steer work"))
      |> Enum.drop(1)

    assert Enum.any?(after_gate, &("steer" in (&1["probes"] || []))),
           "no model request in the turn carried the steered text: #{inspect(after_gate)}"

    assert Enum.any?(after_gate, &("image" in (&1["probes"] || []))),
           "no model request in the turn carried the steered picture: #{inspect(after_gate)}"

    # The answer after the steers belongs to the steered turn.
    messages = Substrate.messages(ctx.base_dir, key)
    steered_rows = Enum.filter(messages, &(&1["clientMessageId"] in [first.id, second.id]))
    assert length(steered_rows) == 2, inspect(steered_rows)
    last_steer = steered_rows |> Enum.map(& &1["seq"]) |> Enum.max()

    assert Enum.any?(messages, fn m ->
             m["role"] == "assistant" and m["seq"] > last_steer and
               m["replyToClientMessageId"] == work_id
           end),
           "no answer followed the steers inside the turn: #{inspect(messages)}"

    # The waiting post then runs in its own turn, after the steered one.
    assert await(fn ->
             match?(
               %{"status" => "delivered"},
               Substrate.delivery_turn_for_client_message(ctx.base_dir, key, queued_id)
             )
           end)

    queued_turn = Substrate.delivery_turn_for_client_message(ctx.base_dir, key, queued_id)
    assert queued_turn["seq"] != seq
    assert queued_turn["startedAt"] >= ended["endedAt"]
    assert Enum.any?(answers(ctx, key), &(&1 =~ "QUEUED-AFTER"))

    # The steers added no turn: after the steered one there is only the post's.
    later = Enum.filter(Substrate.turns_for_session(ctx.base_dir, key), &(&1["seq"] > seq))
    assert [%{"seq" => queued_seq}] = later, inspect(later)
    assert queued_seq == queued_turn["seq"]

    # A steer for the turn that has ended is refused; nothing starts.
    settled = Substrate.turns_for_session(ctx.base_dir, key)
    stale = steer(ctx, key, seq, "STEER-MARKER-NEVER after the turn ended")
    assert %{"ok" => false, "code" => "steer_turn_ended"} = stale.body, inspect(stale.body)
    client = SimClient.settle(ctx.client, 3_000)
    ctx = %{ctx | client: client}
    assert Substrate.turns_for_session(ctx.base_dir, key) == settled
    assert Substrate.human_post_rows(ctx.base_dir, key, stale.id) == []

    {200, status} = SimClient.get(ctx.client, "/api/session-status", [{"sessionKey", key}])
    assert status["run"]["turnSeq"] == nil

    # The transcript Chat reads back holds each steered message once, in its turn.
    {:ok, history} = SimClient.history(ctx.client, key)

    for {sent, content} <- [{first, text}, {second, ""}] do
      assert [row] = Enum.filter(history, &(&1["clientMessageId"] == sent.id)), inspect(history)
      assert row["id"] == sent.body["messageId"]
      assert row["turnSeq"] == seq
      assert row["deviceId"] == ctx.client.device_id
      assert row["content"] == content
      assert row["submitter"]["displayName"] == "Steering Person"
      assert row["sender"] == sender
    end

    assert [row] = Enum.filter(history, &(&1["clientMessageId"] == second.id))
    assert Enum.map(row["attachments"], & &1["assetId"]) == [asset["assetId"]]

    # No refused steer, replay or conflict ever reached the model, and the
    # steered text never became a turn's prompt.
    requests = Scripted.requests(ctx.sandbox.scripted)
    refute Enum.any?(requests, &("never" in (&1["probes"] || []))), inspect(requests)
    refute Enum.any?(settled, &((&1["prompt"] || "") =~ @steer)), inspect(settled)

    # A steer at the turn's last step, while the model streams its final answer
    # and no tool call follows. Whichever way the harness settles it, the steer
    # never reaches the next turn: either the model is given it before this
    # turn ends, or it is refused and never given to the model at all.
    {:ok, client, final_id} = SimClient.post(ctx.client, key, "TERMINAL-BOUNDARY answer slowly")
    ctx = %{ctx | client: client}
    assert await(fn -> requests(ctx, "terminal", "text") != [] end)
    assert await(fn -> match?(%{"status" => "running"}, turn(ctx, final_id)) end)
    %{"seq" => final_seq} = turn(ctx, final_id)
    Process.sleep(2_000)
    late = steer(ctx, key, final_seq, "STEER-MARKER-TERMINAL one more thing")
    assert {:ok, final_ended} = Substrate.await_turn_terminal(ctx.base_dir, final_id, @wait_ms)
    assert final_ended["status"] == "delivered", inspect(final_ended)

    {:ok, client, next_id} = SimClient.post(ctx.client, key, "say AFTER-TERMINAL")
    ctx = %{ctx | client: client}
    assert {:ok, next} = Substrate.await_turn_terminal(ctx.base_dir, next_id, @wait_ms)
    assert next["status"] == "delivered", inspect(next)

    # Only the two posts made turns; the steer made none.
    after_queued =
      for t <- Substrate.turns_for_session(ctx.base_dir, key), t["seq"] > queued_seq, do: t["seq"]

    assert after_queued == [final_seq, next["seq"]], inspect(after_queued)

    carried =
      for r <- Scripted.requests(ctx.sandbox.scripted),
          "terminal" in (r["probes"] || []),
          do: round(r["t"] * 1000)

    case late.body do
      %{"ok" => true} = body ->
        assert body["turnSeq"] == final_seq
        {:ok, history} = SimClient.history(ctx.client, key)
        assert [row] = Enum.filter(history, &(&1["clientMessageId"] == late.id))
        assert row["turnSeq"] == final_seq

        assert carried != [] and Enum.min(carried) <= final_ended["endedAt"],
               "accepted at the last step, but first given to the model at #{inspect(carried)}, " <>
                 "after its turn ended at #{final_ended["endedAt"]}"

      %{"ok" => false, "code" => "steer_turn_ended"} ->
        assert carried == [], "a refused steer reached the model: #{inspect(carried)}"
        assert Substrate.human_post_rows(ctx.base_dir, key, late.id) == []

      other ->
        flunk("a steer at the last step answered #{inspect(other)}")
    end

    IO.puts("e2e: last-step steer on #{ctx.leg.harness}: #{inspect(late.body)}")
    if ctx.leg.harness == "codex", do: report_codex_binaries(ctx)

    assert_rows(ctx, rows)
  end

  defp turn(ctx, client_message_id),
    do: Substrate.turn_for_client_message(ctx.base_dir, client_message_id)

  defp requests(ctx, rule, kind) do
    for r <- Scripted.requests(ctx.sandbox.scripted), r["rule"] == rule, r["reply"] == kind, do: r
  end

  defp answers(ctx, key) do
    for %{"role" => "assistant", "content" => c} <- Substrate.messages(ctx.base_dir, key),
        do: to_string(c)
  end
end

defmodule Tightbeam.E2E.SteerUnsupportedTest do
  # Steering is on by default, and a harness whose adapter cannot steer
  # (OpenCode) reports so to Chat, and a
  # steer sent anyway is refused before anything reaches the harness: the turn
  # runs on unchanged and a message waiting behind it still runs after it.
  # Chat's own stop-then-send fallback is the client's and is not driven here.
  use Tightbeam.E2E.Case, area: "steer-current-turn", legs: :none

  import Tightbeam.E2E.OpenCode

  alias Tightbeam.ClientE2E.{Journeys, SimClient, Substrate}

  @moduletag timeout: 20 * 60_000
  @moduletag stands_in: "the language model"

  test "OpenCode reports steering unsupported and a steer changes nothing", context do
    gw = boot!(context)
    {:ok, cli_token} = Substrate.cli_token(gw.base)
    session = spawn_opencode!(gw)
    gate = Path.join(gw.dir, "gate")

    rules!(gw, [
      %{
        "id" => "work",
        "when" => %{"text" => "START-STEER-WORK"},
        "reply" => %{
          "say" => "Starting on it.",
          "shell" => "while [ ! -e '#{gate}' ]; do sleep 0.2; done; echo gate-opened"
        },
        "then" => %{"text" => "WORK FINISHED"}
      },
      %{
        "id" => "queued",
        "when" => %{"text" => "say QUEUED-AFTER"},
        "reply" => %{"text" => "QUEUED-AFTER"}
      }
    ])

    probe!(gw, %{"steer" => "STEER-MARKER-UNSUPPORTED"})
    wake!(gw, session, "START-STEER-WORK")
    assert await(fn -> match?([%{"status" => "running"}], turns(gw, session)) end), log(gw)
    assert await(fn -> requests(gw, "work") != [] end), log(gw)
    [%{"seq" => seq}] = turns(gw, session)

    {200, status} = SimClient.get(gw.client, "/api/session-status", [{"sessionKey", session}])
    capability = status["capabilities"]["steerCurrentRun"]
    assert %{"supported" => false, "attachmentsSupported" => false} = capability
    assert is_binary(capability["reason"])
    assert status["run"]["turnSeq"] == seq

    # A message for the agent that waits behind the running turn.
    wake!(gw, session, "say QUEUED-AFTER")

    {:ok, asset} = SimClient.upload(gw.client, "steer.png", "image/png", Journeys.image())

    for attachments <- [[], [asset]] do
      id = "c_steer_#{System.unique_integer([:positive, :monotonic])}"

      {200, body} =
        SimClient.post_json_as(gw.client, cli_token, "/api/session-control", %{
          "asUser" => gw.user,
          "sessionKey" => session,
          "action" => "steer_current_run",
          "turnSeq" => seq,
          "content" => "STEER-MARKER-UNSUPPORTED narrow it",
          "attachments" => attachments,
          "deviceId" => gw.client.device_id,
          "clientMessageId" => id
        })

      assert %{"ok" => false, "code" => "steer_unsupported"} = body, inspect(body)
      assert query(gw, "SELECT id FROM messages WHERE clientMessageId='#{id}'") == []
    end

    # The turn runs on unchanged.
    assert [%{"seq" => ^seq, "status" => "running"}] = turns(gw, session)

    File.write!(gate, "")

    assert await(fn ->
             match?(
               [%{"seq" => ^seq, "status" => "delivered"}, %{"status" => "delivered"}],
               turns(gw, session)
             )
           end),
           "#{inspect(turns(gw, session))}\n#{log(gw)}"

    assert Enum.any?(answers(gw, session), &(&1 =~ "WORK FINISHED"))
    assert Enum.any?(answers(gw, session), &(&1 =~ "QUEUED-AFTER"))

    requests =
      gw.logs |> hd() |> File.stream!() |> Enum.map(&JSON.decode!/1)

    refute Enum.any?(requests, &("steer" in (&1["probes"] || []))), inspect(requests)
  end
end

defmodule Tightbeam.E2E.SteerRealCodexTest do
  # One real Codex turn with the test credential, steered as Chat steers it.
  # Runs only under `--select real:codex:steer-current-turn`, never in `full`.
  # It passes only if the steered instruction takes effect in that same turn.
  use ExUnit.Case,
    async: true,
    parameterize: Tightbeam.E2E.real_selection_parameters("codex:steer-current-turn", ["codex"])

  import Tightbeam.E2E.Case
  import Tightbeam.E2E.Steer

  alias Tightbeam.ClientE2E.{SimClient, Substrate}

  @moduletag area: "steer-current-turn"
  @moduletag real_selection: "real:codex:steer-current-turn"
  @moduletag timeout: 10 * 60_000

  test "a real Codex turn follows an instruction steered into it", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    key = ctx.main_key
    gate = Path.join(ctx.sandbox.dir, "steer-gate-#{System.unique_integer([:positive])}")
    word = "PAMPLEMOUSSE#{System.unique_integer([:positive])}"

    prompt =
      "Use your shell tool to run exactly this command and wait for it to finish:\n" <>
        "while [ ! -e '#{gate}' ]; do sleep 1; done; echo gate-opened\n" <>
        "Then reply with one short sentence."

    {:ok, client, work_id} = SimClient.post(ctx.client, key, prompt)
    ctx = %{ctx | client: client}

    # The command is running: the turn is at a tool call.
    assert await(fn -> match?({_, 0}, System.cmd("pgrep", ["-f", gate])) end, 300_000),
           "the command never started"

    assert %{"seq" => seq, "status" => "running"} = turn(ctx, work_id)

    {200, status} = SimClient.get(ctx.client, "/api/session-status", [{"sessionKey", key}])
    assert %{"supported" => true} = status["capabilities"]["steerCurrentRun"]
    assert status["run"]["turnSeq"] == seq

    instruction =
      "Additional instruction for this same task: your final reply must include " <>
        "the exact word #{word}."

    sent = steer(ctx, key, seq, instruction)
    assert %{"ok" => true, "turnSeq" => ^seq} = sent.body, inspect(sent.body)

    File.write!(gate, "")
    assert {:ok, ended} = Substrate.await_turn_terminal(ctx.base_dir, work_id, 300_000)
    assert ended["status"] == "delivered", inspect(ended)

    messages = Substrate.messages(ctx.base_dir, key)
    assert [steered] = Enum.filter(messages, &(&1["clientMessageId"] == sent.id))

    reply =
      Enum.find(messages, fn m ->
        m["role"] == "assistant" and m["seq"] > steered["seq"] and
          m["replyToClientMessageId"] == work_id and to_string(m["content"]) =~ word
      end)

    assert reply, "the turn's answer did not follow the steered instruction: #{inspect(messages)}"

    # No turn was added for the steer.
    assert Enum.filter(Substrate.turns_for_session(ctx.base_dir, key), &(&1["seq"] > seq)) == []

    IO.puts(
      "e2e: real steer receipt turn #{seq} message #{sent.body["messageId"]} " <>
        "reply #{reply["id"]} contains #{word}"
    )

    report_codex_binaries(ctx)

    assert_rows(ctx, rows)
  end

  defp turn(ctx, client_message_id),
    do: Substrate.turn_for_client_message(ctx.base_dir, client_message_id)
end

defmodule Tightbeam.E2E.SteerRealClaudeLastStepTest do
  # One real Claude turn with the test credential: a steer sent at the turn's
  # last step, while Claude writes its final answer after its only tool call.
  # Runs only under `--select real:claude:steer-last-step`, never in `full`.
  # Either branch of the turn-end guard passes, and only the one observed is
  # credited: accepted, and the original turn's answer follows the
  # instruction; or refused as ended, and the next turn does not take it in.
  # An acceptance the turn did not follow, or that a later turn took in, fails.
  use ExUnit.Case,
    async: true,
    parameterize: Tightbeam.E2E.real_selection_parameters("claude:steer-last-step", ["claude"])

  import Tightbeam.E2E.Case
  import Tightbeam.E2E.Steer

  alias Tightbeam.ClientE2E.{SimClient, Substrate}

  @moduletag area: "steer-current-turn"
  @moduletag real_selection: "real:claude:steer-last-step"
  @moduletag timeout: 10 * 60_000

  test "a steer at a real Claude turn's last step is taken in that turn or refused", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    key = ctx.main_key
    done = Path.join(ctx.sandbox.dir, "steer-tool-done-#{System.unique_integer([:positive])}")
    word = "PAMPLEMOUSSE#{System.unique_integer([:positive])}"

    prompt =
      "Use your Bash tool once to run exactly this command: sleep 2; touch '#{done}'\n" <>
        "After it finishes, do not use any tool again. Write the numbers from 1 to 150, " <>
        "one per line, as your final answer."

    {:ok, client, work_id} = SimClient.post(ctx.client, key, prompt)
    ctx = %{ctx | client: client}

    # The tool call is over; Claude is writing its final answer.
    assert await(fn -> File.exists?(done) end, 300_000), "the command never ran"
    Process.sleep(1_500)
    assert %{"seq" => seq} = turn(ctx, work_id)

    # Claude reports steering only from an adapter carrying the turn-end guard.
    {200, status} = SimClient.get(ctx.client, "/api/session-status", [{"sessionKey", key}])
    assert %{"supported" => true} = status["capabilities"]["steerCurrentRun"]

    instruction =
      "Additional instruction for this same task: end your final answer with " <>
        "the exact word #{word}."

    late = steer(ctx, key, seq, instruction)
    assert {:ok, ended} = Substrate.await_turn_terminal(ctx.base_dir, work_id, 300_000)
    assert ended["status"] == "delivered", inspect(ended)

    {:ok, client, next_id} = SimClient.post(ctx.client, key, "Reply with exactly: NEXT-OK")
    ctx = %{ctx | client: client}
    assert {:ok, next} = Substrate.await_turn_terminal(ctx.base_dir, next_id, 300_000)
    assert next["status"] == "delivered", inspect(next)

    # Only the two posts made turns.
    later = for t <- Substrate.turns_for_session(ctx.base_dir, key), t["seq"] > seq, do: t["seq"]
    assert later == [next["seq"]], inspect(later)

    messages = Substrate.messages(ctx.base_dir, key)
    answers = fn id ->
      for m <- messages,
          m["role"] == "assistant",
          m["replyToClientMessageId"] == id,
          do: to_string(m["content"])
    end

    branch =
      case late.body do
        %{"ok" => true, "turnSeq" => ^seq} ->
          assert [steered] = Enum.filter(messages, &(&1["clientMessageId"] == late.id))
          assert Enum.any?(answers.(work_id), &(&1 =~ word)),
                 "accepted, but the original turn did not follow it: #{inspect(messages)}"

          refute Enum.any?(answers.(next_id), &(&1 =~ word)),
                 "the next turn acted on the steer: #{inspect(messages)}"

          "accepted in turn #{seq} as #{steered["id"]}"

        %{"ok" => false, "code" => "steer_turn_ended"} ->
          assert Substrate.human_post_rows(ctx.base_dir, key, late.id) == []
          refute Enum.any?(answers.(work_id) ++ answers.(next_id), &(&1 =~ word)),
                 "a refused steer was acted on: #{inspect(messages)}"

          "refused as ended; absent from turns #{seq} and #{next["seq"]}"

        other ->
          flunk("a steer at the last step answered #{inspect(other)}")
      end

    IO.puts("e2e: real Claude last-step steer receipt: #{branch}; reply #{inspect(late.body)}")
    assert_rows(ctx, rows)
  end

  defp turn(ctx, client_message_id),
    do: Substrate.turn_for_client_message(ctx.base_dir, client_message_id)
end
