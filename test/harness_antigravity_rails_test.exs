defmodule Tightbeam.Harness.Antigravity.RailsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.Harness.Antigravity.Rails

  @call %{
    "kind" => "execute",
    "rawInput" => %{"CommandLine" => "private-command-fixture"}
  }

  @tag :tmp_dir
  test "an invalid matcher conservatively denies without logging matcher or request text", %{
    tmp_dir: root
  } do
    for {suffix, cause} <- [{"(", "unclosed_group"}, {"[", "unclosed_character_class"}] do
      matcher = "private-matcher-fixture" <> suffix
      load_rule!(root, matcher)

      log = capture_log(fn -> refute Rails.allow?(@call, root, root, root) end)

      assert [[_, offset]] =
               Regex.scan(~r/Antigravity rail matcher is invalid at byte (\d+)/, log)

      assert offset == Integer.to_string(byte_size(matcher))
      assert log =~ "(#{cause})"
      refute log =~ "private-matcher-fixture"
      refute log =~ "private-command-fixture"
    end
  end

  @tag :tmp_dir
  test "failure to write the request denies with only the filesystem error", %{tmp_dir: root} do
    load_rule!(root, "Bash")
    home = Path.join(root, "private-missing-home")

    log = capture_log(fn -> refute Rails.allow?(@call, root, home, root) end)

    assert log =~ "Antigravity rail request write failed (enoent)"
    refute log =~ home
    refute log =~ "private-command-fixture"
  end

  @tag :tmp_dir
  test "a cleanup failure records the filesystem error and preserves the gate result", %{
    tmp_dir: root
  } do
    load_rule!(root, "Bash")
    binary = Path.join(root, "tightbeam")

    File.write!(binary, ~S"""
    #!/bin/sh
    cat >/dev/null
    for request in "$HOME"/.rail-request-*; do
      rm "$request" && mkdir "$request" || exit 2
    done
    exit 1
    """)

    File.chmod!(binary, 0o700)

    log = capture_log(fn -> assert Rails.allow?(@call, root, root, root) end)

    assert log =~ ~r/Antigravity rail request cleanup failed \((eperm|eisdir)\)/
    refute log =~ root
    refute log =~ "private-command-fixture"
  end

  defp load_rule!(root, matcher) do
    dir = Path.join(root, "identity/rails")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "fixture.toml"), """
    [[statute]]
    name = "fixture-gate"
    on = "tool-call"
    mode = "gate"
    text = "Fixture gate."
    tool = "#{matcher}"
    archetypes = ["*"]
    action = "git-stash"
    """)

    assert [_] = Tightbeam.Rails.load!(root)
  end
end
