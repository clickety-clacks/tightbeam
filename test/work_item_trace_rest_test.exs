defmodule Tightbeam.WorkItemTraceRestTest do
  use Tightbeam.TestCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{
    Archetypes,
    DB,
    Devices,
    ExecutionMap,
    Identity,
    Ledger,
    Schema,
    StateResources,
    WorkItems
  }

  alias Tightbeam.Firehose.Hub
  alias Tightbeam.Wire.Router

  setup do
    base_dir =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-work-item-trace-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(base_dir)
    :initialized = Identity.init!(base_dir)
    Archetypes.load!(base_dir)

    db = String.to_atom("work_item_trace_db_#{System.unique_integer([:positive])}")
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)
    start_supervised!({Hub, name: Hub})

    Devices.add_user(db, "admin", true)
    Devices.add_user(db, "owner", false)
    Devices.add_user(db, "other", false)

    owner_device = approved_device(db, "work-item-trace-owner", "Owner", "owner")
    owner_session = ensure_main_session(db, "owner")
    other_session = ensure_main_session(db, "other")

    opts = [
      db: db,
      base_dir: base_dir,
      handlers: %{},
      cli_token: "tbc_work_item_trace_rest",
      firehose_hub: Hub,
      session_status: fn _ -> nil end
    ]

    on_exit(fn -> File.rm_rf!(base_dir) end)

    %{
      db: db,
      opts: opts,
      token: owner_device.token,
      owner_session: owner_session,
      other_session: other_session
    }
  end

  test "an exact review and its withdrawal share a version with the plan and scoped history",
       ctx do
    item = insert_work_item!(ctx.db, "widget", "owner", 100)
    author = ctx.owner_session.session_key
    reviewer = ctx.other_session.session_key
    builder = ensure_main_session(ctx.db, "admin")
    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "owner", is_admin: false})
    observe_review_edges(ctx, author)

    producer =
      insert_assignment!(ctx.db, "build",
        holder: builder.session_key,
        opener_user: "owner",
        work_item_id: item,
        opened_at: 101
      )

    review = fn id, holder, opener, direct ->
      insert_assignment!(ctx.db, id,
        holder: holder,
        opener_user: opener,
        reviews_assignment_id: producer,
        work_item_id: direct,
        opened_at: 102
      )
    end

    card = review.("review", reviewer, "owner", item)
    hidden = review.("private-review", reviewer, "other", nil)
    self_review = review.("self-review", author, "owner", item)
    target = %{"repo" => "github.com/example/widget", "commit" => String.duplicate("a", 40)}

    entry = %{
      "id" => "review",
      "v" => 1,
      "kind" => "review.verdict",
      "mode" => "current",
      "subject" => %{"producerAssignment" => producer, "target" => %{"commits" => [target]}},
      "want" => %{"verdict" => "reviewed-clean"}
    }

    edit = fn params ->
      WorkItems.__handle__(ctx.db, "work-item-update", %{
        verb: "work-item-update",
        principal: {:session, author},
        origin: "agent:#{author}",
        session_key: nil,
        params: Map.put(params, :work_item_id, item)
      })
    end

    post = fn assignment, verdict, ref ->
      holder = if assignment == self_review, do: author, else: reviewer

      %{attest: attest} =
        Tightbeam.Assignments.__handle__(ctx.db, "attest", %{
          verb: "attest",
          principal: {:session, holder},
          origin: "agent:#{holder}",
          session_key: nil,
          firehose_in_txn: true,
          firehose_hub: Hub,
          params: %{
            assignment_id: assignment,
            kind: "verdict",
            verdict_kind: verdict,
            commit_refs: [ref]
          }
        })

      assert_receive {:firehose_notice, %{"class" => "work_item.updated", "payload" => payload}}
      snapshot = JSON.decode!(get(ctx, "/api/work-items/#{item}").resp_body)["item"]
      assert payload["rowVersion"] == snapshot["rowVersion"]
      assert payload["plan"] == snapshot["plan"]
      refute JSON.encode!(payload["plan"]) =~ attest.id
      attest.id
    end

    path = "/api/work-items/#{item}"
    read = fn -> JSON.decode!(get(ctx, path).resp_body)["item"] end
    page = fn query -> JSON.decode!(get(ctx, path <> "/witnesses" <> query).resp_body) end
    step = %{"id" => "ready", "title" => "Change ready", "status" => "done"}
    assert %{plan: _} = edit.(%{plan: %{"steps" => [step]}})
    assert %{plan: _} = edit.(%{plan_patch: %{"stepId" => "ready", "expects" => [entry]}})
    declared = read.()
    claim = hd(declared["plan"]["steps"])["witness"]
    assert claim["state"] == "awaiting"
    assert is_integer(claim["reportedAt"])
    assert claim["reportedBy"]["kind"] == "agent"
    post.(self_review, "reviewed-clean", target)
    wrong = %{target | "commit" => String.duplicate("b", 40)}
    post.(card, "reviewed-clean", wrong)
    assert [%{"state" => "awaiting", "observation" => nil}] = page.("")["items"]

    approval = post.(card, "reviewed-clean", target)
    approved = read.()
    [shown] = approved["plan"]["steps"]
    assert shown["witness"]["state"] == "satisfied"
    refute JSON.encode!(shown) =~ approval
    refute JSON.encode!(shown) =~ target["commit"]

    manual = [%{"sourceType" => "attest", "sourceId" => approval}]
    edit.(%{plan_patch: %{"stepId" => "ready", "confirmations" => manual}})
    confirmed = read.()
    edit.(%{plan: %{"steps" => [Map.put(step, "confirmations", [])]}})
    post.(self_review, "changes-requested", target)
    assert hd(read.()["plan"]["steps"])["witness"] == shown["witness"]
    post.(card, "changes-requested", wrong)
    assert hd(read.()["plan"]["steps"])["witness"] == shown["witness"]
    negative = post.(card, "changes-requested", target)
    after_review = read.()
    [shown] = after_review["plan"]["steps"]
    assert shown["status"] == "done"
    assert shown["confirmations"] == []
    assert shown["witness"]["reportedAt"] == claim["reportedAt"]
    assert shown["witness"]["state"] == "contradicted"

    latest = page.("?stepId=ready&limit=1")
    assert latest["rowVersion"] == after_review["rowVersion"]
    assert [current] = latest["items"]
    assert current["current"] and current["atVersion"] == latest["rowVersion"]
    assert current["observation"]["attestId"] == negative
    assert current["observation"]["at"] == hd(shown["witness"]["results"])["asOf"]
    assert current["observation"]["commits"] == [target]

    assert current["observation"]["by"] == %{
             "kind" => "agent",
             "relation" => nil,
             "sessionKey" => reviewer
           }

    assert current["manual"]["items"] == manual
    assert current["declaration"] == Map.put(entry, "access", "visible")
    assert latest["page"]["hasMoreBefore"]
    cursor = latest["page"]["oldestCursor"]
    previous = hd(page.("?stepId=ready&before=#{cursor}")["items"])
    refute previous["current"]
    assert previous["observation"]["attestId"] == approval
    assert get(ctx, path <> "/witnesses?stepId=other&before=#{cursor}").status == 400
    outside = approved_device(ctx.db, "outside", "Outside", "other")
    assert get(ctx, path <> "/witnesses", outside.token).status == 404
    assert get(ctx, path <> "/witnesses", ctx.other_session.cli_token).status == 200

    post.(hidden, "reviewed-clean", target)
    [restricted] = page.("?limit=1")["items"]
    assert restricted["state"] == "satisfied"
    assert restricted["observation"] == %{"access" => "withheld"}
    assert restricted["atVersion"] == read.()["rowVersion"]

    assert %{outcome: "revoked"} =
             Tightbeam.Assignments.__handle__(ctx.db, "revoke-assignment", %{
               verb: "revoke-assignment",
               principal: {:user, "other"},
               origin: "user:other",
               session_key: nil,
               params: %{assignment_id: hidden, reason: "Withdraw review"}
             })

    assert [%{"state" => "unknown", "reason" => "withdrawn"}] = page.("?limit=1")["items"]
    withdrawn = read.()
    edit.(%{plan_patch: %{"stepId" => "ready", "expects" => []}})
    retired = read.()
    [cleared] = retired["plan"]["steps"]
    refute Map.has_key?(cleared, "witness")
    assert cleared["confirmations"] == []
    refute Enum.any?(page.("")["items"], & &1["current"])

    # Plan edits and verdicts share the item version. Each changed result
    # remains current until the next change, including the final removal.
    versions = [
      declared["rowVersion"],
      approved["rowVersion"],
      confirmed["rowVersion"],
      after_review["rowVersion"],
      restricted["atVersion"],
      withdrawn["rowVersion"],
      retired["rowVersion"]
    ]

    assert versions == Enum.sort(Enum.uniq(versions))

    assert {:ok, intervals} =
             DB.query(
               ctx.db,
               """
               SELECT atVersion,supersededAtVersion FROM work_item_plan_history
               WHERE workItemId=?1 ORDER BY atVersion
               """,
               [item]
             )

    assert intervals == Enum.chunk_every(versions, 2, 1, :discard)

    assert {:ok, [["remedy:review-gained", 2], ["remedy:review-lost", 2]]} =
             DB.query(ctx.db, """
             SELECT origin,count(*) FROM wakes
             WHERE origin IN ('remedy:review-gained','remedy:review-lost')
             GROUP BY origin ORDER BY origin
             """)
  end

  defp seed_item(ctx) do
    item = insert_work_item!(ctx.db, "widget", "owner", 100)

    insert_assignment!(ctx.db, "build",
      holder: ctx.owner_session.session_key,
      opener_user: "owner",
      work_item_id: item,
      opened_at: 101
    )

    item
  end

  # Only tests that need the still-internal command.receipt kind seed history directly.
  defp seed_sources(ctx, item, entries) do
    witness =
      Tightbeam.WorkItemPlans.Witness.reconcile(nil, entries, fn _ ->
        %{"state" => "awaiting", "reason" => "no_observation", "asOf" => nil}
      end)

    step = %{
      "id" => "ready",
      "title" => "Ready",
      "claimActors" => [],
      "status" => "done",
      "confirmations" => [],
      "witness" => witness
    }

    plan = %{"steps" => [step]}

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               WorkItems.touch_version_in_txn(txn, item)

               DB.Txn.q(
                 txn,
                 "INSERT INTO work_item_plans(workItemId,document) VALUES (?1,?2)",
                 [item, JSON.encode!(plan)]
               )

               Tightbeam.WorkItemPlans.History.record_in_txn(txn, item, nil, plan)
             end)

    read_results(ctx)
  end

  defp read_results(ctx) do
    fn ->
      row = JSON.decode!(get(ctx, "/api/work-items/widget").resp_body)["item"]
      {row["rowVersion"], hd(row["plan"]["steps"])["witness"]["results"]}
    end
  end

  test "one head refresh changes both bindings once and coverage loss withdraws the seal", ctx do
    alias Tightbeam.{SentinelEvidence, SentinelLaunches}

    handlers = pull_handlers(ctx)
    repo = "github.com/Example/Widget"
    a = String.duplicate("a", 40)
    b = String.duplicate("b", 40)
    event = "example/watcher/head"
    pull = %{"repo" => repo, "pull" => 7}
    scope = SentinelEvidence.selection(pull)
    target = Map.put(pull, "event", event)

    entry = %{
      "id" => "review",
      "v" => 1,
      "kind" => "review.pull",
      "mode" => "current",
      "subject" => %{"producerAssignment" => "build", "target" => target},
      "want" => %{"verdict" => "reviewed-clean"}
    }

    assert {:ok, [^entry]} = Tightbeam.WorkItemPlans.Witness.normalize([entry])
    item = seed_item(ctx)
    reviewer = ctx.other_session.session_key

    insert_assignment!(ctx.db, "review",
      holder: reviewer,
      opener_user: "owner",
      reviews_assignment_id: "build",
      opened_at: 102
    )

    observe_review_edges(ctx, ctx.owner_session.session_key)

    verdict = fn kind, repository, oid ->
      assert %{attest: _} =
               Tightbeam.Assignments.__handle__(ctx.db, "attest", %{
                 verb: "attest",
                 principal: {:session, reviewer},
                 origin: "agent:#{reviewer}",
                 session_key: nil,
                 params: %{
                   assignment_id: "review",
                   kind: "verdict",
                   verdict_kind: kind,
                   commit_refs: [%{"repo" => repository, "commit" => oid}]
                 }
               })
    end

    host = Tightbeam.Placement.local_host_name()
    coverage = &Tightbeam.SentinelSupervisor.coverage_changed_in_txn/2

    launch_watcher = fn started_at ->
      attrs = %{
        host: host,
        sentinel: "example/watcher",
        revision: nil,
        command_sha256: String.duplicate("0", 64),
        started_at: started_at
      }

      SentinelLaunches.open(ctx.db, attrs, coverage)
    end

    post = fn credential, seq, oid ->
      result =
        if oid,
          do: %{"head" => oid, "state" => "open", "base" => "refs/heads/main"},
          else: %{"state" => "unavailable", "reason" => "read failed"}

      observation = %{
        "v" => 1,
        "type" => "github.pull.head/v1",
        "subject" => pull,
        "order" => %{"basis" => "serialized", "value" => seq},
        "occurrence" => "sample-#{seq}",
        "observedAt" => seq,
        "providerAt" => nil,
        "corrects" => nil,
        "result" => result
      }

      assert %{event: %{fact_id: id}} =
               handlers["sentinel-post"].(%{
                 verb: "sentinel-post",
                 origin: "process:sentinel:example/watcher",
                 principal: {:process, "sentinel:example/watcher"},
                 params: %{
                   event: event,
                   launch: credential,
                   key: observation["occurrence"],
                   detail: ["scope=" <> scope, "witness=" <> JSON.encode!(observation)]
                 }
               })

      id
    end

    # An old sample from the same live launch predates both declarations.
    {launch, credential} = launch_watcher.(1)
    sample = fn seq, oid -> post.(credential, seq, oid) end
    sample.(2, a)

    edit = fn params ->
      WorkItems.__handle__(ctx.db, "work-item-update", %{
        verb: "work-item-update",
        principal: {:session, ctx.owner_session.session_key},
        origin: "agent:#{ctx.owner_session.session_key}",
        session_key: nil,
        params: Map.put(params, :work_item_id, item)
      })
    end

    read = fn ->
      row = JSON.decode!(get(ctx, "/api/work-items/widget").resp_body)["item"]
      {row["rowVersion"], hd(row["plan"]["steps"])["witness"]["results"]}
    end

    step = %{"id" => "ready", "title" => "Ready", "status" => "done"}
    assert %{plan: _} = edit.(%{plan: %{"steps" => [step]}})
    declare = fn entries -> edit.(%{plan_patch: %{"stepId" => "ready", "expects" => entries}}) end

    for wrong <- [
          %{target | "repo" => "widget"},
          %{target | "event" => "head"},
          %{target | "pull" => 0},
          Map.put(target, "head", a)
        ] do
      assert %{code: "invalid_plan"} = declare.([put_in(entry, ["subject", "target"], wrong)])
    end

    assert %{code: "invalid_plan"} = declare.([%{entry | "mode" => "occurrence"}])
    assert %{plan: _} = declare.([entry, %{entry | "id" => "second"}])
    verdict.("reviewed-clean", repo, a)
    assert {_, [%{"state" => "awaiting"}, _]} = read.()

    demand = handlers["sentinel-demand"]

    params =
      Router.atomize_params_for_test("sentinel-demand", %{
        "kindPrefixes" => ["example/"],
        "launch" => credential
      })

    call = %{principal: {:process, "sentinel:example/watcher"}, params: params}
    ordinary = %{kind: event, filter: %{"scope" => [scope]}}
    fresh = Map.put(ordinary, :resample, true)
    assert demand.(call).demand == [fresh]
    assert scope == ~s({"pull":7,"repo":"github.com/Example/Widget"})
    wrong_type = fn -> [%{qualified: event, witness: "github.pull.merge/v1"}] end
    assert %{demand: []} = Tightbeam.SentinelSubscriptions.demand(ctx.db, [], call, wrong_type)
    assert demand.(%{call | principal: {:process, "sentinel:example/other"}}).demand == []
    assert demand.(%{call | params: Map.delete(params, :launch)}).demand == []
    assert demand.(%{call | params: %{params | kind_prefixes: ["other/"]}}).demand == []
    assert Tightbeam.FactProducers.demand(ctx.db, ["example/"]).demand == []

    # An overlapping standing subscription keeps its ordinary demand.
    assert {:ok, %{id: _}} =
             DB.transaction(ctx.db, fn txn ->
               Tightbeam.SentinelSubscriptions.subscribe_in_txn(
                 txn,
                 reviewer,
                 %{qualified: event, details: [%{name: "scope"}]},
                 [{"scope", scope}]
               )
             end)

    assert Tightbeam.SentinelSubscriptions.demand(ctx.db, ["example/"]).demand == [ordinary]
    sample.(1, b)
    assert demand.(call).demand == [fresh]
    assert {_, [%{"state" => "awaiting"}, _]} = read.()
    sample.(3, nil)
    assert demand.(call).demand == [ordinary]
    assert {_, [%{"state" => "unknown"}, _]} = read.()

    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "owner", is_admin: false})
    head_fact = sample.(4, a)
    assert {version, [%{"state" => "satisfied", "bindingVersion" => 1}, _]} = read.()
    assert_receive {:firehose_notice, %{"class" => "work_item.updated", "payload" => payload}}
    assert payload["rowVersion"] == version
    refute JSON.encode!(payload["plan"]) =~ repo
    refute JSON.encode!(payload["plan"]) =~ a
    assert ^head_fact = sample.(4, a)
    assert {^version, [%{"state" => "satisfied"}, _]} = read.()

    path = "/api/work-items/widget/witnesses?stepId=ready&expectationId=review"
    admin = approved_device(ctx.db, "review-admin", "Admin", "admin")
    visible = fn -> JSON.decode!(get(ctx, path, admin.token).resp_body)["items"] end
    [approved | _] = visible.()
    assert approved["declaration"] == Map.put(entry, "access", "visible")
    assert approved["observation"]["commits"] == [%{"repo" => repo, "commit" => a}]
    assert approved["observation"]["headAt"] == 4
    assert approved["observation"]["headFactId"] == to_string(head_fact)
    [restricted | _] = JSON.decode!(get(ctx, path).resp_body)["items"]
    assert restricted["state"] == "satisfied"
    assert restricted["observation"] == %{"access" => "withheld"}

    # A legacy editor does not redeclare the selection or reset the cursor.
    assert %{plan: _} = edit.(%{plan: %{"steps" => [step]}})
    assert {^version, [%{"state" => "satisfied"}, _]} = read.()
    assert demand.(call).demand == [ordinary]
    sample.(6, b)
    assert {moved, results} = read.()
    assert moved > version
    assert Enum.all?(results, &(&1["state"] == "stale" and &1["bindingVersion"] == 2))
    sample.(5, a)
    assert {^moved, ^results} = read.()
    [changed, original | _] = visible.()
    assert changed["state"] == "stale" and changed["current"]
    assert %{"authority" => "sentinel", "at" => 6, "head" => ^b} = changed["observation"]
    assert Enum.all?(results, &(&1["asOf"] == 6))
    refute JSON.encode!(results) =~ b
    [restricted_change | _] = JSON.decode!(get(ctx, path).resp_body)["items"]
    assert restricted_change["observation"] == %{"access" => "withheld"}
    refute original["current"]
    assert original["observation"] == approved["observation"]

    assert {:ok, [["remedy:review-gained", 1], ["remedy:review-lost", 1]]} =
             DB.query(ctx.db, """
             SELECT origin,count(*) FROM wakes WHERE origin LIKE 'remedy:review-%'
             GROUP BY origin ORDER BY origin
             """)

    verdict.("reviewed-clean", String.downcase(repo), b)
    assert {_, ^results} = read.()
    verdict.("reviewed-clean", repo, b)
    assert {_, [%{"state" => "satisfied", "bindingVersion" => 2}, _]} = read.()
    verdict.("changes-requested", repo, b)
    assert {_, [%{"state" => "contradicted"}, _]} = read.()
    sample.(7, a)
    assert {_, [%{"state" => "satisfied", "bindingVersion" => 3}, _]} = read.()

    # Demand never falls out of the watcher's poll, even as we retarget twice.
    other = put_in(entry, ["subject", "target", "pull"], 8)
    replacement = Map.put(step, "expects", [other])
    assert %{plan: _} = edit.(%{plan: %{"steps" => [replacement]}})
    assert {_, [%{"state" => "awaiting", "bindingVersion" => 4, "generation" => 2}]} = read.()
    assert %{plan: _} = declare.([entry])
    assert {_, [%{"state" => "awaiting", "bindingVersion" => 5, "generation" => 3}]} = read.()
    assert demand.(call).demand == [fresh]
    sample.(8, a)
    assert {_, [%{"state" => "satisfied", "bindingVersion" => 5}]} = read.()
    assert demand.(call).demand == [ordinary]

    # A failed read has its own fact without moving or re-approving the last head.
    sample.(11, nil)
    assert {failed, [%{"state" => "unknown", "bindingVersion" => 5, "asOf" => 8}]} = read.()
    [lost, prior | _] = visible.()
    assert lost["reason"] == "unavailable"
    assert prior["observation"]["headAt"] == 8
    selection = %{event: event, scope: scope}
    failure = SentinelEvidence.occurrence(ctx.db, selection, "sample-11")

    assert lost["observation"] == %{
             "access" => "visible",
             "authority" => "sentinel",
             "factId" => to_string(failure.fact_id),
             "at" => 11
           }

    [hidden | _] = JSON.decode!(get(ctx, path).resp_body)["items"]
    assert hidden["observation"] == %{"access" => "withheld"}
    assert demand.(call).demand == [ordinary]
    sample.(10, b)
    assert {^failed, [%{"state" => "unknown"}]} = read.()
    sample.(12, a)
    assert {_, [%{"state" => "satisfied", "bindingVersion" => 5}]} = read.()

    losses = fn ->
      sql = "SELECT count(*) FROM wakes WHERE origin='remedy:review-lost'"
      {:ok, [[n]]} = DB.query(ctx.db, sql)
      n
    end

    # Replacement, exit and supervisor restart each withdraw a live reading once.
    before_loss = losses.()
    {second, next} = launch_watcher.(13)
    assert {replaced, [%{"state" => "unknown", "bindingVersion" => 5, "asOf" => 12}]} = read.()
    :ok = SentinelLaunches.close(ctx.db, launch, "exited", coverage)
    assert {^replaced, [%{"state" => "unknown"}]} = read.()
    assert losses.() == before_loss + 1

    post.(next, 14, a)
    assert {_, [%{"state" => "satisfied", "bindingVersion" => 5}]} = read.()
    :ok = SentinelLaunches.close(ctx.db, second, "exited", coverage)
    assert {closed, [%{"state" => "unknown", "bindingVersion" => 5, "asOf" => 14}]} = read.()
    :ok = SentinelLaunches.close(ctx.db, second, "exited", coverage)
    assert {^closed, [%{"state" => "unknown"}]} = read.()
    assert losses.() == before_loss + 2

    {_, last} = launch_watcher.(15)
    post.(last, 16, a)
    assert {_, [%{"state" => "satisfied", "bindingVersion" => 5}]} = read.()
    :ok = SentinelLaunches.close_host(ctx.db, host, "supervisor-restart", coverage)
    assert {ended, [%{"state" => "unknown", "bindingVersion" => 5, "asOf" => 16}]} = read.()
    :ok = SentinelLaunches.close_host(ctx.db, host, "supervisor-restart", coverage)
    assert {^ended, [%{"state" => "unknown"}]} = read.()
    assert losses.() == before_loss + 3

    history = JSON.decode!(get(ctx, path).resp_body)["items"]
    assert Enum.count(history, & &1["current"]) == 1
    assert Enum.all?(history, &(&1["declaration"] == %{"access" => "withheld"}))
    assert %{plan: _} = declare.([])
    refute Enum.any?(visible.(), & &1["current"])
  end

  defp tool_entry(session, turn, call) do
    %{
      "v" => 1,
      "id" => call,
      "mode" => "occurrence",
      "kind" => "adapter.tool",
      "subject" => %{"sessionKey" => session, "turnSeq" => turn, "harnessToolCallId" => call},
      "want" => %{"reportedStatus" => "completed"}
    }
  end

  defp edit_tools(ctx, item, params) do
    WorkItems.__handle__(ctx.db, "work-item-update", %{
      verb: "work-item-update",
      principal: {:session, ctx.owner_session.session_key},
      origin: "agent:#{ctx.owner_session.session_key}",
      session_key: nil,
      params: Map.put(params, :work_item_id, item)
    })
  end

  defp declare_tools(ctx, item, entries) do
    step = %{"id" => "ready", "title" => "Ready", "status" => "done", "expects" => entries}
    assert %{plan: _} = edit_tools(ctx, item, %{plan: %{"steps" => [step]}})
    read_results(ctx)
  end

  test "adapter declarations select only an exact assigned turn and typed report", ctx do
    alias Tightbeam.{ToolActivity, ToolCalls}

    item = seed_item(ctx)
    session = ctx.other_session.session_key

    build =
      insert_assignment!(ctx.db, "remote",
        holder: session,
        opener_user: "owner",
        work_item_id: item,
        opened_at: 102
      )

    turn = insert_turn_for_session!(ctx, session, "task", nil, build)
    other = insert_turn_for_session!(ctx, session, "personal", nil)
    unrelated = insert_work_item!(ctx.db, "unrelated", "other", 103)

    foreign =
      insert_assignment!(ctx.db, "foreign",
        holder: session,
        opener_user: "other",
        work_item_id: unrelated,
        opened_at: 104
      )

    outside = insert_turn_for_session!(ctx, session, "elsewhere", nil, foreign)
    call = "Check-A"

    update = %{
      "toolCallId" => call,
      "kind" => "execute",
      "status" => "failed",
      "title" => "completed with exit 0",
      "_meta" => %{"terminal_exit" => %{"exit_code" => 2}}
    }

    fields =
      ToolCalls.normalize_notification(update)
      |> Map.put(:activity_input, ToolActivity.input("codex-acp@2.18.0", update))

    assert {:ok, :ended} = ToolCalls.observe(ctx.db, session, turn, call, fields, %{}, nil)
    entry = %{tool_entry(session, turn, call) | "id" => "check"}
    want = %{"reportedStatus" => "failed", "exitCode" => 2}
    read = declare_tools(ctx, item, [entry])
    assert {version, [%{"state" => "contradicted", "authority" => "adapter"}]} = read.()

    patch = fn value ->
      edit_tools(ctx, item, %{plan_patch: %{"stepId" => "ready", "expects" => [value]}})
    end

    for invalid <- [
          %{entry | "mode" => "current"},
          %{entry | "v" => 2},
          %{entry | "want" => %{"reportedStatus" => "pending"}},
          %{entry | "want" => %{"exitCode" => 2}},
          %{entry | "want" => %{want | "exitCode" => "2"}},
          %{entry | "want" => Map.put(want, "command", "example")},
          put_in(entry, ["subject", "turnSeq"], to_string(turn)),
          put_in(entry, ["subject", "turnSeq"], other),
          put_in(entry, ["subject", "turnSeq"], outside),
          put_in(entry, ["subject", "sessionKey"], ctx.owner_session.session_key),
          put_in(entry, ["subject", "harnessToolCallId"], 1),
          put_in(entry, ["subject", "executionId"], "example"),
          %{entry | "kind" => "command.receipt"}
        ] do
      assert %{code: "invalid_plan"} = patch.(invalid)
    end

    assert {^version, _} = read.()
    exact = %{entry | "want" => want}
    assert %{plan: _} = patch.(exact)
    assert {matched, [%{"state" => "satisfied", "asOf" => at, "generation" => 2}]} = read.()
    assert matched > version
    progress = %{"stepId" => "ready", "status" => "done"}
    assert %{plan: _} = edit_tools(ctx, item, %{plan_patch: progress})
    assert {^matched, _} = read.()

    path = "/api/work-items/widget/witnesses?expectationId=check"
    [restricted | _] = JSON.decode!(get(ctx, path).resp_body)["items"]
    assert restricted["declaration"] == %{"access" => "withheld"}
    assert restricted["observation"] == %{"access" => "withheld"}
    refute JSON.encode!(restricted) =~ call
    admin = approved_device(ctx.db, "tool-admin", "Admin", "admin")
    [current, former] = JSON.decode!(get(ctx, path, admin.token).resp_body)["items"]
    assert current["declaration"] == Map.put(exact, "access", "visible")
    assert former["observation"] == current["observation"]
    refute former["current"]

    assert %{
             "authority" => "adapter",
             "at" => ^at,
             "reportedStatus" => "failed",
             "termination" => %{"kind" => "exit", "exitCode" => 2}
           } = current["observation"]

    refute JSON.encode!(current) =~ update["title"]
    assert %{plan: _} = patch.(put_in(exact, ["want", "exitCode"], 0))
    assert {_, [%{"state" => "contradicted", "bindingVersion" => 1}]} = read.()
    assert %{plan: _} = patch.(put_in(exact, ["subject", "harnessToolCallId"], "check-a"))
    assert {_, [%{"state" => "awaiting", "bindingVersion" => 2}]} = read.()

    unmapped = ToolCalls.normalize_notification(%{update | "toolCallId" => "raw"})
    assert {:ok, :ended} = ToolCalls.observe(ctx.db, session, turn, "raw", unmapped, %{}, nil)
    assert %{plan: _} = patch.(put_in(exact, ["subject", "harnessToolCallId"], "raw"))
    assert {_, [%{"state" => "unknown", "reason" => "unavailable"}]} = read.()
  end

  test "turn end records missing tool evidence atomically and a late event can answer", ctx do
    alias Tightbeam.{ToolActivity, ToolCalls, WorkItemSummary}
    alias Tightbeam.WorkItemPlans.Sources

    item = seed_item(ctx)
    session = ctx.owner_session.session_key
    turn = insert_turn!(ctx, "tool-gaps", assignment_id: "build")
    assert {:ok, %{seq: ^turn} = claimed} = Ledger.claim_next(ctx.db, session, "tool-owner")
    opts = [owner_lease: claimed.owner_lease]
    open = Map.put(tool_entry(session, turn, "pending-call"), "id", "open")
    missing = tool_entry(session, turn, "absent-call")
    done = tool_entry(session, turn, "finished-call")
    read = declare_tools(ctx, item, [open, missing, done])

    observe = fn id, status ->
      update = %{"toolCallId" => id, "kind" => "execute", "status" => status}

      fields =
        ToolCalls.normalize_notification(update)
        |> Map.put(:activity_input, ToolActivity.input("claude-agent-acp@0.120.1", update))

      ToolCalls.observe(ctx.db, session, turn, id, fields, %{}, nil, fn txn, event ->
        WorkItemSummary.source_changed_in_txn(txn, {:adapter_activity, event})
      end)
    end

    assert {:ok, :started} = observe.("pending-call", "in_progress")
    assert {:ok, :ended} = observe.("finished-call", "completed")
    {before_end, live} = read.()
    assert Enum.map(live, & &1["state"]) == ~w(awaiting awaiting satisfied)

    assert {:ok, %{"state" => "awaiting"}} =
             DB.transaction(ctx.db, &Sources.resolve(&1, item, open, nil, []))

    assert {:error, %RuntimeError{message: "rollback turn"}} =
             DB.transaction(ctx.db, fn txn ->
               assert Ledger.finish_in_txn(txn, turn, "delivered", nil, opts)

               assert [[2]] =
                        DB.Txn.q(txn, """
                        SELECT COUNT(*) FROM work_item_plan_history
                        WHERE supersededAtVersion IS NULL
                          AND json_extract(document,'$.state')='unknown'
                        """)

               raise "rollback turn"
             end)

    assert {^before_end, ^live} = read.()
    assert :ok = Ledger.finish(ctx.db, turn, "delivered", nil, opts)
    {ended, results} = read.()
    assert ended > before_end
    assert Enum.map(results, & &1["state"]) == ~w(unknown unknown satisfied)
    assert Enum.map(results, & &1["reason"]) == ["incomplete", "unavailable", nil]
    refute JSON.encode!(results) =~ "pending-call"
    refute JSON.encode!(results) =~ "openCalls"

    assert {:ok, %{"state" => "unknown", "reason" => "unavailable"}} =
             DB.transaction(ctx.db, &Sources.resolve(&1, "another-item", open, nil, []))

    assert :already_terminal = Ledger.finish(ctx.db, turn, "failed", nil, opts)
    assert {^ended, ^results} = read.()
    assert {:ok, :ended} = observe.("pending-call", "completed")
    {late, corrected} = read.()
    assert late > ended
    assert Enum.map(corrected, & &1["state"]) == ~w(satisfied unknown satisfied)
    assert {:ok, :unchanged} = observe.("pending-call", "completed")

    assert :already_terminal = Ledger.finish(ctx.db, turn, "delivered", nil, opts)
    assert {^late, ^corrected} = read.()

    path = "/api/work-items/widget/witnesses?expectationId=open"
    [answer, gap, waiting] = JSON.decode!(get(ctx, path).resp_body)["items"]
    assert answer["atVersion"] == late
    assert answer["observation"]["reportedStatus"] == "completed"
    assert gap["reason"] == "incomplete" and is_nil(gap["observation"])
    assert waiting["state"] == "awaiting" and is_nil(waiting["observation"])

    exit = put_in(open, ["want", "exitCode"], 0)
    read = declare_tools(ctx, item, [exit])
    assert {_, [%{"state" => "unknown", "reason" => "incomplete"}]} = read.()
  end

  test "a batch of canceled turns updates both gaps at one work item version", ctx do
    item = seed_item(ctx)
    session = ctx.owner_session.session_key
    first = insert_turn!(ctx, "first", assignment_id: "build")
    second = insert_turn!(ctx, "second", assignment_id: "build")
    entries = [tool_entry(session, first, "a"), tool_entry(session, second, "b")]
    read = declare_tools(ctx, item, entries)
    {prior, _} = read.()
    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "owner", is_admin: false})

    assert {:ok, [^first, ^second]} =
             DB.transaction(ctx.db, &Ledger.drain_queued_for_retire_in_txn(&1, session, "done"))

    {version, results} = read.()
    assert version > prior
    assert Enum.map(results, & &1["state"]) == ~w(unknown unknown)
    assert Enum.map(results, & &1["reason"]) == ~w(unavailable unavailable)
    assert_receive {:firehose_notice, %{"class" => "work_item.updated", "payload" => payload}}
    assert payload["rowVersion"] == version
    refute_receive {:firehose_notice, %{"class" => "work_item.updated"}}

    assert {:ok, [[^version, 2]]} =
             DB.query(ctx.db, """
             SELECT atVersion,COUNT(*) FROM work_item_plan_history
             WHERE supersededAtVersion IS NULL GROUP BY atVersion
             """)
  end

  test "interrupted turn with a failed coverage snapshot leaves an unavailable result", ctx do
    alias Tightbeam.ToolCalls

    item = seed_item(ctx)
    session = ctx.owner_session.session_key
    turn = insert_turn!(ctx, "interrupted", assignment_id: "build")
    assert {:ok, %{seq: ^turn}} = Ledger.claim_next(ctx.db, session, "tool-owner")
    read = declare_tools(ctx, item, [tool_entry(session, turn, "open")])
    fields = ToolCalls.normalize_notification(%{"kind" => "execute", "status" => "pending"})
    assert {:ok, :started} = ToolCalls.observe(ctx.db, session, turn, "open", fields, %{}, nil)

    :ok =
      DB.execute(ctx.db, """
      CREATE TEMP TRIGGER refuse_snapshot BEFORE UPDATE OF toolCoverage ON turns
      BEGIN SELECT RAISE(ABORT, 'snapshot unavailable'); END
      """)

    assert [^turn] = Ledger.recover_running(ctx.db)

    assert {:ok, [["failed_unknown", nil]]} =
             DB.query(ctx.db, "SELECT status,toolCoverage FROM turns WHERE seq=?1", [turn])

    assert {version, [%{"state" => "unknown", "reason" => "unavailable"}]} = read.()
    assert [] = Ledger.recover_running(ctx.db)
    assert {^version, _} = read.()
  end

  test "legacy and unrecognized terminal coverage cannot identify an open call", ctx do
    alias Tightbeam.WorkItemPlans.Sources
    item = seed_item(ctx)

    for {key, coverage} <- [{"legacy", nil}, {"future", ~s({"v":2,"openCalls":["check"]})}] do
      turn = insert_turn!(ctx, key, assignment_id: "build")
      entry = tool_entry(ctx.owner_session.session_key, turn, "check")

      assert {:ok, _} =
               DB.query(
                 ctx.db,
                 "UPDATE turns SET status='failed_unknown',endedAt=1,toolCoverage=?2 WHERE seq=?1",
                 [turn, coverage]
               )

      assert {:ok, %{"state" => "unknown", "reason" => "unavailable"}} =
               DB.transaction(ctx.db, &Sources.resolve(&1, item, entry, nil, []))
    end
  end

  test "tool activity cannot supply missing exit evidence or answer for an execution", ctx do
    alias Tightbeam.{ToolActivity, ToolCalls, TurnEvents, WorkItemSummary}

    session = ctx.owner_session.session_key
    item = seed_item(ctx)
    turn = insert_turn!(ctx, "example-task", assignment_id: "build")

    tool = %{
      "v" => 1,
      "id" => "tool",
      "mode" => "occurrence",
      "kind" => "adapter.tool",
      "subject" => %{"sessionKey" => session, "turnSeq" => turn, "harnessToolCallId" => "check"},
      "want" => %{"reportedStatus" => "completed"}
    }

    exit = %{tool | "id" => "exit", "want" => Map.put(tool["want"], "exitCode", 0)}

    command = %{
      "v" => 1,
      "id" => "command",
      "mode" => "occurrence",
      "kind" => "command.receipt",
      "subject" => %{"producerAssignment" => "build", "executionId" => "run"},
      "want" => %{"exitCode" => 0}
    }

    personal = put_in(%{command | "id" => "personal"}, ["subject", "executionId"], "personal")
    read = seed_sources(ctx, item, [tool, exit, command, personal])
    update = %{"toolCallId" => "check", "kind" => "execute", "status" => "completed"}

    fields =
      ToolCalls.normalize_notification(update)
      |> Map.put(:activity_input, ToolActivity.input("claude-agent-acp@0.120.1", update))

    assert {:ok, :ended} = ToolCalls.observe(ctx.db, session, turn, "check", fields, %{}, nil)
    {:ok, [[id]]} = DB.query(ctx.db, "SELECT id FROM turn_events WHERE kind='tool.ended'")
    event = TurnEvents.query_by_id(ctx.db, id)

    refresh = fn change ->
      assert {:ok, :ok} =
               DB.transaction(ctx.db, &WorkItemSummary.source_changed_in_txn(&1, change))
    end

    refresh.({:adapter_activity, %{event | activity: nil}})
    {version, results} = read.()
    assert Enum.map(results, & &1["state"]) == ~w(satisfied unknown awaiting awaiting)
    refresh.({:adapter_activity, event})
    refresh.({:runner, "run"})
    assert {^version, ^results} = read.()

    assert :ok =
             DB.execute(ctx.db, """
             INSERT INTO command_executions
               (executionId,idempotencyKey,holderSessionKey,assignmentId,turnIntent,host,cwd,
                commandJson,commandSha256,cause,principal,preparedPath,claimPath,launcherIdentityPath,
                startedPath,stdoutPath,stderrPath,notStartedPath,terminalPath,state,preparedAt,
                finishedAt,exitCode,witnessRequest)
             VALUES ('run','once','#{session}','build','intent','example','/work','[]','digest',
                     'fixture','holder','p','c','l','s','o','e','n','t','finished',1,2,0,'{}'),
                    ('personal','twice','#{session}',NULL,'intent','example','/work','[]','digest',
                     'fixture','holder','p','c','l','s','o','e','n','t','finished',1,3,0,'{}')
             """)

    refresh.({:runner, "personal"})
    assert {^version, ^results} = read.()
    refresh.({:runner, "run"})
    {changed, results} = read.()
    assert changed > version
    assert Enum.map(results, & &1["state"]) == ~w(satisfied unknown satisfied awaiting)
    assert Enum.map(results, & &1["authority"]) == ~w(adapter adapter runner runner)
    assert Enum.at(results, 2)["asOf"] == 2
    refresh.({:runner, "run"})
    assert {^changed, ^results} = read.()
  end

  test "receipt settlement refreshes a linked plan in the same write", ctx do
    alias Tightbeam.CommandExecutions.Witness, as: CommandWitness

    session = ctx.owner_session.session_key
    item = seed_item(ctx)

    command = fn id ->
      %{
        "v" => 1,
        "id" => id,
        "mode" => "occurrence",
        "kind" => "command.receipt",
        "subject" => %{"producerAssignment" => "build", "executionId" => id},
        "want" => %{"exitCode" => 0}
      }
    end

    read = seed_sources(ctx, item, Enum.map(~w(ok lost never), command))

    rows =
      for {id, assignment, state} <- [
            {"ok", "'build'", "started"},
            {"lost", "'build'", "started"},
            {"never", "'build'", "prepared"},
            {"personal", "NULL", "started"}
          ] do
        """
        ('#{id}','#{id}','#{session}',#{assignment},'intent','example','/work','[]','digest',
         'fixture','holder','p','c','l','s','o','e','n','t','#{state}',1,'{}')
        """
      end

    assert :ok =
             DB.execute(ctx.db, """
             INSERT INTO command_executions
               (executionId,idempotencyKey,holderSessionKey,assignmentId,turnIntent,host,cwd,
                commandJson,commandSha256,cause,principal,preparedPath,claimPath,launcherIdentityPath,
                startedPath,stdoutPath,stderrPath,notStartedPath,terminalPath,state,preparedAt,
                witnessRequest)
             VALUES #{Enum.join(rows, ",")}
             """)

    {version, results} = read.()
    assert Enum.map(results, & &1["state"]) == ~w(awaiting awaiting awaiting)

    # The gateway and the boot reconcile pass this callback to receipt writes.
    refresh = &Tightbeam.WorkItemSummary.source_changed_in_txn/2
    exit = %{"frame" => "exit", "exitCode" => 0, "signal" => nil, "streams" => nil}
    :ok = CommandWitness.apply_frame(ctx.db, "personal", exit, refresh)
    assert {^version, ^results} = read.()

    :ok = CommandWitness.apply_frame(ctx.db, "ok", exit, refresh)
    {settled, results} = read.()
    assert settled > version
    assert Enum.map(results, & &1["state"]) == ~w(satisfied awaiting awaiting)

    :ok = CommandWitness.channel_closed(ctx.db, "lost", "launch channel closed", refresh)
    :ok = CommandWitness.never_launched(ctx.db, "never", "launch channel could not open", refresh)
    {closed, results} = read.()
    assert closed > settled
    assert Enum.map(results, & &1["state"]) == ~w(satisfied unknown unknown)
    assert Enum.map(results, & &1["reason"]) == [nil, "incomplete", "incomplete"]

    :ok = CommandWitness.channel_closed(ctx.db, "ok", "launch channel closed", refresh)
    assert {^closed, ^results} = read.()
  end

  test "an artifact requires measured bytes, loses its seal on change and keeps both readings",
       ctx do
    item = insert_work_item!(ctx.db, "widget", "owner", 100)
    author = ctx.owner_session.session_key
    observe_review_edges(ctx, author)

    producer =
      insert_assignment!(ctx.db, "build",
        holder: author,
        opener_user: "owner",
        work_item_id: item,
        opened_at: 101
      )

    root = ctx.opts[:base_dir]

    store =
      start_supervised!(
        {Tightbeam.ArtifactBlobStore,
         root: root,
         floor_bytes: 0,
         floor_percent: 0,
         disk_space: fn _ -> {:ok, 100_000, 90_000} end}
      )

    handlers =
      Tightbeam.Gateway.handlers(%{
        db: ctx.db,
        artifact_blob_root: root,
        artifact_blob_store: store
      })

    bytes = <<0, 1, 255>>
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    path = Path.join([root, "blobs", binary_part(digest, 0, 2), digest])
    call = %{principal: {:session, author}, session_key: author, origin: "agent:#{author}"}

    record = fn ->
      handlers["artifact-record"].(
        Map.put(call, :params, %{
          kind: "data",
          title: "Widget",
          work_item_id: item,
          produced_by_assignment_id: producer,
          origin_path: "https://example.test/widget",
          content_base64: Base.encode64(bytes)
        })
      )
    end

    first = record.()
    second = record.()
    assert first.custody == "pinned" and first.content_sha256 == digest

    fetch = fn artifact ->
      request =
        Map.merge(call, %{
          verb: "artifact-content-fetch",
          rest_principal: %{kind: "session", id: author, is_admin: false},
          params: %{artifact_id: artifact.artifact_id}
        })

      Tightbeam.Dispatch.dispatch(ctx.db, handlers, request)
    end

    entry = %{
      "id" => "file",
      "v" => 1,
      "kind" => "artifact.digest",
      "mode" => "current",
      "subject" => %{"producerAssignment" => producer, "artifactId" => first.artifact_id},
      "want" => %{"sha256" => digest}
    }

    sibling =
      entry
      |> Map.put("id", "second")
      |> put_in(["subject", "artifactId"], second.artifact_id)

    edit = fn entries ->
      step = %{
        "id" => "deliver",
        "title" => "Delivered",
        "status" => "done",
        "expects" => entries
      }

      params = %{work_item_id: item, plan: %{"steps" => [step]}}
      WorkItems.__handle__(ctx.db, "work-item-update", Map.put(call, :params, params))
    end

    other =
      insert_assignment!(ctx.db, "other-build",
        holder: author,
        opener_user: "owner",
        work_item_id: item,
        opened_at: 102
      )

    wrong = put_in(entry, ["subject", "producerAssignment"], other)
    assert %{code: "invalid_plan"} = edit.([wrong])
    assert %{code: "invalid_plan"} = edit.([entry, entry])
    assert %{code: "invalid_plan"} = edit.([put_in(entry, ["want", "sha256"], "abc")])
    assert %{code: "invalid_plan"} = edit.([put_in(entry, ["subject", "artifactId"], "missing")])
    assert %{plan: _} = edit.([entry, sibling])

    url = "/api/work-items/#{item}"
    read = fn -> JSON.decode!(get(ctx, url).resp_body)["item"] end
    witness = fn -> hd(read.()["plan"]["steps"])["witness"] end
    page = fn -> JSON.decode!(get(ctx, url <> "/witnesses?expectationId=file").resp_body) end
    report = witness.()
    assert report["state"] == "awaiting"
    assert [%{"observation" => nil}] = page.()["items"]

    # A verification preflight sees the pin before admission checks the
    # binding. A refused cross-owner verdict must neither seal nor unseal it.
    outsider = ctx.other_session.session_key

    unrelated =
      insert_assignment!(ctx.db, "unrelated",
        holder: outsider,
        opener_user: "other",
        work_item_id: insert_work_item!(ctx.db, "unrelated-work", "other", 103),
        opened_at: 104
      )

    refused_verification = fn ->
      before = read.()
      history = page.()["items"]

      assert %{code: "invalid_revision_binding"} =
               handlers["attest"].(%{
                 verb: "attest",
                 principal: {:session, outsider},
                 origin: "agent:#{outsider}",
                 session_key: outsider,
                 params: %{
                   assignment_id: unrelated,
                   kind: "verdict",
                   verdict_kind: "verified",
                   artifact_id: first.artifact_id,
                   content_sha256: digest
                 }
               })

      assert read.()["rowVersion"] == before["rowVersion"]
      assert witness.() == hd(before["plan"]["steps"])["witness"]
      assert page.()["items"] == history
    end

    refused_verification.()

    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "owner", is_admin: false})
    assert {:ok, %{verification_status: "match", content_base64: encoded}} = fetch.(first)
    assert Base.decode64!(encoded) == bytes

    audit = "SELECT kind, payload FROM events WHERE verb='artifact-content-fetch'"
    assert {:ok, [["verb", "null"]]} = DB.query(ctx.db, audit)

    assert_receive {:firehose_notice, %{"class" => "work_item.updated", "payload" => payload}}
    assert payload["rowVersion"] == read.()["rowVersion"]
    refute JSON.encode!(payload) =~ first.artifact_id
    refute JSON.encode!(payload) =~ digest
    assert witness.()["state"] == "awaiting"
    assert {:ok, %{verification_status: "match"}} = fetch.(second)
    assert witness.()["state"] == "satisfied"
    assert {:ok, %{verification_status: "match"}} = fetch.(first)
    approved = witness.()
    assert %{plan: _} = edit.([entry, sibling])
    assert witness.() == approved
    [result, _] = approved["results"]
    assert result["authority"] == "artifact"
    assert result["bindingVersion"] == 1

    # Custody updates keep the same proved pin and its original reading.
    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Tightbeam.Artifacts.archive_cleaned_in_txn(txn, first.artifact_id, path)
             end)

    assert Tightbeam.Artifacts.release(ctx.db, first.artifact_id).state == "released"
    assert witness.() == approved

    File.write!(path, "different")
    refused_verification.()
    assert {:error, %{code: "artifact_sha_mismatch"} = mismatch} = fetch.(first)
    assert witness.()["state"] == "stale"
    [changed, original | _] = page.()["items"]
    assert changed["current"] and changed["bindingVersion"] == 2
    assert changed["observation"]["sha256"] == mismatch.observed_sha256
    refute original["current"]
    assert original["observation"]["sha256"] == digest
    assert original["observation"]["at"] == result["asOf"]
    assert original["declaration"] == Map.put(entry, "access", "visible")
    reference = %{"artifactId" => first.artifact_id, "sha256" => digest}
    assert original["artifacts"]["items"] == [reference]

    File.rm!(path)
    assert {:error, %{code: "artifact_pin_unavailable"}} = fetch.(first)
    assert witness.()["state"] == "unknown"
    File.write!(path, bytes)
    assert {:ok, %{verification_status: "match"}} = fetch.(first)
    assert {:ok, %{verification_status: "match"}} = fetch.(second)
    assert witness.()["state"] == "satisfied"

    assert %{tombstone: _} =
             handlers["artifact-content-tombstone"].(
               Map.put(call, :params, %{sha256: digest, reason: "retired"})
             )

    lost = read.()
    [step] = lost["plan"]["steps"]
    assert step["status"] == "done"
    assert step["witness"]["reportedAt"] == report["reportedAt"]
    assert step["witness"]["state"] == "unknown"
    assert Enum.all?(step["witness"]["results"], &(&1["reason"] == "withdrawn"))
    history = JSON.decode!(get(ctx, url <> "/witnesses").resp_body)
    current = Enum.filter(history["items"], & &1["current"])
    assert length(current) == 2
    assert Enum.all?(current, &(&1["atVersion"] == lost["rowVersion"]))
    assert {:error, %{code: "artifact_tombstoned"}} = fetch.(first)
    assert read.()["rowVersion"] == lost["rowVersion"]

    assert {:ok, [["remedy:review-gained", 2], ["remedy:review-lost", 2]]} =
             DB.query(ctx.db, """
             SELECT origin,count(*) FROM wakes
             WHERE origin IN ('remedy:review-gained','remedy:review-lost')
             GROUP BY origin ORDER BY origin
             """)
  end

  defp pull_handlers(ctx) do
    base = ctx.opts[:base_dir]
    bundles = Path.join(base, "bundles")
    dir = Path.join(bundles, "example")
    File.mkdir_p!(Path.join(dir, "sentinels"))
    File.write!(Path.join(dir, "sentinels/watcher"), "#!/bin/sh\nexit 0\n")
    File.chmod!(Path.join(dir, "sentinels/watcher"), 0o755)

    File.write!(Path.join(dir, "manifest.toml"), """
    purpose = "Observe a synthetic pull request."
    root_archetype = "default"

    [[sentinels]]
    name = "watcher"
    command = "sentinels/watcher"
    requires = []

    [[sentinels.events]]
    name = "head"
    description = "Current pull request head."
    witness = "github.pull.head/v1"
    details = [
      { name = "scope", description = "Canonical selection." },
      { name = "witness", description = "Typed observation JSON." },
    ]
    """)

    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, bundles)
    {:ok, candidate} = Identity.learn!(base, "example", "test")
    {:ok, _} = Identity.publish_live!(base, candidate)
    Tightbeam.Gateway.handlers(%{db: ctx.db, base_dir: base, wake_scheduler: :review_scheduler})
  end

  defp observe_review_edges(ctx, target) do
    root = Path.join(ctx.opts[:base_dir], "review-rules")
    dir = Path.join(root, "identity/rules")
    File.mkdir_p!(dir)

    for edge <- ~w(gained lost) do
      File.write!(Path.join(dir, "review-#{edge}.toml"), """
      [[rule]]
      name = "review-#{edge}"
      archetypes = ["*"]
      verb = "work-item-update"
      edges = ["row-commit"]
      effect = "notice"
      text = "Record a review change"
      deny_when = [
        { fact = "work_item.witness_edge", op = "eq", value = "#{edge}" },
        { fact = "caller.origin_class", op = "eq", value = "process" }
      ]

      [rule.notice]
      target_session = "#{target}"
      prompt = "Review #{edge}"
      """)
    end

    Tightbeam.Rules.load!(root, Map.keys(Tightbeam.Gateway.handlers(%{db: ctx.db})))
    :ok = Tightbeam.Wakes.activate_wait_recognition(ctx.db)
  end

  test "returns canonical R7 rows, transitive assignment membership, direct children and T-C6 bytes",
       ctx do
    parent = insert_work_item!(ctx.db, "wi_trace_parent", "owner", 10_000)
    other_parent = insert_work_item!(ctx.db, "wi_trace_other_parent", "owner", 15_000)
    root = insert_work_item!(ctx.db, "wi_trace_root", "owner", 20_000, context_known: true)
    child = insert_work_item!(ctx.db, "wi_trace_child_job", "owner", 30_000, context_known: true)

    review_child =
      insert_work_item!(ctx.db, "wi_trace_child_review", "owner", 40_000, context_known: true)

    other_child =
      insert_work_item!(ctx.db, "wi_trace_child_other", "owner", 45_000, context_known: true)

    root_turn = insert_turn!(ctx, "trace-root-turn", job_ref: parent)
    child_turn = insert_turn!(ctx, "trace-child-job-turn", job_ref: root)
    other_turn = insert_turn!(ctx, "trace-child-other-turn", job_ref: other_parent)
    set_creation_turn!(ctx.db, root, root_turn)
    set_creation_turn!(ctx.db, child, child_turn)
    set_creation_turn!(ctx.db, other_child, other_turn)

    base_assignment =
      insert_assignment!(ctx.db, "asg_trace_base",
        holder: ctx.owner_session.session_key,
        opener_user: "owner",
        work_item_id: root,
        opened_at: 100
      )

    review_assignment =
      insert_assignment!(ctx.db, "asg_trace_review",
        holder: ctx.owner_session.session_key,
        opener_user: "owner",
        reviews_assignment_id: base_assignment,
        opened_at: 200
      )

    second_review =
      insert_assignment!(ctx.db, "asg_trace_second_review",
        holder: ctx.owner_session.session_key,
        opener_user: "owner",
        reviews_assignment_id: review_assignment,
        opened_at: 300
      )

    review_turn = insert_turn!(ctx, "trace-child-review-turn", assignment_id: second_review)
    set_creation_turn!(ctx.db, review_child, review_turn)

    response = get(ctx, "/api/work-items/#{root}/trace")
    trace = decode_trace!(response)
    assert_trace_parent_matches_execution_map!(ctx, root, trace)

    assert get_resp_header(response, "cache-control") == ["no-store"]
    assert trace["workItem"]["id"] == root

    assert Enum.map(trace["assignments"], & &1["id"]) == [
             base_assignment,
             review_assignment,
             second_review
           ]

    assert trace["causalChildren"] == [child, review_child]

    assert trace["attribution"] == %{
             "provenanceStatus" => "linked",
             "reasonKind" => "concurrent_turn",
             "primaryWorkKind" => "work_item",
             "primaryWorkId" => parent
           }

    assert trace["dependencyVersion"] ==
             expected_dependency_version([
               ["work items", root, item_version(ctx.db, root)],
               ["work items", child, item_version(ctx.db, child)],
               ["work items", review_child, item_version(ctx.db, review_child)],
               ["work items", parent, item_version(ctx.db, parent)],
               ["assignments", base_assignment, assignment_version(ctx.db, base_assignment)],
               ["assignments", review_assignment, assignment_version(ctx.db, review_assignment)],
               ["assignments", second_review, assignment_version(ctx.db, second_review)],
               ["turns", root_turn, turn_version(ctx.db, root_turn)],
               ["turns", child_turn, turn_version(ctx.db, child_turn)],
               ["turns", review_turn, turn_version(ctx.db, review_turn)]
             ])

    root_row = StateResources.query_work_item(ctx.db, root, rest_call())
    encoded_root = StateResources.encode_item("work items", StateResources.work_item(root_row))
    assert response.resp_body =~ "\"workItem\":#{encoded_root}"

    for assignment_id <- [base_assignment, review_assignment, second_review] do
      assignment_row =
        StateResources.query_assignment(ctx.db, assignment_id, rest_call())
        |> StateResources.assignment()

      encoded_assignment = StateResources.encode_item("assignments", assignment_row)
      assert response.resp_body =~ encoded_assignment
    end

    hidden_child =
      insert_work_item!(ctx.db, "wi_trace_hidden_child", "other", 50_000, context_known: true)

    hidden_turn =
      insert_turn_for_session!(
        ctx,
        ctx.other_session.session_key,
        "trace-hidden-child-turn",
        root
      )

    set_creation_turn!(ctx.db, hidden_child, hidden_turn)
    assert get(ctx, "/api/work-items/#{root}/trace").resp_body == response.resp_body

    assert ordered_keys?(response.resp_body, [
             "workItem",
             "assignments",
             "causalChildren",
             "attribution",
             "dependencyVersion"
           ])

    unrelated_assignment =
      insert_assignment!(ctx.db, "asg_trace_unrelated_invariant",
        holder: ctx.owner_session.session_key,
        opener_user: "owner",
        work_item_id: other_parent,
        opened_at: 60_000
      )

    insert_attest!(
      ctx.db,
      "att_trace_invariant",
      unrelated_assignment,
      ctx.owner_session.session_key,
      60_000
    )

    insert_pending_wake!(
      ctx.db,
      "wake_trace_invariant",
      ctx.owner_session.session_key,
      second_review,
      60_000
    )

    invariant_response = get(ctx, "/api/work-items/#{root}/trace")
    assert invariant_response.resp_body == response.resp_body
    assert decode_trace!(invariant_response)["dependencyVersion"] == trace["dependencyVersion"]

    assert {:ok, _rows} =
             DB.query(
               ctx.db,
               "UPDATE work_items SET ownerUserId='other' WHERE id=?1",
               [parent]
             )

    hidden_parent_response = get(ctx, "/api/work-items/#{root}/trace")
    hidden_parent_trace = decode_trace!(hidden_parent_response)
    assert hidden_parent_trace["attribution"]["provenanceStatus"] == "from_turn"
    assert hidden_parent_trace["attribution"]["primaryWorkId"] == nil
    assert_trace_parent_matches_execution_map!(ctx, root, hidden_parent_trace)
    refute hidden_parent_response.resp_body =~ parent

    assert hidden_parent_trace["dependencyVersion"] ==
             expected_dependency_version([
               ["work items", root, item_version(ctx.db, root)],
               ["work items", child, item_version(ctx.db, child)],
               ["work items", review_child, item_version(ctx.db, review_child)],
               ["assignments", base_assignment, assignment_version(ctx.db, base_assignment)],
               ["assignments", review_assignment, assignment_version(ctx.db, review_assignment)],
               ["assignments", second_review, assignment_version(ctx.db, second_review)],
               ["turns", child_turn, turn_version(ctx.db, child_turn)],
               ["turns", review_turn, turn_version(ctx.db, review_turn)]
             ])
  end

  test "case 12 grants work-item trace to an admin user and its session",
       ctx do
    admin_device = approved_device(ctx.db, "work-item-trace-case12-admin", "Admin", "admin")
    admin_session = ensure_main_session(ctx.db, "admin")
    item = insert_work_item!(ctx.db, "wi_trace_case12_admin", "owner", 45_001)

    admin_response = get(ctx, "/api/work-items/#{item}/trace", admin_device.token)
    admin_trace = decode_trace!(admin_response)

    assert get_resp_header(admin_response, "cache-control") == ["no-store"]
    assert admin_trace["workItem"]["id"] == item

    admin_session_response = get(ctx, "/api/work-items/#{item}/trace", admin_session.cli_token)

    assert admin_session_response.status == 200
    assert decode_trace!(admin_session_response)["workItem"] == admin_trace["workItem"]
  end

  test "session work-item traces include rows from other sessions", ctx do
    root =
      insert_work_item!(ctx.db, "wi_trace_twin_root", "owner", 40_000,
        context_known: true,
        created_by_session: ctx.owner_session.session_key,
        created_in_turn_seq: 777
      )

    child =
      insert_work_item!(ctx.db, "wi_trace_twin_child", "owner", 40_100,
        context_known: true,
        created_by_session: ctx.owner_session.session_key,
        created_in_turn_seq: 778
      )

    assert {:ok, _rows} = DB.query(ctx.db, "PRAGMA foreign_keys=OFF")

    insert_assignment!(ctx.db, "asg_trace_twin_review",
      holder: ctx.owner_session.session_key,
      opener_session: ctx.owner_session.session_key,
      reviews_assignment_id: "asg_trace_twin_hidden_base",
      opened_at: 300
    )

    assert {:ok, _rows} = DB.query(ctx.db, "PRAGMA foreign_keys=ON")

    before = get(ctx, "/api/work-items/#{root}/trace", ctx.owner_session.cli_token)
    before_trace = decode_trace!(before)
    assert before_trace["assignments"] == []
    assert before_trace["causalChildren"] == []
    assert before_trace["attribution"]["provenanceStatus"] == "from_turn"
    child_before = get(ctx, "/api/work-items/#{child}/trace", ctx.owner_session.cli_token)
    child_before_trace = decode_trace!(child_before)
    assert child_before_trace["attribution"]["provenanceStatus"] == "from_turn"

    assert_trace_parent_matches_execution_map!(
      ctx,
      root,
      before_trace,
      ctx.owner_session.cli_token
    )

    assert_trace_parent_matches_execution_map!(
      ctx,
      child,
      child_before_trace,
      ctx.owner_session.cli_token
    )

    hidden_parent = insert_work_item!(ctx.db, "wi_trace_twin_hidden_parent", "other", 41_000)

    insert_assignment!(ctx.db, "asg_trace_twin_hidden_base",
      holder: ctx.other_session.session_key,
      opener_session: ctx.other_session.session_key,
      work_item_id: root,
      opened_at: 301
    )

    insert_hidden_turn!(ctx.db, 777, ctx.other_session.session_key, hidden_parent)
    insert_hidden_turn!(ctx.db, 778, ctx.other_session.session_key, root)

    after_response = get(ctx, "/api/work-items/#{root}/trace", ctx.owner_session.cli_token)
    after_trace = decode_trace!(after_response)
    refute after_response.resp_body == before.resp_body
    assert after_response.resp_body =~ "asg_trace_twin_hidden_base"
    assert after_response.resp_body =~ "asg_trace_twin_review"
    assert after_response.resp_body =~ "wi_trace_twin_hidden_parent"

    child_after = get(ctx, "/api/work-items/#{child}/trace", ctx.owner_session.cli_token)
    refute child_after.resp_body == child_before.resp_body

    assert_trace_parent_matches_execution_map!(
      ctx,
      child,
      decode_trace!(child_after),
      ctx.owner_session.cli_token
    )

    refute after_trace["dependencyVersion"] == before_trace["dependencyVersion"]
  end

  test "cycle-closing edges are demoted and every visible cycle member contributes to T-C6",
       ctx do
    root = insert_work_item!(ctx.db, "wi_trace_cycle_root", "owner", 10_000, context_known: true)

    middle =
      insert_work_item!(ctx.db, "wi_trace_cycle_middle", "owner", 20_000, context_known: true)

    tail = insert_work_item!(ctx.db, "wi_trace_cycle_tail", "owner", 30_000, context_known: true)

    root_turn = insert_turn!(ctx, "trace-cycle-root", job_ref: middle)
    middle_turn = insert_turn!(ctx, "trace-cycle-middle", job_ref: tail)
    tail_turn = insert_turn!(ctx, "trace-cycle-tail", job_ref: root)
    set_creation_turn!(ctx.db, root, root_turn)
    set_creation_turn!(ctx.db, middle, middle_turn)
    set_creation_turn!(ctx.db, tail, tail_turn)

    before = get(ctx, "/api/work-items/#{root}/trace") |> decode_trace!()
    assert before["causalChildren"] == []
    assert before["attribution"]["provenanceStatus"] == "linked"
    assert before["attribution"]["primaryWorkId"] == middle
    assert_trace_parent_matches_execution_map!(ctx, root, before)

    assert before["dependencyVersion"] ==
             expected_dependency_version([
               ["work items", root, item_version(ctx.db, root)],
               ["work items", middle, item_version(ctx.db, middle)],
               ["work items", tail, item_version(ctx.db, tail)],
               ["turns", root_turn, turn_version(ctx.db, root_turn)],
               ["turns", middle_turn, turn_version(ctx.db, middle_turn)],
               ["turns", tail_turn, turn_version(ctx.db, tail_turn)]
             ])

    tail_trace = get(ctx, "/api/work-items/#{tail}/trace") |> decode_trace!()
    assert tail_trace["attribution"]["provenanceStatus"] == "from_turn"
    assert tail_trace["dependencyVersion"] == before["dependencyVersion"]
    assert_trace_parent_matches_execution_map!(ctx, tail, tail_trace)

    for cycle_member <- [middle, tail] do
      assert {:ok, _rows} =
               DB.query(
                 ctx.db,
                 "INSERT INTO work_item_versions (workItemId, rowVersion) VALUES (?1, 99999)",
                 [cycle_member]
               )

      changed_trace = get(ctx, "/api/work-items/#{root}/trace") |> decode_trace!()
      refute changed_trace["dependencyVersion"] == before["dependencyVersion"]

      assert {:ok, _rows} =
               DB.query(
                 ctx.db,
                 "DELETE FROM work_item_versions WHERE workItemId=?1",
                 [cycle_member]
               )
    end
  end

  test "unrecorded and no-turn-observed creation contexts stay distinct", ctx do
    unrecorded = insert_work_item!(ctx.db, "wi_trace_unrecorded", "owner", 50_000)

    no_turn =
      insert_work_item!(ctx.db, "wi_trace_no_turn", "owner", 51_000, context_known: true)

    from_turn =
      insert_work_item!(ctx.db, "wi_trace_no_parent_turn", "owner", 52_000,
        context_known: true,
        created_in_turn_seq: 999_999
      )

    unrecorded_trace = get(ctx, "/api/work-items/#{unrecorded}/trace") |> decode_trace!()
    no_turn_trace = get(ctx, "/api/work-items/#{no_turn}/trace") |> decode_trace!()
    from_turn_response = get(ctx, "/api/work-items/#{from_turn}/trace")
    from_turn_trace = decode_trace!(from_turn_response)

    assert unrecorded_trace["attribution"] == %{
             "provenanceStatus" => "unrecorded",
             "reasonKind" => nil,
             "primaryWorkKind" => nil,
             "primaryWorkId" => nil
           }

    assert no_turn_trace["attribution"] == %{
             "provenanceStatus" => "no_turn_observed",
             "reasonKind" => nil,
             "primaryWorkKind" => nil,
             "primaryWorkId" => nil
           }

    assert from_turn_trace["attribution"] == %{
             "provenanceStatus" => "from_turn",
             "reasonKind" => "concurrent_turn",
             "primaryWorkKind" => nil,
             "primaryWorkId" => nil
           }

    assert_trace_parent_matches_execution_map!(ctx, unrecorded, unrecorded_trace)
    assert_trace_parent_matches_execution_map!(ctx, no_turn, no_turn_trace)
    assert_trace_parent_matches_execution_map!(ctx, from_turn, from_turn_trace)

    assert from_turn_trace["dependencyVersion"] ==
             expected_dependency_version([
               ["work items", from_turn, item_version(ctx.db, from_turn)]
             ])

    assert {:ok, _rows} = DB.query(ctx.db, "PRAGMA foreign_keys=OFF")

    excluded_chain =
      insert_assignment!(ctx.db, "asg_trace_excluded_turn_chain",
        holder: ctx.owner_session.session_key,
        opener_user: "owner",
        reviews_assignment_id: "asg_trace_excluded_turn_missing",
        opened_at: 530
      )

    assert {:ok, _rows} =
             DB.query(
               ctx.db,
               """
               INSERT INTO turns (seq, sessionKey, messageId, origin, prompt, status, createdAt,
                                  assignmentId)
               VALUES (999999, ?1, 'trace-excluded-turn', ?2, 'No visible item link', 'queued',
                       53_000, ?3)
               """,
               [
                 ctx.owner_session.session_key,
                 "session:#{ctx.owner_session.session_key}",
                 excluded_chain
               ]
             )

    assert {:ok, _rows} = DB.query(ctx.db, "PRAGMA foreign_keys=ON")

    excluded_turn_response = get(ctx, "/api/work-items/#{from_turn}/trace")
    assert excluded_turn_response.resp_body == from_turn_response.resp_body

    assert {:ok, _rows} = DB.query(ctx.db, "DELETE FROM turns WHERE seq=999999")

    assert {:ok, _rows} =
             DB.query(ctx.db, "DELETE FROM assignments WHERE id=?1", [excluded_chain])

    absent_turn_response = get(ctx, "/api/work-items/#{from_turn}/trace")
    assert absent_turn_response.resp_body == from_turn_response.resp_body
  end

  test "a hidden middle assignment hop and an absent hop produce identical traces", ctx do
    root = insert_work_item!(ctx.db, "wi_trace_hidden_middle_root", "owner", 53_000)
    child = insert_work_item!(ctx.db, "wi_trace_hidden_middle_child", "owner", 54_000)

    base =
      insert_assignment!(ctx.db, "asg_trace_hidden_middle_base",
        holder: ctx.owner_session.session_key,
        opener_user: "owner",
        work_item_id: root,
        opened_at: 400
      )

    assert {:ok, _rows} = DB.query(ctx.db, "PRAGMA foreign_keys=OFF")

    second_hop =
      insert_assignment!(ctx.db, "asg_trace_hidden_middle_second",
        holder: ctx.owner_session.session_key,
        opener_user: "owner",
        reviews_assignment_id: "asg_trace_hidden_middle_hidden",
        opened_at: 500
      )

    assert {:ok, _rows} = DB.query(ctx.db, "PRAGMA foreign_keys=ON")

    child_turn = insert_turn!(ctx, "trace-hidden-middle-child", assignment_id: second_hop)
    set_creation_turn!(ctx.db, child, child_turn)

    before = get(ctx, "/api/work-items/#{root}/trace")
    before_trace = decode_trace!(before)
    assert Enum.map(before_trace["assignments"], & &1["id"]) == [base]
    assert before_trace["causalChildren"] == []

    child_before = get(ctx, "/api/work-items/#{child}/trace")
    child_before_trace = decode_trace!(child_before)
    assert child_before_trace["attribution"]["provenanceStatus"] == "from_turn"
    assert_trace_parent_matches_execution_map!(ctx, child, child_before_trace)

    insert_assignment!(ctx.db, "asg_trace_hidden_middle_hidden",
      holder: ctx.other_session.session_key,
      opener_user: "other",
      reviews_assignment_id: base,
      opened_at: 450
    )

    after_response = get(ctx, "/api/work-items/#{root}/trace")
    child_after = get(ctx, "/api/work-items/#{child}/trace")
    assert after_response.resp_body == before.resp_body
    assert child_after.resp_body == child_before.resp_body
    assert_trace_parent_matches_execution_map!(ctx, child, decode_trace!(child_after))
    refute after_response.resp_body =~ "asg_trace_hidden_middle_hidden"
    refute after_response.resp_body =~ "asg_trace_hidden_middle_second"
  end

  test "rejects paging and gives hidden and unknown roots the same not-found response", ctx do
    hidden = insert_work_item!(ctx.db, "wi_trace_hidden", "other", 60_000)

    paged = get(ctx, "/api/work-items/#{hidden}/trace?limit=1")
    assert_error(paged, 400, "invalid_filter")

    hidden_response = get(ctx, "/api/work-items/#{hidden}/trace")
    missing_response = get(ctx, "/api/work-items/wi_trace_missing/trace")
    assert_error(hidden_response, 404, "not_found")
    assert hidden_response.resp_body == missing_response.resp_body

    assert_error(get(ctx, "/api/work-items/#{hidden}/trace", "invalid-token"), 401, "auth_failed")
  end

  defp approved_device(db, device_id, name, user_id) do
    {:pending, _device} =
      Devices.pair(db, %{device_id: device_id, claimed_name: name, platform: nil, model: nil})

    Devices.approve(db, device_id, user_id)
  end

  defp assert_trace_parent_matches_execution_map!(ctx, work_item_id, trace, bearer \\ nil) do
    principal =
      if bearer == ctx.owner_session.cli_token do
        %{kind: "session", id: ctx.owner_session.session_key, is_admin: false}
      else
        %{kind: "user", id: "owner", is_admin: false}
      end

    # Compare with the node from the same query the REST route encodes; the
    # parent is independent of unrelated telemetry projection fields.
    execution_map =
      ExecutionMap.list_execution_map(ctx.db, %{
        filters: %{},
        principal: principal,
        boundary: :latest,
        limit: 500,
        work_item_id: nil,
        assignment_ids: []
      })

    node = Enum.find(execution_map.items, &(&1.id == work_item_id))
    refute is_nil(node)
    assert trace["attribution"]["provenanceStatus"] == node.parent.status
    assert trace["attribution"]["primaryWorkId"] == node.parent.item
  end

  defp insert_attest!(db, id, assignment_id, by_session, ts) do
    assert {:ok, _rows} =
             DB.query(
               db,
               "INSERT INTO attests (id, assignmentId, kind, bySession, ts) VALUES (?1, ?2, 'progress', ?3, ?4)",
               [id, assignment_id, by_session, ts]
             )
  end

  defp insert_pending_wake!(db, id, session_key, assignment_id, created_at) do
    assert {:ok, _rows} =
             DB.query(
               db,
               """
               INSERT INTO wakes
                 (wakeId, sessionKey, origin, prompt, consumer, dueAt, state, createdAt,
                  creatorSessionKey, assignmentId, class, classElection)
               VALUES (?1, ?2, ?3, 'pending trace invariance fixture', 'prompt', ?4,
                       'pending', ?5, ?2, ?6, 'fyi', 'sender')
               """,
               [
                 id,
                 session_key,
                 "session:#{session_key}",
                 created_at + 1_000,
                 created_at,
                 assignment_id
               ]
             )
  end

  defp insert_work_item!(db, id, owner, created_at, opts \\ []) do
    created_by_session = Keyword.get(opts, :created_by_session)
    created_by_user = if is_nil(created_by_session), do: owner, else: nil
    created_context_known = Keyword.get(opts, :context_known, false)
    created_in_turn_seq = Keyword.get(opts, :created_in_turn_seq)

    assert {:ok, _rows} =
             DB.query(
               db,
               """
               INSERT INTO work_items
                 (id, title, isBug, ownerUserId, state, createdByUser, createdBySession,
                  createdInTurnSeq, createdContextKnown, createdAt)
               VALUES (?1, ?2, 0, ?3, 'open', ?4, ?5, ?6, ?7, ?8)
               """,
               [
                 id,
                 "Trace #{id}",
                 owner,
                 created_by_user,
                 created_by_session,
                 created_in_turn_seq,
                 if(created_context_known, do: 1, else: 0),
                 created_at
               ]
             )

    id
  end

  defp insert_assignment!(db, id, opts) do
    opener_user = Keyword.get(opts, :opener_user)
    opener_session = Keyword.get(opts, :opener_session)

    assert {:ok, _rows} =
             DB.query(
               db,
               """
               INSERT INTO assignments
                 (id, subject, holderKey, openedByUser, openedBySession, openedAt, state,
                  workItemId, reviewsAssignmentId)
               VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'open', ?7, ?8)
               """,
               [
                 id,
                 "Assignment #{id}",
                 Keyword.fetch!(opts, :holder),
                 opener_user,
                 opener_session,
                 Keyword.fetch!(opts, :opened_at),
                 Keyword.get(opts, :work_item_id),
                 Keyword.get(opts, :reviews_assignment_id)
               ]
             )

    id
  end

  defp insert_turn!(ctx, message_id, opts) do
    insert_turn_for_session!(
      ctx,
      ctx.owner_session.session_key,
      message_id,
      Keyword.get(opts, :job_ref),
      Keyword.get(opts, :assignment_id)
    )
  end

  defp insert_turn_for_session!(ctx, session_key, message_id, job_ref, assignment_id \\ nil) do
    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: session_key,
        message_id: message_id,
        origin: "session:#{session_key}",
        prompt: "Work item trace fixture",
        assignment_id: assignment_id,
        job_ref: job_ref
      })

    seq
  end

  defp insert_hidden_turn!(db, seq, session_key, job_ref) do
    assert {:ok, _rows} =
             DB.query(
               db,
               """
               INSERT INTO turns (seq, sessionKey, messageId, origin, prompt, status, createdAt, jobRef)
               VALUES (?1, ?2, ?3, ?4, ?5, 'queued', ?6, ?7)
               """,
               [
                 seq,
                 session_key,
                 "hidden-turn-#{seq}",
                 "session:#{session_key}",
                 "Hidden",
                 70_000,
                 job_ref
               ]
             )
  end

  defp set_creation_turn!(db, id, seq) do
    assert {:ok, _rows} =
             DB.query(
               db,
               "UPDATE work_items SET createdInTurnSeq=?2, createdContextKnown=1 WHERE id=?1",
               [id, seq]
             )
  end

  defp item_version(db, id) do
    db
    |> StateResources.query_work_item(id, rest_call())
    |> Map.fetch!(:row_version)
  end

  defp assignment_version(db, id) do
    db
    |> StateResources.query_assignment(id, rest_call())
    |> StateResources.assignment()
    |> Map.fetch!("rowVersion")
  end

  defp turn_version(db, seq) do
    db
    |> StateResources.query_turn_by_seq(seq)
    |> StateResources.turn()
    |> Map.fetch!("rowVersion")
  end

  defp rest_call, do: %{rest_principal: %{kind: "user", id: "owner", is_admin: false}}

  defp expected_dependency_version(entries) do
    entries
    |> Enum.sort_by(fn [resource, key, _version] -> {resource, JSON.encode!(key)} end)
    |> JSON.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp get(ctx, path, bearer \\ nil) do
    conn(:get, path)
    |> put_req_header("authorization", "Bearer #{bearer || ctx.token}")
    |> Router.call(Router.init(ctx.opts))
  end

  defp decode_trace!(response) do
    assert response.status == 200
    assert get_resp_header(response, "content-type") == ["application/json; charset=utf-8"]
    decoded = JSON.decode!(response.resp_body)
    assert decoded["schemaVersion"] == 1
    assert decoded["resource"] == "work-item trace"
    decoded["item"]
  end

  defp assert_error(response, status, code) do
    assert response.status == status
    assert get_resp_header(response, "cache-control") == ["no-store"]
    decoded = JSON.decode!(response.resp_body)
    assert decoded["resource"] == "work-item trace"
    assert decoded["error"]["code"] == code
  end

  defp ordered_keys?(body, keys) do
    positions = Enum.map(keys, &:binary.match(body, "\"#{&1}\":"))

    Enum.all?(positions, &match?({position, _length} when is_integer(position), &1)) and
      Enum.map(positions, &elem(&1, 0)) == Enum.sort(Enum.map(positions, &elem(&1, 0)))
  end
end
