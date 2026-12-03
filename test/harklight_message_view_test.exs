defmodule Tightbeam.HarklightMessageViewTest do
  use ExUnit.Case, async: true

  alias Tightbeam.HarklightMessageView

  test "legacy transport encoding is projected as Progress in send results and delivered messages" do
    progress = %{
      "message_type" => "fyi",
      "progress" => %{"percent" => 42, "stage" => "Review"},
      "body" => "User text mentioning FYI"
    }

    frame = %{
      "prepared" => %{"message" => progress},
      "response" => %{"message" => progress}
    }

    expected = %{progress | "message_type" => "progress"}
    view = HarklightMessageView.send_result(frame)
    assert get_in(view, ["prepared", "message"]) == expected
    assert get_in(view, ["response", "message"]) == expected

    delivered = %{"kind" => "message", "data" => progress, "event_id" => "event"}
    assert delivered |> JSON.encode!() |> HarklightMessageView.delivered_line() |> JSON.decode!() ==
             %{delivered | "data" => expected}
  end

  test "ordinary FYI delivery is unchanged" do
    line = ~s({"kind":"message","data":{"message_type":"fyi","body":"Notice"}})
    assert HarklightMessageView.delivered_line(line) == line
  end
end
