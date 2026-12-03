defmodule Tightbeam.RuleFailureLogTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog
  alias Tightbeam.{DB, ErrorDiagnostic, Rules, Schema}
  alias Tightbeam.RowReactions.{Cutover, Plan}

  @private_value "private-fixture-value-318"

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    dir = Path.join(System.tmp_dir!(), "rule-failure-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "identity/rules"))
    on_exit(fn -> File.rm_rf!(dir) end)
    %{db: db, dir: dir}
  end

  test "an inaccessible assignment table keeps the scope fallback and logs the SQLite cause",
       ctx do
    load_rule(ctx, "attest", "attest.kind", "completion")
    assert :ok = DB.execute(ctx.db, "ALTER TABLE assignments RENAME TO unavailable_assignments")

    log =
      capture_log(fn ->
        assert {:deny, %{code: "rule_denied"}} =
                 Rules.evaluate(
                   ctx.db,
                   call("attest", %{kind: "completion", assignment_id: @private_value})
                 )
      end)

    assert log =~ "assignment holder lookup failed: MatchError: no such table"
    refute log =~ @private_value
    refute log =~ "SELECT holderKey"
  end

  test "a missing scope database logs the exit without the call arguments", ctx do
    load_rule(ctx, "attest", "attest.kind", "completion")
    request = %{call("attest", %{kind: "completion"}) | principal: {:session, @private_value}}

    log =
      capture_log(fn ->
        assert {:deny, %{code: "rule_error", reason: "scope_unavailable", fact: "rail.scope"}} =
                 Rules.evaluate(:unavailable_rule_database, request)
      end)

    assert log =~ "rule sample-rule scope evaluation failed: exit: process unavailable"
    refute log =~ @private_value
  end

  test "a fact failure retains its name and reason without the account lookup", ctx do
    load_rule(ctx, "post", "caller.is_admin", true)

    log =
      capture_log(fn ->
        assert {:deny, %{code: "rule_error", fact: "caller.is_admin"}} =
                 Rules.evaluate(:unavailable_rule_database, call("post", %{}))
      end)

    assert log =~ "rule fact caller.is_admin evaluation failed: exit: process unavailable"
    refute log =~ @private_value
  end

  test "a failed row-commit notice scope stays ineligible and logs its reason", ctx do
    File.write!(Path.join(ctx.dir, "identity/rules/sample.toml"), """
    [[rule]]
    name = "sample-notice"
    verb = "work-item-reopen"
    edges = ["row-commit"]
    effect = "notice"
    text = "fixture notice"
    archetypes = ["*"]
    deny_when = [{ fact = "work_item.state", op = "eq", value = "open" }]

    [rule.notice]
    target_session = "fixture-recipient"
    prompt = "Fixture notice"
    """)

    assert [_] = Rules.load!(ctx.dir, ["work-item-reopen"])

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "INSERT INTO work_items (id,title,ownerUserId,state,createdByUser,createdAt) VALUES ('fixture','Fixture','owner','open','owner',1)"
             )

    transition = %{
      verb: "work-item-reopen",
      domain: "work_item",
      row_id: "fixture",
      owner_user_id: "owner",
      principal: "session:#{@private_value}",
      bindings: %{workItemId: "fixture"}
    }

    log =
      capture_log(fn ->
        assert {:ok, []} =
                 DB.transaction(ctx.db, fn txn ->
                   observed =
                     DB.Txn.observe_queries(txn, fn
                       {:sql_query, _, [@private_value]} ->
                         raise DB.Error, message: "database is locked: #{@private_value}"

                       _ ->
                         :ok
                     end)

                   Rules.row_commit_effects_in_txn(observed, transition)
                 end)
      end)

    assert log =~
             "rule sample-notice scope evaluation failed: Tightbeam.DB.Error: database is locked"

    refute log =~ @private_value
  end

  test "unknown archetype logging excludes the unresolved name", ctx do
    Tightbeam.Archetypes.load!(ctx.dir)
    load_rule(ctx, "spawn", "caller.origin_class", "user")

    log =
      capture_log(fn ->
        assert :ok =
                 Rules.evaluate(ctx.db, call("spawn", %{archetype: "custom.#{@private_value}"}))
      end)

    assert log =~ "spawn archetype lookup failed (unknown_archetype): unknown archetype"
    refute log =~ @private_value
  end

  test "an unavailable archetype lookup keeps the admission result and logs the error", ctx do
    :persistent_term.erase(Tightbeam.Archetypes)
    load_rule(ctx, "spawn", "caller.origin_class", "user")

    log =
      capture_log(fn ->
        assert :ok = Rules.evaluate(ctx.db, call("spawn", %{archetype: @private_value}))
      end)

    assert log =~ "spawn archetype lookup failed: ArgumentError: invalid argument"
    refute log =~ @private_value
  end

  test "a failed reaction scope keeps the plan unselected and logs the exception class" do
    rail =
      Plan.compile!(
        %{
          "name" => "sample-reaction",
          "archetypes" => ["*"],
          "family" => "sample",
          "events" => ["assignment"],
          "when" => true,
          "effects" => [%{"slot" => "notice", "kind" => "notice", "when" => true, "value" => %{}}]
        },
        %{},
        :substrate,
        []
      )

    log =
      capture_log(fn ->
        assert [%{selected: false}] =
                 Plan.evaluate(
                   [rail],
                   %{"kind" => "assignment", "org" => "sample", "id" => "sample"},
                   %{"scope_participant_archetypes" => @private_value}
                 )
      end)

    assert log =~
             "reaction sample-reaction scope evaluation failed: ArgumentError: invalid argument"

    refute log =~ @private_value
  end

  test "exception summaries retain a SQLite reason without native message contents" do
    error = %DB.Error{message: "no such table: #{@private_value}"}
    assert ErrorDiagnostic.safe_log_summary(error) == "Tightbeam.DB.Error: no such table"
  end

  test "a failed cutover report preserves the adoption and records a safe cause", ctx do
    log =
      capture_log(fn ->
        assert {:ok, :ok} =
                 DB.transaction(ctx.db, fn txn ->
                   observed =
                     DB.Txn.observe_queries(txn, fn
                       {:sql_query, "SELECT count(*) FROM wakes" <> _, _} ->
                         raise DB.Error, message: "database is locked: #{@private_value}"

                       _ ->
                         :ok
                     end)

                   Cutover.adopt(observed)
                 end)
      end)

    assert log =~ "the pending-action report failed (Tightbeam.DB.Error: database is locked)"
    refute log =~ @private_value

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_cutovers WHERE source='terminal-notices/pending-adoption/v1'"
             )
  end

  test "a policy scope exception remains ineligible and omits the participants", ctx do
    File.write!(Path.join(ctx.dir, "identity/rules/sample.toml"), """
    [[policy]]
    name = "sample-policy"
    purpose = "attest-operational-evidence"
    when = [{ fact = "assignment.effect_kind", op = "eq", value = "evidence" }]
    """)

    assert [] = Rules.load!(ctx.dir, ["attest"])
    assert [%{name: "sample-policy"}] = Rules.effective_snapshot().policies

    log =
      capture_log(fn ->
        assert :none =
                 Rules.select_policy(
                   ctx.db,
                   "attest-operational-evidence",
                   call("attest", @private_value)
                 )
      end)

    assert log =~ "policy scope evaluation failed: BadMapError: expected a map"
    refute log =~ @private_value
    refute log =~ "sample-policy"
  end

  test "a Git exit keeps the unpublished revision and omits output and path", ctx do
    log = capture_log(fn -> load_rule(ctx, "post", "caller.origin_class", "user") end)
    assert Rules.active_identity_manifest_sha() == nil
    assert log =~ "rule identity revision lookup failed: Git exit status 128"
    refute log =~ ctx.dir
    refute log =~ "not a git repository"
  end

  test "a Git launch failure logs the POSIX cause without the executable path", ctx do
    path = System.fetch_env!("PATH")

    log =
      capture_log(fn ->
        System.put_env("PATH", Path.join(ctx.dir, @private_value))

        try do
          load_rule(ctx, "post", "caller.origin_class", "user")
          assert Rules.active_identity_manifest_sha() == nil
        after
          System.put_env("PATH", path)
        end
      end)

    assert log =~ "rule identity revision lookup failed: ErlangError enoent"
    refute log =~ ctx.dir
    refute log =~ @private_value
  end

  defp load_rule(ctx, verb, fact, value) do
    File.write!(Path.join(ctx.dir, "identity/rules/sample.toml"), """
    [[rule]]
    name = "sample-rule"
    verb = "#{verb}"
    text = "fixture denial"
    archetypes = ["*"]
    deny_when = [{ fact = "#{fact}", op = "eq", value = #{inspect(value)} }]
    """)

    assert [_] = Rules.load!(ctx.dir, [verb])
  end

  defp call(verb, params) do
    %{
      verb: verb,
      principal: {:user, @private_value},
      origin: "user:#{@private_value}",
      params: params
    }
  end
end
