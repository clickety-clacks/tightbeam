# The client_e2e journeys J1-J8 (docs/SMOKE.md), one area each. Every test
# pairs first (J0, which finds Main), then walks its journey against the
# package under test in its own sandbox.

defmodule Tightbeam.E2E.ConverseTest do
  use Tightbeam.E2E.Case, area: "converse"

  alias Tightbeam.ClientE2E.Journeys
  alias Tightbeam.E2E.Scripted

  test "J1 converse, tool use, image and file", context do
    ctx = journey_ctx(context)
    image = Base.encode64(Journeys.image())
    {ctx, rows} = walk(ctx, ["J0", "J1"], %{"probes" => %{"image" => image}})
    assert_rows(ctx, rows)

    # The harness gave the model the picture itself.
    requests = Enum.filter(Scripted.requests(ctx.sandbox.scripted), &(&1["rule"] == "J1 files"))
    assert requests != []
    assert Enum.all?(requests, &(&1["probes"] == ["image"])), inspect(requests)
  end
end

defmodule Tightbeam.E2E.StreamsTest do
  use Tightbeam.E2E.Case, area: "streams"

  test "J2 create, share, rename and retire a stream", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J2"])
    assert_rows(ctx, rows)
  end
end

defmodule Tightbeam.E2E.CancelTest do
  use Tightbeam.E2E.Case, area: "cancel"

  test "J3 cancel a running turn", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J3"])
    assert_rows(ctx, rows)
  end
end

defmodule Tightbeam.E2E.QueueingTest do
  use Tightbeam.E2E.Case, area: "queueing"

  test "J4 back-to-back posts queue in order", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J4"])
    assert_rows(ctx, rows)
  end
end

defmodule Tightbeam.E2E.ConcurrencyTest do
  use Tightbeam.E2E.Case, area: "concurrency"

  test "J5 two lanes run concurrently", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J5"])
    assert_rows(ctx, rows)
  end
end

defmodule Tightbeam.E2E.SlashCommandsTest do
  use Tightbeam.E2E.Case, area: "slash-commands"

  alias Tightbeam.E2E.Scripted

  # The model API each harness's CLI calls, as the scripted server logs it.
  @apis %{"claude" => "anthropic", "codex" => "responses"}

  test "J6 slash text, model change and harness switches", context do
    ctx = journey_ctx(context)
    probes = %{"earlier-reply" => "the heron is number 41"}
    {ctx, rows} = walk(ctx, ["J0", "J6"], %{"probes" => probes})
    assert_rows(ctx, rows)

    # Each switched turn's model request came from the other harness's CLI.
    own = @apis[ctx.leg.harness]
    [other] = Map.values(@apis) -- [own]
    requests = Scripted.requests(ctx.sandbox.scripted)
    served = fn rule -> for(r <- requests, r["rule"] == rule, uniq: true, do: r["api"]) end
    assert served.("J6 after tune") == [other]
    assert served.("J6 after Chat switch") == [own]

    to_claude = if own == "anthropic", do: "J6 after Chat switch", else: "J6 after tune"

    assert Enum.any?(
             requests,
             &(&1["rule"] == to_claude and "earlier-reply" in (&1["probes"] || []))
           ),
           "#{to_claude}: the new harness was not given the agent's earlier reply"
  end
end

defmodule Tightbeam.E2E.RestartRecoveryTest do
  use Tightbeam.E2E.Case, area: "restart-recovery"

  test "J7 reconnect after a dropped connection; restart drains and keeps the queue", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J7"])
    assert_rows(ctx, rows)
  end
end

defmodule Tightbeam.E2E.WakesTest do
  use Tightbeam.E2E.Case, area: "wakes"

  test "J8 immediate and scheduled wakes", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J8"])
    assert_rows(ctx, rows)
  end
end
