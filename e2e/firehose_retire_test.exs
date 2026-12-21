defmodule Tightbeam.E2E.FirehoseRetireTest do
  # Retiring a session closes only the change-feed sockets bound to that
  # session. The owner's user-level change feed stays open and keeps
  # receiving notices, including the retirement itself and later ones.
  use Tightbeam.E2E.Case, area: "streams"

  alias Tightbeam.ClientE2E.{SimClient, Substrate, WS}

  @wait_ms 30_000

  test "retiring a session closes its own change feed and leaves the owner's open", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    first = create_stream(ctx, "Retire first")
    second = create_stream(ctx, "Retire second")

    {:ok, user_feed} =
      SimClient.changes(ctx.client, %{"classes" => ["session.retired"]})

    {:ok, _ready, user_feed} =
      SimClient.await(user_feed, 0, &(&1["type"] == "subscription_ready"), @wait_ms)

    [%{"cliToken" => first_token}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT cliToken FROM sessions WHERE sessionKey='#{first}'"
      )

    {:ok, session_feed} =
      SimClient.changes(%{ctx.client | token: first_token}, %{"classes" => ["session.retired"]})

    {:ok, _ready, session_feed} =
      SimClient.await(session_feed, 0, &(&1["type"] == "subscription_ready"), @wait_ms)

    retire(ctx, first)

    # The retired session's own feed is closed with the policy code, well
    # inside the 15 s heartbeat, so the close comes from the retirement itself.
    assert {:closed, 1008} == await_close(session_feed.ws, 10_000),
           "the retired session's change feed was not closed with 1008"

    # The owner's feed is still open and sees the retirement.
    assert {:ok, _notice, user_feed} =
             SimClient.await(user_feed, 0, &retired?(&1, first), @wait_ms),
           "the owner's change feed did not receive #{first}'s retirement"

    # A second retirement still reaches the same open feed.
    retire(ctx, second)

    assert {:ok, _notice, user_feed} =
             SimClient.await(user_feed, 0, &retired?(&1, second), @wait_ms),
           "the owner's change feed did not receive #{second}'s retirement"

    user_feed = SimClient.settle(user_feed, 2_000)
    refute user_feed.closed, "the owner's change feed closed after a session retired"

    File.write!(
      Path.join(ctx.sandbox.dir, "firehose-retire.txt"),
      "first=#{first}\nsecond=#{second}\nuser_feed_frames=#{length(SimClient.frames(user_feed))}\n"
    )

    SimClient.disconnect(user_feed)
    assert_rows(ctx, rows)
  end

  defp create_stream(ctx, name) do
    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => name,
        "idempotencyKey" => "e2e-firehose-retire-#{System.unique_integer([:positive])}"
      })

    key = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]
    assert status in [200, 201] and is_binary(key), "stream create: #{status} #{inspect(created)}"
    key
  end

  defp retire(ctx, key) do
    {status, body} =
      SimClient.delete_json(ctx.client, "/api/streams/#{URI.encode_www_form(key)}", %{
        "idempotencyKey" => "e2e-firehose-retire-#{System.unique_integer([:positive])}"
      })

    assert status == 200, "retire #{key}: #{status} #{inspect(body)}"
  end

  defp retired?(frame, key),
    do: frame["class"] == "session.retired" and get_in(frame, ["refs", "sessionKey"]) == key

  # Reads past any text frames until the peer closes, returning its close code.
  defp await_close(ws, timeout_ms) do
    started = System.monotonic_time(:millisecond)

    case WS.recv_event(ws, timeout_ms) do
      {:ok, {:closed, code}, _ws} ->
        {:closed, code}

      {:ok, {:text, _}, ws} ->
        await_close(ws, max(timeout_ms - (System.monotonic_time(:millisecond) - started), 0))

      {:error, reason, _ws} ->
        {:error, reason}
    end
  end
end
