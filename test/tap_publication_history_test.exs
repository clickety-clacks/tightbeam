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

  @tag :tmp_dir
  test "refuses another commit that renames our formula away", %{tmp_dir: dir} do
    stray = %{
      commit(@stray, [@base], [])
      | "files" => [
          %{
            "filename" => "Formula/old-tightbeam.rb",
            "previous_filename" => "Formula/tightbeam.rb",
            "status" => "renamed"
          }
        ]
    }

    ours = commit(@ours, [@stray], "Formula/tightbeam.rb")
    assert {_, status} = verify(dir, [stray, ours])
    assert status != 0
  end

  @tag :tmp_dir
  test "refuses another commit that changes our formula on a later page", %{tmp_dir: dir} do
    stray = commit(@stray, [@base], "Formula/harklight-agent.rb")
    ours = commit(@ours, [@stray], "Formula/tightbeam.rb")
    pages = [stray, commit(@stray, [@base], "Formula/tightbeam.rb")]

    assert {_, status} = verify(dir, [stray, ours], %{}, %{@stray => pages})
    assert status != 0
  end

  @tag :tmp_dir
  test "refuses another commit at the changed-file listing limit", %{tmp_dir: dir} do
    files = for n <- 1..3000, do: "Formula/other-#{n}.rb"
    stray = commit(@stray, [@base], files)
    ours = commit(@ours, [@stray], "Formula/tightbeam.rb")
    assert {_, status} = verify(dir, [stray, ours])
    assert status != 0
  end

  @tag :tmp_dir
  test "refuses when another commit cannot be read", %{tmp_dir: dir} do
    stray = commit(@stray, [@base], "Formula/harklight-agent.rb")
    ours = commit(@ours, [@stray], "Formula/tightbeam.rb")
    assert {_, status} = verify(dir, [stray, ours], %{}, %{@stray => :missing})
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

  defp verify(dir, commits, overrides \\ %{}, pages \\ %{}) do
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
          "files" => commits |> Enum.flat_map(& &1["files"]) |> Enum.uniq_by(& &1["filename"])
        },
        overrides
      )

    landed = List.last(commits)["sha"]
    repo = "repos/clickety-clacks/homebrew-tap"
    write_fixture(dir, "#{repo}/compare/#{@base}...#{landed}", comparison)

    for commit <- commits do
      path = "#{repo}/commits/#{commit["sha"]}"

      case Map.get(pages, commit["sha"]) do
        :missing -> :ok
        nil -> write_fixture(dir, path, commit)
        list -> write_fixture(dir, path, list, ".pages.json")
      end
    end

    gh = Path.join(dir, "gh")

    File.write!(gh, """
    #!/bin/sh
    [ "$1" = api ] || exit 2
    shift
    pages=
    while [ "${1#--}" != "$1" ]; do pages=1; shift; done
    file="#{dir}/$(printf '%s' "$1" | tr '/.' '__')"
    if [ -f "$file.pages.json" ]; then
      if [ -n "$pages" ]; then cat "$file.pages.json"; else jq '.[0]' "$file.pages.json"; fi
      exit
    fi
    [ -f "$file.json" ] || { echo "no fixture for $1" >&2; exit 1; }
    if [ -n "$pages" ]; then printf '['; cat "$file.json"; printf ']'; else cat "$file.json"; fi
    """)

    File.chmod!(gh, 0o755)

    System.cmd("bash", [@script, @base, landed],
      env: [{"PATH", dir <> ":" <> System.get_env("PATH")}],
      stderr_to_stdout: true
    )
  end

  defp write_fixture(dir, path, body, suffix \\ ".json") do
    name = String.replace(path, ["/", "."], "_") <> suffix
    File.write!(Path.join(dir, name), JSON.encode!(body))
  end
end
