defmodule Tightbeam.E2E.CodexEngineStartUsageLimitTest do
  # Before a Codex engine serves sessions, its start-up check asks the model for
  # a reply. When the account is already out of usage, that check meets the
  # limit, not the message that started the engine. It counts as the account's
  # usage limit all the same: the message waits, or runs on an account that has
  # room, and no engine failure is reported.
  #
  # OpenAI is stood in for by the scripted model server, which refuses the
  # accounts a test says are used up. The packaged gateway, Codex, its adapter
  # and the recovery check are real.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "OpenAI's endpoints and codex login's browser sign-in"

  test "a message to an account already out of usage waits for it", context do
    {ctx, rows} = start_out_of_usage(context, "off", [shared()])

    ctx = post(ctx, "A")
    assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no hold")
    ctx = post(ctx, "B")

    script!(ctx, [])
    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")
    answered!(ctx, ctx.main_key, "A")
    answered!(ctx, ctx.main_key, "B")
    assert_only_usage_limits(ctx)
    assert_rows(ctx, rows)
  end

  test "a message waits when every account is already out of usage", context do
    {ctx, rows} = start_out_of_usage(context, "on", [shared(), second()])

    ctx = post(ctx, "A")
    assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no hold")
    assert limited(ctx) == [shared(), second()]

    script!(ctx, [])
    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")
    answered!(ctx, ctx.main_key, "A")
    assert_only_usage_limits(ctx)
    assert_rows(ctx, rows)
  end

  test "a message moves on from an account already out of usage", context do
    {ctx, rows} = start_out_of_usage(context, "on", [shared()])

    ctx = post(ctx, "A")
    answered!(ctx, ctx.main_key, "A")
    assert answered_by(ctx, "A") == [second()]
    assert limited(ctx) == [shared()]
    assert holds(ctx) == [], "a hold was opened with room left on the other account"
    assert_only_usage_limits(ctx)
    assert_rows(ctx, rows)
  end

  # Both accounts signed in, the shared one serving, and the gateway restarted
  # with the `used_up` ones already out, so no engine is running.
  defp start_out_of_usage(context, switching, used_up) do
    {ctx, rows} = start_on_both(context)
    cli!(ctx, ["config", "set", "account-switching", switching, "--harness", ctx.leg.harness])
    client = SimClient.disconnect(ctx.client)
    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, fn -> script!(ctx, used_up) && :ok end)
    {:ok, client} = SimClient.reconnect(client)
    {%{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}, rows}
  end

  # The accounts with a standing usage limit, as the scripted server knows them.
  defp limited(ctx) do
    limited =
      ctx.base_dir
      |> Substrate.query("SELECT accountId FROM account_limits WHERE clearedAt IS NULL")
      |> Enum.map(& &1["accountId"])

    for name <- [shared(), second()], ctx.accounts[name] in limited, do: name
  end

  # Each failed attempt names the usage limit, never an engine that can't start.
  defp assert_only_usage_limits(ctx) do
    failed = Substrate.query(ctx.base_dir, "SELECT error FROM turns WHERE status LIKE 'failed%'")
    assert failed != []

    for %{"error" => error} <- failed do
      assert error =~ ~r/usage limit/i
      refute error =~ "adapter_unavailable"
    end
  end
end
