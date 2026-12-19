defmodule Tightbeam.E2E.CodexUsageLimitTest do
  # The first turn the provider refuses because the account is out of usage
  # puts its Codex route on hold. The refusal comes from the scripted model
  # server; the engine and adapter that report it are real.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Scripted

  test "a Codex usage limit puts the route on hold at once", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{"id" => "limit", "when" => %{"text" => "use it"}, "reply" => %{"usage_limit" => true}}
      ],
      "default" => %{"text" => "OK"}
    })

    {:ok, client, id} = SimClient.post(ctx.client, ctx.main_key, "use it up")
    Substrate.await_turn_terminal(ctx.base_dir, id, 60_000)

    assert [%{"state" => "open"}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT state FROM harness_health_incidents WHERE failureClass='rate-limit-dead'"
             )

    assert_rows(%{ctx | client: client}, rows)
  end
end
