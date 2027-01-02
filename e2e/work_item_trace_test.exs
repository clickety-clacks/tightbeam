defmodule Tightbeam.E2E.WorkItemTraceTest do
  # `work-item-trace` reads back a work item's whole history whoever opened its
  # assignments: a person, an agent, or a process, which leaves both opener
  # fields empty. The history includes decision requests linked to assignments.
  # The decision-request and decision-requests commands return their concise
  # asks. Every call is the packaged CLI against the packaged gateway.
  #
  # The same journey uses the forms agents commonly type: the short ids the CLI
  # prints (asg_<8 hex>, wi_<8 hex>), a bare s_<id> or doubled agent: session
  # key, `attest --assignment`, `artifact-get`, an unknown artifact kind, and
  # the effect kinds listed in assign/dispatch help, each read as the owner,
  # an agent, a process and a second person who cannot see the owner's work.
  #
  # An agent records what a command did with `run --witness`: the receipt's
  # argv digest, directory, exit code and per-stream byte counts and SHA-256,
  # session-only or bound to an assignment and plan step, read back within its
  # scope, and a retried key that returns the execution without running again.
  # A bound receipt settled by its exit, or left unknown by a gateway restart,
  # leaves its work item's plan as it was while no step may declare it.
  use Tightbeam.E2E.Case, area: "work-item-trace", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  @effect_kinds "--effect-kind is one of code, policy, release, live_mutation, evidence,\n" <>
                  "      review, coordination."

  test "the history stays readable when an assignment has no recorded opener", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    ctx = recover_open_tool_call(ctx)
    owner = ctx.client.user_id
    user = ["--as-user", owner]
    person = ctx.sandbox.dir

    lead = spawn!(ctx, "lead", user)
    worker = spawn!(ctx, "worker", user)
    worker_dir = session_dir(ctx, worker)

    item =
      cli!(
        ctx,
        person,
        [
          "work-item-create",
          "--title",
          "Traced work"
        ] ++ user
      )["id"]

    # Seed a recorded link as synthetic state; declaration installation belongs
    # to the identity journey. Search itself goes through authenticated REST.
    sql = """
    BEGIN;
    INSERT INTO memento_history(recordKind,recordId,name,valueJson,byKind,byRef,identityRevision,ts)
    VALUES ('work_item','#{item}','example/pr','["https://example.org/pull/1745"]',
            'user','#{owner}','fixture',1);
    INSERT INTO memento_current(recordKind,recordId,name,valueJson,historyId)
    VALUES ('work_item','#{item}','example/pr','["https://example.org/pull/1745"]',last_insert_rowid());
    COMMIT;
    """

    {output, status} =
      System.cmd("sqlite3", ["-cmd", ".timeout 10000", Path.join(ctx.base_dir, "state.db"), sql],
        stderr_to_stdout: true
      )

    assert status == 0, "seeding linked reference failed: #{output}"

    short_item = short(item)

    # The worker is named three ways: its exact key, its bare s_<id>, and its
    # key with the agent: prefix doubled. Each must open on the worker.
    [_, bare_worker] = Regex.run(~r/ (s_[0-9a-f]+)\z/, worker)
    assert "agent:" <> _ = worker

    openers = [
      {"user:#{owner}", person, user, worker},
      {"session:#{lead}", session_dir(ctx, lead), [], bare_worker},
      {nil, person, ["--as-process", "courier", "--owner", owner], "agent:" <> worker}
    ]

    expected =
      for {opener_ref, dir, caller, target} <- openers do
        assign = [
          "assign",
          "--subject",
          "Part",
          "--session",
          target,
          "--work-item",
          short_item
        ]

        assignment = cli!(ctx, dir, assign ++ caller)
        assert assignment["holderKey"] == worker
        assert assignment["workItemId"] == item

        if opener_ref == nil do
          assert %{"openedByUser" => nil, "openedBySession" => nil} = assignment
        end

        # attest by the short id, given as --assignment. The note quotes the
        # short id as free text, which stays exactly as written.
        note = "Started #{short(assignment["id"])}"
        progress = ["attest", "--assignment", short(assignment["id"]), "--kind", "progress"]
        attest = cli!(ctx, worker_dir, progress ++ ["--note", note])
        assert attest["assignment"]["id"] == assignment["id"]

        assert [%{"note" => ^note}] =
                 cli!(ctx, worker_dir, ["attests", assignment["id"]])["attests"]

        {assignment["id"], opener_ref}
      end

    trace = cli!(ctx, person, ["work-item-trace", short_item] ++ user)
    assert trace["workItem"]["id"] == item or trace["workItemId"] == item or trace["id"] == item

    assert Map.new(trace["assignments"], &{&1["id"], &1["openerRef"]}) ==
             Map.new(expected)

    # The history has each assignment's one progress entry.
    reported = for %{"type" => "attest"} = entry <- trace["timeline"], do: entry["assignmentId"]
    assert Enum.sort(reported) == expected |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    [user_part, lead_part, _process_part] = Enum.map(expected, &elem(&1, 0))
    asked = decision_requests_on_the_work(ctx, item, user_part, lead_part, lead, worker)

    # The history now has each of those decision requests that names one of
    # its assignments.
    retraced = cli!(ctx, person, ["work-item-trace", item] ++ user)
    traced = for %{"type" => "decision_request"} = entry <- retraced["timeline"], do: entry["id"]
    assert Enum.sort(traced) == Enum.sort(asked)

    [{first, _} | _] = expected
    got = cli!(ctx, person, ["assignment-get", short(first)] ++ user)
    assert got["id"] == first
    assert id_of(cli!(ctx, person, ["work-item-get", short_item] ++ user)) == item

    other = enroll(ctx, "fixture-other")
    as_other = ["--as-user", other.user_id]
    check_principals(ctx, user, as_other, item, short_item, first)
    check_session_keys(ctx, user, as_other, worker, bare_worker, short_item)
    check_artifacts(ctx, user, as_other, lead, worker_dir, item, short_item)
    check_scoped_reads(ctx, user, as_other, item)
    check_help(ctx)
    check_linked_review(ctx, user, lead, worker, other)
    check_second_reviewer(ctx, user, lead, worker)
    check_restricted_review(ctx, other, as_other)
    check_artifact_digest(ctx, user, lead, worker, other, as_other)
    check_plan(ctx, user, lead, worker, item, first, other)
    ctx = check_witnessed_commands(ctx, user, as_other, lead)
    # Last: it seeds rows that share the item's and assignment's short ids.
    check_unknown_and_ambiguous_ids(ctx, user, item, first)

    assert_rows(ctx, rows)
  end

  # A plan step asks whether the named person chose an exact option on a
  # published operator question. The optional people relay is off by default:
  # the question cannot be sent and the step cannot be declared. The gateway is
  # then restarted with a configured relay, a session in this sandbox that stands
  # in for the delivery service. Every relay call is the packaged CLI under that
  # session's own credential; no live relay or provider is involved.
  #
  # Only the person's ruling that settled the request, on the delivered local
  # revision of the same conversation, work item and request, witnesses the
  # choice. A draft update, an answer to the older revision, another person's
  # advice and an event from the asking agent do not. A matching refusal
  # satisfies the step. The plan shows the v1 result; the scoped history keeps
  # the earlier results and withholds the request and the answer, and a second
  # person sees neither. A replayed answer and the closed conversation keep
  # the recorded choice and its time.
  test "a witnessed choice on a published operator question", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    owner = ctx.client.user_id
    user = ["--as-user", owner]
    person = ctx.sandbox.dir
    fixture = decision_choice_fixture()

    asker = spawn!(ctx, "asker", user)
    relay = spawn!(ctx, "relay", user)
    asking = session_dir(ctx, asker)
    relaying = session_dir(ctx, relay)

    item = cli!(ctx, person, ["work-item-create", "--title", "Held change"] ++ user)["id"]
    elsewhere = cli!(ctx, person, ["work-item-create", "--title", "Other change"] ++ user)["id"]

    question =
      "The change renames the export folder. Hold it until the scripts move, " <>
        "or ship it now?"

    request =
      request_id(cli!(ctx, asking, ["operator-ask", "--question", question, "--work-item", item]))

    send = %{
      "work_item_id" => item,
      "title" => "Hold the rename?",
      "body" => question,
      "decision_request_id" => request,
      "answer_rule" => %{"kind" => "named", "address" => "user:" <> owner},
      "choices" => fixture["choices"]
    }

    choice = fn conversation, revision, want ->
      fixture["declaration"]
      |> put_in(["subject", "decisionRequestId"], request)
      |> put_in(["subject", "conversationId"], conversation)
      |> put_in(["subject", "revision"], revision)
      |> put_in(["want", "choiceId"], want)
    end

    plan = fn entry ->
      step = %{"id" => "respond", "title" => "Respond", "status" => "done"}
      JSON.encode!(%{"steps" => [Map.put(step, "expects", [entry])]})
    end

    people = fn verb, params -> ["people-" <> verb, "--json", JSON.encode!(params)] end

    # Disabled by default: no send, no relay read, no declaration.
    for {dir, verb, params} <- [{asking, "send", send}, {relaying, "collect", %{}}] do
      assert refused!(ctx, dir, people.(verb, params)) =~ "people_messaging_not_enabled"
    end

    unbound = choice.("example-question", 1, "hold")

    assert refused!(ctx, asking, ["work-item-plan", item, "--plan", plan.(unbound)]) =~
             "decision.choice"

    env = [
      {"TIGHTBEAM_PEOPLE_MESSAGING", "true"},
      {"TIGHTBEAM_PEOPLE_MESSAGE_RELAY_SESSION", relay}
    ]

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, fn -> :ok end, env)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    relay! = fn verb, params -> cli!(ctx, relaying, people.(verb, params)) end
    server = "e2e-fixture-server"
    thread = "e2e-fixture-thread"

    sent = cli!(ctx, asking, people.("send", send))
    assert %{"relay_configured" => true, "record" => %{"id" => conversation}} = sent

    # The asking agent cannot act as the relay.
    assert refused!(ctx, asking, people.("collect", %{})) =~ "forbidden"
    assert %{"records" => [%{"id" => ^conversation}]} = relay!.("collect", %{})

    assert %{"accepted" => true} =
             relay!.("report", %{
               "id" => conversation,
               "server_id" => server,
               "remote_conversation_id" => thread,
               "remote_revision" => 1,
               "outcomes" => [%{"address" => "user:" <> owner, "status" => "reached"}]
             })

    read = fn ->
      assert {200, %{"item" => value}} = SimClient.get(ctx.client, "/api/work-items/#{item}")
      {value["rowVersion"], hd(value["plan"]["steps"])["witness"]}
    end

    declare! = fn entry -> cli!(ctx, asking, ["work-item-plan", item, "--plan", plan.(entry)]) end

    # Only the same request, conversation and work item, a published revision
    # and an offered choice ID declare the step. A choice's label is not its ID.
    original = choice.(conversation, 1, "hold")

    for bad <- [
          choice.(conversation, 2, "hold"),
          put_in(original, ["subject", "decisionRequestId"], "different"),
          put_in(original, ["subject", "conversationId"], "different"),
          choice.(conversation, 1, "dismiss"),
          Map.put(original, "mode", "current")
        ] do
      assert refused!(ctx, asking, ["work-item-plan", item, "--plan", plan.(bad)]) =~
               "decision.choice"
    end

    assert refused!(ctx, asking, ["work-item-plan", elsewhere, "--plan", plan.(original)]) =~
             "decision.choice"

    declare!.(original)
    {initial, claim} = read.()

    assert %{"state" => "awaiting", "reportedBy" => %{"kind" => "agent"}} = claim

    assert [
             %{
               "id" => "answer",
               "authority" => "decision",
               "mode" => "occurrence",
               "access" => "check",
               "state" => "awaiting",
               "reason" => "no_observation",
               "asOf" => nil
             }
           ] = claim["results"]

    # An update the relay has not delivered changes nothing and cannot be named.
    assert %{"record" => %{"id" => update, "revision" => 2}} =
             cli!(
               ctx,
               asking,
               people.("update", %{
                 "conversation_id" => conversation,
                 "revision" => 1,
                 "title" => "Hold the rename? (revised)",
                 "body" => question <> " The scripts move next week."
               })
             )

    assert read.() == {initial, claim}
    revised = choice.(conversation, 2, "hold")

    assert refused!(ctx, asking, ["work-item-plan", item, "--plan", plan.(revised)]) =~
             "decision.choice"

    assert %{"records" => [%{"id" => ^update}]} = relay!.("collect", %{})
    remote = fixture["answer"]["remote_revision"]

    assert %{"accepted" => true} =
             relay!.("report", %{"id" => update, "outcomes" => [], "remote_revision" => remote})

    # Delivering the update replaces the revision the step named.
    {replaced, %{"state" => "unknown"}} = read.()
    assert replaced > initial

    declare!.(revised)
    {waiting, %{"state" => "awaiting"} = pending} = read.()
    assert waiting > replaced

    answer = fn id, remote_revision, address ->
      %{
        "kind" => "answer",
        "event_id" => id,
        "server_id" => server,
        "remote_conversation_id" => thread,
        "remote_revision" => remote_revision,
        "content" => fixture["answer"]["content"],
        "speaker" => %{"address" => address, "display_name" => "Fixture Person"}
      }
    end

    # The person's answer to the older revision, another person's matching
    # answer on the current one, and the asking agent posting the ruling
    # itself leave the step waiting.
    assert %{"accepted" => true} = relay!.("event", answer.("old", 1, "user:" <> owner))
    assert %{"accepted" => true} = relay!.("event", answer.("advice", remote, "user:someone"))
    ruling = answer.("ruling", remote, "user:" <> owner)
    assert refused!(ctx, asking, people.("event", ruling)) =~ "forbidden"
    assert read.() == {waiting, pending}

    {:ok, feed} =
      SimClient.changes(ctx.client, %{"classes" => ["work_item."], "workItemId" => item})

    assert {:ok, _, feed} =
             SimClient.await(feed, 0, &(&1["type"] == "subscription_ready"), 10_000)

    # The named person's answer on the delivered revision settles the request
    # and records the exact choice, here a refusal.
    assert %{"accepted" => true, "duplicate" => false} = relay!.("event", ruling)
    {ruled, witness} = read.()
    assert ruled > waiting

    decided =
      cli!(ctx, person, ["decision-request", "--request", request] ++ user)["decisionRequest"]

    assert %{"status" => "ruled", "decision" => "dismiss"} = decided
    ruled_at = hd(witness["results"])["asOf"]
    assert is_integer(ruled_at)

    expected =
      fixture["witness"]
      |> Map.put("incarnation", claim["incarnation"])
      |> Map.put("reportedAt", claim["reportedAt"])
      |> put_in(["results", Access.at(0), "asOf"], ruled_at)

    assert witness == expected

    {notice, feed} = witnessed(feed, "satisfied")
    assert notice == witness
    SimClient.disconnect(feed)

    assert {200, body} = SimClient.get(ctx.client, "/api/work-items/#{item}")
    shown = JSON.encode!(body)
    refute shown =~ request
    refute shown =~ conversation

    # A replayed answer and the closed conversation keep the choice and time.
    assert %{"accepted" => true, "duplicate" => true} = relay!.("event", ruling)
    assert read.() == {ruled, witness}

    closed = %{
      "kind" => "closed",
      "event_id" => "close",
      "server_id" => server,
      "remote_conversation_id" => thread,
      "remote_revision" => remote,
      "content" => %{}
    }

    assert %{"accepted" => true} = relay!.("event", closed)
    assert read.() == {ruled, witness}

    # The scoped history keeps each result in order and withholds the
    # request and answer details.
    assert {200, history} = SimClient.get(ctx.client, "/api/work-items/#{item}/witnesses")
    items = history["items"]
    assert Enum.map(items, & &1["atVersion"]) == [ruled, waiting, replaced, initial]

    assert items ==
             Enum.zip_with(fixture["collection"]["items"], items, fn row, got ->
               Map.merge(row, %{
                 "incarnation" => claim["incarnation"],
                 "atVersion" => got["atVersion"]
               })
             end)

    refute JSON.encode!(history) =~ request
    refute JSON.encode!(history) =~ conversation

    # A second person sees neither the work item nor its history.
    other = enroll(ctx, "fixture-chooser-other")
    assert {404, _} = SimClient.get(other, "/api/work-items/#{item}")
    assert {404, _} = SimClient.get(other, "/api/work-items/#{item}/witnesses")

    # A different offered choice contradicts the step.
    declare!.(choice.(conversation, 2, "go"))

    assert {_, %{"state" => "contradicted", "results" => [%{"reason" => "different_choice"}]}} =
             read.()

    declare!.(revised)
    assert {_, %{"state" => "satisfied"}} = read.()

    assert_rows(ctx, rows)
  end

  # Only GitHub is simulated. Plan edits, watcher demand, launch authentication,
  # typed posts, independent verdicts and scoped reads use the packaged product.
  test "a pull review follows fresh supervised heads and loses unavailable coverage", context do
    parent = self()

    ctx =
      journey_ctx(context, fn %{sandbox: sandbox} ->
        github = Path.join(sandbox.dir, "review-github")
        bin = Path.join(github, "bin")
        File.mkdir_p!(bin)
        File.write!(Path.join(bin, "gh"), Tightbeam.E2E.GithubSimulator.script(github))
        File.chmod!(Path.join(bin, "gh"), 0o755)
        File.write!(Path.join(github, "github.json"), "{}")
        send(parent, {:review_github, github})
        [{"PATH", bin <> ":" <> System.get_env("PATH", "")}]
      end)

    assert_received {:review_github, github}
    {ctx, rows} = walk(ctx, ["J0"])
    user = ["--as-user", ctx.client.user_id]
    person = ctx.sandbox.dir
    lead = spawn!(ctx, "claimant", user)
    worker = spawn!(ctx, "builder", user)
    reviewer = spawn!(ctx, "independent reviewer", user)
    claimant = session_dir(ctx, lead)
    reviewer_dir = session_dir(ctx, reviewer)
    sentinel = "uncle-enzo/github-watch"
    event = sentinel <> "/pr.head"
    repo = "github.com/Example/Widget"
    a = String.duplicate("a", 40)
    b = String.duplicate("b", 40)
    cli!(ctx, person, ["learn", "uncle-enzo"] ++ user)

    cli!(
      ctx,
      person,
      ["host-env-set", "--sentinel", sentinel, "GH_CONFIG_DIR=" <> Path.join(github, "gh-config")] ++
        user
    )

    item = cli!(ctx, person, ["work-item-create", "--title", "Moving review"] ++ user)["id"]
    open = ["assign", "--work-item", item] ++ user
    producer = cli!(ctx, person, open ++ ["--subject", "Build", "--session", worker])["id"]

    review =
      cli!(
        ctx,
        person,
        open ++ ["--subject", "Review", "--session", reviewer, "--reviews", producer]
      )["id"]

    self_review =
      cli!(
        ctx,
        person,
        open ++ ["--subject", "Claimant review", "--session", lead, "--reviews", producer]
      )["id"]

    entry = %{
      "v" => 1,
      "id" => "review",
      "kind" => "review.pull",
      "mode" => "current",
      "subject" => %{
        "producerAssignment" => producer,
        "target" => %{"repo" => repo, "pull" => 7, "event" => event}
      },
      "want" => %{"verdict" => "reviewed-clean"}
    }

    step = %{"id" => "ready", "title" => "Ready", "status" => "done", "expects" => [entry]}

    declare = fn ->
      cli!(ctx, claimant, ["work-item-plan", item, "--plan", JSON.encode!(%{"steps" => [step]})])
    end

    read = fn ->
      assert {200, %{"item" => value}} = SimClient.get(ctx.client, "/api/work-items/#{item}")
      {value["rowVersion"], hd(value["plan"]["steps"])}
    end

    state = fn -> elem(read.(), 1)["witness"]["state"] end

    history = fn ->
      assert {200, value} = SimClient.get(ctx.client, "/api/work-items/#{item}/witnesses")
      value
    end

    verdict = fn dir, card, revision_repo, oid ->
      cli!(ctx, dir, [
        "attest",
        card,
        "--kind",
        "verdict",
        "--verdict",
        "reviewed-clean",
        "--note",
        "Exact revision reviewed",
        "--commit-refs",
        JSON.encode!([%{"repo" => revision_repo, "commit" => oid}])
      ])
    end

    answer = fn oid ->
      File.write!(
        Path.join(github, "github.json"),
        JSON.encode!(%{
          "repos/Example/Widget/pulls/7" => %{
            "state" => "open",
            "head" => %{"sha" => oid},
            "base" => %{"ref" => "main"},
            "merged_at" => nil
          }
        })
      )
    end

    enable = fn -> cli!(ctx, person, ["sentinel", "enable", sentinel] ++ user) end
    disable = fn -> cli!(ctx, person, ["sentinel", "disable", sentinel] ++ user) end

    # No standing subscription: the admitted plan alone creates demand.
    declare.()
    assert state.() == "awaiting"
    verdict.(claimant, self_review, repo, a)
    verdict.(reviewer_dir, review, repo, b)
    answer.(a)
    enable.()

    await_pull("first head", fn ->
      state.() == "awaiting" and
        is_integer(hd(elem(read.(), 1)["witness"]["results"])["asOf"])
    end)

    assert state.() == "awaiting"
    verdict.(reviewer_dir, review, String.downcase(repo), a)
    assert state.() == "awaiting"
    verdict.(reviewer_dir, review, repo, a)
    assert state.() == "satisfied"
    {_, approved} = read.()
    reported_at = approved["witness"]["reportedAt"]

    # Retiring and restoring the declaration demands a fresh unchanged sample
    # from the same launch.
    # It cannot satisfy itself from the previously stored head and approval.
    cli!(ctx, claimant, [
      "work-item-plan",
      item,
      "--plan",
      JSON.encode!(%{"steps" => [Map.put(step, "expects", [])]})
    ])

    {before_fresh, _} = read.()
    declare.()
    await_pull("fresh unchanged head", fn -> state.() == "satisfied" end)

    assert Enum.any?(
             history.()["items"],
             &(&1["state"] == "awaiting" and &1["atVersion"] > before_fresh)
           )

    # The new head has no approval. Stopping closes coverage; replacement
    # starts a new authenticated launch and reports B through the same API.
    disable.()
    assert state.() == "unknown"
    answer.(b)
    enable.()
    await_pull("moved head", fn -> state.() == "satisfied" end)
    # B was reviewed independently above; request a head C without a verdict
    # to observe withdrawal rather than hide it behind an existing approval.
    disable.()
    c = String.duplicate("c", 40)
    answer.(c)
    enable.()
    await_pull("unreviewed moved head", fn -> state.() == "stale" end)
    {_, moved} = read.()
    assert moved["status"] == "done"
    assert moved["witness"]["reportedAt"] == reported_at
    refute JSON.encode!(moved) =~ c
    verdict.(reviewer_dir, review, repo, c)
    assert state.() == "satisfied"

    # A live launch with an unavailable API and then a closed launch both
    # withdraw current evidence. Recovery needs a new supervised sample.
    disable.()
    File.write!(Path.join(github, "github.json"), "{}")
    {before_unavailable, _} = read.()
    enable.()

    await_pull("unavailable API", fn ->
      Enum.any?(
        history.()["items"],
        &(&1["current"] and &1["reason"] == "unavailable" and
            &1["atVersion"] > before_unavailable)
      )
    end)

    assert state.() == "unknown"
    disable.()
    answer.(c)
    enable.()
    await_pull("recovered coverage", fn -> state.() == "satisfied" end)
    disable.()
    assert state.() == "unknown"

    entries = history.()["items"]
    assert Enum.any?(entries, &(&1["state"] == "satisfied" and not &1["current"]))
    assert Enum.any?(entries, &(&1["state"] == "stale" and not &1["current"]))
    assert elem(read.(), 1)["witness"]["reportedAt"] == reported_at
    other = enroll(ctx, "pull-review-other")
    {:ok, other} = SimClient.reconnect(other)
    on_exit(fn -> SimClient.disconnect(other) end)
    refute other.is_admin
    assert {404, _} = SimClient.get(other, "/api/work-items/#{item}")
    assert {404, _} = SimClient.get(other, "/api/work-items/#{item}/witnesses")
    assert_rows(ctx, rows)
  end

  defp await_pull(what, done?, tries \\ 240) do
    cond do
      done?.() ->
        :ok

      tries == 0 ->
        flunk("#{what} did not happen")

      true ->
        Process.sleep(250)
        await_pull(what, done?, tries - 1)
    end
  end

  defp decision_choice_fixture do
    Path.expand("../test/fixtures/decision_choice_v1.json", __DIR__)
    |> File.read!()
    |> JSON.decode!()
  end

  # An agent reports a build ready and a separate session, holding a review
  # linked to that build, judges one exact commit. The step declares that
  # review in its plan, so the step itself shows whether it is reviewed. Every
  # input is recorded through the commands agents already use: the linked
  # review card, each verdict's repository and full commit, who filed it and in
  # what order. The claimant's own verdicts and a verdict on another commit
  # cannot stand in for the reviewer's judgment of the reported commit, before
  # or after the approval, and a later request for changes on that commit
  # withdraws the approval while the report and the earlier review stay in the
  # history. The plan, its change notices and the scoped history agree.
  defp check_linked_review(ctx, user, lead, worker, other) do
    person = ctx.sandbox.dir
    claimant = session_dir(ctx, lead)
    reviewer = spawn!(ctx, "reviewer", user)
    reviewer_dir = session_dir(ctx, reviewer)
    exact = [%{"repo" => "github.com/example/widget", "commit" => String.duplicate("c", 40)}]
    other_commit = [%{hd(exact) | "commit" => String.duplicate("d", 40)}]

    item = cli!(ctx, person, ["work-item-create", "--title", "Reviewed build"] ++ user)["id"]
    open = ["assign", "--work-item", item] ++ user

    producer = cli!(ctx, person, open ++ ["--subject", "Build", "--session", worker])["id"]
    card = fn holder -> ["--subject", "Review", "--session", holder, "--reviews", producer] end
    review = cli!(ctx, person, open ++ card.(reviewer))
    claimant_review = cli!(ctx, person, open ++ card.(lead))["id"]
    assert review["reviewsAssignmentId"] == producer
    assert review["workItemId"] == item
    assert review["holderKey"] == reviewer
    review = review["id"]

    read = fn ->
      assert {200, %{"item" => value}} = SimClient.get(ctx.client, "/api/work-items/#{item}")
      hd(value["plan"]["steps"])
    end

    witnesses = fn query ->
      assert {200, body} = SimClient.get(ctx.client, "/api/work-items/#{item}/witnesses", query)
      body
    end

    {:ok, feed} =
      SimClient.changes(ctx.client, %{"classes" => ["work_item."], "workItemId" => item})

    assert {:ok, _, feed} =
             SimClient.await(feed, 0, &(&1["type"] == "subscription_ready"), 10_000)

    expects = %{
      "id" => "review",
      "v" => 1,
      "kind" => "review.verdict",
      "mode" => "current",
      "subject" => %{"producerAssignment" => producer, "target" => %{"commits" => exact}},
      "want" => %{"verdict" => "reviewed-clean"}
    }

    ready = %{"id" => "ready", "title" => "Build ready", "status" => "pending"}
    plan = %{"steps" => [Map.put(ready, "expects", [expects])]}
    cli!(ctx, claimant, ["work-item-plan", item, "--plan", JSON.encode!(plan)])
    cli!(ctx, claimant, ["work-item-plan", item, "--step", "ready", "--assignment", producer])

    note = "Ready at #{hd(exact)["commit"]}"
    report = ["attest", producer, "--kind", "progress", "--note", note]
    cli!(ctx, session_dir(ctx, worker), report)
    cli!(ctx, claimant, ["work-item-plan", item, "--step", "ready", "--status", "done"])

    claim = read.()["witness"]
    assert %{"v" => 1, "state" => "awaiting", "reportedBy" => %{"kind" => "agent"}} = claim
    assert is_integer(claim["reportedAt"])

    assert [%{"id" => "review", "state" => "awaiting", "mode" => "current"} = result] =
             claim["results"]

    assert %{"authority" => "review", "access" => "check"} = result

    verdict = fn dir, assignment, kind, refs ->
      args = ["attest", assignment, "--kind", "verdict", "--verdict", kind, "--note", kind]
      out = cli!(ctx, dir, args ++ ["--commit-refs", JSON.encode!(refs)])
      id = out["id"] || get_in(out, ["attest", "id"])
      assert is_binary(id), inspect(out)
      id
    end

    confirm = fn source ->
      ["work-item-plan", item, "--step", "ready", "--confirm"] ++
        [JSON.encode!([%{"sourceType" => "attest", "sourceId" => source}])]
    end

    # Only the holder of the linked review can file its verdict. The claimant
    # holds a linked review of its own, but its approval cannot review or
    # confirm the step it marked done.
    refused!(ctx, session_dir(ctx, worker), [
      "attest",
      review,
      "--kind",
      "verdict",
      "--verdict",
      "reviewed-clean",
      "--note",
      "Self approval",
      "--commit-refs",
      JSON.encode!(exact)
    ])

    self_approval = verdict.(claimant, claimant_review, "reviewed-clean", exact)
    refused!(ctx, claimant, confirm.(self_approval))
    assert read.()["confirmations"] == []
    assert read.()["witness"]["state"] == "awaiting"

    # A request for changes on another commit comes first and leaves the step
    # awaiting; the approval of the reported commit follows it.
    elsewhere = verdict.(reviewer_dir, review, "changes-requested", other_commit)
    assert read.()["witness"]["state"] == "awaiting"
    assert [%{"state" => "awaiting", "observation" => nil} | _] = witnesses.([])["items"]
    approval = verdict.(reviewer_dir, review, "reviewed-clean", exact)

    verdicts =
      cli!(ctx, claimant, ["attests", review])["attests"]
      |> Enum.filter(&(&1["kind"] == "verdict"))

    assert [
             %{"id" => ^elsewhere, "verdictKind" => "changes-requested"} = first,
             %{"id" => ^approval, "verdictKind" => "reviewed-clean"} = second
           ] = verdicts

    assert first["bySession"] == reviewer and second["bySession"] == reviewer
    assert Enum.map(first["commitRefs"], &Map.take(&1, ~w(repo commit))) == other_commit
    assert Enum.map(second["commitRefs"], &Map.take(&1, ~w(repo commit))) == exact

    # The step reads Reviewed on REST and in the change notice. Neither names
    # the decisive verdict or the commit; the scoped history does.
    approved = read.()
    assert approved["status"] == "done"
    assert approved["witness"]["state"] == "satisfied"
    assert approved["witness"]["reportedAt"] == claim["reportedAt"]
    refute JSON.encode!(approved) =~ approval
    refute JSON.encode!(approved) =~ hd(exact)["commit"]
    {notice, feed} = witnessed(feed, "satisfied")
    assert notice == approved["witness"]

    # Command receipts still cannot be declared. A rejected replacement keeps
    # the existing review, report, history and row version intact.
    internal = [
      %{
        "kind" => "command.receipt",
        "mode" => "occurrence",
        "subject" => %{"producerAssignment" => producer, "executionId" => "example-run"},
        "want" => %{"exitCode" => 0}
      }
    ]

    before_rejection = witnesses.([{"stepId", "ready"}])

    for declaration <- internal do
      entry = Map.merge(declaration, %{"v" => 1, "id" => "internal"})
      replacement = %{"steps" => [Map.put(ready, "expects", [entry])]}

      assert refused!(ctx, claimant, ["work-item-plan", item, "--plan", JSON.encode!(replacement)]) =~
               "expects requires review.verdict, review.pull, artifact.digest, decision.choice or adapter.tool"

      assert read.() == approved
      assert witnesses.([{"stepId", "ready"}]) == before_rejection
    end

    # A manual reference to the approval is kept for inspection, but a declared
    # step's confirmations read empty, so an older client cannot mistake them
    # for the review. A full replacement from that client, which omits expects
    # and echoes the empty list, keeps both the declaration and the reference.
    cli!(ctx, claimant, confirm.(approval))
    assert read.()["confirmations"] == []
    echo = %{"status" => "done", "confirmations" => [], "assignmentIds" => [producer]}
    legacy = JSON.encode!(%{"steps" => [Map.merge(ready, echo)]})
    cli!(ctx, claimant, ["work-item-plan", item, "--plan", legacy])
    assert read.()["witness"] == approved["witness"]
    shown = cli!(ctx, claimant, ["work-item-get", item])["workItem"]["plan"]["steps"]
    assert hd(shown) == read.()

    # After the approval, the claimant's own request for changes and the
    # reviewer's verdict on another commit leave it standing.
    verdict.(claimant, claimant_review, "changes-requested", exact)
    verdict.(reviewer_dir, review, "changes-requested", other_commit)
    assert read.()["witness"] == approved["witness"]

    # A later request for changes on the same commit withdraws the approval.
    # The agent's report stands and the approval stays readable.
    withdrawn = verdict.(reviewer_dir, review, "changes-requested", exact)
    step = read.()
    assert step["confirmations"] == []
    assert step["status"] == "done"
    assert step["assignmentIds"] == [producer]
    assert step["witness"]["state"] == "contradicted"
    assert step["witness"]["reportedAt"] == claim["reportedAt"]
    {notice, feed} = witnessed(feed, "contradicted")
    assert notice == step["witness"]
    SimClient.disconnect(feed)

    # The scoped history: the current result names the withdrawal, its
    # reviewer, commit and time, the declaration as normalized, and the manual
    # reference. The approval remains as an earlier, closed result. The body
    # matches the agreed version 1 shape the Chat reader reads.
    latest = witnesses.([{"stepId", "ready"}, {"limit", "1"}])
    assert Enum.sort(Map.keys(latest)) == ~w(items page rowVersion schemaVersion workItemId)
    assert %{"schemaVersion" => 1, "workItemId" => ^item} = latest
    assert latest["page"]["hasMoreBefore"] == true
    assert [current] = latest["items"]

    assert Enum.sort(Map.keys(current)) ==
             ~w(artifacts atVersion bindingVersion current declaration expectationId) ++
               ~w(generation incarnation manual observation reason state stepId)

    assert %{"current" => true, "state" => "contradicted", "expectationId" => "review"} = current
    assert current["atVersion"] == latest["rowVersion"]
    assert current["declaration"] == Map.put(expects, "access", "visible")
    manual = [%{"sourceType" => "attest", "sourceId" => approval}]
    assert current["manual"] == %{"access" => "visible", "items" => manual}
    assert current["artifacts"] == %{"access" => "visible", "items" => []}

    assert current["observation"] == %{
             "access" => "visible",
             "authority" => "review",
             "attestId" => withdrawn,
             "assignmentId" => review,
             "verdict" => "changes-requested",
             "commits" => exact,
             "at" => hd(step["witness"]["results"])["asOf"],
             "by" => %{"kind" => "agent", "relation" => nil, "sessionKey" => reviewer}
           }

    earlier = page_all(witnesses, [{"stepId", "ready"}])
    decided = &get_in(&1, ["observation", "attestId"])
    assert [_ | _] = reviewed = Enum.filter(earlier, &(decided.(&1) == approval))

    for entry <- reviewed do
      assert %{"current" => false, "state" => "satisfied"} = entry
      assert entry["observation"]["by"]["sessionKey"] == reviewer
      assert entry["observation"]["commits"] == exact
    end

    refute Enum.any?(earlier, &(decided.(&1) in [self_approval, elsewhere]))

    # Someone who cannot read the work item cannot read its history either.
    assert {404, _} = SimClient.get(other, "/api/work-items/#{item}/witnesses")

    timeline = cli!(ctx, person, ["work-item-trace", item] ++ user)["timeline"]
    judged = for %{"type" => "attest", "assignmentId" => ^review} = e <- timeline, do: e

    assert Enum.map(judged, & &1["id"]) |> Enum.take(2) == [elsewhere, approval]
    assert List.last(judged)["id"] == withdrawn
    assert Enum.map(Enum.at(judged, 1)["commitRefs"], &Map.take(&1, ~w(repo commit))) == exact
    assert Enum.any?(timeline, &(&1["type"] == "attest" and &1["assignmentId"] == producer))
  end

  # A plan step without a declared review is confirmed by hand with one
  # reviewer's approval of the build. Two reviews are linked to that build. A
  # request for changes on a review of some other build leaves the seal in
  # place. A later request for changes from the second reviewer, on their own
  # review of the same build, withdraws it: the approval no longer counts,
  # cannot be used to confirm the step again, and stays in the history.
  defp check_second_reviewer(ctx, user, lead, worker) do
    person = ctx.sandbox.dir
    claimant = session_dir(ctx, lead)
    first = spawn!(ctx, "first reviewer", user)
    second = spawn!(ctx, "second reviewer", user)
    first_dir = session_dir(ctx, first)
    second_dir = session_dir(ctx, second)
    exact = [%{"repo" => "github.com/example/sprocket", "commit" => String.duplicate("f", 40)}]

    title = ["work-item-create", "--title", "Twice reviewed build"]
    item = cli!(ctx, person, title ++ user)["id"]
    open = ["assign", "--work-item", item] ++ user
    producer = cli!(ctx, person, open ++ ["--subject", "Build", "--session", worker])["id"]
    spare = ["--subject", "Spare build", "--session", worker]
    unrelated = cli!(ctx, person, open ++ spare)["id"]

    card = fn holder, target ->
      ["--subject", "Review", "--session", holder, "--reviews", target]
    end

    first_review = cli!(ctx, person, open ++ card.(first, producer))
    second_review = cli!(ctx, person, open ++ card.(second, producer))
    spare_review = cli!(ctx, person, open ++ card.(second, unrelated))
    assert first_review["reviewsAssignmentId"] == producer
    assert second_review["reviewsAssignmentId"] == producer
    assert spare_review["reviewsAssignmentId"] == unrelated
    [first_review, second_review, spare_review] =
      Enum.map([first_review, second_review, spare_review], & &1["id"])

    read = fn ->
      assert {200, %{"item" => value}} = SimClient.get(ctx.client, "/api/work-items/#{item}")
      hd(value["plan"]["steps"])
    end

    verdict = fn dir, assignment, kind ->
      args = ["attest", assignment, "--kind", "verdict", "--verdict", kind, "--note", kind]
      out = cli!(ctx, dir, args ++ ["--commit-refs", JSON.encode!(exact)])
      id = out["id"] || get_in(out, ["attest", "id"])
      assert is_binary(id), inspect(out)
      id
    end

    confirm = fn source ->
      ["work-item-plan", item, "--step", "built", "--confirm"] ++
        [JSON.encode!([%{"sourceType" => "attest", "sourceId" => source}])]
    end

    step = %{"id" => "built", "title" => "Build reviewed", "status" => "pending"}
    cli!(ctx, claimant, ["work-item-plan", item, "--plan", JSON.encode!(%{"steps" => [step]})])
    cli!(ctx, claimant, ["work-item-plan", item, "--step", "built", "--assignment", producer])
    cli!(ctx, claimant, ["work-item-plan", item, "--step", "built", "--status", "done"])

    approval = verdict.(first_dir, first_review, "reviewed-clean")
    cli!(ctx, claimant, confirm.(approval))
    assert [seal] = read.()["confirmations"]
    assert seal["sourceId"] == approval
    assert seal["confirmedBySession"] == first

    # Changes requested on a different build's review leave the seal.
    verdict.(second_dir, spare_review, "changes-requested")
    assert [%{"sourceId" => ^approval}] = read.()["confirmations"]

    # The second reviewer of the same build asks for changes afterwards.
    withdrawn = verdict.(second_dir, second_review, "changes-requested")
    step = read.()
    assert step["confirmations"] == []
    assert step["status"] == "done"
    assert step["assignmentIds"] == [producer]
    refused!(ctx, claimant, confirm.(approval))
    assert read.()["confirmations"] == []

    shown = cli!(ctx, claimant, ["work-item-get", item])["workItem"]["plan"]["steps"]
    assert hd(shown)["confirmations"] == []

    timeline = cli!(ctx, person, ["work-item-trace", item] ++ user)["timeline"]
    traced = for %{"type" => "attest"} = entry <- timeline, do: entry["id"]
    assert approval in traced and withdrawn in traced
  end

  # A person reads their own reviewed step, but the review that decided it was
  # opened by a process on no work item, so the person may not read it. The
  # history shows the result and the declaration and withholds the verdict.
  defp check_restricted_review(ctx, other, as_other) do
    person = ctx.sandbox.dir
    builder = spawn!(ctx, "their builder", as_other)
    checker = spawn!(ctx, "their reviewer", as_other)
    exact = [%{"repo" => "github.com/example/gadget", "commit" => String.duplicate("e", 40)}]
    item = cli!(ctx, person, ["work-item-create", "--title", "Their review"] ++ as_other)["id"]
    assign = ["assign", "--subject", "Build", "--session", builder, "--work-item", item]
    producer = cli!(ctx, person, assign ++ as_other)["id"]
    process = ["--as-process", "courier", "--owner", other.user_id]
    card = ["assign", "--subject", "Review", "--session", checker, "--reviews", producer]
    card = cli!(ctx, person, card ++ process)
    assert %{"openedByUser" => nil, "openedBySession" => nil, "workItemId" => nil} = card

    expects = %{
      "id" => "review",
      "v" => 1,
      "kind" => "review.verdict",
      "mode" => "current",
      "subject" => %{"producerAssignment" => producer, "target" => %{"commits" => exact}},
      "want" => %{"verdict" => "reviewed-clean"}
    }

    step = %{"id" => "ready", "title" => "Built", "status" => "done", "expects" => [expects]}
    plan = JSON.encode!(%{"steps" => [step]})
    cli!(ctx, session_dir(ctx, builder), ["work-item-plan", item, "--plan", plan])

    approval =
      cli!(ctx, session_dir(ctx, checker), [
        "attest",
        card["id"],
        "--kind",
        "verdict",
        "--verdict",
        "reviewed-clean",
        "--note",
        "Reviewed",
        "--commit-refs",
        JSON.encode!(exact)
      ])

    approval = approval["id"] || get_in(approval, ["attest", "id"])

    assert {200, %{"item" => mine}} = SimClient.get(other, "/api/work-items/#{item}")
    assert hd(mine["plan"]["steps"])["witness"]["state"] == "satisfied"
    refute JSON.encode!(mine) =~ approval

    assert {200, %{"items" => [entry | _]} = page} =
             SimClient.get(other, "/api/work-items/#{item}/witnesses")

    assert page["rowVersion"] == mine["rowVersion"]
    assert %{"current" => true, "state" => "satisfied"} = entry
    assert entry["observation"] == %{"access" => "withheld"}
    assert entry["declaration"] == Map.put(expects, "access", "visible")
    assert entry["manual"] == %{"access" => "visible", "items" => []}
    refute JSON.encode!(page) =~ approval
  end

  # An agent delivers a file on its build assignment, and the plan step that
  # reports the delivery declares the file's exact artifact, its rightful
  # producer and the SHA-256 it should have. Recording the file alone leaves the
  # step waiting: only a read of the stored copy through artifact-content-fetch
  # measures the bytes, and each read updates only the artifact it read. Two
  # files with the same bytes share one stored copy. Rewriting that copy with
  # the same bytes keeps the approval; different bytes make it stale for both
  # files; a missing copy and a shared withdrawal make it unknown for both,
  # while the agent's report stands. A file declared with the wrong digest is
  # contradicted on its first read. The change notices carry only the result,
  # and the scoped history keeps each reading's digest, source and time. A
  # person who cannot read the work can neither read the history nor supply a
  # reading. All fixtures are synthetic.
  defp check_artifact_digest(ctx, user, lead, worker, other, as_other) do
    person = ctx.sandbox.dir
    claimant = session_dir(ctx, lead)
    builder = session_dir(ctx, worker)
    item = cli!(ctx, person, ["work-item-create", "--title", "Delivered file"] ++ user)["id"]
    open = ["assign", "--work-item", item, "--session", worker] ++ user
    producer = cli!(ctx, person, open ++ ["--subject", "Build"])["id"]
    bystander = cli!(ctx, person, open ++ ["--subject", "Other build"])["id"]

    bytes = "synthetic delivered file\n" <> <<0, 1, 255>>
    digest = sha256(bytes)
    mislabelled = "synthetic file with another digest\n"
    wanted_elsewhere = sha256("abc")

    record = fn title, content ->
      out =
        cli!(ctx, builder, [
          "artifact-record",
          "--kind",
          "data",
          "--title",
          title,
          "--path",
          "https://example.org/delivered/#{title}",
          "--work-item",
          item,
          "--produced-by-assignment",
          producer,
          "--content-base64",
          Base.encode64(content)
        ])

      assert out["custody"] == "pinned", inspect(out)
      assert out["contentSha256"] == sha256(content)
      out["artifactId"] || out["id"]
    end

    first = record.("first", bytes)
    second = record.("second", bytes)
    wrong = record.("wrong", mislabelled)
    assert first != second

    # Both files with the same bytes share one stored copy.
    prefix = binary_part(digest, 0, 2)
    assert [blob] = Path.wildcard(Path.join(ctx.base_dir, "**/blobs/#{prefix}/#{digest}"))
    assert File.read!(blob) == bytes

    file = fn id, artifact, want ->
      %{
        "id" => id,
        "v" => 1,
        "kind" => "artifact.digest",
        "mode" => "current",
        "subject" => %{"producerAssignment" => producer, "artifactId" => artifact},
        "want" => %{"sha256" => want}
      }
    end

    entry = file.("file", first, String.upcase(digest))
    normalized = put_in(entry, ["want", "sha256"], digest)
    sibling = file.("copy", second, digest)
    delivered = %{"id" => "delivered", "title" => "File delivered", "status" => "done"}
    checked = %{"id" => "checked", "title" => "Label checked", "status" => "done"}

    plan = fn delivered_expects ->
      JSON.encode!(%{
        "steps" => [
          Map.put(delivered, "expects", delivered_expects),
          Map.put(checked, "expects", [file.("label", wrong, wanted_elsewhere)])
        ]
      })
    end

    # Only the file's own producer, exact artifact and a full SHA-256 declare it.
    for bad <- [
          put_in(entry, ["subject", "producerAssignment"], bystander),
          put_in(entry, ["subject", "artifactId"], "art_00000000-0000-4000-8000-000000000000"),
          put_in(entry, ["want", "sha256"], "abc")
        ] do
      out = refused!(ctx, claimant, ["work-item-plan", item, "--plan", plan.([bad])])
      assert out =~ "artifact.digest"
    end

    refused!(ctx, claimant, ["work-item-plan", item, "--plan", plan.([entry, entry])])
    cli!(ctx, claimant, ["work-item-plan", item, "--plan", plan.([entry, sibling])])

    read = fn ->
      assert {200, %{"item" => value}} = SimClient.get(ctx.client, "/api/work-items/#{item}")
      value
    end

    step = fn id -> Enum.find(read.()["plan"]["steps"], &(&1["id"] == id))["witness"] end
    result = fn witness, id -> Enum.find(witness["results"], &(&1["id"] == id)) end

    witnesses = fn query ->
      assert {200, body} = SimClient.get(ctx.client, "/api/work-items/#{item}/witnesses", query)
      body
    end

    # A recorded digest is not a reading: the step waits for the bytes.
    claim = step.("delivered")
    assert %{"state" => "awaiting", "reportedBy" => %{"kind" => "agent"}} = claim
    assert is_integer(claim["reportedAt"])

    for id <- ["file", "copy"] do
      assert %{"state" => "awaiting", "reason" => "no_observation", "asOf" => nil} =
               result.(claim, id)

      assert %{"authority" => "artifact", "access" => "check", "mode" => "current"} =
               result.(claim, id)
    end

    assert [%{"observation" => nil, "declaration" => declared} = waiting] =
             witnesses.([{"expectationId", "file"}])["items"]

    assert declared == Map.put(normalized, "access", "visible")
    assert waiting["artifacts"] == %{"access" => "visible", "items" => []}

    {:ok, feed} =
      SimClient.changes(ctx.client, %{"classes" => ["work_item."], "workItemId" => item})

    assert {:ok, _, feed} =
             SimClient.await(feed, 0, &(&1["type"] == "subscription_ready"), 10_000)

    # Each call is one read: a refusal is not retried.
    fetch = fn dir, artifact, caller ->
      case run(ctx, dir, ["artifact-content-fetch", artifact] ++ caller) do
        {out, 0} -> {:ok, JSON.decode!(out)}
        {out, _} -> {:refused, out}
      end
    end

    read_back! = fn artifact ->
      assert {:ok, copy} = fetch.(builder, artifact, [])
      assert Base.decode64!(copy["contentBase64"]) == bytes
      assert copy["contentSha256"] == digest
      copy
    end

    # Someone who cannot read the file cannot supply a reading.
    assert {:refused, hidden} = fetch.(person, first, as_other)
    assert hidden =~ "not_found"
    assert step.("delivered") == claim
    assert {404, _} = SimClient.get(other, "/api/work-items/#{item}/witnesses")

    # Reading one file satisfies only that file; the step waits for the copy.
    read_back!.(first)
    after_one = step.("delivered")
    assert result.(after_one, "file")["state"] == "satisfied"
    assert result.(after_one, "copy")["state"] == "awaiting"
    assert after_one["state"] == "awaiting"

    read_back!.(second)
    approved = step.("delivered")
    assert approved["state"] == "satisfied"
    assert approved["reportedAt"] == claim["reportedAt"]
    assert Enum.all?(approved["results"], &(&1["bindingVersion"] == 1))
    {notice, feed} = witnessed(feed, "satisfied")
    assert notice == approved
    refute JSON.encode!(read.()) =~ digest
    refute JSON.encode!(read.()) =~ first

    # The file declared with another digest is contradicted on its first read.
    assert {:ok, %{"contentSha256" => measured}} = fetch.(builder, wrong, [])
    assert measured == sha256(mislabelled)
    label = step.("checked")
    assert label["state"] == "contradicted"
    assert %{"state" => "contradicted", "reason" => "different_digest"} = result.(label, "label")
    assert step.("delivered") == approved

    # The reading's digest, source and time stay in the scoped history.
    [current | _] = witnesses.([{"expectationId", "file"}])["items"]
    reference = %{"artifactId" => first, "sha256" => digest}
    assert %{"current" => true, "state" => "satisfied", "bindingVersion" => 1} = current
    assert current["artifacts"] == %{"access" => "visible", "items" => [reference]}

    assert current["observation"] ==
             Map.merge(reference, %{
               "access" => "visible",
               "authority" => "artifact",
               "source" => "pinned_copy",
               "at" => result.(approved, "file")["asOf"]
             })

    # An unrelated plan edit keeps the readings.
    cli!(ctx, claimant, ["work-item-plan", item, "--plan", plan.([entry, sibling])])
    assert step.("delivered") == approved

    # The stored copy is rewritten with the same bytes: the approval holds.
    replace_blob!(blob, bytes)
    read_back!.(first)
    kept = step.("delivered")
    assert kept["state"] == "satisfied"

    for id <- ["file", "copy"] do
      assert result.(kept, id)["bindingVersion"] == 1
      assert result.(kept, id)["generation"] == result.(approved, id)["generation"]
    end

    # Different bytes in the shared copy make the approval stale for both
    # files. The new reading and the original one both stay in the history.
    replace_blob!(blob, "changed synthetic bytes\n")
    changed_digest = sha256("changed synthetic bytes\n")
    assert {:refused, out} = fetch.(builder, first, [])
    assert out =~ "artifact_sha_mismatch"
    stale = step.("delivered")
    assert stale["state"] == "stale"
    assert stale["reportedAt"] == claim["reportedAt"]

    for id <- ["file", "copy"] do
      assert %{"state" => "stale", "reason" => "bytes_changed", "bindingVersion" => 2} =
               result.(stale, id)
    end

    {notice, feed} = witnessed(feed, "stale")
    assert notice == stale
    refute JSON.encode!(notice) =~ changed_digest

    history = page_all(witnesses, [{"expectationId", "file"}])
    [newest | earlier] = history
    assert %{"current" => true, "state" => "stale", "bindingVersion" => 2} = newest
    assert newest["observation"]["sha256"] == changed_digest
    assert newest["artifacts"]["items"] == [%{"artifactId" => first, "sha256" => changed_digest}]
    assert newest["declaration"] == Map.put(normalized, "access", "visible")
    assert [_ | _] = matched = Enum.filter(earlier, &(&1["observation"]["sha256"] == digest))

    for entry <- matched do
      assert %{"current" => false, "state" => "satisfied"} = entry
      assert entry["artifacts"]["items"] == [reference]
      assert entry["observation"]["source"] == "pinned_copy"
    end

    first_read = result.(approved, "file")["asOf"]
    assert Enum.any?(matched, &(&1["observation"]["at"] == first_read))

    # A missing copy makes the result unknown for both files.
    File.rm!(blob)
    assert {:refused, _} = fetch.(builder, first, [])
    lost = step.("delivered")
    assert lost["state"] == "unknown"
    assert Enum.all?(lost["results"], &(&1["state"] == "unknown"))
    {_, feed} = witnessed(feed, "unknown")

    # Restoring the bytes needs a fresh read of each file.
    replace_blob!(blob, bytes)
    read_back!.(first)
    restored = step.("delivered")
    assert result.(restored, "file")["state"] == "satisfied"
    assert result.(restored, "copy")["state"] == "unknown"
    read_back!.(second)
    assert step.("delivered")["state"] == "satisfied"
    {_, feed} = witnessed(feed, "satisfied")

    # Withdrawing the shared copy makes both results unknown. The report and
    # the step's status stand, and a later read keeps the withdrawal as is.
    reason = ["--reason", "synthetic retirement"]
    cli!(ctx, person, ["artifact-content-tombstone", digest] ++ reason ++ user)
    withdrawn = read.()
    shown = Enum.find(withdrawn["plan"]["steps"], &(&1["id"] == "delivered"))
    assert shown["status"] == "done"
    assert shown["witness"]["state"] == "unknown"
    assert shown["witness"]["reportedAt"] == claim["reportedAt"]
    assert Enum.all?(shown["witness"]["results"], &(&1["reason"] == "withdrawn"))
    {notice, feed} = witnessed(feed, "unknown")
    assert notice == shown["witness"]
    SimClient.disconnect(feed)

    assert {:refused, out} = fetch.(builder, second, [])
    assert out =~ "artifact_tombstoned"
    assert read.()["rowVersion"] == withdrawn["rowVersion"]

    current = Enum.filter(witnesses.([{"stepId", "delivered"}])["items"], & &1["current"])
    assert Enum.sort(Enum.map(current, & &1["expectationId"])) == ["copy", "file"]
    assert Enum.all?(current, &(&1["atVersion"] == withdrawn["rowVersion"]))
    assert Enum.all?(current, &(&1["state"] == "unknown"))
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  # Replaces the stored copy's file as a new file at the same place.
  defp replace_blob!(path, bytes) do
    mode =
      case File.stat(path) do
        {:ok, stat} -> Bitwise.band(stat.mode, 0o777)
        {:error, _} -> 0o444
      end

    staged = path <> ".e2e"
    File.write!(staged, bytes)
    File.chmod!(staged, mode)
    File.rename!(staged, path)
  end

  # Waits for the change notice that carries the step's result in this state.
  defp witnessed(feed, state) do
    assert {:ok, frame, feed} =
             SimClient.await(
               feed,
               0,
               fn f ->
                 steps = get_in(f, ["payload", "plan", "steps"]) || []

                 f["class"] == "work_item.updated" and
                   Enum.any?(steps, &(get_in(&1, ["witness", "state"]) == state))
               end,
               10_000
             )

    {hd(frame["payload"]["plan"]["steps"])["witness"], feed}
  end

  # Every history entry for the filters, following page.oldestCursor.
  defp page_all(witnesses, filters, before \\ nil) do
    query = if before, do: filters ++ [{"before", before}], else: filters
    body = witnesses.(query)

    if body["page"]["hasMoreBefore"],
      do: body["items"] ++ page_all(witnesses, filters, body["page"]["oldestCursor"]),
      else: body["items"]
  end

  # The recorded work becomes an editable plan, visible to the standalone
  # viewer even when it has no conversation selected.
  defp check_plan(ctx, user, lead, worker, item, assignment, other) do
    dir = session_dir(ctx, lead)

    read = fn ->
      assert {200, %{"item" => value}} = SimClient.get(ctx.client, "/api/work-items/#{item}")
      value
    end

    assert read.()["plan"] == nil

    {:ok, feed} =
      SimClient.changes(ctx.client, %{"classes" => ["work_item."], "workItemId" => item})

    assert {:ok, _, feed} =
             SimClient.await(feed, 0, &(&1["type"] == "subscription_ready"), 10_000)

    plan = %{
      "currentStepId" => "draft",
      "steps" => [
        %{"id" => "draft", "title" => "Draft journey orchard", "status" => "pending"},
        %{"id" => "ship", "title" => "Deliver journey", "status" => "pending"}
      ]
    }

    cli!(ctx, dir, ["work-item-plan", item, "--plan", JSON.encode!(plan)])

    assert {:ok, frame, feed} =
             SimClient.await(
               feed,
               0,
               fn f ->
                 f["class"] == "work_item.updated" and
                   get_in(f, ["payload", "plan", "currentStepId"]) == "draft"
               end,
               10_000
             )

    assert get_in(frame, ["refs", "workItemId"]) == item
    initial = read.()["plan"]
    assert initial["updatedBySession"] == lead
    assert initial["currentStepIds"] == ["draft"]
    assert get_in(frame, ["payload", "plan", "currentStepIds"]) == ["draft"]
    assert Enum.all?(initial["steps"], &is_nil(&1["sessionKeys"]))
    assert Enum.all?(initial["steps"], &is_nil(&1["assignmentIds"]))
    assert Enum.map(initial["steps"], & &1["id"]) == ["draft", "ship"]

    cli!(ctx, dir, [
      "work-item-plan",
      item,
      "--step",
      "draft",
      "--status",
      "failed",
      "--reason",
      "Dependency unavailable"
    ])

    assert hd(read.()["plan"]["steps"])["failureReason"] == "Dependency unavailable"
    cli!(ctx, dir, ["work-item-plan", item, "--step", "draft", "--status", "done"])
    assert hd(read.()["plan"]["steps"])["failureReason"] == nil
    assert hd(read.()["plan"]["steps"])["confirmations"] == []

    # Neither the author's own verdict nor a progress note supplies a seal.
    own =
      cli!(
        ctx,
        ctx.sandbox.dir,
        [
          "assign",
          "--subject",
          "Author report",
          "--session",
          lead,
          "--work-item",
          item,
          "--effect-kind",
          "evidence"
        ] ++ user
      )["id"]

    for {actor, part, kind, extra} <- [
          {dir, own, "verdict", ["--verdict", "verified"]},
          {session_dir(ctx, worker), assignment, "progress", []}
        ] do
      report = cli!(ctx, actor, ["attest", part, "--kind", kind, "--note", "Reported"] ++ extra)
      source = report["id"] || get_in(report, ["attest", "id"])
      assert is_binary(source), inspect(report)

      refused!(ctx, dir, [
        "work-item-plan",
        item,
        "--step",
        "draft",
        "--confirm",
        JSON.encode!([%{"sourceType" => "attest", "sourceId" => source}])
      ])
    end

    review =
      cli!(ctx, session_dir(ctx, worker), [
        "attest",
        assignment,
        "--kind",
        "verdict",
        "--verdict",
        "verified",
        "--note",
        "Journey verified",
        "--commit-refs",
        JSON.encode!([%{"repo" => "fixture:/project", "commit" => String.duplicate("a", 40)}])
      ])

    source = review["id"] || get_in(review, ["attest", "id"])
    assert is_binary(source), inspect(review)

    cli!(ctx, dir, [
      "work-item-plan",
      item,
      "--step",
      "draft",
      "--confirm",
      JSON.encode!([%{"sourceType" => "attest", "sourceId" => source}])
    ])

    [seal] = hd(read.()["plan"]["steps"])["confirmations"]
    assert seal["sourceId"] == source
    assert seal["confirmedBySession"] == worker
    assert is_integer(seal["confirmedAt"])

    assert {:ok, sealed_event, feed} =
             SimClient.await(
               feed,
               0,
               fn frame ->
                 frame["class"] == "work_item.updated" and
                   Enum.any?(get_in(frame, ["payload", "plan", "steps"]) || [], fn step ->
                     Enum.any?(step["confirmations"] || [], &(&1["sourceId"] == source))
                   end)
               end,
               10_000
             )

    event_seal =
      sealed_event["payload"]["plan"]["steps"]
      |> Enum.find(&(&1["id"] == "draft"))
      |> Map.fetch!("confirmations")
      |> hd()

    assert event_seal["sourceType"] == "attest"
    assert event_seal["sourceId"] == source
    assert event_seal["confirmedAt"] == seal["confirmedAt"]

    # Reorder preserves stable IDs and evidence. Edit and current-step changes
    # use the same CLI surface as an agent updating its ticket.
    reordered = %{plan | "steps" => Enum.reverse(plan["steps"])}
    reordered = put_in(reordered, ["steps", Access.at(1), "status"], "done")

    reordered =
      Map.merge(reordered, %{"currentStepIds" => ["draft", "ship"], "currentStepId" => "ship"})
    cli!(ctx, dir, ["work-item-plan", item, "--plan", JSON.encode!(reordered)])
    assert Enum.map(read.()["plan"]["steps"], & &1["id"]) == ["ship", "draft"]
    assert List.last(read.()["plan"]["steps"])["confirmations"] == [seal]
    assert read.()["plan"]["currentStepIds"] == ["draft", "ship"]
    assert read.()["plan"]["currentStepId"] == "draft"
    cli!(ctx, dir, ["work-item-plan", item, "--current", "ship"])

    # Active order and primary links are explicit, independent of step order
    # and of the session editing the plan.
    cli!(ctx, dir, ["work-item-plan", item, "--current", "draft", "--current", "ship"])

    cli!(ctx, dir, [
      "work-item-plan",
      item,
      "--step",
      "ship",
      "--session",
      worker,
      "--session",
      lead,
      "--assignment",
      assignment,
      "--assignment",
      own
    ])

    parallel = read.()["plan"]
    assert parallel["currentStepIds"] == ["draft", "ship"]
    assert parallel["currentStepId"] == "draft"
    assert hd(parallel["steps"])["sessionKeys"] == [worker, lead]
    assert hd(parallel["steps"])["assignmentIds"] == [assignment, own]
    assert hd(parallel["steps"])["updatedBySession"] == lead

    assert {:ok, linked_event, feed} =
             SimClient.await(
               feed,
               0,
               fn frame ->
                 frame["class"] == "work_item.updated" and
                   get_in(frame, ["payload", "plan", "currentStepIds"]) == ["draft", "ship"] and
                   Enum.any?(get_in(frame, ["payload", "plan", "steps"]) || [], fn step ->
                     step["sessionKeys"] == [worker, lead] and
                       step["assignmentIds"] == [assignment, own]
                   end)
               end,
               10_000
             )

    assert linked_event["payload"]["plan"]["currentStepId"] == "draft"
    cli_plan = cli!(ctx, dir, ["work-item-get", item])["workItem"]["plan"]
    assert cli_plan == parallel

    cli!(ctx, dir, ["work-item-plan", item, "--step", "ship", "--title", "Deliver orchard result"])

    edited = read.()["plan"]
    assert edited["currentStepIds"] == ["draft", "ship"]
    assert hd(edited["steps"])["sessionKeys"] == [worker, lead]
    assert hd(edited["steps"])["assignmentIds"] == [assignment, own]

    cli!(ctx, dir, ["work-item-plan", item, "--current", "ship", "--current", "draft"])
    assert read.()["plan"]["currentStepIds"] == ["ship", "draft"]

    assert read.()["plan"]["currentStepId"] == "ship"

    assert {200, %{"items" => found}} =
             SimClient.get(ctx.client, "/api/work-items", [{"q", "orchard"}])

    assert Enum.any?(found, &(&1["id"] == item and &1["plan"] == read.()["plan"]))

    assert {200, %{"items" => []}} =
             SimClient.get(ctx.client, "/api/work-items", [{"q", "absent-plan-phrase"}])

    assert {200, %{"items" => linked}} =
             SimClient.get(ctx.client, "/api/work-items", [{"q", "1745"}])

    assert Enum.any?(linked, &(&1["id"] == item))
    assert {404, _} = SimClient.get(other, "/api/work-items/#{item}")

    assert {200, %{"items" => []}} =
             SimClient.get(other, "/api/work-items", [{"q", "orchard"}])

    # An ordinary check observer links its positive observation through the
    # ticket's recorded URL array and the verified revision.
    cli!(ctx, ctx.sandbox.dir, ["learn", "uncle-enzo"] ++ user)
    observer = ["--as-process", "fixture-check", "--owner", ctx.client.user_id]
    link = "https://example.org/pull/1745"
    event = "uncle-enzo/github-watch/pr.checks-completed"

    cli!(
      ctx,
      ctx.sandbox.dir,
      [
        "sentinel",
        "post",
        "--event",
        event,
        "--key",
        "fixture-passed-check",
        "--detail",
        "scope=#{link}",
        "--detail",
        "revision=#{String.duplicate("a", 40)}",
        "--detail",
        "observation=#{JSON.encode!(%{"conclusion" => "success"})}"
      ] ++ observer
    )

    fact =
      cli!(
        ctx,
        ctx.sandbox.dir,
        ["fact-get", "--kind", event, "--scope", link] ++ user
      )["fact"]

    assert is_integer(fact["id"])
    cli!(ctx, dir, ["work-item-plan", item, "--step", "ship", "--status", "done"])

    cli!(ctx, dir, [
      "work-item-plan",
      item,
      "--step",
      "ship",
      "--confirm",
      JSON.encode!([%{"sourceType" => "conditionFact", "sourceId" => to_string(fact["id"])}])
    ])

    [observation] = hd(read.()["plan"]["steps"])["confirmations"]
    assert observation["sourceType"] == "conditionFact"
    assert observation["sourceId"] == to_string(fact["id"])
    assert observation["confirmedByProcess"] == "fixture-check"

    # A current negative verification supersedes the previous positive source.
    cli!(ctx, session_dir(ctx, worker), [
      "attest",
      assignment,
      "--kind",
      "verdict",
      "--verdict",
      "verification-failed",
      "--note",
      "Verification no longer passes"
    ])

    assert List.last(read.()["plan"]["steps"])["confirmations"] == []
    assert List.last(read.()["plan"]["steps"])["status"] == "done"
    before = read.()["plan"]
    SimClient.disconnect(feed)
    assert {:ok, sandbox} = Tightbeam.E2E.Sandbox.restart(ctx.sandbox)
    ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
    assert read.()["plan"] == before
    cli!(ctx, dir, ["work-item-plan", item, "--clear-current"])
    assert read.()["plan"]["currentStepId"] == nil
    assert read.()["plan"]["currentStepIds"] == []
    cli!(ctx, dir, ["work-item-plan", item, "--step", "ship", "--clear-sessions"])
    assert hd(read.()["plan"]["steps"])["sessionKeys"] == []
    assert hd(read.()["plan"]["steps"])["assignmentIds"] == [assignment, own]
    cli!(ctx, dir, ["work-item-plan", item, "--step", "ship", "--clear-assignments"])
    assert hd(read.()["plan"]["steps"])["assignmentIds"] == []
    assert read.()["plan"]["currentStepIds"] == []
    # Older stored documents have only the singular active field. Read them
    # through REST and the CLI, then edit without losing their active state.
    for {legacy_current, expected} <- [{"ship", ["ship"]}, {nil, []}] do
      # Preserve private claim metadata and raw confirmation references by
      # changing only the active fields on the stored document while stopped.
      current_json = JSON.encode!(legacy_current)

      sql =
        "UPDATE work_item_plans SET document=" <>
          "json_set(json_remove(document, '$.currentStepIds'), " <>
          "'$.currentStepId', json('#{current_json}')) WHERE workItemId='#{item}'"

      assert {:ok, _} =
               Tightbeam.E2E.Sandbox.restart(ctx.sandbox, fn ->
                 assert {_, 0} =
                          System.cmd(
                            "sqlite3",
                            ["-cmd", ".timeout 10000", Path.join(ctx.base_dir, "state.db"), sql],
                            stderr_to_stdout: true
                          )

                 :ok
               end)

      assert read.()["plan"]["currentStepIds"] == expected
      assert read.()["plan"]["currentStepId"] == legacy_current
      assert hd(read.()["plan"]["steps"])["confirmations"] == [observation]
      assert cli!(ctx, dir, ["work-item-get", item])["workItem"]["plan"] == read.()["plan"]
      cli!(ctx, dir, ["work-item-plan", item, "--step", "ship", "--status", "done"])
      assert read.()["plan"]["currentStepIds"] == expected
      assert read.()["plan"]["currentStepId"] == legacy_current
      assert hd(read.()["plan"]["steps"])["confirmations"] == [observation]
    end

    cli!(ctx, dir, ["work-item-plan", item, "--plan", "null"])
    assert read.()["plan"] == nil

    # A legacy database has no plan sidecar. Recreate that synthetic schema
    # shape while stopped and verify additive bootstrap preserves the ticket.
    legacy_db = Path.join(ctx.base_dir, "state.db")

    assert {:ok, _} =
             Tightbeam.E2E.Sandbox.restart(ctx.sandbox, fn ->
               assert {_, 0} =
                        System.cmd(
                          "sqlite3",
                          ["-cmd", ".timeout 10000", legacy_db, "DROP TABLE work_item_plans"],
                          stderr_to_stdout: true
                        )

               :ok
             end)

    assert read.()["id"] == item
    assert read.()["plan"] == nil
  end

  # Extend the packaged history journey with a stored crash boundary. These
  # synthetic rows stand in for committed adapter input, not adapter liveness.
  # The package itself upgrades the store and settles the abandoned turn.
  defp recover_open_tool_call(ctx) do
    session = spawn!(ctx, "interrupted-tool", ["--as-user", ctx.client.user_id])
    user = ["--as-user", ctx.client.user_id]

    item =
      cli!(
        ctx,
        ctx.sandbox.dir,
        ["work-item-create", "--title", "Interrupted command"] ++ user
      )["id"]

    read_item = fn ctx ->
      assert {200, %{"item" => value}} = SimClient.get(ctx.client, "/api/work-items/#{item}")
      value
    end

    assignment =
      cli!(
        ctx,
        ctx.sandbox.dir,
        [
          "assign",
          "--session",
          session,
          "--work-item",
          item,
          "--subject",
          "Tool report",
          "--effect-kind",
          "evidence"
        ] ++ user
      )["id"]

    prior = read_item.(ctx)
    client = SimClient.disconnect(ctx.client)
    db = Path.join(ctx.base_dir, "state.db")

    sql! = fn sql ->
      {out, code} =
        System.cmd("sqlite3", ["-cmd", ".timeout 10000", db, sql], stderr_to_stdout: true)

      assert code == 0, "stored crash fixture failed: #{out}"
      :ok
    end

    assert {:ok, sandbox} =
             Sandbox.restart(ctx.sandbox, fn ->
               sql!.("""
               BEGIN;
               ALTER TABLE turns DROP COLUMN toolCoverage;
               INSERT INTO messages (id,sessionKey,role,content,timestamp,llmVisibleMessageId)
               VALUES ('e2e-old-tool-turn','#{session}','user','old',1,'e2e-old-tool-turn'),
                      ('e2e-open-tool-turn','#{session}','user','interrupted',2,'e2e-open-tool-turn');
               INSERT INTO turns
                 (sessionKey,messageId,origin,prompt,status,createdAt,endedAt,publishedAt)
               VALUES ('#{session}','e2e-old-tool-turn','user:#{ctx.client.user_id}','old','canceled',1,1,1);
               INSERT INTO turns
                 (sessionKey,messageId,origin,prompt,status,createdAt,startedAt,owner,harness,jobRef,assignmentId)
               VALUES ('#{session}','e2e-open-tool-turn','user:#{ctx.client.user_id}','interrupted','running',2,2,
                       'e2e-abandoned-owner','claude','#{item}','#{assignment}');
               INSERT INTO tool_calls
                 (id,sessionKey,turnSeq,afterMessageSeq,harnessToolCallId,title,kind,
                  status,truncated,startedAt,endedAt,rowVersion)
               SELECT 'e2e-open-call',sessionKey,seq,
                      (SELECT seq FROM messages WHERE id='e2e-open-tool-turn'),'e2e-open','Pending command','execute',
                      'in_progress','[]',2,NULL,2
               FROM turns WHERE messageId='e2e-open-tool-turn';
               INSERT INTO tool_calls
                 (id,sessionKey,turnSeq,afterMessageSeq,harnessToolCallId,title,kind,
                  status,truncated,startedAt,endedAt,rowVersion)
               SELECT 'e2e-ended-call',sessionKey,seq,
                      (SELECT seq FROM messages WHERE id='e2e-open-tool-turn'),'e2e-ended','Finished command','execute',
                      'completed','[]',2,3,3
               FROM turns WHERE messageId='e2e-open-tool-turn';
               INSERT INTO turn_events
                 (id,sessionKey,turnSeq,turnEventSeq,kind,toolCallId,toolCall,rowVersion,activity)
               SELECT 'te_00000000-0000-0000-0000-000000000001',sessionKey,seq,1,
                 'tool.ended','e2e-ended-call',
                 json_object('id','e2e-ended-call','sessionKey',sessionKey,'turnSeq',seq,
                   'harnessToolCallId','e2e-ended','title','exit 99 secret output'),1,
                 '{"v":1,"mapping":"claude-agent-acp@0.120.1/tool","phase":"ended",
                   "reportedStatus":"completed","termination":null,"covers":["reportedStatus"],
                   "omitted":[],"observedAt":3}'
               FROM turns WHERE messageId='e2e-open-tool-turn';
               COMMIT;
               """)
             end)

    {:ok, client} =
      SimClient.connect(ctx.host, ctx.port, client.token,
        device_id: client.device_id,
        cli_token: client.cli_token
      )

    ctx = %{ctx | client: client, sandbox: sandbox, gateway: sandbox.gateway}

    assert [%{"status" => "failed_unknown", "seq" => seq}] =
             Substrate.query(ctx.base_dir, """
             SELECT status,seq FROM turns WHERE messageId='e2e-open-tool-turn'
             """)

    coverage = fn ->
      Substrate.query(ctx.base_dir, """
      SELECT messageId,toolCoverage FROM turns
      WHERE messageId IN ('e2e-old-tool-turn','e2e-open-tool-turn') ORDER BY messageId
      """)
    end

    assert [
             %{"messageId" => "e2e-old-tool-turn", "toolCoverage" => nil},
             %{"messageId" => "e2e-open-tool-turn", "toolCoverage" => snapshot}
           ] = coverage.()

    assert JSON.decode!(snapshot) == %{"v" => 1, "openCalls" => ["e2e-open"]}

    path = "/api/sessions/#{URI.encode(session, &URI.char_unreserved?/1)}"

    assert {200, %{"item" => call}} =
             SimClient.get(ctx.client, path <> "/tool-calls/e2e-open-call")

    assert call["status"] == "in_progress"
    assert call["endedAt"] == nil
    assert call["activity"] == nil
    refute Map.has_key?(call, "toolCoverage")
    assert {200, events} = SimClient.get(ctx.client, path <> "/turn-events", turnSeq: seq)
    assert [event] = Enum.filter(events["items"], &(&1["kind"] == "tool.ended"))
    assert event["toolCall"]["harnessToolCallId"] == "e2e-ended"

    # Recovery crosses the real terminal publication boundary for the linked
    # item. Its public running summary changes without inventing a tool result.
    recovered = read_item.(ctx)
    assert recovered["running"] == false
    assert recovered["rowVersion"] > prior["rowVersion"]
    refute JSON.encode!(recovered) =~ "toolCoverage"
    refute JSON.encode!(recovered) =~ "openCalls"
    assert cli!(ctx, ctx.sandbox.dir, ["work-item-get", item] ++ user)["workItem"] == recovered

    assert {200, %{"item" => ended}} =
             SimClient.get(ctx.client, path <> "/tool-calls/e2e-ended-call")

    assert ended["status"] == "completed"
    assert ended["endedAt"] == 3

    # Public declarations bind the real assignment, turn and case-sensitive
    # harness call ID. The event is a stored adapter report, never an OS receipt.
    entry = fn id, call, want ->
      %{
        "id" => id,
        "v" => 1,
        "kind" => "adapter.tool",
        "mode" => "occurrence",
        "subject" => %{"sessionKey" => session, "turnSeq" => seq, "harnessToolCallId" => call},
        "want" => want
      }
    end

    completed = %{"reportedStatus" => "completed"}

    entries = [
      entry.("report", "e2e-ended", completed),
      entry.("different", "e2e-ended", %{"reportedStatus" => "failed"}),
      entry.("exit", "e2e-ended", Map.put(completed, "exitCode", 99)),
      entry.("open", "e2e-open", completed),
      entry.("absent", "E2E-ended", completed)
    ]

    plan = %{
      "steps" => [
        %{
          "id" => "check",
          "title" => "What did this tool report?",
          "status" => "done",
          "expects" => entries
        }
      ]
    }

    cli!(ctx, ctx.sandbox.dir, ["work-item-plan", item, "--plan", JSON.encode!(plan)] ++ user)
    recovered = read_item.(ctx)
    [step] = recovered["plan"]["steps"]
    assert step["status"] == "done"
    assert step["confirmations"] == []
    results = Map.new(step["witness"]["results"], &{&1["id"], &1})
    assert results["report"]["state"] == "satisfied"
    assert results["report"]["authority"] == "adapter"
    assert results["different"]["state"] == "contradicted"

    for id <- ~w(exit open) do
      assert results[id]["state"] == "unknown"
      assert results[id]["reason"] == "incomplete"
    end

    assert results["absent"]["state"] == "unknown"
    assert results["absent"]["reason"] == "unavailable"
    history_path = "/api/work-items/#{item}/witnesses"
    assert {200, history} = SimClient.get(ctx.client, history_path)
    report = Enum.find(history["items"], &(&1["expectationId"] == "report"))
    assert report["declaration"]["access"] == "visible"
    assert report["observation"]["authority"] == "adapter"
    assert report["observation"]["eventId"] == event["id"]
    assert report["observation"]["reportedStatus"] == "completed"
    assert report["observation"]["termination"] == nil
    refute JSON.encode!(history) =~ "exit 99 secret output"
    refute JSON.encode!(history) =~ "executionId"

    for id <- ~w(open absent) do
      gap = Enum.find(history["items"], &(&1["expectationId"] == id))
      assert gap["observation"] == nil
    end

    before = coverage.()
    client = SimClient.disconnect(ctx.client)
    assert {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
    assert coverage.() == before

    {:ok, client} =
      SimClient.connect(ctx.host, ctx.port, client.token,
        device_id: client.device_id,
        cli_token: client.cli_token
      )

    ctx = %{ctx | client: client, sandbox: sandbox, gateway: sandbox.gateway}
    assert read_item.(ctx) == recovered

    assert {200, %{"item" => ^call}} =
             SimClient.get(ctx.client, path <> "/tool-calls/e2e-open-call")

    assert {200, events} = SimClient.get(ctx.client, path <> "/turn-events", turnSeq: seq)
    assert [event] = Enum.filter(events["items"], &(&1["kind"] == "tool.ended"))
    assert event["toolCall"]["harnessToolCallId"] == "e2e-ended"

    assert {200, ^history} = SimClient.get(ctx.client, history_path)
    # No replay or recovery manufactures an event or a stronger execution proof.
    ctx
  end

  # Short ids resolve against what the caller can already read: a process that
  # reads an assignment by its full id reads it by its short id too, and so
  # does a second person, who otherwise finds the short id names nothing. Typed
  # selectors (execution-map-select --under, mementos --record) take short
  # ids as well.
  defp check_principals(ctx, user, as_other, item, short_item, assignment) do
    person = ctx.sandbox.dir
    process = ["--as-process", "courier"]
    full = cli!(ctx, person, ["assignment-get", assignment] ++ process)
    assert full["id"] == assignment
    assert cli!(ctx, person, ["assignment-get", short(assignment)] ++ process) == full

    # Whatever the second person's read of the full id gives, the short id
    # gives the same: the same item, or the same refusal as an unknown id,
    # naming neither a match nor the full id.
    case run(ctx, person, ["work-item-get", item] ++ as_other, false) do
      {out, 0} ->
        assert id_of(cli!(ctx, person, ["work-item-get", short_item] ++ as_other)) ==
                 id_of(JSON.decode!(out))

      _ ->
        hidden = refused!(ctx, person, ["work-item-get", short_item] ++ as_other)
        assert hidden =~ short_item
        refute hidden =~ "(matches"
        refute hidden =~ item
    end

    subtree = cli!(ctx, person, ["execution-map-select", "--under", short_item] ++ user)
    assert JSON.encode!(subtree) =~ item

    record = ["mementos", "--record"]

    assert cli!(ctx, person, record ++ ["work_item:#{short_item}"] ++ user) ==
             cli!(ctx, person, record ++ ["work_item:#{item}"] ++ user)

    assert cli!(ctx, person, record ++ ["assignment:#{short(assignment)}"] ++ user) ==
             cli!(ctx, person, record ++ ["assignment:#{assignment}"] ++ user)
  end

  # Where a read shows a person only what they can see, a short id counts only
  # those rows. The second person's own work item shares its short id with a
  # hidden copy of the owner's, and their own agent holds an assignment linked
  # to no work item that the owner opened, so the person neither opened it nor
  # owns a work item for it; each shortened read matches the full-id read.
  defp check_scoped_reads(ctx, user, as_other, owners_item) do
    person = ctx.sandbox.dir
    mine = cli!(ctx, person, ["work-item-create", "--title", "Their work"] ++ as_other)["id"]
    twin = short(mine) <> "-0000-4000-8000-00000000e2e1"
    copy_row!(ctx, "work_items", "id", owners_item, twin)

    trace = fn id -> cli!(ctx, person, ["work-item-trace", id] ++ as_other) end
    full = trace.(mine)
    assert ids_in(full) =~ mine
    assert ids_in(trace.(short(mine))) == ids_in(full)

    agent = spawn!(ctx, "their agent", as_other)
    assign = ["assign", "--subject", "Unlinked", "--session", agent] ++ user
    unlinked = cli!(ctx, person, assign)["id"]
    [_, owner] = user
    opened = cli!(ctx, person, ["assignment-get", unlinked] ++ user)
    assert %{"openedByUser" => ^owner, "holderKey" => ^agent, "workItemId" => nil} = opened

    select = fn id ->
      cli!(ctx, person, ["execution-map-select", "--assignments", id] ++ as_other)
    end

    full = select.(unlinked)
    assert ids_in(full) =~ unlinked
    assert ids_in(select.(short(unlinked))) == ids_in(full)
  end

  # The full row ids a read names, in order of first appearance.
  defp ids_in(result) do
    ~r/(?:asg|wi)_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
    |> Regex.scan(JSON.encode!(result))
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.join(" ")
  end

  # A short id that names no row is refused as an unknown id is today. One
  # that names several rows is refused with every matching id. Full ids still
  # name their own row.
  defp check_unknown_and_ambiguous_ids(ctx, user, item, assignment) do
    person = ctx.sandbox.dir
    unknown = refused!(ctx, person, ["work-item-get", "wi_00000000"] ++ user)
    assert unknown =~ "wi_00000000"
    refute unknown =~ "(matches"

    twin_item = binary_part(item, 0, 11) <> "-0000-4000-8000-00000000e2e0"
    twin_assignment = binary_part(assignment, 0, 12) <> "-0000-4000-8000-00000000e2e0"
    copy_row!(ctx, "work_items", "id", item, twin_item)
    copy_row!(ctx, "assignments", "id", assignment, twin_assignment)

    for {verb, full, twin} <- [
          {"work-item-get", item, twin_item},
          {"assignment-get", assignment, twin_assignment}
        ] do
      out = refused!(ctx, person, [verb, short(full)] ++ user)
      assert out =~ "unknown id: #{short(full)} (matches"
      assert out =~ full
      assert out =~ twin
      assert id_of(cli!(ctx, person, [verb, full] ++ user)) == full
    end
  end

  # A bare s_<id> shared by two session keys is refused with both keys; the
  # exact key still opens on its session. A key that itself looks bare
  # resolves to itself even when another key ends with it.
  defp check_session_keys(ctx, user, as_other, worker, bare_worker, short_item) do
    person = ctx.sandbox.dir
    shadow = "agent:e2e:shadow " <> bare_worker
    copy_row!(ctx, "sessions", "sessionKey", worker, shadow)

    assign = ["assign", "--subject", "Again", "--work-item", short_item] ++ user
    out = refused!(ctx, person, assign ++ ["--session", bare_worker])
    assert out =~ "unknown sessionKey: #{bare_worker} (matches"
    assert out =~ worker
    assert out =~ shadow

    assert cli!(ctx, person, assign ++ ["--session", worker])["holderKey"] == worker

    # cancel shows a person only the sessions they can see: neither key is
    # theirs, so the bare id names no session for them.
    cancel = ["cancel-turn", "--session", bare_worker] ++ as_other
    out = refused!(ctx, person, cancel)
    assert out =~ "unknown sessionKey: #{bare_worker}"
    refute out =~ "(matches"

    exact = "s_0e2e0e2e"
    copy_row!(ctx, "sessions", "sessionKey", worker, exact)
    copy_row!(ctx, "sessions", "sessionKey", worker, "agent:e2e:shadow " <> exact)
    assert cli!(ctx, person, assign ++ ["--session", exact])["holderKey"] == exact

    out = refused!(ctx, person, assign ++ ["--session", "s_0e2effff"])
    assert out =~ "unknown sessionKey: s_0e2effff"
    refute out =~ "(matches"
  end

  # artifact-get reads back one recorded row through the gateway's artifact
  # detail route. The recorder, another of the owner's agents and the owner
  # all read the same row. An unknown kind is refused with the valid kinds and
  # records nothing.
  defp check_artifacts(ctx, user, as_other, lead, worker_dir, item, short_item) do
    person = ctx.sandbox.dir
    File.write!(Path.join(worker_dir, "report.md"), "# Report\n")

    record = [
      "artifact-record",
      "--title",
      "Report",
      "--path",
      "report.md",
      "--work-item",
      short_item
    ]

    recorded = cli!(ctx, worker_dir, record ++ ["--kind", "report"])
    id = recorded["artifactId"] || recorded["id"]
    assert is_binary(id)

    row = cli!(ctx, worker_dir, ["artifact-get", id])
    assert %{"resource" => "artifacts", "item" => artifact} = row
    assert artifact["artifactId"] == id
    assert artifact["title"] == "Report"
    assert artifact["kind"] == "report"
    assert artifact["workItemId"] == item
    assert cli!(ctx, session_dir(ctx, lead), ["artifact-get", id]) == row
    assert cli!(ctx, person, ["artifact-get", id] ++ user) == row

    # Another person cannot read the owner's artifact. --as-user takes an
    # organization credential, as accounts show does; a session's is refused.
    refused!(ctx, person, ["artifact-get", id] ++ as_other)
    out = refused!(ctx, worker_dir, ["artifact-get", id] ++ user)
    assert out =~ "requires an organization credential"

    missing =
      refused!(ctx, worker_dir, ["artifact-get", "art_00000000-0000-4000-8000-000000000000"])

    assert missing =~ "not_found"

    out = refused!(ctx, worker_dir, record ++ ["--kind", "screenshot"])
    assert out =~ "invalid_artifact_kind"
    assert out =~ "artifact kind must be one of spec, report, doc, data, other"

    listed = cli!(ctx, person, ["artifacts", "--work-item", item] ++ user)["artifacts"]
    assert Enum.map(listed, &(&1["id"] || &1["artifactId"])) == [id]
  end

  defp check_help(ctx) do
    for verb <- ["assign", "dispatch"] do
      assert help(ctx, verb) =~ @effect_kinds
    end

    assert help(ctx, "attest") =~ "--assignment <assignmentId> is accepted"
    assert help(ctx, "artifact-get") =~ "artifact-get <artifactId>"
  end

  defp enroll(ctx, name) do
    device = name <> "-device"
    opts = [device_id: device, claimed_name: name]
    assert {:error, "pair_pending"} = SimClient.pair(ctx.host, ctx.port, opts)

    assert {200, _} =
             SimClient.post_json_as(ctx.client, ctx.client.cli_token, "/agent/dispatch", %{
               "verb" => "approve-device",
               "asUser" => ctx.client.user_id,
               "params" => %{"deviceId" => device}
             })

    {:ok, %{token: token, user_id: ^name}} = SimClient.pair(ctx.host, ctx.port, opts)
    {:ok, client} = SimClient.connect(ctx.host, ctx.port, token, device_id: device)
    on_exit(fn -> SimClient.disconnect(client) end)
    refute client.is_admin
    client
  end

  defp help(ctx, verb) do
    {out, code} = run(ctx, ctx.sandbox.dir, ["help", verb])
    assert code == 0, "tightbeam help #{verb} exited #{code}: #{out}"
    out
  end

  # work-item-get wraps its row; assignment-get prints it bare.
  defp id_of(%{"workItem" => %{"id" => id}}), do: id
  defp id_of(%{"id" => id}), do: id

  defp short(id), do: id |> String.split("-") |> hd()

  # Seeds a copy of one row under a new key, as another row sharing a prefix
  # or suffix would exist in a long-lived organization.
  defp copy_row!(ctx, table, key, from, to) do
    clear = if table == "sessions", do: ", cliToken = NULL, handle = NULL", else: ""

    sql = """
    CREATE TEMP TABLE e2e_copy AS SELECT * FROM #{table} WHERE #{key} = '#{from}';
    UPDATE e2e_copy SET #{key} = '#{to}'#{clear};
    INSERT INTO #{table} SELECT * FROM e2e_copy;
    SELECT changes();
    """

    {out, code} =
      System.cmd("sqlite3", ["-cmd", ".timeout 10000", Path.join(ctx.base_dir, "state.db"), sql],
        stderr_to_stdout: true
      )

    assert code == 0 and String.trim(out) == "1", "seeding #{table} #{to} failed: #{out}"
  end

  # Decision requests filed on the work, with and without a concise ask: the
  # full question carries the context, the concise ask is just the ask. The
  # concise ask is optional and stored whole, however long. The detail and list
  # commands return it next to the question. A cannot-proceed request the gateway
  # files carries its own concise ask.
  defp decision_requests_on_the_work(ctx, item, user_part, lead_part, lead, worker) do
    owner = ["--as-user", ctx.client.user_id]
    person = ctx.sandbox.dir
    worker_dir = session_dir(ctx, worker)
    lead_dir = session_dir(ctx, lead)

    question =
      "The migration renames the export folder. Existing scripts read the old " <>
        "name, and the new name matches the product docs. Keep the old name, " <>
        "or move to the new one and update the scripts?"

    # Far past one or two sentences: the length is guidance, never a limit.
    long_ask = String.trim_trailing(String.duplicate("Keep the old export folder name? ", 600))
    assert String.length(long_ask) > 16_000

    concise =
      cli!(
        ctx,
        worker_dir,
        ["operator-ask", "--question", question, "--concise-ask", long_ask] ++
          ["--assignment", user_part, "--options", "Keep,Rename"]
      )

    plain =
      cli!(
        ctx,
        worker_dir,
        ["operator-ask", "--question", "Ship the rename without a concise ask?"] ++
          ["--work-item", item]
      )

    [concise_id, plain_id] = Enum.map([concise, plain], &request_id/1)

    detail = fn id ->
      cli!(ctx, person, ["decision-request", "--request", id] ++ owner)["decisionRequest"]
    end

    assert %{"question" => ^question, "conciseAsk" => ^long_ask} = detail.(concise_id)
    assert %{"conciseAsk" => nil} = detail.(plain_id)

    listed = by_id(cli!(ctx, person, ["decision-requests", "--status", "open"] ++ owner))
    assert %{"question" => ^question, "conciseAsk" => ^long_ask} = listed[concise_id]
    assert Map.has_key?(listed[plain_id], "conciseAsk") and listed[plain_id]["conciseAsk"] == nil

    # One agent asks another, with a concise ask.
    agent_question =
      "The lead part depends on the folder name. The operator is deciding now; " <>
        "should this part wait for the ruling or proceed on the old name?"

    agent_ask = "Wait for the ruling or proceed on the old name?"

    agent =
      cli!(
        ctx,
        worker_dir,
        ["ask", "--session", lead, "--question", agent_question] ++
          ["--concise-ask", agent_ask, "--about", lead_part]
      )

    agent_id = request_id(agent)

    # The worker cannot proceed on the lead's part: the gateway files the
    # request to the lead with its own concise ask.
    cli!(
      ctx,
      worker_dir,
      ["attest", lead_part, "--kind", "cannot-proceed", "--note", "Waiting on the folder name"] ++
        ["--release-fact-kind", "e2e-folder-named", "--release-fact-scope", lead_part] ++
        ["--release-fact-principal-ref", "session:#{lead}"]
    )

    lead_open = cli!(ctx, lead_dir, ["decision-requests", "--status", "open"])
    lead_listed = by_id(lead_open)

    assert %{"question" => ^agent_question, "conciseAsk" => ^agent_ask} = lead_listed[agent_id]

    assert [%{"id" => blocked_id, "conciseAsk" => blocked_ask, "question" => blocked_question}] =
             for(
               r <- Map.values(lead_listed),
               r["id"] != agent_id and r["assignmentId"] == lead_part,
               do: r
             )

    assert blocked_question =~ "Waiting on the folder name"
    assert is_binary(blocked_ask) and blocked_ask != ""

    assert %{"conciseAsk" => ^agent_ask} =
             cli!(ctx, lead_dir, ["decision-request", "--request", agent_id])["decisionRequest"]

    # The request filed on the work item alone names no assignment.
    [concise_id, agent_id, blocked_id]
  end

  defp request_id(filed) do
    filed["requestId"] || filed["id"] || get_in(filed, ["decisionRequest", "id"]) ||
      flunk("no decision request id in #{inspect(filed)}")
  end

  defp by_id(%{"decisionRequests" => requests}), do: Map.new(requests, &{&1["id"], &1})

  # `run --witness` through the packaged CLI and the installed supervisor. A
  # synthetic command writes known, different bytes to stdout and stderr,
  # appends one line per launch to a file in its directory, and exits 7. Its
  # argv carries an empty argument. Every evidence check reads the structured
  # receipt (`run --witness --receipt`), computed independently here: the
  # tightbeam-argv-v1 digest, the kernel's directory, the exit code and each
  # stream's exact byte count and SHA-256. The first run belongs to the session
  # alone and only that session can read it. A later run is bound explicitly
  # to an assignment the runner holds and a step on its work item's plan, and
  # is readable through that assignment's existing visibility; a run with no
  # --assignment takes the one assignment the runner holds. The same key with
  # the same command returns the existing execution without launching again,
  # also after the opener finishes the assignment those runs were bound to. A
  # different command under a key, an unknown step and another session's
  # assignment are refused before anything launches.
  #
  # A plan step cannot yet declare a command receipt: work-item-plan refuses a
  # command.receipt expectation naming the bound run. Until one can, a
  # receipt settling refreshes nothing on its work item, so the item's version,
  # plan and witness history stay exactly as they were: after the bound and
  # implicit runs settle, after the refused declaration, after replays, and
  # when a gateway restart settles a bound run as unknown.
  defp check_witnessed_commands(ctx, user, as_other, lead) do
    runner = spawn!(ctx, "command runner", user)
    runner_dir = session_dir(ctx, runner)
    lead_dir = session_dir(ctx, lead)
    stranger_dir = session_dir(ctx, spawn!(ctx, "their reader", as_other))

    out = "witnessed stdout\n"
    err = "witness err"

    script =
      ~s(printf 'launch\\n' >> launches; printf '#{String.trim_trailing(out)}\\n'; ) <>
        ~s(printf '#{err}' >&2; exit 7)

    argv = ["/bin/sh", "-c", script, "witness-probe", ""]
    launches = fn -> File.read(Path.join(runner_dir, "launches")) end
    {real_dir, 0} = System.cmd("pwd", ["-P"], cd: runner_dir)
    real_dir = String.trim_trailing(real_dir, "\n")

    expected_argv = %{
      "encoding" => "tightbeam-argv-v1",
      "count" => length(argv),
      "sha256" => argv_digest(argv)
    }

    expected_streams = %{
      "stdout" => %{"state" => "complete", "bytes" => byte_size(out), "sha256" => sha256(out)},
      "stderr" => %{"state" => "complete", "bytes" => byte_size(err), "sha256" => sha256(err)}
    }

    # Session-only: the runner holds no assignment, so nothing supplies one.
    run = ["run", "--witness", "--key", "e2e-session-only", "--"] ++ argv
    {code, stdout, stderr} = witness_run(ctx, runner_dir, run)
    assert code == 7, "run --witness exited #{code}: #{stderr}"
    assert stdout == out
    assert String.contains?(stderr, err), stderr
    [_, solo] = Regex.run(~r/witnessed execution (\S+); read it with/, stderr)
    assert launches.() == {:ok, "launch\n"}

    receipt = finished_receipt(ctx, runner_dir, solo)

    assert %{
             "schemaVersion" => 1,
             "executionId" => ^solo,
             "holderSessionKey" => ^runner,
             "assignmentId" => nil,
             "stepId" => nil,
             "state" => "finished",
             "reason" => nil
           } = receipt

    measured = receipt["measured"]
    assert receipt["request"]["argv"] == expected_argv
    assert measured["argv"] == expected_argv
    assert receipt["request"]["cwd"] == real_dir
    assert measured["cwd"] == real_dir
    assert %{"kind" => "local", "host" => host} = receipt["request"]["placement"]
    assert is_binary(host) and host != ""
    assert receipt["request"]["channel"] == "gateway-launch"
    assert %{"exitCode" => 7, "signal" => nil, "environment" => "caller"} = measured
    assert is_integer(measured["osPid"]) and measured["osPid"] > 0
    assert measured["streams"] == expected_streams
    assert is_integer(receipt["startedAt"]) and receipt["finishedAt"] >= receipt["startedAt"]

    # The session directory is in no git working tree. git exits alike for
    # "not a repository" and for a refusal, so each observation is either
    # no_working_tree or unavailable with its reason, never an observed tree,
    # and nothing is filled in for the repository.
    outside_tree = measured["workingTree"]
    assert Map.take(outside_tree, ~w(repo commit coverage)) ==
             %{"repo" => nil, "commit" => nil, "coverage" => nil}

    for side <- ~w(before after), do: assert_not_observed(outside_tree[side])

    # Neither the arguments nor the output are in the receipt.
    refute JSON.encode!(receipt) =~ "witnessed stdout"
    refute JSON.encode!(receipt) =~ "witness-probe"

    # Scoped lookup: a session-only receipt is the runner's alone.
    for dir <- [lead_dir, stranger_dir] do
      assert refused!(ctx, dir, ["run", "--witness", "--receipt", solo]) =~
               "no visible witnessed execution"
    end

    # Same key, same command: the existing execution and its status come back
    # and nothing launches again.
    {code, stdout, stderr} = witness_run(ctx, runner_dir, run)
    assert {code, stdout} == {7, ""}, stderr
    assert stderr =~ "execution #{solo} already exists for this key"
    assert stderr =~ "it was not run again"
    assert launches.() == {:ok, "launch\n"}
    assert receipt(ctx, runner_dir, solo) == receipt

    # Same key, different command: refused, nothing launches.
    conflict = ["run", "--witness", "--key", "e2e-session-only", "--", "/bin/sh", "-c", script]
    {code, stdout, _stderr} = witness_run(ctx, runner_dir, conflict)
    assert {code, stdout} == {125, ""}
    assert launches.() == {:ok, "launch\n"}

    # Explicit assignment and step binding.
    item = cli!(ctx, ctx.sandbox.dir, ["work-item-create", "--title", "Witnessed run"] ++ user)
    item = id_of(item)
    assign = ["assign", "--subject", "Measure", "--session", runner, "--work-item", item]
    assignment = cli!(ctx, lead_dir, assign)["id"]
    steps = [%{"id" => "measure", "title" => "Measure the probe", "status" => "pending"}]
    cli!(ctx, runner_dir, ["work-item-plan", item, "--plan", JSON.encode!(%{"steps" => steps})])
    planned = plan_state(ctx, item)
    assert {_, %{"steps" => [%{"id" => "measure", "status" => "pending"} = step]}, []} = planned
    refute Map.has_key?(step, "witness")

    # A step that is not on the plan, and an assignment the runner does not
    # hold, refuse before launch.
    for {binding, key} <- [
          {["--assignment", assignment, "--step", "absent"], "e2e-absent-step"},
          {["--assignment", other_assignment(ctx, lead, user)], "e2e-not-holder"}
        ] do
      bad = ["run", "--witness", "--key", key] ++ binding ++ ["--"] ++ argv
      {code, stdout, _stderr} = witness_run(ctx, runner_dir, bad)
      assert {code, stdout} == {125, ""}
      assert launches.() == {:ok, "launch\n"}
    end

    bound =
      ["run", "--witness", "--key", "e2e-bound", "--assignment", assignment] ++
        ["--step", "measure", "--"] ++ argv

    {code, stdout, stderr} = witness_run(ctx, runner_dir, bound)
    assert {code, stdout} == {7, out}, stderr
    [_, tied] = Regex.run(~r/witnessed execution (\S+); read it with/, stderr)
    assert tied != solo
    assert launches.() == {:ok, "launch\nlaunch\n"}

    tied_receipt = finished_receipt(ctx, runner_dir, tied)

    assert %{
             "executionId" => ^tied,
             "holderSessionKey" => ^runner,
             "assignmentId" => ^assignment,
             "stepId" => "measure",
             "state" => "finished"
           } = tied_receipt

    assert tied_receipt["request"]["argv"] == expected_argv
    assert tied_receipt["measured"]["argv"] == expected_argv
    assert tied_receipt["measured"]["exitCode"] == 7
    assert tied_receipt["measured"]["streams"] == expected_streams
    assert tied_receipt["request"]["requestSha256"] != receipt["request"]["requestSha256"]

    # Assigned: the receipt follows the assignment's existing visibility, which
    # lets sessions read assignments, so the two sessions refused the
    # session-only receipt above both read this one, exactly as recorded.
    assert receipt(ctx, lead_dir, tied) == tied_receipt
    assert receipt(ctx, stranger_dir, tied) == tied_receipt

    # The bound receipt settled with its exit and complete streams; with no
    # step able to declare it, the work item is exactly as it was planned.
    assert plan_state(ctx, item) == planned

    # Declaring that receipt on its own step, by its producing assignment, is
    # refused, and the refusal changes nothing on the work item.
    receipt_step =
      Map.put(hd(steps), "expects", [
        %{
          "v" => 1,
          "id" => "exit",
          "kind" => "command.receipt",
          "mode" => "occurrence",
          "subject" => %{"executionId" => tied, "producerAssignment" => assignment},
          "want" => %{"exitCode" => 7}
        }
      ])

    declare = ["work-item-plan", item, "--plan", JSON.encode!(%{"steps" => [receipt_step]})]
    assert refused!(ctx, runner_dir, declare) =~ "expects requires"
    assert plan_state(ctx, item) == planned

    # Reusing the bound key returns that execution, still without a launch.
    {code, stdout, stderr} = witness_run(ctx, runner_dir, bound)
    assert {code, stdout} == {7, ""}, stderr
    assert stderr =~ "execution #{tied} already exists for this key"
    assert launches.() == {:ok, "launch\nlaunch\n"}

    # With no --assignment, the one open assignment the runner holds supplies
    # accounting.
    implicit = ["run", "--witness", "--key", "e2e-implicit", "--"] ++ argv
    {code, stdout, stderr} = witness_run(ctx, runner_dir, implicit)
    assert {code, stdout} == {7, out}, stderr
    [_, held] = Regex.run(~r/witnessed execution (\S+); read it with/, stderr)
    three = "launch\nlaunch\nlaunch\n"
    assert launches.() == {:ok, three}
    held_receipt = finished_receipt(ctx, runner_dir, held)
    assert %{"assignmentId" => ^assignment, "stepId" => nil} = held_receipt
    assert held_receipt["measured"]["streams"] == expected_streams
    assert plan_state(ctx, item) == planned

    # The accounting changes: the opener finishes the assignment the runs were
    # bound to. Repeating each original request unchanged under its key still
    # returns its one execution, as recorded, and runs nothing.
    cli!(ctx, lead_dir, ["revoke-assignment", assignment, "--reason", "Measured"])
    refute cli!(ctx, lead_dir, ["assignment-get", assignment])["state"] == "open"
    recorded = Enum.sort([solo, tied, held])
    assert executions(ctx, runner) == recorded
    revoked = plan_state(ctx, item)

    for {request, execution, before} <- [
          {bound, tied, tied_receipt},
          {implicit, held, held_receipt}
        ] do
      {code, stdout, stderr} = witness_run(ctx, runner_dir, request)
      assert {code, stdout} == {7, ""}, stderr
      assert stderr =~ "execution #{execution} already exists for this key"
      assert stderr =~ "it was not run again"
      assert receipt(ctx, runner_dir, execution) == before
    end

    assert launches.() == {:ok, three}
    assert executions(ctx, runner) == recorded

    # A changed input under either key is still a conflict and runs nothing.
    for key <- ["e2e-bound", "e2e-implicit"] do
      changed = ["run", "--witness", "--key", key, "--", "/bin/sh", "-c", script]
      {code, stdout, _stderr} = witness_run(ctx, runner_dir, changed)
      assert {code, stdout} == {125, ""}
    end

    assert launches.() == {:ok, three}
    assert executions(ctx, runner) == recorded
    assert plan_state(ctx, item) == revoked

    check_witnessed_working_tree(ctx, runner, runner_dir)
    check_witnessed_restart(ctx, lead_dir, runner, runner_dir, item)
  end

  # The gateway restarts while a run bound to an assignment and plan step is
  # still running. The launch channel does not survive it, so the receipt is
  # started_unknown with its reason and no exit, never finished. When the
  # command later exits, the supervisor can no longer report it, the caller is
  # told no trustworthy result was recorded, and the receipt stays unknown. The
  # same key replays that unknown receipt with status 124 and runs nothing. The
  # work item's version, plan and witness history never change. Returns the
  # context after the restart.
  #
  # Not asserted yet, for the slice that admits command.receipt declarations:
  # a step declaring this bound receipt (by its producing assignment, wanting
  # an exit code) reads awaiting while it runs and moves to unknown with
  # reason incomplete, without a manual plan write, when the restart settles
  # it, as it moves to satisfied or contradicted when an exit settles it; the
  # work item's version advances once per such change and a work_item.updated
  # notice carries the step; a session-only receipt cannot be declared and its
  # settlement changes no work item; a same-key replay changes nothing.
  defp check_witnessed_restart(ctx, lead_dir, runner, runner_dir, item) do
    dir = Path.join(runner_dir, "witness-restart")
    File.mkdir_p!(dir)
    launches = fn -> File.read(Path.join(dir, "launches")) end

    script =
      ~s(printf 'launch\\n' >> launches; ) <>
        ~s(while [ ! -e release ]; do sleep 0.1; done; exit 3)

    argv = ["/bin/sh", "-c", script]

    assign = ["assign", "--subject", "Measure across a restart", "--session", runner]
    assignment = cli!(ctx, lead_dir, assign ++ ["--work-item", item])["id"]
    before = plan_state(ctx, item)

    request =
      ["run", "--witness", "--key", "e2e-restart", "--assignment", assignment] ++
        ["--step", "measure", "--"] ++ argv

    # The CLI names the execution only when it returns; read its admitted id.
    admitted = fn ->
      sql =
        "SELECT executionId FROM command_executions WHERE holderSessionKey='#{runner}' " <>
          "AND assignmentId='#{assignment}' AND witnessRequest IS NOT NULL"

      case Substrate.query(ctx.base_dir, sql) do
        [%{"executionId" => id}] -> id
        [] -> nil
      end
    end

    running = Task.async(fn -> witness_run(ctx, dir, request) end)

    # The started frame follows exec, so the shell may not have written its
    # marker yet when the receipt first reads started. Wait for both.
    started =
      await_receipt(ctx, runner_dir, admitted, fn receipt ->
        receipt["state"] == "started" and launches.() == {:ok, "launch\n"}
      end)

    execution = started["executionId"]

    assert %{"assignmentId" => ^assignment, "stepId" => "measure", "reason" => nil} = started
    assert started["measured"]["exitCode"] == nil
    assert launches.() == {:ok, "launch\n"}
    assert plan_state(ctx, item) == before

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    settled = await_receipt(ctx, runner_dir, fn -> execution end, &(&1["state"] != "started"))

    assert %{
             "executionId" => ^execution,
             "assignmentId" => ^assignment,
             "stepId" => "measure",
             "state" => "started_unknown",
             "finishedAt" => nil
           } = settled

    assert settled["reason"] =~ "launch channel"
    assert %{"exitCode" => nil, "signal" => nil} = settled["measured"]
    assert plan_state(ctx, item) == before

    # The command exits after the restart. Its caller gets no recorded result.
    File.write!(Path.join(dir, "release"), "")
    {code, stdout, stderr} = Task.await(running, 30_000)
    assert stdout == ""

    case code do
      3 -> assert stderr =~ "the gateway has not confirmed it recorded this result"
      124 -> assert stderr =~ "no trustworthy result is known"
      other -> flunk("run --witness across a restart exited #{other}: #{stderr}")
    end

    assert receipt(ctx, runner_dir, execution) == settled
    assert plan_state(ctx, item) == before

    # The same key returns the unknown receipt, with 124, and runs nothing.
    {code, stdout, stderr} = witness_run(ctx, dir, request)
    assert {code, stdout} == {124, ""}, stderr
    assert stderr =~ "execution #{execution} already exists for this key (state started_unknown)"
    assert stderr =~ "it was not run again"
    assert launches.() == {:ok, "launch\n"}
    assert receipt(ctx, runner_dir, execution) == settled
    assert plan_state(ctx, item) == before

    ctx
  end

  # The owner's view of a work item: its version, its plan and its scoped
  # witness history.
  defp plan_state(ctx, item) do
    assert {200, %{"item" => value}} = SimClient.get(ctx.client, "/api/work-items/#{item}")
    assert {200, history} = SimClient.get(ctx.client, "/api/work-items/#{item}/witnesses")
    {value["rowVersion"], value["plan"], history["items"]}
  end

  # Poll the receipt of the execution `id_fun` names until `done?` holds.
  defp await_receipt(ctx, dir, id_fun, done?, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 15_000
    receipt = if id = id_fun.(), do: receipt(ctx, dir, id)

    cond do
      receipt && done?.(receipt) ->
        receipt

      System.monotonic_time(:millisecond) > deadline ->
        flunk("witnessed execution never reached the expected state: #{inspect(receipt)}")

      true ->
        Process.sleep(100)
        await_receipt(ctx, dir, id_fun, done?, deadline)
    end
  end

  # `run --witness` in a synthetic git working tree. Its origin URL carries a
  # credential; one committed file is tracked and one file is ignored. A
  # harmless command appends to the tracked file, creates an untracked file,
  # writes known stdout and stderr and exits 3. The receipt returns the commit
  # seen before the run, the credential-free remote, typed coverage, and two
  # observations whose tracked and untracked digests change while the index,
  # staged and ignored views do not. Each digest is recomputed here from git
  # and the files themselves. Observing writes nothing to the index. A second
  # command breaks the index: the observation after it is `unavailable` with
  # a reason, never filled in from the one before.
  defp check_witnessed_working_tree(ctx, runner, runner_dir) do
    repo = Path.join(runner_dir, "witness-repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q"])
    remote = "https://reader:e2e-secret@example.invalid/org/repo.git"
    git!(repo, ["remote", "add", "origin", remote])
    File.write!(Path.join(repo, "tracked.txt"), "one\n")
    File.write!(Path.join(repo, ".gitignore"), "*.log\n")
    git!(repo, ["add", "tracked.txt", ".gitignore"])
    identity = ["-c", "user.name=E2E", "-c", "user.email=e2e@example.invalid"]
    git!(repo, identity ++ ["-c", "commit.gpgsign=false", "commit", "-qm", "c"])
    File.write!(Path.join(repo, "build.log"), "ignored")
    commit = String.trim(git!(repo, ["rev-parse", "HEAD"]))
    {real_repo, 0} = System.cmd("pwd", ["-P"], cd: repo)
    real_repo = String.trim_trailing(real_repo, "\n")
    index_bytes = File.read!(Path.join(repo, ".git/index"))

    out = "tree stdout\n"
    err = "tree err"
    new_file = "e2e-untracked-bytes"

    script =
      ~s(printf two >> tracked.txt; printf '#{new_file}' > new.txt; ) <>
        ~s(printf 'tree stdout\\n'; printf '#{err}' >&2; exit 3)

    argv = ["/bin/sh", "-c", script]
    run = ["run", "--witness", "--key", "e2e-working-tree", "--"] ++ argv
    {code, stdout, stderr} = witness_run(ctx, repo, run)
    assert {code, stdout} == {3, out}, stderr
    assert String.contains?(stderr, err), stderr
    [_, execution] = Regex.run(~r/witnessed execution (\S+); read it with/, stderr)
    assert File.read!(Path.join(repo, "tracked.txt")) == "one\ntwo"

    receipt = finished_receipt(ctx, runner_dir, execution)
    assert %{"executionId" => ^execution, "holderSessionKey" => ^runner} = receipt
    measured = receipt["measured"]

    # The command's own evidence is unchanged by observing the tree.
    assert measured["cwd"] == real_repo
    assert %{"exitCode" => 3, "signal" => nil} = measured
    assert measured["argv"]["sha256"] == argv_digest(argv)

    assert measured["streams"] == %{
             "stdout" => %{"state" => "complete", "bytes" => 12, "sha256" => sha256(out)},
             "stderr" => %{"state" => "complete", "bytes" => 8, "sha256" => sha256(err)}
           }

    tree = measured["workingTree"]
    assert tree["repo"] == "https://example.invalid/org/repo.git"
    assert tree["commit"] == commit

    assert tree["coverage"] == %{
             "tracked" => "content",
             "staged" => "content",
             "untracked" => "content",
             "ignored" => "count",
             "nested" => "count"
           }

    %{"before" => before, "after" => later} = tree

    for seen <- [before, later] do
      assert %{"state" => "observed", "root" => ^real_repo, "commit" => ^commit} = seen
      assert seen["repo"] == tree["repo"] and seen["coverage"] == tree["coverage"]
      assert is_integer(seen["observedAt"])
    end

    assert later["observedAt"] >= before["observedAt"]

    # Observing refreshed nothing: the index is byte-identical, so its digest,
    # the staged view and the ignored count are the same on both sides.
    assert File.read!(Path.join(repo, ".git/index")) == index_bytes
    index = %{"entries" => 2, "sha256" => sha256(index_bytes)}
    assert before["index"] == index and later["index"] == index
    clean = %{"changed" => false, "sha256" => sha256("")}
    assert before["staged"] == clean and later["staged"] == clean
    assert before["ignored"] == %{"entries" => 1} and later["ignored"] == %{"entries" => 1}
    assert before["nested"] == %{"submodules" => 0, "repositories" => 0}
    assert later["nested"] == before["nested"]

    # The tracked edit: clean before, git's binary diff after.
    assert before["tracked"] == clean
    assert later["tracked"] == %{"changed" => true, "sha256" => sha256(tracked_diff(repo))}

    # The new untracked file: none before, its path, kind and bytes after.
    none = %{"state" => "complete", "files" => 0, "sha256" => untracked_digest([])}
    assert before["untracked"] == none

    assert later["untracked"] == %{
             "state" => "complete",
             "files" => 1,
             "sha256" => untracked_digest([{"new.txt", new_file}])
           }

    # No paths, contents or credential reach the receipt.
    encoded = JSON.encode!(receipt)
    for text <- ["e2e-secret", "reader@", "new.txt", "tracked.txt", "e2e-untracked-bytes"] do
      refute encoded =~ text
    end

    # A command that breaks the index: the tree was observed before it and
    # could not be after; that observation stays unavailable with its reason.
    breaks = ["/bin/sh", "-c", "printf junk > .git/index"]
    broken = ["run", "--witness", "--key", "e2e-broken-index", "--"] ++ breaks
    {code, _stdout, stderr} = witness_run(ctx, repo, broken)
    assert code == 0, stderr
    [_, broke] = Regex.run(~r/witnessed execution (\S+); read it with/, stderr)
    broke_tree = finished_receipt(ctx, runner_dir, broke)["measured"]["workingTree"]
    assert %{"state" => "observed", "commit" => ^commit} = broke_tree["before"]
    assert %{"state" => "unavailable", "reason" => reason} = broke_tree["after"]
    at = broke_tree["after"]["observedAt"]
    assert is_binary(reason) and reason =~ "git" and is_integer(at)
    assert broke_tree["commit"] == commit and broke_tree["coverage"] == tree["coverage"]

    check_witnessed_tree_identity(ctx, runner_dir)
  end

  # The observed tree is the one the command ran in. Two sibling repositories,
  # `app` and `app ` (a trailing space), have different commits and remotes;
  # the command runs in `app `. Each observation describes `app ` or is
  # unavailable, and nothing in the receipt names `app`. A third repository
  # whose own .git/config git rejects is recorded as unavailable, not as no
  # working tree. Both commands' exit codes and streams are kept.
  defp check_witnessed_tree_identity(ctx, runner_dir) do
    siblings = Path.join(runner_dir, "witness-siblings")
    [app, spaced, rejected] =
      for name <- ["app", "app ", "rejected"], do: Path.join(siblings, name)

    commits =
      for {dir, label} <- [{app, "app"}, {spaced, "app-space"}, {rejected, "rejected"}] do
        File.mkdir_p!(dir)
        git!(dir, ["init", "-q"])
        git!(dir, ["remote", "add", "origin", "https://example.invalid/org/#{label}.git"])
        File.write!(Path.join(dir, "#{label}.txt"), label)
        git!(dir, ["add", "#{label}.txt"])
        identity = ["-c", "user.name=E2E", "-c", "user.email=e2e@example.invalid"]
        git!(dir, identity ++ ["-c", "commit.gpgsign=false", "commit", "-qm", label])
        String.trim(git!(dir, ["rev-parse", "HEAD"]))
      end

    [app_commit, spaced_commit, _] = commits
    assert app_commit != spaced_commit
    {real_siblings, 0} = System.cmd("pwd", ["-P"], cd: siblings)
    real_siblings = String.trim_trailing(real_siblings, "\n")
    real_app = Path.join(real_siblings, "app")
    real_spaced = Path.join(real_siblings, "app ")

    out = "identity stdout\n"
    err = "identity err"
    script = ~s(printf 'identity stdout\\n'; printf '#{err}' >&2; exit 5)
    argv = ["/bin/sh", "-c", script]

    streams = %{
      "stdout" => %{"state" => "complete", "bytes" => byte_size(out), "sha256" => sha256(out)},
      "stderr" => %{"state" => "complete", "bytes" => byte_size(err), "sha256" => sha256(err)}
    }

    run = fn dir, key ->
      request = ["run", "--witness", "--key", key, "--"] ++ argv
      {code, stdout, stderr} = witness_run(ctx, dir, request)
      assert {code, stdout} == {5, out}, stderr
      assert String.contains?(stderr, err), stderr
      [_, execution] = Regex.run(~r/witnessed execution (\S+); read it with/, stderr)
      receipt = finished_receipt(ctx, runner_dir, execution)
      assert %{"exitCode" => 5, "signal" => nil} = receipt["measured"]
      assert receipt["measured"]["streams"] == streams
      assert receipt["measured"]["argv"]["sha256"] == argv_digest(argv)
      receipt
    end

    # From `app `: its own tree, or explicitly unavailable; never the sibling.
    receipt = run.(spaced, "e2e-tree-identity")
    assert receipt["measured"]["cwd"] == real_spaced
    tree = receipt["measured"]["workingTree"]
    assert tree["commit"] in [spaced_commit, nil]
    assert tree["repo"] in ["https://example.invalid/org/app-space.git", nil]

    for side <- ~w(before after) do
      case tree[side] do
        %{"state" => "observed"} = seen ->
          assert seen["root"] == real_spaced
          assert seen["commit"] == spaced_commit
          assert seen["repo"] == "https://example.invalid/org/app-space.git"
          assert seen["index"]["entries"] == 1

        seen ->
          assert %{"state" => "unavailable", "reason" => reason} = seen
          assert is_binary(reason) and reason != ""
      end
    end

    encoded = JSON.encode!(receipt)
    refute encoded =~ app_commit
    refute encoded =~ "org/app.git"
    refute encoded =~ ~s("#{real_app}")

    # A repository whose own configuration git rejects: git exits as it does
    # outside any repository, but this is a refusal, so both observations are
    # unavailable with a reason, and the command's evidence is unchanged.
    File.write!(Path.join(rejected, ".git/config"), "[core\nbroken\n", [:append])
    receipt = run.(rejected, "e2e-tree-rejected")
    tree = receipt["measured"]["workingTree"]
    assert %{"repo" => nil, "commit" => nil} = tree

    for side <- ~w(before after) do
      assert %{"state" => "unavailable", "reason" => reason} = tree[side]
      assert is_binary(reason) and reason != ""
      assert is_integer(tree[side]["observedAt"])
    end
  end

  # Not an observed tree: no_working_tree alone, or unavailable with a reason.
  defp assert_not_observed(%{"state" => "no_working_tree"} = seen) do
    assert Map.keys(seen) |> Enum.sort() == ["observedAt", "state"]
    assert is_integer(seen["observedAt"])
  end

  defp assert_not_observed(seen) do
    assert %{"state" => "unavailable", "reason" => reason, "observedAt" => at} = seen
    assert is_binary(reason) and reason != "" and is_integer(at)
    refute seen["commit"]
  end

  defp git!(dir, args) do
    {output, 0} =
      System.cmd("git", args, cd: dir, env: [{"GIT_CEILING_DIRECTORIES", Path.dirname(dir)}])

    output
  end

  # git's diff of the working tree against the index, with the options the
  # supervisor uses and without refreshing the index.
  defp tracked_diff(repo) do
    {diff, 0} =
      System.cmd(
        "git",
        ["-c", "core.fsmonitor=false", "-c", "core.quotePath=false", "diff", "--binary"] ++
          ["--full-index", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames"] ++
          ["--ignore-submodules=none"],
        cd: repo,
        env: [{"GIT_OPTIONAL_LOCKS", "0"}, {"GIT_CEILING_DIRECTORIES", Path.dirname(repo)}]
      )

    diff
  end

  # tightbeam-untracked-v1 over regular files: the encoding name and a NUL,
  # the file count, then each path's length and bytes, `f`, the content length
  # and the content's raw SHA-256, counts as unsigned big-endian 64-bit.
  defp untracked_digest(files) do
    framed =
      for {path, bytes} <- files, into: <<>> do
        <<byte_size(path)::unsigned-big-64, path::binary, "f", byte_size(bytes)::unsigned-big-64,
          :crypto.hash(:sha256, bytes)::binary>>
      end

    sha256(<<"tightbeam-untracked-v1", 0, length(files)::unsigned-big-64, framed::binary>>)
  end

  # The runner's witnessed executions, one row per admitted key.
  defp executions(ctx, runner) do
    sql =
      "SELECT executionId FROM command_executions " <>
        "WHERE holderSessionKey='#{runner}' AND witnessRequest IS NOT NULL"

    ctx.base_dir |> Substrate.query(sql) |> Enum.map(& &1["executionId"]) |> Enum.sort()
  end

  # An open assignment held by the lead, not the runner.
  defp other_assignment(ctx, lead, user) do
    assign = ["assign", "--subject", "Not the runner's", "--session", lead]
    cli!(ctx, ctx.sandbox.dir, assign ++ user)["id"]
  end

  defp receipt(ctx, dir, execution),
    do: cli!(ctx, dir, ["run", "--witness", "--receipt", execution])

  # A stream still open at exit completes later on the same row; wait for both.
  defp finished_receipt(ctx, dir, execution, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 10_000
    receipt = receipt(ctx, dir, execution)
    streams = get_in(receipt, ["measured", "streams"]) || %{}
    done? = Enum.all?(~w(stdout stderr), &(get_in(streams, [&1, "state"]) == "complete"))

    cond do
      receipt["state"] == "finished" and done? ->
        receipt

      System.monotonic_time(:millisecond) > deadline ->
        flunk("execution #{execution} never finished with complete streams: #{inspect(receipt)}")

      true ->
        Process.sleep(100)
        finished_receipt(ctx, dir, execution, deadline)
    end
  end

  # The packaged CLI with stdout and stderr kept apart: the command's stdout
  # passes through on stdout; its stderr and the CLI's notes share stderr.
  defp witness_run(ctx, dir, args) do
    err_path = Path.join(ctx.sandbox.tmp, "witness-#{System.unique_integer([:positive])}.err")

    {stdout, code} =
      System.cmd(
        "/bin/sh",
        ["-c", ~s(exec "$@" 2>"$TB_E2E_STDERR"), "sh", Path.join(ctx.base_dir, "bin/tightbeam")] ++
          args,
        cd: dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir},
          {"TB_E2E_STDERR", err_path},
          # git never searches above the directory's parent, so an enclosing
          # checkout on the runner cannot stand in for the tree observed here.
          {"GIT_CEILING_DIRECTORIES", Path.dirname(dir)}
        ]
      )

    {code, stdout, File.read!(err_path)}
  end

  # tightbeam-argv-v1: the encoding name, a NUL, the argument count, then each
  # argument's length and bytes, counts as unsigned big-endian 64-bit.
  defp argv_digest(argv) do
    framed = for arg <- argv, into: <<>>, do: <<byte_size(arg)::unsigned-big-64, arg::binary>>
    sha256(<<"tightbeam-argv-v1", 0, length(argv)::unsigned-big-64, framed::binary>>)
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp spawn!(ctx, name, caller) do
    spawned =
      cli!(
        ctx,
        ctx.sandbox.dir,
        ["spawn", "--display", "E2E #{name}", "--harness", ctx.leg.harness] ++ caller
      )

    spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
  end

  # A session's workdir: the CLI finds the session's credential there.
  defp session_dir(ctx, session) do
    [%{"cliToken" => token}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT cliToken FROM sessions WHERE sessionKey='#{session}'"
      )

    name = :crypto.hash(:sha256, session) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    dir = Path.join([ctx.sandbox.dir, "agents", name])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{ctx.port}",
        token: token,
        sessionKey: session
      })
    )

    dir
  end

  defp cli!(ctx, dir, args) do
    {out, code} = run(ctx, dir, args, false)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp refused!(ctx, dir, args) do
    {out, code} = run(ctx, dir, args)
    assert code != 0, "tightbeam #{Enum.join(args, " ")} unexpectedly succeeded: #{out}"
    out
  end

  defp run(ctx, dir, args, merge_stderr \\ true) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: dir,
      stderr_to_stdout: merge_stderr,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ]
    )
  end
end
