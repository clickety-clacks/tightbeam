defmodule Tightbeam.E2E.CodexFailedTurnTest do
  # A turn the provider fails for a reason that is not a limit on the account:
  # the person sees the reason once, the message is not sent again, and the
  # account and harness stay in use. The failures come from the scripted model
  # server; the engine and adapter that report them are real.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Scripted

  @unsupported "The model is not supported when using Codex with a ChatGPT account."
  @failures [
    {"unsupported please",
     %{"refuse" => %{"status" => 400, "body" => %{"detail" => @unsupported}}}, @unsupported},
    {"overloaded please",
     %{"fail" => %{"code" => "server_is_overloaded", "message" => "overloaded"}}, "at capacity"},
    {"throttled please",
     %{
       "fail" => %{
         "code" => "rate_limit_exceeded",
         "message" => "Rate limit reached for org. Try again in 1ms."
       }
     }, "Rate limit reached for org"},
    {"too long please",
     %{
       "text" => "Half an answer",
       "fail" => %{"code" => "context_length_exceeded", "message" => "too long"}
     }, "ran out of room in the model's context window"}
  ]

  test "a failed Codex turn says why once and is not sent again", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" =>
        for(
          {text, reply, _reason} <- @failures,
          do: %{"id" => text, "when" => %{"text" => text}, "reply" => reply}
        ),
      "default" => %{"text" => "OK"}
    })

    ctx =
      Enum.reduce(@failures, ctx, fn {text, _reply, reason}, ctx ->
        {ctx, failed} = turn(ctx, text)
        assert failed["status"] == "failed"

        assert [marker] =
                 Enum.filter(contents(ctx), &String.contains?(&1, reason)),
               inspect(contents(ctx))

        assert marker =~ "[turn failed]"

        # A success on the same harness is what releases a message Tightbeam
        # holds to send again.
        {ctx, next} = turn(ctx, "and after #{text |> String.split() |> hd()}?")
        assert next["status"] == "delivered"
        ctx
      end)

    for table <- ["health_redelivery_attempts", "wake_retry_attempts", "harness_health_incidents"] do
      assert Substrate.query(ctx.base_dir, "SELECT * FROM #{table}") == []
    end

    assert_rows(ctx, rows)
  end

  defp turn(ctx, text) do
    {:ok, client, id} = SimClient.post(ctx.client, ctx.main_key, text)
    assert {:ok, turn} = Substrate.await_turn_terminal(ctx.base_dir, id, 120_000)
    {%{ctx | client: client}, turn}
  end

  defp contents(ctx),
    do: ctx.base_dir |> Substrate.messages(ctx.main_key) |> Enum.map(&(&1["content"] || ""))
end
