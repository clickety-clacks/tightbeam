defmodule Tightbeam.TapPublicationHistoryTest do
  use ExUnit.Case, async: true

  @script Path.expand("../packaging/verify-tap-publication-history.sh", __DIR__)

  # Recorded from the public tap: the sealed base, then another product's
  # formula pull request (topic commit and its merge) landing on main.
  @base "85f465aa6fce2e324b5b3014000faddc3142d613"
  @other_topic "eef7a3e58c65a202b959fdc43e48ed33e33e30ed"
  @other_merge "0cd05aceb0c4d1405179237f43a7d1992b043431"
  @ours String.duplicate("a", 40)
  @our_topic String.duplicate("b", 40)
  @stray String.duplicate("c", 40)

  @tag :tmp_dir
  test "accepts our formula commit directly on the sealed base", %{tmp_dir: dir} do
    ours = commit(@ours, [@base], "Formula/tightbeam.rb")
    assert {_, 0} = verify(dir, [ours])
  end

  @tag :tmp_dir
  test "accepts our merged formula topic on the sealed base", %{tmp_dir: dir} do
    topic = commit(@our_topic, [@base], "Formula/tightbeam.rb")
    ours = commit(@ours, [@base, @our_topic], "Formula/tightbeam.rb")
    assert {_, 0} = verify(dir, [topic, ours])
  end

  @tag :tmp_dir
  test "accepts another formula landing before our commit", %{tmp_dir: dir} do
    ours = commit(@ours, [@other_merge], "Formula/tightbeam.rb")
    assert {_, 0} = verify(dir, other_formula() ++ [ours])
  end

  @tag :tmp_dir
  test "accepts our merged topic after another formula landed", %{tmp_dir: dir} do
    for topic_parent <- [@base, @other_merge] do
      topic = commit(@our_topic, [topic_parent], "Formula/tightbeam.rb")
      ours = commit(@ours, [@other_merge, @our_topic], "Formula/tightbeam.rb")
      assert {_, 0} = verify(dir, other_formula() ++ [topic, ours])
    end
  end

  @tag :tmp_dir
  test "refuses another commit that changes our formula", %{tmp_dir: dir} do
    stray = commit(@stray, [@base], "Formula/tightbeam.rb")
    ours = commit(@ours, [@stray], "Formula/tightbeam.rb")
    assert {_, status} = verify(dir, [stray, ours])
    assert status != 0
  end

  @tag :tmp_dir
  test "refuses a landed commit whose base is not an ancestor", %{tmp_dir: dir} do
    ours = commit(@ours, [@stray], "Formula/tightbeam.rb")
    assert {_, status} = verify(dir, [ours], %{"status" => "diverged", "behind_by" => 1})
    assert status != 0
  end

  @tag :tmp_dir
  test "refuses a landed commit that changes another formula too", %{tmp_dir: dir} do
    ours =
      commit(@ours, [@other_merge], ["Formula/tightbeam.rb", "Formula/harklight-agent.rb"])

    assert {_, status} = verify(dir, other_formula() ++ [ours])
    assert status != 0
  end

  defp other_formula do
    [
      commit(@other_topic, [@base], "Formula/harklight-agent.rb"),
      commit(@other_merge, [@base, @other_topic], "Formula/harklight-agent.rb")
    ]
  end

  defp commit(sha, parents, files) do
    %{
      "sha" => sha,
      "parents" => Enum.map(parents, &%{"sha" => &1}),
      "files" => files |> List.wrap() |> Enum.map(&%{"filename" => &1, "status" => "modified"})
    }
  end

  defp verify(dir, commits, overrides \\ %{}) do
    count = length(commits)

    comparison =
      Map.merge(
        %{
          "status" => "ahead",
          "ahead_by" => count,
          "behind_by" => 0,
          "total_commits" => count,
          "base_commit" => %{"sha" => @base},
          "merge_base_commit" => %{"sha" => @base},
          "commits" => Enum.map(commits, &Map.delete(&1, "files")),
          "files" =>
            commits |> Enum.flat_map(& &1["files"]) |> Enum.uniq_by(& &1["filename"])
        },
        overrides
      )

    landed = List.last(commits)["sha"]
    repo = "repos/clickety-clacks/homebrew-tap"
    write_fixture(dir, "#{repo}/compare/#{@base}...#{landed}", comparison)
    Enum.each(commits, &write_fixture(dir, "#{repo}/commits/#{&1["sha"]}", &1))

    gh = Path.join(dir, "gh")

    File.write!(gh, """
    #!/bin/sh
    [ "$1" = api ] || exit 2
    file="#{dir}/$(printf '%s' "$2" | tr '/.' '__').json"
    [ -f "$file" ] || { echo "no fixture for $2" >&2; exit 1; }
    cat "$file"
    """)

    File.chmod!(gh, 0o755)

    System.cmd("bash", [@script, @base, landed],
      env: [{"PATH", dir <> ":" <> System.get_env("PATH")}],
      stderr_to_stdout: true
    )
  end

  defp write_fixture(dir, path, body) do
    name = String.replace(path, ["/", "."], "_") <> ".json"
    File.write!(Path.join(dir, name), JSON.encode!(body))
  end
end
