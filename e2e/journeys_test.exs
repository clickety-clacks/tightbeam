# The client_e2e journeys J1-J8 (docs/SMOKE.md), one area each. Every test
# pairs first (J0, which finds Main), then walks its journey against the
# package under test in its own sandbox.

defmodule Tightbeam.E2E.ConverseTest do
  use Tightbeam.E2E.Case, area: "converse"

  test "J1 converse and tool use", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J1"])
    assert_rows(ctx, rows)
  end
end

defmodule Tightbeam.E2E.StreamsTest do
  use Tightbeam.E2E.Case, area: "streams"

  test "J2 create, rename and retire a stream", context do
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

  test "J6 slash text and model change", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J6"])
    assert_rows(ctx, rows)
  end
end

defmodule Tightbeam.E2E.RestartRecoveryTest do
  use Tightbeam.E2E.Case, area: "restart-recovery"

  test "J7 restart drains and keeps the queue", context do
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
