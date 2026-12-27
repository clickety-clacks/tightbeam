defmodule Tightbeam.Harness.ClaudeInstructionsTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Harness.Claude

  test "literal glob characters in ancestor directory names cannot widen the exclusion" do
    config = Claude.session_config(%{cwd: "/users/name[1]/work*(copy)/project"}, "identity")
    exclusions = config.meta.claudeCode.options.settings.claudeMdExcludes
    assert ~S|/users/name\[1\]/work\*\(copy\)/CLAUDE.md| in exclusions
    assert ~S|/users/name\[1\]/.claude/CLAUDE.md| in exclusions
  end
end
