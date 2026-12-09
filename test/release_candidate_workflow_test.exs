defmodule Tightbeam.ReleaseCandidateWorkflowTest do
  use Tightbeam.TestCase, async: false

  @root Path.expand("..", __DIR__)
  @branch_resolver Path.join(@root, "scripts/highest_0_1_branch.sh")
  @script Path.join(@root, "scripts/release_candidate.sh")
  @verifier Path.join(@root, "scripts/verify_release_candidate_manifest.py")
  @stage_verifier Path.join(@root, "scripts/verify_release_candidate_stage.py")
  @tag_validator Path.join(@root, "scripts/validate_release_tag.sh")
  @renderer Path.join(@root, "packaging/release-install/render_release.py")
  @workflow Path.join(@root, ".github/workflows/release-candidate.yml")
  @ci_workflow Path.join(@root, ".github/workflows/ci.yml")
  @publish_workflow Path.join(@root, ".github/workflows/publish-release.yml")

  # Evidence fixture provenance: capture opaque package bytes from the repository's real
  # assembler and toolchain bytes from the same commands used by the workflow. The proof
  # verifier owns paths and hashes, not binary platform introspection, so the one native
  # package is copied into both platform slots to exercise its evidence contract. Assembly
  # runs in an isolated Git archive because packaging/assemble.sh cleans its build tree.
  setup_all do
    capture_root =
      Path.join(
        System.tmp_dir!(),
        "release-candidate-real-evidence-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(capture_root)
    on_exit(fn -> File.rm_rf!(capture_root) end)
    archive = Path.join(capture_root, "source.tar")
    assert {_, 0} = command("git", ["archive", "--format=tar", "-o", archive, "HEAD"], cd: @root)
    assert {_, 0} = command("tar", ["xf", archive, "-C", capture_root])
    File.rm!(archive)
    File.ln_s!(Path.join(@root, "deps"), Path.join(capture_root, "deps"))
    private_target = Path.join(capture_root, "cli/target")
    File.mkdir_p!(private_target)
    assert {:ok, %{type: :directory}} = File.lstat(private_target)
    source_build = source_build_fingerprint()

    {assemble_output, assemble_status} =
      command("sh", ["packaging/assemble.sh"],
        cd: capture_root,
        env: [
          {"LC_ALL", "C"},
          {"CARGO_TARGET_DIR", nil},
          {"CARGO_NET_OFFLINE", "true"}
        ]
      )

    assert source_build_fingerprint() == source_build
    assert assemble_status == 0, assemble_output
    [artifact] = Regex.run(~r/^artifact: (.+)$/m, assemble_output, capture: :all_but_first)
    package = Path.join(capture_root, artifact)
    assert File.regular?(package)

    {:ok,
     real_package: package,
     real_toolchain: toolchain_record!(),
     fixture_provenance: "sh packaging/assemble.sh; elixir --version; rustc --version"}
  end

  test "preparation creates one exact candidate branch and canonical input manifest" do
    fixture = git_fixture!()

    {manifest, 0} =
      command("sh", [@script, "release-candidate/test", fixture.base, fixture.f1, fixture.f2],
        cd: fixture.repo
      )

    assert git!(fixture.repo, ["branch", "--show-current"]) == "release-candidate/test"
    assert git!(fixture.repo, ["rev-parse", "HEAD"]) == fixture.f2
    assert manifest =~ ~s("protected_base_sha":"#{fixture.base}")
    assert manifest =~ ~s("reviewed_feature_shas":["#{fixture.f1}","#{fixture.f2}"])
    assert manifest =~ ~s("source_sha":"#{fixture.f2}")
    assert manifest == String.trim(manifest) <> "\n"
  end

  test "main candidates may select a fetched main ancestor" do
    fixture = git_fixture!()
    git!(fixture.repo, ["push", "origin", "#{fixture.f2}:refs/heads/main"])
    git!(fixture.repo, ["fetch", "origin", "+refs/heads/main:refs/remotes/origin/main"])

    {manifest, 0} =
      command("sh", [@script, "--check", "main", fixture.base, fixture.f1, fixture.f2],
        cd: fixture.repo
      )

    assert manifest =~ ~s("candidate_ref":"refs/heads/main")
    assert manifest =~ ~s("source_sha":"#{fixture.f2}")

    {earlier, 0} =
      command("sh", [@script, "--check", "main", fixture.base, fixture.f1], cd: fixture.repo)

    assert earlier =~ ~s("source_sha":"#{fixture.f1}")
  end

  test "preparation refuses dirty trees before it creates a branch" do
    fixture = git_fixture!()
    File.write!(Path.join(fixture.repo, "untracked"), "dirt")

    {output, status} =
      command("sh", [@script, "release-candidate/dirty", fixture.base, fixture.f1, fixture.f2],
        cd: fixture.repo
      )

    assert status != 0
    assert output =~ "worktree is dirty"
    refute git_ref?(fixture.repo, "refs/heads/release-candidate/dirty")
  end

  test "preparation refuses missing, duplicate, and reordered reviewed SHAs" do
    fixture = git_fixture!()

    cases = [
      [fixture.f2],
      [fixture.f1, fixture.f1, fixture.f2],
      [fixture.f2, fixture.f1]
    ]

    for {features, index} <- Enum.with_index(cases) do
      {output, status} =
        command(
          "sh",
          [@script, "release-candidate/refusal-#{index}", fixture.base | features],
          cd: fixture.repo
        )

      assert status != 0
      assert output =~ ~r/duplicate|missing, reordered, extra, or non-ancestral/
      refute git_ref?(fixture.repo, "refs/heads/release-candidate/refusal-#{index}")
    end
  end

  test "preparation refuses a candidate that is not descended from the protected base" do
    fixture = git_fixture!()
    git!(fixture.repo, ["switch", "--orphan", "unrelated"])
    File.write!(Path.join(fixture.repo, "unrelated"), "unrelated")
    git!(fixture.repo, ["add", "unrelated"])
    git!(fixture.repo, ["commit", "-m", "unrelated"])
    unrelated = git!(fixture.repo, ["rev-parse", "HEAD"])

    {output, status} =
      command("sh", [@script, "--check", "release-candidate/unrelated", fixture.base, unrelated],
        cd: fixture.repo
      )

    assert status != 0
    assert output =~ "is not descended from protected base"
  end

  test "highest maintenance branch sorts 0.1.10 above 0.1.9 numerically" do
    fixture = git_fixture!()
    git!(fixture.repo, ["push", "origin", "#{fixture.f1}:refs/heads/0.1.10"])
    git!(fixture.repo, ["fetch", "origin", "+refs/heads/0.1.*:refs/remotes/origin/0.1.*"])

    assert {"refs/remotes/origin/0.1.10\n", 0} =
             command("sh", [@branch_resolver], cd: fixture.repo)
  end

  test "highest maintenance branch refuses when no numeric 0.1 branch exists" do
    fixture = git_fixture!()
    git!(fixture.repo, ["update-ref", "-d", "refs/remotes/origin/0.1.9"])

    {output, status} = command("sh", [@branch_resolver], cd: fixture.repo)

    assert status != 0

    assert output ==
             "maintenance branch: no remote-tracking branch matches origin/0.1.<number>.\n"
  end

  test "preparation refuses a protected base after origin/0.1.9 advances" do
    fixture = git_fixture!()
    git!(fixture.repo, ["push", "origin", "#{fixture.f1}:refs/heads/0.1.9"])
    git!(fixture.repo, ["fetch", "origin", "0.1.9"])

    {stale_output, stale_status} =
      command(
        "sh",
        [@script, "release-candidate/stale-base", fixture.base, fixture.f1, fixture.f2],
        cd: fixture.repo
      )

    assert stale_status != 0

    assert stale_output ==
             "release candidate: protected base #{fixture.base} is not the fetched refs/remotes/origin/0.1.9 #{fixture.f1}.\n"

    refute git_ref?(fixture.repo, "refs/heads/release-candidate/stale-base")
    refute git_ref?(fixture.remote, "refs/heads/release-candidate/stale-base")
    assert git!(fixture.repo, ["rev-parse", "HEAD"]) == fixture.f2
  end

  test "preparation refuses local and remote candidate branch reuse" do
    fixture = git_fixture!()
    local_branch = "release-candidate/local-reuse"
    remote_branch = "release-candidate/remote-reuse"
    git!(fixture.repo, ["branch", local_branch, fixture.f1])
    git!(fixture.repo, ["push", "origin", "#{fixture.f1}:refs/heads/#{remote_branch}"])

    {local_output, local_status} =
      command("sh", [@script, local_branch, fixture.base, fixture.f1, fixture.f2],
        cd: fixture.repo
      )

    assert local_status != 0
    assert local_output == "release candidate: local branch #{local_branch} already exists.\n"
    assert git!(fixture.repo, ["rev-parse", "refs/heads/#{local_branch}"]) == fixture.f1
    refute git_ref?(fixture.remote, "refs/heads/#{local_branch}")
    assert git!(fixture.repo, ["rev-parse", "HEAD"]) == fixture.f2

    {remote_output, remote_status} =
      command("sh", [@script, remote_branch, fixture.base, fixture.f1, fixture.f2],
        cd: fixture.repo
      )

    assert remote_status != 0
    assert remote_output == "release candidate: remote branch #{remote_branch} already exists.\n"
    refute git_ref?(fixture.repo, "refs/heads/#{remote_branch}")
    assert remote_ref!(fixture.remote, remote_branch) == fixture.f1
    assert git!(fixture.repo, ["rev-parse", "HEAD"]) == fixture.f2
  end

  test "workflow has closed triggers, least permission, exact checkout, and both native platforms" do
    workflow = File.read!(@workflow)

    assert workflow =~ ~s(- "release-candidate/**")
    assert workflow =~ "workflow_dispatch:"
    assert workflow =~ "main or an existing release-candidate/* branch"
    assert workflow =~ ~s(CANDIDATE_SHA" = "$GITHUB_SHA")
    assert workflow =~ "+refs/heads/main:refs/remotes/origin/main"
    refute workflow =~ "tags:"
    assert workflow =~ "permissions:\n  contents: read"
    assert workflow =~ ~s(ref: ${{ needs.metadata.outputs.candidate_sha }})
    assert workflow =~ "test \"$(git rev-parse HEAD)\" = \"$CANDIDATE_SHA\""
    assert workflow =~ ~s(+refs/heads/0.1.*:refs/remotes/origin/0.1.*)
    assert workflow =~ "protected_ref=$(sh scripts/highest_0_1_branch.sh)"
    assert workflow =~ "platform: linux-x86_64"
    assert workflow =~ "platform: darwin-aarch64"
    assert workflow =~ "sh packaging/assemble.sh"

    # The full Darwin test defaults to the hosted runner. Manual dispatch must
    # bind the exact source and workflow head before selecting self-hosted Darwin.
    assert workflow =~ "darwin_test_runner:"
    assert workflow =~ "default: hosted"
    assert workflow =~ "- self-hosted-tb-macos"
    assert workflow =~ "unsupported darwin_test_runner"

    assert workflow =~
             ~s([ "$GITHUB_WORKFLOW_REF" = 'clickety-clacks/tightbeam/.github/workflows/release-candidate.yml@refs/heads/main' ])

    assert workflow =~
             ~s(needs.metadata.outputs.darwin_test_runner == 'self-hosted-tb-macos' && fromJSON('["self-hosted", "tb-macos"]'\))

    assert workflow =~ "|| 'macos-latest' }}"

    ci_workflow = File.read!(@ci_workflow)
    assert ci_workflow =~ ~s(branches: [main, "0.1.*"])

    assert ci_workflow =~
             "if: github.event_name != 'merge_group' && (startsWith(github.ref, 'refs/heads/0.1.') || startsWith(github.ref, 'refs/tags/v'))"

    assert ci_workflow =~
             ~s(sh scripts/validate_release_tag.sh "$GITHUB_REF_NAME" "$GITHUB_SHA")
  end

  test "only exact manual release branch dispatch extends selector and installer jobs" do
    workflow = File.read!(@workflow)
    [_, manual_branch] = String.split(workflow, "manual_branch=false\n", parts: 2)
    [gate, _] = String.split(manual_branch, "manual_branch=true\n", parts: 2)

    assert gate =~ ~s([ "$GITHUB_EVENT_NAME" = workflow_dispatch ])
    assert gate =~ ~s([ "$GITHUB_REF_TYPE" = branch ])
    assert gate =~ "^release-candidate/[A-Za-z0-9._/-]+$"
    assert gate =~ ~s([ "$GITHUB_REF" = "refs/heads/$CANDIDATE_BRANCH" ])
    assert gate =~ ~s([ "$CANDIDATE_SHA" = "$GITHUB_SHA" ])
    assert gate =~ ~s([ "$CANDIDATE_SHA" = "$GITHUB_WORKFLOW_SHA" ])
    assert workflow =~ ~s(elif [ "$manual_branch" = true ]; then)

    stage_gate =
      "if: needs.metadata.outputs.candidate_branch == 'main' || " <>
        "needs.metadata.outputs.manual_branch == 'true'"

    # installer-setup also waits for a successful proof-linux, so it carries the
    # same branch gate inside a longer condition.
    assert length(:binary.matches(workflow, stage_gate)) == 4

    assert workflow =~
             "installer-setup:\n    needs: [metadata, proof-linux]\n    if: ${{ !cancelled() && " <>
               "needs.metadata.result == 'success' && needs.proof-linux.result == 'success' && " <>
               "(needs.metadata.outputs.candidate_branch == 'main' || " <>
               "needs.metadata.outputs.manual_branch == 'true') }}"
  end

  test "manual branch staging binds the exact candidate ref", evidence do
    fixture = proof_fixture!(evidence)
    fixture = Map.put(fixture, :workflow_sha, fixture.f2)
    stage_root = Path.join(fixture.root, "candidate-stage")
    build = git!(fixture.repo, ["rev-list", "--count", fixture.f2])
    tag = "v1.0.0+#{build}"

    record = %{
      "format" => "tightbeam-release-provenance/v1",
      "repository" => "clickety-clacks/tightbeam",
      "tag" => tag,
      "commit" => fixture.f2,
      "candidate_ref" => fixture.expected_ref,
      "protected_base_sha" => fixture.base
    }

    darwin =
      Path.join(fixture.evidence, "packages/darwin-aarch64/tightbeam-1.0.0-darwin-aarch64.tgz")

    record_tar!(fixture, fixture.package, record)
    record_tar!(fixture, darwin, Map.put(record, "protected_base_sha", fixture.f1))
    assert {"", 0} = create_manifest(fixture)
    assert {"", 0} = verify_manifest(fixture)

    assert {default_ref, 1} = stage_command(fixture, stage_root, "create", tag)
    assert default_ref =~ "candidate proof ref does not match"

    wrong_ref = ["--expected-ref", "refs/heads/release-candidate/other"]
    assert {different_ref, 1} = stage_command(fixture, stage_root, "create", tag, wrong_ref)
    assert different_ref =~ "candidate proof ref does not match"

    exact_ref = ["--expected-ref", fixture.expected_ref, "--require-embedded-provenance"]
    assert {wrong_base, 1} = stage_command(fixture, stage_root, "create", tag, exact_ref)
    assert wrong_base =~ "embedded release provenance does not match"

    record_tar!(fixture, darwin, record)
    assert {"", 0} = create_manifest(fixture)
    assert {"", 0} = stage_command(fixture, stage_root, "create", tag, exact_ref)
    assert {"", 0} = stage_command(fixture, stage_root, "verify", tag, exact_ref)

    package_name = "tightbeam-1.0.0-linux-x86_64-#{String.slice(fixture.f2, 0, 7)}.tgz"
    assert File.read!(Path.join(stage_root, package_name)) == File.read!(fixture.package)
  end

  test "publication binds an exact branch proof to the candidate run's own ref", evidence do
    fixture = proof_fixture!(evidence)
    fixture = Map.put(fixture, :workflow_sha, fixture.f2)
    assert {"", 0} = create_manifest(fixture)
    assert {"", 0} = verify_manifest(fixture)

    publish = File.read!(@publish_workflow)
    refute publish =~ ~s(.candidate_ref == "refs/heads/main")
    refute publish =~ "--expected-ref refs/heads/main"
    assert publish =~ ".candidate_ref == $ref"
    assert publish =~ ~s(--expected-ref "$CANDIDATE_REF")

    {output, status} = verify_manifest(%{fixture | expected_ref: "refs/heads/main"})
    assert status != 0
    assert output =~ "candidate_ref mismatch"
  end

  test "branch tag validation requires the exact remote ref and a successful query" do
    fixture = git_fixture!()
    branch_ref = "refs/heads/release-candidate/actual"
    File.mkdir_p!(Path.join(fixture.repo, "cli"))
    File.write!(Path.join(fixture.repo, "cli/Cargo.toml"), "version = \"1.0.0\"\n")
    build = git!(fixture.repo, ["rev-list", "--count", fixture.f2])
    tag = "v1.0.0+#{build}"
    args = [@tag_validator, tag, fixture.f2, "--selected-candidate-branch", branch_ref]

    git!(fixture.repo, ["push", "origin", "#{fixture.f2}:refs/heads/other/#{branch_ref}"])
    assert {_, missing_ref} = command("sh", args, cd: fixture.repo)
    assert missing_ref != 0

    git!(fixture.repo, ["push", "origin", "#{fixture.f1}:#{branch_ref}"])
    assert {wrong_head, 1} = command("sh", args, cd: fixture.repo)
    assert wrong_head =~ "not the exact remote branch head"

    git!(fixture.repo, ["push", "origin", "#{fixture.f2}:#{branch_ref}"])
    assert {"", 0} = command("sh", args, cd: fixture.repo)

    git!(fixture.repo, ["remote", "set-url", "origin", Path.join(fixture.root, "missing.git")])
    assert {_, failed_query} = command("sh", args, cd: fixture.repo)
    assert failed_query != 0
  end

  test "platform proofs follow their own gates and complete proof still requires both" do
    workflow = File.read!(@workflow)
    assert workflow =~ "package:\n    needs: [metadata, test]"
    assert workflow =~ "package-darwin:\n    needs: [metadata, test-darwin]"
    assert workflow =~ "proof-linux:\n    needs: [metadata, package]\n    if: ${{ !cancelled() && needs.metadata.result == 'success' && needs.package.result == 'success' }}"
    assert workflow =~ "proof-darwin:\n    needs: [metadata, package-darwin]"
    assert workflow =~ "proof:\n    needs: [metadata, proof-linux, proof-darwin]"
    assert workflow =~ "release-candidate-proof-${{ needs.metadata.outputs.candidate_sha }}"
    assert workflow =~ ~s(release-tooling/scripts/verify_release_candidate_stage.py" create)
    assert workflow =~ "release-candidate-stage-${{ needs.metadata.outputs.candidate_sha }}"
    assert workflow =~ ~s(--platform "$PROOF_PLATFORM")
    assert workflow =~ "Unsuffixed complete artifacts still require both platform proofs."
  end

  test "platform proof and staging verifier contracts execute" do
    {output, status} =
      command("python3", [Path.join(__DIR__, "release_candidate_platform_test.py")])

    assert status == 0, output
    assert output =~ "OK"
  end

  test "manifest verifier accepts complete exact evidence", evidence do
    fixture = proof_fixture!(evidence)

    assert {"", 0} = create_manifest(fixture)
    assert {"", 0} = verify_manifest(fixture)
    manifest = File.read!(fixture.manifest)
    assert manifest =~ ~s("schema":"tightbeam-release-candidate-proof/v1")
    assert manifest =~ ~s("protected_base_sha":"#{fixture.base}")
    assert manifest =~ ~s("source_sha":"#{fixture.f2}")
    assert manifest =~ ~s("workflow_sha":"#{fixture.workflow_sha}")
    assert manifest =~ ~s("packages":[)
    assert manifest =~ ~s("toolchains":[)
  end

  test "manifest verifier accepts a main candidate", evidence do
    fixture = proof_fixture!(evidence, "main")

    assert {"", 0} = create_manifest(fixture)
    assert {"", 0} = verify_manifest(fixture)
    assert File.read!(fixture.manifest) =~ ~s("candidate_ref":"refs/heads/main")
  end

  test "targeted mode runs only validated Linux selectors and skips Darwin" do
    workflow = File.read!(@workflow)
    assert workflow =~ "options: [ci, full, targeted]"
    assert workflow =~ "targeted_tests:"
    assert workflow =~ ~s(if [ "$TEST_MODE" = full ] || [ "$TEST_MODE" = targeted ]; then)
    assert workflow =~ "targeted_tests applies only to test_mode=targeted main candidates"

    assert workflow =~
             "if: (needs.metadata.outputs.test_mode == 'full' || needs.metadata.outputs.test_mode == 'targeted')"

    assert workflow =~ "scripts/recover_candidate_tests.py targeted-execute"

    # Darwin tests stay full-only, so their package and proofs skip in targeted mode.
    assert workflow =~
             "test-darwin:\n    needs: metadata\n    if: needs.metadata.outputs.test_mode == 'full'"

    assert workflow =~ "--targeted-tests evidence/targeted-tests.json"
  end

  test "a targeted Linux proof records its mode and selectors", evidence do
    fixture = proof_fixture!(evidence, "main")
    fixture = Map.put(fixture, :workflow_sha, fixture.f2)
    selection = Path.join(fixture.evidence, "targeted-tests.json")
    File.write!(selection, ~s({"linux-x86_64":["test/db_observation_test.exs:45"]}\n))

    assert {"", 0} = create_manifest(fixture, "linux-x86_64", ["--targeted-tests", selection])
    assert {"", 0} = verify_manifest(fixture, platform: "linux-x86_64")
    manifest = JSON.decode!(File.read!(fixture.manifest))
    assert manifest["test_mode"] == "targeted"
    assert manifest["targeted_tests"] == %{"linux-x86_64" => ["test/db_observation_test.exs:45"]}

    stage_root = Path.join(fixture.root, "targeted-stage")
    build = git!(fixture.repo, ["rev-list", "--count", fixture.f2])
    platform = ["--platform", "linux-x86_64"]
    assert {"", 0} = stage_command(fixture, stage_root, "create", "v1.0.0+#{build}", platform)

    # A complete proof never carries a targeted selection.
    {_, status} = create_manifest(fixture, "all", ["--targeted-tests", selection])
    assert status != 0
  end

  test "a targeted proof is refused for a release branch or with Darwin selectors", evidence do
    fixture = proof_fixture!(evidence)
    selection = Path.join(fixture.evidence, "targeted-tests.json")
    File.write!(selection, ~s({"linux-x86_64":["test/db_observation_test.exs:45"]}\n))
    {output, status} = create_manifest(fixture, "linux-x86_64", ["--targeted-tests", selection])
    assert status != 0
    assert output =~ "targeted mode must record canonical Linux selectors for a main candidate"

    fixture = proof_fixture!(evidence, "main")
    selection = Path.join(fixture.evidence, "targeted-tests.json")
    File.write!(selection, ~s({"darwin-aarch64":["test/db_observation_test.exs:45"]}\n))
    {_, status} = create_manifest(fixture, "linux-x86_64", ["--targeted-tests", selection])
    assert status != 0
  end

  test "Linux proof stages real package bytes without Darwin evidence", evidence do
    fixture = proof_fixture!(evidence, "main")
    fixture = Map.put(fixture, :workflow_sha, fixture.f2)
    File.rm!(fixture.darwin_toolchain)

    File.rm!(
      Path.join(fixture.evidence, "packages/darwin-aarch64/tightbeam-1.0.0-darwin-aarch64.tgz")
    )

    assert {"", 0} = create_manifest(fixture, "linux-x86_64")
    assert {"", 0} = verify_manifest(fixture, platform: "linux-x86_64")
    manifest = JSON.decode!(File.read!(fixture.manifest))
    assert manifest["platforms"] == ["linux-x86_64"]
    assert Enum.map(manifest["packages"], & &1["platform"]) == ["linux-x86_64"]
    assert Enum.map(manifest["toolchains"], & &1["platform"]) == ["linux-x86_64"]
    stage_root = Path.join(fixture.root, "linux-stage")
    build = git!(fixture.repo, ["rev-list", "--count", fixture.f2])
    tag = "v1.0.0+#{build}"
    platform = ["--platform", "linux-x86_64"]
    assert {"", 0} = stage_command(fixture, stage_root, "create", tag, platform)
    assert {"", 0} = stage_command(fixture, stage_root, "verify", tag, platform)
    [package] = Path.wildcard(Path.join(stage_root, "*.tgz"))
    assert File.read!(package) == File.read!(fixture.package)
    {_, status} = verify_manifest(fixture)
    assert status != 0
  end

  test "main candidate staging preserves the package bytes for install", evidence do
    fixture = proof_fixture!(evidence, "main")
    fixture = Map.put(fixture, :workflow_sha, fixture.f2)
    assert {"", 0} = create_manifest(fixture)
    assert {"", 0} = verify_manifest(fixture)
    stage_root = Path.join(fixture.root, "candidate-stage")
    build = git!(fixture.repo, ["rev-list", "--count", fixture.f2])
    tag = "v1.0.0+#{build}"

    assert {"", 0} = stage_command(fixture, stage_root, "create", tag)
    assert {"", 0} = stage_command(fixture, stage_root, "verify", tag)

    package_name = "tightbeam-1.0.0-linux-x86_64-#{String.slice(fixture.f2, 0, 7)}.tgz"
    assert File.read!(Path.join(stage_root, package_name)) == File.read!(fixture.package)
    provenance = JSON.decode!(File.read!(Path.join(stage_root, "release-provenance.json")))
    assert provenance["workflow"] == provenance["candidate"]["workflow"]
    assert provenance["candidate"]["workflow_sha"] == fixture.f2
    assert provenance["tag"] == tag

    example = Path.join(@root, "packaging/release-install/example-release.json")
    input = JSON.decode!(File.read!(example))
    package_sha = file_sha256(Path.join(stage_root, package_name))

    release =
      Map.merge(input["release"], %{
        "version" => "1.0.0",
        "build" => String.to_integer(build),
        "tag" => tag,
        "source_commit" => fixture.f2,
        "package" => package_name,
        "package_sha256" => package_sha,
        "build_id" => "sha256-#{package_sha}",
        "checksums_sha256" => file_sha256(Path.join(stage_root, "SHA256SUMS")),
        "provenance_sha256" => file_sha256(Path.join(stage_root, "release-provenance.json"))
      })

    input = Map.merge(input, %{"purpose" => "candidate-soak", "release" => release})
    input_path = Path.join(fixture.root, "candidate-install.json")
    output = Path.join(fixture.root, "candidate-install-bundle")
    File.write!(input_path, JSON.encode!(input) <> "\n")

    assert {_, 0} = command("python3", [@renderer, input_path, stage_root, output], cd: @root)
    sheet = File.read!(Path.join(output, "install-sheet.md"))
    assert sheet =~ "unpublished candidate"
    assert sheet =~ "no tag or GitHub Release exists"
    assert sheet =~ "Candidate workflow run 12345"
    assert File.regular?(Path.join(output, "release-candidate-manifest.json"))
    assert File.read!(Path.join(output, package_name)) == File.read!(fixture.package)

    File.write!(Path.join(stage_root, package_name), "changed package bytes")
    {changed, status} = stage_command(fixture, stage_root, "verify", tag)
    assert status != 0
    assert changed =~ "staged candidate package differs from its proof bytes"
  end

  test "required embedded authority binds both exact package bytes before staging", evidence do
    fixture = proof_fixture!(evidence, "main")
    fixture = Map.put(fixture, :workflow_sha, fixture.f2)
    build = git!(fixture.repo, ["rev-list", "--count", fixture.f2])
    tag = "v1.0.0+#{build}"
    stage_root = Path.join(fixture.root, "candidate-stage")
    required = ["--require-embedded-provenance"]

    assert {"", 0} = create_manifest(fixture)
    assert {missing, 1} = stage_command(fixture, stage_root, "create", tag, required)
    assert missing =~ "expected exactly one regular embedded release provenance member"
    refute File.exists?(stage_root)

    record = %{
      "format" => "tightbeam-release-provenance/v1",
      "repository" => "clickety-clacks/tightbeam",
      "tag" => tag,
      "commit" => fixture.f2
    }

    darwin =
      Path.join(fixture.evidence, "packages/darwin-aarch64/tightbeam-1.0.0-darwin-aarch64.tgz")

    # These tiny archives only exercise the embedded metadata verifier. The
    # complete real-package proof and byte-preserving copy are tested separately.
    record_tar!(fixture, fixture.package, record)
    record_tar!(fixture, darwin, Map.put(record, "commit", fixture.f1))
    assert {"", 0} = create_manifest(fixture)
    assert {mismatch, 1} = stage_command(fixture, stage_root, "create", tag, required)
    assert mismatch =~ "embedded release provenance does not match the exact release"
    refute File.exists?(stage_root)

    record_tar!(fixture, darwin, record)
    assert {"", 0} = create_manifest(fixture)
    assert {"", 0} = stage_command(fixture, stage_root, "create", tag, required)
    assert {"", 0} = stage_command(fixture, stage_root, "verify", tag, required)

    for {platform, path} <- [{"darwin-aarch64", darwin}, {"linux-x86_64", fixture.package}] do
      name = "tightbeam-1.0.0-#{platform}-#{String.slice(fixture.f2, 0, 7)}.tgz"
      assert File.read!(Path.join(stage_root, name)) == File.read!(path)
    end
  end

  defp record_tar!(fixture, path, record) do
    staging = Path.join(fixture.root, "embedded-fixture")
    File.mkdir_p!(Path.join(staging, "tightbeam"))
    File.write!(Path.join(staging, "tightbeam/release-provenance.json"), JSON.encode!(record))
    assert {_, 0} = command("tar", ["-czf", path, "tightbeam"], cd: staging)
  end

  test "manifest verifier fails closed on wrong source and package hashes", evidence do
    fixture = proof_fixture!(evidence)
    assert {"", 0} = create_manifest(fixture)

    {wrong_source, wrong_status} =
      verify_manifest(fixture, expected_source_sha: String.duplicate("c", 40))

    assert wrong_status != 0
    assert wrong_source =~ "source_sha mismatch"

    File.write!(fixture.package, "changed package")
    {wrong_hash, hash_status} = verify_manifest(fixture)
    assert hash_status != 0
    assert wrong_hash =~ "hash mismatch"
  end

  test "manifest verifier rejects partial and changed toolchain evidence", evidence do
    fixture = proof_fixture!(evidence)
    File.rm!(fixture.darwin_toolchain)

    {partial, partial_status} = create_manifest(fixture)
    assert partial_status != 0
    assert partial =~ "missing darwin-aarch64 toolchain record"

    File.write!(fixture.darwin_toolchain, evidence.real_toolchain)
    assert {"", 0} = create_manifest(fixture)
    File.write!(fixture.darwin_toolchain, "changed")
    {changed, changed_status} = verify_manifest(fixture)
    assert changed_status != 0
    assert changed =~ "hash mismatch"
  end

  test "manifest verifier binds every toolchain path to its declared platform", evidence do
    fixture = proof_fixture!(evidence)
    assert {"", 0} = create_manifest(fixture)

    mutate_manifest!(fixture.manifest, ["toolchains", "0", "path"], "toolchains/linux-x86_64.txt")

    {output, status} = verify_manifest(fixture)
    assert status != 0
    assert output =~ "toolchain path does not match platform darwin-aarch64"
  end

  defp proof_fixture!(real_evidence) do
    proof_fixture!(real_evidence, "release-candidate/proof")
  end

  defp proof_fixture!(real_evidence, candidate_branch) do
    fixture = git_fixture!()

    if candidate_branch == "main" do
      git!(fixture.repo, ["push", "origin", "#{fixture.f2}:refs/heads/main"])
      git!(fixture.repo, ["fetch", "origin", "+refs/heads/main:refs/remotes/origin/main"])
    end

    git!(fixture.repo, [
      "remote",
      "set-url",
      "origin",
      "git@github.com:clickety-clacks/tightbeam.git"
    ])

    {candidate_input, 0} =
      command(
        "sh",
        [@script, "--check", candidate_branch, fixture.base, fixture.f1, fixture.f2],
        cd: fixture.repo
      )

    evidence = Path.join(fixture.root, "evidence")
    File.mkdir_p!(Path.join(evidence, "packages/darwin-aarch64"))
    File.mkdir_p!(Path.join(evidence, "packages/linux-x86_64"))
    File.mkdir_p!(Path.join(evidence, "toolchains"))
    input = Path.join(evidence, "candidate-input.json")
    File.write!(input, candidate_input)

    darwin_package =
      Path.join(evidence, "packages/darwin-aarch64/tightbeam-1.0.0-darwin-aarch64.tgz")

    linux_package = Path.join(evidence, "packages/linux-x86_64/tightbeam-1.0.0-linux-x86_64.tgz")
    File.cp!(real_evidence.real_package, darwin_package)
    File.cp!(real_evidence.real_package, linux_package)
    darwin_toolchain = Path.join(evidence, "toolchains/darwin-aarch64.txt")
    linux_toolchain = Path.join(evidence, "toolchains/linux-x86_64.txt")
    File.write!(darwin_toolchain, real_evidence.real_toolchain)
    File.write!(linux_toolchain, real_evidence.real_toolchain)
    File.write!(Path.join(evidence, "fixture-provenance.txt"), real_evidence.fixture_provenance)

    Map.merge(fixture, %{
      candidate_input: input,
      darwin_toolchain: darwin_toolchain,
      evidence: evidence,
      manifest: Path.join(evidence, "release-candidate-manifest.json"),
      package: linux_package,
      workflow_sha: String.duplicate("a", 40),
      expected_ref: "refs/heads/#{candidate_branch}"
    })
  end

  defp create_manifest(fixture, platform \\ "all", extra \\ []) do
    command("python3", [
      @verifier,
      "create",
      "--platform",
      platform,
      "--candidate-input",
      fixture.candidate_input,
      "--evidence-root",
      fixture.evidence,
      "--workflow-sha",
      fixture.workflow_sha,
      "--run-id",
      "12345",
      "--output",
      fixture.manifest
      | extra
    ])
  end

  defp verify_manifest(fixture, options \\ []) do
    source = Keyword.get(options, :expected_source_sha, fixture.f2)
    platform = Keyword.get(options, :platform, "all")

    command("python3", [
      @verifier,
      "verify",
      "--platform",
      platform,
      "--manifest",
      fixture.manifest,
      "--evidence-root",
      fixture.evidence,
      "--repository-root",
      fixture.repo,
      "--expected-repository",
      "clickety-clacks/tightbeam",
      "--expected-ref",
      fixture.expected_ref,
      "--expected-source-sha",
      source,
      "--expected-workflow-sha",
      fixture.workflow_sha
    ])
  end

  defp stage_command(fixture, stage_root, operation, tag, extra \\ []) do
    command(
      "python3",
      [
        @stage_verifier,
        operation,
        "--proof-manifest",
        fixture.manifest,
        "--evidence-root",
        fixture.evidence,
        "--stage-root",
        stage_root,
        "--repository-root",
        fixture.repo,
        "--repository",
        "clickety-clacks/tightbeam",
        "--server-url",
        "https://github.com",
        "--run-id",
        "12345",
        "--source-sha",
        fixture.f2,
        "--workflow-sha",
        fixture.workflow_sha,
        "--release-tag",
        tag,
        "--version",
        "1.0.0"
      ] ++ extra,
      cd: fixture.repo
    )
  end

  defp file_sha256(path) do
    path |> File.read!() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
  end

  defp git_fixture! do
    root = Path.join(System.tmp_dir!(), "release-candidate-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    remote = Path.join(root, "origin.git")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf!(root) end)
    git!(repo, ["init", "-b", "0.1.9"])
    git!(repo, ["config", "user.name", "Release Test"])
    git!(repo, ["config", "user.email", "release@test.invalid"])
    File.write!(Path.join(repo, "content"), "base\n")
    git!(repo, ["add", "content"])
    git!(repo, ["commit", "-m", "base"])
    base = git!(repo, ["rev-parse", "HEAD"])
    File.mkdir_p!(remote)
    git!(remote, ["init", "--bare"])
    git!(repo, ["remote", "add", "origin", remote])
    git!(repo, ["push", "-u", "origin", "0.1.9"])
    File.write!(Path.join(repo, "content"), "feature one\n", [:append])
    git!(repo, ["commit", "-am", "feature one"])
    f1 = git!(repo, ["rev-parse", "HEAD"])
    File.write!(Path.join(repo, "content"), "feature two\n", [:append])
    git!(repo, ["commit", "-am", "feature two"])
    f2 = git!(repo, ["rev-parse", "HEAD"])
    %{base: base, f1: f1, f2: f2, remote: remote, repo: repo, root: root}
  end

  defp git!(directory, arguments) do
    {output, status} = command("git", arguments, cd: directory)
    assert status == 0, "git #{Enum.join(arguments, " ")} failed:\n#{output}"
    String.trim(output)
  end

  defp git_ref?(directory, ref) do
    {_output, status} = command("git", ["show-ref", "--verify", "--quiet", ref], cd: directory)
    status == 0
  end

  defp remote_ref!(remote, branch) do
    output = git!(remote, ["rev-parse", "refs/heads/#{branch}"])
    String.trim(output)
  end

  defp source_build_fingerprint do
    target = Path.join(@root, "cli/target/release")

    ([Path.join(target, "tightbeam"), Path.join(target, "tightbeam.d")] ++
       Path.wildcard(Path.join(target, ".fingerprint/tightbeam-*/*")))
    |> Enum.sort()
    |> Map.new(fn path ->
      value =
        case File.read(path) do
          {:ok, bytes} -> {:sha256, :crypto.hash(:sha256, bytes)}
          {:error, :enoent} -> :absent
        end

      {path, value}
    end)
  end

  defp command(executable, arguments, options \\ []) do
    command_options =
      Keyword.merge([stderr_to_stdout: true, env: [{"LC_ALL", "C"}]], options)

    System.cmd(executable, arguments, command_options)
  end

  defp toolchain_record! do
    assert {elixir, 0} = command("elixir", ["--version"])
    assert {rust, 0} = command("rustc", ["--version"])
    elixir <> rust
  end

  defp mutate_manifest!(manifest, path, value) do
    script = """
    import json
    import sys

    manifest, *parts, value = sys.argv[1:]
    with open(manifest, encoding="utf-8") as stream:
        data = json.load(stream)
    target = data
    for part in parts[:-1]:
        target = target[int(part)] if isinstance(target, list) else target[part]
    key = parts[-1]
    if isinstance(target, list):
        target[int(key)] = value
    else:
        target[key] = value
    with open(manifest, "w", encoding="utf-8") as stream:
        stream.write(json.dumps(data, sort_keys=True, separators=(",", ":")) + "\\n")
    """

    assert {"", 0} = command("python3", ["-c", script, manifest | path] ++ [value])
  end
end
