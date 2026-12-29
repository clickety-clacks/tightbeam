defmodule Tightbeam.E2E.FirstRunTest do
  # The first-run journey on the scripted model: a fresh installation, sign-in
  # through the packaged CLI, Main and its Tour Guide, the installer's general
  # welcome, a goal that is not software, the offer of Uncle Enzo for each
  # software ask (also after a decline, and from Main), learning it only after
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
  # scripted model cannot show how the Tour Guide behaves, so this test also
  # checks what the models were given: the welcome's request carried the
  # installer's general welcome, the Tour Guide's guidance with its tour and
  # software offer, and the Uncle Enzo bundle description; Main's answer to the
  # software ask carried Main's guidance with the software offer. The real leg
  # (`FirstRunRealTest`) shows the behaviour.
  use Tightbeam.E2E.Case, area: "first-run", harnesses: ["claude"]

  alias Tightbeam.E2E.FirstRun

  @moduletag timeout: 40 * 60_000

  @welcome """
  Welcome to Tightbeam! I'm your Tour Guide. Tightbeam runs a team of AI agents \
  for you, and Main is your ongoing point of contact. What would you like agents \
  to do for you?\
  """

  @note """
  Here is a draft: "Hi neighbours! We're having a street party on Saturday. \
  Come along and bring a dish to share." Is there anything else you'd like?\
  """

  @offer """
  A kungfu is a way of working your agents can learn: a packaged playbook with its \
  own team roles, instructions and skills, plus rules that Tightbeam enforces so the \
  playbook is followed. Uncle Enzo is the kungfu for software projects. You talk to \
  one exec, who keeps the team on what you want. Want me to learn it for you? You \
  can remove it later.\
  """

  @declined "No problem. Tell me whenever you'd like help with something."

  @learned "I learned Uncle Enzo: its roles are now available and its rules are active. " <>
             "Would you like to start a new project, or should I take a look at one you " <>
             "already have?"

  @created "Your Pantry exec is ready. Open it here:"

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

    for probe <- [
          "chat-root",
          "fact-kind",
          "welcome",
          "tour-guide",
          "tour",
          "software-offer",
          "uncle-enzo"
        ] do
      assert probe in (welcome["probes"] || []),
             "the welcome's model request carried only #{inspect(welcome["probes"])}"
    end

    # Main's answer to the software ask carried Main's software offer.
    assert Enum.any?(
             requests,
             &(&1["rule"] == "dev" and (&1["tools"] || []) != [] and
                 Enum.all?(["main", "software-offer"], fn p -> p in (&1["probes"] || []) end))
           ),
           "no model request for Main's answer to the software ask carried its software offer"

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

  # Case 6: the provider refuses the welcome turn, so the person sees no
  # welcome. Their first message reaches the Tour Guide with its guidance's
  # tour and is answered.
  @tag stands_in:
         "claude.ai's browser sign-in (the claude CLI's auth login and auth status) " <>
           "and the person's web browser (xdg-open and open)"
  test "when the welcome turn fails, the person's first message starts the tour", context do
    record = FirstRun.first_message_starts_tour!(context, &refused_welcome/1)
    assert record.reply =~ "I'm your Tour Guide"

    requests =
      record.sandbox.scripted.requests
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    assert Enum.any?(requests, &(&1["rule"] == "welcome" and &1["reply"] == "refuse")),
           "the provider never refused the welcome"

    assert Enum.any?(
             requests,
             &(&1["rule"] == "hello" and (&1["tools"] || []) != [] and
                 "tour" in (&1["probes"] || []))
           ),
           "the request for the person's first message did not carry the Tour Guide's tour"
  end

  # The script with the welcome refused as a provider refuses a request. The
  # person's first message comes first, so it is answered even when the
  # refused welcome is still part of the conversation.
  defp refused_welcome(context) do
    refusal = %{
      "status" => 400,
      "body" => %{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" => "Output blocked by content filtering policy"
        }
      }
    }

    script = script(context)

    rules =
      Enum.map(script["rules"], fn
        %{"id" => "welcome"} = rule -> %{rule | "reply" => %{"refuse" => refusal}}
        rule -> rule
      end)

    hello = %{
      "id" => "hello",
      "when" => %{"text" => FirstRun.hello_tour()},
      "reply" => %{"text" => @welcome}
    }

    %{script | "rules" => [hello | rules]}
  end

  # The scripted Tour Guide. Each rule answers the person's latest message.
  defp script(%{fact_kind: kind, chat_root: chat}) do
    create =
      "key=$(tightbeam spawn --display 'Pantry exec' --name exec:pantry " <>
        "--archetype #{FirstRun.exec_archetype()} --key first-run-pantry-exec " <>
        "| python3 -c 'import json,sys; d=json.load(sys.stdin); " <>
        "print(d.get(\"sessionKey\") or d[\"session\"][\"sessionKey\"])') && " <>
        "tightbeam condition --kind #{kind} --scope \"$key\" > /dev/null && " <>
        "python3 -c 'import sys, urllib.parse as u; " <>
        "print(\"[Open the Pantry exec](\" + sys.argv[1].rstrip(\"/\") + " <>
        "\"/tuner?session=\" + u.quote(sys.argv[2], safe=\"\") + \")\")' " <>
        "'#{chat}' \"$key\""

    %{
      # The installer must give the model what the link and the fact need.
      "probes" => Map.merge(FirstRun.probes(), %{"chat-root" => chat, "fact-kind" => kind}),
      "rules" => [
        %{
          "id" => "welcome",
          "when" => %{"text" => "introduce yourself as their Tour Guide"},
          "reply" => %{"text" => @welcome}
        },
        %{
          "id" => "other",
          "when" => %{"text" => FirstRun.other()},
          "reply" => %{"text" => @note}
        },
        %{"id" => "dev", "when" => %{"text" => FirstRun.dev()}, "reply" => %{"text" => @offer}},
        %{
          "id" => "decline",
          "when" => %{"text" => FirstRun.decline()},
          "reply" => %{"text" => @declined}
        },
        %{
          "id" => "dev-again",
          "when" => %{"text" => FirstRun.dev_again()},
          "reply" => %{"text" => @offer}
        },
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
  # The same journey with a real Tour Guide and Main on the real Claude leg
  # (`real:claude:first-run` only). Here the offer checks show the behaviour: the welcome is
  # general (it names the Tour Guide and Main, asks something, and does not
  # pitch Uncle Enzo; naming it as one example of a kungfu is allowed); a goal
  # that is not software gets no offer; a software ask gets one, and so does
  # the next after a decline, and the same ask made to Main; nothing is learned
  # before the person agrees. Wording is not judged. After the yes the person
  # answers what the Tour Guide asked, so the number of turns varies: an Uncle
  # Enzo exec exists and the project-ready fact names it; the Tour Guide's link
  # opens it; and the exec answers a message sent through Chat.
  use ExUnit.Case,
    async: true,
    parameterize: Tightbeam.E2E.real_selection_parameters("claude:first-run", ["claude"])

  import Tightbeam.E2E.Case

  @moduletag area: "first-run"
  @moduletag real_selection: "real:claude:first-run"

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

  # Case 6 with a real Tour Guide: no welcome reached it, and the person's
  # first message must get the general welcome.
  @tag stands_in:
         "claude.ai's browser sign-in (the claude CLI's auth login and auth status) " <>
           "and the person's web browser (xdg-open and open)"
  test "a real Tour Guide gives the tour when the person writes first", context do
    FirstRun.first_message_starts_tour!(context)
  end
end
