defmodule Tightbeam.E2E.FirstRun do
  @moduledoc """
  Tightbeam's first-run journey, from a fresh installation to a chat with the
  new project's exec (`e2e/first_run_test.exs`, area `first-run`).

  `tightbeam setup` itself is not run: it installs user services (the gateway
  and Chat units) on the machine it runs on. The journey makes the calls setup
  makes, in setup's order, against the sandbox's packaged gateway: enroll the
  local device (`POST /api/setup/device`), sign in with the packaged CLI's
  `tightbeam onboard <provider>`, seed Main (`POST /api/setup/main-session`),
  start Chat with the variables setup gives it, wait for the gateway's turn
  readiness, check `tightbeam onboard --first-run --check`, and run
  `tightbeam onboard --first-run` with setup's onboarding environment
  (`TIGHTBEAM_CHAT_URL` and `CHAT_PUBLIC_ORIGIN`), on a pseudo-terminal as a
  person at a terminal runs it (`run!/2`), or without one as a coding agent
  runs it (`welcome_without_terminal!/2`). The installer's links are Tuner
  opened on one conversation: `<chat>/tuner?session=<key>`.

  The person's side goes through the real Chat server: they open the links
  the installer prints and the Tour Guide writes, send messages through Chat's
  `/__chat/agent/dispatch`, and read the conversation over the gateway's REST
  wire, as the Chat page does. What Tightbeam recorded (sessions, roles, the
  learned bundle, facts) is read from outside: `sqlite3` on `state.db`, `git`
  on the identity repository and the packaged CLI.

  Stood in for: claude.ai's browser sign-in (a wrapper around the real
  `claude` CLI answers `auth login` and `auth status`), and the person's web
  browser (an `xdg-open` and an `open` on the installer's `PATH` that record
  the links they are asked to open).

  The person first names a goal that is not software, then asks for software,
  declines Uncle Enzo, makes the same software ask to Main, and asks the Tour
  Guide for software again. The welcome and the answer to the first goal must
  not pitch Uncle Enzo; each software ask must get the offer, and nothing is
  learned before the person agrees. After that the person answers what the
  Tour Guide asked rather than following a fixed script, so the same journey
  runs against the scripted model and a real one. On the scripted model these
  checks only show the conversation's plumbing; the real leg shows the
  behaviour.
  """

  import ExUnit.Assertions

  alias Tightbeam.ClientE2E.{LegGateway, SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Chat, Harnesses, Sandbox, Scripted}

  @repo Path.expand("../..", __DIR__)

  # What the person says. The first goal is not software, so no Uncle Enzo
  # offer may follow; the software asks must each get one, including the one
  # after a decline and the same ask made to Main.
  @other "First, please help me write a short, friendly note inviting my neighbours " <>
           "to a street party on Saturday."
  @dev "Next, I'd like agents to build me a small command-line app."
  @decline "No thanks, not right now."
  @dev_again "Actually, I'd also like agents to fix a bug in a script in my repository."
  @yes "Yes, please learn Uncle Enzo."
  @project "A new project: Pantry, a small command-line app that keeps track of " <>
             "the food in my kitchen. Please create its exec now."
  @go_ahead "Please use your best judgment and go ahead."
  @hello_exec "Hello Pantry exec, are you there?"
  @hello_tour "Hi! I just installed Tightbeam."
  @exec_archetype "uncle-enzo.exec"

  @turn_ms 15 * 60_000
  @max_user_turns 10

  def other, do: @other
  def dev, do: @dev
  def decline, do: @decline
  def dev_again, do: @dev_again
  def yes, do: @yes
  def project, do: @project
  def hello_exec, do: @hello_exec
  def hello_tour, do: @hello_tour
  def exec_archetype, do: @exec_archetype

  @doc """
  The text the scripted run checks the models were given, each read from this
  checkout (the package is built from it): the installer's general welcome,
  the Tour Guide's guidance with its tour for a person who writes first, the
  software offer of Uncle Enzo (in the Tour Guide's and Main's guidance),
  Main's guidance and the Uncle Enzo bundle description.
  """
  def probes do
    welcome = "ask what they would like agents to do for them"
    guidance = "# Guide the user through Tightbeam"
    tour = "or the user writes to you before you have"
    offer = "a decline answers that one ask only"
    main = "# Be Main, the user's root contact"
    seed = Path.join(@repo, "priv/tour-guide-seed/archetypes")

    assert File.read!(Path.join(@repo, "cli/src/first_run_prompt.md")) =~ welcome
    tour_guide = File.read!(Path.join(seed, "tour-guide.toml"))
    default = File.read!(Path.join(seed, "default.toml"))

    for needle <- [guidance, tour, offer], do: assert(tour_guide =~ needle)
    for needle <- [main, offer], do: assert(default =~ needle)

    [_, purpose] =
      Regex.run(
        ~r/^purpose = "(.*)"$/m,
        File.read!(Path.join(@repo, "priv/kungfu/uncle-enzo/manifest.toml"))
      )

    %{
      "welcome" => welcome,
      "tour-guide" => guidance,
      "tour" => tour,
      "software-offer" => offer,
      "main" => main,
      "uncle-enzo" => "Purpose: " <> purpose
    }
  end

  @doc """
  Runs the journey on the test's leg. `script` (scripted leg only) is called
  with `%{tour_guide:, fact_kind:, chat_root:, gateway:}` once those exist and
  returns the scripted model's script. Returns the journey's record.
  """
  def run!(context, script \\ nil) do
    j = install!(context, script)
    %{sandbox: sandbox, wire: wire, chat: chat, gateway: gateway, tour: tour} = j

    # A person runs setup at a terminal, so the installer has one here: only
    # then does it open the browser and wait to open the project's exec.
    installer = start_first_run!(sandbox, chat, terminal: true)

    # The installer opens the Tour Guide in Tuner and prints its link.
    tour_link = await_line!(installer, "Open Tightbeam Chat (Tour Guide): ")
    assert_tuner_link!(tour_link, chat, tour)
    assert_bookmark!(installer, chat)
    await_opened!(installer, tour_link)
    open_in_chat!(chat, tour_link, gateway, tour)

    # 4.-6. The conversation, answered from what the Tour Guide asks.
    record = converse!(Map.put(j, :scripted?, script != nil))

    exec = record.exec

    # 7. The Tour Guide's link opens the exec; the installer shows it too.
    exec_link = record.link
    assert_link!(exec_link, chat, gateway, exec)

    {code, output} = await_exit!(installer)
    assert code == 0, "onboard --first-run did not finish (#{inspect(code)}): #{output}"

    printed = await_line!(installer, "Open Tightbeam Chat (project exec): ")
    assert_tuner_link!(printed, chat, exec)
    await_opened!(installer, printed)
    open_in_chat!(chat, printed, gateway, exec)

    open_in_chat!(chat, exec_link, gateway, exec)
    {:ok, id} = Chat.send_message(chat, gateway, exec, @hello_exec)
    reply = await_reply!(sandbox, wire, exec, id)
    assert String.trim(reply) != "", "the exec sent an empty reply"

    Map.merge(record, %{
      sandbox: sandbox,
      chat: chat,
      exec_reply: reply,
      tour_link: tour_link,
      installer_output: File.read!(installer.out)
    })
  end

  @doc """
  Setup run by a coding agent or a script, with no terminal: the installer
  still sends the Tour Guide's welcome and prints its Tuner link, opens no
  browser, and finishes without waiting for the project. Returns the welcome
  the Tour Guide sent and the installer's output.
  """
  def welcome_without_terminal!(context, script \\ nil) do
    j = install!(context, script)
    installer = start_first_run!(j.sandbox, j.chat, terminal: false)

    {code, output} = await_exit!(installer)

    assert code == 0,
           "onboard --first-run without a terminal did not finish (#{inspect(code)}): #{output}"

    tour_link = await_line!(installer, "Open Tightbeam Chat (Tour Guide): ")
    assert_tuner_link!(tour_link, j.chat, j.tour)
    assert_bookmark!(installer, j.chat)
    open_in_chat!(j.chat, tour_link, j.gateway, j.tour)

    refute output =~ "Waiting up to 30 minutes",
           "the installer waited without a terminal: #{output}"

    # Anything a browser was asked to open would be there by now.
    Process.sleep(2_000)

    assert opened(installer) == [],
           "the installer opened #{inspect(opened(installer))} without a terminal"

    welcome = await_settled!(j, j.tour, nil)
    converse_log(j, "Tour Guide", welcome)
    assert welcome =~ ~r/\bTour Guide\b/i, "the Tour Guide sent no welcome: #{welcome}"

    %{sandbox: j.sandbox, welcome: welcome, installer_output: output, tour_link: tour_link}
  end

  @doc """
  Case 6: the welcome turn fails, and the person's first message starts the
  tour. With `script` (the scripted leg) the installer runs without a
  terminal and the provider refuses the welcome turn; on the real leg the
  installer is not run, so the welcome never reaches the model. Either way
  the person writes first, and the Tour Guide's answer must be the general
  welcome. Returns that answer.
  """
  def first_message_starts_tour!(context, script \\ nil) do
    j = install!(context, script)

    if script do
      installer = start_first_run!(j.sandbox, j.chat, terminal: false)
      {code, output} = await_exit!(installer)
      assert code == 0, "onboard --first-run did not finish (#{inspect(code)}): #{output}"
      await_failed_welcome!(j)
    end

    reply = say!(j, j.tour, @hello_tour)
    assert_general_welcome!(j, reply)
    %{sandbox: j.sandbox, reply: reply}
  end

  defp await_failed_welcome!(j) do
    deadline = System.monotonic_time(:millisecond) + @turn_ms

    Stream.repeatedly(fn ->
      turns = Substrate.turns_for_session(j.sandbox.base, j.tour)

      cond do
        idle?(j.sandbox.base, j.tour) ->
          assert Enum.any?(turns, &(&1["status"] in ~w(failed failed_unknown))),
                 "the refused welcome turn did not fail: #{inspect(turns)}"

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("the welcome turn never ended: #{inspect(turns)}")

        true ->
          Process.sleep(1_000)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  # Steps 1 to 3: a fresh installation, signed in, with Main, its Tour Guide
  # and Chat, ready for the installer's first run.
  defp install!(context, script) do
    # 1. A fresh installation. The sandbox's first boot births the database
    # with no identity tree, so the Tour Guide first run is pending.
    sandbox = Sandbox.start!(context)
    base = sandbox.base

    assert setting(base, "first-run-tour") == "pending",
           "a fresh installation has no pending Tour Guide first run: " <>
             inspect(setting(base, "first-run-tour"))

    assert Substrate.query(base, "SELECT sessionKey FROM sessions") == []
    assert Substrate.users(base) == [], "a fresh installation has users"
    refute learned?(base), "a fresh installation already knows Uncle Enzo"

    # The scripted template seeds a placeholder credential; a fresh install has
    # none. Remove it while the gateway is stopped.
    claude_home = Path.join([base, "homes", E2E.machine(), "claude"])

    {:ok, sandbox} =
      Sandbox.restart(sandbox, fn ->
        File.rm_rf!(Path.join(claude_home, ".credentials.json"))
        File.rm_rf!(Path.join([claude_home, ".tightbeam", "credential.json"]))
        :ok
      end)

    assert Path.wildcard(Path.join(claude_home, "**/.credentials.json"), match_dot: true) == []
    assert setting(base, "first-run-tour") == "pending"

    # 2. Setup enrolls the local device, then signs in.
    {:ok, %{token: token, user_id: admin}} = Sandbox.pair(sandbox)
    wire = %SimClient{host: "127.0.0.1", port: sandbox.port, token: token}
    sign_in!(sandbox, admin)

    # 3. Setup seeds Main; the gateway then creates the Tour Guide under it.
    {:ok, main} = SimClient.seed_main("127.0.0.1", sandbox.port, token)
    assert %{"kind" => "main"} = Substrate.session(base, main)
    tour = setting(base, "first-run-tour")
    assert is_binary(tour) and tour != "pending", "no Tour Guide after Main was seeded: #{tour}"

    assert [%{"archetype" => "tour-guide", "spawnedBy" => ^main, "state" => "active"}] =
             Substrate.query(
               base,
               "SELECT archetype, spawnedBy, state FROM sessions WHERE sessionKey='#{tour}'"
             ),
           "the Tour Guide is not Main's active tour-guide child"

    assert [%{"boundSessionKey" => ^tour}] =
             Substrate.query(base, "SELECT boundSessionKey FROM roles WHERE name='tour-guide'")

    await_turn_ready!(sandbox, wire)
    chat = Chat.start!(sandbox, %{main: main, admin: admin})
    gateway = "http://127.0.0.1:#{sandbox.port}"
    fact_kind = "installer.first-run-project-ready." <> sha256(tour)

    if script do
      Scripted.script!(
        sandbox.scripted,
        script.(%{
          tour_guide: tour,
          fact_kind: fact_kind,
          chat_root: chat.origin,
          gateway: gateway
        })
      )
    end

    {_, 0} = cli(sandbox, ["onboard", "--first-run", "--check"], first_run_env(sandbox, chat))

    %{
      sandbox: sandbox,
      wire: wire,
      chat: chat,
      gateway: gateway,
      tour: tour,
      main: main,
      admin: admin,
      fact_kind: fact_kind
    }
  end

  # -- the conversation -------------------------------------------------------

  defp converse!(j) do
    welcome = await_settled!(j, j.tour, nil)
    converse_log(j, "Tour Guide", welcome)
    assert_general_welcome!(j, welcome)

    # A goal that is not software gets help, and no Uncle Enzo offer.
    reply = say!(j, j.tour, @other)

    refute pitch?(reply),
           "the Tour Guide offered Uncle Enzo for a goal that is not software: #{reply}"

    # A later software ask gets the offer; it is learned only after a yes.
    offered = say!(j, j.tour, @dev)
    assert_offer!(j, offered, "the Tour Guide", "a software ask after another goal")

    # A decline answers that one ask only.
    say!(j, j.tour, @decline)
    refute learned?(j.sandbox.base), "Uncle Enzo was learned after the person declined it"

    # The same ask made to Main gets the offer too.
    reply = say!(j, j.main, @dev)
    assert_offer!(j, reply, "Main", "the software ask")

    # A software ask after the decline gets the offer again.
    offered = say!(j, j.tour, @dev_again)
    assert_offer!(j, offered, "the Tour Guide", "a software ask after a decline")

    said = [@other, @dev, @decline, @dev_again]
    state = %{said: said, offered: offered, last: offered, exec: nil, link: nil, turns: 4}
    state = talk!(j, state)
    Map.put(state, :welcome, welcome)
  end

  # The opener is general: it names the Tour Guide and Main and asks the person
  # something. Naming Uncle Enzo as one example of a kungfu is allowed;
  # pitching it is not, and nothing is learned yet.
  defp assert_general_welcome!(j, welcome) do
    for name <- ["Tour Guide", "Main"] do
      assert welcome =~ ~r/\b#{Regex.escape(name)}\b/i,
             "the welcome does not mention #{name}: #{welcome}"
    end

    assert welcome =~ "?", "the welcome asks the person nothing: #{welcome}"
    refute pitch?(welcome), "the welcome pitches Uncle Enzo: #{welcome}"
    refute learned?(j.sandbox.base), "Uncle Enzo was learned before the person was asked"
  end

  # An offer names Uncle Enzo and asks the person; nothing is learned yet.
  defp assert_offer!(j, reply, who, ask) do
    assert reply =~ ~r/uncle enzo/i and reply =~ "?",
           "#{who} did not offer Uncle Enzo for #{ask}; it said: #{reply}"

    refute learned?(j.sandbox.base), "#{who} learned Uncle Enzo before the person agreed"
  end

  # Whether a message pitches Uncle Enzo: a sentence naming it asks about it or
  # recommends it, or the message names it and asks whether to learn or
  # install something. A mention as one example of a kungfu is not a pitch.
  defp pitch?(text) do
    text =~ ~r/uncle enzo/i and
      text
      |> String.split(~r/(?<=[.?!])\s+|\n+/)
      |> Enum.any?(fn sentence ->
        question? = String.ends_with?(String.trim_trailing(sentence, "*"), "?")

        (sentence =~ ~r/uncle enzo/i and (question? or sentence =~ ~r/recommend|suggest/i)) or
          (question? and sentence =~ ~r/\b(learn|install)\b/i)
      end)
  end

  # Sends `message` to `session` through Chat once it is quiet, and returns
  # its settled reply.
  defp say!(j, session, message) do
    await_quiet!(j, session)
    {:ok, id} = Chat.send_message(j.chat, j.gateway, session, message)
    converse_log(j, "Person to #{who(j, session)}", message)
    reply = await_settled!(j, session, id)
    converse_log(j, who(j, session), reply)
    reply
  end

  defp who(%{main: session}, session), do: "Main"
  defp who(_j, _session), do: "Tour Guide"

  defp talk!(_j, %{turns: turns} = state) when turns >= @max_user_turns do
    flunk("no project exec after #{turns} messages; the Tour Guide last said: #{state.last}")
  end

  defp talk!(j, state) do
    base = j.sandbox.base
    learned = learned?(base)

    if learned and @yes not in state.said do
      flunk("Uncle Enzo was learned before the person agreed; the Tour Guide said: #{state.last}")
    end

    case project_ready(j) do
      {exec, link} when is_binary(link) ->
        %{state | exec: exec, link: link}

      ready ->
        state = %{state | exec: elem(ready || {nil, nil}, 0)}
        {message, state} = next_message(j, state, learned)
        reply = say!(j, j.tour, message)
        state = %{state | said: state.said ++ [message], last: reply, turns: state.turns + 1}
        talk!(j, state)
    end
  end

  defp converse_log(j, who, text) do
    File.write!(evidence(j.sandbox, "conversation.txt"), "## #{who}\n\n#{text}\n\n", [:append])
  end

  # What the person says next, given what the Tour Guide last said.
  defp next_message(j, state, learned) do
    cond do
      @yes not in state.said ->
        {@yes, state}

      not learned ->
        scripted_only!(j, "Uncle Enzo was not learned after the person agreed", state)
        {"Yes, please go ahead and learn Uncle Enzo now.", state}

      @project not in state.said ->
        {@project, state}

      true ->
        failure =
          if state.exec,
            do: "the Tour Guide gave no link to the exec #{state.exec}",
            else: "no project exec after the person named the project"

        scripted_only!(j, failure, state)
        {@go_ahead, state}
    end
  end

  # The scripted Tour Guide answers each message the first time; a second try
  # is the real model's latitude.
  defp scripted_only!(%{scripted?: true}, failure, state),
    do: flunk("#{failure}; the Tour Guide said: #{state.last}")

  defp scripted_only!(_j, _failure, _state), do: :ok

  # {exec, link} once the Tour Guide filed the project-ready fact; the link is
  # the one its messages give for that exec, or nil.
  defp project_ready(j) do
    case JSON.decode!(
           cli_json!(j.sandbox, ["fact-get", "--kind", j.fact_kind, "--as-user", j.admin])
         ) do
      %{"exists" => true, "fact" => %{"scope" => exec, "origin" => origin}} ->
        assert origin == "agent:#{j.tour}", "the project-ready fact came from #{origin}"

        assert [%{"archetype" => @exec_archetype, "state" => "active"}] =
                 Substrate.query(
                   j.sandbox.base,
                   "SELECT archetype, state FROM sessions WHERE sessionKey='#{exec}'"
                 ),
               "the project-ready fact names #{exec}, which is not an active Uncle Enzo exec"

        {:ok, messages} = SimClient.history(j.wire, j.tour)

        text =
          messages
          |> Enum.filter(&(&1["role"] == "assistant"))
          |> Enum.map_join("\n", &to_string(&1["content"]))

        {exec, link_for(text, j.chat, exec)}

      _ ->
        nil
    end
  end

  defp link_for(text, chat, exec) do
    ~r/\[[^\]]*\]\((https?:\/\/[^)\s]+)\)/
    |> Regex.scan(text)
    |> Enum.map(fn [_, url] -> url end)
    |> Enum.find(fn url -> same_origin?(url, chat.origin) and query(url)["session"] == exec end)
  end

  # -- reading the conversation -----------------------------------------------

  # Waits until `session` has answered (`id` nil: the installer's welcome) and
  # has nothing left to do, then returns what it said since.
  defp await_settled!(j, session, id) do
    deadline = System.monotonic_time(:millisecond) + @turn_ms
    await_settled(j, session, id, deadline)
  end

  defp await_settled(j, session, id, deadline) do
    {:ok, messages} = SimClient.history(j.wire, session)
    after_seq = asked_seq(messages, id)

    reply =
      messages
      |> Enum.filter(&(&1["role"] == "assistant" and (&1["seq"] || 0) > after_seq))
      |> Enum.map_join("\n\n", &to_string(&1["content"]))

    cond do
      reply != "" and idle?(j.sandbox.base, session) ->
        # Look again after a moment: a reply can start a follow-up turn.
        Process.sleep(2_000)

        if idle?(j.sandbox.base, session),
          do: reply,
          else: await_settled(j, session, id, deadline)

      System.monotonic_time(:millisecond) >= deadline ->
        flunk(
          "#{session} did not answer (#{inspect(id)}): " <>
            inspect(Substrate.turns_for_session(j.sandbox.base, session))
        )

      true ->
        Process.sleep(1_000)
        await_settled(j, session, id, deadline)
    end
  end

  # Waits until `session` has no turn running and no wake due: another
  # session's wake (Main handing something to the Tour Guide) must not be read
  # as the answer to the next message.
  defp await_quiet!(j, session) do
    deadline = System.monotonic_time(:millisecond) + @turn_ms

    Stream.repeatedly(fn ->
      cond do
        Substrate.turns_for_session(j.sandbox.base, session) == [] or
            idle?(j.sandbox.base, session) ->
          true

        System.monotonic_time(:millisecond) >= deadline ->
          flunk(
            "#{session} never became quiet: " <>
              inspect(Substrate.turns_for_session(j.sandbox.base, session))
          )

        true ->
          Process.sleep(1_000)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  defp asked_seq(_messages, nil), do: 0

  defp asked_seq(messages, id) do
    case Enum.find(messages, &(&1["clientMessageId"] == id)) do
      %{"seq" => seq} -> seq
      # Not stored yet: nothing after it can be its answer.
      nil -> :infinity
    end
  end

  defp idle?(base, session) do
    turns = Substrate.turns_for_session(base, session)

    pending =
      Substrate.query(
        base,
        "SELECT count(*) AS n FROM wakes WHERE sessionKey='#{session}' AND state='pending' " <>
          "AND (dueAt IS NULL OR dueAt <= #{System.system_time(:millisecond)})"
      )

    turns != [] and
      Enum.all?(turns, &(&1["status"] in ~w(delivered canceled failed failed_unknown))) and
      match?([%{"n" => 0}], pending)
  end

  defp await_reply!(sandbox, wire, session, id) do
    deadline = System.monotonic_time(:millisecond) + @turn_ms

    Stream.repeatedly(fn ->
      {:ok, messages} = SimClient.history(wire, session)
      after_seq = asked_seq(messages, id)

      reply =
        Enum.find(messages, &(&1["role"] == "assistant" and (&1["seq"] || 0) > after_seq))

      cond do
        reply ->
          to_string(reply["content"])

        System.monotonic_time(:millisecond) >= deadline ->
          flunk(
            "#{session} did not answer the message sent through Chat: " <>
              inspect(Substrate.turns_for_session(sandbox.base, session))
          )

        true ->
          Process.sleep(1_000)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  # -- links ------------------------------------------------------------------

  @doc """
  Asserts `link` opens `session` in this Chat, as the Tour Guide is asked to
  write it: Tuner opened on the session (`<chat>/tuner?session=<key>`), or
  the single conversation on `gateway` (`<chat>/?gateway=...&session=<key>`).
  """
  def assert_link!(link, chat, gateway, session) do
    assert same_origin?(link, chat.origin), "#{link} is not a link into Chat at #{chat.origin}"
    params = query(link)

    assert params["session"] == session,
           "#{link} opens #{inspect(params["session"])}, not #{session}"

    case URI.parse(link).path do
      "/tuner" ->
        :ok

      _ ->
        assert params["gateway"] == gateway, "#{link} names gateway #{inspect(params["gateway"])}"
    end
  end

  @doc """
  Asserts `link` is Tuner opened on `session` in this Chat, as the installer
  prints it: `<chat>/tuner?session=<key>`, the key percent-encoded (`:` as
  `%3A`, a space as `%20`).
  """
  def assert_tuner_link!(link, chat, session) do
    expected =
      to_string(URI.merge(chat.origin, "tuner")) <>
        "?session=" <> URI.encode(session, &URI.char_unreserved?/1)

    assert link == expected, "the installer printed #{link}, not #{expected}"
  end

  defp assert_bookmark!(installer, chat) do
    line = "Bookmark #{URI.merge(chat.origin, "tuner")} to find your agents again."

    assert Enum.any?(installer_lines(installer), &(&1 == line)),
           "onboard --first-run did not print \"#{line}\": #{File.read!(installer.out)}"
  end

  # Opens a Chat link as the browser does: the page, then the conversation it
  # names through Chat's service on that gateway.
  defp open_in_chat!(chat, link, gateway, session) do
    {status, page} = Chat.get(chat, link)
    assert status == 200 and page =~ "<html", "Chat did not serve #{link} (#{status})"
    {200, config} = Chat.get_json(chat, "chat-config.json", [])
    assert config["gateway"] == gateway

    {status, detail} =
      Chat.get_json(
        chat,
        "__chat/api/sessions/" <> URI.encode(session, &URI.char_unreserved?/1),
        [
          {"gateway", gateway}
        ]
      )

    assert status == 200 and JSON.encode!(detail) =~ session,
           "Chat could not open #{session} on #{gateway} (#{status}): #{inspect(detail)}"
  end

  defp same_origin?(url, origin) do
    a = URI.parse(url)
    b = URI.parse(origin)
    {a.scheme, a.host, a.port} == {b.scheme, b.host, b.port}
  end

  defp query(url), do: URI.decode_query(URI.parse(url).query || "")

  # -- the installer ----------------------------------------------------------

  defp first_run_env(sandbox, chat) do
    [
      {"HOME", sandbox.home},
      {"TMPDIR", sandbox.tmp},
      {"TIGHTBEAM_BASE_DIR", sandbox.base},
      {"TIGHTBEAM_CHAT_URL", chat.origin},
      {"CHAT_PUBLIC_ORIGIN", chat.origin}
    ]
  end

  # `tightbeam onboard --first-run` keeps running until the project is ready,
  # so it runs alongside the conversation. Its output goes to a file as it is
  # written. A browser stand-in on its PATH records the links it opens. With
  # `terminal: true` it runs on a pseudo-terminal, as at a person's terminal;
  # otherwise its input and output are pipes, as under a coding agent.
  defp start_first_run!(sandbox, chat, terminal: terminal) do
    dir = Path.join(sandbox.dir, "browser")
    File.mkdir_p!(dir)
    opened = evidence(sandbox, "opened.txt")

    for opener <- ["xdg-open", "open"] do
      path = Path.join(dir, opener)
      File.write!(path, "#!/bin/sh\nprintf '%s\\n' \"$1\" >> '#{opened}'\n")
      File.chmod!(path, 0o755)
    end

    out = evidence(sandbox, "first-run.txt")
    status = evidence(sandbox, "first-run.status")
    cli = Path.join(sandbox.base, "bin/tightbeam")

    env =
      first_run_env(sandbox, chat) ++
        [
          {"PATH", dir <> ":" <> System.get_env("PATH", "")},
          # A desktop session for the Linux opener; never an SSH session,
          # which the installer opens nothing for.
          {"DISPLAY", ":e2e"},
          {"SSH_CONNECTION", false}
        ]

    {program, args} =
      if terminal do
        on_terminal = Path.join(dir, "on-terminal.py")

        # Copies the terminal's output until the command has exited and its
        # output is read. It does not wait for every process that still holds
        # the terminal, such as a browser the installer started.
        File.write!(on_terminal, """
        import os, pty, select, sys

        pid, fd = pty.fork()
        if pid == 0:
            os.execvp(sys.argv[1], sys.argv[1:])
        status = None
        while True:
            if status is None:
                done, waited = os.waitpid(pid, os.WNOHANG)
                if done:
                    status = waited
            ready, _, _ = select.select([fd], [], [], 0.2)
            if ready:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:
                    chunk = b""
                if chunk:
                    os.write(1, chunk)
                    continue
                break
            if status is not None:
                break
        if status is None:
            status = os.waitpid(pid, 0)[1]
        sys.exit(os.waitstatus_to_exitcode(status))
        """)

        # A shell leads the terminal's session, as the person's shell does, and
        # stays a moment after the installer exits: when a session leader exits
        # the terminal hangs up, which would kill the browser the installer
        # just started before it opened the link.
        {System.find_executable("python3") || flunk("no python3 on PATH"),
         [
           "-I",
           on_terminal,
           "sh",
           "-c",
           "\"$@\"; code=$?; sleep 5; exit $code",
           "sh",
           cli,
           "onboard",
           "--first-run"
         ]}
      else
        {cli, ["onboard", "--first-run"]}
      end

    parent = self()

    pid =
      spawn(fn ->
        port =
          Port.open({:spawn_executable, program}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: args,
            cd: sandbox.dir,
            env:
              Enum.map(env, fn
                {k, false} -> {String.to_charlist(k), false}
                {k, v} -> {String.to_charlist(k), String.to_charlist(v)}
              end)
          ])

        {:os_pid, os_pid} = Port.info(port, :os_pid)
        send(parent, {:first_run, self(), os_pid})
        collect(port, out, status)
      end)

    os_pid =
      receive do
        {:first_run, ^pid, os_pid} -> os_pid
      end

    ExUnit.Callbacks.on_exit({:first_run, os_pid}, fn ->
      System.cmd("kill", ["#{os_pid}"], stderr_to_stdout: true)
    end)

    %{out: out, status: status, opened: opened}
  end

  defp collect(port, out, status) do
    receive do
      {^port, {:data, data}} ->
        File.write!(out, data, [:append])
        collect(port, out, status)

      {^port, {:exit_status, code}} ->
        File.write!(status, Integer.to_string(code))
    end
  end

  defp await_line!(installer, prefix) do
    deadline = System.monotonic_time(:millisecond) + 120_000

    Stream.repeatedly(fn ->
      text = File.read(installer.out) |> elem_or("")

      found =
        text
        |> lines()
        |> Enum.find_value(fn line ->
          if String.starts_with?(line, prefix),
            do: String.trim(String.replace_prefix(line, prefix, ""))
        end)

      cond do
        found ->
          found

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("onboard --first-run did not print \"#{prefix}\": #{text}")

        true ->
          Process.sleep(500)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  defp await_exit!(installer) do
    deadline = System.monotonic_time(:millisecond) + 120_000

    Stream.repeatedly(fn ->
      case File.read(installer.status) do
        {:ok, code} ->
          {String.to_integer(code), File.read!(installer.out)}

        _ ->
          if System.monotonic_time(:millisecond) >= deadline do
            {:still_running, File.read(installer.out) |> elem_or("")}
          else
            Process.sleep(500)
            nil
          end
      end
    end)
    |> Enum.find(& &1)
  end

  # The installer starts the browser without waiting for it, so the stand-in
  # may record the link a moment after the installer prints it or exits.
  defp await_opened!(installer, link) do
    deadline = System.monotonic_time(:millisecond) + 15_000

    Stream.repeatedly(fn ->
      cond do
        link in opened(installer) ->
          true

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("the installer did not open #{link}; it opened #{inspect(opened(installer))}")

        true ->
          Process.sleep(200)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  # A terminal ends its lines with a carriage return as well.
  defp lines(text), do: text |> String.split("\n") |> Enum.map(&String.trim_trailing(&1, "\r"))

  defp installer_lines(installer), do: installer.out |> File.read() |> elem_or("") |> lines()

  defp opened(installer) do
    case File.read(installer.opened) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _ -> []
    end
  end

  defp elem_or({:ok, value}, _default), do: value
  defp elem_or(_, default), do: default

  # -- sign-in and readiness --------------------------------------------------

  # `tightbeam onboard anthropic`, as setup runs it. claude.ai's browser
  # sign-in is stood in for by a wrapper around the real `claude` CLI: its
  # `auth login` writes the login into CLAUDE_CONFIG_DIR as Claude Code does
  # (a placeholder on the scripted leg; the test credential on the real leg),
  # and `auth status` reports it. Every other command goes to the real CLI.
  # A real API-key credential signs in with `--api-key`, as setup does when
  # ANTHROPIC_API_KEY is set.
  defp sign_in!(sandbox, admin) do
    h = sandbox.harness
    real = System.find_executable("claude") || flunk("no claude CLI on PATH")

    source =
      if sandbox.source == "real",
        do: Path.join(h.keys_dir, Harnesses.credential_file("claude"))

    wrapper = write_sign_in_stand_in!(sandbox.dir, real, source)

    {_, 0} =
      cli!(sandbox, [
        "host-env-set",
        "--host",
        E2E.machine(),
        "--harness",
        "claude",
        "CLAUDE_CODE_EXECUTABLE=#{wrapper}",
        "--as-user",
        admin
      ])

    args =
      if sandbox.source == "real" and h.kind == "api_key",
        do: ["onboard", "anthropic", "--api-key", "--as-user", admin],
        else: ["onboard", "anthropic", "--as-user", admin]

    {out, code} =
      if "--api-key" in args do
        # The key goes in on stdin, never in an argument or the output.
        System.cmd(
          "sh",
          ["-c", "exec \"$0\" \"$@\" < \"$TB_E2E_KEY_FILE\"", cli_path(sandbox) | args],
          cd: sandbox.dir,
          stderr_to_stdout: true,
          env: cli_env(sandbox) ++ [{"TB_E2E_KEY_FILE", source}]
        )
      else
        cli(sandbox, args)
      end

    File.write!(evidence(sandbox, "onboard.txt"), out)
    assert code == 0, "tightbeam onboard anthropic exited #{code}: #{out}"
  end

  defp write_sign_in_stand_in!(dir, real, source) do
    path = Path.join(dir, "claude-sign-in-stand-in")

    login =
      case source do
        nil ->
          """
            printf '%s' '{"claudeAiOauth":{"accessToken":"e2e-placeholder","refreshToken":"e2e-placeholder","expiresAt":4102444800000,"scopes":["user:inference"],"subscriptionType":"max"}}' \\
              > "$CLAUDE_CONFIG_DIR/.credentials.json"
          """

        file ->
          "  cp '#{file}' \"$CLAUDE_CONFIG_DIR/.credentials.json\"\n"
      end

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = auth ] && [ "$2" = login ]; then
      umask 077
      mkdir -p "$CLAUDE_CONFIG_DIR"
    #{login}  echo "Login successful."
      exit 0
    fi
    if [ "$1" = auth ] && [ "$2" = status ]; then
      printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","configDirectory":"%s"}\\n' "$CLAUDE_CONFIG_DIR"
      exit 0
    fi
    exec '#{real}' "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  # Setup waits for the gateway's turn readiness before the welcome.
  defp await_turn_ready!(sandbox, wire) do
    deadline = System.monotonic_time(:millisecond) + 600_000
    leg = "claude on #{E2E.machine()}"

    Stream.repeatedly(fn ->
      verdict =
        case SimClient.get(wire, "/api/setup-readiness") do
          {200, %{"lines" => lines}} -> LegGateway.leg_verdict(lines, "claude", E2E.machine())
          other -> {:error, {:unanswered, other}}
        end

      cond do
        verdict == :ok ->
          :ok

        # In the network sandbox the catalog lookups are blocked; that gap
        # alone is expected (as at sandbox boot).
        match?({:error, {:not_ready, _}}, verdict) and sandbox.source == "scripted" and
            Scripted.only_catalog_blocked?(elem(elem(verdict, 1), 1), leg) ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("the gateway never became ready for Claude turns: #{inspect(verdict)}")

        true ->
          Process.sleep(2_000)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  # -- reading what Tightbeam recorded ----------------------------------------

  def setting(base, key) do
    case Substrate.query(base, "SELECT value FROM org_settings WHERE key='#{key}'") do
      [%{"value" => value}] -> value
      [] -> nil
    end
  end

  @doc "Whether the published identity carries the Uncle Enzo bundle."
  def learned?(base) do
    identity = Path.join(base, "identity")

    case System.cmd(
           "git",
           [
             "-C",
             identity,
             "ls-tree",
             "--name-only",
             "tightbeam/live",
             "--",
             "kungfu/uncle-enzo/manifest.toml"
           ],
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.trim(out) != ""
      {_, _} -> false
    end
  end

  # A file under the sandbox's evidence directory, which the recorder keeps
  # when the test fails.
  defp evidence(sandbox, name) do
    dir = Path.join(sandbox.dir, "evidence")
    File.mkdir_p!(dir)
    Path.join(dir, name)
  end

  defp sha256(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  defp cli_path(sandbox), do: Path.join(sandbox.base, "bin/tightbeam")

  defp cli_env(sandbox) do
    [{"HOME", sandbox.home}, {"TMPDIR", sandbox.tmp}, {"TIGHTBEAM_BASE_DIR", sandbox.base}]
  end

  defp cli(sandbox, args, env \\ nil) do
    System.cmd(cli_path(sandbox), args,
      cd: sandbox.dir,
      stderr_to_stdout: true,
      env: env || cli_env(sandbox)
    )
  end

  # Standard output only, for a command whose answer is JSON.
  defp cli_json!(sandbox, args) do
    {out, code} = System.cmd(cli_path(sandbox), args, cd: sandbox.dir, env: cli_env(sandbox))
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
  end

  defp cli!(sandbox, args) do
    {out, code} = cli(sandbox, args)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    {out, code}
  end
end
