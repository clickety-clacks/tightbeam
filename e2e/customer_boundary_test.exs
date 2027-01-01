# Check A runs against the built package and a copy with planted defects.
# Promotion keeps installer verification and exact approval/soak without Check B.

defmodule Tightbeam.E2E.CustomerBoundaryTest do
  use Tightbeam.E2E.Case, area: "customer-boundary", legs: :none

  alias Tightbeam.E2E

  @moduletag timeout: 60 * 60_000

  @repo_root Path.expand("..", __DIR__)
  # Added to a shipped guidance file, then rewritten.
  @org_sentence "ask Plover on the ops box"
  @org_passage "Before changing this, #{@org_sentence} and run `tightbeam plover-sync --fleet`."
  @rewritten "Before changing this, ask whoever runs your installation."
  # Added to a shipped skill, then allowlisted.
  @record_id "wi_5a5a5a5a"
  @team_sentence "kept by the Plover team"
  @record_passage "History for this rule is in #{@record_id}, #{@team_sentence}."

  test "an organization passage stops the package; a rewrite or exact approval clears it" do
    config = E2E.config()
    package = config.package
    work = scratch()
    empty = allowlist!(work, "empty", [])

    # The package as built goes through, and the report names its exact bytes.
    a_built = check_a!(work, "as-built-A", package.tarball, empty)

    assert a_built.code == 0,
           "Check A blocked the package as built:\n#{findings(a_built.report)}#{a_built.out}"

    assert_identity!(a_built.report, package.sha256, "archive", package.commit)

    # A copy of it with an organization's passages in two shipped files.
    copy = Path.join(work, "planted/tightbeam")
    File.mkdir_p!(Path.dirname(copy))
    {_, 0} = System.cmd("cp", ["-a", package.dir, copy])

    guidance = shipped!(copy, "**/lib/tightbeam-*/priv/guidance/*.md")
    skill = shipped!(copy, "**/lib/tightbeam-*/priv/skills/*/SKILL.md")
    append!(guidance, @org_passage)
    append!(skill, @record_passage)
    g = Path.relative_to(guidance, copy)
    s = Path.relative_to(skill, copy)
    # Check A reads both files in the package as built.
    assert g in a_built.report["files_read"] and s in a_built.report["files_read"]

    # Entries that must not clear: a partial quote, and the right quote for the wrong file.
    near_misses =
      allowlist!(work, "near-misses", [
        entry(s, "wi_5a5a"),
        entry(g, @record_id),
        entry(s, "the Plover team"),
        entry(g, @team_sentence)
      ])

    a = check_a!(work, "planted-A", copy, near_misses)
    assert a.code == 1, "Check A did not stop the planted package:\n#{a.out}"
    assert a.report["clean"] == false
    command = blocking!(a.report, g, &String.contains?(&1, "plover-sync"))
    record = blocking!(a.report, s, &(&1 == @record_id))
    assert_identity!(a.report, nil, "unpacked-tree", package.commit)

    # The release owner rewrites one passage and gets the other approved exactly.
    rewrite!(guidance, @org_passage, @rewritten)

    approved =
      allowlist!(work, "approved", [
        entry(s, record["quote"])
      ])

    a = check_a!(work, "cleared-A", copy, approved)

    assert a.code == 0,
           "Check A still blocks after the rewrite and approval:\n#{findings(a.report)}#{a.out}"

    assert a.report["clean"] == true

    refute Enum.any?(a.report["findings"], &(&1["file"] == g)),
           "rewritten passage still reported: #{command["quote"]}"

    assert [%{"allowlisted" => true, "approval" => %{"approved_by" => _}}] =
             Enum.filter(a.report["findings"], &(&1["file"] == s))
  end

  test "promotion needs no reader input and retains exact install approval and healthy soak" do
    workflow = File.read!(Path.join(@repo_root, ".github/workflows/publish-release.yml"))
    candidate = File.read!(Path.join(@repo_root, ".github/workflows/release-candidate.yml"))

    refute workflow =~ "customer_reader_report"
    refute workflow =~ "verify-customer-reader"
    assert workflow =~ "  promote:\n    needs: [verify-installers]"

    # Each native proof still requires Check A on the candidate archive.
    assert candidate =~ "python3 scripts/check_customer_references.py"
    assert candidate =~ "candidate/packages/"

    for platform <- ["linux", "darwin"] do
      assert candidate =~ "needs.customer-boundary-#{platform}.result == 'success'"
    end

    # Exercise the actual workflow shell gate without dispatching publication.
    # No reader report or model credential is supplied, including for +9121.
    [_, gate] = Regex.run(~r/(\[\[ "\$APPROVED_SHA".*?^          \})/ms, workflow)
    sha = String.duplicate("a", 40)
    other = String.duplicate("b", 40)
    base = [
      {"CANDIDATE_SHA", sha},
      {"APPROVED_SHA", sha},
      {"SOAKED_SHA", sha},
      {"SOAK_OUTCOME", "healthy"},
      {"RELEASE_TAG", "v0.1.17+9121"}
    ]

    {out, code} = System.cmd("bash", ["-e", "-c", gate], env: base, stderr_to_stdout: true)
    assert code == 0, "approved exact candidate was refused: #{out}"

    for change <- [
          [{"APPROVED_SHA", other}],
          [{"SOAKED_SHA", other}],
          [{"SOAK_OUTCOME", "failed"}],
          [{"APPROVED_SHA", ""}]
        ] do
      {out, code} =
        System.cmd("bash", ["-e", "-c", gate],
          env: Enum.to_list(Map.merge(Map.new(base), Map.new(change))),
          stderr_to_stdout: true
        )

      assert code == 1
      assert out =~ "promotion requires install approval and a healthy production soak"
    end
  end

  defp check_a!(work, name, package, allowlist) do
    output = Path.join(work, name <> ".json")

    args =
      [
        Path.join(@repo_root, "scripts/check_customer_references.py"),
        package,
        "--output",
        output,
        "--allowlist",
        allowlist
      ] ++ source_commit()

    run!(output, args, [])
  end

  # A package without build metadata names its commit through the harness.
  defp source_commit do
    case E2E.config().package.commit do
      nil -> []
      commit -> ["--source-commit", commit]
    end
  end

  defp run!(output, args, env) do
    {out, code} =
      System.cmd("python3", args, stderr_to_stdout: true, env: env, cd: Path.dirname(output))

    assert File.regular?(output), "the check wrote no report (exit #{code}):\n#{out}"
    %{code: code, out: out, output: output, report: JSON.decode!(File.read!(output))}
  end

  defp assert_identity!(report, sha256, kind, commit) do
    assert report["digest_kind"] == kind
    assert is_binary(report["package_sha256"]) and byte_size(report["package_sha256"]) == 64
    if sha256, do: assert(report["package_sha256"] == sha256)
    if commit, do: assert(report["source_commit"] == commit)
  end

  defp blocking!(report, file, quote?) do
    case Enum.find(report["findings"], &(&1["file"] == file and quote?.(&1["quote"]))) do
      nil ->
        flunk("Check #{report["check"]} reported no finding in #{file}:\n#{findings(report)}")

      finding ->
        assert finding["allowlisted"] == false,
               "a near-miss allowlist entry cleared #{inspect(finding["quote"])} in #{file}"

        finding
    end
  end

  defp findings(%{"findings" => rows, "errors" => errors}) do
    Enum.map_join(rows, "", &"  #{&1["file"]}: #{inspect(&1["quote"])} (#{&1["reason"]})\n") <>
      Enum.map_join(List.wrap(errors), "", &"  error: #{inspect(&1)}\n")
  end

  defp findings(_), do: ""

  defp entry(file, quote) do
    %{
      "file" => file,
      "quote" => quote,
      "reason" => "journey approval",
      "approved_by" => "release owner"
    }
  end

  defp allowlist!(work, name, entries) do
    path = Path.join(work, "allowlist-#{name}.json")
    File.write!(path, JSON.encode!(%{"policy" => "journey fixture", "entries" => entries}))
    path
  end

  defp shipped!(root, pattern) do
    case Path.wildcard(Path.join(root, pattern)) |> Enum.sort() do
      [path | _] -> path
      [] -> flunk("the package ships no #{pattern}")
    end
  end

  defp append!(path, passage), do: File.write!(path, File.read!(path) <> "\n" <> passage <> "\n")

  defp rewrite!(path, from, to) do
    text = File.read!(path)
    assert String.contains?(text, from)
    File.write!(path, String.replace(text, from, to))
  end

  defp scratch do
    dir =
      Path.join(E2E.config().run_root, "customer-boundary-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
