defmodule Tightbeam.E2E.AccountRecoveryModelTest do
  use Tightbeam.E2E.Case, area: "account-recovery-model", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts

  alias Tightbeam.E2E.Sandbox

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "OpenAI's endpoints and codex login's browser sign-in"

  test "recovery uses an offered model when the held account refuses its saved model", context do
    {ctx, _rows} = start_on_both(context)
    cli!(ctx, ["config", "set", "account-switching", "on", "--harness", "codex"])
    ctx = assert_pending_model_selection!(ctx)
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

  # As with the startup-query plan journeys, exercise the candidate ordering
  # against the package-created schema while stopped. Roll back the fixture so
  # the recovery journey resumes with its original sessions and turns.
  defp assert_pending_model_selection!(ctx) do
    agents = for name <- ["candidate-a", "candidate-b", "candidate-c"], do: spawn!(ctx, name)
    [first, middle, last] = Enum.sort(agents)
    keys = Enum.map_join(agents, ",", &"'#{&1}'")

    selection = """
    SELECT session.model FROM sessions session
    WHERE session.sessionKey IN (#{keys})
      AND session.state='active' AND session.model IS NOT NULL AND session.model!=''
    ORDER BY NOT EXISTS (
      SELECT 1 FROM turns queued
      WHERE queued.sessionKey=session.sessionKey AND queued.status='queued'
        AND queued.status IN ('queued','running')
    ), session.sessionKey LIMIT 1
    """

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn ->
        sql = """
        BEGIN;
        DELETE FROM turns WHERE sessionKey IN (#{keys});
        UPDATE sessions SET model='model-a' WHERE sessionKey='#{first}';
        UPDATE sessions SET model='model-b' WHERE sessionKey='#{middle}';
        UPDATE sessions SET model='model-c' WHERE sessionKey='#{last}';
        INSERT INTO turns (sessionKey,messageId,origin,prompt,status,createdAt)
        VALUES ('#{middle}','e2e-running-only','process:e2e','fixture','running',1);
        #{selection};
        INSERT INTO turns (sessionKey,messageId,origin,prompt,status,createdAt)
        VALUES ('#{last}','e2e-queued-last','process:e2e','fixture','queued',1);
        #{selection};
        INSERT INTO turns (sessionKey,messageId,origin,prompt,status,createdAt)
        VALUES ('#{first}','e2e-queued-first','process:e2e','fixture','queued',1);
        #{selection};
        EXPLAIN QUERY PLAN #{selection};
        ROLLBACK;
        """

        {out, code} =
          System.cmd("sqlite3", ["-batch", Path.join(ctx.base_dir, "state.db"), sql],
            stderr_to_stdout: true
          )

        assert code == 0, out
        # Running-only gets no preference; queued wins over idle and running;
        # with two queued sessions the lexically first session still wins.
        assert ["model-a", "model-c", "model-a" | plan] = String.split(out, "\n", trim: true)
        assert Enum.join(plan, "\n") =~ "turns_pending", out
        :ok
      end)

    %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
  end

end
