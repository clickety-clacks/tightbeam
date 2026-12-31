defmodule Tightbeam.E2E.AccountRecoveryModelTest do
  use Tightbeam.E2E.Case, area: "account-recovery-model", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "OpenAI's endpoints and codex login's browser sign-in"

  test "recovery uses an offered model when the held account refuses its saved model", context do
    {ctx, _rows} = start_on_both(context)
    cli!(ctx, ["config", "set", "account-switching", "on", "--harness", "codex"])
    other = spawn!(ctx, "waiting")
    wake(ctx, other, "Z")
    answered!(ctx, other, "Z")

    script!(ctx, [shared(), second()])
    cli!(ctx, ["capacity", "--refresh", "--json"])
    ctx = post(ctx, "A")
    assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no usage-limit hold")
    wake(ctx, other, "C")

    recovery_prompt = ~s(Reply with exactly {"ok":true}.)
    replacement = "gpt-5.6-terra"

    refusal = %{
      "id" => "recovery-model-missing",
      "when" => %{"text" => recovery_prompt, "model" => ctx.leg.model},
      "reply" => %{
        "refuse" => %{
          "status" => 400,
          "body" => %{
            "type" => "error",
            "status" => 400,
            "error" => %{
              "type" => "invalid_request_error",
              "message" => "The model is not supported when using Codex with a ChatGPT account.",
              "code" => "model_not_found",
              "subreason" => "model_not_in_accessible_catalog"
            }
          }
        }
      }
    }

    success = %{
      "id" => "recovery-model-offered",
      "when" => %{"text" => recovery_prompt, "model" => replacement},
      "reply" => %{"text" => ~s({"ok":true})}
    }

    script!(ctx, [second()], [refusal, success], %{
      "account_models" => %{shared() => [replacement], second() => [ctx.leg.model]}
    })

    assert await(fn ->
             Enum.any?(requests(ctx), fn request ->
               request["rule"] == "recovery-model-offered" and
                 request["account"] == shared() and request["reply"] == "text"
             end)
           end),
           failure(ctx, "the offered model was not used on the held account")

    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")
    assert Enum.any?(requests(ctx), fn request ->
             request["rule"] == "recovery-model-missing" and request["account"] == shared()
           end)

    script!(ctx, [second()])
    answered!(ctx, other, "C")
    assert answered_by(ctx, "C") == [shared()]
  end
end
