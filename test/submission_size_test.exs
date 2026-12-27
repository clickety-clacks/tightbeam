defmodule Tightbeam.SubmissionSizeTest do
  use ExUnit.Case, async: true
  alias Tightbeam.{Harness, SubmissionSize}

  test "an explicit unknown receiver cannot inherit another registered size policy" do
    assert_raise ArgumentError, ~r/unknown harness/, fn ->
      Harness.submission_text_limit("not-a-registered-receiver")
    end

    assert Harness.submission_text_limit(nil) == nil
  end

  test "Codex counts Unicode scalar values across all text parts, not graphemes or bytes" do
    text = "e\u0301🙂"
    assert SubmissionSize.text_chars(text) == 3
    assert String.length(text) == 2
    assert byte_size(text) == 7
    limit = SubmissionSize.codex_text_limit()

    parts = [
      %{type: "text", text: String.duplicate("🙂", limit - 3)},
      %{"type" => "text", "text" => text},
      %{type: "image", data: "not text"}
    ]

    assert SubmissionSize.check_codex(parts) == :ok

    assert {:error, {:submission_text_limit_exceeded, actual, ^limit}} =
             SubmissionSize.check_codex(parts ++ [%{type: "text", text: "x"}])

    assert actual == limit + 1
  end

  test "largest ordered fitting prefix includes envelope and separators at the exact boundary" do
    limit = SubmissionSize.codex_text_limit()
    overhead = fn _, count -> 100 + 2 * (count - 1) end
    first = {1, String.duplicate("a", limit - 103)}
    second = {2, "b"}
    third = {3, "c"}

    assert {:ok, [[^first, ^second], [^third]]} =
             SubmissionSize.pack_codex([first, second, third], &elem(&1, 1), overhead)

    assert SubmissionSize.text_chars(elem(first, 1)) + 1 + overhead.(first, 2) == limit
    assert SubmissionSize.text_chars(elem(first, 1)) + 2 + overhead.(first, 3) > limit
  end
end
