defmodule Tightbeam.ClientE2E.J5OracleTest do
  use ExUnit.Case, async: true

  alias Tightbeam.ClientE2E.Journeys

  describe "the J5 reply oracle" do
    test "same-token warning and answer are distinct, including a null-token carrier answer" do
      {expected, [b, warning, slow, done] = frames} = j5_replies()

      assert Journeys.j5_reply_error(frames, expected) == nil
      assert Journeys.j5_reply_error([b, slow, warning, done], expected) == nil

      for missing <- [warning, slow, done] do
        assert Journeys.j5_reply_error(List.delete(frames, missing), expected) =~ "never received"
      end

      assert Journeys.j5_reply_error(frames ++ [warning], expected) =~ "duplicate"
      assert Journeys.j5_reply_error([b, warning, done, slow], expected) =~ "out of order"

      for {index, bad} <- [
            {1, update_in(warning, ["payload"], &Map.delete(&1, "id"))},
            {1, put_in(warning, ["payload", "id"], "unknown")},
            {1, put_in(warning, ["payload", "sessionKey"], "other")},
            {1, put_in(warning, ["payload", "seq"], slow["payload"]["seq"])},
            {3, put_in(done, ["payload", "replyToMessageId"], "wrong-carrier")},
            {3, put_in(done, ["payload", "replyToClientMessageId"], "wrong-token")}
          ] do
        assert Journeys.j5_reply_error(List.replace_at(frames, index, bad), expected) =~
                 "does not match the store"
      end
    end

    test "a warning cannot witness ordinary answer timing or cross-lane arrival" do
      {expected, [b, warning, slow, done]} = j5_replies()

      # A turn's end names the message of the turn that delivered the post:
      # the post's own echo for a direct turn, the carrier's for a batch.
      terminal = fn key, message_id ->
        %{
          "type" => "change",
          "class" => "turn.ended",
          "payload" => %{"sessionKey" => key, "messageId" => message_id, "status" => "delivered"}
        }
      end

      tb = terminal.("other", "b-post")
      ts = terminal.("main", "slow-post")
      td = terminal.("main", "carrier")

      assert Journeys.concurrency_delivery_error([b, tb, warning, slow, ts, done, td], expected) ==
               nil

      # The change stream commits a turn's end before the reply it produced.
      assert Journeys.concurrency_delivery_error([tb, b, warning, ts, slow, td, done], expected) ==
               nil

      assert Journeys.concurrency_delivery_error(
               [b, tb, warning, slow, ts, done, terminal.("other", "carrier")],
               expected
             ) =~ "never received the end of the turn"

      assert Journeys.concurrency_delivery_error([b, tb, warning, slow, done, td], expected) =~
               "never received the end of the turn"

      late_done = %{done | "receivedAt" => 1_250}

      assert Journeys.concurrency_delivery_error(
               [b, tb, warning, slow, ts, late_done, td],
               expected
             ) =~ "more than 1000ms"

      delayed_b = %{b | "receivedAt" => 230}
      early_warning = %{warning | "receivedAt" => 120}

      assert Journeys.concurrency_delivery_error(
               [early_warning, delayed_b, tb, slow, ts, done, td],
               expected
             ) =~ "no reply arrived while another"
    end
  end

  defp j5_replies do
    posts = [
      %{id: "slow", session_key: "main"},
      %{id: "b", session_key: "other"},
      %{id: "done", session_key: "main"}
    ]

    turns = [
      %{"messageId" => "slow-post", "startedAt" => 100, "endedAt" => 200},
      %{"messageId" => "b-post", "startedAt" => 110, "endedAt" => 125},
      %{"messageId" => "carrier", "startedAt" => 240, "endedAt" => 250}
    ]

    row = fn id, stream, token, target, seq, timestamp, content ->
      %{
        "role" => "assistant",
        "sender" => "tightbeam",
        "id" => id,
        "sessionKey" => stream,
        "replyToClientMessageId" => token,
        "replyToMessageId" => target,
        "seq" => seq,
        "timestamp" => timestamp,
        "content" => content
      }
    end

    stored = [
      row.("answer-b", "other", "b", "b-post", 4, 120, "4"),
      row.(
        "warning",
        "main",
        "slow",
        "slow-post",
        5,
        198,
        "Config warning: `--dangerously-bypass-hook-trust` is enabled. " <>
          "Enabled hooks may run without review for this invocation.\n\n"
      ),
      row.("answer-slow", "main", "slow", "slow-post", 6, 199, "a slow answer"),
      row.("answer-done", "main", nil, "carrier", 8, 249, "DONE")
    ]

    frames =
      Enum.map(stored, fn row ->
        %{
          "type" => "change",
          "class" => "message.created",
          "payload" =>
            Map.take(row, ~w(role id sessionKey replyToClientMessageId replyToMessageId seq)),
          "receivedAt" => row["timestamp"] + 1
        }
      end)

    {Journeys.j5_expected_deliveries(posts, turns, stored, %{"carrier" => "done"}), frames}
  end
end
