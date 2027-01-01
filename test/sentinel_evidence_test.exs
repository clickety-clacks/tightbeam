defmodule Tightbeam.SentinelEvidenceTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Identity, Placement, Schema}
  alias Tightbeam.{SentinelEvidence, SentinelLaunches, SentinelSupervisor}

  @head "witness/github/head"
  @merge "witness/github/merge"
  @check "witness/github/check"
  @route "witness/route/build"
  @repo "github.com/example/widget"
  @a String.duplicate("a", 40)
  @b String.duplicate("b", 40)
  @c String.duplicate("c", 40)

  setup do
    index = String.to_integer(System.get_env("GIT_CONFIG_COUNT", "0"))

    System.put_env(%{
      "GIT_CONFIG_COUNT" => Integer.to_string(index + 1),
      "GIT_CONFIG_KEY_#{index}" => "maintenance.auto",
      "GIT_CONFIG_VALUE_#{index}" => "false"
    })

    root =
      Path.join(System.tmp_dir!(), "tb-sentinel-evidence-#{System.unique_integer([:positive])}")

    bundles = Path.join(root, "kungfu")
    base = Path.join(root, "runtime")
    write_bundle!(bundles)

    previous = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, bundles)

    db = :"sentinel_evidence_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)
    Identity.init!(base)
    {:ok, candidate} = Identity.learn!(base, "witness", "test")
    {:ok, _revision} = Identity.publish_live!(base, candidate)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tightbeam, :kungfu_bundle_root_dir, previous),
        else: Application.delete_env(:tightbeam, :kungfu_bundle_root_dir)

      File.rm_rf!(root)
    end)

    scheduler = :"sentinel_evidence_scheduler_#{System.unique_integer([:positive])}"

    %{
      db: db,
      host: Placement.local_host_name(),
      handlers: Gateway.handlers(%{db: db, base_dir: base, wake_scheduler: scheduler})
    }
  end

  test "the declared types and their fixed details are what the catalog lists", ctx do
    events = ctx.handlers["sentinel-events"].(%{origin: "process:fixture", params: %{}}).events
    by_name = Map.new(events, &{&1.qualified, &1[:witness]})

    assert by_name[@head] == "github.pull.head/v1"
    assert by_name[@merge] == "github.pull.merge/v1"
    assert by_name[@check] == "github.check.attempt/v1"
    assert by_name[@route] == "route.build/v1"
    assert by_name["witness/github/plain"] == nil
  end

  test "a pull request head follows ordered samples and ignores a delayed one", ctx do
    {_launch, credential} = launch!(ctx, "witness/github")
    pull = %{"repo" => @repo, "pull" => 7}
    selection = %{event: @head, scope: SentinelEvidence.selection(pull)}

    assert SentinelEvidence.current(ctx.db, selection) == :awaiting

    first = post!(ctx, @head, credential, head_obs(pull, "s1", 1, @a, 1_000))

    assert {:ok, %{occurrence: "s1", result: %{"head" => @a}} = obs, %{coverage: "live"}} =
             SentinelEvidence.current(ctx.db, selection)

    assert obs.fact_id == first.event.fact_id
    assert obs.origin.sentinel == "witness/github"

    post!(ctx, @head, credential, head_obs(pull, "s3", 3, @b, 3_000))
    # Read before s3 but delivered after it: history only.
    late = post!(ctx, @head, credential, head_obs(pull, "s2", 2, @c, 2_000))

    assert {:ok, %{occurrence: "s3", result: %{"head" => @b}}, _} =
             SentinelEvidence.current(ctx.db, selection)

    assert %{delayed: true, observed_at: 2_000} = SentinelEvidence.get(ctx.db, late.event.fact_id)

    assert ~w(s2 s3 s1) ==
             Enum.map(SentinelEvidence.observations(ctx.db, selection), & &1.occurrence)
  end

  test "a staging rollback, an unreadable route and an ended watcher mean different things",
       ctx do
    {launch, credential} = launch!(ctx, "witness/route")
    route = %{"route" => "staging"}
    selection = %{event: @route, scope: SentinelEvidence.selection(route)}

    post!(ctx, @route, credential, route_obs(route, "r1", 1, serving("v2", @b)))

    assert {:ok, %{result: %{"build" => %{"tag" => "v2"}}}, _} =
             SentinelEvidence.current(ctx.db, selection)

    # Rollback: staging returns the earlier build and that is now current.
    post!(ctx, @route, credential, route_obs(route, "r2", 2, serving("v1", @a)))

    assert {:ok, %{occurrence: "r2", result: %{"build" => %{"tag" => "v1"}}}, _} =
             SentinelEvidence.current(ctx.db, selection)

    unavailable = %{"state" => "unavailable", "reason" => "connection refused"}
    post!(ctx, @route, credential, route_obs(route, "r3", 3, unavailable))

    assert {:unknown, "route-unavailable", %{occurrence: "r2", observed_at: 2}} =
             SentinelEvidence.current(ctx.db, selection)

    post!(ctx, @route, credential, route_obs(route, "r4", 4, serving("v1", @a)))
    :ok = SentinelLaunches.close(ctx.db, launch, "stopped")

    assert {:unknown, "coverage-lapsed", %{occurrence: "r4"}} =
             SentinelEvidence.current(ctx.db, selection)
  end

  test "a restarted watcher answers only after its own fresh sample; rival launches are unordered",
       ctx do
    {_first, before} = launch!(ctx, "witness/github")
    pull = %{"repo" => @repo, "pull" => 11}
    selection = %{event: @head, scope: SentinelEvidence.selection(pull)}
    post!(ctx, @head, before, head_obs(pull, "s9", 9, @a, 9_000))

    # A new launch closes the old one; its clock and counter start again.
    {_second, after_restart} = launch!(ctx, "witness/github", started_at: 1)

    assert {:unknown, "coverage-lapsed", %{occurrence: "s9", watcher: "witness/github"}} =
             SentinelEvidence.current(ctx.db, selection)

    post!(ctx, @head, after_restart, head_obs(pull, "r1", 1, @b, 1))

    assert {:ok, %{occurrence: "r1", result: %{"head" => @b}} = obs, _} =
             SentinelEvidence.current(ctx.db, selection)

    assert %{watcher: "witness/github", selection: ^selection, subject: ^pull} = obs
    assert is_integer(obs.fact_id) and obs.observed_at == 1

    # The same watcher also running under another supervision cannot be ordered.
    {_rival, rival} = launch!(ctx, "witness/github", host: "elsewhere")
    post!(ctx, @head, rival, head_obs(pull, "x1", 1, @c, 2))
    assert {:unknown, "conflicting", nil} = SentinelEvidence.current(ctx.db, selection)
  end

  test "conflicts and the last answer are read over the whole selection, not a window", ctx do
    pull = %{"repo" => @repo, "pull" => 12}
    selection = %{event: @head, scope: SentinelEvidence.selection(pull)}
    {_a, a} = launch!(ctx, "witness/github")
    post!(ctx, @head, a, head_obs(pull, "a1", 1, @a, 1))
    {_b, b} = launch!(ctx, "witness/github", host: "elsewhere")

    for n <- 1..51 do
      post!(ctx, @head, b, head_obs(pull, "b#{n}", n, @b, n))
    end

    assert {:unknown, "conflicting", nil} = SentinelEvidence.current(ctx.db, selection)

    # An older launch still open that samples only after the newer one is a rival too.
    other = %{"repo" => @repo, "pull" => 13}
    late = %{event: @head, scope: SentinelEvidence.selection(other)}
    post!(ctx, @head, b, head_obs(other, "b-first", 100, @b, 100))
    older = post!(ctx, @head, a, head_obs(other, "a-late", 2, @a, 2))
    assert SentinelEvidence.get(ctx.db, older.event.fact_id).delayed
    assert {:unknown, "conflicting", nil} = SentinelEvidence.current(ctx.db, late)

    {_r, r} = launch!(ctx, "witness/route")
    route = %{"route" => "busy"}
    busy = %{event: @route, scope: SentinelEvidence.selection(route)}
    post!(ctx, @route, r, route_obs(route, "ok", 1, serving("v3", @c)))
    down = %{"state" => "unavailable", "reason" => "timeout"}

    for n <- 2..52 do
      post!(ctx, @route, r, route_obs(route, "down#{n}", n, down))
    end

    assert {:unknown, "route-unavailable", %{occurrence: "ok", observed_at: 1}} =
             SentinelEvidence.current(ctx.db, busy)
  end

  test "a rerun is its own occurrence and a merge keeps the integration commit", ctx do
    {_launch, credential} = launch!(ctx, "witness/github")
    check = %{"repo" => @repo, "commit" => @a, "app" => "github-actions", "job" => "linux"}
    selection = %{event: @check, scope: SentinelEvidence.selection(check)}

    post!(ctx, @check, credential, check_obs(check, "run-1", 1, "failure"))
    post!(ctx, @check, credential, check_obs(check, "run-2", 2, "success"))

    assert %{result: %{"attempt" => 1, "conclusion" => "failure"}} =
             SentinelEvidence.occurrence(ctx.db, selection, "run-1")

    assert %{result: %{"attempt" => 2, "conclusion" => "success"}, order: %{value: 2}} =
             SentinelEvidence.occurrence(ctx.db, selection, "run-2")

    pull = %{"repo" => @repo, "pull" => 7}

    merge = %{
      "v" => 1,
      "type" => "github.pull.merge/v1",
      "subject" => pull,
      "occurrence" => "timeline-99",
      "observedAt" => 5_000,
      "providerAt" => 4_000,
      "order" => %{"basis" => "provider", "value" => 4_000},
      "result" => %{
        "mergeCommit" => @c,
        "base" => "refs/heads/main",
        "observedHead" => nil,
        "mergedAt" => 4_000
      },
      "corrects" => nil
    }

    post!(ctx, @merge, credential, merge)

    assert %{result: %{"mergeCommit" => @c, "observedHead" => nil}, provider_at: 4_000} =
             SentinelEvidence.occurrence(
               ctx.db,
               %{event: @merge, scope: SentinelEvidence.selection(pull)},
               "timeline-99"
             )
  end

  test "an occurrence retried from a later launch is the same fact; different content conflicts",
       ctx do
    {first_launch, first} = launch!(ctx, "witness/github")
    check = %{"repo" => @repo, "commit" => @a, "app" => "github-actions", "job" => "linux"}
    original = post!(ctx, @check, first, check_obs(check, "run-1", 1, "success"))

    :ok = SentinelLaunches.close(ctx.db, first_launch, "exit status=0")
    {_launch, second} = launch!(ctx, "witness/github")

    again = post!(ctx, @check, second, check_obs(check, "run-1", 1, "success"), "retry-key")
    assert again.event.fact_id == original.event.fact_id

    # A later read of the same occurrence keeps the time it was first read.
    reread = %{check_obs(check, "run-1", 1, "success") | "observedAt" => 9_000}

    assert post!(ctx, @check, second, reread, "reread-key").event.fact_id ==
             original.event.fact_id

    # The same reread under the key it was first filed with is the same fact too.
    assert post!(ctx, @check, second, reread, "retry-key").event.fact_id ==
             original.event.fact_id

    selection = %{event: @check, scope: SentinelEvidence.selection(check)}
    assert %{observed_at: 1_000} = SentinelEvidence.occurrence(ctx.db, selection, "run-1")

    # A genuinely changed result under a reused key still conflicts, as does a
    # changed read time from a post that is not bound to the launch.
    changed = %{check_obs(check, "run-1", 1, "failure") | "observedAt" => 9_000}
    assert %{code: "conflict"} = post(ctx, @check, second, changed, "retry-key")
    assert %{code: "conflict"} = post(ctx, @check, nil, reread, "retry-key")

    assert %{code: "conflict"} =
             post(ctx, @check, second, check_obs(check, "run-1", 1, "failure"), "other-key")
  end

  test "an unreadable pull request head withholds the previous head until a fresh read", ctx do
    {_launch, credential} = launch!(ctx, "witness/github")
    pull = %{"repo" => @repo, "pull" => 14}
    selection = %{event: @head, scope: SentinelEvidence.selection(pull)}
    post!(ctx, @head, credential, head_obs(pull, "s1", 1, @a, 1_000))

    down = %{"state" => "unavailable", "reason" => "read failed: ReadError"}
    post!(ctx, @head, credential, observation("github.pull.head/v1", pull, "s2", 2, 2_000, down))

    assert {:unknown, "read-unavailable", %{occurrence: "s1", result: %{"head" => @a}}} =
             SentinelEvidence.current(ctx.db, selection)

    assert %{code: "invalid"} =
             post(
               ctx,
               @head,
               credential,
               observation("github.pull.head/v1", pull, "s3", 3, 3_000, %{
                 "state" => "unavailable"
               })
             )

    post!(ctx, @head, credential, head_obs(pull, "s4", 4, @b, 4_000))

    assert {:ok, %{occurrence: "s4", result: %{"head" => @b}}, _} =
             SentinelEvidence.current(ctx.db, selection)
  end

  test "a check correction withdraws only a run in its own proven suite", ctx do
    {_launch, credential} = launch!(ctx, "witness/github")
    check = %{"repo" => @repo, "commit" => @b, "app" => "github-actions", "job" => "linux"}
    selection = %{event: @check, scope: SentinelEvidence.selection(check)}
    in_suite = fn obs, suite -> put_in(obs, ["result", "suite"], suite) end
    post!(ctx, @check, credential, check_obs(check, "a-run", 1, "failure"))
    post!(ctx, @check, credential, in_suite.(check_obs(check, "loose", 2, "failure"), nil))

    for {occurrence, suite, target} <- [
          {"b-fix", 2, "a-run"},
          {"nil-fix", nil, "a-run"},
          {"to-loose", 1, "loose"}
        ] do
      correction = %{
        in_suite.(check_obs(check, occurrence, 3, "success"), suite)
        | "corrects" => target
      }

      assert %{code: "invalid"} = post(ctx, @check, credential, correction)
    end

    assert %{corrected_by: nil} = SentinelEvidence.occurrence(ctx.db, selection, "a-run")

    fix = %{check_obs(check, "a-fix", 4, "success") | "corrects" => "a-run"}
    post!(ctx, @check, credential, fix)
    assert %{corrected_by: "a-fix"} = SentinelEvidence.occurrence(ctx.db, selection, "a-run")
  end

  test "a correction withdraws the current answer it names", ctx do
    {_launch, credential} = launch!(ctx, "witness/github")
    pull = %{"repo" => @repo, "pull" => 8}
    selection = %{event: @head, scope: SentinelEvidence.selection(pull)}
    post!(ctx, @head, credential, head_obs(pull, "s1", 1, @a, 1_000))
    post!(ctx, @head, credential, head_obs(pull, "s2", 2, @b, 2_000))

    assert %{code: "invalid"} =
             post(ctx, @head, credential, %{
               head_obs(pull, "s3", 3, @b, 3_000)
               | "corrects" => "nope"
             })

    post!(ctx, @head, credential, %{head_obs(pull, "s3", 3, @b, 3_000) | "corrects" => "s2"})

    # The correction is itself the newest sample; its own head answers.
    assert {:ok, %{occurrence: "s3", corrects: "s2"}, _} =
             SentinelEvidence.current(ctx.db, selection)

    assert %{corrected_by: "s3"} = SentinelEvidence.occurrence(ctx.db, selection, "s2")
  end

  test "only a launch-bound post of a valid observation becomes evidence", ctx do
    {_launch, credential} = launch!(ctx, "witness/github")
    pull = %{"repo" => @repo, "pull" => 9}
    selection = %{event: @head, scope: SentinelEvidence.selection(pull)}

    unbound = post!(ctx, @head, nil, head_obs(pull, "s1", 1, @a, 1_000))
    assert unbound.post_origin == %{kind: "name-only"}
    assert SentinelEvidence.get(ctx.db, unbound.event.fact_id) == nil
    assert SentinelEvidence.current(ctx.db, selection) == :awaiting

    wrong_scope = head_obs(%{"repo" => @repo, "pull" => 10}, "s2", 2, @a, 2_000)

    assert %{code: "invalid"} =
             post(
               ctx,
               @head,
               credential,
               wrong_scope,
               "wrong-scope",
               SentinelEvidence.selection(pull)
             )

    short = put_in(head_obs(pull, "s3", 3, @a, 3_000), ["result", "head"], "abc")
    assert %{code: "invalid"} = post(ctx, @head, credential, short)

    provider = put_in(head_obs(pull, "s4", 4, @a, 4_000), ["order", "basis"], "provider")
    assert %{code: "invalid"} = post(ctx, @head, credential, provider)

    assert SentinelEvidence.current(ctx.db, selection) == :awaiting
  end

  test "plans hear each new observation once and each launch change that ends a launch", ctx do
    {first, credential} = launch!(ctx, "witness/github")
    pull = %{"repo" => @repo, "pull" => 11}
    late = head_obs(pull, "s1", 1, @a, 900)

    calls =
      hook_calls(ctx, fn ->
        filed = post!(ctx, @head, credential, head_obs(pull, "s2", 2, @a, 1_000))
        # The same post retried, a reread under a new key and a delayed sample.
        post!(ctx, @head, credential, head_obs(pull, "s2", 2, @a, 1_000))
        post!(ctx, @head, credential, head_obs(pull, "s2", 2, @a, 1_500), "reread")
        delayed = post!(ctx, @head, credential, late)
        send(self(), {:filed, filed.event.fact_id, delayed.event.fact_id})
      end)

    assert_received {:filed, filed, delayed}

    assert [{:sentinel, %{fact_id: ^filed} = obs, %{}}, {:sentinel, %{fact_id: ^delayed}, %{}}] =
             calls

    assert obs.selection == %{event: @head, scope: SentinelEvidence.selection(pull)}

    # The supervisor's callback is the production path from launch changes to plans.
    coverage = &SentinelSupervisor.coverage_changed_in_txn/2
    {second, _} = launch!(ctx, "witness/github", coverage: coverage)
    {other, _} = launch!(ctx, "witness/route", coverage: coverage)
    {elsewhere, _} = launch!(ctx, "witness/github", host: "elsewhere", coverage: coverage)

    calls =
      hook_calls(ctx, fn ->
        # Opening the first launch of a sentinel on a host replaces nothing.
        launch!(ctx, "witness/other", coverage: coverage)
        :ok = SentinelLaunches.close(ctx.db, first, "exited", coverage)
        :ok = SentinelLaunches.close(ctx.db, second, "exited", coverage)
        :ok = SentinelLaunches.close(ctx.db, second, "exited", coverage)
        :ok = SentinelLaunches.close_host(ctx.db, ctx.host, "supervisor-restart", coverage)
        :ok = SentinelLaunches.close_host(ctx.db, ctx.host, "supervisor-restart", coverage)
      end)

    assert [{:sentinel_coverage, [closed]}, {:sentinel_coverage, host_closed}] = calls
    assert %{launch_id: ^second, end_reason: "exited", ended_at: ended} = closed
    assert is_integer(ended)
    assert Enum.all?(host_closed, &(&1.end_reason == "supervisor-restart"))
    refute elsewhere in Enum.map(host_closed, & &1.launch_id)
    assert other in Enum.map(host_closed, & &1.launch_id)

    calls =
      hook_calls(ctx, fn ->
        launch!(ctx, "witness/github", host: "elsewhere", coverage: coverage)
      end)

    assert [{:sentinel_coverage, [%{launch_id: ^elsewhere, end_reason: "superseded"}, added]}] =
             calls

    assert %{host: "elsewhere", ended_at: nil} = added
  end

  # Source calls into the plan hook made by the database owner, in order.
  defp hook_calls(ctx, fun) do
    owner = Process.whereis(ctx.db)
    traced = {Tightbeam.WorkItemSummary, :source_changed_in_txn, :_}
    # A pattern matches only loaded code; this file may run first.
    Code.ensure_loaded!(Tightbeam.WorkItemSummary)
    2 = :erlang.trace_pattern(traced, true, [:global])
    1 = :erlang.trace(owner, true, [:call, {:tracer, self()}])

    try do
      fun.()
    after
      :erlang.trace(owner, false, [:call])
      :erlang.trace_pattern(traced, false, [:global])
    end

    collect_hook_calls(owner, [])
  end

  defp collect_hook_calls(owner, acc) do
    receive do
      {:trace, ^owner, :call, {Tightbeam.WorkItemSummary, :source_changed_in_txn, args}} ->
        call =
          case args do
            [_txn, {kind, value}] -> {kind, value}
            [_txn, {kind, value}, call] -> {kind, value, call}
          end

        collect_hook_calls(owner, [call | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp launch!(ctx, sentinel, opts \\ []) do
    SentinelLaunches.open(
      ctx.db,
      %{
        host: Keyword.get(opts, :host, ctx.host),
        sentinel: sentinel,
        revision: nil,
        command_sha256: String.duplicate("0", 64),
        started_at: Keyword.get(opts, :started_at, System.system_time(:millisecond))
      },
      Keyword.get(opts, :coverage)
    )
  end

  defp head_obs(pull, occurrence, sample, head, observed_at) do
    observation("github.pull.head/v1", pull, occurrence, sample, observed_at, %{
      "state" => "open",
      "head" => head,
      "base" => "refs/heads/main"
    })
  end

  defp route_obs(route, occurrence, sample, result),
    do: observation("route.build/v1", route, occurrence, sample, sample, result)

  defp serving(tag, commit),
    do: %{
      "state" => "serving",
      "build" => %{"product" => "widget", "tag" => tag, "sourceCommit" => commit}
    }

  defp check_obs(check, occurrence, attempt, conclusion) do
    %{
      observation("github.check.attempt/v1", check, occurrence, attempt, 1_000, %{
        "attempt" => attempt,
        "status" => "completed",
        "suite" => 1,
        "conclusion" => conclusion
      })
      | "order" => %{"basis" => "provider", "value" => attempt}
    }
  end

  defp observation(type, subject, occurrence, sample, observed_at, result) do
    %{
      "v" => 1,
      "type" => type,
      "subject" => subject,
      "occurrence" => occurrence,
      "observedAt" => observed_at,
      "providerAt" => nil,
      "order" => %{"basis" => "serialized", "value" => sample},
      "result" => result,
      "corrects" => nil
    }
  end

  defp post!(ctx, event, credential, observation, key \\ nil) do
    result = post(ctx, event, credential, observation, key)
    assert %{event: %{fact_id: _}} = result
    result
  end

  defp post(ctx, event, credential, observation, key \\ nil, scope \\ nil) do
    sentinel = event |> String.split("/") |> Enum.take(2) |> Enum.join("/")
    process = "sentinel:" <> sentinel
    scope = scope || SentinelEvidence.selection(observation["subject"])

    params = %{
      event: event,
      key: key || "#{event}:#{observation["occurrence"]}:#{inspect(observation["result"])}",
      detail: ["scope=" <> scope, "witness=" <> JSON.encode!(observation)]
    }

    params = if credential, do: Map.put(params, :launch, credential), else: params

    ctx.handlers["sentinel-post"].(%{
      verb: "sentinel-post",
      origin: "process:" <> process,
      principal: {:process, process},
      params: params
    })
  end

  defp write_bundle!(root) do
    dir = Path.join(root, "witness")
    File.mkdir_p!(Path.join(dir, "sentinels"))

    for name <- ~w(github route) do
      File.write!(Path.join(dir, "sentinels/#{name}"), "#!/bin/sh\nexec sleep 600\n")
      File.chmod!(Path.join(dir, "sentinels/#{name}"), 0o755)
    end

    witness = fn name, type ->
      """
      [[sentinels.events]]
      name = "#{name}"
      description = "A synthetic #{type} observation."
      witness = "#{type}"
      details = [
        { name = "scope", description = "Canonical selection." },
        { name = "witness", description = "Typed observation JSON." },
      ]
      """
    end

    File.write!(Path.join(dir, "manifest.toml"), """
    purpose = "Synthetic witness evidence proof."
    root_archetype = "default"

    [[sentinels]]
    name = "github"
    command = "sentinels/github"
    requires = []

    #{witness.("head", "github.pull.head/v1")}
    #{witness.("merge", "github.pull.merge/v1")}
    #{witness.("check", "github.check.attempt/v1")}
    [[sentinels.events]]
    name = "plain"
    description = "An ordinary event."
    details = [{ name = "item", description = "An item." }]

    [[sentinels]]
    name = "route"
    command = "sentinels/route"
    requires = []

    #{witness.("build", "route.build/v1")}
    """)
  end
end
