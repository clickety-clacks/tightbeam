defmodule Tightbeam.Wire.UnknownParamsTest do
  # The counter table is global.
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.Wire.UnknownParams

  setup do
    :ok = UnknownParams.reset()
    on_exit(fn -> UnknownParams.reset() end)
  end

  test "each report is counted per verb and logged by key name only, at bounded points" do
    log =
      capture_log(fn ->
        for _ <- 1..12 do
          UnknownParams.record("example-verb", ["secretKey"], "session", "cli/1.2.3")
        end

        UnknownParams.record("example-verb", ["otherKey"], "organization", "other")
        UnknownParams.record("other-verb", ["secretKey"], "device", "other")
      end)

    counts = UnknownParams.counts()
    assert counts["example-verb"] == 13
    assert counts["other-verb"] == 1

    lines =
      log
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "verb=example-verb" or &1 =~ "verb=other-verb"))

    # example-verb: count 1 (also its first key set), count 10, a new key set at 13;
    # other-verb: count 1.
    assert length(lines) == 4

    assert Enum.any?(
             lines,
             &(&1 =~
                 ~s(verb=example-verb keys="secretKey" credential=session client=cli/1.2.3 count=1))
           )

    assert Enum.any?(lines, &(&1 =~ "verb=example-verb" and &1 =~ "count=10"))
    assert Enum.any?(lines, &(&1 =~ ~s(keys="otherKey") and &1 =~ "count=13"))
    assert Enum.any?(lines, &(&1 =~ "verb=other-verb" and &1 =~ "credential=device"))

    keys = [String.duplicate("k", 100) | Enum.map(1..9, &"key#{&1}")]

    bounded_log =
      capture_log(fn ->
        UnknownParams.record("long-key-verb", keys, "session", "cli/1.2.3")
      end)

    assert bounded_log =~ String.duplicate("k", 64)
    refute bounded_log =~ String.duplicate("k", 65)
    assert bounded_log =~ "key7"
    refute bounded_log =~ "key8"
  end
end
