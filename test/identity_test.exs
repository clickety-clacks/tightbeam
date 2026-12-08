defmodule Tightbeam.IdentityTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureLog

  alias Tightbeam.Identity
  alias Tightbeam.Identity.Provenance

  setup do
    base = Path.join(System.tmp_dir!(), "tb-identity-#{System.unique_integer([:positive])}")
    source = Path.join(base, "source")
    runtime = Path.join(base, "runtime")
    seed = Path.join(base, "seed")
    product_guidance = Path.join(base, "product-guidance")
    write_source!(source, "role-v1", "skill-v1")
    File.cp_r!(Application.app_dir(:tightbeam, "priv/seed"), seed)
    File.cp_r!(Application.app_dir(:tightbeam, "priv/guidance"), product_guidance)
    previous = Application.get_env(:tightbeam, :identity_source_dir)
    previous_seed = Application.get_env(:tightbeam, :identity_seed_dir)

    previous_product_guidance =
      Application.get_env(:tightbeam, :identity_product_guidance_dir)

    Application.put_env(:tightbeam, :identity_source_dir, source)
    Application.put_env(:tightbeam, :identity_seed_dir, seed)
    Application.put_env(:tightbeam, :identity_product_guidance_dir, product_guidance)

    on_exit(fn ->
      if previous do
        Application.put_env(:tightbeam, :identity_source_dir, previous)
      else
        Application.delete_env(:tightbeam, :identity_source_dir)
      end

      if previous_seed do
        Application.put_env(:tightbeam, :identity_seed_dir, previous_seed)
      else
        Application.delete_env(:tightbeam, :identity_seed_dir)
      end

      if previous_product_guidance do
        Application.put_env(:tightbeam, :identity_product_guidance_dir, previous_product_guidance)
      else
        Application.delete_env(:tightbeam, :identity_product_guidance_dir)
      end

      File.rm_rf!(base)
    end)

    %{base: runtime, root: base, source: source, seed: seed, product_guidance: product_guidance}
  end

  test "identity writes start no Git maintenance even when the caller requests it", ctx do
    trace = Path.join(ctx.root, "git-trace.jsonl")
    control_trace = Path.join(ctx.root, "git-control-trace.jsonl")
    System.put_env("GIT_TRACE2_EVENT", trace)

    # The caller's own Git config asks for automatic, background-capable
    # maintenance. Identity writes must not start any, on any Git version.
    config = [
      {"maintenance.auto", "true"},
      {"maintenance.autoDetach", "true"},
      {"gc.autoDetach", "true"},
      {"maintenance.gc.enabled", "true"},
      {"gc.auto", "1"}
    ]

    index = String.to_integer(System.get_env("GIT_CONFIG_COUNT", "0"))
    System.put_env("GIT_CONFIG_COUNT", Integer.to_string(index + length(config)))

    for {{key, value}, offset} <- Enum.with_index(config, index) do
      System.put_env("GIT_CONFIG_KEY_#{offset}", key)
      System.put_env("GIT_CONFIG_VALUE_#{offset}", value)
    end

    # Control: this environment really makes this Git run a repack after a
    # commit. Without it, an empty trace below would prove nothing. The control
    # runs maintenance in the foreground so it cannot outlive the test.
    control = Path.join(ctx.root, "control")
    File.mkdir_p!(control)
    git!(control, ["init", "-b", "main"])
    write_loose_objects!(ctx, control)
    File.write!(Path.join(control, "file"), "control")
    git!(control, ["add", "file"])

    {_, 0} =
      System.cmd(
        "git",
        ["-c", "maintenance.autoDetach=false", "-c", "gc.autoDetach=false", "commit", "-m", "c"],
        cd: control,
        stderr_to_stdout: true,
        env: [
          {"GIT_TRACE2_EVENT", control_trace},
          {"GIT_AUTHOR_NAME", "control"},
          {"GIT_AUTHOR_EMAIL", "test@tightbeam.invalid"},
          {"GIT_COMMITTER_NAME", "control"},
          {"GIT_COMMITTER_EMAIL", "test@tightbeam.invalid"}
        ]
      )

    assert "repack" in git_commands(control_trace)

    # Boundary 1: initialization has returned, including its seed commit.
    assert :initialized = Identity.init!(ctx.base)
    init_commands = git_commands(trace)
    assert "commit" in init_commands
    assert maintenance_commands(init_commands) == []

    # Boundary 2: learning has returned, with loose objects that make this Git
    # want a repack on every identity commit and merge.
    write_loose_objects!(ctx, Path.join(ctx.base, "identity"))
    learn_test_bundle!(ctx)
    learn_commands = git_commands(trace)
    assert length(learn_commands) > length(init_commands)
    assert "commit" in Enum.drop(learn_commands, length(init_commands))
    assert maintenance_commands(learn_commands) == []
  end

  test "an unlearned bundle probe does not emit expected git fatal stderr", ctx do
    assert :initialized = Identity.init!(ctx.base)
    probe = "Tightbeam.Identity.public_kungfu(#{inspect(ctx.base)}, \"unlearned-bundle\")"

    run_probe = fn ->
      System.cmd("elixir", ["-S", "mix", "run", "--no-start", "-e", probe],
        stderr_to_stdout: true
      )
    end

    assert {output, 0} = run_probe.()
    refute output =~ "fatal: path"

    # Git has a different missing-path message when the file is on disk but
    # absent from the revision being inspected.
    manifest = Path.join(ctx.base, "identity/kungfu/unlearned-bundle/manifest.toml")
    File.mkdir_p!(Path.dirname(manifest))
    File.write!(manifest, "")
    assert Identity.public_kungfu(ctx.base, "unlearned-bundle") == nil
    assert {output, 0} = run_probe.()
    refute output =~ "fatal: path"

    dir = Path.join(ctx.base, "identity")
    git!(dir, ["update-ref", "-d", "refs/heads/tightbeam/live"])

    log =
      capture_log(fn ->
        assert Identity.public_kungfu(ctx.base, "unlearned-bundle") == nil
      end)

    assert log =~ "git ls-tree failed (128)"
  end

  test "served bootstrap seeds exact identity and raw kungfu without notices", ctx do
    alias Tightbeam.{AdminProjection, DB, Schema, StateResources, Firehose.Hub}
    assert :initialized = Identity.init!(ctx.base)
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, user_id: "synthetic-admin", is_admin: true})
    entries = AdminProjection.served_entries(db, ctx.base)
    assert Enum.count(entries, &(&1.resource == "identity")) == 1

    assert Enum.count(entries, &(&1.resource == "kungfu")) ==
             length(Identity.public_kungfu_names(ctx.base))

    assert :ok = AdminProjection.bootstrap_served(db, ctx.base)

    for entry <- entries do
      assert AdminProjection.stamped_item(db, entry.resource, entry.key) ==
               Map.put(entry.item, "rowVersion", 1)

      if entry.resource == "kungfu" do
        assert entry.item ==
                 Identity.public_kungfu(ctx.base, entry.key) |> Map.delete("rowVersion")

        assert StateResources.kungfu(Map.put(entry.item, "rowVersion", 1))["documents"] ==
                 entry.item["documents"]
      end
    end

    {:ok, before} =
      DB.query(db, "SELECT * FROM admin_projection_versions ORDER BY resource,primaryKey")

    assert :ok = AdminProjection.bootstrap_served(db, ctx.base)

    assert {:ok, ^before} =
             DB.query(db, "SELECT * FROM admin_projection_versions ORDER BY resource,primaryKey")

    assert AdminProjection.stamped_item(db, "identity", "missing") == nil
    refute_receive {:firehose_notice, _}
  end

  test "neutral seed creates a product baseline and all current seed files", ctx do
    assert :initialized = Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    refs = git!(dir, ["branch", "--format=%(refname:short)"])

    assert MapSet.new(String.split(refs, "\n", trim: true)) ==
             MapSet.new([
               "main",
               "tightbeam/live",
               "tightbeam/product-baseline",
               "tightbeam/upstream"
             ])

    assert git!(dir, ["log", "--max-parents=0", "-1", "--format=%s", "main"]) ==
             "seed: neutral-identity"

    assert git!(dir, ["ls-tree", "-r", "--name-only", "main"])
           |> String.split("\n", trim: true) ==
             [
               "archetypes/default.toml",
               "guidance/operating-model.md",
               "rails/github-auth.toml",
               "rails/tightbeam-probe.toml",
               "rules/harness-health-recovery.toml",
               "rules/harness-recovery-main-wake.toml",
               "rules/row-reaction-handoff.toml",
               "rules/row-reaction-work-items.toml"
             ]

    assert git!(dir, ["show", "main:rules/harness-health-recovery.toml"]) ==
             String.trim(
               File.read!(
                 Application.app_dir(:tightbeam, "priv/seed/rules/harness-health-recovery.toml")
               )
             )

    snapshot = Identity.snapshot!(ctx.base, "default", :codex)
    assert snapshot.skills == %{}
    assert snapshot.guidance =~ "# Served identity"
    assert snapshot.guidance =~ "The operating manual explains your served identity"
    refute snapshot.guidance =~ "role-v1"

    assert Identity.available_bundles() == [
             %{
               name: "uncle-enzo",
               purpose:
                 "Run your organization with executives who hold your intent and talk to you, and deliverators who own getting each feature or concern delivered.",
               phrases: [
                 "I want one agent to talk to, and I don't want it buried in status traffic.",
                 "My coordinators spend more time messaging each other than shipping.",
                 "I want each feature to have one owner who sees it through.",
                 "I want my agents to coordinate with each other directly."
               ],
               root_archetype: "uncle-enzo.exec",
               primary: true
             },
             %{
               name: "agentic-engineering",
               purpose:
                 "Give your organization a disciplined way to turn product ideas and bug reports into shipped software, with tracked work, independent review, and verification.",
               phrases: [
                 "I want my code reviewed before it merges.",
                 "We keep shipping bugs that someone should have caught.",
                 "I want a spec agreed before anyone starts writing code.",
                 "My agents rewrite things I never asked them to touch.",
                 "The same bug keeps coming back and nobody finds the cause.",
                 "I want to know a change was actually tested, not just claimed."
               ],
               root_archetype: "agentic-engineering.orchestrator",
               primary: false
             },
             %{
               name: "sentinels",
               purpose:
                 "Share generic event subscription tools and a read-only Matrix event watcher.",
               phrases: [],
               root_archetype: "default",
               primary: false
             }
           ]
  end

  test "the default snapshot composes every available bundle's offer facts", ctx do
    assert :initialized = Identity.init!(ctx.base)
    assert {:ok, _revision} = learn!(ctx.base, "agentic-engineering", "test")

    default = Identity.snapshot!(ctx.base, "default", :codex)
    coder = Identity.snapshot!(ctx.base, "agentic-engineering.coder", :codex)

    assert default.guidance =~ "## Available kungfu bundles in this Tightbeam build"
    refute coder.guidance =~ "## Available kungfu bundles in this Tightbeam build"
    assert default.render_contract == Identity.render_contract()

    assert default.guidance_digest ==
             :crypto.hash(:sha256, default.guidance) |> Base.encode16(case: :lower)

    for bundle <- Identity.available_bundles() do
      assert default.guidance =~ "### `#{bundle.name}`"
      assert default.guidance =~ "Purpose: #{bundle.purpose}"

      for phrase <- bundle.phrases do
        assert default.guidance =~ "- #{phrase}"
      end
    end
  end

  test "concurrent neutral-seed initialization publishes one complete repository", ctx do
    results =
      1..2
      |> Task.async_stream(fn _ -> Identity.init!(ctx.base) end, ordered: false)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.sort(results) == [:initialized, :noop]

    identity_dir = Path.join(ctx.base, "identity")

    assert identity_dir
           |> git!(["branch", "--format=%(refname:short)"])
           |> String.split("\n", trim: true)
           |> MapSet.new() ==
             MapSet.new([
               "main",
               "tightbeam/live",
               "tightbeam/product-baseline",
               "tightbeam/upstream"
             ])
  end

  # Neutral identity points to the operating manual, which owns artifact custody.
  test "the neutral operating model points to durable artifact custody" do
    model =
      File.read!(Application.app_dir(:tightbeam, "priv/seed/guidance/operating-model.md"))

    manual = File.read!(Application.app_dir(:tightbeam, "priv/guidance/operating-manual.md"))
    assert model =~ "The operating manual explains your served identity, durable workdir"
    assert manual =~ "a path need not be a recorded artifact solely to be cited as evidence."
    assert manual =~ "a record of a remote path is a pointer, not a copy"
    assert manual =~ "only recorded artifacts are in tracked custody"
  end

  test "a shipped bundle manifest without purpose is refused when bundles are read", ctx do
    File.write!(Path.join(ctx.source, "manifest.toml"), ~s(root_archetype = "product-owner"\n))

    assert_raise KeyError, ~r/key "purpose" not found/, fn ->
      Identity.available_bundles()
    end
  end

  test "a scaffold manifest without purpose is refused before identity mutation", ctx do
    assert_raise KeyError, ~r/key "purpose" not found/, fn ->
      Identity.scaffold!(
        ctx.base,
        "demo",
        [{"kungfu/demo/manifest.toml", ~s(root_archetype = "demo-role"\n)}],
        "operator"
      )
    end

    refute File.exists?(Path.join(ctx.base, "identity/.git"))
  end

  test "a manifest may omit phrases and projects an empty list", ctx do
    File.write!(Path.join(ctx.source, "manifest.toml"), """
    root_archetype = "product-owner"
    purpose = "Help a team ship dependable work."
    """)

    assert %{phrases: []} =
             Enum.find(Identity.available_bundles(), &(&1.name == "agentic-engineering"))
  end

  test "a manifest with invalid phrases is refused before identity mutation", ctx do
    for phrases <- [
          ~s(phrases = "A useful signal."),
          "phrases = []",
          ~s(phrases = ["A useful signal.", " "])
        ] do
      assert_raise ArgumentError, ~r/phrases must be a non-empty list/, fn ->
        Identity.scaffold!(
          ctx.base,
          "demo",
          [
            {"kungfu/demo/manifest.toml",
             """
             root_archetype = "demo-role"
             purpose = "Help a team do demo work."
             #{phrases}
             """}
          ],
          "operator"
        )
      end

      refute File.exists?(Path.join(ctx.base, "identity/.git"))
    end
  end

  test "explicit learn installs the shipped bundle and committed receipt", ctx do
    assert :initialized = Identity.init!(ctx.base)
    assert {:ok, revision} = learn!(ctx.base, "agentic-engineering", "operator")
    codex = Identity.snapshot!(ctx.base, "agentic-engineering.coder", :codex)
    claude = Identity.snapshot!(ctx.base, "agentic-engineering.coder", :claude)
    assert codex.revision == claude.revision and codex.revision == revision
    assert codex.skills == %{"role-skill" => "skill-v1"}
    assert codex.guidance =~ "Codex developer message"
    assert claude.guidance =~ "Claude system prompt"
    assert codex.guidance =~ "role-v1"
    assert codex.guidance =~ "# Served identity"

    receipt = Path.join(ctx.base, "identity/kungfu/agentic-engineering/installed.toml")
    assert File.read!(receipt) =~ ~s(name = "agentic-engineering")
    assert {:noop, ^revision} = learn!(ctx.base, "agentic-engineering", "operator")
  end

  test "missing installed kungfu rules are reported without changing live identity", ctx do
    Application.put_env(
      :tightbeam,
      :identity_source_dir,
      Path.expand("support/fixtures/kungfu/agentic-engineering", __DIR__)
    )

    assert :initialized = Identity.init!(ctx.base)
    assert {:ok, complete} = learn!(ctx.base, "agentic-engineering", "operator")
    assert Identity.status(ctx.base).missing_installed_kungfu == []
    assert Identity.status(ctx.base).missing_installed_kungfu_notice == nil

    assert capture_log(fn ->
             assert :ok = Tightbeam.Gateway.warn_missing_installed_kungfu(ctx.base)
           end) == ""

    dir = Path.join(ctx.base, "identity")
    path = "kungfu/agentic-engineering/rules/delivery.toml"
    full = Path.join(dir, path)
    shipped = File.read!(full)

    File.write!(
      full,
      String.replace(
        shipped,
        ~s(name = "engineering-spawn-staffing-needs-work-item"),
        ~s(name = "other-staffing-rule")
      )
    )

    git!(dir, ["add", path])
    git!(dir, ["commit", "-m", "simulate missing installed rule"], "operator")
    missing = git!(dir, ["rev-parse", "HEAD"])
    git!(dir, ["update-ref", "refs/heads/tightbeam/live", missing])

    status = Identity.status(ctx.base)

    assert status.missing_installed_kungfu == [
             "#{path} (rule engineering-spawn-staffing-needs-work-item)"
           ]

    assert status.missing_installed_kungfu_notice =~ path
    assert status.missing_installed_kungfu_notice =~ "tightbeam identity relearn"

    assert capture_log(fn ->
             assert :ok = Tightbeam.Gateway.warn_missing_installed_kungfu(ctx.base)
           end) =~ path

    assert Identity.live_revision!(ctx.base) == missing
    refute complete == missing

    File.rm!(full)
    git!(dir, ["add", path])
    git!(dir, ["commit", "-m", "simulate missing installed file"], "operator")
    absent = git!(dir, ["rev-parse", "HEAD"])
    git!(dir, ["update-ref", "refs/heads/tightbeam/live", absent])
    assert Identity.status(ctx.base).missing_installed_kungfu == [path]
    assert Identity.status(ctx.base).missing_installed_kungfu_notice =~ path

    File.write!(full, "[[rule]\nname = broken")
    git!(dir, ["add", path])
    git!(dir, ["commit", "-m", "simulate malformed live rule file"], "operator")
    malformed = git!(dir, ["rev-parse", "HEAD"])
    git!(dir, ["update-ref", "refs/heads/tightbeam/live", malformed])

    inspection_log =
      capture_log(fn ->
        assert Identity.status(ctx.base).missing_installed_kungfu ==
                 ["#{path} (live rule entries could not be inspected)"]
      end)

    assert inspection_log =~ "Live rule entry inspection failed ("
    refute inspection_log =~ "name = broken"

    assert capture_log(fn ->
             assert :ok = Tightbeam.Gateway.warn_missing_installed_kungfu(ctx.base)
           end) =~ path

    assert Identity.live_revision!(ctx.base) == malformed

    File.write!(full, "[rule]\nname = \"not-a-list\"\n")
    git!(dir, ["add", path])
    git!(dir, ["commit", "-m", "simulate table-shaped live rule"], "operator")
    malformed_table = git!(dir, ["rev-parse", "HEAD"])
    git!(dir, ["update-ref", "refs/heads/tightbeam/live", malformed_table])

    assert Identity.status(ctx.base).missing_installed_kungfu ==
             ["#{path} (live rule entries could not be inspected)"]

    assert Identity.live_revision!(ctx.base) == malformed_table

    File.write!(full, shipped)
    rails_path = "kungfu/agentic-engineering/rails/engineering.toml"
    File.write!(Path.join(dir, rails_path), "[[statute]\nname = broken")
    git!(dir, ["add", path, rails_path])
    git!(dir, ["commit", "-m", "simulate malformed live rails file"], "operator")
    malformed_rails = git!(dir, ["rev-parse", "HEAD"])
    git!(dir, ["update-ref", "refs/heads/tightbeam/live", malformed_rails])

    assert Identity.status(ctx.base).missing_installed_kungfu ==
             ["#{rails_path} (live rule entries could not be inspected)"]

    assert Identity.live_revision!(ctx.base) == malformed_rails

    assert Identity.missing_installed_kungfu(ctx.base, "missing-git-revision") ==
             ["installed kungfu comparison unavailable"]

    assert Identity.missing_installed_kungfu_notice(ctx.base, "missing-git-revision") =~
             "comparison unavailable"
  end

  test "shipped engineering bundle keeps completion review without receipt admission",
       ctx do
    shipped = Path.expand("test/support/fixtures/kungfu/agentic-engineering")
    Application.put_env(:tightbeam, :identity_source_dir, shipped)
    base = Path.join(ctx.root, "shipped-runtime")

    assert {:ok, _revision} = learn!(base, "agentic-engineering", "operator")

    engineering_rule =
      File.read!(Path.join(base, "identity/kungfu/agentic-engineering/rules/engineering.toml"))

    refute engineering_rule =~ ~s(name = "code-review-requires-passing-tests")
    assert engineering_rule =~ ~s(name = "completion-requires-review")
    assert engineering_rule =~ ~s(on_rule_denied = "surface")
    assert engineering_rule =~ ~s(action = "wake")
    refute engineering_rule =~ ~s(action = "assign")
    refute engineering_rule =~ ~s(target_role = "reviewer")
    refute engineering_rule =~ ~s(target_role = "reviewer-code")

    for {role, present_axis, absent_axis} <- [
          {"agentic-engineering.reviewer-code", "# Code reviewer", "# Specification reviewer"},
          {"agentic-engineering.reviewer-spec", "# Specification reviewer", "# Code reviewer"}
        ] do
      review = Identity.snapshot!(base, role, :codex)
      assert review.guidance =~ "# Independent review"
      assert review.guidance =~ present_axis
      refute review.guidance =~ absent_axis
      refute Regex.match?(~r/^#include/m, review.guidance)

      assert Map.keys(review.skills) == ["repository-retirement"]

      refute review.guidance =~ "# Guidance and policy craft"
    end
  end

  test "init refuses an identity repository missing the live ref with repair guidance", ctx do
    assert :initialized = Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    git!(dir, ["update-ref", "-d", "refs/heads/tightbeam/live"])

    assert_raise ArgumentError,
                 "identity repository is missing required refs: tightbeam/live. Repair with: git -C #{dir} branch tightbeam/live main; then tightbeam identity relearn",
                 fn ->
                   Identity.init!(ctx.base)
                 end
  end

  test "init tells an empty repository to be removed and re-learned", ctx do
    dir = Path.join(ctx.base, "identity")
    File.mkdir_p!(dir)
    git!(dir, ["init", "-b", "main"])

    assert_raise ArgumentError,
                 "identity repository is missing required refs: tightbeam/live. Repair with: remove #{dir} and re-boot to re-learn",
                 fn ->
                   Identity.init!(ctx.base)
                 end
  end

  test "init verifies required refs stored only in packed-refs", ctx do
    assert :initialized = Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    git!(dir, ["pack-refs", "--all", "--prune"])

    refute File.exists?(Path.join(dir, ".git/refs/heads/tightbeam/live"))
    assert :noop = Identity.init!(ctx.base)

    packed_path = Path.join(dir, ".git/packed-refs")

    packed =
      packed_path
      |> File.read!()
      |> String.split("\n")
      |> Enum.reject(&String.ends_with?(&1, " refs/heads/tightbeam/live"))
      |> Enum.join("\n")

    File.write!(packed_path, packed)

    assert_raise ArgumentError,
                 "identity repository is missing required refs: tightbeam/live. Repair with: git -C #{dir} branch tightbeam/live main; then tightbeam identity relearn",
                 fn ->
                   Identity.init!(ctx.base)
                 end
  end

  test "reserved skills reconcile at exact cwd without product collisions", ctx do
    learn_test_bundle!(ctx)
    cwd = Path.join(ctx.root, "plain")
    nested = Path.join(cwd, "nested-repo")
    File.mkdir_p!(Path.join(cwd, ".codex/skills/role-skill"))
    File.write!(Path.join(cwd, ".codex/skills/role-skill/SKILL.md"), "product")
    File.mkdir_p!(nested)
    git!(nested, ["init"])
    nested_exclude = File.read!(Path.join(nested, ".git/info/exclude"))

    Identity.provision!(ctx.base, "agentic-engineering.coder", :codex, cwd)

    assert File.read!(Path.join(cwd, ".codex/skills/role-skill/SKILL.md")) == "product"

    assert File.read!(Path.join(cwd, ".codex/skills/tightbeam__role-skill/SKILL.md")) ==
             "skill-v1"

    refute File.exists?(Path.join(nested, ".codex"))
    assert File.read!(Path.join(nested, ".git/info/exclude")) == nested_exclude

    manifest = """
    name = "coder"
    skills = []

    [guidance]
    text = '#include "coder.md"'
    """

    edit!(ctx.base, "agentic-engineering.coder", :manifest, manifest, "test")
    Identity.provision!(ctx.base, "agentic-engineering.coder", :codex, cwd)
    refute File.exists?(Path.join(cwd, ".codex/skills/tightbeam__role-skill"))
    assert File.read!(Path.join(cwd, ".codex/skills/role-skill/SKILL.md")) == "product"
  end

  test "materialization logs local stage cleanup failure while returning the snapshot", ctx do
    private = "private-materialized-skill"
    snapshot = %{skills: %{"fixture" => private}}
    session = "fixture-session"
    stage = Path.join([ctx.base, "staging", "fixture-peer", "session-identity", session])

    run = fn
      ["rsync" | _] ->
        on_exit(fn -> File.chmod(stage, 0o700) end)
        File.chmod!(stage, 0o500)
        {"", 0}

      ["ssh" | _] ->
        {"", 0}
    end

    target = %{
      base_dir: ctx.base,
      host_name: "fixture-peer",
      host_config: %{ssh: "fixture@peer"},
      session_key: session,
      sh: run
    }

    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        Identity.materialize_for_harness!(target, snapshot, "/fixture/workspace", ".codex/skills")
      end)

    assert result == snapshot
    assert {:error, reason, _path} = File.rm_rf(stage)
    assert log =~ "Identity cleanup could not remove materialization stage (#{reason})"
    refute log =~ ctx.base
    refute log =~ private
    refute log =~ session
  end

  test "real repo exclusion hides only reserved materialized skills", ctx do
    learn_test_bundle!(ctx)
    repo = Path.join(ctx.root, "repo")
    File.mkdir_p!(Path.join(repo, ".codex/skills/product"))
    File.write!(Path.join(repo, ".codex/skills/product/SKILL.md"), "product")
    git!(repo, ["init"])
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "product"], "product")

    Identity.provision!(ctx.base, "agentic-engineering.coder", :codex, repo)

    assert git!(repo, ["status", "--porcelain"]) == ""
    assert File.read!(Path.join(repo, ".codex/skills/product/SKILL.md")) == "product"

    assert File.read!(Path.join(repo, ".git/info/exclude")) =~
             ".codex/skills/tightbeam__*"
  end

  test "linked worktrees keep product collisions visible and reserved skills hidden", ctx do
    learn_test_bundle!(ctx)
    repo = Path.join(ctx.root, "linked-source")
    linked = Path.join(ctx.root, "linked-worktree")
    File.mkdir_p!(Path.join(repo, ".codex/skills/role-skill"))
    File.write!(Path.join(repo, ".codex/skills/role-skill/SKILL.md"), "product")
    git!(repo, ["init"])
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "product"], "product")
    git!(repo, ["worktree", "add", "-b", "linked", linked])

    Identity.provision!(ctx.base, "agentic-engineering.coder", :codex, linked)
    File.write!(Path.join(linked, ".codex/skills/role-skill/SKILL.md"), "product changed")

    status = git!(linked, ["status", "--porcelain"])
    assert status =~ ".codex/skills/role-skill/SKILL.md"
    refute status =~ "tightbeam__role-skill"

    assert File.read!(Path.join(linked, ".codex/skills/tightbeam__role-skill/SKILL.md")) ==
             "skill-v1"
  end

  test "plain workdirs materialize at exact cwd for both harnesses and never touch nested repos",
       ctx do
    learn_test_bundle!(ctx)

    for harness <- [:codex, :claude] do
      cwd = Path.join(ctx.root, "plain-#{harness}")
      nested = Path.join(cwd, "product")
      File.mkdir_p!(nested)
      git!(nested, ["init"])
      exclude = File.read!(Path.join(nested, ".git/info/exclude"))

      Identity.provision!(ctx.base, "agentic-engineering.coder", harness, cwd)
      prefix = skills_prefix(harness)

      assert File.read!(Path.join([cwd, prefix, "skills", "tightbeam__role-skill", "SKILL.md"])) ==
               "skill-v1"

      refute File.exists?(Path.join(nested, prefix))
      assert File.read!(Path.join(nested, ".git/info/exclude")) == exclude
    end
  end

  defp skills_prefix(:codex), do: ".codex"
  defp skills_prefix(:claude), do: ".claude"

  test "personal skills are outside the elected served snapshot", ctx do
    learn_test_bundle!(ctx)
    personal = Path.join(ctx.root, "personal/.codex/skills/personal/SKILL.md")
    File.mkdir_p!(Path.dirname(personal))
    File.write!(personal, "personal")

    snapshot = Identity.snapshot!(ctx.base, "agentic-engineering.coder", :codex)
    assert snapshot.skills == %{"role-skill" => "skill-v1"}
    refute Map.has_key?(snapshot.skills, "personal")
  end

  test "manifest edits can create substrate archetypes without resolving learned aliases", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    manifest = "name = \"helper\"\nephemeral = true\n"

    edit!(ctx.base, "helper", :manifest, manifest, "test")

    assert File.read!(Path.join(dir, "archetypes/helper.toml")) == manifest
    assert Provenance.owner_for_path(ctx.base, "archetypes/helper.toml") == :substrate
    assert Identity.snapshot!(ctx.base, "helper", :codex).archetype.name == "helper"
    before = git!(dir, ["rev-parse", "main"])

    assert_raise ArgumentError, ~r/use one of: agentic-engineering.coder/, fn ->
      edit!(ctx.base, "coder", :manifest, "name = \"coder\"\n", "test")
    end

    assert_raise ArgumentError, ~r/unknown archetype: agentic-engineering.missing/, fn ->
      edit!(ctx.base, "agentic-engineering.missing", :manifest, "name = \"missing\"\n", "test")
    end

    refute File.exists?(Path.join(dir, "archetypes/coder.toml"))
    assert git!(dir, ["rev-parse", "main"]) == before
    assert git!(dir, ["status", "--porcelain"]) == ""
  end

  test "invalid manifest is refused without a commit or dirty tree", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    manifest_path = installed_coder_manifest_path!(ctx.base)
    before = git!(dir, ["rev-parse", "main"])
    original = File.read!(manifest_path)

    assert_raise ArgumentError, fn ->
      edit!(
        ctx.base,
        "agentic-engineering.coder",
        :manifest,
        "name = \"coder\"\nskills = [\"missing\"]\n",
        "test"
      )
    end

    assert git!(dir, ["rev-parse", "main"]) == before
    assert git!(dir, ["status", "--porcelain"]) == ""
    assert File.read!(manifest_path) == original
  end

  test "customization leaves source untouched and relearn preserves changes and deletions", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    prior_upstream = git!(dir, ["rev-parse", "tightbeam/upstream"])
    source_before = tree_digest(ctx.source)
    edit!(ctx.base, "agentic-engineering.coder", :guidance, "local-role", "test")
    assert tree_digest(ctx.source) == source_before

    File.write!(Path.join(ctx.source, "guidance/new.md"), "new-source")
    File.rm!(Path.join(ctx.source, "skills/role-skill/SKILL.md"))
    File.rmdir!(Path.join(ctx.source, "skills/role-skill"))

    File.write!(Path.join(ctx.source, "archetypes/coder.toml"), """
    name = "coder"
    skills = []

    [guidance]
    text = '#include "coder.md"'
    """)

    assert {:ok, revision} = relearn!(ctx.base, "relearn operator")
    assert revision == Identity.live_revision!(ctx.base)
    next_upstream = git!(dir, ["rev-parse", "tightbeam/upstream"])
    assert git!(dir, ["rev-parse", "#{next_upstream}^"]) == prior_upstream

    assert git!(dir, ["log", "-1", "--format=%an <%ae>"]) ==
             "relearn operator <relearn-operator@tightbeam.local>"

    assert File.read!(Path.join(ctx.base, "identity/guidance/coder.md")) == "local-role"
    refute File.exists?(Path.join(ctx.base, "identity/skills/role-skill"))
  end

  test "product snapshots include the actual shipped operating manual", ctx do
    previous_product_guidance =
      Application.get_env(:tightbeam, :identity_product_guidance_dir)

    Application.delete_env(:tightbeam, :identity_product_guidance_dir)

    try do
      manual_path = "guidance/operating-manual.md"
      manual = File.read!(Application.app_dir(:tightbeam, "priv/#{manual_path}"))

      assert Tightbeam.Archetypes.builtin_fragments()["operating-manual.md"] == manual
      assert :initialized = Identity.init!(ctx.base)
      assert {:ok, candidate} = Identity.learn!(ctx.base, "agentic-engineering", "test")

      assert Identity.revision_file_bytes!(ctx.base, "tightbeam/product-incoming", manual_path) ==
               manual

      assert {:ok, revision} = Identity.publish_live!(ctx.base, candidate)
      assert Identity.live_revision!(ctx.base) == revision
      assert File.read!(Path.join([ctx.base, "identity", manual_path])) == manual

      baseline =
        git!(Path.join(ctx.base, "identity"), ["rev-parse", "tightbeam/product-baseline"])

      assert baseline ==
               git!(Path.join(ctx.base, "identity"), ["rev-parse", "tightbeam/upstream"])

      assert Identity.revision_file_bytes!(ctx.base, baseline, manual_path) == manual
    after
      if previous_product_guidance do
        Application.put_env(:tightbeam, :identity_product_guidance_dir, previous_product_guidance)
      else
        Application.delete_env(:tightbeam, :identity_product_guidance_dir)
      end
    end
  end

  test "relearn adopts seed and bundle updates while preserving org-only files", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    baseline_before = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    org_only = Path.join(dir, "guidance/operator-only.md")
    File.write!(org_only, "organization-owned")
    git!(dir, ["add", "--", "guidance/operator-only.md"])
    git!(dir, ["commit", "-m", "identity: add org-only guidance"], "operator")

    seed_updates =
      [
        "archetypes/default.toml",
        "guidance/operating-model.md",
        "rules/harness-health-recovery.toml",
        "rules/harness-recovery-main-wake.toml"
      ]
      |> Map.new(fn relative ->
        path = Path.join(ctx.seed, relative)
        updated = File.read!(path) <> "\n# product update\n"
        File.write!(path, updated)
        {relative, updated}
      end)

    File.write!(Path.join(ctx.source, "guidance/coder.md"), "role-v2")

    assert {:ok, revision} = relearn!(ctx.base, "relearn operator")
    assert revision == Identity.live_revision!(ctx.base)
    assert File.read!(Path.join(dir, "guidance/coder.md")) == "role-v2"
    assert File.read!(Path.join(dir, "guidance/operator-only.md")) == "organization-owned"

    Enum.each(seed_updates, fn {relative, expected} ->
      assert File.read!(Path.join(dir, relative)) == expected
    end)

    baseline_after = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    assert baseline_after == git!(dir, ["rev-parse", "tightbeam/upstream"])
    assert git!(dir, ["rev-parse", "#{baseline_after}^1"]) == baseline_before

    refute git!(dir, ["branch", "--list", "tightbeam/product-incoming"]) =~
             "tightbeam/product-incoming"
  end

  test "conflicting seed edits preserve org bytes and product refs until abort", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    path = "guidance/operating-model.md"
    organization_bytes = "organization operating model\n"
    product_bytes = "updated product operating model\n"
    File.write!(Path.join(dir, path), organization_bytes)
    git!(dir, ["add", "--", path])
    git!(dir, ["commit", "-m", "identity: customize operating model"], "operator")

    live_before = Identity.live_revision!(ctx.base)
    upstream_before = git!(dir, ["rev-parse", "tightbeam/upstream"])
    baseline_before = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    File.write!(Path.join(ctx.seed, path), product_bytes)

    assert {:conflict, [^path]} = relearn!(ctx.base, "relearn operator")
    assert Identity.live_revision!(ctx.base) == live_before
    assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before
    assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == baseline_before
    assert Identity.status(ctx.base).conflicting_paths == [path]

    assert :ok = Identity.abort_relearn!(ctx.base)
    assert Identity.live_revision!(ctx.base) == live_before
    assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before
    assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == baseline_before
    assert File.read!(Path.join(dir, path)) == organization_bytes

    assert {_, 1} =
             System.cmd(
               "git",
               ["show-ref", "--verify", "--quiet", "refs/heads/tightbeam/product-incoming"],
               cd: dir
             )
  end

  test "relearn merges shipped manual edits against its recorded product base", ctx do
    manual_path = "guidance/operating-manual.md"
    manual_v1 = "alpha\nbeta\ngamma\n"
    File.write!(Path.join(ctx.product_guidance, "operating-manual.md"), manual_v1)
    learn_test_bundle!(ctx)

    dir = Path.join(ctx.base, "identity")
    manual = Path.join(dir, manual_path)
    organization_manual = "organization-alpha\nbeta\ngamma\n"
    File.write!(manual, organization_manual)
    git!(dir, ["add", "--", manual_path])
    git!(dir, ["commit", "-m", "identity: customize the operating manual"], "operator")

    manual_v2 = "alpha\nbeta\nproduct-gamma\n"
    File.write!(Path.join(ctx.product_guidance, "operating-manual.md"), manual_v2)

    prior_baseline = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    assert {:ok, candidate} = Identity.relearn!(ctx.base, "relearn operator")

    assert [
             %{
               path: ^manual_path,
               disposition: "combined",
               base_source: "product-baseline-ref",
               base_revision: ^prior_baseline
             }
           ] = Identity.relearn_dispositions(ctx.base, candidate.candidate_revision)

    assert {:ok, _revision} = Identity.publish_live!(ctx.base, candidate)
    assert File.read!(manual) == "organization-alpha\nbeta\nproduct-gamma\n"

    baseline = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    assert baseline == git!(dir, ["rev-parse", "tightbeam/upstream"])
    assert Identity.revision_file_bytes!(ctx.base, baseline, manual_path) == manual_v2
  end

  test "shipped operating-manual override conflicts when its product base is unavailable", ctx do
    previous_product_guidance =
      Application.get_env(:tightbeam, :identity_product_guidance_dir)

    Application.delete_env(:tightbeam, :identity_product_guidance_dir)

    try do
      manual_path = "guidance/operating-manual.md"
      assert :initialized = Identity.init!(ctx.base)
      dir = Path.join(ctx.base, "identity")
      org_manual = "organization copy from the prior product\n"
      File.write!(Path.join(dir, manual_path), org_manual)
      git!(dir, ["add", "--", manual_path])
      git!(dir, ["commit", "-m", "identity: retain older operating manual"], "operator")

      live_before = Identity.live_revision!(ctx.base)
      upstream_before = git!(dir, ["rev-parse", "tightbeam/upstream"])
      baseline_before = git!(dir, ["rev-parse", "tightbeam/product-baseline"])

      incoming_manual =
        File.read!(Application.app_dir(:tightbeam, "priv/#{manual_path}"))

      assert {:conflict, [^manual_path]} =
               Identity.learn!(ctx.base, "agentic-engineering", "test")

      assert Identity.revision_file_bytes!(ctx.base, "tightbeam/product-incoming", manual_path) ==
               incoming_manual

      assert [
               %{"path" => ^manual_path, "base_source" => "historical-base-unavailable"} =
                 conflict
             ] =
               Identity.provenance_conflicts(ctx.base)

      assert conflict["base"]["present"] == false
      assert conflict["org"]["present"] and conflict["incoming"]["present"]
      assert Identity.status(ctx.base).live_revision == live_before
      assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before
      assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == baseline_before
      assert File.read!(Path.join(dir, manual_path)) == org_manual

      assert :ok = Identity.abort_relearn!(ctx.base)
      assert Identity.live_revision!(ctx.base) == live_before
      assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before
      assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == baseline_before
      assert File.read!(Path.join(dir, manual_path)) == org_manual
    after
      if previous_product_guidance do
        Application.put_env(:tightbeam, :identity_product_guidance_dir, previous_product_guidance)
      else
        Application.delete_env(:tightbeam, :identity_product_guidance_dir)
      end
    end
  end

  test "a deleted shipped manual conflicts when its prior product base is unavailable", ctx do
    previous_product_guidance =
      Application.get_env(:tightbeam, :identity_product_guidance_dir)

    Application.delete_env(:tightbeam, :identity_product_guidance_dir)

    try do
      manual_path = "guidance/operating-manual.md"
      assert :initialized = Identity.init!(ctx.base)
      dir = Path.join(ctx.base, "identity")
      manual = Path.join(dir, manual_path)

      File.write!(manual, "legacy organization manual\n")
      git!(dir, ["add", "--", manual_path])
      git!(dir, ["commit", "-m", "identity: add legacy manual"], "operator")

      File.rm!(manual)
      git!(dir, ["add", "-A", "--", manual_path])
      git!(dir, ["commit", "-m", "identity: delete legacy manual"], "operator")

      live_before = Identity.live_revision!(ctx.base)
      upstream_before = git!(dir, ["rev-parse", "tightbeam/upstream"])
      baseline_before = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
      incoming_manual = File.read!(Application.app_dir(:tightbeam, "priv/#{manual_path}"))

      assert {:conflict, [^manual_path]} =
               Identity.learn!(ctx.base, "agentic-engineering", "test")

      assert Identity.revision_file_bytes!(ctx.base, "tightbeam/product-incoming", manual_path) ==
               incoming_manual

      assert [
               %{"path" => ^manual_path, "base_source" => "historical-base-unavailable"} =
                 conflict
             ] =
               Identity.provenance_conflicts(ctx.base)

      assert conflict["base"]["present"] == false
      assert conflict["org"]["present"] == false
      assert conflict["incoming"]["present"]
      assert Identity.live_revision!(ctx.base) == live_before
      assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before
      assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == baseline_before
      refute File.exists?(manual)

      assert :ok = Identity.abort_relearn!(ctx.base)
      assert Identity.live_revision!(ctx.base) == live_before
      assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before
      assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == baseline_before

      assert {_, 1} =
               System.cmd(
                 "git",
                 ["show-ref", "--verify", "--quiet", "refs/heads/tightbeam/product-incoming"],
                 cd: dir
               )

      refute File.exists?(manual)
    after
      if previous_product_guidance do
        Application.put_env(:tightbeam, :identity_product_guidance_dir, previous_product_guidance)
      else
        Application.delete_env(:tightbeam, :identity_product_guidance_dir)
      end
    end
  end

  test "publishing an edit above an interrupted relearn advances product provenance", ctx do
    path = "guidance/coder.md"
    File.write!(Path.join(ctx.source, path), "alpha\nbeta\ngamma\n")
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    live_before = Identity.live_revision!(ctx.base)
    upstream_before = git!(dir, ["rev-parse", "tightbeam/upstream"])
    baseline_before = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    product_v2 = "alpha\nbeta\nproduct-gamma\n"
    File.write!(Path.join(ctx.source, path), product_v2)

    assert {:ok, relearn_candidate} = Identity.relearn!(ctx.base, "relearn operator")
    relearn_revision = relearn_candidate.candidate_revision
    incoming = git!(dir, ["rev-parse", "tightbeam/product-incoming"])

    assert git!(dir, ["rev-parse", "main"]) == relearn_revision
    assert git!(dir, ["rev-parse", "tightbeam/live"]) == live_before
    assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before
    assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == baseline_before
    assert git!(dir, ["rev-parse", "#{relearn_revision}^2"]) == incoming

    organization_v2 = "organization-alpha\nbeta\nproduct-gamma\n"

    edit_candidate =
      Identity.edit!(
        ctx.base,
        "agentic-engineering.coder",
        :guidance,
        organization_v2,
        "operator"
      )

    edit_revision = edit_candidate.candidate_revision

    assert git!(dir, ["rev-parse", "#{edit_revision}^1"]) == relearn_revision
    assert edit_candidate.expected_prior == live_before
    assert {:ok, ^edit_revision} = Identity.publish_live!(ctx.base, edit_candidate)

    assert git!(dir, ["rev-parse", "tightbeam/live"]) == edit_revision
    assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == incoming
    assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == incoming
    assert Identity.revision_file_bytes!(ctx.base, incoming, path) == product_v2
    assert File.read!(Path.join(dir, path)) == organization_v2

    File.write!(Path.join(ctx.source, path), "alpha\nbeta\nproduct-delta\n")
    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")
    assert File.read!(Path.join(dir, path)) == "organization-alpha\nbeta\nproduct-delta\n"
  end

  test "relearn preserves an org edit when product bytes are unchanged", ctx do
    learn_test_bundle!(ctx)
    path = "guidance/coder.md"
    edit!(ctx.base, "agentic-engineering.coder", :guidance, "organization-owned", "operator")

    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")
    assert File.read!(Path.join(ctx.base, "identity/#{path}")) == "organization-owned"
  end

  test "relearn combines disjoint org and product edits from the recorded base", ctx do
    File.write!(Path.join(ctx.source, "guidance/coder.md"), "alpha\nbeta\ngamma\n")
    learn_test_bundle!(ctx)

    edit!(
      ctx.base,
      "agentic-engineering.coder",
      :guidance,
      "organization-alpha\nbeta\ngamma\n",
      "operator"
    )

    File.write!(Path.join(ctx.source, "guidance/coder.md"), "alpha\nbeta\nproduct-gamma\n")

    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")

    assert File.read!(Path.join(ctx.base, "identity/guidance/coder.md")) ==
             "organization-alpha\nbeta\nproduct-gamma\n"
  end

  test "relearn accepts identical org and product edits from the recorded base", ctx do
    File.write!(Path.join(ctx.source, "guidance/coder.md"), "alpha\nbeta\ngamma\n")
    learn_test_bundle!(ctx)
    shared = "shared-alpha\nbeta\ngamma\n"
    edit!(ctx.base, "agentic-engineering.coder", :guidance, shared, "operator")
    File.write!(Path.join(ctx.source, "guidance/coder.md"), shared)

    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")
    assert File.read!(Path.join(ctx.base, "identity/guidance/coder.md")) == shared
  end

  test "relearn adopts product path additions and deletions when org content is unchanged", ctx do
    deleted_path = "guidance/product-retired.md"
    File.write!(Path.join(ctx.source, deleted_path), "product guidance to retire")
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    added_path = "guidance/product-added.md"

    File.write!(Path.join(ctx.source, added_path), "new product guidance")
    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")
    assert File.read!(Path.join(dir, added_path)) == "new product guidance"

    File.rm!(Path.join(ctx.source, deleted_path))
    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")
    refute File.exists?(Path.join(dir, deleted_path))

    receipt =
      dir
      |> Path.join("kungfu/agentic-engineering/installed.toml")
      |> File.read!()
      |> Toml.decode!()

    assert added_path in receipt["paths"]
    refute deleted_path in receipt["paths"]
  end

  test "upgrade drops the historical rule and keeps a modified rule with both placeholders",
       ctx do
    assert :initialized = Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    obsolete = "rules/harklight-decision-request-briefing.toml"
    modified = "rules/briefings.toml"

    placeholder =
      File.read!(Path.join(__DIR__, "fixtures/identity/obsolete-briefing-placeholder.toml"))

    customized = String.replace(placeholder, "before presenting it.", "with local context.")

    File.write!(Path.join(dir, obsolete), "# Local formatting comment\n" <> placeholder)
    File.write!(Path.join(dir, modified), customized)
    git!(dir, ["add", "--", obsolete, modified])
    git!(dir, ["commit", "-m", "fixture: historic seed and customized rule"], "operator")
    git!(dir, ["update-ref", "refs/heads/tightbeam/live", "main"])

    assert :ok = Identity.remove_obsolete_briefing_placeholder!(ctx.base)
    rev = Identity.live_revision!(ctx.base)

    assert git!(dir, ["ls-tree", rev, "--", obsolete]) == ""
    assert git!(dir, ["show", "#{rev}:#{modified}"]) == String.trim_trailing(customized)
    assert :ok = Identity.remove_obsolete_briefing_placeholder!(ctx.base)
    assert Identity.live_revision!(ctx.base) == rev
  end

  test "upgrade leaves a configured rule at the former seed path untouched", ctx do
    assert :initialized = Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    path = "rules/harklight-decision-request-briefing.toml"

    configured = """
    [[rule]]
    name = "harklight-decision-request-briefing"
    verb = "condition"
    edges = ["row-commit"]
    effect = "notice"
    text = "route an organization decision"
    archetypes = ["*"]
    deny_when = [
      { fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" },
      { fact = "decision_request.addressed_principal", op = "eq", value = "user:fixture-owner" }
    ]
    [rule.notice]
    target_role = "fixture-briefing"
    prompt = "Investigate {decision_request_id}"
    """

    File.write!(Path.join(dir, path), configured)
    git!(dir, ["add", "--", path])
    git!(dir, ["commit", "-m", "fixture: configured former seed rule"], "operator")
    git!(dir, ["update-ref", "refs/heads/tightbeam/live", "main"])
    before = Identity.live_revision!(ctx.base)

    assert :ok = Identity.remove_obsolete_briefing_placeholder!(ctx.base)
    assert Identity.live_revision!(ctx.base) == before
    assert File.read!(Path.join(dir, path)) == configured
  end

  test "relearn preserves an org deletion when product bytes are unchanged", ctx do
    path = "guidance/product-optional.md"
    File.write!(Path.join(ctx.source, path), "optional product guidance")
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    File.rm!(Path.join(dir, path))
    git!(dir, ["add", "-A", "--", path])
    git!(dir, ["commit", "-m", "identity: delete product guidance"], "operator")

    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")
    refute File.exists?(Path.join(dir, path))
  end

  test "legacy product history recovers unchanged seed bytes as the base", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    git!(dir, ["update-ref", "-d", "refs/heads/tightbeam/product-baseline"])

    File.write!(Path.join(ctx.seed, "guidance/operating-model.md"), "seed-v2")
    File.write!(Path.join(ctx.source, "guidance/coder.md"), "product-v2")

    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")
    assert File.read!(Path.join(dir, "guidance/operating-model.md")) == "seed-v2"
    assert File.read!(Path.join(dir, "guidance/coder.md")) == "product-v2"

    assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) ==
             git!(dir, ["rev-parse", "tightbeam/upstream"])
  end

  test "missing product history accepts identical bytes and records the exact new baseline",
       ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    live_before = Identity.live_revision!(ctx.base)
    prior_upstream = git!(dir, ["rev-parse", "tightbeam/upstream"])
    prior_tree = git!(dir, ["rev-parse", "#{prior_upstream}^{tree}"])
    git!(dir, ["update-ref", "-d", "refs/heads/tightbeam/product-baseline"])

    unrelated_product =
      git!(dir, ["commit-tree", prior_tree, "-m", "synthetic unrelated product root"], "test")

    git!(dir, ["update-ref", "refs/heads/tightbeam/upstream", unrelated_product])

    assert {:ok, _revision} = relearn!(ctx.base, "relearn operator")
    assert Identity.live_revision!(ctx.base) != live_before
    baseline = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    assert baseline == git!(dir, ["rev-parse", "tightbeam/upstream"])
    assert git!(dir, ["rev-parse", "#{baseline}^{tree}"]) == prior_tree
    assert Identity.provenance_conflicts(ctx.base) == []
  end

  test "missing product history reports provenance and abort preserves all published refs", ctx do
    ctx = %{ctx | base: Path.join(ctx.root, "org's runtime")}
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    edit!(ctx.base, "agentic-engineering.coder", :guidance, "org-customized", "operator")
    live_before = Identity.live_revision!(ctx.base)
    baseline_before = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    prior_upstream = git!(dir, ["rev-parse", "tightbeam/upstream"])
    git!(dir, ["update-ref", "-d", "refs/heads/tightbeam/product-baseline"])

    assert {_, 1} =
             System.cmd(
               "git",
               ["show-ref", "--verify", "--quiet", "refs/heads/tightbeam/product-baseline"],
               cd: dir
             )

    # Keep the exact prior product tree while making its history genuinely
    # unrelated to the organization publication.
    product_tree = git!(dir, ["rev-parse", "#{prior_upstream}^{tree}"])

    unrelated_product =
      git!(dir, ["commit-tree", product_tree, "-m", "synthetic unrelated product root"], "test")

    git!(dir, ["update-ref", "refs/heads/tightbeam/upstream", unrelated_product])
    upstream_before = git!(dir, ["rev-parse", "tightbeam/upstream"])

    File.write!(Path.join(ctx.source, "guidance/coder.md"), "product-updated")
    new_product_path = "guidance/new-product.md"
    File.write!(Path.join(ctx.source, new_product_path), "new product bytes")

    db = start_supervised!({Tightbeam.DB, path: ":memory:", name: nil, guard_inputs: []})
    :ok = Tightbeam.Schema.ensure_all(db)
    relearn = Tightbeam.Gateway.handlers(%{base_dir: ctx.base, db: db})["identity-relearn"]

    assert %{
             state: "relearn-conflicted",
             conflicting_paths: ["guidance/coder.md", ^new_product_path],
             provenance_conflicts: [content_conflict, addition_conflict],
             path_dispositions: [
               %{path: "guidance/coder.md", disposition: "base-unavailable", base_revision: nil},
               %{
                 path: ^new_product_path,
                 disposition: "base-unavailable",
                 base_revision: nil,
                 resolution: %{reason: "unknown base", keep_organization: keep_absent}
               }
             ],
             live_revision: ^live_before
           } =
             relearn.(%{
               origin: "process:test",
               principal: {:process, "test"},
               params: %{}
             })

    status = Identity.status(ctx.base)
    assert status.live_revision == live_before
    assert [content_conflict, addition_conflict] = status.provenance_conflicts
    assert content_conflict["path"] == "guidance/coder.md"
    assert content_conflict["base_source"] == "historical-base-unavailable"
    assert content_conflict["org"]["present"] and is_binary(content_conflict["org"]["oid"])

    assert content_conflict["incoming"]["present"] and
             is_binary(content_conflict["incoming"]["oid"])

    assert addition_conflict["path"] == new_product_path
    assert addition_conflict["base_source"] == "historical-base-unavailable"
    assert addition_conflict["org"]["present"] == false
    assert addition_conflict["incoming"]["present"]

    assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before
    assert File.read!(Path.join(dir, "guidance/coder.md")) == "org-customized"

    other_repo = Path.join(ctx.root, "other-repo")
    other_file = Path.join(other_repo, new_product_path)
    File.mkdir_p!(Path.dirname(other_file))
    git!(other_repo, ["init", "-b", "main"])
    File.write!(other_file, "unrelated bytes")
    git!(other_repo, ["add", "--", new_product_path])

    assert {_, 0} = System.shell(keep_absent, cd: other_repo)
    assert File.read!(other_file) == "unrelated bytes"
    assert git!(other_repo, ["ls-files", "--", new_product_path]) == new_product_path
    assert git!(dir, ["ls-files", "--unmerged", "--", new_product_path]) == ""
    refute File.exists?(Path.join(dir, new_product_path))
    assert :ok = Identity.abort_relearn!(ctx.base)
    assert Identity.live_revision!(ctx.base) == live_before
    assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream_before

    assert {_, 1} =
             System.cmd(
               "git",
               ["show-ref", "--verify", "--quiet", "refs/heads/tightbeam/product-baseline"],
               cd: dir
             )

    assert {_, 1} =
             System.cmd(
               "git",
               ["show-ref", "--verify", "--quiet", "refs/heads/tightbeam/product-incoming"],
               cd: dir
             )

    assert baseline_before != ""
  end

  # A host with NO git identity anywhere: no global config, no system config, and
  # nothing in the environment. That is a fresh satellite, and it is where #58 was
  # found -- `relearn!` reported a phantom `{:conflict, []}` because git refused the
  # merge commit for want of a committer and the empty conflict list was read as one.
  # Nothing proved that fix, so CI could not have caught it coming back.
  #
  # Both write paths are covered because both supply their own committer and
  # must succeed without a host Git identity.
  test "relearn and edit both commit on a host with no git identity at all", ctx do
    # `useConfigOnly` is what makes this a real bare host rather than a tidied one.
    # Emptying the config is not enough: git falls back to GUESSING an identity from
    # the passwd entry and hostname, so merely clearing the config does not
    # exercise a truly identity-free host. This setting disables that fallback.
    bare_config = Path.join(ctx.root, "bare-gitconfig")
    File.write!(bare_config, "[user]\n\tuseConfigOnly = true\n")

    System.put_env("GIT_CONFIG_GLOBAL", bare_config)
    System.put_env("GIT_CONFIG_SYSTEM", bare_config)

    for key <- ~w(GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL) do
      System.delete_env(key)
    end

    # Command-scope configuration also overrides the bare global/system files.
    # TestCase restores the environment; this case must prove a truly unaided
    # commit even when the runner supplied its own nonsecret fixture identity.
    for key <- Map.keys(System.get_env()),
        key in ~w(GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS) or
          Regex.match?(~r/^GIT_CONFIG_(KEY|VALUE)_\d+$/, key) do
      System.delete_env(key)
    end

    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")

    # The environment really is bare: git itself cannot commit here unaided, so a
    # pass below is the substrate supplying an identity rather than one leaking in
    # from the developer's machine.
    File.write!(Path.join(dir, "scratch.md"), "probe")
    {_, 0} = System.cmd("git", ["-C", dir, "add", "scratch.md"], stderr_to_stdout: true)

    {output, status} =
      System.cmd("git", ["-C", dir, "commit", "-m", "unaided"], stderr_to_stdout: true)

    # STAGED first, so this fails for want of a committer and not for want of a
    # change. An unstaged probe exits non-zero with "nothing to commit", which would
    # make this precondition pass on any machine and prove nothing at all.
    assert status != 0
    assert output =~ "user.useConfigOnly" or output =~ "tell me who you are"

    {_, 0} = System.cmd("git", ["-C", dir, "reset", "scratch.md"], stderr_to_stdout: true)
    File.rm!(Path.join(dir, "scratch.md"))

    assert edit!(
             ctx.base,
             "agentic-engineering.coder",
             :guidance,
             "no-identity-edit",
             "user:test-user"
           )

    assert git!(dir, ["log", "-1", "--format=%an <%ae>", "main"]) ==
             "user:test-user <user-test-user@tightbeam.local>"

    File.write!(Path.join(ctx.source, "guidance/new.md"), "new-source")

    assert {:ok, revision} = relearn!(ctx.base, "relearn operator")
    assert revision == Identity.live_revision!(ctx.base)

    assert git!(dir, ["log", "-1", "--format=%an <%ae>"]) ==
             "relearn operator <relearn-operator@tightbeam.local>"

    assert File.read!(Path.join(dir, "guidance/coder.md")) == "no-identity-edit"
  end

  # The second gate a pre-upgrade org hits, and the one its own repair walks into.
  #
  # An org seeded before `operating-model.md` shipped has main only, so boot raises
  # the missing-refs error first. That error says to create the refs from main — and
  # doing exactly that gets you here, where the tree is still too old to serve. Both
  # halves are the same upgrade, so the first error now names relearn too.
  test "an org whose tree predates a required fragment says so, and says relearn", ctx do
    Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")

    File.rm!(Path.join(dir, "guidance/operating-model.md"))
    git!(dir, ["add", "-A"], "tightbeam")
    git!(dir, ["commit", "-m", "pre-upgrade tree"], "tightbeam")
    git!(dir, ["branch", "-f", "tightbeam/live", "main"])

    error =
      assert_raise(ArgumentError, fn -> Identity.snapshot!(ctx.base, "default", :claude) end)

    message = error.message

    assert message =~ "has no guidance/operating-model.md"
    assert message =~ "tightbeam identity relearn"
    assert message =~ "seeded before"

    # The fragment map is NOT in the message. It is every guidance file in the org,
    # and dumping it buries the one filename and one verb that matter.
    refute message =~ "wisdom"
    assert String.length(message) < 400
  end

  test "the missing-refs repair names relearn, not just the branch commands", ctx do
    Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    git!(dir, ["branch", "-D", "tightbeam/live"])

    error = assert_raise(ArgumentError, fn -> Identity.live_revision!(ctx.base) end)

    assert error.message =~ "missing required refs: tightbeam/live"
    assert error.message =~ "branch tightbeam/live main"
    assert error.message =~ "then tightbeam identity relearn"
  end

  test "dirty and conflicted relearns never move live", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    live = Identity.live_revision!(ctx.base)
    File.write!(Path.join(dir, "guidance/dirty.md"), "dirty")
    assert_raise ArgumentError, ~r/dirty/, fn -> relearn!(ctx.base, "test") end
    File.rm!(Path.join(dir, "guidance/dirty.md"))

    edit!(ctx.base, "agentic-engineering.coder", :guidance, "local-change", "test")
    stable = Identity.live_revision!(ctx.base)
    product_baseline = git!(dir, ["rev-parse", "tightbeam/product-baseline"])
    upstream = git!(dir, ["rev-parse", "tightbeam/upstream"])
    File.write!(Path.join(ctx.source, "guidance/coder.md"), "source-change")
    assert {:conflict, ["guidance/coder.md"]} = relearn!(ctx.base, "test")
    assert Identity.live_revision!(ctx.base) == stable
    assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == product_baseline
    assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream
    assert git!(dir, ["rev-parse", "tightbeam/product-incoming"]) != ""
    assert stable != live
    assert Identity.status(ctx.base).state == :relearn_conflicted
    assert :ok = Identity.abort_relearn!(ctx.base)
    assert Identity.live_revision!(ctx.base) == stable
    assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) == product_baseline
    assert git!(dir, ["rev-parse", "tightbeam/upstream"]) == upstream

    assert {_, 1} =
             System.cmd(
               "git",
               ["show-ref", "--verify", "--quiet", "refs/heads/tightbeam/product-incoming"],
               cd: dir
             )
  end

  test "status says a commit on the identity source did not change live and names the publishing step",
       ctx do
    Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    live = Identity.live_revision!(ctx.base)
    assert %{source_revision: ^live, source_notice: nil} = Identity.status(ctx.base)

    File.write!(Path.join(dir, "guidance/coder.md"), "committed straight to main")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-m", "direct source commit"], "test")
    source = git!(dir, ["rev-parse", "main"])

    assert %{live_revision: ^live, source_revision: ^source, source_notice: notice} =
             Identity.status(ctx.base)

    assert notice =~ "nothing changed live"
    assert notice =~ source
    assert notice =~ "`tightbeam identity edit` publishes everything on main"
    assert Identity.live_revision!(ctx.base) == live

    published = edit!(ctx.base, "default", :guidance, "published edit", "test")

    assert %{live_revision: ^published, source_revision: ^published, source_notice: nil} =
             Identity.status(ctx.base)

    assert git!(dir, ["show", "#{published}~1:guidance/coder.md"]) ==
             "committed straight to main"
  end

  test "status names the publishing step when main does not descend from live", ctx do
    Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    live = Identity.live_revision!(ctx.base)

    divergent =
      git!(dir, [
        "-c",
        "user.name=test",
        "-c",
        "user.email=test@tightbeam.invalid",
        "commit-tree",
        "#{live}^{tree}",
        "-m",
        "unrelated live"
      ])

    git!(dir, ["update-ref", "refs/heads/tightbeam/live", divergent, live])
    File.write!(Path.join(dir, "guidance/coder.md"), "main commit")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-m", "main commit"], "test")

    assert %{source_notice: notice} = Identity.status(ctx.base)
    assert notice =~ "nothing changed live"
    assert notice =~ "does not descend from live"
    assert notice =~ "a successful `tightbeam identity edit` publishes everything on main"
  end

  test "a refused publication says the commit is not live and names the publishing step", ctx do
    Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    candidate = Identity.edit!(ctx.base, "default", :guidance, "unpublished", "test")

    divergent =
      git!(dir, [
        "-c",
        "user.name=test",
        "-c",
        "user.email=test@tightbeam.invalid",
        "commit-tree",
        "#{candidate.expected_prior}^{tree}",
        "-m",
        "unrelated live"
      ])

    git!(dir, ["update-ref", "refs/heads/tightbeam/live", divergent, candidate.expected_prior])

    assert {:error, %{code: "identity_publication_conflict", message: message}} =
             Identity.publish_live!(ctx.base, candidate)

    assert message =~ "live revision is unchanged (#{divergent})"
    assert message =~ "nothing changed live"
    assert message =~ "`tightbeam identity edit` publishes everything on main"

    git!(dir, ["update-ref", "refs/heads/tightbeam/live", divergent])
    stale = %{candidate | expected_prior: divergent}

    assert {:error, %{code: "identity_publication_non_fast_forward", message: message}} =
             Identity.publish_live!(ctx.base, stale)

    assert message =~ "nothing changed live"
    assert Identity.live_revision!(ctx.base) == divergent
  end

  test "identity export cleanup records both failures and preserves exception precedence", ctx do
    assert :initialized = Identity.init!(ctx.base)
    revision = Identity.live_revision!(ctx.base)
    private = "private-export-loader-data"

    assert_raise ArgumentError, private, fn ->
      Identity.with_law_revision!(ctx.base, revision, fn _snapshot, ^revision ->
        raise ArgumentError, private
      end)
    end

    {error, log} =
      ExUnit.CaptureLog.with_log(fn ->
        assert_raise File.Error, fn ->
          Identity.with_law_revision!(ctx.base, revision, fn snapshot, ^revision ->
            on_exit(fn -> File.chmod(snapshot, 0o700) end)
            File.chmod!(snapshot, 0o500)
            raise ArgumentError, private
          end)
        end
      end)

    assert log =~ "Published identity export cleanup failed (error File.Error/#{error.reason})"
    assert log =~ "previous export failed (error ArgumentError: exception raised)"
    refute log =~ private
    refute log =~ ctx.base
  end

  test "pending recovery loads published law and runs published checks without changing the merge",
       ctx do
    alias Tightbeam.{DB, Gateway, Rails, RailScript, Schema}

    db = start_supervised!({DB, path: ":memory:", name: DB})

    # Rail containment requires canonical write roots, including macOS /var aliases.
    {root, 0} = System.cmd("/bin/realpath", [ctx.root])
    ctx = %{ctx | base: Path.join(String.trim(root), "runtime")}

    for path <- ["rails/scripts", "rules"], do: File.mkdir_p!(Path.join(ctx.source, path))

    File.write!(Path.join(ctx.source, "rails/synthetic.toml"), """
    [[statute]]
    archetypes = ["agentic-engineering.coder"]
    name = "synthetic-published-gate"
    on = "tool-call"
    mode = "gate"
    tool = "Bash"
    pattern = "synthetic-forbidden"
    text = "synthetic published refusal"
    """)

    File.write!(Path.join(ctx.source, "rules/synthetic.toml"), """
    [[rule]]
    archetypes = ["agentic-engineering.coder"]
    name = "synthetic-published-check"
    verb = "post"
    text = "synthetic published check"
    [rule.check]
    script = "synthetic-check"
    returns = ["pass", "fresh"]
    [rule.check.effects]
    pass = "allow"
    fresh = "allow"
    """)

    script = Path.join(ctx.source, "rails/scripts/synthetic-check")
    File.write!(script, "#!/bin/sh\nprintf pass\n")
    File.chmod!(script, 0o755)
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")

    receipt =
      Identity.Provenance.receipts(ctx.base)
      |> Enum.find(&(&1.name == "agentic-engineering"))

    script_relative =
      Enum.find(receipt.paths, &String.ends_with?(&1, "rails/scripts/synthetic-check"))

    assert script_relative

    assert {:kungfu, "agentic-engineering"} =
             Identity.Provenance.owner_for_path(ctx.base, script_relative)

    delivered_script = Path.join(dir, script_relative)
    File.chmod!(delivered_script, 0o755)
    substrate_script = Path.join(dir, "rails/scripts/synthetic-check")
    File.mkdir_p!(Path.dirname(substrate_script))
    File.write!(substrate_script, "#!/bin/sh\nprintf wrong-source\n")
    File.chmod!(substrate_script, 0o755)
    git!(dir, ["add", script_relative, "rails/scripts/synthetic-check"])
    git!(dir, ["commit", "-m", "synthetic executable check"], "test")
    edit!(ctx.base, "agentic-engineering.coder", :guidance, "local customization", "test")
    :ok = Schema.ensure_all(db)
    File.mkdir_p!(Path.join(ctx.base, "bin"))
    File.cp!(Path.expand("cli/target/release/tightbeam"), Path.join(ctx.base, "bin/tightbeam"))

    call = %{
      verb: "post",
      origin: "user:test",
      principal: {:user, "test"},
      session_key: nil,
      params: %{}
    }

    assert [loaded] = Gateway.load_law!(%{base_dir: ctx.base}, ["post"])
    assert loaded.check.identity_path == script_relative
    refute Map.has_key?(loaded.check, :published_bytes)
    assert {:ok, "pass", "returned"} = RailScript.run(db, ctx.base, loaded, call, nil)

    # Normal execution resolves the bundle's file rather than the substrate
    # namesake and does not pin its bytes at load time.
    File.write!(delivered_script, "#!/bin/sh\nprintf fresh\n")
    assert {:ok, "fresh", "returned"} = RailScript.run(db, ctx.base, loaded, call, nil)
    File.write!(delivered_script, "#!/bin/sh\nprintf pass\n")

    hooks = Rails.hook_settings(:codex)
    File.write!(Path.join(ctx.source, "guidance/coder.md"), "incoming guidance")
    assert {:conflict, [_]} = relearn!(ctx.base, "test")
    index = File.read!(Path.join(dir, ".git/index"))
    merge = File.read!(Path.join(dir, ".git/MERGE_HEAD"))
    live = Identity.live_revision!(ctx.base)
    File.write!(Path.join(dir, "rails/synthetic.toml"), "unpublished invalid law")
    File.write!(Path.join(dir, "rules/synthetic.toml"), "unpublished invalid law")

    File.write!(
      delivered_script,
      "#!/bin/sh\nprintf unpublished\n"
    )

    assert [rule] = Gateway.load_law!(%{base_dir: ctx.base}, ["post"])
    assert Rails.hook_settings(:codex) == hooks
    assert rule.check.identity_path == script_relative
    assert rule.check.published_bytes == "#!/bin/sh\nprintf pass\n"
    assert rule.base_dir == ctx.base
    assert rule.identity_manifest_sha == live
    assert Path.wildcard(Path.join(ctx.base, ".identity-law-*")) == []
    assert File.read!(Path.join(dir, ".git/index")) == index
    assert File.read!(Path.join(dir, ".git/MERGE_HEAD")) == merge
    assert Identity.live_revision!(ctx.base) == live

    assert {:ok, "pass", "returned"} = RailScript.run(db, ctx.base, rule, call, nil)
    assert Path.wildcard(Path.join(ctx.base, "rails/scratch/*")) == []
  end

  test "recovery keeps invalid published law closed and preserves the merge",
       ctx do
    alias Tightbeam.{DB, Gateway}
    _db = start_supervised!({DB, path: ":memory:", name: DB})
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    File.mkdir_p!(Path.join(dir, "rules"))
    File.write!(Path.join(dir, "rules/invalid.toml"), "[[rule]]\nname = 'incomplete'\n")
    git!(dir, ["add", "rules/invalid.toml"])
    git!(dir, ["commit", "-m", "synthetic invalid published law"], "test")
    git!(dir, ["branch", "-f", "tightbeam/live", "HEAD"])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert [] = Gateway.load_law!(%{base_dir: ctx.base}, ["post"])
      end)

    assert log =~ "rule entry validation unavailable"

    assert Enum.any?(Tightbeam.Rules.status().unavailable_verbs, fn refusal ->
             refusal.file == "rules/invalid.toml" and refusal.reason =~ "missing or blank verb"
           end)

    assert {:deny, %{code: "rule_unavailable"}} =
             Tightbeam.Rules.evaluate(nil, %{verb: "post", origin: "user:test", params: %{}})

    edit!(ctx.base, "agentic-engineering.coder", :guidance, "local customization", "test")
    File.write!(Path.join(ctx.source, "guidance/coder.md"), "incoming guidance")
    assert {:conflict, [_]} = relearn!(ctx.base, "test")
    index = File.read!(Path.join(dir, ".git/index"))
    merge = File.read!(Path.join(dir, ".git/MERGE_HEAD"))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert [] = Gateway.load_law!(%{base_dir: ctx.base}, ["post"])
      end)

    assert log =~ "rule entry validation unavailable"

    assert Enum.any?(Tightbeam.Rules.status().unavailable_verbs, fn refusal ->
             refusal.file == "rules/invalid.toml" and refusal.reason =~ "missing or blank verb"
           end)

    assert {:deny, %{code: "rule_unavailable"}} =
             Tightbeam.Rules.evaluate(nil, %{verb: "post", origin: "user:test", params: %{}})

    assert Path.wildcard(Path.join(ctx.base, ".identity-law-*")) == []
    git!(dir, ["branch", "-D", "tightbeam/live"])

    assert_raise RuntimeError, ~r/git .* failed/, fn ->
      Gateway.load_law!(%{base_dir: ctx.base}, ["post"])
    end

    assert File.read!(Path.join(dir, ".git/index")) == index
    assert File.read!(Path.join(dir, ".git/MERGE_HEAD")) == merge
  end

  test "relearn surfaces a non-conflict merge failure with git's reason", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    live = Identity.live_revision!(ctx.base)
    hook = Path.join(dir, ".git/hooks/pre-merge-commit")

    File.write!(hook, """
    #!/bin/sh
    echo "pre-merge policy rejected relearn" >&2
    exit 1
    """)

    File.chmod!(hook, 0o755)

    result = relearn!(ctx.base, "test")

    assert {:error, message} = result
    assert message =~ "pre-merge policy rejected relearn"
    refute match?({:conflict, _paths}, result)
    assert Identity.live_revision!(ctx.base) == live
  end

  test "live is the only publication and one stamped OID cannot mix revisions", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    live = Identity.live_revision!(ctx.base)
    cwd = Path.join(ctx.root, "published")
    before = Identity.provision_at!(ctx.base, live, "agentic-engineering.coder", :codex, cwd)

    File.write!(Path.join(dir, "guidance/coder.md"), "main-only")
    File.write!(Path.join(dir, "skills/role-skill/SKILL.md"), "skill-main")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-m", "unpublished main"], "test")

    from_live = Identity.provision!(ctx.base, "agentic-engineering.coder", :codex, cwd)
    assert from_live.revision == live
    assert from_live.guidance =~ "role-v1"
    assert from_live.skills == %{"role-skill" => "skill-v1"}

    git!(dir, ["update-ref", "refs/heads/tightbeam/live", git!(dir, ["rev-parse", "main"]), live])
    advanced = Identity.live_revision!(ctx.base)
    assert advanced != live

    assert File.read!(Path.join(cwd, ".codex/skills/tightbeam__role-skill/SKILL.md")) ==
             "skill-v1"

    assert before.revision == live
    assert before.guidance =~ "role-v1"
    assert before.skills == %{"role-skill" => "skill-v1"}

    pinned = Identity.provision_at!(ctx.base, live, "agentic-engineering.coder", :codex, cwd)
    assert pinned.revision == live
    assert pinned.guidance =~ "role-v1"
    assert pinned.skills == %{"role-skill" => "skill-v1"}

    refreshed = Identity.provision!(ctx.base, "agentic-engineering.coder", :codex, cwd)
    assert refreshed.revision == advanced
    assert refreshed.guidance =~ "main-only"
    assert refreshed.skills == %{"role-skill" => "skill-main"}
  end

  test "learning engineering keeps the moved handoff reaction substrate-only", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")

    receipt =
      dir
      |> Path.join("kungfu/agentic-engineering/installed.toml")
      |> File.read!()
      |> Toml.decode!()

    reactions = ~w(row-reaction-handoff.toml)

    refute File.exists?(Path.join(dir, "rules/row-reaction-assignment-inactivity.toml"))
    # The 2-hour reminder is not shipped from 0.1.17.
    refute File.exists?(Path.join(dir, "rules/row-reaction-terminal-action.toml"))

    for name <- reactions do
      assert File.regular?(Path.join(dir, "rules/#{name}"))
      refute File.exists?(Path.join(dir, "kungfu/agentic-engineering/rules/#{name}"))
      refute "kungfu/agentic-engineering/rules/#{name}" in receipt["paths"]
    end
  end

  test "unlearn reference names stay qualified at the published receipt revision", ctx do
    learn_test_bundle!(ctx)
    published = Identity.live_revision!(ctx.base)

    assert Identity.bundle_archetype_names!(ctx.base, "agentic-engineering") ==
             ["agentic-engineering.coder"]

    # A pending unlearn removes the working receipt before replay checks for
    # sessions created since preparation. The prior revision remains authoritative.
    candidate = Identity.unlearn!(ctx.base, "agentic-engineering", "test")
    assert candidate.expected_prior == published

    assert Identity.bundle_archetype_names_at!(ctx.base, published, "agentic-engineering") ==
             ["agentic-engineering.coder"]
  end

  test "unlearn removes exactly the receipted bundle and relearn does not resurrect it", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    receipt_path = Path.join(dir, "kungfu/agentic-engineering/installed.toml")
    receipt = receipt_path |> File.read!() |> Toml.decode!()
    coder_manifest = Enum.find(receipt["paths"], &String.ends_with?(&1, "archetypes/coder.toml"))
    assert coder_manifest

    assert {:kungfu, "agentic-engineering"} =
             Provenance.owner_for_path(ctx.base, coder_manifest)

    assert revision = unlearn!(ctx.base, "agentic-engineering", "operator")
    assert revision == Identity.live_revision!(ctx.base)

    for relative <- receipt["paths"] do
      refute File.exists?(Path.join(dir, relative))
    end

    refute File.exists?(receipt_path)
    assert File.regular?(Path.join(dir, "archetypes/default.toml"))
    assert File.regular?(Path.join(dir, "guidance/operating-model.md"))
    assert git!(dir, ["log", "-1", "--format=%s"]) == "unlearn: agentic-engineering"

    assert {:ok, _revision} = relearn!(ctx.base, "operator")
    refute File.exists?(Path.join(dir, coder_manifest))
    refute File.exists?(receipt_path)
  end

  defp installed_coder_manifest_path!(base) do
    receipt = Enum.find(Provenance.receipts(base), &(&1.name == "agentic-engineering"))
    assert receipt
    relative = Enum.find(receipt.paths, &String.ends_with?(&1, "archetypes/coder.toml"))
    assert relative
    assert {:kungfu, "agentic-engineering"} = Provenance.owner_for_path(base, relative)
    Path.join([base, "identity", relative])
  end

  test "unlearn retains the product manual and removes empty bundle directories", ctx do
    Identity.init!(ctx.base)
    dir = Path.join(ctx.base, "identity")
    manual_path = "guidance/operating-manual.md"
    before = identity_tree(dir)

    assert {:ok, _revision} = learn!(ctx.base, "agentic-engineering", "operator")

    product_manual =
      Identity.revision_file_bytes!(ctx.base, "tightbeam/product-baseline", manual_path)

    assert unlearn!(ctx.base, "agentic-engineering", "operator")

    assert File.read!(Path.join(dir, manual_path)) == product_manual

    assert identity_tree(dir) ==
             Enum.sort_by(
               before ++ [{manual_path, {:file, product_manual}}],
               &elem(&1, 0)
             )

    refute File.dir?(Path.join(dir, "kungfu"))
  end

  test "unlearn keeps a bundle-created directory populated by the org", ctx do
    guard_base = Path.join(ctx.root, "guard")
    guard_dir = Path.join(guard_base, "identity")
    org_relative = "skills/role-skill/org.md"
    org_path = Path.join(guard_dir, org_relative)

    Identity.init!(guard_base)
    assert {:ok, _revision} = learn!(guard_base, "agentic-engineering", "operator")
    File.write!(org_path, "org-authored")
    git!(guard_dir, ["add", "--", org_relative])
    git!(guard_dir, ["commit", "-m", "identity: add org file"], "operator")

    assert unlearn!(guard_base, "agentic-engineering", "operator")
    assert File.read!(org_path) == "org-authored"
    assert File.dir?(Path.dirname(org_path))
  end

  test "unlearn tolerates a receipted path that is already absent", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    missing = "skills/role-skill/SKILL.md"

    File.rm!(Path.join(dir, missing))
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-m", "remove receipted path outside identity edit"], "operator")

    assert unlearn!(ctx.base, "agentic-engineering", "operator")
    refute File.exists?(Path.join(dir, missing))
    refute File.exists?(Path.join(dir, "kungfu/agentic-engineering/installed.toml"))
  end

  test "a customized path kept through a relearn deletion conflict remains owned", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    owned_path = "guidance/coder.md"
    absolute = Path.join(dir, owned_path)

    edit!(ctx.base, "agentic-engineering.coder", :guidance, "operator-kept guidance", "operator")
    File.rm!(Path.join(ctx.source, owned_path))

    assert {:conflict, [^owned_path]} = relearn!(ctx.base, "operator")
    assert File.read!(absolute) == "operator-kept guidance"
    git!(dir, ["add", "--", owned_path])
    assert resolve_relearn!(ctx.base, "operator")

    receipt =
      dir
      |> Path.join("kungfu/agentic-engineering/installed.toml")
      |> File.read!()
      |> Toml.decode!()

    assert owned_path in receipt["paths"]
    assert unlearn!(ctx.base, "agentic-engineering", "operator")
    refute File.exists?(absolute)
  end

  test "learning uncle-enzo and then unlearning agentic-engineering works while both claim a shared skill",
       ctx do
    # Both bundles ship the human-communication skill with the same bytes.
    shipped = Application.app_dir(:tightbeam, "priv/kungfu/uncle-enzo/skills/human-communication")
    File.cp_r!(shipped, Path.join(ctx.source, "skills/human-communication"))
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")

    shared = [
      "skills/human-communication/LICENSE-asd-ste100-skill",
      "skills/human-communication/SKILL.md"
    ]

    # The organization has its own copy of a file uncle-enzo also ships, so the
    # learn stops on a conflict and is finished with a resolve.
    own_path = "guidance/exec.md"
    File.write!(Path.join(dir, own_path), "org-authored guidance")
    git!(dir, ["add", "--", own_path])
    git!(dir, ["commit", "-m", "identity: add organization guidance"], "operator")

    assert {:conflict, [^own_path]} = learn!(ctx.base, "uncle-enzo", "operator")
    File.write!(Path.join(dir, own_path), "org-authored guidance")
    git!(dir, ["add", "--", own_path])
    assert resolve_relearn!(ctx.base, "operator")

    receipt_paths = fn name ->
      dir
      |> Path.join("kungfu/#{name}/installed.toml")
      |> File.read!()
      |> Toml.decode!()
      |> Map.fetch!("paths")
    end

    # Between the two documented steps both receipts list the shared files.
    for name <- ["agentic-engineering", "uncle-enzo"], path <- shared do
      assert path in receipt_paths.(name)
    end

    assert {:ok, _revision} = relearn!(ctx.base, "operator")

    # The upgrade rule check and a start whose conversion is not yet recorded
    # both read this state and must not stop on the shared files.
    assert Tightbeam.RulePreflight.run(ctx.base, :pending_upgrade).complete
    db = start_supervised!({Tightbeam.DB, path: ":memory:", name: nil})
    :ok = Tightbeam.Schema.ensure_all(db)

    assert %{"status" => "complete"} =
             Tightbeam.Identity.RailScopeMigration.run!(ctx.base, db)

    for name <- ["agentic-engineering", "uncle-enzo"], path <- shared do
      assert path in receipt_paths.(name)
    end

    assert unlearn!(ctx.base, "agentic-engineering", "operator")
    refute File.exists?(Path.join(dir, "kungfu/agentic-engineering/installed.toml"))

    for path <- shared do
      assert File.read!(Path.join(dir, path)) ==
               File.read!(Path.join(shipped, Path.basename(path)))

      assert path in receipt_paths.("uncle-enzo")
      assert Provenance.owner_for_path(ctx.base, path) == {:kungfu, "uncle-enzo"}
    end
  end

  test "an independently authored add/add winner is not receipted and survives unlearn", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")
    independent_path = "guidance/independent.md"
    absolute = Path.join(dir, independent_path)
    org_content = "org-authored guidance"

    File.write!(absolute, org_content)
    git!(dir, ["add", "--", independent_path])
    git!(dir, ["commit", "-m", "identity: add independent guidance"], "operator")
    File.write!(Path.join(ctx.source, independent_path), "newly shipped guidance")

    assert {:conflict, [^independent_path]} = relearn!(ctx.base, "operator")

    # Resolve the add/add conflict in the org's favor without using checkout:
    # the staged merge result itself is the provenance Identity must inspect.
    File.write!(absolute, org_content)
    git!(dir, ["add", "--", independent_path])
    assert resolve_relearn!(ctx.base, "operator")

    receipt =
      dir
      |> Path.join("kungfu/agentic-engineering/installed.toml")
      |> File.read!()
      |> Toml.decode!()

    refute independent_path in receipt["paths"]
    assert unlearn!(ctx.base, "agentic-engineering", "operator")
    assert File.read!(absolute) == org_content
  end

  test "removing a learned skill removes its path from the receipt", ctx do
    learn_test_bundle!(ctx)
    dir = Path.join(ctx.base, "identity")

    neutral_manifest = "name = \"coder\"\nskills = []\n"
    edit!(ctx.base, "agentic-engineering.coder", :manifest, neutral_manifest, "operator")
    edit!(ctx.base, "agentic-engineering.coder", {:skill, "role-skill", true}, nil, "operator")

    receipt =
      dir
      |> Path.join("kungfu/agentic-engineering/installed.toml")
      |> File.read!()
      |> Toml.decode!()

    refute "skills/role-skill/SKILL.md" in receipt["paths"]
    assert unlearn!(ctx.base, "agentic-engineering", "operator")
  end

  test "learn refuses seed-owned bundle paths and unknown names list shipped bundles", ctx do
    assert :initialized = Identity.init!(ctx.base)
    forbidden = Path.join(ctx.source, "archetypes/default.toml")
    File.write!(forbidden, "name = \"default\"\nskills = []\n")

    assert_raise ArgumentError, ~r/claims seed-owned path archetypes\/default.toml/, fn ->
      learn!(ctx.base, "agentic-engineering", "operator")
    end

    File.rm!(forbidden)

    error =
      assert_raise ArgumentError, fn ->
        learn!(ctx.base, "missing", "operator")
      end

    assert error.message =~ "unknown kungfu bundle missing"
    assert error.message =~ "available bundles: agentic-engineering"

    traversal =
      assert_raise ArgumentError, fn ->
        learn!(ctx.base, "../guidance", "operator")
      end

    assert traversal.message =~ "unknown kungfu bundle ../guidance"
    assert traversal.message =~ "available bundles: agentic-engineering"
  end

  test "legacy enriched roots preserve seed choices when product provenance is ambiguous", ctx do
    dir = build_legacy_org!(ctx)
    enriched_default = File.read!(Path.join(dir, "archetypes/default.toml"))

    assert :noop = Identity.init!(ctx.base)
    assert File.regular?(Path.join(dir, "kungfu/agentic-engineering/installed.toml"))
    assert File.read!(Path.join(dir, "archetypes/default.toml")) == enriched_default
    refute File.exists?(Path.join(dir, "archetypes/tour-guide.toml"))
    assert git!(dir, ["log", "-1", "--format=%s"]) == "learn-receipt: agentic-engineering"

    assert :noop = Identity.init!(ctx.base)

    assert git!(dir, ["log", "--format=%s"])
           |> String.split("\n", trim: true)
           |> Enum.count(&(&1 == "learn-receipt: agentic-engineering")) == 1

    live_before = Identity.live_revision!(ctx.base)

    conflicts = [
      "archetypes/default.toml",
      "guidance/operating-manual.md",
      "rails/github-auth.toml",
      "rails/tightbeam-probe.toml",
      "rules/harness-health-recovery.toml",
      "rules/harness-recovery-main-wake.toml",
      "rules/row-reaction-handoff.toml",
      "rules/row-reaction-work-items.toml"
    ]

    assert {:conflict, ^conflicts} = relearn!(ctx.base, "operator")
    assert Identity.live_revision!(ctx.base) == live_before

    provenance_conflicts = Identity.status(ctx.base).provenance_conflicts
    assert Enum.sort(Enum.map(provenance_conflicts, & &1["path"])) == Enum.sort(conflicts)

    expected_base_sources =
      Map.new(tl(conflicts), &{&1, "historical-base-unavailable"})
      |> Map.put("archetypes/default.toml", "legacy-upstream-history")

    assert Map.new(provenance_conflicts, &{&1["path"], &1["base_source"]}) ==
             expected_base_sources

    expected_base_presence = Map.new(conflicts, &{&1, &1 == "archetypes/default.toml"})

    assert Map.new(provenance_conflicts, &{&1["path"], &1["base"]["present"]}) ==
             expected_base_presence

    Enum.each(tl(conflicts), fn path ->
      refute File.exists?(Path.join(dir, path))
    end)

    File.write!(Path.join(dir, "archetypes/default.toml"), enriched_default)
    git!(dir, ["add", "--", "archetypes/default.toml"])

    Enum.each(tl(conflicts), fn path ->
      git!(dir, ["add", "-A", "--", path])
    end)

    assert resolve_relearn!(ctx.base, "operator")
    assert Identity.live_revision!(ctx.base) != live_before

    assert git!(dir, ["rev-parse", "tightbeam/product-baseline"]) ==
             git!(dir, ["rev-parse", "tightbeam/upstream"])

    assert File.read!(Path.join(dir, "archetypes/default.toml")) == enriched_default

    Enum.each(tl(conflicts), fn path ->
      refute File.exists?(Path.join(dir, path))
    end)

    receipt =
      dir
      |> Path.join("kungfu/agentic-engineering/installed.toml")
      |> File.read!()
      |> Toml.decode!()

    for doc <- ~w(capabilities.md intake.md preferred-models.md manifest.toml) do
      refute doc in receipt["paths"]
      assert "kungfu/agentic-engineering/#{doc}" in receipt["paths"]
      refute File.exists?(Path.join(dir, doc))
      assert File.regular?(Path.join(dir, "kungfu/agentic-engineering/#{doc}"))
    end

    neutral_default =
      Application.app_dir(:tightbeam, "priv/seed/archetypes/default.toml") |> File.read!()

    edit!(ctx.base, "default", :manifest, neutral_default, "operator")
    assert unlearn!(ctx.base, "agentic-engineering", "operator")
  end

  test "dirty legacy roots defer grandfather mint and refuse relearn until a clean boot", ctx do
    dir = build_legacy_org!(ctx)
    dirty = Path.join(dir, "dirty.md")
    File.write!(dirty, "operator work")

    log = capture_log(fn -> assert :noop = Identity.init!(ctx.base) end)
    assert log =~ "grandfather receipt mint deferred"
    refute File.exists?(Path.join(dir, "kungfu/agentic-engineering/installed.toml"))

    assert_raise ArgumentError, ~r/grandfather receipt mint is pending/, fn ->
      relearn!(ctx.base, "operator")
    end

    File.rm!(dirty)
    assert :noop = Identity.init!(ctx.base)
    assert File.regular?(Path.join(dir, "kungfu/agentic-engineering/installed.toml"))
  end

  defp write_source!(source, role, skill) do
    File.mkdir_p!(Path.join(source, "archetypes"))
    File.mkdir_p!(Path.join(source, "guidance"))
    File.mkdir_p!(Path.join(source, "skills/role-skill"))

    File.write!(Path.join(source, "archetypes/coder.toml"), """
    name = "coder"
    skills = ["role-skill"]

    [guidance]
    text = '#include "coder.md"'
    """)

    File.write!(Path.join(source, "guidance/coder.md"), role)
    File.write!(Path.join(source, "skills/role-skill/SKILL.md"), skill)

    for doc <- ~w(capabilities.md intake.md preferred-models.md manifest.toml) do
      File.cp!(
        Path.expand("test/support/fixtures/kungfu/agentic-engineering/#{doc}"),
        Path.join(source, doc)
      )
    end

    File.mkdir_p!(Path.join(source, "sentinels"))

    for file <- ~w(setup.md sentinels/landing-watch) do
      File.cp!(
        Path.expand("test/support/fixtures/kungfu/agentic-engineering/#{file}"),
        Path.join(source, file)
      )
    end
  end

  defp edit!(base, archetype, target, content, author) do
    base
    |> Identity.edit!(archetype, target, content, author)
    |> publish_candidate!(base)
  end

  defp unlearn!(base, name, author) do
    base
    |> Identity.unlearn!(name, author)
    |> publish_candidate!(base)
  end

  defp resolve_relearn!(base, author) do
    base
    |> Identity.resolve_relearn!(author)
    |> publish_candidate!(base)
  end

  defp learn!(base, name, author) do
    case Identity.learn!(base, name, author) do
      {:ok, candidate} -> {:ok, publish_candidate!(candidate, base)}
      other -> other
    end
  end

  defp relearn!(base, author) do
    case Identity.relearn!(base, author) do
      {:ok, candidate} -> {:ok, publish_candidate!(candidate, base)}
      other -> other
    end
  end

  defp publish_candidate!(candidate, base) when is_map(candidate) do
    assert {:ok, revision} = Identity.publish_live!(base, candidate)
    revision
  end

  # Git's auto-GC samples objects/17. These real SHA-1 blobs land there and
  # exceed the gc.auto=1 sample threshold, so a commit wants a repack.
  defp write_loose_objects!(ctx, dir) do
    for contents <- ~w(32 119 334) do
      path = Path.join(ctx.root, "loose-object")
      File.write!(path, contents)
      git!(dir, ["hash-object", "-w", path])
    end
  end

  # Every Git process Trace2 saw, in start order, by command name.
  defp git_commands(trace) do
    trace
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
    |> Enum.filter(&(&1["event"] == "cmd_name"))
    |> Enum.map(& &1["name"])
  end

  defp maintenance_commands(commands),
    do: Enum.filter(commands, &(&1 in ~w(maintenance gc repack)))

  defp learn_test_bundle!(ctx) do
    Identity.init!(ctx.base)
    assert {:ok, _revision} = learn!(ctx.base, "agentic-engineering", "test")
  end

  defp build_legacy_org!(ctx) do
    dir = Path.join(ctx.base, "identity")
    File.mkdir_p!(dir)
    git!(dir, ["init", "-b", "main"])

    for entry <- File.ls!(ctx.source) do
      File.cp_r!(Path.join(ctx.source, entry), Path.join(dir, entry))
    end

    File.write!(Path.join(dir, "archetypes/default.toml"), """
    name = "default"
    skills = []

    [guidance]
    text = '#include "coder.md"'
    """)

    File.cp!(
      Application.app_dir(:tightbeam, "priv/seed/guidance/operating-model.md"),
      Path.join(dir, "guidance/operating-model.md")
    )

    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-m", "learn: agentic-engineering"], "tightbeam")
    git!(dir, ["branch", "tightbeam/upstream"])
    git!(dir, ["branch", "tightbeam/live"])
    dir
  end

  defp tree_digest(path) do
    path
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&{Path.relative_to(&1, path), File.read!(&1)})
  end

  defp identity_tree(root), do: identity_tree(root, "")

  defp identity_tree(root, relative) do
    root
    |> Path.join(relative)
    |> File.ls!()
    |> Enum.sort()
    |> Enum.flat_map(fn entry ->
      if relative == "" and entry == ".git" do
        []
      else
        child_relative = if relative == "", do: entry, else: Path.join(relative, entry)
        child = Path.join(root, child_relative)

        if File.dir?(child) do
          [{child_relative, :directory} | identity_tree(root, child_relative)]
        else
          [{child_relative, {:file, File.read!(child)}}]
        end
      end
    end)
  end

  defp git!(dir, args, author \\ nil) do
    env =
      if author,
        do: [
          {"GIT_AUTHOR_NAME", author},
          {"GIT_AUTHOR_EMAIL", "test@tightbeam.invalid"},
          {"GIT_COMMITTER_NAME", author},
          {"GIT_COMMITTER_EMAIL", "test@tightbeam.invalid"}
        ],
        else: []

    case System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true) do
      {output, 0} -> String.trim_trailing(output)
      {output, status} -> raise "git failed #{status}: #{output}"
    end
  end
end
