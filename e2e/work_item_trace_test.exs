defmodule Tightbeam.E2E.WorkItemTraceTest do
  # `work-item-trace` reads back a work item's whole history whoever opened its
  # assignments: a person, an agent, or a process, which leaves both opener
  # fields empty. The history includes decision requests linked to assignments.
  # The decision-request and decision-requests commands return their concise
  # asks. Every call is the packaged CLI against the packaged gateway.
  use Tightbeam.E2E.Case, area: "work-item-trace", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.Substrate

  test "the history stays readable when an assignment has no recorded opener", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    owner = ctx.client.user_id
    user = ["--as-user", owner]
    person = ctx.sandbox.dir

    lead = spawn!(ctx, "lead", user)
    worker = spawn!(ctx, "worker", user)

    item =
      cli!(ctx, person, ["work-item-create", "--title", "Traced work"] ++ user)["id"]

    openers = [
      {"user:#{owner}", person, user},
      {"session:#{lead}", session_dir(ctx, lead), []},
      {nil, person, ["--as-process", "courier", "--owner", owner]}
    ]

    expected =
      for {opener_ref, dir, caller} <- openers do
        assign = ["assign", "--subject", "Part", "--session", worker, "--work-item", item]
        assignment = cli!(ctx, dir, assign ++ caller)

        if opener_ref == nil do
          assert %{"openedByUser" => nil, "openedBySession" => nil} = assignment
        end

        progress = ["attest", assignment["id"], "--kind", "progress", "--note", "Started"]
        cli!(ctx, session_dir(ctx, worker), progress)
        {assignment["id"], opener_ref}
      end

    trace = cli!(ctx, person, ["work-item-trace", item] ++ user)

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

    assert_rows(ctx, rows)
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
end
