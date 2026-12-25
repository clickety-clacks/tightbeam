defmodule Tightbeam.E2E.FirstRunTest do
  # The first-run journey on the scripted model: a fresh installation, sign-in
  # through the packaged CLI, Main and its Tour Guide, the installer's welcome,
  # the offer of Uncle Enzo for software development, learning it only after
  # the person agrees, the project's exec, and a working link to the exec's
  # chat (`Tightbeam.E2E.FirstRun` has the steps and what is stood in for).
  # The installer runs at a pseudo-terminal, as a person runs setup; a second
  # test runs it without one, as a coding agent does.
  #
  # `tightbeam setup` is not run, because it installs user services on the
  # machine; the journey makes the calls setup makes, in setup's order.
  #
  # The scripted Tour Guide does its work the way a model does: with shell tool
  # calls to the packaged CLI (`tightbeam learn`, `spawn` and `condition`). A
  # scripted model cannot show the Tour Guide teaches well, so this test also
  # checks that the model request for the welcome carried the installer's
  # welcome, the Tour Guide's guidance and the Uncle Enzo bundle description.
  use Tightbeam.E2E.Case, area: "first-run", harnesses: ["claude"]

  alias Tightbeam.E2E.FirstRun

  @moduletag timeout: 40 * 60_000

  @welcome """
  Welcome to Tightbeam! I'm your Tour Guide. Main is your ongoing point of contact, \
  and I'm here to help you get started.

  Kungfu gives Tightbeam agents reusable capabilities and ways of working. Uncle Enzo \
  gives you a mostly flat team of agents that plans, builds, reviews and ships work for \
  you: an exec talks with you and keeps the team focused, deliverators own delivering \
  each part, and generic agents carry out the work.

  What would you like to do with Tightbeam?\
  """

  @offer """
  For software development I recommend Uncle Enzo as the kungfu to start with. \
  Would you like me to install Uncle Enzo?\
  """

  @learned "Uncle Enzo is installed. Would you like to start a new project, or should I " <>
             "take a look at one you already have?"

  @created "Your Pantry exec is ready, and a new Chat tab should open with it. " <>
             "If it does not, use this link:"

  @exec_reply "Pantry exec here. Tell me what Pantry should do first."

  @tag stands_in:
         "claude.ai's browser sign-in (the claude CLI's auth login and auth status) " <>
           "and the person's web browser (xdg-open and open)"
  test "a fresh installation reaches its project exec's chat through the Tour Guide",
       context do
    record = FirstRun.run!(context, &script/1)

    assert record.offered =~ "Uncle Enzo"
    assert record.exec_reply =~ @exec_reply

    # What the Tour Guide's model was given for the welcome.
    requests =
      record.sandbox.scripted.requests
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    # The welcome turn's own request: Claude Code also sends side requests
    # without tools (a title), which carry only the prompt.
    welcome = Enum.find(requests, &(&1["rule"] == "welcome" and (&1["tools"] || []) != []))
    assert welcome, "no model request with tools answered the installer's welcome"

    assert Enum.sort(welcome["probes"] || []) ==
             ["chat-root", "fact-kind", "gateway", "tour-guide", "uncle-enzo", "welcome"],
           "the welcome's model request carried only #{inspect(welcome["probes"])}"

    # The Tour Guide's work was its own tool calls.
    for rule <- ["learn", "create"] do
      assert Enum.any?(requests, &(&1["rule"] == rule and &1["reply"] == "shell")),
             "the Tour Guide made no #{rule} tool call"
    end
  end

  # Setup run by a coding agent or a script has no terminal. The Tour Guide
  # still gets the installer's welcome; the installer prints its Tuner link,
  # opens no browser and finishes without waiting for the project.
  @tag stands_in:
         "claude.ai's browser sign-in (the claude CLI's auth login and auth status) " <>
           "and the person's web browser (xdg-open and open)"
  test "without a terminal the installer still sends the welcome and prints the link",
       context do
    record = FirstRun.welcome_without_terminal!(context, &script/1)
    assert record.welcome =~ "I'm your Tour Guide"
  end

  # The scripted Tour Guide. Each rule answers the person's latest message.
  defp script(%{fact_kind: kind, chat_root: chat, gateway: gateway}) do
    create =
      "key=$(tightbeam spawn --display 'Pantry exec' --name exec:pantry " <>
        "--archetype #{FirstRun.exec_archetype()} --key first-run-pantry-exec " <>
        "| python3 -c 'import json,sys; d=json.load(sys.stdin); " <>
        "print(d.get(\"sessionKey\") or d[\"session\"][\"sessionKey\"])') && " <>
        "tightbeam condition --kind #{kind} --scope \"$key\" > /dev/null && " <>
        "python3 -c 'import sys, urllib.parse as u; " <>
        "print(\"[Open the Pantry exec in Chat](\" + sys.argv[1] + \"?\" + " <>
        "u.urlencode({\"gateway\": sys.argv[2], \"session\": sys.argv[3]}) + \")\")' " <>
        "'#{chat}' '#{gateway}' \"$key\""

    %{
      # The installer must give the model what the link and the fact need.
      "probes" =>
        Map.merge(FirstRun.probes(), %{
          "chat-root" => chat,
          "gateway" => gateway,
          "fact-kind" => kind
        }),
      "rules" => [
        %{
          "id" => "welcome",
          "when" => %{"text" => "introduce yourself as their Tour Guide"},
          "reply" => %{"text" => @welcome}
        },
        %{"id" => "offer", "when" => %{"text" => FirstRun.dev()}, "reply" => %{"text" => @offer}},
        %{
          "id" => "learn",
          "when" => %{"text" => FirstRun.yes()},
          "reply" => %{"shell" => "tightbeam learn uncle-enzo"},
          "then" => %{"text" => @learned}
        },
        %{
          "id" => "create",
          "when" => %{"text" => FirstRun.project()},
          "reply" => %{"shell" => create},
          "then" => %{"text" => @created, "echo" => true}
        },
        %{
          "id" => "exec",
          "when" => %{"text" => FirstRun.hello_exec()},
          "reply" => %{"text" => @exec_reply}
        }
      ],
      "default" => %{"text" => "OK"}
    }
  end
end

defmodule Tightbeam.E2E.FirstRunRealTest do
  # The same journey with a real Tour Guide on the real Claude leg (`full`
  # only). The person answers what the Tour Guide actually asked, so the number
  # of turns varies. Outcomes are judged, not wording: the welcome names the
  # Tour Guide, Main, kungfu and Uncle Enzo and asks something; Uncle Enzo is
  # offered and learned only after the person agrees; an Uncle Enzo exec exists
  # and the project-ready fact names it; the Tour Guide's link opens it; and
  # the exec answers a message sent through Chat.
  use Tightbeam.E2E.Case, area: "first-run", source: "real", harnesses: ["claude"]

  alias Tightbeam.E2E.FirstRun

  @moduletag timeout: 60 * 60_000

  @tag stands_in:
         "claude.ai's browser sign-in (the claude CLI's auth login and auth status) " <>
           "and the person's web browser (xdg-open and open)"
  test "a real Tour Guide takes a fresh installation to its project exec's chat", context do
    record = FirstRun.run!(context)
    assert record.offered =~ ~r/uncle enzo/i

    IO.puts(
      "e2e: first-run real journey reached #{record.exec} after #{record.turns} messages " <>
        "from the person"
    )
  end
end
