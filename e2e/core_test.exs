defmodule Tightbeam.E2E.CoreTest do
  # Core: the short set every `major` and `full` run includes. Each test boots
  # the package under test in its own sandbox and drives it through the wire a
  # client uses, with the real harness CLI and ACP adapter answered by the
  # scripted model server.
  use Tightbeam.E2E.Case, area: "core"

  alias Tightbeam.ClientE2E.{Journeys, LegGateway, SimClient}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{ModelSource, Sandbox}

  # Command execution storage as each release lays it out: whether a run must
  # name an assignment, the witness columns, and each index's key columns with
  # their sort direction.
  @execution_indexes %{
    "command_executions_assignment" => [["assignmentId", 0], ["preparedAt", 1]],
    "command_executions_holder" => [["holderSessionKey", 0], ["preparedAt", 1]]
  }
  @v1_executions %{
    "assignmentIdNotNull" => 1,
    "witnessColumns" => [],
    "indexes" => @execution_indexes
  }
  @v2_executions %{
    "assignmentIdNotNull" => 0,
    "witnessColumns" => ["witnessMeasurement", "witnessRequest"],
    "indexes" => @execution_indexes
  }
  @legacy_execution "cex_e2e_previous_release"
  @v1_execution_columns ~w(executionId idempotencyKey holderSessionKey assignmentId turnIntent
    turnSeq host cwd commandJson commandSha256 cause principal preparedPath claimPath
    launcherIdentityPath startedPath stdoutPath stderrPath notStartedPath terminalPath state
    osPid processGroupId preparedAt startedAt finishedAt exitCode signal stdoutBytes
    stdoutSha256 stderrBytes stderrSha256 lastError)

  # The customer's package boots and pairs, and carries none of the
  # publisher's or developers' files: the release-install kit (candidate
  # install, soak and sudo hand-off), the adding-a-harness checklist
  # (harness_bundle.json) and the provider-literal scan list
  # (provider_literal_sites.txt). Both the tarball a customer downloads and the
  # package directory the gateway is running from are checked.
  test "boot and pair", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    assert_rows(ctx, rows)

    package = E2E.config().package
    {:ok, members} = :erl_tar.table(String.to_charlist(package.tarball), [:compressed])
    members = Enum.map(members, &to_string/1)

    running =
      ctx.sandbox.package
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.map(&Path.relative_to(&1, ctx.sandbox.package))

    # A shipped priv directory is present, so the checks below look at a real
    # customer payload and not an empty one.
    registry = ~r{(^|/)release/lib/tightbeam-[^/]+/priv/harness_registry\.json$}

    assert Enum.any?(members, &(&1 =~ registry)),
           "the package tarball has no shipped tightbeam priv/harness_registry.json"

    assert Enum.any?(running, &(&1 =~ registry)),
           "the running package has no shipped tightbeam priv/harness_registry.json"

    for {where, paths} <- [tarball: members, running_package: running] do
      leaked = Enum.filter(paths, &developer_only?/1)

      assert leaked == [],
             "the customer package (#{where}) ships developer-only files: #{inspect(leaked)}"
    end
  end

  test "one turn", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {ctx, turn} =
      Journeys.turn_completes(ctx, ctx.main_key, "hello, who are you?", "3", "converse", "core")

    assert_rows(ctx, rows ++ [turn])
  end

  # Upgrade from the previous release: the newest published stable release
  # older than the package under test starts first. Through its own CLI and the
  # client wire it gets an answered chat turn, the paired device's sign-in, the
  # sandbox's harness sign-in and open work. Its packaged stop ends it, and the
  # package under test starts on the same base and port. The reconnected client
  # reads the same messages without pairing again, the harness is still ready,
  # the work is still open with the same holder, a decision request filed
  # before the upgrade reads back with no concise ask, one filed after it keeps
  # its concise ask, and Main answers a further turn. The open work also carries
  # a plan made on the previous release: after the upgrade its step order,
  # statuses, current step and confirmation read back the same, the plan stays
  # editable, and Main's verdict from before the upgrade still confirms a step.
  # A command execution the previous release finished is carried through its
  # stop, the upgrade's start and a further restart of the package under test:
  # it keeps its rowid and every value, both indexes come back on the same
  # columns, a run may belong to its session alone, and the restart leaves the
  # rebuilt table in place. Main answers a turn after that restart.
  # J7 covers a restart of the same package.
  test "restart", context do
    previous =
      case E2E.config().previous do
        {:ok, previous} -> previous
        {:error, reason} -> flunk("the previous release could not be prepared: #{reason}")
      end

    old = previous.package
    new = E2E.config().package

    ctx =
      journey_ctx(context, fn _ctx -> [] end, package: old.dir, scripted: previous.scripted)

    {ctx, rows} = walk(ctx, ["J0"])
    assert_runs!(ctx, old)

    ModelSource.script!(ctx.sandbox.scripted, %{
      "rules" =>
        Journeys.fake_model_rules(["J0"]) ++
          [
            %{
              "id" => "before upgrade",
              "when" => %{"text" => "say BEFORE UPGRADE"},
              "reply" => %{"text" => "Answered before the upgrade."}
            },
            %{
              "id" => "after upgrade",
              "when" => %{"text" => "say AFTER UPGRADE"},
              "reply" => %{"text" => "Answered after the upgrade."}
            }
          ],
      "default" => %{"text" => "OK"}
    })

    owner = ["--as-user", ctx.client.user_id]
    item = cli!(ctx, ["work-item-create", "--title", "Carried across the upgrade"] ++ owner)

    assignment =
      cli!(
        ctx,
        ["assign", "--session", ctx.main_key, "--subject", "Keep this open"] ++
          ["--work-item", item["id"]] ++ owner
      )

    # An operator decision request filed on the previous release, which has
    # no concise ask.
    main_dir = session_dir(ctx, ctx.main_key)
    old_question = "Filed before the upgrade: keep this work open?"

    old_request =
      cli!(
        ctx,
        main_dir,
        ["operator-ask", "--question", old_question, "--assignment", assignment["id"]]
      )

    old_request_id = request_id(old_request)

    # A plan on the open work, as the previous release stores it: the owner
    # orders two steps and reports the first done, and Main's verdict on its
    # assignment confirms that step.
    plan = %{
      "currentStepId" => "draft",
      "steps" => [
        %{"id" => "draft", "title" => "Draft before the upgrade", "status" => "pending"},
        %{"id" => "ship", "title" => "Ship after the upgrade", "status" => "pending"}
      ]
    }

    cli!(ctx, ["work-item-plan", item["id"], "--plan", JSON.encode!(plan)] ++ owner)
    cli!(ctx, ["work-item-plan", item["id"], "--step", "draft", "--status", "done"] ++ owner)

    verdict =
      cli!(ctx, main_dir, [
        "attest",
        assignment["id"],
        "--kind",
        "verdict",
        "--verdict",
        "verified",
        "--note",
        "Draft verified before the upgrade",
        "--commit-refs",
        JSON.encode!([%{"repo" => "fixture:/project", "commit" => String.duplicate("a", 40)}])
      ])

    source = verdict["id"] || get_in(verdict, ["attest", "id"])
    assert is_binary(source), inspect(verdict)
    confirm = JSON.encode!([%{"sourceType" => "attest", "sourceId" => source}])
    cli!(ctx, ["work-item-plan", item["id"], "--step", "draft", "--confirm", confirm] ++ owner)

    old_plan = plan!(ctx, item["id"])
    assert old_plan["currentStepId"] == "draft"
    assert [%{"sourceId" => ^source}] = hd(old_plan["steps"])["confirmations"]

    {ctx, before} =
      Journeys.turn_completes(
        ctx,
        ctx.main_key,
        "say BEFORE UPGRADE",
        "R1",
        "turn on the previous release",
        "core"
      )

    {:ok, history} = SimClient.history(ctx.client, ctx.main_key)
    kept = Enum.map(history, &Map.take(&1, ~w(id role content)))

    assert Enum.any?(
             kept,
             &(&1["role"] == "user" and (&1["content"] || "") =~ "say BEFORE UPGRADE")
           ) and
             Enum.any?(
               kept,
               &(&1["role"] == "assistant" and
                   (&1["content"] || "") =~ "Answered before the upgrade.")
             ),
           "the previous release's history has no answered turn: #{inspect(kept)}"

    # A command execution the previous release recorded and finished, bound to
    # Main and the open work. No packaged command records one yet, so the row
    # is written into the running previous release's store as its own storage
    # lays it out: assignmentId required, no witness columns.
    assert executions_shape(ctx) == @v1_executions,
           "the previous release does not store command executions as v1: " <>
             inspect(executions_shape(ctx))

    legacy_execution!(ctx, ctx.main_key, assignment["id"])
    legacy = executions(ctx)
    assert [%{"executionId" => @legacy_execution, "state" => "finished"}] = legacy

    client = SimClient.disconnect(ctx.client)

    sandbox =
      case Sandbox.restart(
             ctx.sandbox,
             fn -> :ok end,
             Sandbox.upgrade_env(ctx.sandbox, new),
             new.dir
           ) do
        {:ok, sandbox} -> sandbox
        {:error, reason} -> flunk("the package under test did not start: #{inspect(reason)}")
      end

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    assert_runs!(ctx, new)

    # The same device token: the app reconnecting by itself, never pairing again.
    {:ok, client} = SimClient.reconnect(client)
    ctx = %{ctx | client: client}

    {:ok, history} = SimClient.history(ctx.client, ctx.main_key)
    now = Map.new(history, &{&1["id"], Map.take(&1, ~w(id role content))})
    changed = Enum.reject(kept, &(now[&1["id"]] == &1))
    assert changed == [], "messages lost or changed by the upgrade: #{inspect(changed)}"

    assert :ok = harness_ready(ctx, System.monotonic_time(:millisecond) + 900_000)

    work = cli!(ctx, ["work-item-get", item["id"]] ++ owner)

    assert %{"state" => "open", "title" => "Carried across the upgrade"} = work["workItem"]

    assert [%{"state" => "open", "subject" => "Keep this open", "holderKey" => holder}] =
             Enum.filter(work["assignments"], &(&1["id"] == assignment["id"]))

    assert holder == ctx.main_key

    # The upgrade's start adds the plan result history beside the plan without
    # rewriting the plan. A plan with no witness declarations has no history.
    tables =
      Tightbeam.ClientE2E.Substrate.query(
        ctx.base_dir,
        "SELECT name FROM sqlite_master WHERE name IN " <>
          "('work_item_plans','work_item_plan_history','work_item_plan_current') ORDER BY name"
      )

    assert Enum.map(tables, & &1["name"]) ==
             ~w(work_item_plan_current work_item_plan_history work_item_plans)

    assert plan_history(ctx, item["id"]) == 0

    # The previous release's single current step reads as the current list.
    carried = plan!(ctx, item["id"])
    assert carried["currentStepId"] == "draft"
    assert carried["currentStepIds"] == ["draft"]
    assert plan_steps(carried) == plan_steps(old_plan), "the plan changed across the upgrade"

    # The carried plan stays editable, and Main's verdict from before the
    # upgrade still confirms a step.
    cli!(ctx, ["work-item-plan", item["id"], "--step", "ship", "--status", "done"] ++ owner)
    cli!(ctx, ["work-item-plan", item["id"], "--current", "ship"] ++ owner)
    cli!(ctx, ["work-item-plan", item["id"], "--step", "ship", "--confirm", confirm] ++ owner)

    edited = plan!(ctx, item["id"])
    assert edited["currentStepId"] == "ship"
    assert edited["currentStepIds"] == ["ship"]
    assert Enum.map(edited["steps"], &{&1["id"], &1["status"]}) ==
             [{"draft", "done"}, {"ship", "done"}]
    assert hd(plan_steps(edited)) == hd(plan_steps(old_plan))
    assert [%{"sourceId" => ^source}] = List.last(edited["steps"])["confirmations"]
    assert plan_history(ctx, item["id"]) == 0

    # The request filed before the upgrade reads back unchanged, with no
    # concise ask; one filed after it keeps the concise ask it was given.
    assert %{"id" => ^old_request_id, "question" => ^old_question, "conciseAsk" => nil} =
             cli!(ctx, ["decision-request", "--request", old_request_id] ++ owner)[
               "decisionRequest"
             ]

    new_question =
      "Filed after the upgrade: the work carried across intact. Close it now, " <>
        "or keep it open for the next turn?"

    new_ask = "Close the carried work now?"

    new_request_id =
      cli!(
        ctx,
        main_dir,
        ["operator-ask", "--question", new_question, "--concise-ask", new_ask] ++
          ["--assignment", assignment["id"]]
      )
      |> request_id()

    listed =
      cli!(ctx, ["decision-requests", "--status", "open"] ++ owner)["decisionRequests"]
      |> Map.new(&{&1["id"], &1})

    assert %{"question" => ^old_question, "conciseAsk" => nil} = listed[old_request_id]
    assert %{"question" => ^new_question, "conciseAsk" => ^new_ask} = listed[new_request_id]

    # The upgrade's start rebuilt the command execution table once: the
    # previous release's run is unchanged, with no witness request or
    # measurement, and a run may now belong to its session alone.
    assert executions(ctx) == legacy, "the upgrade changed the previous release's command run"
    assert executions_shape(ctx) == @v2_executions
    assert witness_columns(ctx) == [%{"witnessRequest" => nil, "witnessMeasurement" => nil}]
    rebuilt = executions_rootpage(ctx)

    # A restart of the package under test keeps the rebuilt table and the run.
    client = SimClient.disconnect(ctx.client)

    sandbox =
      case Sandbox.restart(ctx.sandbox) do
        {:ok, sandbox} -> sandbox
        {:error, reason} -> flunk("the package under test did not restart: #{inspect(reason)}")
      end

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    assert_runs!(ctx, new)
    {:ok, client} = SimClient.reconnect(client)
    ctx = %{ctx | client: client}

    assert executions(ctx) == legacy, "the restart changed the carried command run"
    assert executions_shape(ctx) == @v2_executions
    assert witness_columns(ctx) == [%{"witnessRequest" => nil, "witnessMeasurement" => nil}]

    assert executions_rootpage(ctx) == rebuilt,
           "the restart rebuilt the command execution table again"

    assert work_item_open?(ctx, item["id"], assignment["id"], owner)

    {ctx, after_row} =
      Journeys.turn_completes(
        ctx,
        ctx.main_key,
        "say AFTER UPGRADE",
        "R2",
        "turn after the upgrade",
        "core"
      )

    {:ok, history} = SimClient.history(ctx.client, ctx.main_key)

    assert Enum.any?(
             history,
             &(&1["role"] == "assistant" and
                 (&1["content"] || "") =~ "Answered after the upgrade.")
           ),
           "Main did not answer after the upgrade"

    assert_rows(ctx, rows ++ [before, after_row])
  end

  test "one wake", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J8"])
    assert_rows(ctx, rows)
  end

  defp legacy_execution!(ctx, holder, assignment) do
    command = JSON.encode!(["/bin/echo", "carried"])
    sha = &(:crypto.hash(:sha256, &1) |> Base.encode16(case: :lower))
    receipts = Path.join([ctx.base_dir, "command-receipts", @legacy_execution])
    path = &"'#{Path.join(receipts, &1)}'"

    values =
      ["'#{@legacy_execution}'", "'e2e-previous-release-run'", "'#{holder}'", "'#{assignment}'"] ++
        ["'e2e-previous-release-turn'", "NULL", "'e2e-host'", "'/'", "'#{command}'"] ++
        ["'#{sha.(command)}'", "'e2e previous release'", "'e2e'"] ++
        Enum.map(~w(prepared claim launcher started stdout stderr not-started terminal), path) ++
        ["'finished'", "4242", "4242", "1", "2", "3", "0", "NULL", "8"] ++
        ["'#{sha.("carried\n")}'", "0", "'#{sha.("")}'", "NULL"]

    sql =
      "INSERT INTO command_executions (#{Enum.join(@v1_execution_columns, ", ")}) " <>
        "VALUES (#{Enum.join(values, ", ")});"

    {out, code} =
      System.cmd(
        "sqlite3",
        ["-cmd", ".timeout 10000", Path.join(ctx.base_dir, "state.db"), sql],
        stderr_to_stdout: true
      )

    assert code == 0, out
  end

  # Every command run with its rowid and the columns the previous release
  # stores, so a later comparison ignores only the columns added since.
  defp executions(ctx) do
    Tightbeam.ClientE2E.Substrate.query(
      ctx.base_dir,
      "SELECT rowid AS legacyRowid, #{Enum.join(@v1_execution_columns, ", ")} " <>
        "FROM command_executions ORDER BY rowid"
    )
  end

  defp witness_columns(ctx) do
    Tightbeam.ClientE2E.Substrate.query(
      ctx.base_dir,
      "SELECT witnessRequest, witnessMeasurement FROM command_executions ORDER BY rowid"
    )
  end

  defp executions_shape(ctx) do
    columns =
      Tightbeam.ClientE2E.Substrate.query(
        ctx.base_dir,
        ~s|SELECT name, "notnull" AS nn FROM pragma_table_info('command_executions')|
      )

    indexes =
      Tightbeam.ClientE2E.Substrate.query(
        ctx.base_dir,
        "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='command_executions' " <>
          "AND name NOT LIKE 'sqlite_autoindex%' ORDER BY name"
      )
      |> Map.new(fn %{"name" => name} ->
        keys =
          Tightbeam.ClientE2E.Substrate.query(
            ctx.base_dir,
            ~s|SELECT name, "desc" AS d FROM pragma_index_xinfo('#{name}') | <>
              "WHERE key=1 ORDER BY seqno"
          )

        {name, Enum.map(keys, &[&1["name"], &1["d"]])}
      end)

    %{
      "assignmentIdNotNull" =>
        Enum.find_value(columns, &(&1["name"] == "assignmentId" && &1["nn"])),
      "witnessColumns" =>
        columns |> Enum.map(& &1["name"]) |> Enum.filter(&(&1 =~ ~r/^witness/)) |> Enum.sort(),
      "indexes" => indexes
    }
  end

  # A rebuild gives the table a new root page; an untouched table keeps its own.
  defp executions_rootpage(ctx) do
    [%{"rootpage" => page}] =
      Tightbeam.ClientE2E.Substrate.query(
        ctx.base_dir,
        "SELECT rootpage FROM sqlite_master WHERE type='table' AND name='command_executions'"
      )

    page
  end

  defp work_item_open?(ctx, item, assignment, owner) do
    work = cli!(ctx, ["work-item-get", item] ++ owner)

    work["workItem"]["state"] == "open" and
      Enum.any?(work["assignments"], &(&1["id"] == assignment and &1["state"] == "open"))
  end

  # The work item's plan as the paired app reads it.
  defp plan!(ctx, id) do
    assert {200, %{"item" => item}} = SimClient.get(ctx.client, "/api/work-items/#{id}")
    assert is_map(item["plan"]), "work item #{id} has no plan: #{inspect(item)}"
    item["plan"]
  end

  # What a reader relies on in each step, in order, leaving out fields a newer
  # release may add.
  defp plan_steps(plan) do
    Enum.map(plan["steps"], fn step ->
      step
      |> Map.take(~w(id title status failureReason))
      |> Map.put(
        "confirmations",
        Enum.map(step["confirmations"], &Map.take(&1, ~w(sourceType sourceId confirmedAt)))
      )
    end)
  end

  defp plan_history(ctx, id) do
    [%{"n" => n}] =
      Tightbeam.ClientE2E.Substrate.query(
        ctx.base_dir,
        "SELECT COUNT(*) AS n FROM work_item_plan_history WHERE workItemId='#{id}'"
      )

    n
  end

  # The running gateway is `package`: its build stamp names the package's commit.
  defp assert_runs!(ctx, package) do
    {200, version} = SimClient.get(ctx.client, "/version")

    assert is_binary(version["sha"]) and is_binary(package.commit) and
             String.starts_with?(package.commit, version["sha"]),
           "the gateway reports #{inspect(Map.take(version, ~w(version build sha)))}, " <>
             "not #{package.source} (#{package.commit})"
  end

  # The live readiness, read with the client's device token: the harness can run
  # turns. On a scripted leg a catalog the network sandbox blocked is the one
  # expected gap, as at first start.
  defp harness_ready(ctx, deadline) do
    leg = "#{ctx.leg.harness} on #{E2E.machine()}"

    result =
      case SimClient.get(ctx.client, "/api/setup-readiness") do
        {200, %{"lines" => lines}} ->
          LegGateway.leg_verdict(lines, ctx.leg.harness, E2E.machine())

        other ->
          {:error, {:unanswered, other}}
      end

    case result do
      {:error, {:not_ready, detail}} when ctx.leg.source == "scripted" ->
        if Tightbeam.E2E.Scripted.only_catalog_blocked?(detail, leg),
          do: :ok,
          else: retry_ready(ctx, deadline, result)

      :ok ->
        :ok

      _ ->
        retry_ready(ctx, deadline, result)
    end
  end

  defp retry_ready(ctx, deadline, result) do
    if System.monotonic_time(:millisecond) >= deadline do
      result
    else
      Process.sleep(1_000)
      harness_ready(ctx, deadline)
    end
  end

  defp request_id(filed) do
    filed["requestId"] || filed["id"] || get_in(filed, ["decisionRequest", "id"]) ||
      flunk("no decision request id in #{inspect(filed)}")
  end

  # A session's workdir: the CLI finds the session's credential there.
  defp session_dir(ctx, session) do
    [%{"cliToken" => token}] =
      Tightbeam.ClientE2E.Substrate.query(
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

  # The packaged CLI in the sandbox base, as the operator runs it.
  defp cli!(ctx, args), do: cli!(ctx, ctx.sandbox.dir, args)

  defp cli!(ctx, dir, args) do
    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  # Paths that belong to the publisher's checkout or to developers, never to a
  # customer's package.
  defp developer_only?(path) do
    parts = path |> String.trim_trailing("/") |> Path.split()

    "release-install" in parts or
      List.last(parts) in ["harness_bundle.json", "provider_literal_sites.txt"]
  end
end

defmodule Tightbeam.E2E.CoreRealTest do
  # The real legs: one signed-in turn per harness with its test credential,
  # the provider's real catalog and the real credential check (the gateway's
  # boot readiness verdict). `real:claude:smoke` runs only the Claude leg;
  # `full` runs all three. Claude and Codex run
  # their CLIs from PATH; Antigravity runs the pinned agy release with its
  # Google sign-in in a private native home, and has no scripted leg.
  use Tightbeam.E2E.Case,
    area: "core",
    source: "real",
    harnesses: ["claude", "codex", "antigravity"]

  alias Tightbeam.ClientE2E.Journeys

  @moduletag real_selection: "real:claude:smoke"

  test "real signed-in turn", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {ctx, turn} =
      Journeys.turn_completes(ctx, ctx.main_key, "hello, who are you?", "3", "converse", "core")

    assert_rows(ctx, rows ++ [turn])
  end
end
