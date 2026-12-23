defmodule Tightbeam.E2E.WorkItemTraceTest do
  # `work-item-trace` reads back a work item's whole history whoever opened its
  # assignments: a person, an agent, or a process, which leaves both opener
  # fields empty. Every call is the packaged CLI against the packaged gateway.
  use Tightbeam.E2E.Case, area: "work-item-trace", harnesses: ["claude"]

  test "the history stays readable when an assignment has no recorded opener", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    owner = ctx.client.user_id
    user = ["--as-user", owner]

    lead = spawn!(ctx, "lead", user)
    worker = spawn!(ctx, "worker", ["--as", "e2e:lead"])
    item = cli!(ctx, ["work-item-create", "--title", "Traced work"] ++ user)["id"]

    openers = [
      {"user:#{owner}", user},
      {"session:#{lead}", ["--as", "e2e:lead"]},
      {nil, ["--as-process", "courier", "--owner", owner]}
    ]

    expected =
      for {opener_ref, caller} <- openers do
        assignment =
          cli!(
            ctx,
            ["assign", "--subject", "Part", "--session", worker, "--work-item", item] ++ caller
          )

        if opener_ref == nil do
          assert %{"openedByUser" => nil, "openedBySession" => nil} = assignment
        end

        attest =
          cli!(
            ctx,
            ["attest", assignment["id"], "--kind", "progress", "--note", "Started"] ++
              ["--as", "e2e:worker"]
          )

        {assignment["id"], opener_ref, attest["id"]}
      end

    trace = cli!(ctx, ["work-item-trace", item] ++ user)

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
        ["spawn", "--display", "E2E #{name}", "--name", "e2e:#{name}"] ++
          ["--harness", ctx.leg.harness] ++ caller
      )

    spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
  end

  defp cli!(ctx, args) do
    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: ctx.sandbox.dir,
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
