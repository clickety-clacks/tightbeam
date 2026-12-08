defmodule Tightbeam.E2E.CoreTest do
  # Core: the short set every `major` and `full` run includes. Each test boots
  # the package under test in its own sandbox and drives it through the wire a
  # client uses, with the real harness CLI and ACP adapter answered by the
  # scripted model server.
  use Tightbeam.E2E.Case, area: "core"

  alias Tightbeam.ClientE2E.{Journeys, SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  test "boot and pair", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    assert_rows(ctx, rows)
  end

  test "one real turn", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {ctx, turn} =
      Journeys.turn_completes(ctx, ctx.main_key, "hello, who are you?", "3", "converse", "core")

    assert_rows(ctx, rows ++ [turn])
  end

  # Packaged stop, then start on the same base and port: the session and its
  # delivered turn survive, the client reconnects, and a new turn completes.
  test "restart", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {ctx, before} =
      Journeys.turn_completes(
        ctx,
        ctx.main_key,
        "say BEFORE",
        "R1",
        "turn before restart",
        "core"
      )

    delivered_before =
      Substrate.turns_for_session(ctx.base_dir, ctx.main_key)
      |> Enum.filter(&(&1["status"] == "delivered"))

    client = SimClient.disconnect(ctx.client)

    case Sandbox.restart(ctx.sandbox) do
      {:ok, sandbox} ->
        {:ok, client} =
          SimClient.connect(ctx.host, ctx.port, client.token,
            device_id: client.device_id,
            timeout: 30_000
          )

        ctx = %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}

        kept =
          Substrate.turns_for_session(ctx.base_dir, ctx.main_key)
          |> Enum.filter(&(&1["status"] == "delivered"))

        assert length(kept) >= length(delivered_before) and delivered_before != [],
               "delivered turns before restart #{length(delivered_before)}, after #{length(kept)}"

        {ctx, after_row} =
          Journeys.turn_completes(
            ctx,
            ctx.main_key,
            "say AFTER",
            "R2",
            "turn after restart",
            "core"
          )

        assert_rows(ctx, rows ++ [before, after_row])

      {:error, reason} ->
        flunk("packaged restart failed: #{inspect(reason)}")
    end
  end

  test "one wake", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0", "J8"])
    assert_rows(ctx, rows)
  end
end

defmodule Tightbeam.E2E.CoreRealTest do
  # The real legs: one signed-in turn per harness with its test credential,
  # the provider's real catalog and the real credential check (the gateway's
  # boot readiness verdict). Only `full` runs these.
  use Tightbeam.E2E.Case, area: "core", source: "real"

  alias Tightbeam.ClientE2E.Journeys

  test "real signed-in turn", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {ctx, turn} =
      Journeys.turn_completes(ctx, ctx.main_key, "hello, who are you?", "3", "converse", "core")

    assert_rows(ctx, rows ++ [turn])
  end
end
