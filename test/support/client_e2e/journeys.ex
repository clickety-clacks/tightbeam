defmodule Tightbeam.ClientE2E.Journeys do
  @moduledoc """
  The journeys — J0 through J6 of client-e2e-v1, each implementing its
  SMOKE.md steps BY NUMBER and inheriting the runbook's PASS conditions.
  SMOKE.md is normative; where this module and the runbook disagree, the
  runbook wins and this module is the bug.

  ## The two-column oracle contract

  `oracles/0` is the declarative half: for every SMOKE step this driver walks,
  one row naming the CLIENT assertion (what arrives on the Firehose change
  stream / comes back from a route — the sim client's analog of the
  accessibility tree) and the
  SUBSTRATE assertion (the `state.db` row SMOKE.md names). Both columns must
  hold for the step to pass; "may" is not part of this contract.

  Where one side genuinely has no observable counterpart, the column says so
  as `{:none, reason}` — silence is illegal, and `Tightbeam.ClientE2ETest`
  fails the build if a column is simply missing. The executable half lives in
  `run/2`; the two are cross-checked by the same test, so an oracle that is
  described but not asserted (or asserted but not described) cannot ship.

  ## What "the client" means here

  The sim client is protocol-faithful, not pixel-faithful: it proves the
  gateway emits everything a client needs to render each journey, in the right
  order, with the right correlation. Two of the spec's surfaces are outside
  what any wire-level driver can witness and are named as such in the oracle
  table — the rendered working INDICATOR (the driver asserts the
  `turn.started` / `turn.ended` notices it is rendered from) and the model
  FOOTER (the driver asserts the payload satisfies the client's decode
  contract; the rendered assertion is the app's own regression test,
  `ClawlineTests/SessionStatusDecodeResilienceTests.swift`).
  """

  alias Tightbeam.ClientE2E.{LegGateway, Scorecard, SimClient, Substrate}

  @typedoc """
  Journey context. `client` is the live sim client, `main_key` the admin's
  Main stream, `leg` the {harness, model} pass this run is walking.
  """
  @type ctx :: %{
          required(:base_dir) => String.t(),
          required(:host) => String.t(),
          required(:port) => :inet.port_number(),
          required(:client) => SimClient.t(),
          required(:main_key) => String.t() | nil,
          required(:gateway) => Tightbeam.ClientE2E.LegGateway.t() | nil,
          required(:leg) => map(),
          required(:turn_wait_ms) => pos_integer(),
          required(:settle_ms) => pos_integer(),
          optional(atom()) => term()
        }

  @ids ~w(J0 J1 J2 J3 J4 J5 J6 J7 J8)
  @terminal_turn_statuses ~w(delivered canceled failed failed_unknown)

  @no_gateway "this journey restarts the gateway, so it needs the runner's leg " <>
                "gateway handle (`:gateway` in the journey context); the in-process " <>
                "test harness has none"

  # The oracle table. `client` and `substrate` are the two normative columns;
  # `{:none, reason}` is the only legal way for a column to be empty.
  @oracles [
    %{
      journey: "J0",
      step: "1",
      label: "boot",
      action: "GET /version against the freshly booted gateway",
      client: "protocolVersion == 1 in the response body",
      substrate: "state.db exists and carries the sessions schema"
    },
    %{
      journey: "J0",
      step: "2",
      label: "pair",
      action:
        "POST /api/setup/device with a claimed name, POST /api/setup/main-session, then open the Firehose change stream and read GET /api/streams",
      client:
        "the device is enrolled with a token; the change stream answers auth_result success and subscription_ready (the app leaves its connecting state); GET /api/streams carries the built-in Main",
      substrate: "one devices row `allowlisted`; one users row with isAdmin=1"
    },
    %{
      journey: "J1",
      step: "3",
      label: "converse",
      action: ~s(post "hello, who are you?" in Main),
      client:
        "message.created echo carrying our clientMessageId; turn.started for the session; message.created assistant reply to that clientMessageId; the session's turn notices END with turn.ended after the reply and no further turn.started through the settle window. The indicator (turn lifecycle) is the INVARIANT; a label is not asserted here — a plain turn legitimately has none (SMOKE step 3, measured 0e40b93). Step 4 asserts a tool call where one backs it.",
      substrate: "turn row for that clientMessageId reaches `delivered`"
    },
    %{
      journey: "J1",
      step: "4",
      label: "tool use",
      action: "post a prompt that provokes a tool call (uname)",
      client:
        "a tool_call.started notice for the session during the turn (tool-title vocabulary is [divergent] per harness); assistant bubble reports the command's real output; indicator clears",
      substrate: "turn row `delivered`"
    },
    %{
      journey: "J1",
      step: "4b",
      label: "image and file",
      action:
        "upload a PNG and a text file, post them together in Main, then download both from history",
      client:
        "the echo names both files; the assistant reports the text file's one-time contents; GET history marks both files delivered; GET /download returns each file's exact bytes and type",
      substrate:
        "the message row holds both attachment references; each file's latest delivery result is `delivered`; turn row `delivered`"
    },
    %{
      journey: "J1",
      step: "4c",
      label: "tool activity",
      action:
        "read step 4's tool turn events from GET /api/sessions/:key/turn-events?turnSeq=, each event's detail route, and the tool_call.event_recorded notices on the change stream",
      client:
        "on the codex and claude legs every tool event carries a v1 `activity` block with exactly the v1 keys, mapped for the pinned adapter (codex-acp@2.18.0 or claude-agent-acp@0.120.1); phase matches the event kind; omitted names exactly the covered fields the adapter did not send; an ended block reports `completed`; on codex an execute call's ended block reports exit code 0 under `termination`, on claude `termination` is null and not covered; observedAt is the tool call's own startedAt/endedAt. On any other harness no tool event carries `activity` on the collection, detail or notice; a leg with no tool event there records this step as manual (not applicable). On every leg the notice matches the stored event, detail equals the collection item, and assistant segments carry no `activity`; each tool call has exactly one tool.ended, alone (terminal on first sight) or after exactly one tool.started (a started call that ended), and each tool event's notice arrives exactly once during step 4's turn",
      substrate:
        "the events' sessionKey, turnSeq and toolCallId are the gateway's own: Main, step 4's turn seq and the tool call's id; the collection's commit order puts a call's start before its end"
    },
    %{
      journey: "J2",
      step: "5",
      label: "create stream",
      action: "POST /api/streams, then post in the new stream",
      client:
        "session.spawned for the new stream arrives on the EXISTING change stream (no reconnect); posting in it completes a turn",
      substrate: "sessions row exists with origin = the creating user"
    },
    %{
      journey: "J2",
      step: "5b",
      label: "two people",
      action:
        "a second person's device asks to pair and the admin approves it; that person creates a chat; the admin and then the second person each post in it",
      client:
        "the device is refused with pair_pending until it is approved, then enrolls as a different user who is not an admin; both people receive both posts and both replies live, and both read the same four messages in history, with the same text and ids; each post carries the name its sender's Chat sent, which Chat shows once two people have posted; the two replies differ",
      substrate:
        "the second device row is `allowlisted` for its own user; both message rows carry the poster in `sender`, their display name in `submitter`, and the text posted; the reply rows hold the text both people received; both turn rows `delivered`"
    },
    %{
      journey: "J2",
      step: "6",
      label: "rename stream",
      action: "PATCH /api/streams/:key with a new displayName",
      client: "session.updated carries the new displayName live",
      substrate: "sessions.displayName is the new name"
    },
    %{
      journey: "J2",
      step: "7",
      label: "retire stream",
      action: "DELETE /api/streams/:key",
      client: "session.retired for that sessionKey arrives live",
      substrate: "sessions.state = 'retired' AND the stream's messages REMAIN (soft retention)"
    },
    %{
      journey: "J3",
      step: "8",
      label: "cancel",
      action: "post a long task, then POST /api/session-control cancel_current_run mid-turn",
      client:
        "turn.ended with status=canceled for the turn; the indicator clears; NO assistant bubble for that turn through the settle window; a following post completes normally (lane drained)",
      substrate: "turn row `canceled`; the following turn row `delivered`"
    },
    %{
      journey: "J4",
      step: "9",
      label: "queueing",
      action: ~s(post "say ONE", "say TWO", "say THREE" back-to-back without waiting),
      client:
        "three identified message.created echoes arrive on the Firehose change stream, which is what Chat reads, in post order before any assistant reply; ONE has its own correlated assistant reply. A later post accepted while an earlier direct turn or carrier is pending has no own turn or post-specific reply and is delivered through ordered batch membership; later posts may use separate carriers when readiness changes, or a direct turn once no earlier path is pending. If ONE ended before TWO was accepted and TWO has no staged membership, report INCOMPLETE because this setup did not exercise the batch path",
      substrate:
        "one identified user history row per post in source order, each retaining deviceId and clientMessageId; ONE has a delivered direct turn; each post staged while earlier work is pending has exactly one included membership and a delivered batch-carrier turn, with no own turn; never more than one `running` turn for the session (sampled DURING the run). Back-to-back posts do not guarantee ONE reached running; queued is busy"
    },
    %{
      journey: "J5",
      step: "10",
      label: "concurrency",
      action: "slow prompt in Main, immediate post in Smoke B, then a second post in Main",
      client:
        "each expected stored assistant message, including a hook-trust warning, arrives exactly once with its own server ID, stream and store seq. The client receives each post's turn.ended, and each ordinary answer arrives within a second of the store stamping it; and one of them ARRIVES, by the driver's clock, strictly inside another of these turns by the substrate's; Main's ordinary answers arrive in post order. A missing reply, cross-talk, a non-delivered turn row and Main's own two turns out of order fail the row whatever the lanes did. Past those, when the substrate never ran the lanes together the delivery legs are not asked at all: FAIL if Smoke B was enqueued while Main was still running yet never ran beside it (the lanes are not parallel), otherwise INCOMPLETE, because there was no overlap to observe",
      substrate:
        "at peak, two `running` rows with DIFFERENT sessionKeys (sampled DURING the run); all turns `delivered`"
    },
    %{
      journey: "J6",
      step: "11",
      label: "/new",
      action: ~s(post "/new" as ordinary text),
      client: "J1's turn-completion oracle verbatim (bubble, indicator clears)",
      substrate: "turn row `delivered` — the substrate interprets no message content"
    },
    %{
      journey: "J6",
      step: "12",
      label: "/compact",
      action: ~s(post "/compact" as ordinary text),
      client: "J1's turn-completion oracle verbatim",
      substrate: "turn row `delivered`"
    },
    %{
      journey: "J6",
      step: "13a",
      label: "/model",
      action: ~s(post "/model" as ordinary text),
      client: "J1's turn-completion oracle verbatim",
      substrate: "turn row `delivered`"
    },
    %{
      journey: "J6",
      step: "13b",
      label: "model change",
      action: "POST /api/session-control set_model to a different catalog ref, then post again",
      client:
        "GET /api/session-status reports the new base ref; the payload satisfies the client's decode contract (every field the Swift SessionStatus decoder requires is present); the next turn completes",
      substrate: "sessions.model is the new ref; the following turn row `delivered`"
    },
    %{
      journey: "J6",
      step: "13c",
      label: "model footer",
      action: "render the changed model in the client's footer",
      client:
        {:none,
         "the sim client has no rendered footer; the rendered assertion is the app's own " <>
           "ClawlineTests/SessionStatusDecodeResilienceTests.swift plus the chat_footer_model_picker / " <>
           "chat_footer_label identifiers. The wire half of step 13 is row 13b. Note for a UI " <>
           "driver: the footer renders the catalog's DISPLAY NAME, not the ref that was posted, " <>
           "so asserting the ref verbatim fails against a correct client."},
      substrate:
        {:none, "a rendering assertion has no substrate row; 13b carries the substrate proof"}
    },
    %{
      journey: "J6",
      step: "13d",
      label: "harness switch by tune",
      action:
        "with a conversation and an open assignment in Main, run `tightbeam tune --session <main> --harness <other> --model <model>`, then post again",
      client:
        "the change is accepted; GET /api/session-status reports the other harness; GET history still returns every earlier message unchanged; GET /api/assignments/:id shows the assignment open with the same holder; the next post is answered, and the reply names the new harness",
      substrate:
        "sessions.harness is the new harness; the assignment row is still `open` with the same holderKey; the following turn row is `delivered` and ran on the new harness"
    },
    %{
      journey: "J6",
      step: "13e",
      label: "harness switch from Chat",
      action:
        "send the change Chat's model choice sends (POST /agent/dispatch verb tune, setting set_harness, as the person) back to the first harness, then post again",
      client:
        "the change is accepted; GET /api/session-status reports the other harness; GET history still returns every earlier message unchanged; GET /api/assignments/:id shows the assignment open with the same holder; the next post is answered, and the reply names the new harness",
      substrate:
        "sessions.harness is the new harness; the assignment row is still `open` with the same holderKey; the following turn row is `delivered` and ran on the new harness"
    },
    %{
      journey: "J7",
      step: "14a",
      label: "connection drop",
      action:
        "after an answered exchange, post a slow prompt; once its turn has started, lose the change stream's connection (a TCP reset, no WebSocket close) while the gateway keeps running; let the reply be produced while the client is away; reconnect the same client with the same device identity and token, without pairing again; then post again",
      client:
        "the client reconnects onto a healed connection (auth_result for the same user, subscription_ready, GET /api/streams carrying Main); GET history returns every message stored at the moment of the drop (the slow prompt included) and the reply produced while disconnected exactly once in every response; the next post is answered and its reply arrives live on the new change stream",
      substrate:
        "the SAME gateway process (same pid, still serving); the same number of devices rows; no message rows lost; the turn running at the drop reaches `delivered` with one stored reply stamped after the drop"
    },
    %{
      journey: "J7",
      step: "14",
      label: "restart resilience",
      action:
        "post a slow prompt, then SIGTERM the gateway's captured pid mid-turn, await process exit AND the health endpoint going unreachable, restart on the SAME port and base_dir, confirm a NEW pid, reconnect the same client",
      client:
        "the client reconnects onto a healed connection (auth_result, subscription_ready, GET /api/streams carrying Main) and GET history returns every message from before the restart; the interrupted turn is never left as a silent spinning indicator; a fresh post afterwards completes",
      substrate:
        "a NEW gateway pid; no delivered message rows lost across the restart; the interrupted turn row reaches a TERMINAL status (delivered | failed | failed_unknown); the harness pointer is recorded"
    },
    %{
      journey: "J7",
      step: "15",
      label: "restart queue survival",
      action:
        "queue a second post behind a running one, restart before the first completes, re-send NOTHING",
      client:
        "after reconnecting, GET history returns the second post's same identified history row once; no re-send is needed, and the staged post has no own turn or post-specific reply while its ready-time carrier is delivered after restart",
      substrate:
        "the second post's identified user history row and exactly one included batch membership survive; the linked carrier turn is created and delivered after the restarted gateway is up, and the first turn reaches a terminal status"
    },
    %{
      journey: "J8",
      step: "16",
      label: "wakes",
      action:
        ~s(wake Main with "reply with exactly: WAKE OK" through /agent/dispatch as the admin),
      client:
        "the wake's prompt lands in Main as a SENDER-TAGGED user message (provenance from the `sender` field, not text parsing); the assistant answers it",
      substrate: "the delivered message's turn row carries a wakeId and reaches `delivered`"
    },
    %{
      journey: "J8",
      step: "16b",
      label: "scheduled wake",
      action: "schedule the same wake with a delay",
      client: "the delayed prompt's reply arrives after the delay",
      substrate: "the wake row is `pending` and visible BEFORE it fires, then fires"
    }
  ]

  @doc "Journey ids in run order."
  @spec ids() :: [String.t()]
  def ids, do: @ids

  @doc "The declarative two-column oracle table (see the moduledoc)."
  @spec oracles() :: [map()]
  def oracles, do: @oracles

  @doc "The SMOKE steps this driver automates, in scorecard order."
  @spec automated_steps() :: [String.t()]
  def automated_steps, do: Enum.map(@oracles, & &1.step)

  # Each journey's replies from the scripted model server, keyed on text in the
  # latest user message the journey sends (format in e2e/fake_model/fake_model.py).
  # Anything unmatched is answered "OK". Real legs ignore these.
  @fake_model_rules %{
    "J1" => [
      %{
        "id" => "J1 uname",
        "when" => %{"text" => "uname -s"},
        "reply" => %{"shell" => "uname -s"},
        "then" => %{"text" => "", "echo" => true}
      },
      %{
        "id" => "J1 files",
        "when" => %{"text" => "Read the attached file e2e-note.txt"},
        "reply" => %{"shell" => "cat .tightbeam/attachments/*/*e2e-note.txt"},
        "then" => %{"text" => "", "echo" => true}
      }
    ],
    # Each rule needs the poster's name, as the agent's prompt carries it.
    "J2" => [
      %{
        "id" => "J2 Alex",
        "when" => %{"text" => "[from Alex]\n\nReply with exactly: HELLO ALEX"},
        "reply" => %{"text" => "HELLO ALEX"}
      },
      %{
        "id" => "J2 Robin",
        "when" => %{"text" => "[from Robin]\n\nReply with exactly: HELLO ROBIN"},
        "reply" => %{"text" => "HELLO ROBIN"}
      }
    ],
    "J3" => [
      %{
        "id" => "J3 slow count",
        "when" => %{"text" => "slowly, one line per number"},
        "reply" => %{"text" => Enum.map_join(1..30, "\n", &to_string/1), "slow" => 30}
      }
    ],
    "J4" => [
      %{
        "id" => "J4 ONE",
        "when" => %{"text" => "say ONE"},
        "reply" => %{"text" => "ONE", "slow" => 5}
      },
      %{"id" => "J4 TWO", "when" => %{"text" => "say TWO"}, "reply" => %{"text" => "TWO"}},
      %{"id" => "J4 THREE", "when" => %{"text" => "say THREE"}, "reply" => %{"text" => "THREE"}}
    ],
    "J5" => [
      %{
        "id" => "J5 slow",
        "when" => %{"text" => "Write a detailed haiku"},
        "reply" => %{
          "text" => Enum.map_join(1..10, "\n", &"Planet #{&1}: a haiku and a comment."),
          "slow" => 15
        }
      },
      %{"id" => "J5 2+2", "when" => %{"text" => "what is 2+2?"}, "reply" => %{"text" => "4"}},
      %{
        "id" => "J5 DONE",
        "when" => %{"text" => "say exactly: DONE"},
        "reply" => %{"text" => "DONE"}
      }
    ],
    # The first prompt after a switch can quote the conversation so far, so the
    # later step's rule comes first.
    "J6" => [
      %{
        "id" => "J6 after Chat switch",
        "when" => %{"text" => "say exactly: SWITCHED BY CHAT"},
        "reply" => %{"text" => "SWITCHED BY CHAT"}
      },
      %{
        "id" => "J6 after tune",
        "when" => %{"text" => "say exactly: SWITCHED BY TUNE"},
        "reply" => %{"text" => "SWITCHED BY TUNE"}
      },
      %{
        "id" => "J6 before the switch",
        "when" => %{"text" => "say exactly: MODEL OK"},
        "reply" => %{"text" => "MODEL OK, and the heron is number 41"}
      }
    ],
    "J7" => [
      %{
        "id" => "J7 away",
        "when" => %{"text" => "while I am away"},
        "reply" => %{"text" => Enum.map_join(1..10, "\n", &to_string/1), "slow" => 8}
      },
      %{
        "id" => "J7 slow count",
        "when" => %{"text" => "slowly, one line per number"},
        "reply" => %{"text" => Enum.map_join(1..30, "\n", &to_string/1), "slow" => 30}
      },
      %{
        "id" => "J7 SURVIVED",
        "when" => %{"text" => "say exactly: SURVIVED"},
        "reply" => %{"text" => "SURVIVED"}
      }
    ],
    "J8" => [
      %{
        "id" => "J8 WAKE OK",
        "when" => %{"text" => "reply with exactly: WAKE OK"},
        "reply" => %{"text" => "WAKE OK"}
      },
      %{
        "id" => "J8 LATER OK",
        "when" => %{"text" => "reply with exactly: LATER OK"},
        "reply" => %{"text" => "LATER OK"}
      }
    ]
  }

  @doc """
  The scripted model server's rules the given journeys need: a `uname -s` tool
  call, slow turns to cancel, interrupt or overlap, and the exact words the
  journeys ask for. The first matching rule wins.
  """
  @spec fake_model_rules([String.t()]) :: [map()]
  def fake_model_rules(ids) do
    ids |> Enum.flat_map(&Map.get(@fake_model_rules, &1, [])) |> Enum.uniq_by(& &1["id"])
  end

  # A 32x32 red square: small enough that a harness passes it on unchanged.
  @image Base.decode64!(
           "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKklEQVR42mM4ISdHU8QwasGoBaMWjFow" <>
             "asGoBaMWjFowasGoBaMWDBULACXLED1gHZEpAAAAAElFTkSuQmCC"
         )

  @doc "The PNG J1 sends, for a test that checks what the model was given."
  @spec image() :: binary()
  def image, do: @image

  @doc """
  Runs one journey, returning the updated context and its scorecard rows.

  A journey never raises past this boundary: an unexpected error becomes an
  `incomplete` row carrying the exception, because a driver that dies mid-run
  reports nothing at all about the steps it did walk.
  """
  @spec run(ctx(), String.t()) :: {ctx(), [Scorecard.Row.t()]}
  def run(ctx, id) do
    walk(ctx, id)
  rescue
    error ->
      {ctx,
       [
         Scorecard.incomplete(
           id,
           "journey #{id}",
           "driver error: " <> Exception.message(error),
           journey: id
         )
       ]}
  end

  # --- J0: boot + pair ---------------------------------------------------------

  defp walk(ctx, "J0") do
    {_status, version} = SimClient.get(ctx.client, "/version")

    boot =
      cond do
        is_map(version) and version["protocolVersion"] == 1 and schema_present?(ctx) ->
          Scorecard.pass("1", "boot", journey: "J0")

        is_map(version) and version["protocolVersion"] == 1 ->
          Scorecard.fail("1", "boot", "no sessions schema in state.db", journey: "J0")

        true ->
          Scorecard.fail("1", "boot", "GET /version returned #{inspect(version)}", journey: "J0")
      end

    client = ctx.client
    streams = client.streams || []
    main = Enum.find(streams, &(&1["kind"] == "main"))
    sync = connected?(client)
    devices = Substrate.devices(ctx.base_dir)
    users = Substrate.users(ctx.base_dir)
    admin? = Enum.any?(users, &(&1["isAdmin"] == 1))
    allowlisted? = Enum.any?(devices, &(&1["status"] == "allowlisted"))

    pair =
      cond do
        is_nil(main) ->
          Scorecard.fail("2", "pair", "GET /api/streams carried no Main: #{inspect(streams)}",
            journey: "J0"
          )

        not sync ->
          Scorecard.fail(
            "2",
            "pair",
            "no auth_result success and subscription_ready on the change stream — the app " <>
              "never leaves connecting",
            journey: "J0"
          )

        not allowlisted? ->
          Scorecard.fail("2", "pair", "no allowlisted device row: #{inspect(devices)}",
            journey: "J0"
          )

        not admin? ->
          Scorecard.fail("2", "pair", "first user is not admin: #{inspect(users)}", journey: "J0")

        true ->
          Scorecard.pass("2", "pair", journey: "J0")
      end

    {%{ctx | main_key: main && main["sessionKey"]}, [boot, pair]}
  end

  # --- J1: converse ------------------------------------------------------------

  defp walk(ctx, "J1") do
    {ctx, converse} =
      turn_completes(ctx, ctx.main_key, "hello, who are you?", "3", "converse", "J1")

    uname = String.trim(elem(System.cmd("uname", ["-s"]), 0))

    prompt =
      "Run the shell command `uname -s` and reply with exactly its output and nothing else."

    {ctx, result} = observe_turn(ctx, ctx.main_key, prompt)

    tool =
      cond do
        result.error ->
          Scorecard.fail("4", "tool use", result.error, journey: "J1")

        result.progress == [] ->
          Scorecard.fail(
            "4",
            "tool use",
            "no labeled tool_call.started notice arrived during the turn",
            journey: "J1"
          )

        # DELIBERATE KEEP, do not generalize from it. This reads like the J8
        # content assertion the operator removed, but it is a PLACEMENT proof — the same
        # shape as satellite S3's nonce file. Only a tool that really ran on THIS
        # host can produce this host's `uname -s`, so the text is evidence that
        # the turn executed where the substrate placed it, not evidence that the
        # agent followed an instruction well.
        not String.contains?(result.reply_text || "", uname) ->
          Scorecard.fail(
            "4",
            "tool use",
            "assistant did not report the command output (#{uname}): #{inspect(result.reply_text)}",
            journey: "J1"
          )

        true ->
          Scorecard.pass("4", "tool use", journey: "J1")
      end

    {ctx, files} = j1_files(ctx)
    {ctx, activity} = j1_tool_activity(ctx, result)
    {ctx, [converse, tool, files, activity]}
  end

  # --- J2: lifecycle -----------------------------------------------------------

  defp walk(ctx, "J2") do
    watermark = SimClient.mark(ctx.client)
    key_suffix = System.unique_integer([:positive])

    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => "Smoke",
        "idempotencyKey" => "client-e2e-smoke-#{key_suffix}"
      })

    session_key = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]

    if status not in [200, 201] or is_nil(session_key) do
      {ctx, people} = j2_two_people(ctx)

      {ctx,
       [
         Scorecard.fail("5", "create stream", "POST /api/streams → #{status} #{inspect(created)}",
           journey: "J2"
         ),
         people,
         Scorecard.incomplete("6", "rename stream", "no stream to rename", journey: "J2"),
         Scorecard.incomplete("7", "retire stream", "no stream to retire", journey: "J2")
       ]}
    else
      {ctx, create} = j2_create(ctx, watermark, session_key)
      {ctx, people} = j2_two_people(ctx)
      {ctx, rename} = j2_rename(ctx, session_key)
      {ctx, retire} = j2_retire(ctx, session_key)
      {ctx, [create, people, rename, retire]}
    end
  end

  # --- J3: cancel --------------------------------------------------------------

  defp walk(ctx, "J3") do
    watermark = SimClient.mark(ctx.client)

    {:ok, client, cmid} =
      SimClient.post(ctx.client, ctx.main_key, "Count to 200 slowly, one line per number.")

    # The turn to cancel is the one that delivers THIS post: its turn.started
    # names the echo's server id, so a turn of an earlier post cannot stand in.
    case await_post_turn_started(client, watermark, ctx.main_key, cmid, ctx.turn_wait_ms) do
      {:error, reason, client} ->
        {%{ctx | client: client},
         [
           Scorecard.fail("8", "cancel", "no running turn to cancel (#{inspect(reason)})",
             journey: "J3"
           )
         ]}

      {:ok, started, client} ->
        turn_message_id = started["payload"]["messageId"]
        cancel_watermark = SimClient.mark(client)
        ctx = %{ctx | client: client}

        {status, _body} =
          SimClient.post_json(ctx.client, "/api/session-control", %{
            "sessionKey" => ctx.main_key,
            "action" => "cancel_current_run"
          })

        ended? =
          &(turn_notice?(&1, "turn.ended", ctx.main_key) and
              &1["payload"]["messageId"] == turn_message_id)

        {canceled, client} =
          case SimClient.await(ctx.client, watermark, ended?, ctx.turn_wait_ms) do
            {:ok, frame, client} -> {frame, client}
            {:error, _reason, client} -> {nil, client}
          end

        client = SimClient.settle(client, ctx.settle_ms)
        ctx = %{ctx | client: client}

        stray_reply = SimClient.find(ctx.client, cancel_watermark, &reply_to?(&1, cmid))

        # SMOKE step 8 requires the indicator to CLEAR on cancel, not merely to
        # avoid coming back. Checking only for a later turn.started would pass a
        # cancel that leaves the turn running forever — the exact stuck
        # indicator this journey exists to catch.
        cancel_frames = SimClient.frames_since(ctx.client, watermark)
        canceled_at = if canceled, do: Enum.find_index(cancel_frames, ended?), else: nil

        indicator_error =
          if canceled_at,
            do: indicator_settled_error(cancel_frames, ctx.main_key, canceled_at),
            else: nil

        turn = Substrate.turn_for_client_message(ctx.base_dir, cmid)

        {ctx, drained} =
          turn_completes(
            ctx,
            ctx.main_key,
            "say exactly: DRAINED",
            "8b",
            "post-cancel turn",
            "J3"
          )

        row =
          cond do
            status != 200 ->
              Scorecard.fail("8", "cancel", "session-control cancel → #{status}", journey: "J3")

            is_nil(canceled) ->
              Scorecard.fail("8", "cancel", "no turn.ended for the canceled turn", journey: "J3")

            canceled["payload"]["status"] != "canceled" ->
              Scorecard.fail(
                "8",
                "cancel",
                "the turn ended #{inspect(canceled["payload"]["status"])}, not canceled",
                journey: "J3"
              )

            not is_nil(stray_reply) ->
              Scorecard.fail("8", "cancel", "an assistant bubble arrived for the canceled turn",
                journey: "J3"
              )

            indicator_error ->
              Scorecard.fail("8", "cancel", "after the cancel, #{indicator_error}", journey: "J3")

            is_nil(turn) or turn["status"] != "canceled" ->
              Scorecard.fail(
                "8",
                "cancel",
                "turn row is #{inspect(turn && turn["status"])}, not canceled",
                journey: "J3"
              )

            drained.status != :pass ->
              Scorecard.fail("8", "cancel", "the lane did not drain: #{drained.note}",
                journey: "J3"
              )

            true ->
              Scorecard.pass("8", "cancel", journey: "J3")
          end

        {ctx, [row]}
    end
  end

  # --- J4: queueing ------------------------------------------------------------

  defp walk(ctx, "J4") do
    # Every post is echoed on the Firehose change stream, which is where Chat
    # builds its timeline from (Chat's owner, 2026-12-08), whether it was
    # delivered directly or queued behind a running turn. The client's stream
    # is subscribed before anything is posted, so no echo can be missed.
    watermark = SimClient.mark(ctx.client)
    prompts = ["say ONE", "say TWO", "say THREE"]

    {client, ids} =
      Enum.reduce(prompts, {ctx.client, []}, fn prompt, {client, ids} ->
        {:ok, client, id} = SimClient.post(client, ctx.main_key, prompt)
        {client, ids ++ [id]}
      end)

    ctx = %{ctx | client: client}

    {{observations, timed_out?}, samples} =
      Substrate.sample_while(ctx.base_dir, 200, fn ->
        await_post_paths(ctx.base_dir, ctx.main_key, ids, ctx.turn_wait_ms)
      end)

    # A batch counts as delivered once its carrier turn is handed to the lane;
    # read each queued post again once that carrier turn has finished.
    observations =
      if timed_out?,
        do: observations,
        else:
          Map.new(observations, fn {id, observation} ->
            if observation.staged_members == [],
              do: {id, observation},
              else:
                {id,
                 await_carrier_settled(
                   ctx.base_dir,
                   ctx.main_key,
                   id,
                   observation,
                   ctx.turn_wait_ms
                 )}
          end)

    # Batch carrier replies are not correlated to any one source post. Read
    # through the settled indicator sequence after every persisted delivery
    # path is terminal, rather than waiting for one reply per source id.
    client = drain_until_settled(ctx.client, watermark, ctx.main_key, 30_000)
    client = SimClient.settle(client, ctx.settle_ms)
    ctx = %{ctx | client: client}
    frames = SimClient.frames_since(ctx.client, watermark)

    last_assistant_at =
      frames
      |> Enum.with_index()
      |> Enum.reduce(nil, fn {f, i}, acc -> if assistant_reply?(f), do: i, else: acc end)

    indicator_error =
      cond do
        is_nil(last_assistant_at) ->
          nil

        is_nil(indicator_on_at(frames, ctx.main_key, 0)) ->
          "no turn ever started"

        true ->
          indicator_settled_error(
            frames,
            ctx.main_key,
            reply_turn_ended_at(frames, ctx.main_key, last_assistant_at)
          )
      end

    # A queued post's row is published again when its batch is released (same
    # row, same seq); its echo is the FIRST notice for it.
    first_echoes =
      frames
      |> Enum.with_index()
      |> Enum.filter(fn {f, _i} -> Enum.any?(ids, &echo?(f, &1)) end)
      |> Enum.uniq_by(fn {f, _i} -> SimClient.message(f)["clientMessageId"] end)

    echoes = Enum.map(first_echoes, fn {f, _i} -> SimClient.message(f)["clientMessageId"] end)

    replies =
      for f <- frames,
          m = SimClient.message(f),
          m["role"] == "assistant",
          m["replyToClientMessageId"] in ids,
          do: m["replyToClientMessageId"]

    direct_ids = Enum.filter(ids, &(observations[&1].direct_turn != nil))
    staged_ids = Enum.filter(ids, &(observations[&1].staged_members != []))

    # Each post echoed by identity, in post order: the stream delivers in
    # commit order.
    echo_error =
      if echoes != ids,
        do:
          "Firehose echoes of the posts were #{inspect(echoes)}, expected #{inspect(ids)} " <>
            "(direct #{inspect(direct_ids)}, queued #{inspect(staged_ids)})",
        else: nil

    history_error = j4_history_error(ids, observations, ctx.client.device_id)
    path_error = j4_path_error(ids, observations)
    busy_error = j4_busy_path_error(ids, observations)
    batch_order_error = j4_batch_order_error(ids, observations)
    reply_error = j4_reply_error(ids, direct_ids, staged_ids, replies)
    setup_incomplete? = j4_too_fast_two?(ids, observations)

    first_reply_index = Enum.find_index(frames, &assistant_reply?/1)
    echo_indexes = Enum.map(first_echoes, fn {_f, i} -> i end)

    peak = Substrate.busiest_lane(samples, ctx.main_key)

    row =
      cond do
        timed_out? ->
          Scorecard.fail(
            "9",
            "queueing",
            "one or more direct or staged delivery paths did not reach a terminal state: " <>
              inspect(Enum.map(ids, &{&1, observations[&1]})),
            journey: "J4"
          )

        echo_error ->
          Scorecard.fail("9", "queueing", echo_error, journey: "J4")

        history_error ->
          Scorecard.fail(
            "9",
            "queueing",
            history_error,
            journey: "J4"
          )

        path_error ->
          Scorecard.fail(
            "9",
            "queueing",
            path_error,
            journey: "J4"
          )

        busy_error ->
          Scorecard.fail("9", "queueing", busy_error, journey: "J4")

        batch_order_error ->
          Scorecard.fail("9", "queueing", batch_order_error, journey: "J4")

        reply_error ->
          Scorecard.fail("9", "queueing", reply_error, journey: "J4")

        peak > 1 ->
          Scorecard.fail("9", "queueing", "#{peak} turns were running at once in one lane",
            journey: "J4"
          )

        indicator_error ->
          Scorecard.fail("9", "queueing", "across the queued batch, #{indicator_error}",
            journey: "J4"
          )

        setup_incomplete? ->
          Scorecard.incomplete(
            "9",
            "queueing",
            "ONE reached a terminal state before TWO was accepted and TWO has no persisted " <>
              "batch membership; the back-to-back setup did not exercise batching",
            journey: "J4"
          )

        first_reply_index && Enum.any?(echo_indexes, &(&1 > first_reply_index)) ->
          Scorecard.fail(
            "9",
            "queueing",
            "an echo arrived after the first assistant reply — echoes are not immediate",
            journey: "J4"
          )

        true ->
          Scorecard.pass("9", "queueing", journey: "J4")
      end

    {ctx, [row]}
  end

  defp j4_history_error(ids, observations, device_id) do
    rows = Enum.flat_map(ids, &observations[&1].history_rows)
    ordered_ids = Enum.map(rows, & &1["clientMessageId"])
    history_sequences = Enum.map(rows, & &1["seq"])

    cond do
      ordered_ids != ids ->
        "identified user history rows were #{inspect(ordered_ids)}, expected #{inspect(ids)}"

      Enum.any?(history_sequences, &(not is_integer(&1))) or
          history_sequences != Enum.sort(history_sequences) ->
        "user history rows were not persisted in post order: #{inspect(history_sequences)}"

      Enum.any?(rows, &(&1["deviceId"] != device_id)) ->
        "a user history row did not retain the posting device identity"

      true ->
        nil
    end
  end

  defp j4_path_error(ids, observations) do
    Enum.find_value(ids, fn id ->
      %{direct_turn: direct, staged_members: members} = observations[id]

      cond do
        length(observations[id].history_rows) != 1 ->
          "#{id} has #{length(observations[id].history_rows)} user history rows, expected one"

        length(members) > 1 ->
          "#{id} has more than one persisted batch membership"

        direct && members != [] ->
          "#{id} has both a direct turn and staged batch membership"

        id == hd(ids) and (is_nil(direct) or members != []) ->
          "ONE did not use its own direct turn"

        is_map(direct) and direct["status"] != "delivered" ->
          "#{id} direct turn ended as #{direct["status"]}, not delivered"

        direct ->
          nil

        members == [] ->
          "#{id} has neither a direct turn nor persisted batch membership"

        true ->
          [member] = members

          cond do
            member["deviceId"] !=
                observations[id].history_rows |> List.first() |> Map.get("deviceId") ->
              "#{id} staged identity did not match its user history row"

            member["clientMessageId"] != id or member["historyClientMessageId"] != id ->
              "#{id} batch membership did not retain its clientMessageId"

            member["memberState"] != "included" or member["batchState"] != "delivered" ->
              "#{id} batch membership/batch ended as #{inspect({member["memberState"], member["batchState"]})}"

            member["carrierTurnSeq"] == nil or member["carrierStatus"] != "delivered" or
                member["carrierIsBatchCarrier"] != 1 ->
              "#{id} has no delivered batch-carrier turn"

            is_nil(member["historySeq"]) ->
              "#{id} staged user history row was not materialized"

            true ->
              nil
          end
      end
    end)
  end

  defp j4_busy_path_error(ids, observations) do
    ids
    |> Enum.with_index()
    |> Enum.drop(1)
    |> Enum.find_value(fn {id, index} ->
      accepted_at =
        observations[id].history_rows |> List.first() |> then(&(&1 && &1["timestamp"]))

      earlier_busy? =
        if is_integer(accepted_at) do
          Enum.take(ids, index)
          |> Enum.any?(fn earlier_id ->
            path_end = post_path_end_at(observations[earlier_id])
            is_nil(path_end) or path_end > accepted_at
          end)
        else
          false
        end

      if earlier_busy? and observations[id].staged_members == [] do
        "#{id} was accepted while an earlier turn/carrier was pending but got its own turn " <>
          "instead of joining a ready-time batch"
      end
    end)
  end

  defp j4_batch_order_error(ids, observations) do
    members = Enum.flat_map(ids, &observations[&1].staged_members)
    publication_sequences = Enum.map(members, & &1["publicationSeq"])
    carrier_sequences = Enum.map(members, & &1["carrierTurnSeq"])
    [one_id | later_ids] = ids
    one_ended_at = post_path_end_at(observations[one_id])

    same_ready_batch? =
      if is_integer(one_ended_at) do
        staged_while_one_busy =
          Enum.filter(later_ids, fn id ->
            accepted_at =
              observations[id].history_rows
              |> List.first()
              |> then(&(&1 && &1["timestamp"]))

            is_integer(accepted_at) and accepted_at < one_ended_at and
              observations[id].staged_members != []
          end)

        staged_batch_ids =
          Enum.flat_map(staged_while_one_busy, fn id ->
            Enum.map(observations[id].staged_members, & &1["batchId"])
          end)

        length(staged_while_one_busy) < 2 or length(Enum.uniq(staged_batch_ids)) == 1
      else
        true
      end

    cond do
      Enum.any?(publication_sequences, &(not is_integer(&1))) ->
        "a staged post has no persisted publication sequence"

      publication_sequences != Enum.sort(publication_sequences) ->
        "batch membership order differs from post order: #{inspect(publication_sequences)}"

      Enum.any?(carrier_sequences, &(not is_integer(&1))) ->
        "a staged post has no linked carrier turn sequence"

      carrier_sequences != Enum.sort(carrier_sequences) ->
        "ready-time carrier turns do not preserve staged post order: #{inspect(carrier_sequences)}"

      not same_ready_batch? ->
        "posts staged before ONE finished were split across ready-time batches"

      true ->
        nil
    end
  end

  defp j4_reply_error(ids, direct_ids, staged_ids, replies) do
    counts = Enum.frequencies(replies)

    cond do
      Enum.any?(staged_ids, &(Map.get(counts, &1, 0) != 0)) ->
        "a batch-staged post received a post-specific assistant reply: #{inspect(replies)}"

      Enum.any?(direct_ids, &(Map.get(counts, &1, 0) != 1)) ->
        "direct turns and source-correlated replies differ: turns=#{inspect(direct_ids)} replies=#{inspect(replies)}"

      Enum.filter(ids, &(Map.get(counts, &1, 0) == 1)) != direct_ids ->
        "direct assistant replies arrived out of post order: #{inspect(replies)}"

      true ->
        nil
    end
  end

  defp j4_too_fast_two?([one_id, two_id | _], observations) do
    one_ended_at = post_path_end_at(observations[one_id])
    two = observations[two_id]
    two_accepted_at = two.history_rows |> List.first() |> then(&(&1 && &1["timestamp"]))

    is_integer(one_ended_at) and is_integer(two_accepted_at) and
      one_ended_at <= two_accepted_at and two.staged_members == []
  end

  defp post_path_end_at(%{direct_turn: direct}) when is_map(direct), do: direct["endedAt"]

  defp post_path_end_at(%{staged_members: [member]}), do: member["carrierEndedAt"]
  defp post_path_end_at(_), do: nil

  defp await_post_paths(base_dir, session_key, ids, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_post_paths(base_dir, session_key, ids, deadline)
  end

  defp poll_post_paths(base_dir, session_key, ids, deadline) do
    observations = Map.new(ids, &{&1, post_observation(base_dir, session_key, &1)})

    cond do
      Enum.all?(ids, &post_path_settled?(observations[&1])) ->
        {observations, false}

      System.monotonic_time(:millisecond) >= deadline ->
        {observations, true}

      true ->
        Process.sleep(200)
        poll_post_paths(base_dir, session_key, ids, deadline)
    end
  end

  defp post_observation(base_dir, session_key, client_message_id) do
    %{
      history_rows: Substrate.human_post_rows(base_dir, session_key, client_message_id),
      direct_turn: Substrate.turn_for_client_message(base_dir, client_message_id),
      staged_members: Substrate.staged_post_members(base_dir, session_key, client_message_id),
      queued_sources: Substrate.queued_post_sources(base_dir, session_key, client_message_id)
    }
  end

  defp post_path_settled?(%{direct_turn: %{"status" => status}}),
    do: status in @terminal_turn_statuses

  defp post_path_settled?(%{staged_members: members}) when members != [] do
    Enum.any?(members, fn member ->
      member["memberState"] == "canceled" or
        member["batchState"] in ~w(delivery_failed canceled delivered)
    end)
  end

  defp post_path_settled?(_), do: false

  # Re-reads a queued post until the carrier turn that delivered it reaches a
  # terminal status, or the deadline passes; returns the last observation.
  defp await_carrier_settled(base_dir, session_key, client_message_id, observation, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_carrier_settled(base_dir, session_key, client_message_id, observation, deadline)
  end

  defp poll_carrier_settled(base_dir, session_key, client_message_id, observation, deadline) do
    settled? =
      Enum.any?(observation.staged_members, &(&1["carrierStatus"] in @terminal_turn_statuses))

    if settled? or System.monotonic_time(:millisecond) >= deadline do
      observation
    else
      Process.sleep(200)
      observation = post_observation(base_dir, session_key, client_message_id)
      poll_carrier_settled(base_dir, session_key, client_message_id, observation, deadline)
    end
  end

  defp await_post_admission(base_dir, session_key, client_message_id, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_post_admission(base_dir, session_key, client_message_id, deadline)
  end

  defp poll_post_admission(base_dir, session_key, client_message_id, deadline) do
    observation = post_observation(base_dir, session_key, client_message_id)

    cond do
      observation.history_rows != [] and
          (observation.direct_turn != nil or observation.staged_members != [] or
             observation.queued_sources != []) ->
        {:ok, observation}

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, observation}

      true ->
        Process.sleep(200)
        poll_post_admission(base_dir, session_key, client_message_id, deadline)
    end
  end

  # --- J5: concurrency ---------------------------------------------------------

  defp walk(ctx, "J5") do
    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => "Smoke B",
        "idempotencyKey" => "client-e2e-smoke-b-#{System.unique_integer([:positive])}"
      })

    session_key = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]

    if status not in [200, 201] or is_nil(session_key) do
      {ctx,
       [
         Scorecard.fail(
           "10",
           "concurrency",
           "could not create Smoke B: #{status} #{inspect(created)}",
           journey: "J5"
         )
       ]}
    else
      watermark = SimClient.mark(ctx.client)

      {:ok, client, slow_id} =
        SimClient.post(
          ctx.client,
          ctx.main_key,
          # Long ON PURPOSE — a turn that lasts is what gives the other lane
          # something to run BESIDE. Which of the two finishes first is the
          # model's business and decides nothing here: the oracle asserts
          # committed order and live cross-lane delivery, both of which hold
          # either way.
          "Write a detailed haiku about each of the 10 planets and dwarf planets, " <>
            "one at a time, with a sentence of commentary after each."
        )

      {:ok, client, b_id} = SimClient.post(client, session_key, "what is 2+2?")
      {:ok, client, done_id} = SimClient.post(client, ctx.main_key, "now say exactly: DONE")
      ctx = %{ctx | client: client}

      {ctx, samples} =
        Substrate.sample_while(ctx.base_dir, 150, fn ->
          # The reply AND its turn's terminal state, for each post. `await/4`
          # stops reading the moment its predicate matches, so waiting on both
          # keeps the oracle from failing the healthy run for want of a turn end
          # nobody read. (The change stream commits a turn's end before its
          # reply; the oracle does not depend on which arrives first.)
          #
          # ONE deadline across all six, not six of them: six waits that each
          # restart the turn wait let a stream that has gone quiet hold J5
          # for six times the observer's one-turn wait.
          deadline = System.monotonic_time(:millisecond) + ctx.turn_wait_ms

          Enum.reduce(
            [{b_id, session_key}, {slow_id, ctx.main_key}, {done_id, ctx.main_key}],
            ctx,
            fn {id, key}, ctx ->
              ctx
              |> await_frame_into(
                watermark,
                deadline,
                &(assistant_reply?(&1) and
                    (SimClient.message(&1)["replyToClientMessageId"] == id or
                       carrier_reply_for?(ctx.base_dir, key, id, SimClient.message(&1))))
              )
              |> await_frame_into(
                watermark,
                deadline,
                &(turn_notice?(&1, "turn.ended", key) and
                    delivery_message_id?(ctx.base_dir, key, id, &1["payload"]["messageId"]))
              )
            end
          )
          |> settle()
        end)

      posts = [
        %{id: slow_id, session_key: ctx.main_key},
        %{id: b_id, session_key: session_key},
        %{id: done_id, session_key: ctx.main_key}
      ]

      # A queued post's source wake links it to the turn that delivered it.
      carriers = carrier_aliases(ctx.base_dir, posts)
      frames = SimClient.frames_since(ctx.client, watermark)

      turns =
        Enum.map(
          posts,
          &Substrate.delivery_turn_for_client_message(ctx.base_dir, &1.session_key, &1.id)
        )

      [slow_turn, b_turn, done_turn] = turns

      stored =
        for key <- Enum.uniq(Enum.map(posts, & &1.session_key)),
            row <- Substrate.messages(ctx.base_dir, key),
            do: Map.put(row, "sessionKey", key)

      expected = j5_expected_deliveries(posts, turns, stored, carriers)
      reply_error = j5_reply_error(frames, expected)

      # SIMULTANEITY, two independent witnesses, both of which are about ONE
      # instant rather than a maximum merged across samples:
      #   - a single sample that caught both lanes running at once, and
      #   - the turn rows' own start/end intervals overlapping.
      # Either one proves the substrate ran them concurrently; the interval
      # join does not depend on the sampler being lucky.
      #
      # EITHER of Main's turns against B's, because either one overlapping B is
      # the lanes running beside each other — and the delivery oracle accepts a
      # reply landing inside any of these turns, so a gate that only knew about
      # `slow` could refuse a run the oracle was ready to pass.
      sampled_together? = Substrate.simultaneous?(samples, [ctx.main_key, session_key])

      intervals_overlapped? =
        Substrate.turns_overlapped?(slow_turn, b_turn) or
          Substrate.turns_overlapped?(done_turn, b_turn)

      substrate_concurrent? = sampled_together? or intervals_overlapped?

      # Did the substrate have the OPPORTUNITY to overlap them? The question is
      # when B was ENQUEUED, not when it started. A B turn serialized behind
      # Main necessarily STARTS after Main ends — using its start time put the
      # serialized case into INCOMPLETE and made the queued-behind FAIL branch
      # unreachable, which a probe confirmed.
      had_opportunity? = lanes_had_opportunity?(slow_turn, b_turn, done_turn)

      witness =
        "sampled_together=#{sampled_together?} intervals_overlapped=#{intervals_overlapped?} widest_sample=#{Substrate.widest_sample(samples)}"

      row =
        cond do
          reply_error != nil ->
            Scorecard.fail("10", "concurrency", reply_error, journey: "J5")

          Enum.any?(turns, &(is_nil(&1) or &1["status"] != "delivered")) ->
            Scorecard.fail(
              "10",
              "concurrency",
              "turn rows: #{inspect(Enum.map(turns, &(&1 && &1["status"])))}",
              journey: "J5"
            )

          # The substrate PROVABLY ran both lanes at once, so what the client
          # showed is now the whole question, and a delayed or reordered frame
          # FAILS — calling it incomplete would launder exactly the defect this
          # journey should catch.
          substrate_concurrent? ->
            case concurrency_delivery_error(frames, expected) do
              nil ->
                Scorecard.pass("10", "concurrency", journey: "J5")

              error ->
                Scorecard.fail("10", "concurrency", "#{error} (#{witness})", journey: "J5")
            end

          # No simultaneity witness, and B only started after Main had already
          # finished: the substrate serialized the two lanes.
          had_opportunity? ->
            Scorecard.fail(
              "10",
              "concurrency",
              "Smoke B was ENQUEUED while Main was still running yet never ran beside it " <>
                "(#{witness}) — the lanes are not parallel",
              journey: "J5"
            )

          # Main's turn was over before B's could start: there was no overlap to
          # observe on either side, so the step has no verdict to give.
          true ->
            Scorecard.incomplete(
              "10",
              "concurrency",
              "no overlap was possible: Main's slow turn ended before Smoke B's turn started " <>
                "(#{witness}) — a faster-than-expected model left the premise unestablished",
              journey: "J5"
            )
        end

      {ctx, [row]}
    end
  end

  # --- J6: slash commands ------------------------------------------------------

  defp walk(ctx, "J6") do
    {ctx, new_row} = turn_completes(ctx, ctx.main_key, "/new", "11", "/new", "J6")
    {ctx, compact_row} = turn_completes(ctx, ctx.main_key, "/compact", "12", "/compact", "J6")
    {ctx, model_row} = turn_completes(ctx, ctx.main_key, "/model", "13a", "/model", "J6")
    {ctx, change_row} = j6_model_change(ctx)

    footer_row =
      Scorecard.manual(
        "13c",
        "model footer",
        "rendered-footer assertion is app-side: ClawlineTests/SessionStatusDecodeResilienceTests.swift " <>
          "plus the chat_footer_model_picker / chat_footer_label identifiers; the wire half is row 13b",
        journey: "J6"
      )

    {ctx, switch_rows} = j6_harness_switches(ctx)

    {ctx, [new_row, compact_row, model_row, change_row, footer_row | switch_rows]}
  end

  # --- J7: connection drop and restart resilience (SMOKE 14a, 14, 15) ---------

  defp walk(ctx, "J7") do
    if is_nil(ctx[:gateway]) do
      {ctx,
       [
         Scorecard.incomplete("14a", "connection drop", @no_gateway, journey: "J7"),
         Scorecard.incomplete("14", "restart resilience", @no_gateway, journey: "J7"),
         Scorecard.incomplete("15", "restart queue survival", @no_gateway, journey: "J7")
       ]}
    else
      {ctx, drop_row} = j7_connection_drop(ctx)

      # A gateway that did not survive the dropped connection has nothing to
      # restart; 14a has already failed and says why.
      if LegGateway.ours?(ctx.gateway) do
        {ctx, drain_row} = j7_drain(ctx)
        {ctx, queue_row} = j7_queue_survival(ctx)
        {ctx, [drop_row, drain_row, queue_row]}
      else
        gone = "the gateway was no longer running after step 14a"

        {ctx,
         [
           drop_row,
           Scorecard.incomplete("14", "restart resilience", gone, journey: "J7"),
           Scorecard.incomplete("15", "restart queue survival", gone, journey: "J7")
         ]}
      end
    end
  end

  # --- J8: wakes (SMOKE 16) ----------------------------------------------------

  defp walk(ctx, "J8") do
    {ctx, immediate} = j8_immediate_wake(ctx)
    {ctx, delayed} = j8_delayed_wake(ctx)
    {ctx, [immediate, delayed]}
  end

  # How long a reply may trail its own store stamp and still count as delivered
  # live. The path measures 0-1ms end to end (stamp -> commit -> publish ->
  # client frame, all on one host); a second is three orders of magnitude above
  # that and an order below what a person would notice as waiting, so what
  # crosses it is a frame that waited for something.
  @delivery_budget_ms 1_000

  @doc """
  J5 live-delivery checks, after the wire/store identity and ordinary Main
  order checks pass and the substrate has demonstrated concurrency.

  The client must receive each post's turn end, and each ordinary answer must
  arrive within the delivery budget of its stored message timestamp. At least one
  ordinary answer must arrive strictly inside another lane's recorded turn.
  Hook-trust warnings remain wire observations but cannot witness liveness.
  """
  @spec concurrency_delivery_error([map()], [map()], pos_integer()) :: String.t() | nil
  def concurrency_delivery_error(frames, expected, budget_ms \\ @delivery_budget_ms) do
    replies = reply_indexes(frames, expected)
    terminals = turn_state_indexes(frames, expected, &terminal_turn_state?/1)

    missing = for %{id: id} <- expected, not is_map_key(replies, id), do: id

    if missing != [] do
      "the store committed replies the client never received: #{inspect(missing)}"
    else
      # The change stream commits a turn's end before the reply it produced,
      # so the reply follows its own turn's end; what must hold is that the
      # client sees each turn end at all.
      held = for %{id: id} <- expected, is_nil(terminals[id]), do: id

      undated = for %{id: id} <- expected, not is_integer(replies[id].received_at), do: id

      cond do
        held != [] ->
          "the client never received the end of the turn that delivered #{inspect(held)}"

        undated != [] ->
          "the driver recorded no arrival time for #{inspect(undated)}, so live delivery " <>
            "cannot be judged for this run"

        (late = late_arrivals(expected, replies, budget_ms)) != [] ->
          "#{inspect(late)} reached the client more than #{budget_ms}ms after the store " <>
            "stamped it — delivered, but not delivered live"

        not cross_lane_live?(expected, replies) ->
          "no reply arrived while another of these streams' turns was still open — " <>
            "the frames were delivered, but not while the other lane was running"

        true ->
          nil
      end
    end
  end

  # Keep reading after the last awaited frame. Every wait here stops the moment
  # its predicate matches, so a frame the gateway sends AFTER the last one — a
  # second bubble for a post, in a stream it was never posted to — would never
  # be read, and an oracle can only judge frames the driver holds. This is J1's
  # settle window, for J1's reason: a negative proved by not-looking is not a
  # proof.
  defp settle(ctx), do: %{ctx | client: SimClient.settle(ctx.client, ctx.settle_ms)}

  # Read until `predicate` matches, keeping whatever arrived on the way. A frame
  # that never comes is left to the oracle to name — the wait decides only when
  # to stop reading.
  defp await_frame_into(ctx, watermark, deadline, predicate) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case SimClient.await(ctx.client, watermark, predicate, remaining) do
      {:ok, _frame, client} -> %{ctx | client: client}
      {:error, _reason, client} -> %{ctx | client: client}
    end
  end

  # Every reply whose arrival trails its own store stamp by more than the
  # budget. The stamp is taken as the row is written, so this measures how long
  # the FRAME waited, not how long the model thought.
  defp late_arrivals(expected, replies, budget_ms) do
    for %{id: id, committed_at: committed_at} <- expected,
        not is_integer(committed_at) or replies[id].received_at - committed_at > budget_ms,
        do: id
  end

  defp cross_lane_live?(expected, replies) do
    Enum.any?(expected, fn %{id: id, session_key: key} ->
      at = replies[id].received_at

      Enum.any?(expected, fn other ->
        other.session_key != key and is_integer(other.started_at) and
          is_integer(other.ended_at) and other.started_at < at and at < other.ended_at
      end)
    end)
  end

  @doc """
  Whether the substrate ever had the chance to run these lanes beside each
  other — the question that separates "the lanes are not parallel" (FAIL) from
  "there was nothing to observe" (INCOMPLETE).

  Asked of each ADJACENT pair in post order, and always of the LATER post's
  enqueue against the EARLIER turn's close: Smoke B was posted after Main's slow
  prompt, and Main's `done` after Smoke B. Comparing a turn's enqueue against
  the close of something posted after it proves nothing — B is created before
  `done` exists, so `b.createdAt < done.endedAt` is true in a perfectly
  sequential run and would report every such run as a parallelism failure.

  It is the ENQUEUE and not the start on the later side: a turn serialized
  behind another necessarily starts after it ends, so using its start makes the
  queued-behind case unreachable.
  """
  @spec lanes_had_opportunity?(map() | nil, map() | nil, map() | nil) :: boolean()
  def lanes_had_opportunity?(slow_turn, b_turn, done_turn) do
    queued_while_running?(b_turn, slow_turn) or queued_while_running?(done_turn, b_turn)
  end

  # A queued post's carrier turn is created at release; its `enqueuedAt` is
  # when the post itself was accepted.
  defp queued_while_running?(%{"enqueuedAt" => queued}, %{"endedAt" => ended})
       when is_integer(queued) and is_integer(ended),
       do: queued < ended

  defp queued_while_running?(%{"createdAt" => created}, %{"endedAt" => ended})
       when is_integer(created) and is_integer(ended),
       do: created < ended

  defp queued_while_running?(_later, _earlier), do: false

  # %{carrier messageId => clientMessageId} for each post that was delivered
  # by a notice-batch carrier rather than a turn of its own. The link is the
  # post's own source wake, which records the turn that delivered it.
  defp carrier_aliases(base_dir, posts) do
    for %{id: id, session_key: key} <- posts,
        is_nil(Substrate.turn_for_client_message(base_dir, id)),
        turn = Substrate.delivery_turn_for_client_message(base_dir, key, id),
        is_map(turn) and is_binary(turn["messageId"]),
        into: %{},
        do: {turn["messageId"], id}
  end

  # Only a reply that names no post (a carrier's) is looked up, so the
  # driver keeps reading at stream speed while the other replies stream in.
  defp carrier_reply_for?(base_dir, session_key, id, frame) do
    frame["replyToClientMessageId"] in [nil, ""] and is_binary(frame["replyToMessageId"]) and
      carrier_message_id?(base_dir, session_key, id, frame["replyToMessageId"])
  end

  # Whether `message_id` is the message of the turn that delivered the post
  # `id`: its own turn's (the post's echo) or its batch carrier's.
  defp delivery_message_id?(_base_dir, _session_key, _id, nil), do: false

  defp delivery_message_id?(base_dir, session_key, id, message_id) do
    match?(
      %{"messageId" => ^message_id},
      Substrate.delivery_turn_for_client_message(base_dir, session_key, id)
    )
  end

  # Whether `message_id` is the message of the carrier turn that delivered the
  # queued post `id` (never true for a post delivered by its own turn).
  defp carrier_message_id?(_base_dir, _session_key, _id, nil), do: false

  # A post's own client id is never a carrier's message.
  defp carrier_message_id?(_base_dir, _session_key, _id, "c_" <> _), do: false

  defp carrier_message_id?(base_dir, session_key, id, message_id) do
    is_nil(Substrate.turn_for_client_message(base_dir, id)) and
      match?(
        %{"messageId" => ^message_id},
        Substrate.delivery_turn_for_client_message(base_dir, session_key, id)
      )
  end

  # Called after identity and multiplicity have been checked. Only ordinary answers
  # can witness arrival time and cross-lane delivery.
  defp reply_indexes(frames, expected) do
    ids = Map.new(expected, &{reply_key(&1.answer), &1.id})

    for {frame, index} <- Enum.with_index(frames),
        assistant_reply?(frame),
        id = ids[reply_key(SimClient.message(frame))],
        into: %{},
        do: {id, %{index: index, received_at: frame["receivedAt"]}}
  end

  # %{clientMessageId => index} of the FIRST matching turn notice for each
  # post — matched on the post's stream as well as the message of the turn
  # that delivered it, so a notice carrying the wrong sessionKey cannot stand
  # in for one the client never saw.
  defp turn_state_indexes(frames, expected, match?) do
    posts = Map.new(expected, &{{&1.session_key, &1.message_id}, &1.id})

    frames
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {frame, index}, acc ->
      payload = frame["payload"] || %{}

      if match?.(frame) do
        case Map.fetch(posts, {payload["sessionKey"], payload["messageId"]}) do
          {:ok, id} -> Map.put_new(acc, id, index)
          :error -> acc
        end
      else
        acc
      end
    end)
  end

  defp terminal_turn_state?(frame), do: SimClient.turn(frame)["class"] == "turn.ended"

  @hook_trust_warning "Config warning: `--dangerously-bypass-hook-trust` is enabled. " <>
                        "Enabled hooks may run without review for this invocation."

  @doc false
  def j5_expected_deliveries(posts, turns, stored, carriers) do
    posts
    |> Enum.zip(turns)
    |> Enum.map(fn {post, turn} ->
      message_id = (turn || %{})["messageId"]

      rows =
        for row <- stored,
            row["role"] == "assistant",
            row["sessionKey"] == post.session_key,
            is_binary(message_id) and row["replyToMessageId"] == message_id,
            do: row

      answers =
        Enum.reject(rows, fn row ->
          row["sender"] == "tightbeam" and
            String.trim_trailing(row["content"] || "") ==
              @hook_trust_warning
        end)

      Map.merge(post, %{
        carrier?: carriers[message_id] == post.id,
        message_id: message_id,
        rows: rows,
        answers: answers,
        answer: List.first(answers),
        committed_at: (List.first(answers) || %{})["timestamp"],
        started_at: (turn || %{})["startedAt"],
        ended_at: (turn || %{})["endedAt"]
      })
    end)
  end

  @doc false
  def j5_reply_error(frames, [slow, _smoke_b, done] = expected) do
    # The store supplies the expected set, even when the client missed a row.
    # Include observations that name a post, a carrier, OR an expected server ID:
    # a corrupt frame can still be diagnosed when one of its other fields is wrong.
    stored = Map.new(for post <- expected, row <- post.rows, do: {reply_key(row), {post, row}})
    post_ids = MapSet.new(expected, & &1.id)
    turn_ids = MapSet.new(for post <- expected, is_binary(post.message_id), do: post.message_id)
    server_ids = MapSet.new(Map.keys(stored), &elem(&1, 1))

    observed =
      for frame <- frames,
          assistant_reply?(frame),
          message = SimClient.message(frame),
          message["replyToClientMessageId"] in post_ids or
            message["replyToMessageId"] in turn_ids or message["id"] in server_ids,
          do: message

    keys = Enum.map(observed, &reply_key/1)
    main_answers = Enum.map([slow, done], &reply_key(&1.answer || %{}))

    cond do
      invalid = Enum.find(expected, &(length(&1.answers) != 1)) ->
        "expected one stored ordinary answer for #{invalid.id}, got #{length(invalid.answers)}"

      frame = Enum.find(observed, &invalid_reply_frame?(&1, stored)) ->
        "reply identity, stream, correlation or seq does not match the store: " <>
          "#{inspect(reply_key(frame))} seq=#{inspect(frame["seq"])}"

      length(keys) != MapSet.size(MapSet.new(keys)) ->
        "duplicate assistant message observation"

      map_size(stored) != length(keys) ->
        "the store committed assistant messages the client never received: " <>
          inspect(Map.keys(stored) -- keys)

      Enum.filter(keys, &(&1 in main_answers)) != main_answers ->
        "Main's ordinary answers arrived out of order"

      true ->
        nil
    end
  end

  defp invalid_reply_frame?(frame, stored) do
    case stored[reply_key(frame)] do
      {post, row} ->
        token = row["replyToClientMessageId"]
        valid_token? = token == post.id or (post.carrier? and token in [nil, ""])

        frame["seq"] != row["seq"] or frame["replyToMessageId"] != row["replyToMessageId"] or
          (frame["replyToClientMessageId"] || "") != (token || "") or not valid_token?

      nil ->
        true
    end
  end

  defp reply_key(row), do: {row["sessionKey"], row["id"]}

  defp j6_model_change(ctx) do
    {_status, before} = SimClient.get(ctx.client, "/api/session-status", sessionKey: ctx.main_key)
    # The target must differ from the session's stored ref as well as from the
    # display: if the display wrongly showed a harness alias ("haiku" for
    # "claude-haiku-5-5"), excluding only the display would pick the same model
    # under its full id. After the change the display must name the chosen
    # catalog model exactly — the client matches it against the catalog rows.
    current = get_in(before, ["display", "model"])
    current_ref = stored_ref(Substrate.session(ctx.base_dir, ctx.main_key))

    candidates =
      before
      |> get_in(["modelCatalog", "models"])
      |> List.wrap()
      |> Enum.map(&(&1["ref"] || &1["id"]))
      |> Enum.reject(&(is_nil(&1) or &1 == current or &1 == current_ref))
      |> Enum.uniq()

    if candidates == [] do
      {ctx,
       Scorecard.incomplete(
         "13b",
         "model change",
         "the session's model catalog offers no second model to switch to (current " <>
           "#{inspect(current)}). An EMPTY catalog usually means the org's credential " <>
           "metadata row is missing (gateway log: needs_onboarding) — SMOKE.md " <>
           "§Fresh-org provisioning, repaired with `tightbeam onboard <provider>`.",
         journey: "J6"
       )}
    else
      try_model_change(ctx, current, candidates, [])
    end
  end

  # The gateway does not always ACCEPT a catalog model: on a resident session it
  # applies the change to the live harness session, and a model the grant is not
  # entitled to comes back `ok: false` with the session left alone. Reading that
  # field is the difference between an oracle and a guess — an earlier version
  # asserted the status had changed no matter what the response said, and failed
  # the substrate for correctly refusing.
  #
  # So: `ok: true` must change the model; `ok: false` must NOT change it (a
  # refusal that mutated the session anyway would be the worse bug, and is now
  # caught); and a catalog where nothing can be applied leaves the step without
  # a verdict rather than with a false one.
  defp try_model_change(ctx, current, [candidate | rest], refused) do
    {status, body} =
      SimClient.post_json(ctx.client, "/api/session-control", %{
        "sessionKey" => ctx.main_key,
        "action" => "set_model",
        "model" => candidate
      })

    {_status, after_change} =
      SimClient.get(ctx.client, "/api/session-status", sessionKey: ctx.main_key)

    reported = get_in(after_change, ["display", "model"])
    applied? = is_map(body) and body["ok"] == true

    cond do
      status != 200 ->
        {ctx, Scorecard.fail("13b", "model change", "set_model → HTTP #{status}", journey: "J6")}

      not is_map(body) or not is_boolean(body["ok"]) ->
        {ctx,
         Scorecard.fail(
           "13b",
           "model change",
           "set_model response carries no boolean `ok`: #{inspect(body)}",
           journey: "J6"
         )}

      applied? ->
        finish_model_change(ctx, candidate, current, reported, after_change)

      reported != current ->
        {ctx,
         Scorecard.fail(
           "13b",
           "model change",
           "set_model #{candidate} reported ok=false, yet the session's model changed from " <>
             "#{inspect(current)} to #{inspect(reported)} — a refusal must not mutate the session",
           journey: "J6"
         )}

      true ->
        try_model_change(ctx, current, rest, [candidate | refused])
    end
  end

  defp try_model_change(ctx, current, [], refused) do
    {ctx,
     Scorecard.incomplete(
       "13b",
       "model change",
       "every catalog model the driver offered was refused with ok=false while the session " <>
         "stayed on #{inspect(current)} (tried #{inspect(Enum.reverse(refused))}) — this grant " <>
         "is not entitled to a second applicable model, so the step has no verdict to give",
       journey: "J6"
     )}
  end

  defp finish_model_change(ctx, candidate, before_display, reported, after_change) do
    missing = decode_contract_gaps(after_change)
    row = Substrate.session(ctx.base_dir, ctx.main_key)

    {ctx, next_turn} =
      turn_completes(
        ctx,
        ctx.main_key,
        "say exactly: MODEL OK",
        "13b-turn",
        "post-change turn",
        "J6"
      )

    result =
      cond do
        reported != candidate ->
          Scorecard.fail(
            "13b",
            "model change",
            "set_model #{candidate} reported ok=true but session-status shows " <>
              "#{inspect(reported)}, expected #{inspect(candidate)} (shown before: " <>
              "#{inspect(before_display)})",
            journey: "J6"
          )

        missing != [] ->
          Scorecard.fail(
            "13b",
            "model change",
            "session-status omits fields the client's decoder requires: #{Enum.join(missing, ", ")}",
            journey: "J6"
          )

        stored_ref(row) != candidate ->
          Scorecard.fail(
            "13b",
            "model change",
            "sessions holds #{inspect(stored_ref(row))} (model/modelContext columns)",
            journey: "J6"
          )

        next_turn.status != :pass ->
          Scorecard.fail(
            "13b",
            "model change",
            "the turn after the change did not complete: #{next_turn.note}",
            journey: "J6"
          )

        true ->
          Scorecard.pass("13b", "model change",
            journey: "J6",
            note: "applied #{candidate}"
          )
      end

    {ctx, result}
  end

  @doc """
  The fields the client's `SessionStatus` decoder requires, and whether the
  payload carries them.

  This is the wire-side half of the shipped failure the work item names: the
  Swift decode is all-or-nothing, so ONE missing key here empties the footer
  with a 200 response and nothing server-side to notice. Keep this list in
  step with `ios/Clawline/Clawline/Models/SessionStatus.swift`; the app-side
  regression tests assert the same contract from the other direction.
  """
  @spec decode_contract_gaps(term()) :: [String.t()]
  def decode_contract_gaps(status) when is_map(status) do
    required = [
      {"sessionKey", &is_binary/1},
      {"display", &is_map/1},
      {"run", &is_map/1},
      {"capabilities", &is_map/1}
    ]

    top = for {key, ok?} <- required, not ok?.(Map.get(status, key)), do: key

    run_state =
      if is_map(status["run"]) and is_nil(status["run"]["state"]), do: ["run.state"], else: []

    top ++ run_state
  end

  def decode_contract_gaps(_), do: ["<no session-status payload>"]

  # Steps 13d and 13e: Main moves to another harness and back while it holds an
  # open assignment. The way out is the CLI's `tune`; the way back is the
  # request Chat's model choice makes.
  defp j6_harness_switches(ctx) do
    home = Substrate.session(ctx.base_dir, ctx.main_key)
    {_status, options} = SimClient.get(ctx.client, "/api/org-options")
    models = get_in(options, ["models", home["host"]]) || %{}

    others =
      for harness <- options["harnesses"] || [],
          harness != home["harness"],
          model = List.first(models[harness] || []),
          do: {harness, model}

    case open_assignment(ctx) do
      {:error, reason} ->
        {ctx,
         [
           j6_switch_fail("13d", "no assignment to hold across the switch: #{reason}"),
           Scorecard.incomplete("13e", "harness switch from Chat", "no assignment was opened",
             journey: "J6"
           )
         ]}

      {:ok, assignment} ->
        back = {
          home["harness"],
          %{
            "model" => home["model"],
            "context" => blank_to_nil(home["modelContext"]),
            "effort" => blank_to_nil(home["thinkingLevel"])
          }
        }

        {ctx, out_row} =
          j6_switch(
            ctx,
            "13d",
            others,
            assignment,
            &tune_by_cli/3,
            "say exactly: SWITCHED BY TUNE"
          )

        {ctx, back_row} =
          if out_row.status == :pass do
            j6_switch(
              ctx,
              "13e",
              [back],
              assignment,
              &tune_as_chat/3,
              "say exactly: SWITCHED BY CHAT"
            )
          else
            {ctx,
             Scorecard.incomplete(
               "13e",
               "harness switch from Chat",
               "step 13d did not leave Main on another harness",
               journey: "J6"
             )}
          end

        {ctx, [out_row, back_row]}
    end
  end

  # Tries the targets in order: a harness this org is not signed in to refuses
  # the change, and the next one is tried.
  defp j6_switch(ctx, step, targets, assignment, change, prompt) do
    {:ok, before} = SimClient.history(ctx.client, ctx.main_key)

    outcome =
      Enum.reduce_while(targets, {:refused, []}, fn {harness, model}, {:refused, refused} ->
        case change.(ctx, harness, model) do
          {:ok, %{"ok" => true}} ->
            {:halt, {:ok, harness, tune_effort(model)}}

          {:ok, %{"code" => code}} when code in ~w(credential_unavailable host_unready) ->
            {:cont, {:refused, ["#{harness}: #{code}" | refused]}}

          other ->
            {:halt, {:error, "the change to #{harness} was not accepted: #{inspect(other)}"}}
        end
      end)

    case outcome do
      {:ok, harness, effort} ->
        j6_after_switch(ctx, step, harness, effort, before, assignment, prompt)

      {:error, reason} ->
        {ctx, j6_switch_fail(step, reason)}

      {:refused, refused} ->
        {ctx,
         Scorecard.incomplete(
           step,
           j6_switch_label(step),
           "no second harness on this host can take the session (#{Enum.join(refused, ", ")})",
           journey: "J6"
         )}
    end
  end

  defp j6_after_switch(ctx, step, harness, effort, before, assignment, prompt) do
    status = await_status_harness(ctx, harness, System.monotonic_time(:millisecond) + 30_000)
    session = Substrate.session(ctx.base_dir, ctx.main_key)
    stored = session["harness"]
    {:ok, kept} = SimClient.history(ctx.client, ctx.main_key)
    {ctx, result} = observe_turn(ctx, ctx.main_key, prompt)
    {:ok, later} = SimClient.history(ctx.client, ctx.main_key)
    {_status, shown} = SimClient.get(ctx.client, "/api/assignments/#{assignment}")
    row = Substrate.assignment(ctx.base_dir, assignment)
    held = {"open", ctx.main_key}

    error =
      cond do
        status != harness ->
          "session-status shows #{inspect(status)}, not #{harness}"

        stored != harness ->
          "sessions.harness is #{inspect(stored)}, not #{harness}"

        effort && session["thinkingLevel"] != effort ->
          "the session's effort is #{inspect(session["thinkingLevel"])}, not #{effort}"

        (lost = lost_messages(before, kept) ++ lost_messages(before, later)) != [] ->
          "history lost or changed messages from before the switch: #{inspect(Enum.uniq(lost))}"

        result.error ->
          "the post after the switch: #{result.error}"

        result.reply["harness"] != harness ->
          "the reply names #{inspect(result.reply["harness"])}, not #{harness}"

        result.turn["harness"] != harness ->
          "the turn ran on #{inspect(result.turn["harness"])}, not #{harness}"

        {shown["item"]["state"], shown["item"]["holderKey"]} != held ->
          "GET /api/assignments/:id shows #{inspect(shown)}"

        {row["state"], row["holderKey"]} != held ->
          "the assignment row is #{inspect(row)}"

        true ->
          nil
      end

    if error,
      do: {ctx, j6_switch_fail(step, error)},
      else:
        {ctx,
         Scorecard.pass(step, j6_switch_label(step),
           journey: "J6",
           note: "answered by #{harness}"
         )}
  end

  defp j6_switch_label("13d"), do: "harness switch by tune"
  defp j6_switch_label("13e"), do: "harness switch from Chat"

  defp j6_switch_fail(step, reason),
    do: Scorecard.fail(step, j6_switch_label(step), reason, journey: "J6")

  defp await_status_harness(ctx, harness, deadline) do
    {_status, body} =
      SimClient.get(ctx.client, "/api/session-status", sessionKey: ctx.main_key)

    shown = get_in(body, ["display", "harness"])

    if shown == harness or System.monotonic_time(:millisecond) >= deadline do
      shown
    else
      Process.sleep(500)
      await_status_harness(ctx, harness, deadline)
    end
  end

  # The ids of `before` that `now` no longer has with the same role and text.
  defp lost_messages(before, now) do
    now = Map.new(now, &{&1["id"], {&1["role"], &1["content"]}})
    for m <- before, now[m["id"]] != {m["role"], m["content"]}, do: m["id"]
  end

  defp open_assignment(ctx) do
    params = %{"subject" => "Held across a harness switch", "effectKind" => "coordination"}

    case dispatch(ctx, "assign", ctx.main_key, params) do
      {:ok, result} ->
        case result["id"] || get_in(result, ["assignment", "id"]) do
          id when is_binary(id) -> {:ok, id}
          _ -> {:error, "assign answered #{inspect(result)}"}
        end

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  # The packaged CLI, bound to this gateway by its base directory. Nothing the
  # caller's shell says about another install reaches it.
  defp tune_by_cli(ctx, harness, model) do
    inherited =
      for {name, _} <- System.get_env(),
          String.starts_with?(name, ["TIGHTBEAM_", "RELEASE_"]),
          do: {name, nil}

    env =
      Map.merge(Map.new(inherited), %{
        "TIGHTBEAM_BASE_DIR" => ctx.base_dir,
        "TIGHTBEAM_SESSION_DISCOVERY_ROOT" => ctx.base_dir
      })

    args =
      ["tune", "--session", ctx.main_key, "--as-user", ctx.client.user_id] ++
        ["--harness", harness, "--model", model["model"]] ++
        if(effort = tune_effort(model), do: ["--effort", effort], else: [])

    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: ctx.base_dir,
        stderr_to_stdout: true,
        env: Map.to_list(env)
      )

    case JSON.decode(out) do
      {:ok, body} when is_map(body) -> {:ok, body}
      _ -> {:error, {code, out}}
    end
  end

  defp tune_as_chat(ctx, harness, model) do
    params =
      %{"setting" => "set_harness", "harness" => harness, "model" => model["model"]}
      |> then(&if(c = model["context"], do: Map.put(&1, "context", c), else: &1))
      |> then(&if(e = tune_effort(model), do: Map.put(&1, "effort", e), else: &1))

    dispatch(ctx, "tune", ctx.main_key, params)
  end

  # The effort a model row carries, or one the model offers.
  defp tune_effort(%{"effort" => effort}) when is_binary(effort), do: effort

  defp tune_effort(%{"efforts" => [_ | _] = efforts}),
    do: if("medium" in efforts, do: "medium", else: hd(efforts))

  defp tune_effort(_model), do: nil

  # --- J7 helpers -------------------------------------------------------------

  @away_prompt "Count to 10 slowly while I am away."

  # Step 14a: the client's connection is lost while the gateway keeps running.
  # A turn is in flight when it drops, so its reply is produced while nobody is
  # connected; the same client then reconnects with the token it already has.
  defp j7_connection_drop(ctx) do
    # An earlier exchange, so "nothing earlier is lost" has something to lose.
    {ctx, earlier} = observe_turn(ctx, ctx.main_key, "say exactly: BEFORE THE DROP")

    if earlier.error do
      {ctx,
       Scorecard.incomplete(
         "14a",
         "connection drop",
         "the conversation before the drop could not be established: #{earlier.error}",
         journey: "J7"
       )}
    else
      j7_drop_mid_turn(ctx)
    end
  end

  defp j7_drop_mid_turn(ctx) do
    gateway = ctx.gateway
    devices_before = length(Substrate.devices(ctx.base_dir))
    user_id = ctx.client.user_id
    watermark = SimClient.mark(ctx.client)
    {:ok, client, cmid} = SimClient.post(ctx.client, ctx.main_key, @away_prompt)

    case await_post_turn_started(client, watermark, ctx.main_key, cmid, ctx.turn_wait_ms) do
      {:error, reason, client} ->
        {%{ctx | client: client},
         Scorecard.fail(
           "14a",
           "connection drop",
           "no turn started for the post before the drop: #{inspect(reason)}",
           journey: "J7"
         )}

      {:ok, _started, client} ->
        echo = SimClient.find(client, watermark, &echo?(&1, cmid))
        replied_before_drop? = SimClient.find(client, watermark, &reply_to?(&1, cmid)) != nil
        # Every message present at the moment of the drop, the prompt included.
        before_ids =
          ctx.base_dir |> Substrate.messages(ctx.main_key) |> MapSet.new(& &1["id"])

        dropped_at = System.system_time(:millisecond)
        ctx = %{ctx | client: SimClient.drop(client)}

        turn =
          case Substrate.await_turn_terminal(ctx.base_dir, cmid, ctx.turn_wait_ms) do
            {:ok, row} -> row
            {:error, :timeout, row} -> row
          end

        still_up? = LegGateway.ours?(gateway) and LegGateway.ready?(gateway)

        case reconnect(ctx) do
          {:error, reason} ->
            {ctx,
             Scorecard.fail(
               "14a",
               "connection drop",
               "client could not reconnect after its connection dropped: #{inspect(reason)}",
               journey: "J7"
             )}

          {:ok, ctx} ->
            observed = %{
              cmid: cmid,
              turn: turn,
              dropped_at: dropped_at,
              replied_before_drop?: replied_before_drop?,
              prompt_id: echo && SimClient.message(echo)["id"],
              still_up?: still_up?,
              before_ids: before_ids,
              devices_before: devices_before,
              user_id: user_id
            }

            j7_connection_drop_verdict(ctx, observed)
        end
    end
  end

  # The model's answer to the post made before the drop; a stored hook-trust
  # warning (see J5) also replies to it and is not the answer.
  defp away_reply?(row, cmid) do
    row["role"] == "assistant" and row["replyToClientMessageId"] == cmid and
      not (row["sender"] == "tightbeam" and
             String.trim_trailing(row["content"] || "") == @hook_trust_warning)
  end

  defp j7_connection_drop_verdict(ctx, observed) do
    gateway = ctx.gateway
    main = Enum.find(ctx.client.streams || [], &(&1["sessionKey"] == ctx.main_key))
    sync = connected?(ctx.client)

    # Each history response as returned, so a row a response repeats is counted
    # twice; the walk's pages are separate responses.
    pages =
      case SimClient.history_pages(ctx.client, ctx.main_key) do
        {:ok, pages} -> pages
        {:error, _reason} -> []
      end

    replayed_ids = pages |> List.flatten() |> MapSet.new(& &1["id"])
    unreplayed = MapSet.difference(observed.before_ids, replayed_ids)

    page_replies =
      Enum.map(pages, fn page -> Enum.filter(page, &away_reply?(&1, observed.cmid)) end)

    replayed_replies = page_replies |> List.flatten() |> Enum.uniq_by(& &1["id"])
    repeated_in_a_response? = Enum.any?(page_replies, &(length(&1) > 1))

    stored = Substrate.messages(ctx.base_dir, ctx.main_key)
    lost = MapSet.difference(observed.before_ids, MapSet.new(stored, & &1["id"]))

    stored_replies =
      Enum.filter(
        stored,
        &away_reply?(&1, observed.cmid)
      )

    # The next message goes over the new connection; its reply must arrive on
    # that change stream as it is stored, not only be readable afterwards.
    {ctx, next} = observe_turn(ctx, ctx.main_key, "say exactly: BACK ONLINE")
    next_frame = Enum.find(next.frames, &reply_to?(&1, next.client_message_id))

    next_stored =
      next.reply &&
        Enum.find(
          Substrate.messages(ctx.base_dir, ctx.main_key),
          &(&1["id"] == next.reply["id"])
        )

    lag =
      next_frame && next_stored && is_integer(next_stored["timestamp"]) &&
        next_frame["receivedAt"] - next_stored["timestamp"]

    devices_after = length(Substrate.devices(ctx.base_dir))
    same_process? = observed.still_up? and LegGateway.ours?(gateway)
    turn = observed.turn

    row =
      cond do
        observed.replied_before_drop? ->
          Scorecard.incomplete(
            "14a",
            "connection drop",
            "the reply arrived before the connection dropped, so nothing was produced " <>
              "while the client was away",
            journey: "J7"
          )

        not same_process? ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "the gateway (pid #{gateway.os_pid}) was not the same running process after the " <>
              "client's connection dropped",
            journey: "J7"
          )

        is_nil(turn) or turn["status"] != "delivered" ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "the turn running when the connection dropped ended " <>
              "#{inspect(turn && turn["status"])}#{turn_error(turn || %{})}, not delivered",
            journey: "J7"
          )

        is_nil(observed.prompt_id) or not MapSet.member?(observed.before_ids, observed.prompt_id) ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "the post made before the drop was not stored by the time its turn started",
            journey: "J7"
          )

        length(stored_replies) != 1 ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "expected one stored reply to the post, found #{length(stored_replies)}",
            journey: "J7"
          )

        not is_integer(hd(stored_replies)["timestamp"]) or
            hd(stored_replies)["timestamp"] < observed.dropped_at ->
          Scorecard.incomplete(
            "14a",
            "connection drop",
            "the reply was stored before the connection dropped, so nothing was produced " <>
              "while the client was away",
            journey: "J7"
          )

        is_nil(main) or not sync ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "reconnect did not heal: no auth_result/subscription_ready on the change " <>
              "stream, or GET /api/streams without Main",
            journey: "J7"
          )

        ctx.client.user_id != observed.user_id or devices_after != observed.devices_before ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "the reconnect was not the same device: user #{inspect(observed.user_id)} → " <>
              "#{inspect(ctx.client.user_id)}, devices #{observed.devices_before} → " <>
              "#{devices_after}",
            journey: "J7"
          )

        MapSet.size(lost) > 0 ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "message rows present before the drop are GONE after it: " <>
              "#{inspect(Enum.take(lost, 5))}",
            journey: "J7"
          )

        MapSet.size(unreplayed) > 0 ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "history after reconnect did not carry every earlier message — missing " <>
              "#{inspect(Enum.take(unreplayed, 5))}",
            journey: "J7"
          )

        repeated_in_a_response? or length(replayed_replies) != 1 or
            hd(replayed_replies)["id"] != hd(stored_replies)["id"] ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "history after reconnect did not carry the reply produced while disconnected " <>
              "exactly once: #{inspect(Enum.map(page_replies, &length/1))} per response",
            journey: "J7"
          )

        next.error != nil ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "the next post over the new connection was not answered: #{next.error}",
            journey: "J7"
          )

        not is_integer(lag) or lag > @delivery_budget_ms ->
          Scorecard.fail(
            "14a",
            "connection drop",
            "the next reply did not arrive live on the new change stream (lag " <>
              "#{inspect(lag)}ms, budget #{@delivery_budget_ms}ms)",
            journey: "J7"
          )

        true ->
          Scorecard.pass("14a", "connection drop",
            journey: "J7",
            note: "same gateway pid #{gateway.os_pid}; next reply #{lag}ms after it was stored"
          )
      end

    {ctx, row}
  end

  # Step 14: a turn in flight when the gateway is SIGTERMed either drains or is
  # published as failed — never a silent stuck indicator — and the client
  # reconnects onto healed state with its history intact.
  defp j7_drain(ctx) do
    # Row IDENTITY, captured BEFORE the interrupted post. A count taken here and
    # compared afterwards is satisfied by the interrupted turn's own new rows,
    # so losing an older message would be masked by the arithmetic.
    before_ids =
      ctx.base_dir |> Substrate.messages(ctx.main_key) |> MapSet.new(& &1["id"])

    watermark = SimClient.mark(ctx.client)

    {:ok, client, cmid} =
      SimClient.post(ctx.client, ctx.main_key, "Count to 300 slowly, one line per number.")

    {running, client} =
      case await_post_turn_started(client, watermark, ctx.main_key, cmid, ctx.turn_wait_ms) do
        {:ok, frame, client} -> {frame, client}
        {:error, _reason, client} -> {nil, client}
      end

    ctx = %{ctx | client: client}

    if is_nil(running) do
      {ctx,
       Scorecard.fail("14", "restart resilience", "no turn was in flight to interrupt",
         journey: "J7"
       )}
    else
      old_pid = ctx.gateway.os_pid

      case LegGateway.restart(ctx.gateway) do
        {:error, reason} ->
          {ctx,
           Scorecard.fail("14", "restart resilience", "restart failed: #{inspect(reason)}",
             journey: "J7"
           )}

        {:ok, gateway} ->
          ctx = %{ctx | gateway: gateway}

          # The sim client's stand-in for "the app stays running and reconnects
          # by itself": the same client process, same device identity, same
          # token, a fresh change stream.
          case reconnect(ctx) do
            {:error, reason} ->
              {ctx,
               Scorecard.fail(
                 "14",
                 "restart resilience",
                 "client could not reconnect after restart: #{inspect(reason)}",
                 journey: "J7"
               )}

            {:ok, ctx} ->
              j7_drain_verdict(ctx, cmid, old_pid, gateway.os_pid, before_ids)
          end
      end
    end
  end

  defp j7_drain_verdict(ctx, cmid, old_pid, new_pid, before_ids) do
    main = Enum.find(ctx.client.streams || [], &(&1["sessionKey"] == ctx.main_key))
    sync = connected?(ctx.client)

    # Chat rebuilds a stream's timeline after reconnecting from REST history.
    replayed_ids =
      case SimClient.history(ctx.client, ctx.main_key) do
        {:ok, rows} -> MapSet.new(rows, & &1["id"])
        {:error, _reason} -> MapSet.new()
      end

    kept_ids = ctx.base_dir |> Substrate.messages(ctx.main_key) |> MapSet.new(& &1["id"])
    lost = MapSet.difference(before_ids, kept_ids)
    unreplayed = MapSet.difference(before_ids, replayed_ids)

    turn =
      case Substrate.await_turn_terminal(ctx.base_dir, cmid, 120_000) do
        {:ok, row} -> row
        {:error, :timeout, row} -> row
      end

    {ctx, fresh} =
      turn_completes(
        ctx,
        ctx.main_key,
        "say exactly: AFTER RESTART",
        "14b",
        "post-restart turn",
        "J7"
      )

    pointer = Substrate.harness_pointer(ctx.base_dir, ctx.main_key)

    row =
      cond do
        new_pid == old_pid ->
          Scorecard.fail(
            "14",
            "restart resilience",
            "the gateway pid did not change (#{old_pid})",
            journey: "J7"
          )

        is_nil(main) or not sync ->
          Scorecard.fail(
            "14",
            "restart resilience",
            "reconnect did not heal: no auth_result/subscription_ready on the change " <>
              "stream, or GET /api/streams without Main",
            journey: "J7"
          )

        MapSet.size(lost) > 0 ->
          Scorecard.fail(
            "14",
            "restart resilience",
            "message rows present before the restart are GONE after it: " <>
              "#{inspect(Enum.take(lost, 5))}",
            journey: "J7"
          )

        MapSet.size(before_ids) > 0 and MapSet.size(unreplayed) > 0 ->
          Scorecard.fail(
            "14",
            "restart resilience",
            "history after reconnect did not carry the full transcript — missing " <>
              "#{inspect(Enum.take(unreplayed, 5))}",
            journey: "J7"
          )

        is_nil(pointer) or pointer["reason"] != "loaded" ->
          Scorecard.fail(
            "14",
            "restart resilience",
            "the harness session was not re-adopted: pointer reason is " <>
              "#{inspect(pointer && pointer["reason"])}, expected \"loaded\" (a `fallback` " <>
              "means the model lost its context across the restart)",
            journey: "J7"
          )

        is_nil(turn) ->
          Scorecard.fail("14", "restart resilience", "the interrupted turn left no row",
            journey: "J7"
          )

        turn["status"] not in ~w(delivered failed failed_unknown) ->
          Scorecard.fail(
            "14",
            "restart resilience",
            "the interrupted turn is #{turn["status"]} after the restart — a stuck indicator with " <>
              "no terminal state is the exact failure this step forbids",
            journey: "J7"
          )

        fresh.status != :pass ->
          Scorecard.fail(
            "14",
            "restart resilience",
            "a fresh post after the restart did not complete: #{fresh.note}",
            journey: "J7"
          )

        true ->
          Scorecard.pass("14", "restart resilience",
            journey: "J7",
            note:
              "pid #{old_pid} → #{new_pid}; interrupted turn #{turn["status"]}; " <>
                "harness pointer #{inspect(pointer && pointer["reason"])}"
          )
      end

    {ctx, row}
  end

  # Step 15: a staged human post survives restart and is included in the next
  # ready-time carrier without being re-sent.
  defp j7_queue_survival(ctx) do
    {:ok, client, first} =
      SimClient.post(ctx.client, ctx.main_key, "Count to 200 slowly, one line per number.")

    first_running = await_turn_running(ctx.base_dir, first, 60_000)

    if is_nil(first_running) or first_running["status"] != "running" do
      {ctx,
       Scorecard.incomplete(
         "15",
         "restart queue survival",
         "ONE did not reach `running` before the second post, so this setup cannot prove " <>
           "that a staged post survived behind active work",
         journey: "J7"
       )}
    else
      {:ok, client, second} = SimClient.post(client, ctx.main_key, "say exactly: SURVIVED")
      ctx = %{ctx | client: client}

      case await_post_admission(ctx.base_dir, ctx.main_key, second, 60_000) do
        {:error, observation} ->
          {ctx,
           Scorecard.fail(
             "15",
             "restart queue survival",
             "the second post had no persisted history row or direct/staged delivery path: " <>
               inspect(observation),
             journey: "J7"
           )}

        {:ok, admission} ->
          j7_restart_staged_post(ctx, first, second, admission)
      end
    end
  end

  defp j7_restart_staged_post(ctx, first, second, admission) do
    second_history = List.first(admission.history_rows)
    first_before_restart = Substrate.turn_for_client_message(ctx.base_dir, first)

    first_busy_at_acceptance? =
      is_map(first_before_restart) and
        (is_nil(first_before_restart["endedAt"]) or
           first_before_restart["endedAt"] > second_history["timestamp"])

    # A post queued behind a running turn is, until its batch is released, one
    # pending source wake carrying the post's identity. The batch and its
    # membership are created only at release, together with the carrier turn,
    # so before the restart there is no membership to read.
    source = List.first(admission.queued_sources)

    stage_pending? =
      length(admission.queued_sources) == 1 and is_nil(admission.direct_turn) and
        admission.staged_members == [] and source["state"] == "pending" and
        is_nil(source["deliveredTurnSeq"]) and source["deviceId"] == ctx.client.device_id

    cond do
      not first_busy_at_acceptance? ->
        {ctx,
         Scorecard.incomplete(
           "15",
           "restart queue survival",
           "ONE reached a terminal state before TWO was accepted, so the required " <>
             "running-behind setup did not occur",
           journey: "J7"
         )}

      admission.direct_turn != nil ->
        {ctx,
         Scorecard.fail(
           "15",
           "restart queue survival",
           "TWO received its own turn while ONE was still active instead of a staged " <>
             "batch membership",
           journey: "J7"
         )}

      not stage_pending? ->
        {ctx,
         Scorecard.fail(
           "15",
           "restart queue survival",
           "TWO was not exactly one pending queued post (source wake, no batch yet) " <>
             "before restart: " <>
             inspect(%{
               queued_sources: admission.queued_sources,
               staged_members: admission.staged_members
             }),
           journey: "J7"
         )}

      true ->
        j7_restart_and_verify_staged_post(ctx, first, second, second_history, source)
    end
  end

  defp j7_restart_and_verify_staged_post(ctx, first, second, original_history, original_source) do
    first_before_signal = Substrate.turn_for_client_message(ctx.base_dir, first)

    if is_nil(first_before_signal) or
         first_before_signal["status"] not in ["queued", "running"] or
         not is_nil(first_before_signal["endedAt"]) do
      {ctx,
       Scorecard.incomplete(
         "15",
         "restart queue survival",
         "ONE completed before restart began, so the action did not restart with work still active",
         journey: "J7"
       )}
    else
      # Recovery may create the carrier before the restarted HTTP listener answers.
      restart_started_at = System.system_time(:millisecond)

      case LegGateway.restart(ctx.gateway) do
        {:error, reason} ->
          {ctx,
           Scorecard.fail("15", "restart queue survival", "restart failed: #{inspect(reason)}",
             journey: "J7"
           )}

        {:ok, gateway} ->
          ctx = %{ctx | gateway: gateway}

          case reconnect(ctx) do
            {:error, reason} ->
              {ctx,
               Scorecard.fail(
                 "15",
                 "restart queue survival",
                 "client could not reconnect: #{inspect(reason)}",
                 journey: "J7"
               )}

            {:ok, ctx} ->
              {observations, timed_out?} =
                await_post_paths(ctx.base_dir, ctx.main_key, [second], ctx.turn_wait_ms)

              # A batch counts as delivered once its carrier turn is handed to
              # the lane; the carrier turn itself may still be running.
              observations =
                if timed_out?,
                  do: observations,
                  else:
                    Map.update!(
                      observations,
                      second,
                      &await_carrier_settled(
                        ctx.base_dir,
                        ctx.main_key,
                        second,
                        &1,
                        ctx.turn_wait_ms
                      )
                    )

              client = SimClient.settle(ctx.client, ctx.settle_ms)
              ctx = %{ctx | client: client}
              observation = observations[second]
              history = List.first(observation.history_rows)
              member = List.first(observation.staged_members)
              first_after_restart = Substrate.turn_for_client_message(ctx.base_dir, first)
              frames = SimClient.frames(ctx.client)

              replayed_history =
                case SimClient.history(ctx.client, ctx.main_key) do
                  {:ok, rows} ->
                    Enum.filter(rows, &(&1["role"] == "user" and &1["clientMessageId"] == second))

                  {:error, _reason} ->
                    []
                end

              staged_replies = Enum.filter(frames, &reply_to?(&1, second))

              row =
                cond do
                  timed_out? ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "TWO's staged carrier path did not reach a terminal state after restart",
                      journey: "J7"
                    )

                  length(observation.history_rows) != 1 ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "TWO's identified user history row did not survive exactly once",
                      journey: "J7"
                    )

                  history["id"] != original_history["id"] or
                      history["seq"] != original_history["seq"] ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "TWO's original history row identity or stream position changed across restart",
                      journey: "J7"
                    )

                  length(observation.staged_members) != 1 or observation.direct_turn != nil ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "TWO no longer has exactly one staged membership and no own turn",
                      journey: "J7"
                    )

                  history["deviceId"] != ctx.client.device_id or
                    member["deviceId"] != history["deviceId"] or
                    member["clientMessageId"] != second or
                    member["historyClientMessageId"] != second or
                    member["historyMessageId"] != history["id"] or
                      member["sourceWakeId"] != original_source["wakeId"] ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "TWO's identified history row did not survive with its original device " <>
                        "and clientMessageId",
                      journey: "J7"
                    )

                  member["memberState"] != "included" or member["batchState"] != "delivered" or
                    member["carrierTurnSeq"] == nil or member["carrierStatus"] != "delivered" or
                      member["carrierIsBatchCarrier"] != 1 ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "TWO's membership did not reach one delivered batch-carrier turn",
                      journey: "J7"
                    )

                  not is_integer(member["carrierCreatedAt"]) or
                      member["carrierCreatedAt"] <= restart_started_at ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "the carrier turn was created before the restart began",
                      journey: "J7"
                    )

                  length(replayed_history) != 1 or
                      List.first(replayed_history)["id"] != history["id"] ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "history after reconnect did not return TWO's same identified user row once",
                      journey: "J7"
                    )

                  staged_replies != [] ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "TWO received a post-specific assistant reply despite using a batch carrier",
                      journey: "J7"
                    )

                  is_nil(first_after_restart) or
                      first_after_restart["status"] not in @terminal_turn_statuses ->
                    Scorecard.fail(
                      "15",
                      "restart queue survival",
                      "ONE did not reach a terminal state after restart",
                      journey: "J7"
                    )

                  true ->
                    Scorecard.pass("15", "restart queue survival", journey: "J7")
                end

              {ctx, row}
          end
      end
    end
  end

  defp await_turn_running(base_dir, client_message_id, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_turn_running(base_dir, client_message_id, deadline, nil)
  end

  defp poll_turn_running(base_dir, client_message_id, deadline, last) do
    row = Substrate.turn_for_client_message(base_dir, client_message_id)

    cond do
      is_map(row) and row["status"] == "running" ->
        row

      is_map(row) and row["status"] in @terminal_turn_statuses ->
        row

      System.monotonic_time(:millisecond) >= deadline ->
        row || last

      true ->
        Process.sleep(200)
        poll_turn_running(base_dir, client_message_id, deadline, row || last)
    end
  end

  # --- J8 helpers -------------------------------------------------------------

  defp j8_immediate_wake(ctx) do
    watermark = SimClient.mark(ctx.client)

    case wake(ctx, %{"prompt" => "reply with exactly: WAKE OK"}) do
      {:error, reason} ->
        {ctx,
         Scorecard.fail("16", "wakes", "wake dispatch failed: #{inspect(reason)}", journey: "J8")}

      {:ok, result} ->
        j8_verdict(ctx, watermark, wake_id(result), "16", "wakes", ctx.turn_wait_ms)
    end
  end

  # One correlation chain, from the DISPATCHED wakeId to the reply, with no step
  # that accepts "some sender-tagged message" or "some wake-bearing row". Two
  # wakes in flight (J8 dispatches an immediate and a scheduled one) would
  # otherwise let the evidence for one vouch for the other. The waits below only
  # decide when to stop reading; `wake_oracle_error/1` decides what held.
  defp j8_verdict(ctx, watermark, wake_id, step, label, timeout_ms) do
    turn = wake_id && Substrate.await_wake_turn(ctx.base_dir, wake_id, timeout_ms)
    message_id = turn && turn["messageId"]

    {stamped, client} =
      if message_id do
        await_frame(
          ctx.client,
          watermark,
          &(SimClient.message(&1)["role"] == "user" and
              SimClient.message(&1)["id"] == message_id and
              is_binary(SimClient.message(&1)["sender"])),
          60_000
        )
      else
        {nil, ctx.client}
      end

    {reply, client} =
      if stamped do
        await_frame(
          client,
          watermark,
          &(assistant_reply?(&1) and SimClient.message(&1)["replyToMessageId"] == message_id),
          timeout_ms
        )
      else
        {nil, client}
      end

    ctx = %{ctx | client: client}

    row =
      case wake_oracle_error(%{
             wake_id: wake_id,
             turn: turn,
             message_id: message_id,
             stamped: stamped,
             reply: reply
           }) do
        nil -> Scorecard.pass(step, label, journey: "J8")
        error -> Scorecard.fail(step, label, error, journey: "J8")
      end

    {ctx, row}
  end

  @doc """
  The J8 oracle: did the substrate carry the DISPATCHED wake all the way into a
  delivered turn?

  Every leg correlates on identity, never on "some wake-bearing row": the turn
  row carries the wakeId that was dispatched (or, when the wake was delivered
  in a notice batch, the dispatched wake's own row records that turn as its
  delivery), that turn names the message it
  delivered, that message arrived sender-tagged (provenance from the `sender`
  field, not text parsing), a reply correlated to that message, and the turn
  reached `delivered`.

  WHAT IS NOT HERE: the reply's CONTENT. Whether the agent obeyed the prompt's
  instruction is agent EFFECTIVENESS, which evals own; e2e tests substrate
  FUNCTIONALITY (the operator, 2026-07-26, after run a888f9b row 16 failed the claude
  leg on reply text while every substrate oracle held). A competent agent that
  answers the wake differently must still pass every leg above.

  `observed` keys: `:wake_id` (as dispatched), `:turn`, `:message_id`,
  `:stamped` (the sender-tagged frame), `:reply`.
  """
  @spec wake_oracle_error(map()) :: String.t() | nil
  def wake_oracle_error(observed) do
    turn = observed.turn

    cond do
      is_nil(observed.wake_id) ->
        "the wake dispatch returned no wakeId"

      is_nil(turn) ->
        "no turn row was ever created for wake #{observed.wake_id}"

      turn["wakeId"] != observed.wake_id and turn["deliveredWakeId"] != observed.wake_id ->
        "turn row carries wakeId #{inspect(turn["wakeId"])}, " <>
          "not the dispatched #{inspect(observed.wake_id)}"

      is_nil(observed.message_id) ->
        "the wake's turn row names no delivered message"

      is_nil(observed.stamped) ->
        "the wake's own message #{observed.message_id} never arrived as a " <>
          "sender-tagged message in Main"

      is_nil(observed.reply) ->
        "no assistant reply correlated to the wake's message"

      turn["status"] != "delivered" ->
        "the wake's turn row is #{turn["status"]}#{turn_error(turn)}"

      true ->
        nil
    end
  end

  defp wake_id(result) when is_map(result),
    do: result["wakeId"] || get_in(result, ["result", "wakeId"])

  defp wake_id(_), do: nil

  # The scheduled variant: the row is visible BEFORE it fires, then it fires.
  defp j8_delayed_wake(ctx) do
    delay_ms = 15_000
    watermark = SimClient.mark(ctx.client)

    case wake(ctx, %{"prompt" => "reply with exactly: LATER OK", "afterMs" => delay_ms}) do
      {:error, reason} ->
        {ctx,
         Scorecard.fail(
           "16b",
           "scheduled wake",
           "scheduled wake dispatch failed: #{inspect(reason)}",
           journey: "J8"
         )}

      {:ok, result} ->
        id = wake_id(result)
        # Read pending BEFORE waiting: the row must be visible while it is still
        # scheduled, which is the half of step 16 a fired-only check misses.
        pending? = id && Enum.any?(Substrate.pending_wakes(ctx.base_dir), &(&1["wakeId"] == id))

        if pending? do
          # Same single chain as the immediate variant, keyed on THIS wakeId, so
          # the immediate wake's delivery cannot stand in for the scheduled one.
          j8_verdict(
            ctx,
            watermark,
            id,
            "16b",
            "scheduled wake",
            delay_ms + ctx.turn_wait_ms
          )
        else
          {ctx,
           Scorecard.fail(
             "16b",
             "scheduled wake",
             "wake #{inspect(id)} was not listed as pending before firing (pending: " <>
               "#{inspect(Enum.map(Substrate.pending_wakes(ctx.base_dir), & &1["wakeId"]))})",
             journey: "J8"
           )}
        end
    end
  end

  # The ⌥ CLI path expressed over the gateway's own facade: /agent/dispatch with
  # the org cliToken, which is what `tb wake` posts.
  defp wake(ctx, params), do: dispatch(ctx, "wake", ctx.main_key, params)

  # `/agent/dispatch` as the client's user, on `session_key` when the verb
  # takes one.
  defp dispatch(ctx, verb, session_key, params) do
    with {:ok, token} <- Substrate.cli_token(ctx.base_dir) do
      body = %{"verb" => verb, "asUser" => ctx.client.user_id, "params" => params}
      body = if session_key, do: Map.put(body, "sessionKey", session_key), else: body

      case SimClient.post_json_as(ctx.client, token, "/agent/dispatch", body) do
        {200, response} -> {:ok, response["result"] || response}
        {status, response} -> {:error, {status, response}}
      end
    end
  end

  defp reconnect(ctx) do
    case SimClient.reconnect(ctx.client) do
      {:ok, client} -> {:ok, %{ctx | client: client}}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- J1 helpers -------------------------------------------------------------

  # The v1 block's keys. Nothing else rides on it: no OS receipt, execution
  # join or work-plan match is part of this block.
  @activity_keys ~w(v mapping phase reportedStatus termination covers omitted observedAt)
  @activity_mappings %{"codex" => "codex-acp@2.18.0", "claude" => "claude-agent-acp@0.120.1"}

  # Step 4c: what the leg's pinned ACP adapter reported for step 4's tool call,
  # read back from the stored turn events and the change stream. Only the
  # structured block is read, never the tool's title, command or output.
  defp j1_tool_activity(ctx, result) do
    turn = result.turn || %{}
    harness = turn["harness"]
    seq = turn["seq"]

    error =
      cond do
        result.error ->
          "step 4's turn did not complete: #{result.error}"

        not is_integer(seq) ->
          "step 4's turn row has no seq: #{inspect(turn)}"

        not is_binary(harness) ->
          "step 4's turn row names no harness: #{inspect(turn)}"

        true ->
          tool_activity_error(ctx, result, harness, seq)
      end

    row =
      case error do
        nil ->
          Scorecard.pass("4c", "tool activity", journey: "J1")

        {:not_applicable, reason} ->
          Scorecard.manual("4c", "tool activity", reason, journey: "J1")

        error ->
          Scorecard.fail("4c", "tool activity", error, journey: "J1")
      end

    {ctx, row}
  end

  defp tool_activity_error(ctx, result, harness, seq) do
    path = "/api/sessions/#{URI.encode(ctx.main_key, &URI.char_unreserved?/1)}/turn-events"

    case SimClient.get(ctx.client, path, turnSeq: seq) do
      {200, %{"items" => items}} when is_list(items) ->
        tools = Enum.filter(items, &(&1["kind"] in ["tool.started", "tool.ended"]))
        others = items -- tools

        recorded =
          result.frames
          |> Enum.map(&SimClient.notice(&1, "tool_call.event_recorded"))
          |> Enum.filter(&(is_map(&1) and &1["sessionKey"] == ctx.main_key))

        notices = Map.new(recorded, &{&1["id"], &1})

        mapped? = Map.has_key?(@activity_mappings, harness)

        cond do
          bad = Enum.find(others, &Map.has_key?(&1, "activity")) ->
            "a non-tool turn event carries activity: #{inspect(bad)}"

          tools == [] and mapped? ->
            "no tool turn events for turn #{seq}: #{inspect(items)}"

          # Only the codex and claude adapters have a mapping; a leg on any
          # other harness that recorded no tool event has nothing to check.
          tools == [] ->
            {:not_applicable,
             "not applicable: #{harness} has no activity mapping and recorded no tool event " <>
               "for turn #{seq}"}

          mapped? ->
            Enum.find_value(tools, &tool_event_error(ctx, path, &1, seq, harness, notices)) ||
              commit_error(tools, recorded) || ended_error(tools, harness)

          true ->
            Enum.find_value(tools, &unmapped_event_error(ctx, path, &1, seq, harness, notices)) ||
              commit_error(tools, recorded)
        end

      other ->
        "GET #{path}?turnSeq=#{seq} → #{inspect(other)}"
    end
  end

  defp tool_event_error(ctx, path, event, seq, harness, notices) do
    activity = event["activity"]
    tool_call = event["toolCall"] || %{}
    phase = if event["kind"] == "tool.started", do: "started", else: "ended"
    execute? = harness == "codex" and phase == "ended" and tool_call["kind"] == "execute"
    mapping = @activity_mappings[harness] <> if(execute?, do: "/execute", else: "/tool")
    covers = if execute?, do: ["reportedStatus", "termination"], else: ["reportedStatus"]
    observed = if phase == "started", do: tool_call["startedAt"], else: tool_call["endedAt"]

    cond do
      not bound?(ctx, event, seq) ->
        "tool event is not bound to Main, turn #{seq} and its own call: #{inspect(event)}"

      not is_map(activity) ->
        "#{event["kind"]} on #{harness} carries no activity block: #{inspect(event)}"

      Enum.sort(Map.keys(activity)) != Enum.sort(@activity_keys) ->
        "activity keys are not the v1 set: #{inspect(activity)}"

      activity["v"] != 1 or activity["mapping"] != mapping or activity["phase"] != phase or
          activity["covers"] != covers ->
        "activity does not match #{mapping} for #{event["kind"]}: #{inspect(activity)}"

      activity["reportedStatus"] not in [nil | ~w(pending in_progress completed failed)] ->
        "activity reports a status outside ACP's: #{inspect(activity)}"

      # A covered field the adapter did not supply is named, never filled in.
      activity["omitted"] != Enum.filter(covers, &is_nil(activity[&1])) ->
        "omitted does not name exactly the missing covered fields: #{inspect(activity)}"

      not execute? and not is_nil(activity["termination"]) ->
        "termination reported where #{mapping} maps none: #{inspect(activity)}"

      execute? and not exit_or_nil?(activity["termination"]) ->
        "termination is not an integer exit: #{inspect(activity)}"

      not is_integer(observed) or activity["observedAt"] != observed ->
        "observedAt is not the call's #{phase} time #{inspect(observed)}: #{inspect(activity)}"

      notice_error(Map.get(notices, event["id"]), event) ->
        "the tool_call.event_recorded notice differs from the stored event: " <>
          inspect(Map.get(notices, event["id"]))

      true ->
        detail_error(ctx, path, event)
    end
  end

  # An unmapped adapter's tool events carry no block anywhere they are read.
  defp unmapped_event_error(ctx, path, event, seq, harness, notices) do
    notice = Map.get(notices, event["id"])

    cond do
      not bound?(ctx, event, seq) ->
        "tool event is not bound to Main, turn #{seq} and its own call: #{inspect(event)}"

      Map.has_key?(event, "activity") ->
        "#{harness} has no activity mapping but its #{event["kind"]} carries one: " <>
          inspect(event)

      notice_error(notice, event) or Map.has_key?(notice, "activity") ->
        "the tool_call.event_recorded notice differs from the stored event: #{inspect(notice)}"

      true ->
        detail_error(ctx, path, event)
    end
  end

  defp bound?(ctx, event, seq) do
    event["sessionKey"] == ctx.main_key and event["turnSeq"] == seq and
      is_binary(event["toolCallId"]) and event["toolCallId"] == (event["toolCall"] || %{})["id"]
  end

  defp detail_error(ctx, path, event) do
    detail = path <> "/" <> URI.encode(event["id"], &URI.char_unreserved?/1)

    case SimClient.get(ctx.client, detail) do
      {200, %{"item" => ^event}} -> nil
      other -> "turn-event detail differs from the collection item: #{inspect(other)}"
    end
  end

  defp exit_or_nil?(nil), do: true

  defp exit_or_nil?(%{"kind" => "exit", "exitCode" => code} = termination),
    do: is_integer(code) and map_size(termination) == 2

  defp exit_or_nil?(_termination), do: false

  # The notice is the same committed event: same binding and the same block.
  defp notice_error(nil, _event), do: true

  defp notice_error(notice, event) do
    Map.take(notice, ~w(id sessionKey turnSeq kind toolCallId activity)) !=
      Map.take(event, ~w(id sessionKey turnSeq kind toolCallId activity))
  end

  # A work item plan that selects a call's reported outcome is re-read when
  # the call's tool.ended commits, so each call commits exactly one end: alone
  # when the adapter's first notification is already terminal, or after one
  # start when a started call ends. Each committed event is announced once
  # during its own turn; a repeated notification or a later turn re-ends
  # nothing. The collection is in commit order.
  defp commit_error(tools, recorded) do
    announced = Enum.frequencies_by(recorded, & &1["id"])

    tools
    |> Enum.group_by(& &1["toolCallId"])
    |> Enum.find_value(fn {call, events} ->
      kinds = Enum.map(events, & &1["kind"])

      cond do
        kinds not in [["tool.ended"], ["tool.started", "tool.ended"]] ->
          "tool call #{call} did not commit exactly one end after at most one start: " <>
            inspect(kinds)

        twice = Enum.find(events, &(Map.get(announced, &1["id"]) != 1)) ->
          "tool_call.event_recorded for #{twice["id"]} arrived " <>
            "#{Map.get(announced, twice["id"], 0)} times, not once"

        true ->
          nil
      end
    end)
  end

  # The call ended as the adapter reported it, and on codex the shell call was
  # reported as an execute tool whose exit code (uname's 0) was read.
  defp ended_error(tools, harness) do
    ended = Enum.filter(tools, &(&1["kind"] == "tool.ended"))
    exit_zero = %{"kind" => "exit", "exitCode" => 0}

    cond do
      not Enum.any?(ended, &(&1["activity"]["reportedStatus"] == "completed")) ->
        "no tool.ended block reports completed: #{inspect(ended)}"

      harness == "codex" and
          not Enum.any?(ended, &(&1["activity"]["termination"] == exit_zero)) ->
        "no codex tool.ended block reports uname's exit code 0: #{inspect(ended)}"

      true ->
        nil
    end
  end

  # Step 4b: a person sends an image and a text file in one message. Only an
  # agent that was given the file can report the one-time text inside it.
  defp j1_files(ctx) do
    nonce = "note-#{System.unique_integer([:positive])}-#{System.os_time()}"
    sent = [{"e2e-red.png", "image/png", @image}, {"e2e-note.txt", "text/plain", nonce <> "\n"}]

    uploads =
      Enum.map(sent, fn {name, type, bytes} -> SimClient.upload(ctx.client, name, type, bytes) end)

    if Enum.all?(uploads, &match?({:ok, _}, &1)) do
      attachments = Enum.map(uploads, &elem(&1, 1))

      prompt =
        "I attached a picture and a file. Read the attached file e2e-note.txt and reply with " <>
          "exactly its contents and nothing else."

      {ctx, result} = observe_turn(ctx, ctx.main_key, prompt, attachments)
      error = result.error || j1_files_error(ctx, result, nonce, sent, attachments)

      if error,
        do: {ctx, Scorecard.fail("4b", "image and file", error, journey: "J1")},
        else: {ctx, Scorecard.pass("4b", "image and file", journey: "J1")}
    else
      {ctx,
       Scorecard.fail("4b", "image and file", "upload refused: #{inspect(uploads)}",
         journey: "J1"
       )}
    end
  end

  defp j1_files_error(ctx, result, nonce, sent, attachments) do
    cmid = result.client_message_id
    ids = Enum.map(attachments, & &1["assetId"])
    echo = result.frames |> Enum.find(&echo?(&1, cmid)) |> SimClient.message()
    {:ok, history} = SimClient.history(ctx.client, ctx.main_key)
    listed = Enum.find(history, &(&1["clientMessageId"] == cmid))["attachments"]
    stored = Substrate.attachments(ctx.base_dir, cmid)
    delivered = Substrate.attachment_outcomes(ctx.base_dir, cmid)

    # What the person downloads is the file history lists, not the one sent.
    downloads =
      for {file, {_name, type, bytes}} <- Enum.zip(listed, sent),
          got = SimClient.download(ctx.client, file["assetId"]),
          got != {:ok, type, bytes},
          do: {file["filename"], got}

    cond do
      Enum.map(attachments, & &1["size"]) !=
          Enum.map(sent, fn {_, _, bytes} -> byte_size(bytes) end) ->
        "the upload reported sizes #{inspect(Enum.map(attachments, & &1["size"]))}, not the bytes sent #{inspect(Enum.map(sent, fn {_, _, bytes} -> byte_size(bytes) end))}"

      Enum.map(echo["attachments"], & &1["assetId"]) != ids ->
        "the echo names #{inspect(echo["attachments"])}, not the files sent"

      not String.contains?(result.reply_text || "", nonce) ->
        "the agent did not report the file's contents: #{inspect(result.reply_text)}"

      Enum.map(listed, &{&1["assetId"], &1["filename"], &1["delivery"]["outcome"]}) !=
          Enum.map(attachments, &{&1["assetId"], &1["filename"], "delivered"}) ->
        "history lists #{inspect(listed)}"

      Enum.map(stored, & &1["assetId"]) != ids ->
        "the message row holds #{inspect(stored)}"

      delivered != Map.new(ids, &{&1, "delivered"}) ->
        "the stored delivery results are #{inspect(delivered)}"

      downloads != [] ->
        "downloads differ from what was sent: #{inspect(downloads)}"

      true ->
        nil
    end
  end

  # --- J2 helpers -------------------------------------------------------------

  # Step 5b: two people in one chat. The chat belongs to the second person,
  # who is not an admin, and the admin posts in it too.
  defp j2_two_people(ctx) do
    case j2_second_person(ctx) do
      {:ok, second} ->
        try do
          j2_shared_chat(ctx, second)
        after
          SimClient.disconnect(second)
        end

      {:error, reason} ->
        {ctx, j2_people_fail(reason)}
    end
  end

  defp j2_second_person(ctx) do
    device = "sim-second-#{System.unique_integer([:positive])}"
    pair = fn -> SimClient.pair(ctx.host, ctx.port, device_id: device, claimed_name: "Robin") end

    with {:pending, {:error, "pair_pending"}} <- {:pending, pair.()},
         {:approve, {:ok, _}} <-
           {:approve, dispatch(ctx, "approve-device", nil, %{"deviceId" => device})},
         {:pair, {:ok, %{token: token}}} <- {:pair, pair.()},
         {:connect, {:ok, second}} <-
           {:connect,
            SimClient.connect(ctx.host, ctx.port, token,
              device_id: device,
              cli_token: ctx.client.cli_token
            )} do
      row = Enum.find(Substrate.devices(ctx.base_dir), &(&1["deviceId"] == device))

      if second.user_id != ctx.client.user_id and not second.is_admin and
           row["status"] == "allowlisted" and row["userId"] == second.user_id do
        {:ok, second}
      else
        SimClient.disconnect(second)

        {:error,
         "the second device enrolled as #{inspect({second.user_id, second.is_admin, row})}"}
      end
    else
      {step, other} -> {:error, "the second person's #{step} answered #{inspect(other)}"}
    end
  end

  defp j2_shared_chat(ctx, second) do
    {status, created} =
      SimClient.post_json(second, "/api/streams", %{
        "displayName" => "Shared",
        "idempotencyKey" => "client-e2e-shared-#{System.unique_integer([:positive])}"
      })

    case get_in(created, ["stream", "sessionKey"]) do
      key when is_binary(key) ->
        marks = {SimClient.mark(ctx.client), SimClient.mark(second)}

        # Chat sends the name each person set on their own device.
        first = SimClient.named(ctx.client, "Alex")
        second = SimClient.named(second, "Robin")
        texts = ["Reply with exactly: HELLO ALEX", "Reply with exactly: HELLO ROBIN"]
        [first_text, second_text] = texts
        {%{client: first}, first_post} = observe_turn(%{ctx | client: first}, key, first_text)
        {%{client: second}, second_post} = observe_turn(%{ctx | client: second}, key, second_text)

        first = SimClient.settle(first, ctx.settle_ms)
        ctx = %{ctx | client: SimClient.named(first, nil)}

        error =
          first_post.error || second_post.error ||
            j2_people_error(ctx, second, key, marks, Enum.zip([first_post, second_post], texts))

        if error,
          do: {ctx, j2_people_fail(error)},
          else: {ctx, Scorecard.pass("5b", "two people", journey: "J2")}

      _ ->
        {ctx, j2_people_fail("the second person's POST /api/streams → #{status}")}
    end
  end

  defp j2_people_error(ctx, second, key, {first_mark, second_mark}, posts) do
    first = ctx.client
    {:ok, first_history} = SimClient.history(first, key)
    {:ok, second_history} = SimClient.history(second, key)
    people = [{"user:" <> first.user_id, "Alex"}, {"user:" <> second.user_id, "Robin"}]

    # Each post with its sender, the name Chat shows and its text, then the
    # reply its own sender received.
    expected =
      for {{post, text}, {sender, name}} <- Enum.zip(posts, people),
          cmid = post.client_message_id,
          echo = post.frames |> Enum.find(&echo?(&1, cmid)) |> SimClient.message(),
          part <- [
            {:post, cmid, echo["id"], sender, name, text},
            {:reply, cmid, post.reply["id"], post.reply["content"]}
          ],
          do: part

    cmids = Enum.map(posts, fn {post, _text} -> post.client_message_id end)
    replies = Enum.map(posts, fn {post, _text} -> post.reply["content"] end)

    live = fn client, mark ->
      client |> SimClient.frames_since(mark) |> Enum.map(&SimClient.message/1)
    end

    views = [
      {"the first person's live messages", live.(first, first_mark)},
      {"the second person's live messages", live.(second, second_mark)},
      {"the first person's history", first_history},
      {"the second person's history", second_history},
      {"the message rows", Substrate.messages(ctx.base_dir, key)}
    ]

    if "" in replies or Enum.uniq(replies) != replies do
      "the two replies cannot be told apart: #{inspect(replies)}"
    else
      Enum.find_value(views, fn {name, messages} ->
        seen = messages |> Enum.flat_map(&conversation_part(&1, cmids)) |> Enum.uniq()
        if seen != expected, do: "#{name} are #{inspect(seen)}, expected #{inspect(expected)}"
      end)
    end
  end

  # A post or reply of these posts' conversation, as `expected` above lists it.
  defp conversation_part(%{"role" => "user", "clientMessageId" => cmid} = message, cmids) do
    name = message["submitter"]["displayName"]

    if cmid in cmids,
      do: [{:post, cmid, message["id"], message["sender"], name, message["content"]}],
      else: []
  end

  defp conversation_part(
         %{"role" => "assistant", "replyToClientMessageId" => cmid} = message,
         cmids
       ),
       do: if(cmid in cmids, do: [{:reply, cmid, message["id"], message["content"]}], else: [])

  defp conversation_part(_message, _cmids), do: []

  defp j2_people_fail(reason), do: Scorecard.fail("5b", "two people", reason, journey: "J2")

  defp j2_create(ctx, watermark, session_key) do
    {live, client} =
      case SimClient.await(
             ctx.client,
             watermark,
             &(SimClient.notice(&1, "session.spawned")["sessionKey"] == session_key),
             15_000
           ) do
        {:ok, frame, client} -> {frame, client}
        {:error, _reason, client} -> {nil, client}
      end

    ctx = %{ctx | client: client}
    {ctx, result} = observe_turn(ctx, session_key, "say exactly: SMOKE B READY")
    row = Substrate.session(ctx.base_dir, session_key)

    cond do
      is_nil(live) ->
        {ctx,
         Scorecard.fail(
           "5",
           "create stream",
           "no live session.spawned notice (client had to reconnect to see it)",
           journey: "J2"
         )}

      result.error ->
        {ctx,
         Scorecard.fail("5", "create stream", "post in the new stream: #{result.error}",
           journey: "J2"
         )}

      is_nil(row) ->
        {ctx,
         Scorecard.fail("5", "create stream", "no sessions row for #{session_key}", journey: "J2")}

      row["origin"] != "user:#{ctx.client.user_id}" ->
        {ctx,
         Scorecard.fail("5", "create stream", "origin was #{inspect(row["origin"])}",
           journey: "J2"
         )}

      true ->
        {ctx, Scorecard.pass("5", "create stream", journey: "J2")}
    end
  end

  defp j2_rename(ctx, session_key) do
    watermark = SimClient.mark(ctx.client)
    renamed = "Smoke Renamed"

    {status, _body} =
      SimClient.patch_json(ctx.client, "/api/streams/#{URI.encode_www_form(session_key)}", %{
        "displayName" => renamed
      })

    {frame, client} =
      case SimClient.await(
             ctx.client,
             watermark,
             &(SimClient.notice(&1, "session.updated")["sessionKey"] == session_key and
                 SimClient.notice(&1, "session.updated")["displayName"] == renamed),
             15_000
           ) do
        {:ok, frame, client} -> {frame, client}
        {:error, _reason, client} -> {nil, client}
      end

    ctx = %{ctx | client: client}
    row = Substrate.session(ctx.base_dir, session_key)

    cond do
      status != 200 ->
        {ctx, Scorecard.fail("6", "rename stream", "PATCH → #{status}", journey: "J2")}

      is_nil(frame) ->
        {ctx,
         Scorecard.fail(
           "6",
           "rename stream",
           "no live session.updated notice carrying the new displayName (last seen: " <>
             "#{inspect(last_display_name(ctx.client, watermark, session_key))})",
           journey: "J2"
         )}

      row["displayName"] != renamed ->
        {ctx,
         Scorecard.fail(
           "6",
           "rename stream",
           "sessions.displayName is #{inspect(row["displayName"])}",
           journey: "J2"
         )}

      true ->
        {ctx, Scorecard.pass("6", "rename stream", journey: "J2")}
    end
  end

  defp j2_retire(ctx, session_key) do
    watermark = SimClient.mark(ctx.client)
    before = length(Substrate.messages(ctx.base_dir, session_key))

    {status, _body} =
      SimClient.delete_json(ctx.client, "/api/streams/#{URI.encode_www_form(session_key)}", %{})

    {frame, client} =
      case SimClient.await(
             ctx.client,
             watermark,
             &(SimClient.notice(&1, "session.retired")["sessionKey"] == session_key),
             15_000
           ) do
        {:ok, frame, client} -> {frame, client}
        {:error, _reason, client} -> {nil, client}
      end

    ctx = %{ctx | client: client}
    row = Substrate.session(ctx.base_dir, session_key)
    kept = length(Substrate.messages(ctx.base_dir, session_key))

    cond do
      status != 200 ->
        {ctx, Scorecard.fail("7", "retire stream", "DELETE → #{status}", journey: "J2")}

      is_nil(frame) ->
        {ctx,
         Scorecard.fail("7", "retire stream", "no live session.retired notice", journey: "J2")}

      row["state"] != "retired" ->
        {ctx,
         Scorecard.fail("7", "retire stream", "sessions.state is #{inspect(row["state"])}",
           journey: "J2"
         )}

      kept < before or kept == 0 ->
        {ctx,
         Scorecard.fail(
           "7",
           "retire stream",
           "messages were not soft-retained (#{before} → #{kept})",
           journey: "J2"
         )}

      true ->
        {ctx, Scorecard.pass("7", "retire stream", journey: "J2")}
    end
  end

  # --- shared turn oracle (J1's, reused verbatim by J2, J3 and J6) -------------

  @doc """
  J1's turn-completion oracle: echo, indicator on (the turn starts), assistant
  reply, indicator clears (the turn ends), `delivered` row.

  J6 exists to catch a slash command dying pre-model and hanging the indicator
  forever, so it reuses this function rather than a paraphrase of it — a
  restatement is where the two drift and the regression class walks back in.
  """
  @spec turn_completes(ctx(), String.t(), String.t(), String.t(), String.t(), String.t()) ::
          {ctx(), Scorecard.Row.t()}
  def turn_completes(ctx, session_key, content, step, label, journey) do
    {ctx, result} = observe_turn(ctx, session_key, content)

    row =
      case result.error do
        nil -> Scorecard.pass(step, label, journey: journey)
        error -> Scorecard.fail(step, label, error, journey: journey)
      end

    {ctx, row}
  end

  @doc """
  Posts one message and observes the whole turn, returning what the client saw
  and what the substrate recorded. `error` is nil when every leg of J1's
  oracle held.
  """
  @spec observe_turn(ctx(), String.t(), String.t(), [map()]) :: {ctx(), map()}
  def observe_turn(ctx, session_key, content, attachments \\ []) do
    watermark = SimClient.mark(ctx.client)
    {:ok, client, cmid} = SimClient.post(ctx.client, session_key, content, attachments)

    # Wait for the frames that END the turn, then hand the whole SEQUENCE to
    # the oracle. Waiting per-frame from a shared watermark is what let a stale
    # clear vouch for a live indicator; the waits below only decide when to
    # stop reading, never what held.
    {_echo, client} = await_frame(client, watermark, &echo?(&1, cmid), 30_000)

    {reply, client} = await_reply(client, watermark, cmid, ctx)

    # The change stream commits the turn's end just before its reply, so both
    # are read by now or arrive together. Waiting for the end of the turn that
    # answered (the reply names its message) rather than for any turn.ended is
    # what keeps a stale end from an earlier turn from closing the wait early.
    {_turn_ended, client} =
      await_frame(
        client,
        watermark,
        &(turn_notice?(&1, "turn.ended", session_key) and is_map(reply) and
            &1["payload"]["messageId"] == SimClient.message(reply)["replyToMessageId"]),
        30_000
      )

    # The settle window is part of the evidence, not an afterthought: an
    # indicator that comes back after the turn ends only shows up here.
    client = SimClient.settle(client, ctx.settle_ms)
    ctx = %{ctx | client: client}
    frames = SimClient.frames_since(client, watermark)

    progress =
      Enum.filter(frames, fn frame ->
        notice = SimClient.notice(frame, "tool_call.started")
        notice["sessionKey"] == session_key and (notice["title"] || "") != ""
      end)

    turn =
      case Substrate.await_turn_terminal(ctx.base_dir, cmid, 30_000) do
        {:ok, row} -> row
        {:error, :timeout, row} -> row
      end

    reply = frames |> Enum.find(&reply_to?(&1, cmid)) |> then(&(&1 && SimClient.message(&1)))

    error =
      turn_oracle_error(%{
        frames: frames,
        session_key: session_key,
        client_message_id: cmid,
        turn: turn,
        timeout_ms: ctx.turn_wait_ms
      })

    {ctx,
     %{
       client_message_id: cmid,
       frames: frames,
       watermark: watermark,
       reply: reply,
       reply_text: reply && reply["content"],
       progress: progress,
       turn: turn,
       error: error
     }}
  end

  defp await_reply(client, watermark, cmid, ctx) do
    predicate = &reply_to?(&1, cmid)

    deadline = System.monotonic_time(:millisecond) + ctx.turn_wait_ms
    await_reply(client, watermark, cmid, ctx, predicate, deadline)
  end

  defp await_reply(client, watermark, cmid, ctx, predicate, deadline) do
    slice = min(2_000, max(0, deadline - System.monotonic_time(:millisecond)))

    case SimClient.await(client, watermark, predicate, slice) do
      {:ok, frame, client} ->
        {frame, client}

      {:error, _reason, client} ->
        turn = Substrate.turn_for_client_message(ctx.base_dir, cmid)

        cond do
          is_map(turn) and turn["status"] in ~w(failed failed_unknown canceled) ->
            {nil, client}

          # A closed stream returns instantly, so without this the loop would
          # spin on the database until the full turn timeout — burning minutes
          # per step to learn something the stream already said. No frame can
          # arrive on a closed stream; stop and let the oracle report it.
          client.closed ->
            {nil, client}

          System.monotonic_time(:millisecond) >= deadline ->
            {nil, client}

          true ->
            await_reply(client, watermark, cmid, ctx, predicate, deadline)
        end
    end
  end

  @doc """
  J1's turn-completion oracle as a pure decision over the turn's FRAME
  SEQUENCE; nil means every leg held.

  It takes frames rather than pre-resolved booleans, and that is the whole
  design. The first version asked "is there a clear somewhere after the
  post?", which a STALE clear from the previous turn answers happily: the
  broken sequence `clear → on → reply` passed with the indicator left ON,
  because the clear check matched the old clear while the lingering check
  started after the final on. An indicator invariant that cannot see order is
  not an invariant. Order is now the input. The indicator is the session's
  turn lifecycle on the change stream: `turn.started` turns it on and
  `turn.ended` clears it.

  ORDER OF REPORTING: when the turn row already says what went wrong, that is
  reported ahead of the client-side symptom it caused. "no assistant reply
  within 180000ms" sends a reader looking at the client; "turn row is failed
  (Invalid value for config option model: …)" sends them to the fault.

  WHAT IS NOT HERE: a progress LABEL. ON and OFF are invariants and fail
  hard; a label is harness-reported and the substrate fabricates none, so a
  plain conversational turn legitimately runs unlabeled (SMOKE step 3 as
  amended, measured in run 0e40b93). Step 4 asserts a labeled
  `tool_call.started` notice (non-empty `title`) where a tool call backs it.

  `observed` keys: `:frames` (ordered, from the post watermark through the
  settle window), `:session_key`, `:client_message_id`, `:turn`, `:timeout_ms`.
  """
  @spec turn_oracle_error(map()) :: String.t() | nil
  def turn_oracle_error(observed) do
    turn = observed.turn
    frames = observed.frames
    cmid = observed.client_message_id
    key = observed.session_key

    echo_at = index_where(frames, &echo?(&1, cmid))
    reply_at = index_where(frames, &reply_to?(&1, cmid))

    cond do
      is_nil(echo_at) ->
        "no echo bubble for the posted message"

      is_nil(turn) ->
        "no turn row for the posted message"

      turn["status"] in ~w(failed failed_unknown) ->
        "turn row is #{turn["status"]}#{turn_error(turn)}"

      is_nil(indicator_on_at(frames, key, echo_at)) ->
        "the indicator never turned on (no turn.started after the echo)"

      is_nil(reply_at) ->
        "no assistant reply within #{observed.timeout_ms}ms"

      error = indicator_settled_error(frames, key, reply_turn_ended_at(frames, key, reply_at)) ->
        error

      turn["status"] != "delivered" ->
        "turn row is #{turn["status"]}#{turn_error(turn)}"

      true ->
        nil
    end
  end

  @doc """
  The indicator invariant: after `after_at`, the indicator must END cleared.

  The indicator is the session's turn lifecycle: `turn.started` turns it on,
  `turn.ended` clears it. Returns nil when the LAST turn notice for the
  session is a `turn.ended` that came after `after_at`, and a reason
  otherwise. "Ends cleared" is the only form of this check that survives
  out-of-order frames — asking whether a clear exists anywhere lets a stale
  one vouch for a live indicator.
  """
  @spec indicator_settled_error([map()], String.t(), non_neg_integer() | nil) ::
          String.t() | nil
  def indicator_settled_error(_frames, _session_key, nil),
    do: "the indicator never cleared for the turn that replied (no turn.ended for it)"

  def indicator_settled_error(frames, session_key, after_at) do
    case last_indicator(frames, session_key) do
      nil ->
        "the indicator never cleared (no turn notice at all)"

      {at, true} ->
        "the indicator was left ON (the last turn notice, at position #{at}, is turn.started)"

      {at, false} when at < after_at ->
        "the indicator never cleared after the turn ended (its last turn.ended at position " <>
          "#{at} predates position #{after_at})"

      {_at, false} ->
        nil
    end
  end

  @doc """
  Position of the `turn.ended` of the turn that produced the reply at
  `reply_at` (the reply names that turn's message), or nil.

  The change stream commits a turn's end before the reply message it
  produced, so the two arrive in that order; the reply's own turn is found by
  correlation, not by position, so an earlier turn's end cannot stand in.
  """
  @spec reply_turn_ended_at([map()], String.t(), non_neg_integer()) :: non_neg_integer() | nil
  def reply_turn_ended_at(frames, session_key, reply_at) do
    message_id = SimClient.message(Enum.at(frames, reply_at))["replyToMessageId"]

    index_where(
      frames,
      &(turn_notice?(&1, "turn.ended", session_key) and is_binary(message_id) and
          &1["payload"]["messageId"] == message_id)
    )
  end

  @doc "Position of the first turn.started for the session after `after_at`, or nil."
  @spec indicator_on_at([map()], String.t(), non_neg_integer()) :: non_neg_integer() | nil
  def indicator_on_at(frames, session_key, after_at) do
    frames
    |> Enum.with_index()
    |> Enum.find_value(fn {frame, at} ->
      if at > after_at and turn_notice?(frame, "turn.started", session_key), do: at
    end)
  end

  defp last_indicator(frames, session_key) do
    frames
    |> Enum.with_index()
    |> Enum.reduce(nil, fn {frame, at}, acc ->
      cond do
        turn_notice?(frame, "turn.started", session_key) -> {at, true}
        turn_notice?(frame, "turn.ended", session_key) -> {at, false}
        true -> acc
      end
    end)
  end

  @doc "Whether `frame` is a `class` turn notice for `session_key`."
  @spec turn_notice?(map(), String.t(), String.t()) :: boolean()
  def turn_notice?(frame, class, session_key) do
    case SimClient.turn(frame) do
      %{"class" => ^class, "sessionKey" => ^session_key} -> true
      _ -> false
    end
  end

  # The echo of the post with this clientMessageId.
  defp echo?(frame, cmid) do
    case SimClient.message(frame) do
      %{"role" => "user", "clientMessageId" => ^cmid} -> true
      _ -> false
    end
  end

  defp assistant_reply?(frame), do: match?(%{"role" => "assistant"}, SimClient.message(frame))

  # An assistant message replying to the post with this clientMessageId.
  defp reply_to?(frame, cmid) do
    case SimClient.message(frame) do
      %{"role" => "assistant", "replyToClientMessageId" => ^cmid} -> true
      _ -> false
    end
  end

  # The change stream authenticated the device and its subscription is live:
  # the point at which the app leaves its connecting state.
  defp connected?(client) do
    match?(
      %{},
      SimClient.find(client, 0, &(&1["type"] == "auth_result" and &1["success"] == true))
    ) and
      match?(%{}, SimClient.find(client, 0, &(&1["type"] == "subscription_ready")))
  end

  # Waits for the echo of the post, then for the turn.started that names the
  # echo as its message: the turn that delivers THIS post.
  defp await_post_turn_started(client, watermark, session_key, cmid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case SimClient.await(client, watermark, &echo?(&1, cmid), timeout_ms) do
      {:ok, echo, client} ->
        id = SimClient.message(echo)["id"]
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        SimClient.await(
          client,
          watermark,
          &(turn_notice?(&1, "turn.started", session_key) and &1["payload"]["messageId"] == id),
          remaining
        )

      error ->
        error
    end
  end

  defp last_display_name(client, watermark, session_key) do
    client
    |> SimClient.frames_since(watermark)
    |> Enum.map(&SimClient.notice(&1, "session.updated"))
    |> Enum.filter(&(is_map(&1) and &1["sessionKey"] == session_key))
    |> List.last()
    |> then(&(&1 && &1["displayName"]))
  end

  defp index_where(frames, predicate) do
    frames |> Enum.with_index() |> Enum.find_value(fn {f, i} -> if predicate.(f), do: i end)
  end

  # Reads in short slices until the indicator sequence ENDS cleared, or the
  # deadline passes. Returning early when it is already settled keeps the happy
  # path fast; the deadline keeps a genuinely stuck indicator from hanging the
  # run instead of failing it.
  defp drain_until_settled(client, watermark, session_key, timeout_ms) do
    # Distinct NAME for the loop, not another 4-arity clause of this function:
    # two same-name/same-arity clauses with identical patterns mean the entry
    # clause always matches, and this recursed forever adding a fresh deadline
    # each time. It hung a live run for twenty minutes.
    drain_settled_loop(
      client,
      watermark,
      session_key,
      System.monotonic_time(:millisecond) + timeout_ms
    )
  end

  defp drain_settled_loop(client, watermark, session_key, deadline) do
    frames = SimClient.frames_since(client, watermark)

    cond do
      is_nil(indicator_settled_error(frames, session_key, 0)) -> client
      System.monotonic_time(:millisecond) >= deadline -> client
      true -> drain_settled_loop(SimClient.settle(client, 500), watermark, session_key, deadline)
    end
  end

  defp await_frame(client, watermark, predicate, timeout_ms) do
    case SimClient.await(client, watermark, predicate, timeout_ms) do
      {:ok, frame, client} -> {frame, client}
      {:error, _reason, client} -> {nil, client}
    end
  end

  defp turn_error(%{"error" => error}) when is_binary(error) and error != "", do: " (#{error})"
  defp turn_error(_), do: ""

  defp schema_present?(ctx) do
    ctx.base_dir
    |> Substrate.query("SELECT name FROM sqlite_master WHERE type='table' AND name='sessions'")
    |> Enum.any?()
  end

  # The sessions row holds the identity in COLUMNS. This rebuilds the vendor
  # identifier the wire published, so the two can be compared without either
  # side parsing a packed string.
  defp stored_ref(%{"model" => family} = row) when is_binary(family) do
    Tightbeam.Model.to_ref(%Tightbeam.Model{
      family: family,
      context: blank_to_nil(row["modelContext"])
    })
  end

  defp stored_ref(_row), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
