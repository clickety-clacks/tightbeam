# The guidance area: a change to agent-facing code must come with a change to
# the guidance agents read about it. [area.guidance] in e2e/areas.toml lists
# both sets of paths. The change compared is the run's own: --change BASE..HEAD,
# or for `full` the changes since the previous release. A run with no change
# range compares this checkout with its merge-base on origin/main.

defmodule Tightbeam.E2E.GuidanceTest do
  use Tightbeam.E2E.Case, area: "guidance", legs: :none

  alias Tightbeam.E2E.Select

  @repo_root Path.expand("..", __DIR__)
  @date_file "guidance-last-updated.txt"

  test "guidance changes with agent-facing code" do
    {:ok, %{"area" => %{"guidance" => area}}} =
      Toml.decode(File.read!(Path.join(@repo_root, "e2e/areas.toml")))

    changed = changed_paths()
    agent_facing = matching(changed, area["paths"])

    if agent_facing != [] and matching(changed, area["guidance"]) == [] do
      flunk(
        "Agent-facing code changed but the guidance did not. Update the guidance " <>
          "(the guidance paths in [area.guidance] in e2e/areas.toml) if this change needs it, " <>
          "and at minimum bump the date on the last line of #{@date_file}. " <>
          "Agent-facing files changed: #{Enum.join(agent_facing, ", ")}"
      )
    end
  end

  defp matching(paths, globs),
    do: Enum.filter(paths, fn path -> Enum.any?(globs, &Select.glob_match?(&1, path)) end)

  defp changed_paths do
    selection = Tightbeam.E2E.config().selection

    if selection.manual_range do
      selection.changed_paths
    else
      {base, 0} = System.cmd("git", ["merge-base", "origin/main", "HEAD"], cd: @repo_root)

      {out, 0} =
        System.cmd("git", ["diff", "--no-renames", "--name-only", String.trim(base), "HEAD"],
          cd: @repo_root
        )

      String.split(out, "\n", trim: true)
    end
  end
end
