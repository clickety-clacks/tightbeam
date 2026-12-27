defmodule Tightbeam.EnzoGitHubWorkflowTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Identity, Model, Org, Roles, Rules, Schema}

  @prefix "uncle-enzo/github-watch/"
  @pull "https://github.com/example/widget/pull/"
  @api "https://api.github.com/repos/example/widget/"
  @head String.duplicate("a", 40)
  @merge String.duplicate("b", 40)
  @head2 String.duplicate("c", 40)
  @group String.duplicate("d", 40)
  @backport_merge String.duplicate("e", 40)
  @fixture Path.expand("enzo_github_watch_test.py", __DIR__)
  @cli Path.expand("../cli/target/release/tightbeam", __DIR__)
  @bundles Path.expand("../priv/kungfu", __DIR__)
  @docs_rule Path.expand("../docs/saved-rules/docs-on-code-completion.toml", __DIR__)
  @e2e_rule Path.expand("../docs/saved-rules/e2e-on-code-completion.toml", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "enzo-workflow-#{System.unique_integer([:positive])}")
    base = Path.join(root, "org")
    prior = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, @bundles)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:tightbeam, :kungfu_bundle_root_dir, prior),
        else: Application.delete_env(:tightbeam, :kungfu_bundle_root_dir)

      Rules.load!(Path.join(root, "empty"), [])
      File.rm_rf!(root)
    end)

    assert {:ok, candidate} = Identity.learn!(base, "uncle-enzo", "test")
    assert {:ok, _} = Identity.publish_live!(base, candidate)
    refute "agentic-engineering" in Identity.public_kungfu_names(base)
    elected = "uncle-enzo.deliverator"
    snapshot = Identity.snapshot!(base, elected, :codex)
    assert snapshot.guidance =~ "Use the work item's destination"
    review = Identity.snapshot!(base, "uncle-enzo.generic", :codex)

    for skill <- ~w(change observe integrate release) do
      assert Map.has_key?(snapshot.skills, "enzo-github-" <> skill)
      assert Map.has_key?(review.skills, "enzo-github-" <> skill)
    end

    assert "tightbeam-dispatching" in snapshot.archetype.skills

    modifier = Identity.snapshot!(base, "uncle-enzo.e2e-modifier", :claude)
    assert modifier.guidance =~ "Prefer extending a journey test that already exists"
    assert modifier.guidance =~ "--verdict no-e2e-needed"
    assert modifier.archetype.defaults.model.effort == "medium"
    assert Map.has_key?(modifier.skills, "enzo-github-change")

    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',1,1)")

    for {session, archetype} <- [
          {"fixture-deliverator", elected},
          {"fixture-reviewer", "uncle-enzo.generic"},
          {"fixture-e2e-modifier", "uncle-enzo.e2e-modifier"}
        ] do
      Org.create(db, %{
        session_key: session,
        display_name: session,
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: archetype,
        host: "fixture-host",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-6.2-sol")
      })
    end

    handlers = Gateway.handlers(%{db: db, base_dir: base, wake_scheduler: :enzo_fixture})
    Rules.load!(base, Map.keys(handlers))

    router =
      Tightbeam.Wire.Router.init(
        db: db,
        base_dir: base,
        handlers: handlers,
        cli_token: "enzo-fixture-token",
        session_status: fn _ -> nil end
      )

    server =
      start_supervised!(
        {Bandit,
         plug: {Tightbeam.Wire.Router, router}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    {:ok, [[token]]} =
      DB.query(db, "SELECT cliToken FROM sessions WHERE sessionKey='fixture-deliverator'")

    url = "http://127.0.0.1:#{port}"

    session_dir = Path.join(root, "session")
    File.mkdir!(session_dir)

    File.write!(
      Path.join(session_dir, ".tightbeam-session"),
      JSON.encode!(%{url: url, token: token, sessionKey: "fixture-deliverator"})
    )

    bin = Path.join(root, "bin")
    File.mkdir!(bin)
    gh = Path.join(bin, "gh")

    File.write!(
      gh,
      "#!/bin/sh\n[ \"$1\" = api ] || exit 2\nshift\nexec python3 '#{@fixture}' --gh-fixture \"$@\"\n"
    )

    File.chmod!(gh, 0o700)

    env = [
      {"TIGHTBEAM_URL", nil},
      {"TIGHTBEAM_TOKEN", nil},
      {"TIGHTBEAM_BASE_DIR", base},
      {"TIGHTBEAM_AS_PROCESS", nil},
      {"GH_CONFIG_DIR", root},
      {"PATH", bin <> ":" <> Path.dirname(@cli) <> ":" <> System.get_env("PATH")},
      {"ENZO_FIXTURE_READS", Path.join(root, "github-reads")}
    ]

    %{db: db, root: root, base: base, env: env, url: url, session_dir: session_dir}
  end

  test "closed-window repair wakes persist across restarts through current-head settlement",
       ctx do
    scope = @pull <> "89"

    for event <- ["pr.repair-changed", "pr.observed-checks-terminal"] do
      cli!(ctx, [
        "sentinel",
        "subscribe",
        "--event",
        @prefix <> event,
        "--where",
        "scope=" <> scope,
        "--mode",
        "standing"
      ])
    end

    run!(ctx, "repair-start")
    assert [{^scope, @head, "repair-changed"}] = observations(ctx, "pr.repair-changed")
    assert observations(ctx, "pr.observed-checks-terminal") == []
    run!(ctx, "repair-start")
    assert length(observations(ctx, "pr.repair-changed")) == 1
    run!(ctx, "repair-conflict")
    assert length(observations(ctx, "pr.repair-changed")) == 2
    run!(ctx, "repair-new")
    assert {scope, @head2, "repair-changed"} in observations(ctx, "pr.repair-changed")
    run!(ctx, "repair-green")

    assert [{^scope, @head2, "observed-checks-terminal"}] =
             observations(ctx, "pr.observed-checks-terminal")

    assert length(observations(ctx, "pr.repair-changed")) == 4
    run!(ctx, "repair-green")

    assert {:ok, [[5]]} =
             DB.query(ctx.db, "SELECT count(*) FROM sentinel_subscription_wake_matches")
  end

  test "Enzo-only trunk queue separates head-check evidence and landing on a linked row", ctx do
    elect_evidence_rule!(ctx, :trunk)
    item = work!(ctx, "Trunk change")
    scope = @pull <> "17"

    attach(
      ctx,
      item,
      "github-target",
      ~s({"ref":"refs/heads/main","repo":"github.com/example/widget"})
    )

    attach(ctx, item, "github-pr", scope)
    subscribe(ctx, "pr.checks-completed", scope)
    subscribe(ctx, "pr.observed-checks-terminal", scope)
    run!(ctx, "trunk-open")

    assert [{^scope, @head, "required-checks-terminal"}] =
             observations(ctx, "pr.checks-completed")

    assert observations(ctx, "pr.merged") == []
    assert observations(ctx, "pr.observed-checks-terminal") == []

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM sentinel_subscription_wake_matches")

    run!(ctx, "trunk-all-terminal")
    run!(ctx, "trunk-all-terminal")

    assert [{^scope, @head, "observed-checks-terminal"}] =
             observations(ctx, "pr.observed-checks-terminal")

    assert {:ok, [[2]]} =
             DB.query(ctx.db, "SELECT count(*) FROM sentinel_subscription_wake_matches")

    refute File.read!(Path.join(ctx.root, "github-reads")) =~ "/timeline"

    run!(ctx, "trunk-h2")

    assert Enum.sort(observations(ctx, "pr.checks-completed")) ==
             [
               {scope, @head, "required-checks-terminal"},
               {scope, @head2, "required-checks-terminal"}
             ]

    assert observations(ctx, "pr.merged") == []

    group_endpoint = "repos/example/widget/commits/" <> @group <> "/check-runs"

    assert %{"check_runs" => [%{"conclusion" => "success"} | _]} =
             github_fixture_read!(ctx, "trunk-h2", group_endpoint)

    merged = @pull <> "17"
    subscribe(ctx, "pr.merged", merged)
    run!(ctx, "trunk-merged-h2")
    run!(ctx, "trunk-merged-h2")
    assert [{^merged, @merge, "merged"}] = observations(ctx, "pr.merged")

    attach(
      ctx,
      item,
      "github-integration",
      ~s({"oid":"#{@merge}","pr":17,"ref":"refs/heads/main","repo":"github.com/example/widget"})
    )

    group_evidence = "https://github.com/example/widget/commit/" <> @group <> "/checks"
    attach(ctx, item, "github-evidence", [scope <> "/checks", group_evidence])
    complete_with_evidence!(ctx, item, "code", group_evidence)
    assert_feature_owner(ctx, item)
    assert %{"uncle-enzo/github-pr" => [^scope]} = metadata(ctx, item)
    assert observations(ctx, "release.published") == []

    assert {:ok, [[4]]} =
             DB.query(ctx.db, "SELECT count(*) FROM sentinel_subscription_wake_matches")
  end

  test "Enzo-only backport keeps advisory failure, integration, and tag publication distinct",
       ctx do
    elect_evidence_rule!(ctx, :release)
    item = work!(ctx, "Release backport")
    sibling = work!(ctx, "Unrelated follow-up")
    target = ~s({"ref":"refs/heads/release/2.x","repo":"github.com/example/widget"})
    main = ~s({"ref":"refs/heads/main","repo":"github.com/example/widget"})
    attach(ctx, item, "github-target", [main, target])
    trunk = @pull <> "81"
    closed = @pull <> "89"
    merged = @pull <> "92"
    branch = @api <> "git/ref/heads/release%2F2.x"
    tag = @api <> "git/ref/tags/v2.3.1"
    release = @api <> "releases/tags/v2.3.1"
    subscribe(ctx, "pr.merged", trunk)
    subscribe(ctx, "pr.closed", closed)
    subscribe(ctx, "branch.check-failed", branch)
    run!(ctx, "backport-transition-draft")
    assert [{^branch, @backport_merge, nil}] = observations(ctx, "branch.check-failed")
    assert [{^closed, "", "closed-unmerged"}] = observations(ctx, "pr.closed")
    assert [{^trunk, @merge, "merged"}] = observations(ctx, "pr.merged")
    refute metadata(ctx, item)["uncle-enzo/github-integration"]

    subscribe(ctx, "pr.merged", merged)
    subscribe(ctx, "tag.observed", tag)
    subscribe(ctx, "release.published", release)
    run!(ctx, "backport-transition-draft")
    assert [{^tag, @backport_merge, "resolved"}] = observations(ctx, "tag.observed")
    assert observations(ctx, "release.published") == []

    assert Enum.sort(observations(ctx, "pr.merged")) ==
             [{trunk, @merge, "merged"}, {merged, @backport_merge, "merged"}]

    run!(ctx, "backport-transition-published")
    run!(ctx, "backport-transition-published")
    assert [{^release, @backport_merge, "published"}] = observations(ctx, "release.published")
    attach(ctx, item, "github-pr", [trunk, closed, merged])

    attach(
      ctx,
      item,
      "github-integration",
      ~s({"oid":"#{@backport_merge}","pr":92,"ref":"refs/heads/release/2.x","repo":"github.com/example/widget"})
    )

    attach(ctx, item, "github-evidence", [tag, release])
    complete_with_evidence!(ctx, item, "release", release)
    assert_feature_owner(ctx, item)
    assert %{"uncle-enzo/github-target" => [^main, ^target]} = metadata(ctx, item)
    assert metadata(ctx, sibling) == %{}
  end

  test "standing issue demand starts the real process observer with recovery visibility", ctx do
    executive = Identity.snapshot!(ctx.base, "uncle-enzo.exec", :codex)
    assert Map.has_key?(executive.skills, "enzo-github-intake")

    assert %{"id" => _} =
             cli!(ctx, [
               "sentinel",
               "subscribe",
               "--event",
               @prefix <> "issue.changed",
               "--where",
               "repo=github.com/example/widget",
               "--where",
               "label=ready",
               "--mode",
               "standing"
             ])

    run!(ctx, "issues")

    assert {:ok, [[count]]} =
             DB.query(ctx.db, "SELECT count(*) FROM condition_facts WHERE kind=?1", [
               @prefix <> "issue.changed"
             ])

    assert count > 0
    run!(ctx, "issues")

    assert {:ok, [[^count]]} =
             DB.query(ctx.db, "SELECT count(*) FROM condition_facts WHERE kind=?1", [
               @prefix <> "issue.changed"
             ])

    # The real gh CLI reports a 304 with exit status 1. Unchanged comments
    # must not prevent a simultaneous issue text edit or reopen from posting.
    run!(ctx, "issues-edited")
    run!(ctx, "issues-reopened")

    assert {:ok, rows} =
             DB.query(ctx.db, "SELECT payload FROM condition_facts WHERE kind=?1", [
               @prefix <> "issue.changed"
             ])

    changes =
      for [payload] <- rows do
        payload
        |> JSON.decode!()
        |> Map.fetch!("observation")
        |> JSON.decode!()
        |> Map.fetch!("change")
      end

    assert "edited" in changes
    assert "reopened" in changes
    refute "comment" in changes
  end

  # This is a scripted operator following the shipped intake skill, not an
  # autonomous model executing that skill. All record mutations use the real CLI.
  test "issue intake resumes keyed creation and routes edits to the replacement owner", ctx do
    original = "Preserve my request and its original constraints"
    source = ~s({"id":4200,"url":"https://github.com/example/widget/issues/42"})

    create = [
      "work-item-create",
      "--owner",
      "owner",
      "--key",
      "enzo:github.com:issue:4200",
      "--title",
      "example/widget#42 Preserve my request",
      "--memento",
      "uncle-enzo/github-issue=" <> source
    ]

    item = cli!(ctx, create)["id"]
    cli!(ctx, ["work-item-update", item, "--body", original])

    # A new CLI process after creation returns the original row, including body.
    assert cli!(ctx, create)["id"] == item

    assert %{"workItem" => %{"body" => ^original, "deliveryOwnerSessionKey" => nil}} =
             cli!(ctx, ["work-item-get", item])

    cli!(ctx, [
      "work-item-handoff",
      "--work-item",
      item,
      "--delivery-owner",
      "fixture-deliverator",
      "--brief",
      original
    ])

    assert %{"workItem" => %{"deliveryOwnerSessionKey" => "fixture-deliverator"}} =
             cli!(ctx, ["work-item-get", item])

    cli!(ctx, [
      "work-item-handoff",
      "--work-item",
      item,
      "--delivery-owner",
      "fixture-reviewer",
      "--brief",
      original
    ])

    assert cli!(ctx, create)["id"] == item
    detail = cli!(ctx, ["work-item-get", item])
    owner = detail["workItem"]["deliveryOwnerSessionKey"]
    assert owner == "fixture-reviewer"

    update = [
      "wake",
      "--session",
      owner,
      "--key",
      item <> ":comment-70-v2:" <> owner,
      "--prompt",
      "Edited question for " <> item <> ": preserve original constraints"
    ]

    cli!(ctx, update)
    cli!(ctx, update)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM wakes WHERE sessionKey=?1 AND prompt LIKE ?2",
               [owner, "Edited question for " <> item <> "%"]
             )

    assert cli!(ctx, ["work-item-get", item])["workItem"]["body"] == original

    # Finish coordination, then reopen the same item with fresh custody.
    assert {:ok, cards} =
             DB.query(
               ctx.db,
               "SELECT id,holderKey FROM assignments WHERE workItemId=?1 AND state='open'",
               [item]
             )

    for [id, holder] <- cards do
      cli!(session_context(ctx, holder), [
        "attest",
        id,
        "--kind",
        "completion",
        "--note",
        "Delivered"
      ])
    end

    attach(ctx, item, "github-issue-routed", ~s({"lastReopenId":90,"state":"open"}))
    cli!(ctx, ["work-item-close", item, "--reason", "completed"])
    # A replayed source request retains both completion and the consumed reopen
    # boundary. The scripted executive reads these before choosing to reopen.
    assert cli!(ctx, create)["id"] == item
    assert cli!(ctx, ["work-item-get", item])["workItem"]["state"] == "closed"

    assert metadata(ctx, item)["uncle-enzo/github-issue-routed"] ==
             [~s({"lastReopenId":90,"state":"open"})]

    cli!(ctx, ["work-item-reopen", item])

    cli!(ctx, [
      "work-item-handoff",
      "--work-item",
      item,
      "--delivery-owner",
      owner,
      "--brief",
      "Reopened question on the original request"
    ])

    assert cli!(ctx, create)["id"] == item

    assert %{"workItem" => %{"state" => "open", "body" => ^original}} =
             cli!(ctx, ["work-item-get", item])

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignments WHERE workItemId=?1 AND holderKey=?2 AND state='open'",
               [item, owner]
             )
  end

  test "authorized issue comment retains its PR link through lost response and release edit",
       ctx do
    # Script the authorized delivery owner's documented actions against a
    # synthetic GitHub endpoint; this does not run an autonomous intake agent.
    marker = "<!-- uncle-enzo:github-issue:4200 -->"
    pr_body = marker <> "\nProposed change: " <> @pull <> "17"

    published =
      pr_body <> "\nReleased in v2.3.1: https://github.com/example/widget/releases/tag/v2.3.1"

    env = [{"ENZO_FIXTURE_COMMENT_STORE", Path.join(ctx.root, "comments.json")} | ctx.env]

    api = fn args ->
      System.cmd(Path.join(ctx.root, "bin/gh"), ["api" | args],
        cd: ctx.root,
        env: env,
        stderr_to_stdout: true
      )
    end

    endpoint = "repos/example/widget/issues/42/comments"
    assert {"[]\n", 0} = api.([endpoint])

    # GitHub accepted the first write but the response was lost.
    assert {_, 1} = api.([endpoint, "--method", "POST", "--field", "body=" <> pr_body])
    {readback, 0} = api.([endpoint])
    assert [%{"id" => 700, "body" => ^pr_body, "html_url" => permalink}] = JSON.decode!(readback)

    {updated, 0} =
      api.([
        "repos/example/widget/issues/comments/700",
        "--method",
        "PATCH",
        "--field",
        "body=" <> published
      ])

    assert %{"id" => 700, "body" => ^published} = JSON.decode!(updated)
    {readback, 0} = api.([endpoint])
    assert [%{"id" => 700, "body" => ^published}] = JSON.decode!(readback)
    item = work!(ctx, "Issue comment publication evidence")
    attach(ctx, item, "github-evidence", permalink)
    assert metadata(ctx, item)["uncle-enzo/github-evidence"] == [permalink]
  end

  defp elect_evidence_rule!(ctx, pattern) do
    identity = Path.join(ctx.base, "identity")
    templates = ["integration-evidence.toml"]

    templates =
      if pattern == :release, do: templates ++ ["independent-revision.toml"], else: templates

    for name <- templates do
      template = Path.join([identity, "skills", "enzo-github-integrate", name])
      data = File.read!(template)

      data =
        if pattern == :release do
          String.replace(
            data,
            ~s(  { fact = "attest.kind", op = "eq", value = "completion" },),
            ~s(  { fact = "attest.kind", op = "eq", value = "completion" },) <>
              ~s(\n  { fact = "assignment.effect_kind", op = "eq", value = "release" },)
          )
        else
          data
        end

      File.write!(Path.join([identity, "rules", "local-" <> name]), data)
    end

    prior = Identity.live_revision!(ctx.base)
    git!(identity, ["add", "-A"])

    git!(identity, [
      "-c",
      "user.name=Fixture",
      "-c",
      "user.email=fixture@example.test",
      "commit",
      "-m",
      "Elect evidence rule"
    ])

    revision = git!(identity, ["rev-parse", "HEAD"])

    assert {:ok, ^revision} =
             Identity.publish_live!(ctx.base, %{
               candidate_revision: revision,
               expected_prior: prior
             })

    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base})
    Rules.load!(ctx.base, Map.keys(handlers))
  end

  test "the docs rule refuses a code completion in its subtree until it names its docs", ctx do
    previous = Application.get_env(:tightbeam, :subtree_rules)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :subtree_rules),
        else: Application.put_env(:tightbeam, :subtree_rules, previous)
    end)

    Application.put_env(:tightbeam, :subtree_rules, true)
    Roles.create!(ctx.db, "exec:fixture", "owner", "fixture-deliverator")
    File.cp!(@docs_rule, Path.join(ctx.session_dir, "docs.toml"))

    assert %{"rules" => [%{"name" => "docs-on-code-completion"}]} =
             cli!(ctx, ["rule", "set", "--role", "exec:fixture", "--file", "docs.toml"])

    item = work!(ctx, "Docs line on code completion")
    remedy = "--memento uncle-enzo/docs-updated=<docs you changed>"
    other = "--memento uncle-enzo/no-docs-needed=<reason>"
    state = fn id -> DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [id]) end

    complete = fn ctx, effect_kind, extra ->
      id =
        cli!(ctx, [
          "assign",
          "--subject",
          "Change " <> effect_kind,
          "--session",
          ctx.holder,
          "--work-item",
          item,
          "--effect-kind",
          effect_kind
        ])
        |> Map.fetch!("id")

      {id, ["attest", id, "--kind", "completion", "--note", "Done"] ++ extra}
    end

    inside = Map.put(ctx, :holder, "fixture-deliverator")

    {bare, args} = complete.(inside, "code", [])
    {refusal, status} = run_cli(ctx, args)
    assert status != 0
    assert refusal =~ remedy
    assert refusal =~ other
    assert {:ok, [["open"]]} = state.(bare)

    assert %{"attest" => _} = cli!(ctx, ["attest", bare, "--kind", "progress", "--note", "Half"])

    docs = "operating manual; tightbeam-dispatching skill"
    filed = cli!(ctx, args ++ ["--memento", "uncle-enzo/docs-updated=" <> docs])
    assert {:ok, [["closed"]]} = state.(bare)

    assert metadata_for(ctx, "attest:" <> filed["attest"]["id"])["uncle-enzo/docs-updated"] ==
             [docs]

    {none, args} =
      complete.(inside, "code", ["--memento", "uncle-enzo/no-docs-needed=internal refactor"])

    assert %{"attest" => _} = cli!(ctx, args)
    assert {:ok, [["closed"]]} = state.(none)

    for effect_kind <- ~w(policy release live_mutation evidence coordination) do
      {id, args} = complete.(inside, effect_kind, [])
      assert %{"attest" => _} = cli!(ctx, args)
      assert {:ok, [["closed"]]} = state.(id)
    end

    # A code assignment opened outside the role's subtree is not covered.
    outside = reviewer_context(ctx) |> Map.put(:holder, "fixture-reviewer")
    {id, args} = complete.(outside, "code", [])
    assert %{"attest" => _} = cli!(outside, args)
    assert {:ok, [["closed"]]} = state.(id)
  end

  test "the e2e rule refuses a code completion in its subtree until a separate agent answers for its e2e tests",
       ctx do
    previous = Application.get_env(:tightbeam, :subtree_rules)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :subtree_rules),
        else: Application.put_env(:tightbeam, :subtree_rules, previous)
    end)

    Application.put_env(:tightbeam, :subtree_rules, true)
    Roles.create!(ctx.db, "exec:fixture", "owner", "fixture-deliverator")
    File.cp!(@e2e_rule, Path.join(ctx.session_dir, "e2e.toml"))

    assert %{"rules" => [%{"name" => "e2e-on-code-completion"}]} =
             cli!(ctx, ["rule", "set", "--role", "exec:fixture", "--file", "e2e.toml"])

    item = work!(ctx, "E2E line on code completion")
    remedy = "--verdict e2e-updated"
    other = "--memento uncle-enzo/no-e2e-needed=<reason>"
    state = fn id -> DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [id]) end

    complete = fn ctx, effect_kind, extra ->
      id =
        cli!(ctx, [
          "assign",
          "--subject",
          "Change " <> effect_kind,
          "--session",
          ctx.holder,
          "--work-item",
          item,
          "--effect-kind",
          effect_kind
        ])
        |> Map.fetch!("id")

      {id, ["attest", id, "--kind", "completion", "--note", "Done"] ++ extra}
    end

    inside = Map.put(ctx, :holder, "fixture-deliverator")

    {bare, args} = complete.(inside, "code", [])
    {refusal, status} = run_cli(ctx, args)
    assert status != 0
    assert refusal =~ remedy
    assert refusal =~ other
    assert {:ok, [["open"]]} = state.(bare)

    # The builder's own word, in a memento or a verdict, does not count.
    tests = "journeys/signup.spec.ts"
    updated = ["--memento", "uncle-enzo/e2e-updated=" <> tests]
    assert {_, status} = run_cli(ctx, args ++ updated)
    assert status != 0

    own =
      ["attest", bare, "--kind", "verdict", "--verdict", "e2e-updated", "--note", "Mine"] ++
        updated

    assert %{"attest" => _} = cli!(ctx, own)
    assert {_, status} = run_cli(ctx, args)
    assert status != 0

    linked = fn builder, holder ->
      cli!(ctx, [
        "assign",
        "--subject",
        "E2E for " <> @pull <> "7",
        "--session",
        holder,
        "--work-item",
        item,
        "--reviews",
        builder
      ])
      |> Map.fetch!("id")
    end

    # Neither does a linked assignment the builder holds itself.
    self_held = linked.(bare, "fixture-deliverator")

    cli!(
      ctx,
      ["attest", self_held, "--kind", "verdict", "--verdict", "e2e-updated", "--note", "Mine"] ++
        updated
    )

    assert {_, status} = run_cli(ctx, args)
    assert status != 0

    # A separate agent's code review alone does not answer for the e2e tests.
    reviewer = reviewer_context(ctx)
    code_review = linked.(bare, "fixture-reviewer")

    cli!(reviewer, [
      "attest",
      code_review,
      "--kind",
      "verdict",
      "--verdict",
      "reviewed-clean",
      "--note",
      "Read the diff"
    ])

    assert {_, status} = run_cli(ctx, args)
    assert status != 0

    # The e2e modifier's verdict on its linked assignment does, and a later
    # code review does not undo it.
    tester = session_context(ctx, "fixture-e2e-modifier")
    e2e = linked.(bare, "fixture-e2e-modifier")

    filed =
      cli!(
        tester,
        ["attest", e2e, "--kind", "verdict", "--verdict", "e2e-updated", "--note", "Extended"] ++
          updated
      )

    assert metadata_for(ctx, "attest:" <> filed["attest"]["id"])["uncle-enzo/e2e-updated"] ==
             [tests]

    # Its own completion is not held to the rule.
    assert %{"attest" => _} =
             cli!(tester, ["attest", e2e, "--kind", "completion", "--note", "Done"])

    cli!(reviewer, [
      "attest",
      code_review,
      "--kind",
      "verdict",
      "--verdict",
      "reviewed-clean",
      "--note",
      "Read the tests"
    ])

    assert %{"attest" => _} = cli!(ctx, args)
    assert {:ok, [["closed"]]} = state.(bare)

    # So does its verdict that no test needs to change.
    {covered, args} = complete.(inside, "code", [])
    e2e = linked.(covered, "fixture-e2e-modifier")
    reason = ["--memento", "uncle-enzo/no-e2e-needed=signup journey covers it"]
    verdict = ["attest", e2e, "--kind", "verdict", "--verdict", "no-e2e-needed", "--note", "Read"]
    assert %{"attest" => _} = cli!(tester, verdict ++ reason)
    assert %{"attest" => _} = cli!(ctx, args)
    assert {:ok, [["closed"]]} = state.(covered)

    {none, args} =
      complete.(inside, "code", ["--memento", "uncle-enzo/no-e2e-needed=build script only"])

    assert %{"attest" => _} = cli!(ctx, args)
    assert {:ok, [["closed"]]} = state.(none)

    {policy, args} = complete.(inside, "policy", [])
    assert %{"attest" => _} = cli!(ctx, args)
    assert {:ok, [["closed"]]} = state.(policy)

    # A code assignment opened outside the role's subtree is not covered.
    outside = Map.put(reviewer, :holder, "fixture-reviewer")
    {id, args} = complete.(outside, "code", [])
    assert %{"attest" => _} = cli!(outside, args)
    assert {:ok, [["closed"]]} = state.(id)
  end

  defp git!(directory, args) do
    {output, 0} = System.cmd("git", args, cd: directory, stderr_to_stdout: true)
    String.trim(output)
  end

  defp complete_with_evidence!(ctx, item, effect_kind, evidence) do
    target = metadata(ctx, item)["uncle-enzo/github-target"] |> List.last()

    assignment =
      cli!(ctx, [
        "assign",
        "--subject",
        "Verify integration",
        "--session",
        "fixture-deliverator",
        "--work-item",
        item,
        "--effect-kind",
        effect_kind,
        "--memento",
        "uncle-enzo/github-target=" <> target
      ])

    id = Map.fetch!(assignment, "id")
    args = ["attest", id, "--kind", "completion", "--note", "Verified the observed integration"]

    if effect_kind != "release" do
      refused_completion!(ctx, id, args, "Attach the repository evidence")
    end

    evidenced = args ++ ["--memento", "uncle-enzo/github-evidence=" <> evidence]

    args =
      if effect_kind == "release" do
        revision = "https://github.com/example/widget/commit/" <> @head
        exact = ["--memento", "uncle-enzo/github-revision=" <> revision]
        candidate = evidenced ++ exact
        refused_completion!(ctx, id, candidate, "Record the independent linked review")
        independent_review!(ctx, item, id, revision)
        refused_completion!(ctx, id, args ++ exact, "Attach the repository evidence")

        stale = "https://github.com/example/widget/commit/" <> @head2

        refused_completion!(
          ctx,
          id,
          evidenced ++ ["--memento", "uncle-enzo/github-revision=" <> stale],
          "matching exact revision mementos"
        )

        candidate
      else
        evidenced
      end

    filed = cli!(ctx, args)
    attest = filed["attest"]["id"]

    assert {:ok, [["closed"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [id])

    assert metadata_for(ctx, "attest:" <> attest)["uncle-enzo/github-evidence"] == [evidence]
  end

  defp refused_completion!(ctx, id, args, message) do
    {refusal, status} = run_cli(ctx, args)
    assert status != 0
    assert refusal =~ message
    assert {:ok, [["open"]]} = DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [id])

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM attests WHERE assignmentId=?1", [id])
  end

  defp independent_review!(ctx, item, integration, revision) do
    review =
      cli!(ctx, [
        "assign",
        "--subject",
        "Independently verify the exact backport revision",
        "--session",
        "fixture-reviewer",
        "--work-item",
        item,
        "--reviews",
        integration,
        "--effect-kind",
        "review"
      ])

    review_id = Map.fetch!(review, "id")
    reviewer = reviewer_context(ctx)

    verdict =
      cli!(reviewer, [
        "attest",
        review_id,
        "--kind",
        "verdict",
        "--verdict",
        "reviewed-clean",
        "--note",
        "The synthetic backport satisfies the bounded compatibility criteria",
        "--memento",
        "uncle-enzo/github-revision=" <> revision
      ])

    assert metadata_for(ctx, "attest:" <> verdict["attest"]["id"])["uncle-enzo/github-revision"] ==
             [revision]

    assert_feature_owner(ctx, item)
  end

  defp reviewer_context(ctx), do: session_context(ctx, "fixture-reviewer")

  defp session_context(ctx, key) do
    assert {:ok, [[token]]} =
             DB.query(ctx.db, "SELECT cliToken FROM sessions WHERE sessionKey=?1", [key])

    root = Path.join(ctx.root, key)
    File.mkdir!(root)

    File.write!(
      Path.join(root, ".tightbeam-session"),
      JSON.encode!(%{url: ctx.url, token: token, sessionKey: key})
    )

    %{ctx | session_dir: root}
  end

  defp work!(ctx, title) do
    item = cli!(ctx, ["work-item-create", "--title", title]) |> Map.fetch!("id")
    cli!(ctx, ["work-item-update", item, "--delivery-owner", "fixture-deliverator"])
    assert_feature_owner(ctx, item)
    item
  end

  defp assert_feature_owner(ctx, item) do
    assert {:ok, [["fixture-deliverator"]]} =
             DB.query(ctx.db, "SELECT deliveryOwnerSessionKey FROM work_items WHERE id=?1", [item])
  end

  defp subscribe(ctx, event, scope) do
    assert %{"id" => id} =
             cli!(ctx, [
               "sentinel",
               "subscribe",
               "--event",
               @prefix <> event,
               "--where",
               "scope=" <> scope
             ])

    assert is_binary(id)
  end

  defp attach(ctx, item, name, values) do
    args = ["memento-set", "--record", "work_item:" <> item, "--name", "uncle-enzo/" <> name]
    args = args ++ Enum.flat_map(List.wrap(values), &["--value", &1])
    assert %{"mementos" => %{}} = cli!(ctx, args)
  end

  defp metadata(ctx, item), do: metadata_for(ctx, "work_item:" <> item)
  defp metadata_for(ctx, record), do: cli!(ctx, ["mementos", "--record", record])["mementos"]

  defp run_cli(ctx, args),
    do: System.cmd(@cli, args, cd: ctx.session_dir, env: ctx.env, stderr_to_stdout: true)

  defp cli!(ctx, args) do
    {output, status} = run_cli(ctx, args)
    assert status == 0, output
    JSON.decode!(output)
  end

  defp github_fixture_read!(ctx, pattern, endpoint) do
    env = Map.put(Map.new(ctx.env), "ENZO_FIXTURE_PATTERN", pattern)
    {output, 0} = System.cmd("python3", [@fixture, "--gh-fixture", endpoint], env: env)
    JSON.decode!(output)
  end

  defp run!(ctx, pattern) do
    program = Path.join(ctx.base, "identity/kungfu/uncle-enzo/sentinels/github-watch")
    env = Map.new(ctx.env)

    env =
      Map.merge(env, %{
        "TIGHTBEAM_URL" => ctx.url,
        "TIGHTBEAM_TOKEN" => "enzo-fixture-token",
        "TIGHTBEAM_AS_PROCESS" => "sentinel:uncle-enzo/github-watch",
        "ENZO_FIXTURE_PATTERN" => pattern
      })

    {output, status} =
      System.cmd("python3", [program, "--once"], cd: ctx.root, env: env, stderr_to_stdout: true)

    IO.write(output)
    assert status == 0, output
  end

  defp observations(ctx, suffix) do
    assert {:ok, rows} =
             DB.query(ctx.db, "SELECT origin,payload FROM condition_facts WHERE kind=?1", [
               @prefix <> suffix
             ])

    for [origin, payload] <- rows do
      assert origin == "process:sentinel:uncle-enzo/github-watch"

      %{"scope" => scope, "revision" => revision, "observation" => observation} =
        JSON.decode!(payload)

      {scope, revision, JSON.decode!(observation)["state"]}
    end
  end
end
