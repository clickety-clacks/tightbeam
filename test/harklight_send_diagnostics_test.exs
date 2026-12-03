defmodule Tightbeam.HarklightSendDiagnosticsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Tightbeam.HarklightSend

  test "journal failures identify their stage without logging the journal response" do
    marker = "private journal content"

    failures = [
      {fn _ -> {marker, 9} end, "journal ID command failed (exit status 9)"},
      {fn _ -> {marker, 0} end, "journal ID decoding failed"},
      {fn _ -> {JSON.encode!(%{"journal_id" => marker}), 0} end, "journal ID validation failed"},
      {fn _ -> raise marker end, "journal ID runner failed (RuntimeError)"}
    ]

    for {runner, diagnostic} <- failures do
      log =
        capture_log(fn ->
          assert HarklightSend.journal_id(runner) == {:error, "harklight_journal_unavailable"}
        end)

      assert log =~ diagnostic
      refute log =~ marker
    end
  end

  test "a numeric journal response is classified as a shape failure" do
    log =
      capture_log(fn ->
        assert HarklightSend.journal_id(fn _ -> {"817361", 0} end) ==
                 {:error, "harklight_journal_unavailable"}
      end)

    assert log =~ "journal ID validation failed (unexpected journal response)"
    refute log =~ "817361"
  end
end
