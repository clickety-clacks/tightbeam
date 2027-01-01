defmodule Tightbeam.E2E.SentinelWitnessTest do
  # A person learns a bundle whose sentinel declares a typed witness event, and
  # the watcher the gateway starts reports what it observed. Only a post from
  # that running launch is typed evidence: an identical retry, even from a later
  # launch, returns the stored occurrence; different content for the same
  # occurrence is refused; a post that only names the sentinel stays an
  # ordinary fact.
  #
  # Everything is synthetic. The bundle comes from a local repository that Git's
  # `url.insteadOf` stands in for github.com, and the watcher reads no API: it
  # runs `tightbeam sentinel post` for each request file this test drops into its
  # run directory and writes the CLI's reply next to it. Ordering of current
  # samples is not driven here because no CLI or REST read exposes it yet.
  #
  # The journey then learns the packaged Uncle Enzo bundle and enables its
  # shipped github-watch and build-watch under the gateway's supervisor. Only
  # GitHub and the staging route are stand-ins: a `gh` on the gateway's PATH
  # answers from a JSON file this test writes, and the route is a local file
  # the watcher reads through its own URL opener. Nothing reaches a provider.
  # Main subscribes, so the watchers see demand exactly as an agent creates it.
  # Each watcher restart is a disable and enable, which the gateway records as a
  # new launch. build-watch's own PATH setting puts a relay in front of the CLI
  # that can drop one reply after the gateway committed the post. The journey
  # reads the facts through `fact-get` and their launch binding and order from
  # the gateway's evidence index. Main also asks about pull requests in
  # repositories named as GitHub writes them, with capitals or a leading dot,
  # and github-watch reads and reports them exactly as named. Last, the gateway
  # restarts while both shipped watchers run: every launch it ran before is
  # closed, and each watcher's new launch reports a fresh sample of what it
  # watches, the current one even though nothing changed.
  #
  # Deferred to the slice that lets a work-item plan declare a `review.pull`
  # expectation through `work-item-plan` (today refused: "expects requires
  # review.verdict, artifact.digest or decision.choice entries"): a step
  # expecting head A of pull 7 reads the new typed observation's result in its
  # step.witness; a launch close or replacement changes that reading in the
  # same commit; a retried or reread post and a close that ends nothing leave
  # the plan's version alone; and a demand entry the plan marks
  # `resample: true` makes github-watch and build-watch post an unchanged
  # sample again on each poll. No gateway path sets `resample` yet, so the
  # journey does not fabricate one.
  use Tightbeam.E2E.Case, area: "sentinel-evidence", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  @kit "witness-kit"
  @sentinel "witness-kit/watch"
  @head "witness-kit/watch/pull-head"
  @plain "witness-kit/watch/seen"
  @repo "github.com/example/widget"
  @a String.duplicate("a", 40)
  @b String.duplicate("b", 40)
  @c String.duplicate("c", 40)
  @merge String.duplicate("d", 40)
  @merge_other String.duplicate("e", 40)
  @timeline_other String.duplicate("f", 40)

  @github_watch "uncle-enzo/github-watch"
  @build_watch "uncle-enzo/build-watch"
  @pr_head "uncle-enzo/github-watch/pr.head"
  @pr_merge "uncle-enzo/github-watch/pr.merge"
  @check_attempt "uncle-enzo/github-watch/check.attempt"
  @route_build "uncle-enzo/build-watch/route.build"
  @widget "repos/example/widget"
  # Repository names GitHub allows that the legacy URL patterns do not.
  @capitalized "github.com/Example/Widget"
  @dotted "github.com/example/.github"

  setup context do
    parent = self()

    ctx =
      journey_ctx(context, fn %{sandbox: sandbox} ->
        remotes = Path.join(sandbox.dir, "remotes")
        File.mkdir_p!(sandbox.home)

        File.write!(Path.join(sandbox.home, ".gitconfig"), """
        [url "file://#{remotes}/example/"]
          insteadOf = https://github.com/example/
        """)

        github = Path.join(sandbox.dir, "github-stand-in")
        bin = Path.join(github, "bin")
        File.mkdir_p!(Path.join(github, "gh-config"))
        File.mkdir_p!(bin)
        File.write!(Path.join(bin, "gh"), gh_stand_in(github))
        File.chmod!(Path.join(bin, "gh"), 0o755)
        File.write!(Path.join(github, "github.json"), "{}")

        send(parent, {:remotes, remotes, github})
        [{"PATH", bin <> ":" <> System.get_env("PATH", "")}]
      end)

    assert_received {:remotes, remotes, github}
    {ctx, rows} = walk(ctx, ["J0"])
    %{ctx: ctx, rows: rows, remotes: remotes, github: github}
  end

  test "a supervised watcher's typed observation is evidence; a named post is not; " <>
         "the shipped GitHub and build watchers report what they read",
       %{ctx: ctx, rows: rows, remotes: remotes, github: github} do
    # A witness event's details must be exactly scope and witness, and its type
    # one the gateway knows. Learning refuses anything else and publishes nothing.
    broken = Path.join(remotes, "example/witness-broken.git")
    commit!(broken, bundle(detail: "note"), "extra-detail")
    commit!(broken, bundle(type: "github.pull.head/v9"), "unknown-type")
    before = live(ctx)

    assert refused(ctx, ["learn", "example/witness-broken@extra-detail"]) =~
             "its details must be exactly scope and witness"

    assert refused(ctx, ["learn", "example/witness-broken@unknown-type"]) =~
             "witness must be one of"

    assert live(ctx) == before

    commit!(Path.join(remotes, "example/witness-kit.git"), bundle(), "v1")
    assert ok!(ctx, ["learn", "example/witness-kit"])["kungfu"] == @kit

    events = Map.new(ok!(ctx, ["sentinel", "events"])["events"], &{&1["qualified"], &1})
    assert events[@head]["witness"] == "github.pull.head/v1"
    assert Enum.map(events[@head]["details"], & &1["name"]) |> Enum.sort() == ~w(scope witness)
    refute Map.has_key?(events[@plain], "witness")

    ok!(ctx, ["sentinel", "enable", @sentinel])

    pull = %{"repo" => @repo, "pull" => 7}
    scope = canonical(pull)
    first = head(pull, "s1", 1, @a)

    # The watcher's own post is bound to its launch and typed.
    posted = watcher_post!(ctx, "first", @head, "k-first", scope, first)
    assert posted["qualifiedEvent"] == @head
    assert %{"kind" => "launch", "launchId" => launch} = posted["postOrigin"]
    fact = fact_id(posted)
    assert posted["event"]["scope"] == scope
    assert JSON.decode!(posted["event"]["payload"]["witness"]) == JSON.decode!(first)

    # The same occurrence again returns the stored fact: under the same key,
    # under a new key, read again later, and from the watcher's next launch.
    assert fact_id(watcher_post!(ctx, "same-key", @head, "k-first", scope, first)) == fact
    again = watcher_post!(ctx, "new-key", @head, "k-again", scope, first)
    assert fact_id(again) == fact
    assert again["postOrigin"] == %{"kind" => "launch", "launchId" => launch}

    # A later reading of the same occurrence, under the same wire key or a
    # fresh one, returns the committed fact with its first read time.
    reread = first |> JSON.decode!() |> Map.put("observedAt", 9_999) |> canonical()

    for {name, key} <- [{"reread-same-key", "k-first"}, {"reread-new-key", "k-reread"}] do
      kept = watcher_post!(ctx, name, @head, key, scope, reread)
      assert fact_id(kept) == fact
      assert kept["event"]["ts"] == posted["event"]["ts"]
      assert kept["event"]["payload"] == posted["event"]["payload"]
      assert JSON.decode!(kept["event"]["payload"]["witness"])["observedAt"] == 1_001
      assert kept["postOrigin"] == %{"kind" => "launch", "launchId" => launch}
    end

    ok!(ctx, ["sentinel", "disable", @sentinel])
    ok!(ctx, ["sentinel", "enable", @sentinel])
    await("the watcher's next launch", ctx, fn -> latest_launch(ctx) not in [nil, launch] end)

    relaunched = watcher_post!(ctx, "relaunched", @head, "k-relaunch", scope, first)
    assert fact_id(relaunched) == fact
    assert relaunched["postOrigin"] == %{"kind" => "launch", "launchId" => launch}

    # The new launch records a new occurrence under its own launch.
    second = watcher_post!(ctx, "second", @head, "k-second", scope, head(pull, "s2", 2, @b))
    assert %{"kind" => "launch", "launchId" => next_launch} = second["postOrigin"]
    refute next_launch == launch
    refute fact_id(second) == fact

    # Different content for a stored occurrence is a conflict; an observation
    # that does not match its type or its scope is refused. Nothing is filed.
    changed = head(pull, "s1", 1, @b)

    assert watcher_refused(ctx, "conflict", @head, "k-conflict", scope, changed) =~
             "different immutable content"

    other = canonical(%{"repo" => @repo, "pull" => 8})

    assert watcher_refused(ctx, "mis-scoped", @head, "k-scope", other, head(pull, "s3", 3, @a)) =~
             "scope must be the canonical JSON"

    malformed =
      first |> JSON.decode!() |> put_in(["result", "head"], "not-an-oid") |> canonical()

    assert watcher_refused(ctx, "malformed", @head, "k-bad", scope, malformed) =~
             "does not match github.pull.head/v1"

    # A correction must name an occurrence already recorded for the selection.
    stray = head(pull, "s4", 4, @a, "never-seen")

    assert watcher_refused(ctx, "stray-correction", @head, "k-stray", scope, stray) =~
             "correction must name a recorded occurrence"

    correction = head(pull, "s5", 5, @a, "s2")
    corrected = watcher_post!(ctx, "correction", @head, "k-fix", scope, correction)
    assert corrected["postOrigin"]["kind"] == "launch"

    # The same observation posted by name only, without the watcher's launch,
    # is an ordinary fact: filed anew, never matched to the stored occurrence.
    named = post!(ctx, @head, "k-named", ["scope=#{scope}", "witness=#{first}"])
    assert named["postOrigin"] == %{"kind" => "name-only"}
    refute fact_id(named) == fact

    assert fact_id(post!(ctx, @head, "k-named", ["scope=#{scope}", "witness=#{first}"])) ==
             fact_id(named)

    # Name-only posts keep their earlier behavior: no type is checked.
    loose = post!(ctx, @head, "k-loose", ["scope=#{scope}", "witness=not json"])
    assert loose["postOrigin"] == %{"kind" => "name-only"}
    plain = post!(ctx, @plain, "k-plain", ["scope=widget-7", "note=hello"])
    assert plain["postOrigin"] == %{"kind" => "name-only"}
    assert plain["event"]["payload"] == %{"scope" => "widget-7", "note" => "hello"}

    assert ok!(ctx, ["fact-get", "--kind", @plain, "--scope", "widget-7"])["fact"]["id"] ==
             fact_id(plain)

    ctx = shipped_watchers(ctx, github)

    assert_rows(ctx, rows)
  end

  # The packaged Uncle Enzo watchers, run by the gateway, report a pull
  # request's head, merge and check attempts and the build a route returns.
  # Returns the context with the gateway that replaced the first one.
  defp shipped_watchers(ctx, github) do
    route = Path.join(github, "staging-version.json")
    assert ok!(ctx, ["learn", "uncle-enzo"])["state"] in ["published", "already-learned"]

    # build-watch's own PATH setting puts a stand-in `tightbeam` first. It runs
    # the packaged CLI and logs each call; while a marker file exists it drops
    # the gateway's reply to the next route post and fails, as a lost
    # connection would after the gateway committed the post.
    relay = Path.join(github, "relay")
    File.mkdir_p!(relay)
    File.write!(Path.join(relay, "tightbeam"), reply_dropper(ctx, github))
    File.chmod!(Path.join(relay, "tightbeam"), 0o755)
    path = Enum.join([relay, Path.join(ctx.base_dir, "bin"), System.get_env("PATH", "")], ":")

    for {sentinel, setting} <- [
          {@github_watch, "GH_CONFIG_DIR=" <> Path.join(github, "gh-config")},
          {@build_watch,
           "BUILD_WATCH_TARGETS=" <> JSON.encode!(%{"staging" => "file://" <> route})},
          {@build_watch, "PATH=" <> path}
        ] do
      ok!(ctx, ["host-env-set", "--sentinel", sentinel, setting])
    end

    events = Map.new(ok!(ctx, ["sentinel", "events"])["events"], &{&1["qualified"], &1})
    assert events[@pr_head]["witness"] == "github.pull.head/v1"
    assert events[@pr_merge]["witness"] == "github.pull.merge/v1"
    assert events[@check_attempt]["witness"] == "github.check.attempt/v1"
    assert events[@route_build]["witness"] == "route.build/v1"

    # Main asks to hear about pull 7 and its Linux check on head A, and the
    # staging route. Pulls 8 and 9 are watched for merges too; the watcher
    # reads them after pull 7, so their reads show it has finished pull 7.
    {:ok, main} = SimClient.seed_main(ctx.host, ctx.port, ctx.client.token)
    main = session_dir(ctx, main)
    pull = canonical(%{"repo" => @repo, "pull" => 7})
    pull8 = canonical(%{"repo" => @repo, "pull" => 8})
    pull9 = canonical(%{"repo" => @repo, "pull" => 9})

    check =
      canonical(%{"repo" => @repo, "commit" => @a, "app" => "github-actions", "job" => "linux"})

    staging = canonical(%{"route" => "staging"})

    subscribe = fn event, scope ->
      ok!(ctx, ["sentinel", "subscribe", "--event", event, "--where", "scope=" <> scope],
        cd: main,
        as: []
      )["id"]
    end

    # Pulls 3 and 4 live in repositories named with a capital and a leading dot.
    capitalized = canonical(%{"repo" => @capitalized, "pull" => 3})
    dotted = canonical(%{"repo" => @dotted, "pull" => 4})

    for {event, scope} <- [
          {@pr_head, pull},
          {@pr_head, capitalized},
          {@pr_head, dotted},
          {@pr_merge, pull},
          {@pr_merge, pull8},
          {@pr_merge, pull9},
          {@check_attempt, check}
        ],
        do: subscribe.(event, scope)

    route_subscription = subscribe.(@route_build, staging)

    # An open pull request on head A, and three check runs on A in one check
    # suite: two Linux runs and a macOS job Main did not ask about. Staging
    # serves v2. GitHub answers for pulls 3 and 4 only at their names as written.
    named = %{
      "repos/Example/Widget/pulls/3" => pull_row("open", @b),
      "repos/example/.github/pulls/4" => pull_row("open", @c)
    }

    open = %{
      "#{@widget}/pulls/7" => pull_row("open", @a),
      "#{@widget}/pulls/8" => pull_row("open", @b),
      "#{@widget}/pulls/9" => pull_row("open", @b),
      "#{@widget}/commits/#{@a}/check-runs" => %{
        "check_runs" => [
          check_run(11, "linux", "completed", "success", 500),
          check_run(10, "linux", "completed", "failure", 500),
          check_run(12, "macos", "queued", nil, 500)
        ]
      }
    }

    open = Map.merge(open, named)
    github!(github, open)
    File.write!(route, JSON.encode!(build("v2", @a)))
    for sentinel <- [@github_watch, @build_watch], do: ok!(ctx, ["sentinel", "enable", sentinel])
    first = await_launch(ctx, @github_watch, nil)
    builds = await_launch(ctx, @build_watch, nil)

    [head_a] = await_observations(ctx, @pr_head, pull, first, 1)
    assert head_a["witness"]["subject"] == %{"repo" => @repo, "pull" => 7}

    assert head_a["witness"]["result"] == %{
             "state" => "open",
             "head" => @a,
             "base" => "refs/heads/main"
           }

    assert latest_fact(ctx, @pr_head, pull)["id"] == head_a["factId"]

    # The same launch reads and reports pulls 3 and 4 under their repositories'
    # names exactly as Main wrote them.
    for {repo, number, scope, oid} <- [
          {@capitalized, 3, capitalized, @b},
          {@dotted, 4, dotted, @c}
        ] do
      [named_head] = await_observations(ctx, @pr_head, scope, first, 1)
      assert named_head["witness"]["subject"] == %{"repo" => repo, "pull" => number}

      assert named_head["witness"]["result"] == %{
               "state" => "open",
               "head" => oid,
               "base" => "refs/heads/main"
             }

      assert latest_fact(ctx, @pr_head, scope)["id"] == named_head["factId"]
    end

    assert read?(github, "repos/Example/Widget/pulls/3")
    assert read?(github, "repos/example/.github/pulls/4")

    attempts = await_observations(ctx, @check_attempt, check, first, 2)
    assert Enum.map(attempts, & &1["occurrence"]) == ["10/completed", "11/completed"]

    # A run list does not prove which run reran which, so no attempt number is
    # claimed. Each run is its own occurrence, ordered by GitHub's run id and
    # status, and carries its check suite.
    assert Enum.map(attempts, & &1["witness"]["result"]) == [
             run_result("completed", "failure", 500),
             run_result("completed", "success", 500)
           ]

    assert Enum.map(attempts, & &1["orderValue"]) == [10 * 3 + 2, 11 * 3 + 2]

    assert Enum.all?(attempts, &(&1["witness"]["subject"] == JSON.decode!(check)))
    assert observations(ctx, @pr_merge, pull) == []

    [serving] = await_observations(ctx, @route_build, staging, builds, 1)

    assert serving["witness"]["result"] == %{
             "state" => "serving",
             "build" => %{"product" => "widget", "tag" => "v2", "sourceCommit" => @a}
           }

    # The head moves between the watcher's two reads: the next launch reports
    # that it could not read a stable head, after the head it read before.
    second =
      restart_watcher(ctx, @github_watch, fn ->
        github!(github, %{
          open
          | "#{@widget}/pulls/7" => %{
              "__reads__" => [pull_row("open", @a), pull_row("open", @b)]
            }
        })
      end)

    [moving] = await_observations(ctx, @pr_head, pull, second, 1)

    assert moving["witness"]["result"] == %{
             "state" => "unavailable",
             "reason" => "pull request moved during read"
           }

    assert latest_fact(ctx, @pr_head, pull)["id"] == moving["factId"]
    assert List.last(observations(ctx, @pr_head, pull))["factId"] == moving["factId"]
    assert hd(observations(ctx, @pr_head, pull))["factId"] == head_a["factId"]

    # GitHub cannot answer for the pull request at all.
    third =
      restart_watcher(ctx, @github_watch, fn ->
        github!(github, Map.delete(open, "#{@widget}/pulls/7"))
      end)

    [unreadable] = await_observations(ctx, @pr_head, pull, third, 1)

    assert unreadable["witness"]["result"] == %{
             "state" => "unavailable",
             "reason" => "read failed: ReadError"
           }

    assert latest_fact(ctx, @pr_head, pull)["id"] == unreadable["factId"]

    # Pull 7 merges with GitHub naming the merge commit, so the merged head is
    # reported; pull 8's timeline names another commit, so its head is not.
    # GitHub now lists the runs in another order without run 10, Linux runs
    # again in the same suite (run 13), and a second suite on the same commit,
    # as a merge queue's would be, has its own Linux run (14).
    merged = %{
      "#{@widget}/pulls/7" => merged_row(@a, @merge),
      "#{@widget}/pulls/8" => merged_row(@b, @merge_other),
      "#{@widget}/pulls/9" => pull_row("open", @b),
      "#{@widget}/issues/7/timeline" => [merged_event(99, @merge)],
      "#{@widget}/issues/8/timeline" => [merged_event(100, @timeline_other)],
      "#{@widget}/commits/#{@a}/check-runs" => %{
        "check_runs" => [
          check_run(14, "linux", "completed", "success", 600),
          check_run(12, "macos", "queued", nil, 500),
          check_run(13, "linux", "in_progress", nil, 500),
          check_run(11, "linux", "completed", "success", 500)
        ]
      }
    }

    merged = Map.merge(merged, named)
    fourth = restart_watcher(ctx, @github_watch, fn -> github!(github, merged) end)
    [merge] = await_observations(ctx, @pr_merge, pull, fourth, 1)
    assert merge["occurrence"] == "99"

    assert merge["witness"]["result"] == %{
             "mergeCommit" => @merge,
             "base" => "refs/heads/main",
             "observedHead" => @a,
             "mergedAt" => 1_798_711_200_000
           }

    [unproven] = await_observations(ctx, @pr_merge, pull8, fourth, 1)
    assert unproven["witness"]["result"]["mergeCommit"] == @timeline_other
    assert unproven["witness"]["result"]["observedHead"] == nil

    [head_merged] = await_observations(ctx, @pr_head, pull, fourth, 1)
    assert head_merged["witness"]["result"]["state"] == "merged"
    assert head_merged["witness"]["result"]["head"] == @a

    later = await_observations(ctx, @check_attempt, check, fourth, 2)
    assert Enum.map(later, & &1["occurrence"]) == ["13/in_progress", "14/completed"]
    assert Enum.map(later, & &1["orderValue"]) == [13 * 3 + 1, 14 * 3 + 2]

    # Each suite's run is reported as its own: neither is a rerun of the other.
    assert Enum.map(later, & &1["witness"]["result"]) == [
             run_result("in_progress", nil, 500),
             run_result("completed", "success", 600)
           ]

    # The runs already reported keep their facts, launch and first read time
    # though the list changed around them.
    assert Enum.take(observations(ctx, @check_attempt, check), 2) == attempts

    # A restarted watcher reads the same merge and attempts again. Each stays
    # the fact first reported, from the launch that first read it.
    before = %{
      merge: observations(ctx, @pr_merge, pull),
      checks: observations(ctx, @check_attempt, check),
      facts: fact_count(ctx, @pr_merge, pull)
    }

    fifth = restart_watcher(ctx, @github_watch, fn -> github!(github, merged) end)
    await_observations(ctx, @pr_head, pull, fifth, 1)

    await("the restarted watcher to read past pull 7", ctx, fn ->
      read?(github, "#{@widget}/pulls/9")
    end)

    assert observations(ctx, @pr_merge, pull) == before.merge
    assert [%{"launchId" => ^fourth, "factId" => merge_fact}] = before.merge
    assert merge_fact == merge["factId"]
    assert observations(ctx, @check_attempt, check) == before.checks
    assert length(before.checks) == 4
    assert fact_count(ctx, @pr_merge, pull) == before.facts
    assert latest_fact(ctx, @pr_merge, pull)["id"] == merge["factId"]

    # Staging is rolled back to v1, and then cannot be read. Each is a reading
    # of its own, in order after the v2 it served before.
    rolled =
      restart_watcher(ctx, @build_watch, fn ->
        File.write!(route, JSON.encode!(build("v1", @c)))
      end)

    [rollback] = await_observations(ctx, @route_build, staging, rolled, 1)

    assert rollback["witness"]["result"]["build"] == %{
             "product" => "widget",
             "tag" => "v1",
             "sourceCommit" => @c
           }

    gone = restart_watcher(ctx, @build_watch, fn -> File.rm!(route) end)
    [down] = await_observations(ctx, @route_build, staging, gone, 1)
    assert down["witness"]["result"]["state"] == "unavailable"
    assert down["witness"]["result"]["reason"] =~ "read failed"

    assert Enum.map(observations(ctx, @route_build, staging), & &1["factId"]) ==
             [serving["factId"], rollback["factId"], down["factId"]]

    assert latest_fact(ctx, @route_build, staging)["id"] == down["factId"]

    # Within one launch: staging serves v2, then v1, whose post the gateway
    # commits but whose reply is lost, then v2 again. The watcher cannot know
    # whether v1 was recorded, so it reports v2 anew and v2 is current.
    back =
      restart_watcher(ctx, @build_watch, fn ->
        File.write!(route, JSON.encode!(build("v2", @a)))
      end)

    [v2] = await_observations(ctx, @route_build, staging, back, 1)
    marker = Path.join(github, "drop-next-route-reply")
    File.write!(marker, "")
    File.write!(route, JSON.encode!(build("v1", @c)))
    [_, lost] = await_observations(ctx, @route_build, staging, back, 2, 600)
    assert lost["witness"]["result"]["build"]["tag"] == "v1"
    await("the lost reply", ctx, fn -> not File.exists?(marker) end)
    File.write!(route, JSON.encode!(build("v2", @a)))
    [_, _, again] = await_observations(ctx, @route_build, staging, back, 3, 600)

    assert again["witness"]["result"] == v2["witness"]["result"]
    refute again["factId"] == v2["factId"]
    assert again["orderValue"] > lost["orderValue"]
    assert latest_fact(ctx, @route_build, staging)["id"] == again["factId"]

    # Main stops asking about staging and the watcher polls without that
    # demand. When Main asks again, the same launch reads staging afresh and
    # reports it, though it still serves v2.
    ok!(ctx, ["sentinel", "unsubscribe", route_subscription], cd: main, as: [])
    calls = relay_calls(github)

    await(
      "build-watch to poll without staging's demand",
      ctx,
      fn -> polled_since?(github, calls) end,
      600
    )

    subscribe.(@route_build, staging)
    [_, _, _, fresh] = await_observations(ctx, @route_build, staging, back, 4, 600)
    assert fresh["witness"]["result"] == v2["witness"]["result"]
    assert fresh["orderValue"] > again["orderValue"]
    assert latest_fact(ctx, @route_build, staging)["id"] == fresh["factId"]

    # The gateway restarts while both watchers run. Each launch it ran before,
    # the synthetic watcher's too, is closed: by its stop, or by the next
    # supervisor start when the stop could not record it. Each watcher's new
    # launch reports a fresh sample of its current state though nothing changed,
    # and that sample is the current one.
    running =
      Substrate.query(
        ctx.base_dir,
        "SELECT launchId FROM sentinel_launches WHERE endedAt IS NULL"
      )

    launches = %{@github_watch => fifth, @build_watch => back}
    assert Enum.all?(Map.values(launches), &(%{"launchId" => &1} in running))
    assert {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    restarted =
      Map.new(launches, fn {sentinel, old} -> {sentinel, await_launch(ctx, sentinel, old)} end)

    for %{"launchId" => launch} <- running do
      assert [%{"endedAt" => ended, "endReason" => reason}] =
               Substrate.query(
                 ctx.base_dir,
                 "SELECT endedAt, endReason FROM sentinel_launches WHERE launchId='#{launch}'"
               )

      assert is_integer(ended)
      assert reason in ["stopped", "supervisor-restart"]
    end

    [head_again] = await_observations(ctx, @pr_head, pull, restarted[@github_watch], 1)
    assert head_again["witness"]["result"] == head_merged["witness"]["result"]
    refute head_again["factId"] == head_merged["factId"]
    assert latest_fact(ctx, @pr_head, pull)["id"] == head_again["factId"]

    [route_again] = await_observations(ctx, @route_build, staging, restarted[@build_watch], 1)
    assert route_again["witness"]["result"] == v2["witness"]["result"]
    assert List.last(observations(ctx, @route_build, staging))["factId"] == route_again["factId"]
    assert latest_fact(ctx, @route_build, staging)["id"] == route_again["factId"]

    for sentinel <- [@github_watch, @build_watch], do: ok!(ctx, ["sentinel", "disable", sentinel])

    ctx
  end

  # Answers `gh api <path>` from github.json, a map of path to response. A
  # response written as {"__reads__": [...]} gives the nth read the nth answer,
  # then the last. Each read is logged; a path with no answer fails as gh does.
  defp gh_stand_in(dir) do
    """
    #!/usr/bin/env python3
    import json, os, sys
    root = #{JSON.encode!(dir)}
    args = sys.argv[1:]
    if len(args) < 2 or args[0] != "api":
        sys.stderr.write("unsupported gh call: " + " ".join(args) + "\\n")
        sys.exit(2)
    path = args[1].split("?")[0]
    with open(os.path.join(root, "github.json")) as handle:
        answers = json.load(handle)
    counts_path = os.path.join(root, "github-reads.json")
    try:
        with open(counts_path) as handle:
            counts = json.load(handle)
    except (OSError, ValueError):
        counts = {}
    n = counts.get(path, 0)
    counts[path] = n + 1
    with open(counts_path + ".tmp", "w") as handle:
        json.dump(counts, handle)
    os.replace(counts_path + ".tmp", counts_path)
    with open(os.path.join(root, "github.log"), "a") as log:
        log.write(path + "\\n")
    if path not in answers:
        sys.stderr.write("gh: Not Found (HTTP 404)\\n")
        sys.exit(1)
    answer = answers[path]
    if isinstance(answer, dict) and list(answer) == ["__reads__"]:
        answer = answer["__reads__"][min(n, len(answer["__reads__"]) - 1)]
    print(json.dumps(answer))
    """
  end

  # build-watch's `tightbeam`: runs the packaged CLI, logging each call first.
  # With the marker present, a route post's reply is dropped after the gateway
  # answered, the marker is removed, and the call fails.
  defp reply_dropper(ctx, dir) do
    """
    #!/bin/sh
    printf '%s\\n' "$*" >> '#{dir}/relay.log'
    out=$('#{Path.join(ctx.base_dir, "bin/tightbeam")}' "$@")
    code=$?
    case " $* " in
      *" post "*" #{@route_build} "*)
        if [ $code -eq 0 ] && [ -e '#{dir}/drop-next-route-reply' ]; then
          rm -f '#{dir}/drop-next-route-reply'
          echo "tightbeam: connection reset before the reply" >&2
          exit 75
        fi
        ;;
    esac
    [ -n "$out" ] && printf '%s\\n' "$out"
    exit $code
    """
  end

  defp relay_calls(dir) do
    case File.read(Path.join(dir, "relay.log")) do
      {:ok, log} -> length(String.split(log, "\n", trim: true))
      _ -> 0
    end
  end

  # Whether the watcher started a demand read after the first `calls` calls.
  defp polled_since?(dir, calls) do
    Path.join(dir, "relay.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.drop(calls)
    |> Enum.any?(&String.starts_with?(&1, "sentinel demand"))
  end

  # Replaces GitHub's answers and forgets earlier reads. Called only while
  # github-watch is stopped.
  defp github!(dir, answers) do
    File.write!(Path.join(dir, "github.json"), JSON.encode!(answers))
    File.rm_rf!(Path.join(dir, "github-reads.json"))
    File.rm_rf!(Path.join(dir, "github.log"))
  end

  defp read?(dir, path) do
    case File.read(Path.join(dir, "github.log")) do
      {:ok, log} -> path in String.split(log, "\n")
      _ -> false
    end
  end

  defp pull_row(state, head) do
    %{
      "state" => state,
      "head" => %{"sha" => head},
      "base" => %{"ref" => "main"},
      "merged_at" => nil
    }
  end

  defp merged_row(head, merge_commit) do
    Map.merge(pull_row("closed", head), %{
      "merged_at" => "2026-12-31T10:00:00Z",
      "merge_commit_sha" => merge_commit
    })
  end

  defp merged_event(id, commit) do
    %{
      "event" => "merged",
      "id" => id,
      "commit_id" => commit,
      "created_at" => "2026-12-31T10:00:00Z"
    }
  end

  defp check_run(id, job, status, conclusion, suite) do
    %{
      "id" => id,
      "check_suite" => %{"id" => suite},
      "name" => job,
      "head_sha" => @a,
      "status" => status,
      "conclusion" => conclusion,
      "app" => %{"slug" => "github-actions"},
      "started_at" => "2026-12-31T09:00:00Z",
      "completed_at" => if(status == "completed", do: "2026-12-31T09:05:00Z")
    }
  end

  defp run_result(status, conclusion, suite),
    do: %{"attempt" => nil, "status" => status, "conclusion" => conclusion, "suite" => suite}

  defp build(tag, commit), do: %{"product" => "widget", "tag" => tag, "sourceCommit" => commit}

  # Stops a watcher, changes what it will read, and starts it again: the
  # gateway opens a new launch. Returns that launch.
  defp restart_watcher(ctx, sentinel, change) do
    previous = open_launch(ctx, sentinel)
    ok!(ctx, ["sentinel", "disable", sentinel])
    await("#{sentinel}'s launch to close", ctx, fn -> open_launch(ctx, sentinel) == nil end)
    change.()
    ok!(ctx, ["sentinel", "enable", sentinel])
    await_launch(ctx, sentinel, previous)
  end

  defp await_launch(ctx, sentinel, previous) do
    await("#{sentinel} to start", ctx, fn ->
      open_launch(ctx, sentinel) not in [nil, previous]
    end)

    open_launch(ctx, sentinel)
  end

  defp open_launch(ctx, sentinel) do
    case Substrate.query(
           ctx.base_dir,
           "SELECT launchId FROM sentinel_launches " <>
             "WHERE sentinel='#{sentinel}' AND endedAt IS NULL"
         ) do
      [%{"launchId" => launch}] -> launch
      _ -> nil
    end
  end

  # Waits for `count` typed observations of the selection from `launch`.
  defp await_observations(ctx, event, scope, launch, count, tries \\ 240) do
    from = fn -> Enum.filter(observations(ctx, event, scope), &(&1["launchId"] == launch)) end

    await(
      "#{count} #{event} observation(s) from #{launch}",
      ctx,
      fn -> length(from.()) >= count end,
      tries
    )

    from.()
  end

  # The gateway's typed observations of one selection, in evidence order, each
  # with the witness its fact carries.
  defp observations(ctx, event, scope) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT o.factId, o.launchId, o.occurrence, o.observedAt, o.orderValue, f.payload " <>
        "FROM sentinel_observations o JOIN condition_facts f ON f.id = o.factId " <>
        "WHERE o.event='#{event}' AND o.selection='#{scope}' " <>
        "ORDER BY o.launchSeq, o.orderValue, o.factId"
    )
    |> Enum.map(fn row ->
      payload = JSON.decode!(row["payload"])
      assert payload["scope"] == scope
      row |> Map.delete("payload") |> Map.put("witness", JSON.decode!(payload["witness"]))
    end)
  end

  defp fact_count(ctx, event, scope) do
    [%{"n" => n}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT COUNT(*) AS n FROM condition_facts WHERE kind='#{event}' AND scope='#{scope}'"
      )

    n
  end

  defp latest_fact(ctx, event, scope),
    do: ok!(ctx, ["fact-get", "--kind", event, "--scope", scope])["fact"]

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
      JSON.encode!(%{url: "http://127.0.0.1:#{ctx.port}", token: token, sessionKey: session})
    )

    dir
  end

  defp head(pull, occurrence, sample, oid, corrects \\ nil) do
    canonical(%{
      "v" => 1,
      "type" => "github.pull.head/v1",
      "subject" => pull,
      "occurrence" => occurrence,
      "observedAt" => 1_000 + sample,
      "providerAt" => nil,
      "order" => %{"basis" => "serialized", "value" => sample},
      "result" => %{"state" => "open", "head" => oid, "base" => "refs/heads/main"},
      "corrects" => corrects
    })
  end

  defp bundle(opts \\ []) do
    type = Keyword.get(opts, :type, "github.pull.head/v1")

    extra =
      case opts[:detail] do
        nil -> ""
        name -> ~s(  { name = "#{name}", description = "Not allowed." },\n)
      end

    %{
      "manifest.toml" => """
      root_archetype = "#{@kit}.lead"
      purpose = "Report what a synthetic watcher observed."

      [[sentinels]]
      name = "watch"
      command = "sentinels/watch"
      requires = []

      [[sentinels.events]]
      name = "pull-head"
      description = "A pull request's head as the watcher read it."
      witness = "#{type}"
      details = [
        { name = "scope", description = "Canonical selection." },
        { name = "witness", description = "Typed observation JSON." },
      #{extra}]

      [[sentinels.events]]
      name = "seen"
      description = "Something the watcher noticed."
      details = [
        { name = "scope", description = "What it is about." },
        { name = "note", description = "Free text." },
      ]
      """,
      "archetypes/lead.toml" => """
      name = "lead"
      skills = ["#{@kit}-check"]

      [guidance]
      text = '#include "#{@kit}-lead.md"'
      """,
      "guidance/#{@kit}-lead.md" => "Watch.\n",
      "skills/#{@kit}-check/SKILL.md" => "---\nname: #{@kit}-check\ndescription: Check.\n---\n",
      "sentinels/watch" => watcher(),
      "README.md" => "# #{@kit}\n"
    }
  end

  # The synthetic watcher. It posts each request, one argument per line, once,
  # and records the CLI's output and exit status. Requests survive a restart and
  # are not posted twice.
  defp watcher do
    """
    #!/bin/sh
    mkdir -p requests replies
    while :; do
      for req in requests/*.args; do
        [ -e "$req" ] || continue
        name=$(basename "$req" .args)
        [ -e "replies/$name.code" ] && continue
        set --
        while IFS= read -r line; do set -- "$@" "$line"; done < "$req"
        tightbeam sentinel post "$@" > "replies/$name.out" 2>&1
        echo $? > "replies/$name.tmp" && mv "replies/$name.tmp" "replies/$name.code"
      done
      sleep 0.2
    done
    """
  end

  defp watcher_post!(ctx, name, event, key, scope, witness) do
    {out, code} = watcher_run(ctx, name, event, key, scope, witness)
    assert code == 0, "the watcher's post #{name} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp watcher_refused(ctx, name, event, key, scope, witness) do
    {out, code} = watcher_run(ctx, name, event, key, scope, witness)
    assert code != 0, "the watcher's post #{name} was not refused: #{out}"
    out
  end

  defp watcher_run(ctx, name, event, key, scope, witness) do
    run = Path.join([ctx.base_dir, "sentinels", @kit, "watch"])
    requests = Path.join(run, "requests")
    File.mkdir_p!(requests)

    args =
      ["--event", event, "--key", key] ++
        ["--detail", "scope=#{scope}", "--detail", "witness=#{witness}"]

    tmp = Path.join(requests, name <> ".part")
    File.write!(tmp, Enum.map_join(args, "", &(&1 <> "\n")))
    File.rename!(tmp, Path.join(requests, name <> ".args"))

    code = Path.join([run, "replies", name <> ".code"])
    await("the watcher's post #{name}", ctx, fn -> File.exists?(code) end)
    out = File.read!(Path.join([run, "replies", name <> ".out"]))
    {out, code |> File.read!() |> String.trim() |> String.to_integer()}
  end

  # A post that only names the sentinel: the process name it would use, but no
  # launch credential.
  defp post!(ctx, event, key, details) do
    ok!(
      ctx,
      ["sentinel", "post", "--event", event, "--key", key] ++
        Enum.flat_map(details, &["--detail", &1]),
      as: ["--as-process", "sentinel:" <> @sentinel, "--owner", ctx.client.user_id]
    )
  end

  # The launch the gateway's sentinel log names for the watcher's newest start.
  defp latest_launch(ctx) do
    log = Path.join([ctx.base_dir, "sentinels", @kit, "watch", "sentinel.log"])

    with {:ok, text} <- File.read(log),
         [_ | _] = starts <- Regex.scan(~r{ start #{@sentinel} .* launch=(\S+)}, text) do
      starts |> List.last() |> List.last()
    else
      _ -> nil
    end
  end

  defp fact_id(reply), do: reply["event"]["factId"] || reply["event"]["id"]

  defp await(what, ctx, done?, tries \\ 240) do
    cond do
      done?.() ->
        :ok

      tries == 0 ->
        flunk("#{what} did not happen; sentinels: #{inspect(ok!(ctx, ["sentinel", "list"]))}")

      true ->
        Process.sleep(250)
        await(what, ctx, done?, tries - 1)
    end
  end

  # Compact JSON with sorted keys, as a watcher writes it.
  defp canonical(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(fn {key, _value} -> key end)
      |> Enum.map_join(",", fn {key, value} -> JSON.encode!(key) <> ":" <> canonical(value) end)

    "{" <> pairs <> "}"
  end

  defp canonical(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &canonical/1) <> "]"

  defp canonical(value), do: JSON.encode!(value)

  defp live(ctx), do: ok!(ctx, ["identity", "status"])["liveRevision"]

  # Replaces the repository's files with `files` as one tagged commit.
  defp commit!(bare, files, tag) do
    work = bare <> ".work"

    unless File.dir?(work) do
      File.mkdir_p!(work)
      git!(work, ["init", "--quiet", "--initial-branch=main"])
      git!(work, ["init", "--quiet", "--bare", "--initial-branch=main", bare])
    end

    for entry <- File.ls!(work), entry != ".git", do: File.rm_rf!(Path.join(work, entry))

    for {path, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(work, path)))
      File.write!(Path.join(work, path), body)
    end

    File.chmod!(Path.join(work, "sentinels/watch"), 0o755)
    git!(work, ["add", "-A"])
    git!(work, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", tag])
    git!(work, ["tag", tag])
    git!(work, ["push", "--quiet", "--tags", bare, "main"])
    git!(work, ["rev-parse", "HEAD"])
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp ok!(ctx, args, opts \\ []) do
    {out, code} = cli(ctx, args, opts)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp refused(ctx, args) do
    {out, code} = cli(ctx, args, [])
    assert code != 0, "tightbeam #{Enum.join(args, " ")} was not refused: #{out}"
    out
  end

  defp cli(ctx, args, opts) do
    System.cmd(
      Path.join(ctx.base_dir, "bin/tightbeam"),
      args ++ Keyword.get(opts, :as, ["--as-user", ctx.client.user_id]),
      cd: Keyword.get(opts, :cd, ctx.sandbox.dir),
      stderr_to_stdout: true,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ]
    )
  end
end
