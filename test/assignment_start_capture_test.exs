defmodule Tightbeam.AssignmentStartCaptureTest do
  use ExUnit.Case, async: true
  alias Tightbeam.RowReactions
  alias Tightbeam.RowReactions.CapturedAssignmentStartInvalid

  test "read capture interpretation is total and retains selected claim attribution" do
    valid = %{
      "source" => %{"id" => 17},
      "after" => %{"turn" => %{}, "assignment" => %{}}
    }

    cases = [
      {"{", "{}"},
      {JSON.encode!(valid), "{"},
      {"null", "{}"},
      {"[]", "{}"},
      {"42", "{}"},
      {"true", "{}"},
      {JSON.encode!(%{"source" => [], "after" => %{}}), "{}"},
      {JSON.encode!(%{"source" => %{}, "after" => []}), "{}"},
      {JSON.encode!(put_in(valid, ["after", "turn"], [])), "{}"},
      {JSON.encode!(put_in(valid, ["after", "assignment"], "invalid")), "{}"},
      {nil, "{}"},
      {JSON.encode!(valid), nil}
    ]

    for {event, facts} <- cases do
      error =
        assert_raise CapturedAssignmentStartInvalid, fn ->
          RowReactions.decode_assignment_start_capture!(event, facts, "assignment", 29)
        end

      assert error.assignment_id == "assignment"
      assert error.selected_turn_seq == 29
      assert error.reason == :captured_start_interpretation
      assert error.historical_source_seq in [nil, 17]
    end
  end

  test "compatible containers are decoded without weakening the later invariant check" do
    event = %{
      "source" => %{"id" => 17},
      "after" => %{"turn" => %{"seq" => 17}, "assignment" => %{"id" => "assignment"}},
      "generation" => -1
    }

    assert {^event, %{"seq" => 17}, 17} =
             RowReactions.decode_assignment_start_capture!(
               JSON.encode!(event),
               "{}",
               "assignment",
               29
             )
  end
end
