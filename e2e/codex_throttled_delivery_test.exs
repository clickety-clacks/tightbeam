defmodule Tightbeam.E2E.CodexThrottledDeliveryTest do
  # An agent's wake or dispatch brief whose Codex turn ends on a rate limit that
  # is not a used-up account: nothing sends it again, so the sender is told. The
  # agent sends both with the Tightbeam CLI from its own turn. The failures come
  # from the scripted model server; the engine and adapter that report them are
  # real.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Scripted

  @failures %{
    "refused" => %{
      "refuse" => %{
        "status" => 429,
        "body" => %{"error" => %{"type" => "rate_limit", "message" => "Too many requests"}}
      }
    },
    "cut off" => %{
      "fail" => %{
        "code" => "rate_limit_exceeded",
        "message" => "Rate limit reached for org. Try again in 1ms."
      }
    }
  }

  test "the sender is told when a rate limit fails its wake or brief", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => "Helper",
        "idempotencyKey" => "e2e-throttled-#{System.unique_integer([:positive])}"
      })

    helper = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]
    assert status in [200, 201] and is_binary(helper), "stream create: #{inspect(created)}"

    sends =
      for how <- Map.keys(@failures), kind <- ["wake", "brief"] do
        text = "#{kind} that is #{how}"

        command =
          case kind do
            "wake" ->
              "tightbeam wake --session '#{helper}' --prompt '#{text}'"

            "brief" ->
              "tightbeam dispatch --to '#{helper}' --subject 'Check' --brief '#{text}'"
          end

        %{kind: kind, how: how, text: text, ask: "send the #{kind}, #{how}", command: command}
      end

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" =>
        Enum.map(sends, fn send ->
          %{
            "id" => send.ask,
            "when" => %{"text" => send.ask},
            "reply" => %{"shell" => send.command},
            "then" => %{"text" => "Sent.", "echo" => true}
          }
        end) ++
          Enum.map(sends, fn send ->
            %{
              "id" => send.text,
              "when" => %{"text" => send.text},
              "reply" => @failures[send.how]
            }
          end),
      "default" => %{"text" => "OK"}
    })

    ctx =
      Enum.reduce(sends, ctx, fn send, ctx ->
        # Main's turn may carry this post together with an earlier notice, so
        # the helper's turn is what shows it ran.
        {:ok, client, _id} = SimClient.post(ctx.client, ctx.main_key, send.ask)

        turn = await_failed_turn(ctx, helper, send)
        notice = await_notice(ctx, turn["seq"], send)
        assert notice["content"] =~ "undelivered: delivery turn #{turn["seq"]} is failed"
        %{ctx | client: client}
      end)

    for table <- ["health_redelivery_attempts", "wake_retry_attempts", "harness_health_incidents"] do
      assert Substrate.query(ctx.base_dir, "SELECT * FROM #{table}") == []
    end

    assert_rows(ctx, rows)
  end

  defp await_failed_turn(ctx, helper, send) do
    sql =
      "SELECT seq,status,error FROM turns WHERE sessionKey='#{helper}' " <>
        "AND prompt LIKE '%#{send.text}%' AND status NOT IN ('queued','running')"

    assert [%{"status" => "failed"} = turn] = await_rows(ctx, sql),
           "#{send.text}: no failed turn; main said #{inspect(said(ctx))}"

    turn
  end

  defp await_notice(ctx, seq, send) do
    sql =
      "SELECT content FROM messages WHERE sessionKey='#{ctx.main_key}' " <>
        "AND clientMessageId='wake-undelivered:#{seq}'"

    assert [notice] = await_rows(ctx, sql), "#{send.text}: the sender was not told"
    notice
  end

  defp await_rows(ctx, sql, tries \\ 120) do
    case Substrate.query(ctx.base_dir, sql) do
      [] when tries > 0 ->
        Process.sleep(500)
        await_rows(ctx, sql, tries - 1)

      rows ->
        rows
    end
  end

  defp said(ctx),
    do: ctx.base_dir |> Substrate.messages(ctx.main_key) |> Enum.map(& &1["content"])
end
