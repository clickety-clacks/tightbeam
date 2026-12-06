Code.require_file("support/dependency_direction/check.exs", __DIR__)

defmodule Tightbeam.DependencyDirectionTest do
  use ExUnit.Case, async: true

  alias Tightbeam.DependencyDirectionCheck, as: Check

  test "server modules add no upward dependencies" do
    baseline = Check.baseline_path() |> File.read!() |> Check.read_baseline()

    actual = Check.upward_edges()
    new_edges = MapSet.difference(actual, baseline)

    assert Enum.empty?(new_edges), """
    New upward server dependencies:
    #{format_edges(new_edges)}

    Move the call to the higher layer, or move the shared logic to a layer both modules can use.
    If an existing upward edge is removed, delete its line from #{Check.baseline_path()}.
    Review module placement in test/support/dependency_direction/layers.txt.
    """

    stale_edges = MapSet.difference(baseline, actual)

    assert Enum.empty?(stale_edges), """
    Upward dependencies removed from the code still have baseline entries:
    #{format_edges(stale_edges)}

    Delete these lines from #{Check.baseline_path()} so the dependencies cannot return.
    """

    base_ref = System.get_env("DEPENDENCY_DIRECTION_PR_BASE", "")

    if base_ref != "" do
      {ancestor, 0} = System.cmd("git", ["merge-base", "HEAD", base_ref])
      object = "#{String.trim(ancestor)}:#{Check.baseline_path()}"

      # The first PR introduces the baseline. Subsequent PRs may only remove entries.
      case System.cmd("git", ["cat-file", "-e", object], stderr_to_stdout: true) do
        {_, 0} ->
          {previous, 0} = System.cmd("git", ["show", object])
          additions = MapSet.difference(baseline, Check.read_baseline(previous))

          assert Enum.empty?(additions), """
          The upward dependency baseline may only shrink. Remove these added entries
          and fix the dependency direction:
          #{format_edges(additions)}
          """

        {_output, 128} ->
          :ok
      end
    end
  end

  defp format_edges(edges), do: edges |> Enum.sort() |> Enum.map_join("\n", &"  #{&1}")
end
