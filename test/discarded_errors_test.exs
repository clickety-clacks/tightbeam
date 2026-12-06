Code.require_file("support/discarded_errors/check.exs", __DIR__)

defmodule Tightbeam.DiscardedErrorsTest do
  use ExUnit.Case, async: true

  test "mechanical error discards match the reviewed exceptions" do
    baseline =
      Path.join(__DIR__, "support/discarded_errors/baseline.tsv")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(fn line ->
        [site, reason] = String.split(line, "\t", parts: 2)
        refute String.trim(reason) == "", "Missing reason for #{site}"
        site
      end)

    assert length(baseline) == length(Enum.uniq(baseline)), "Duplicate exception entries"
    baseline = MapSet.new(baseline)
    actual = Tightbeam.DiscardedErrorCheck.sites()
    new = MapSet.difference(actual, baseline)
    stale = MapSet.difference(baseline, actual)

    assert MapSet.size(new) == 0 and MapSet.size(stale) == 0, """
    New error discards (retain their cause):
    #{format(new)}

    Stale exceptions (remove them from the list):
    #{format(stale)}
    """

    # Reuse the PR base ref already supplied by the dependency-direction job.
    # Without a PR base this test still detects both unlisted and stale sites.
    base_ref = System.get_env("DEPENDENCY_DIRECTION_PR_BASE", "")

    if base_ref != "" do
      {ancestor, status} =
        System.cmd("git", ["merge-base", "HEAD", base_ref], stderr_to_stdout: true)

      assert status == 0, "Could not find the exception list's merge base:\n#{ancestor}"
      ancestor = String.trim(ancestor)
      baseline_path = "test/support/discarded_errors/baseline.tsv"

      {entry, status} =
        System.cmd("git", ["ls-tree", ancestor, "--", baseline_path], stderr_to_stdout: true)

      assert status == 0, "Could not locate the exception list on the merge base:\n#{entry}"

      if entry != "" do
        {contents, status} =
          System.cmd("git", ["show", "#{ancestor}:#{baseline_path}"], stderr_to_stdout: true)

        assert status == 0, "Could not read the exception list on the merge base:\n#{contents}"

        old = contents |> String.split("\n", trim: true) |> length()

        refute Tightbeam.DiscardedErrorCheck.grew?(old, MapSet.size(baseline)),
               "Exception list grew from #{old} to #{MapSet.size(baseline)} entries"
      end
    end
  end

  test "a moved or renamed entry is not growth; an extra entry is" do
    refute Tightbeam.DiscardedErrorCheck.grew?(2, 2)
    refute Tightbeam.DiscardedErrorCheck.grew?(2, 1)
    assert Tightbeam.DiscardedErrorCheck.grew?(2, 3)
  end

  defp format(sites), do: sites |> Enum.sort() |> Enum.map_join("\n", &"  #{&1}")
end
