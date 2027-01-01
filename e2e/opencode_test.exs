# The opencode area: OpenCode as an agent's harness.
#
# The packaged gateway, OpenCode itself, Tightbeam's launcher and its plugin are
# real. The language model is the scripted server (e2e/fake_model), signed in as a
# local OpenAI-compatible provider, so these need no credential.

defmodule Tightbeam.E2E.OpenCodeTest do
  use Tightbeam.E2E.Case, area: "opencode", legs: :none

  import Tightbeam.E2E.OpenCode

  alias Tightbeam.ClientE2E.SimClient
  alias Tightbeam.E2E.ArchetypeSandbox

  @moduletag timeout: 20 * 60_000
  @moduletag stands_in: "the language model"

  test "an agent streams its work and keeps its conversation when tuned and restarted",
       context do
    gw = boot!(context)
    session = spawn_opencode!(gw)
    item = gw |> cli!(["work-item-create", "--title", "Kept"]) |> json!() |> Map.fetch!("id")
    assign = ["assign", "--session", session, "--subject", "Keep this", "--work-item", item]
    cli!(gw, assign)

    # What it says before a tool call reaches the person while the tool still runs.
    gate = Path.join(gw.dir, "gate")

    rules!(gw, [
      %{
        "id" => "work",
        "when" => %{"text" => "START-WORK"},
        "reply" => %{
          "say" => "Starting on it.",
          "shell" => "while [ ! -e '#{gate}' ]; do sleep 0.2; done; echo tool-$((40 + 2))"
        },
        "then" => %{"text" => "Finished:", "echo" => true}
      }
    ])

    wake!(gw, session, "START-WORK")

    said =
      &(&1["type"] == "change" and inspect(&1) =~ session and inspect(&1) =~ "Starting on it.")

    assert {:ok, _frame, client} = SimClient.await(gw.client, 0, said, 120_000)
    gw = %{gw | client: client}
    assert [%{"status" => "running"}] = turns(gw, session)
    refute Enum.any?(answers(gw, session), &(&1 =~ "Finished:"))

    # A tune while it works leaves that turn running, and the next one uses it.
    cli!(gw, ["tune", "--session", session, "--model", "fake/e2e-second"])
    File.write!(gate, "")
    assert await(fn -> Enum.any?(answers(gw, session), &(&1 =~ "Finished:")) end), log(gw)
    assert List.last(answers(gw, session)) =~ "tool-42"
    assert [conversation] = conversations(gw, session)

    # OpenCode's adapter has no activity mapping (docs/tool-activity.md), so
    # its tool call is recorded with no activity block on the stored events or
    # their change-stream notices: nothing is inferred from the call.
    events = turn_events!(gw, session)
    tools = Enum.filter(events, &(&1["kind"] in ~w(tool.started tool.ended)))
    assert Enum.any?(tools, &(&1["kind"] == "tool.ended")), inspect(events)
    refute Enum.any?(events, &Map.has_key?(&1, "activity")), inspect(tools)

    for event <- tools do
      assert {200, %{"item" => detail}} =
               SimClient.get(gw.client, turn_events_path(session) <> "/" <> event["id"])

      refute Map.has_key?(detail, "activity"), inspect(detail)
    end

    client = SimClient.settle(gw.client, 500)
    gw = %{gw | client: client}

    notices =
      client
      |> SimClient.frames()
      |> Enum.map(&SimClient.notice(&1, "tool_call.event_recorded"))
      |> Enum.filter(&(is_map(&1) and &1["sessionKey"] == session))

    assert notices != []
    refute Enum.any?(notices, &Map.has_key?(&1, "activity")), inspect(notices)

    # From here every request shows whether it carries that history.
    probe!(gw, %{"history" => "tool-42"})
    text = &%{"id" => &1, "when" => %{"text" => &1}, "reply" => %{"text" => "Did #{&1}."}}
    rules!(gw, Enum.map(~w(NEXT-TURN AFTER-RESTART AFTER-TUNE AFTER-BOTH), text))

    assert ["Did NEXT-TURN."] = answer!(gw, session, "NEXT-TURN")
    assert [%{"model" => "e2e-second", "probes" => ["history"]}] = requests(gw, "NEXT-TURN")

    gw = restart!(gw)
    assert ["Did AFTER-RESTART."] = answer!(gw, session, "AFTER-RESTART")
    assert [%{"model" => "e2e-second", "probes" => ["history"]}] = requests(gw, "AFTER-RESTART")

    cli!(gw, ["tune", "--session", session, "--model", "fake/e2e-echo"])
    assert ["Did AFTER-TUNE."] = answer!(gw, session, "AFTER-TUNE")
    assert [%{"model" => "e2e-echo", "probes" => ["history"]}] = requests(gw, "AFTER-TUNE")

    gw = restart!(gw)
    assert ["Did AFTER-BOTH."] = answer!(gw, session, "AFTER-BOTH")
    assert [%{"model" => "e2e-echo", "probes" => ["history"]}] = requests(gw, "AFTER-BOTH")

    assert conversations(gw, session) == [conversation]

    assert [%{"state" => "open", "holderKey" => ^session}] =
             query(gw, "SELECT state, holderKey FROM assignments WHERE workItemId='#{item}'")
  end

  # OpenCode itself would wait out a used-up plan's days without a word.
  for {name, class, model, refusal} <- [
        {"a used-up plan", "rate-limit-dead", "fake/e2e-echo",
         %{
           "status" => 429,
           "headers" => %{"retry-after" => "259200"},
           "body" => %{
             "type" => "error",
             "error" => %{"type" => "GoUsageLimitError", "message" => "Weekly limit reached."},
             "metadata" => %{"workspace" => "wrk_e2e", "limitName" => "Weekly"}
           }
         }},
        {"a rejected key", "auth-dead", "anthropic/claude-haiku-5-5",
         %{
           "status" => 401,
           "body" => %{
             "type" => "error",
             "error" => %{
               "type" => "authentication_error",
               "message" => "invalid key: e2e-anthropic-key"
             }
           }
         }}
      ] do
    @class class
    @model model
    @refusal refusal
    @tag stands_in: "the provider's answers for #{name}"
    test "#{name} ends the turn at once, and work resumes once it is over", context do
      gw = boot!(context, providers: ["anthropic"], env: [ArchetypeSandbox.flag()])
      onboard_key!(gw, "anthropic", "e2e-anthropic-key")
      # The person's Main, which is told of a sign-in the provider refuses.
      {:ok, _main} = SimClient.seed_main("127.0.0.1", gw.port, gw.client.token)

      # On the used-up plan every OpenCode agent so far is sandboxed, so the check
      # that ends the hold runs where no other has.
      sandboxed =
        if @class == "rate-limit-dead" do
          archetype!(gw, "locked", ~s([sandbox.network]\ndomains = ["registry.npmjs.org"]))
          ["--archetype", "locked"]
        else
          []
        end

      [one, two] =
        for _ <- 1..2,
            do: spawn!(gw, ["--harness", "opencode", "--model", @model] ++ sandboxed)

      for session <- [one, two], do: answer!(gw, session, "Say OK")
      default!(gw, %{"refuse" => @refusal})

      for session <- [one, two] do
        turn = turn!(gw, session, "ANYTHING")
        assert turn["status"] == "failed"
        assert turn["endedAt"] - turn["startedAt"] < 60_000, "it waited: #{inspect(turn)}"
      end

      assert [_, _] = seen = observations(gw, [one, two])
      assert Enum.uniq(seen) == [%{"failureClass" => @class, "harness" => "opencode"}]

      [%{"error" => error}] = Enum.filter(turns(gw, one), &(&1["status"] == "failed"))

      if @class == "auth-dead" do
        # The provider repeated the key; what is kept of its answer does not.
        assert error =~ "invalid key: [REDACTED]" and not (error =~ "e2e-anthropic-key"), error
      else
        # Three days from now, as the provider said.
        assert %{"data" => %{"resetAt" => reset_at}} = JSON.decode!(error)
        assert_in_delta reset_at, System.system_time(:millisecond) + 259_200_000, 600_000
      end

      # Two agents met it, so the harness is on hold.
      assert await(fn -> holds(gw) != [] end), "no hold\n#{log(gw)}"
      assert [%{"id" => hold, "failureClass" => @class}] = holds(gw)

      rules!(gw, [
        %{"id" => "LATER", "when" => %{"text" => "LATER"}, "reply" => %{"text" => "Ran."}}
      ])

      if @class == "rate-limit-dead" do
        # A message waits, and a check while nothing has changed keeps the hold.
        said = answers(gw, one)
        wake!(gw, one, "LATER")
        cli!(gw, ["harness-health-retry", hold])

        assert await(fn -> match?([%{"outcome" => "failed"}], checks(gw)) end),
               "no recovery check\n#{log(gw)}"

        assert [%{"id" => ^hold}] = holds(gw)
        assert answers(gw, one) == said
        default!(gw, %{"text" => "OK"})
        cli!(gw, ["harness-health-retry", hold])
      else
        # With a new key the next message is answered, which ends the hold.
        default!(gw, %{"text" => "OK"})
        onboard_key!(gw, "anthropic", "e2e-anthropic-key-two")
        wake!(gw, one, "LATER")
      end

      assert await(fn -> holds(gw) == [] end), "the hold stayed: #{inspect(checks(gw))}"
      assert await(fn -> "Ran." in answers(gw, one) end), inspect(turns(gw, one))
    end
  end

  defp turn_events_path(session),
    do: "/api/sessions/#{URI.encode(session, &URI.char_unreserved?/1)}/turn-events"

  defp turn_events!(gw, session) do
    assert {200, %{"items" => items}} = SimClient.get(gw.client, turn_events_path(session))
    items
  end

  defp observations(gw, sessions) do
    query(
      gw,
      "SELECT failureClass, harness FROM harness_health_observations " <>
        "WHERE evidenceKind != 'normal-turn-success' " <>
        "AND sessionKey IN (#{Enum.map_join(sessions, ",", &"'#{&1}'")})"
    )
  end

  defp holds(gw),
    do:
      query(
        gw,
        "SELECT id, failureClass FROM harness_health_incidents " <>
          "WHERE state='open' AND harness='opencode'"
      )

  defp checks(gw),
    do: query(gw, "SELECT outcome, errorExcerpt FROM harness_health_recovery_checks")
