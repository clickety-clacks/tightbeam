# The customer-boundary area: the release owner's two checks on a built package,
# as docs/RELEASE_TRAIN.md describes them. Check A
# (scripts/check_customer_references.py) resolves what the package's shipped
# text mentions and catches internal record identifiers; Check B
# (scripts/check_customer_reader.py) has a context-blank reader flag passages a
# customer could not follow because they are about the author's organization.
#
# The package under test, as built, must pass both. A copy of it with two such
# passages added must be stopped by both. An allowlist entry quoting only part
# of a passage, or approving it for a different file, must not clear it. After
# one passage is rewritten and the other gets an exact allowlist entry, the
# same copy must pass.
#
# Publishing (scripts/verify_customer_reader_report.py, the
# verify-customer-reader job of publish-release.yml): the as-built Check B
# report, combined for promotion, must pass against a sealed payload holding
# exactly that package. The same report must be refused against a payload whose
# package bytes differ, and a report for the package with an open finding must
# be refused. CI holds no model credential, so Check B's reader is the
# stand-in in e2e/customer-reader-stand-in.py, given through the check's own
# --reader-command. Check A reads public links, so the host needs the network.

defmodule Tightbeam.E2E.CustomerBoundaryTest do
  use Tightbeam.E2E.Case, area: "customer-boundary", legs: :none

  alias Tightbeam.E2E

  @moduletag timeout: 60 * 60_000
  @moduletag stands_in: "Check B's reader model"

  @repo_root Path.expand("..", __DIR__)
  @stand_in Path.join(__DIR__, "customer-reader-stand-in.py")
  # Synthetic organization-only terms for the reader's blankness question.
  @blank_terms ~s(["Plover"])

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

    # The package as built goes through, and each report names its exact bytes.
    a_built = check_a!(work, "as-built-A", package.tarball, empty)

    assert a_built.code == 0,
           "Check A blocked the package as built:\n#{findings(a_built.report)}#{a_built.out}"

    assert_identity!(a_built.report, package.sha256, "archive", package.commit)

    b = check_b!(work, "as-built-B", package.tarball, empty)
    assert b.code == 0, "Check B blocked the package as built:\n#{findings(b.report)}#{b.out}"
    assert_identity!(b.report, package.sha256, "archive", package.commit)
    assert b.report["blankness_passed"] == true

    # Publishing: a report that matches the exact sealed package is accepted.
    tag = package.tag || "v#{package.version}+0"
    commit = b.report["source_commit"]
    name = Path.basename(package.tarball)
    sealed = payload!(work, "sealed", name, File.read!(package.tarball))
    combined = combine!(work, "as-built", tag, [b])
    gate = verify!(work, "matching", sealed, combined, tag, commit, empty)
    assert gate.code == 0, "the publish gate refused the matching report:\n#{gate.out}"

    # The same report against a payload holding other bytes under that name is refused.
    other = payload!(work, "other", name, File.read!(package.tarball) <> "\n")
    gate = verify!(work, "other-package", other, combined, tag, commit, empty)
    assert gate.code == 1, "the publish gate accepted a report for another package:\n#{gate.out}"
    assert gate.out =~ "does not identify the sealed bytes"

    # A report for the exact package with an open finding is refused.
    shipped_line = real_passage!(package.dir)
    b = check_b!(work, "open-finding-B", package.tarball, empty, [shipped_line])
    assert b.code == 1, "Check B did not flag the stand-in's passage:\n#{b.out}"
    assert Enum.any?(b.report["findings"], &(&1["quote"] == shipped_line))
    combined = combine!(work, "open-finding", tag, [b])
    gate = verify!(work, "open-finding", sealed, combined, tag, commit, empty)
    assert gate.code == 1, "the publish gate accepted a report with an open finding:\n#{gate.out}"
    assert gate.out =~ "open findings" and gate.out =~ shipped_line

    # A reader response rejected for an inexact quote stays blocking after a clean retry.
    guidance_file = shipped!(package.dir, "**/lib/tightbeam-*/priv/guidance/*.md")
    guidance_name = Path.relative_to(guidance_file, package.dir)
    inexact = "a passage the file does not contain"
    once = ["--inexact-once", Path.join(work, "inexact-once"), guidance_name, inexact]
    b = check_b!(work, "inexact-retry-B", package.tarball, empty, once)
    assert b.code == 1, "Check B passed after a clean retry dropped a rejected finding:\n#{b.out}"
    assert b.report["clean"] == false

    assert Enum.any?(
             b.report["findings"],
             &(&1["file"] == guidance_name and &1["quote"] == inexact and
                 &1["quote_exact"] == false)
           ),
           "the rejected finding is missing from the report:\n#{findings(b.report)}"

    assert Enum.any?(b.report["calls"], &(&1["file"] == guidance_name and &1["recovered"])),
           "the retry did not run:\n#{b.out}"

    # At the publish gate that retained finding is refused without an approval.
    combined = combine!(work, "inexact-retry", tag, [b])
    gate = verify!(work, "inexact-unapproved", sealed, combined, tag, commit, empty)

    assert gate.code == 1,
           "the publish gate accepted an unapproved retained finding:\n#{gate.out}"

    assert gate.out =~ "open findings" and gate.out =~ inexact

    # With an exact file-and-quote entry, Check B run again reports clean, and
    # the publish gate accepts that report.
    exact = allowlist!(work, "inexact-approved", [entry(guidance_name, inexact)])
    once = ["--inexact-once", Path.join(work, "inexact-once-approved"), guidance_name, inexact]
    b = check_b!(work, "inexact-approved-B", package.tarball, exact, once)
    assert b.code == 0, "Check B still blocks an exactly approved finding:\n#{findings(b.report)}"
    assert b.report["clean"] == true

    assert [%{"allowlisted" => true}] =
             Enum.filter(b.report["findings"], &(&1["quote"] == inexact))

    combined = combine!(work, "inexact-approved", tag, [b])
    gate = verify!(work, "inexact-approved", sealed, combined, tag, commit, exact)
    assert gate.code == 0, "the publish gate refused a clean Check B report:\n#{gate.out}"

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

    b = check_b!(work, "planted-B", copy, near_misses)
    assert b.code == 1, "Check B did not stop the planted package:\n#{b.out}"
    assert b.report["clean"] == false
    blocking!(b.report, g, &(&1 == @org_sentence))
    team = blocking!(b.report, s, &(&1 == @team_sentence))

    # The release owner rewrites one passage and gets the other approved exactly.
    rewrite!(guidance, @org_passage, @rewritten)

    approved =
      allowlist!(work, "approved", [
        entry(s, record["quote"]),
        entry(s, team["quote"])
      ])

    a = check_a!(work, "cleared-A", copy, approved)

    assert a.code == 0,
           "Check A still blocks after the rewrite and approval:\n#{findings(a.report)}#{a.out}"

    assert a.report["clean"] == true

    refute Enum.any?(a.report["findings"], &(&1["file"] == g)),
           "rewritten passage still reported: #{command["quote"]}"

    assert [%{"allowlisted" => true, "approval" => %{"approved_by" => _}}] =
             Enum.filter(a.report["findings"], &(&1["file"] == s))

    b = check_b!(work, "cleared-B", copy, approved)

    assert b.code == 0,
           "Check B still blocks after the rewrite and approval:\n#{findings(b.report)}#{b.out}"

    assert b.report["clean"] == true
    refute Enum.any?(b.report["findings"], &(&1["file"] == g))
    assert [%{"allowlisted" => true}] = Enum.filter(b.report["findings"], &(&1["file"] == s))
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

  defp check_b!(work, name, package, allowlist, passages \\ [@org_sentence, @team_sentence]) do
    output = Path.join(work, name <> ".json")

    reader =
      Enum.map_join(["python3", @stand_in | passages], " ", &shell_quote/1)

    args =
      [
        Path.join(@repo_root, "scripts/check_customer_reader.py"),
        package,
        "--readme",
        Path.join(@repo_root, "README.md"),
        "--output",
        output,
        "--allowlist",
        allowlist,
        "--reader-command",
        reader,
        "--model",
        "customer-reader-stand-in"
      ] ++ source_commit()

    run!(output, args, [
      {"CUSTOMER_READER_BLANK_TERMS", @blank_terms},
      {"CUSTOMER_READER_COMMAND", nil}
    ])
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
    %{code: code, out: out, output: output, report: Jason.decode!(File.read!(output))}
  end

  # A sealed promotion payload as publish-release.yml downloads it: the native
  # package under release/ with its SHA256SUMS line.
  defp payload!(work, name, file, bytes) do
    release = Path.join([work, "payload-" <> name, "release"])
    File.mkdir_p!(release)
    File.write!(Path.join(release, file), bytes)
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    File.write!(Path.join(release, "SHA256SUMS"), "#{sha}  #{file}\n")
    Path.dirname(release)
  end

  defp combine!(work, name, tag, readings) do
    output = Path.join(work, "promotion-#{name}.json")
    inputs = Enum.map(readings, & &1.output)

    {out, code} =
      System.cmd(
        "python3",
        [gate_script(), "combine", "--tag", tag, "--output", output | inputs],
        stderr_to_stdout: true
      )

    assert code == 0, "combine failed:\n#{out}"
    output
  end

  # The report goes by URL with its SHA-256, the dispatch route for a report too
  # large for a workflow input; a file URL stands in for the evidence location.
  defp verify!(work, name, payload, report, tag, commit, allowlist) do
    sha = :crypto.hash(:sha256, File.read!(report)) |> Base.encode16(case: :lower)

    args = [
      gate_script(),
      "verify",
      "--payload",
      payload,
      "--tag",
      tag,
      "--source-commit",
      commit,
      "--report-url",
      "file://" <> report,
      "--report-sha256",
      sha,
      "--allowlist",
      allowlist,
      "--output",
      Path.join(work, "gate-#{name}.json")
    ]

    {out, code} = System.cmd("python3", args, stderr_to_stdout: true)
    %{code: code, out: out}
  end

  defp gate_script, do: Path.join(@repo_root, "scripts/verify_customer_reader_report.py")

  # A line the package really ships, for the stand-in reader to flag.
  defp real_passage!(dir) do
    file = shipped!(dir, "**/lib/tightbeam-*/priv/guidance/*.md")

    File.read!(file)
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(String.length(&1) > 30 and not String.contains?(&1, "'")))
    |> case do
      nil -> flunk("no shipped line in #{file} for the stand-in to flag")
      line -> line
    end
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
    File.write!(path, Jason.encode!(%{"policy" => "journey fixture", "entries" => entries}))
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

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp scratch do
    dir =
      Path.join(E2E.config().run_root, "customer-boundary-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
