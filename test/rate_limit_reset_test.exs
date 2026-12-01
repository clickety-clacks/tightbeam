defmodule Tightbeam.RateLimitResetTest do
  use ExUnit.Case, async: true

  test "session reset uses the next UTC clock time, including midnight rollover" do
    assert reset("1:30am UTC", ~U[2026-10-22 21:19:00Z]) ==
             millis(~U[2026-10-23 01:30:00Z])

    assert reset("1:40am (UTC)", ~U[2026-10-22 00:16:00Z]) ==
             millis(~U[2026-10-22 01:40:00Z])

    assert reset("12am (UTC)", ~U[2026-10-22 23:00:00Z]) ==
             millis(~U[2026-10-23 00:00:00Z])

    assert reset("12pm UTC", ~U[2026-10-22 11:00:00Z]) ==
             millis(~U[2026-10-22 12:00:00Z])
  end

  test "dated weekly reset retains the provider date and handles year rollover" do
    assert reset("Aug 15, 12am (UTC)", ~U[2026-08-09 10:00:00Z]) ==
             millis(~U[2026-08-15 00:00:00Z])

    assert reset("Jan 1, 1am (UTC)", ~U[2026-12-31 23:00:00Z]) ==
             millis(~U[2027-01-01 01:00:00Z])
  end

  test "a reset at the observation time is due immediately" do
    at = ~U[2026-10-23 01:30:00Z]
    assert reset("1:30am UTC", at) == millis(at)
    assert reset("1:30am UTC", ~U[2026-10-23 01:30:45Z]) == millis(at)
  end

  test "captured named-zone session and weekly reset formats convert to UTC" do
    for {message, observed, expected} <- [
          {"You've hit your session limit · resets 6:30pm (America/Los_Angeles)",
           ~U[2026-10-22 22:22:00Z], ~U[2026-10-23 01:30:00Z]},
          {"You've hit your weekly limit · resets Oct 23, 5pm (America/Los_Angeles)",
           ~U[2026-10-21 18:35:00Z], ~U[2026-10-24 00:00:00Z]},
          {"You've hit your weekly limit · resets Oct 23, 8pm (America/New_York)",
           ~U[2026-10-21 18:35:00Z], ~U[2026-10-24 00:00:00Z]},
          {"You've hit your weekly limit · resets Sep 21 at 11pm (America/Los_Angeles)",
           ~U[2026-09-20 10:00:00Z], ~U[2026-09-22 06:00:00Z]}
        ] do
      assert Tightbeam.Harness.Claude.reset_deadline(
               %{"data" => %{"errorKind" => "rate_limit"}, "message" => message},
               millis(observed)
             ) == millis(expected)
    end
  end

  test "named-zone conversion uses local dates and seasonal offsets" do
    assert reset("11pm (America/Los_Angeles)", ~U[2026-10-23 01:00:00Z]) ==
             millis(~U[2026-10-23 06:00:00Z])

    assert reset("Dec 31 at 11pm (America/Los_Angeles)", ~U[2027-01-01 01:00:00Z]) ==
             millis(~U[2027-01-01 07:00:00Z])

    assert reset("6:30pm (America/Los_Angeles)", ~U[2026-01-22 22:22:00Z]) ==
             millis(~U[2026-01-23 02:30:00Z])
  end

  test "repeated clock times choose the next occurrence and nonexistent times keep the hold" do
    assert reset("1:30am (America/Los_Angeles)", ~U[2026-11-01 08:00:00Z]) ==
             millis(~U[2026-11-01 08:30:00Z])

    assert reset("1:30am (America/Los_Angeles)", ~U[2026-11-01 08:45:00Z]) ==
             millis(~U[2026-11-01 09:30:00Z])

    assert reset("2:30am (America/Los_Angeles)", ~U[2026-03-08 08:00:00Z]) == nil
    assert reset("1:30am (Unknown/Zone)", ~U[2026-10-22 21:19:00Z]) == nil
  end

  test "only typed limits with an understood reset supply a deadline" do
    at = millis(~U[2026-10-22 21:19:00Z])
    message = "You've hit your session limit · resets 1:30am UTC"
    assert Tightbeam.Harness.Claude.reset_deadline(message, at) == nil
    assert Tightbeam.Harness.Claude.reset_deadline(%{"message" => message}, at) == nil

    for text <- ["", "1:30am", "1:30am (PDT)", "25:30am UTC", "1:99am UTC", "Feb 30, 1am UTC"] do
      assert reset(text, ~U[2026-10-22 21:19:00Z]) == nil
    end
  end

  defp reset(text, observed) do
    Tightbeam.Harness.Claude.reset_deadline(
      %{
        "data" => %{"errorKind" => "rate_limit"},
        "message" => "Internal error: You've hit your session limit · resets " <> text
      },
      millis(observed)
    )
  end

  defp millis(datetime), do: DateTime.to_unix(datetime, :millisecond)
end