end

defmodule Tightbeam.E2E.OpenCodeRulesTest do
  use Tightbeam.E2E.Case, area: "opencode", legs: :none

  import Tightbeam.E2E.OpenCode

  @moduletag timeout: 20 * 60_000
  @moduletag stands_in: "the language model"

  @text "The release ledger is closed: ask its keeper to add the line"

  test "a rail refuses a tool call before it runs", context do
    gw = boot!(context)

    rail = """
    [[statute]]
    name = "closed-ledger"
    on = "tool-call"
    archetypes = ["*"]
    tool = "Bash"
    pattern = "closed-ledger[.]txt"
    text = "#{@text}"
    """

    [open, closed] = for name <- ~w(open closed), do: Path.join(gw.dir, "#{name}-ledger.txt")

    rules!(
      gw,
      for {id, file} <- [{"WRITE-OPEN", open}, {"WRITE-CLOSED", closed}] do
        %{
          "id" => id,
          "when" => %{"text" => id},
          "reply" => %{"shell" => "echo line >> '#{file}' && echo written"},
          "then" => %{"text" => "#{id} returned:", "echo" => true}
        }
      end
    )

    session = spawn_opencode!(gw)

    # Without the rail the same call runs.
    assert "WRITE-CLOSED returned:\nwritten" <> _ =
             List.last(answer!(gw, session, "WRITE-CLOSED"))

    assert File.read!(closed) == "line\n"
    File.rm!(closed)

    gw =
      restart!(gw, [], fn ->
        identity = Path.join(gw.base, "identity")
        File.mkdir_p!(Path.join(identity, "rails"))
        File.write!(Path.join(identity, "rails/closed-ledger.toml"), rail)
        git = ["-C", identity, "-c", "user.name=e2e", "-c", "user.email=e2e@example.invalid"]
        {_, 0} = System.cmd("git", git ++ ["add", "rails"])
        {_, 0} = System.cmd("git", git ++ ["commit", "-qm", "Close the ledger"])
        :ok
      end)

    # The agent repeats back what its shell tool returned.
    told = List.last(answer!(gw, session, "WRITE-CLOSED"))
    assert told =~ "[gate: closed-ledger] #{@text}", told
    refute File.exists?(closed), "the call the rail refuses ran"

    told = List.last(answer!(gw, session, "WRITE-OPEN"))
    assert told =~ "written" and not (told =~ "[gate:"), told
    assert File.read!(open) == "line\n"
  end
end
