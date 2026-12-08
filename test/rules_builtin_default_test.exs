defmodule Tightbeam.RulesBuiltinDefaultTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, Devices, Gateway, HarnessHealth, Identity, Ledger, Model, Org, Rules}

  @notice "assignment-terminal-handoff"
  @notice_path "rules/row-reaction-handoff.toml"
  @recovery "harness-health-recovery"
  @recovery_path "rules/harness-health-recovery.toml"
  @owner "fixture-owner"
  @host "build-host"
  @model "claude-opus-5-5"
  @shapes Path.expand("fixtures/identity-seed-shapes", __DIR__)
  @seed Path.expand("../priv/seed", __DIR__)

  setup do
    base = Path.join(System.tmp_dir!(), "builtin-default-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    db = start_supervised!({Tightbeam.DB, path: ":memory:", name: nil})
    :ok = Tightbeam.Schema.ensure_all(db)
    %{base: base, dir: Path.join(base, "identity"), db: db}
  end

  test "the notice rule belongs to no kungfu bundle, so retiring one cannot remove it" do
    assert File.regular?(Path.join(@seed, @notice_path))

    holders =
      [__DIR__, "..", "priv", "kungfu", "*", "**", "*.toml"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.filter(&(File.read!(&1) =~ @notice))

    assert holders == []
  end

  for shape <- ["0.1.15", "0.1.16"] do
    test "an identity shaped like #{shape} gets the built-in notice rule with no step and no write",
         ctx do
      init_shape!(ctx.base, unquote(shape))
      before = repo_state(ctx.dir)
      refute @notice in reaction_names(ctx.base, false)

      log = capture_log(fn -> assert @notice in reaction_names(ctx.base, true) end)

      assert log =~ "built-in default rule #{@notice} is in use"
      assert log =~ "tightbeam identity relearn"
      # Nothing was written to the identity: refs, tree and status are as they were.
      assert repo_state(ctx.dir) == before
      refute File.exists?(Path.join(ctx.dir, @notice_path))
    end
  end

  test "a fresh install already has the rule, so no built-in is used", ctx do
    assert :initialized = Identity.init!(ctx.base)

    log = capture_log(fn -> assert @notice in reaction_names(ctx.base, true) end)

    refute log =~ "built-in default"
  end

  test "an edited live copy wins and is not overridden", ctx do
    assert :initialized = Identity.init!(ctx.base)
    path = Path.join(ctx.dir, @notice_path)

    File.write!(
      path,
      String.replace(
        File.read!(path),
        ~s(family = "terminal-handoff"),
        ~s(family = "operator-family")
      )
    )

    before = File.read!(path)

    log =
      capture_log(fn ->
        assert [reaction] = reactions(ctx.base, true) |> Enum.filter(&(&1.name == @notice))
        assert reaction.family == "operator-family"
      end)

    refute log =~ "built-in default"
    assert File.read!(path) == before
  end

  for rule_path <- ["kungfu/sample/rules/child-notice.toml", @notice_path] do
    test "the substrate fallback coexists with a qualified receipt-owned handoff at #{rule_path}",
         ctx do
      init_shape!(ctx.base, "0.1.16")
      rule_path = unquote(rule_path)
      archetype_path = "kungfu/sample/archetypes/worker.toml"
      destination = Path.join(ctx.dir, rule_path)
      File.mkdir_p!(Path.dirname(destination))
      File.mkdir_p!(Path.dirname(Path.join(ctx.dir, archetype_path)))

      File.write!(
        destination,
        Path.join(@seed, @notice_path)
        |> File.read!()
        |> String.replace(~s(archetypes = ["*"]), ~s(archetypes = ["sample.worker"]))
      )

      File.write!(Path.join(ctx.dir, archetype_path), ~s(name = "worker"\nwhere = ["*"]\n))

      File.write!(
        Path.join(ctx.dir, "kungfu/sample/installed.toml"),
        ~s(name = "sample"\npaths = ["#{rule_path}", "#{archetype_path}"]\n)
      )

      assert [%{owner: {:kungfu, "sample"}}] = handoffs(ctx.base, false)
      before = repo_state(ctx.dir)

      log =
        capture_log(fn ->
          assert [
                   %{name: @notice, owner: :substrate, archetypes: ["*"]},
                   %{
                     name: "sample." <> @notice,
                     owner: {:kungfu, "sample"},
                     archetypes: ["sample.worker"]
                   }
                 ] = Enum.sort_by(handoffs(ctx.base, true), & &1.name)
        end)

      assert log =~ "built-in default rule #{@notice} is in use"
      assert repo_state(ctx.dir) == before
    end
  end

  for {kind, body} <- [
        {"rule",
         """
         [[rule]]
         archetypes = ["*"]
         name = "assignment-terminal-handoff"
         verb = "assign"
         text = "a rule that happens to share the notice's name"
         deny_when = [{ fact = "target.archetype", op = "eq", value = "never-matches" }]
         """},
        {"policy",
         """
         [[policy]]
         archetypes = ["*"]
         name = "assignment-terminal-handoff"
         purpose = "attest-operational-evidence"
         when = [{ fact = "assignment.effect_kind", op = "eq", value = "live_mutation" }]
         """}
      ] do
    test "a valid live #{kind} with the notice's name keeps working and no built-in is added",
         ctx do
      init_shape!(ctx.base, "0.1.15")
      File.mkdir_p!(Path.join(ctx.dir, "rules"))
      File.write!(Path.join(ctx.dir, "rules/same-name.toml"), unquote(body))

      log =
        capture_log(fn ->
          Gateway.load_law!(%{base_dir: ctx.base, db: ctx.db}, ["assign", "attest"])
        end)

      assert log =~ "built-in default rule #{@notice} is not used"
      refute log =~ "duplicate name"
      refute log =~ "unavailable"
      snapshot = Rules.effective_snapshot()
      assert [] == Enum.filter(snapshot.reactions, &(&1.name == @notice))

      kept = if unquote(kind) == "rule", do: snapshot.rules, else: snapshot.policies
      assert [%{name: @notice}] = kept
      assert Rules.status().unavailable_verbs == []
    end
  end

  test "a usage-limit hold on an identity without the recovery policy gets its check and a retry",
       ctx do
    init_shape!(ctx.base, "0.1.15")
    refute File.exists?(Path.join(ctx.dir, @recovery_path))
    before = repo_state(ctx.dir)
    Devices.add_user(ctx.db, @owner, true)

    {:ok, []} =
      DB.query(ctx.db, "INSERT INTO hosts (name,baseDir) VALUES (?1,?2)", [@host, ctx.base])

    session = Org.personal_session_key(@owner)

    Org.create(ctx.db, %{
      session_key: session,
      display_name: "main",
      owner_user_id: @owner,
      kind: "main",
      origin: "test",
      archetype: "default",
      harness: "claude",
      provider: "anthropic",
      host: @host,
      model: Model.new(@model)
    })

    # The hold opens while no recovery policy is loaded, as it did before the
    # default existed: nothing is scheduled and a retry is refused.
    assert reactions(ctx.base, false) == []
    incident = usage_limit_hold(ctx.db, session)
    assert schedules(ctx.db, incident) == []
    retry = Gateway.handlers(%{db: ctx.db, wake_tick_ms: 1_000})["harness-health-retry"]

    call = %{
      origin: "user:" <> @owner,
      principal: {:user, @owner},
      params: %{incident_id: incident}
    }

    assert %{code: "recovery_retry_refused"} = retry.(call)

    # The gateway loads its law at start. The open hold gets its check cycle
    # from the built-in policy, and the operator's retry is accepted.
    log =
      capture_log(fn ->
        Gateway.load_law!(%{base_dir: ctx.base, db: ctx.db}, ["assign", "attest"])
      end)

    assert log =~ "built-in default rule #{@recovery} is in use"

    assert %{name: @recovery, settings: %{"interval_ms" => 120_000}} =
             Rules.reaction_policy(@recovery)

    assert [[cycle, "pending"]] = schedules(ctx.db, incident)
    assert %{status: "probe_scheduled", cycle_id: ^cycle} = retry.(call)
    assert repo_state(ctx.dir) == before
    refute File.exists?(Path.join(ctx.dir, @recovery_path))
  end

  test "a live recovery policy under another name keeps its place", ctx do
    init_shape!(ctx.base, "0.1.15")
    File.mkdir_p!(Path.join(ctx.dir, "rules"))

    File.write!(
      Path.join(ctx.dir, "rules/own-recovery.toml"),
      Path.join(@seed, @recovery_path)
      |> File.read!()
      |> String.replace(~s(name = "#{@recovery}"), ~s(name = "own-recovery"))
      |> String.replace("interval_ms = 120000", "interval_ms = 300000")
    )

    log = capture_log(fn -> assert "own-recovery" in reaction_names(ctx.base, true) end)

    refute log =~ "built-in default rule #{@recovery}"

    assert %{name: "own-recovery", settings: %{"interval_ms" => 300_000}} =
             Rules.reaction_policy(@recovery)
  end

  test "without the option the loader adds nothing", ctx do
    init_shape!(ctx.base, "0.1.15")
    assert reactions(ctx.base, false) == []
  end

  describe "Rules.rule_file_path?/1" do
    test "matches the files the loader reads and never a dot-prefixed segment" do
      assert Rules.rule_file_path?("rules/a.toml")
      assert Rules.rule_file_path?("kungfu/bundle/rules/a.toml")
      refute Rules.rule_file_path?("rules/.parked.toml")
      refute Rules.rule_file_path?("kungfu/.hidden/rules/a.toml")
      refute Rules.rule_file_path?("rules/nested/a.toml")
      refute Rules.rule_file_path?("rails/a.toml")
      refute Rules.rule_file_path?("rules/a.md")
    end

    test "the loader ignores a parked, dot-prefixed copy", ctx do
      init_shape!(ctx.base, "0.1.15")
      File.mkdir_p!(Path.join(ctx.dir, "rules"))
      File.mkdir_p!(Path.join(ctx.dir, "kungfu/.hidden/rules"))
      File.cp!(Path.join(@seed, @notice_path), Path.join(ctx.dir, "rules/.parked.toml"))

      File.cp!(
        Path.join(@seed, @notice_path),
        Path.join(ctx.dir, "kungfu/.hidden/rules/parked.toml")
      )

      assert reactions(ctx.base, false) == []
    end
  end

  defp usage_limit_hold(db, session) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: session,
        message_id: Tightbeam.Id.uuid4(),
        origin: "fixture",
        prompt: "fixture"
      })

    {:ok, []} =
      DB.query(db, "UPDATE turns SET status='failed',model=?2 WHERE seq=?1", [seq, @model])

    assert {:opened, %{id: incident}} =
             HarnessHealth.observe(db, %{
               correlation_id: "harness-turn:#{seq}:rate-limit-dead",
               session_key: session,
               harness: "claude",
               host: @host,
               failure_class: "rate-limit-dead",
               evidence_kind: "authoritative-provider",
               observed_at: System.system_time(:millisecond),
               cause: "Fixture account limit",
               principal: "process:tightbeam"
             })

    incident
  end

  defp schedules(db, incident) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT cycleId,status FROM harness_health_recovery_schedules WHERE holdId=?1",
        [incident]
      )

    rows
  end

  defp reaction_names(base, builtin?), do: Enum.map(reactions(base, builtin?), & &1.name)

  defp handoffs(base, builtin?),
    do: Enum.filter(reactions(base, builtin?), &(&1.short_name == @notice))

  defp reactions(base, builtin?) do
    Identity.with_recovery_law!(base, fn law_base, revision ->
      Rules.load!(base, [],
        law_base: law_base,
        revision: revision,
        builtin_defaults: builtin?
      )

      Rules.effective_snapshot().reactions
    end)
  end

  defp repo_state(dir) do
    for args <- [
          ["rev-parse", "main", "tightbeam/live", "tightbeam/upstream"],
          ["status", "--porcelain"],
          ["reflog", "--all"]
        ] do
      {out, 0} = System.cmd("git", args, cd: dir)
      out
    end
  end

  defp init_shape!(base, shape) do
    previous = Application.get_env(:tightbeam, :identity_seed_dir)
    Application.put_env(:tightbeam, :identity_seed_dir, Path.join(@shapes, shape))

    try do
      assert :initialized = Identity.init!(base)
    after
      if previous,
        do: Application.put_env(:tightbeam, :identity_seed_dir, previous),
        else: Application.delete_env(:tightbeam, :identity_seed_dir)
    end
  end
end
