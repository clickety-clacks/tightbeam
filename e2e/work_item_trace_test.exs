defmodule Tightbeam.E2E.WorkItemTraceTest do
  # `work-item-trace` reads back a work item's whole history whoever opened its
  # assignments: a person, an agent, or a process, which leaves both opener
  # fields empty. Every call is the packaged CLI against the packaged gateway.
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
        attest = cli!(ctx, session_dir(ctx, worker), progress)
        {assignment["id"], opener_ref, attest["id"]}
      end

    trace = cli!(ctx, person, ["work-item-trace", item] ++ user)

    assert Map.new(trace["assignments"], &{&1["id"], &1["openerRef"]}) ==
             Map.new(expected, fn {id, opener_ref, _attest} -> {id, opener_ref} end)

    attests = for %{"type" => "attest"} = entry <- trace["timeline"], do: entry

    assert MapSet.new(attests, &{&1["assignmentId"], &1["id"]}) ==
             MapSet.new(expected, fn {id, _opener_ref, attest} -> {id, attest} end)

    assert_rows(ctx, rows)
  end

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
