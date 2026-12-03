defmodule Tightbeam.Wire.UnknownParamsTest do
  # The counter table is global.
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.Wire.UnknownParams

  setup do
    :ok = UnknownParams.reset()
    on_exit(fn -> UnknownParams.reset() end)
  end

  test "a parameter is known by its underscored name, as the router atomizes it" do
    known = %{"message_id" => :message_id, "all" => :all}

    assert UnknownParams.unknown(%{"messageId" => "m", "all" => true}, known) == []
    assert UnknownParams.unknown(%{"message_id" => "m"}, known) == []

    # Underscoring folds messageID to message_id, so the router delivers it too.
    assert UnknownParams.unknown(%{"messageID" => "m"}, known) == []

    assert UnknownParams.unknown(%{"mesageId" => "m", "zeta" => 1, "all" => true}, known) ==
             ["mesageId", "zeta"]

    assert UnknownParams.unknown(%{"anything" => 1}, %{}) == ["anything"]
  end

  test "an unknown key is reported for a lenient verb and refused, by name, for a strict one" do
    assert UnknownParams.verdict("verb", [], true) == :ok
    assert UnknownParams.verdict("verb", [], false) == :ok
    assert UnknownParams.verdict("verb", ["zeta"], false) == :report

    assert UnknownParams.verdict("verb", ["a", "zeta"], true) ==
             {:refuse, ~s(verb does not take: "a","zeta")}
  end

  test "key names are capped in length and number" do
    long = String.duplicate("k", 100)
    keys = [long | Enum.map(1..9, &"key#{&1}")]

    described = UnknownParams.describe(keys)

    assert described =~ inspect(String.duplicate("k", 64) <> "…")
    refute described =~ String.duplicate("k", 65)
    assert described =~ "(+2 more)"
    refute described =~ "key8"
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
  end
end
