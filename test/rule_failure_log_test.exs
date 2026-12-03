defmodule Tightbeam.RuleFailureLogTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog
  alias Tightbeam.{DB, ErrorDiagnostic, Rules, Schema, Wakes}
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

  test "an unbound notice role and a missing notice binding leave no wake", ctx do
    load_effect_rule(ctx, "work-item-reopen", """
    effect = "notice"
    deny_when = [{ fact = "work_item.state", op = "eq", value = "open" }]

    [rule.notice]
    target_role = "review:#{@private_value}"
    prompt = "Review the work item"

    [[rule]]
    name = "missing-binding-notice"
    verb = "work-item-reopen"
    edges = ["row-commit"]
    effect = "notice"
    text = "fixture notice"
    archetypes = ["*"]
    deny_when = [{ fact = "work_item.state", op = "eq", value = "open" }]

    [rule.notice]
    target_session = "{holder_key}"
    prompt = "#{@private_value}"
    """)

    transition = seed_work_item_transition(ctx.db)
    :ok = Wakes.activate_wait_recognition(ctx.db)

    log =
      capture_log(fn ->
        assert {:ok, :ok} =
                 DB.transaction(ctx.db, &Wakes.row_commit_in_txn(&1, transition))
      end)

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE origin LIKE 'remedy:%'")

    assert {:ok, [["fixture-effect"], ["missing-binding-notice"]]} =
             DB.query(ctx.db, """
             SELECT subject FROM lifecycle_events
             WHERE kind = 'rule_notice_failed' ORDER BY subject
             """)

    assert log =~ "notice recipient resolution refused: unbound_role"
    assert log =~ "notice recipient resolution refused: missing binding"
    refute log =~ @private_value
    refute log =~ "holder_key"
  end

  test "an unresolved remedy role leaves the filing effect eligible without a recipient", ctx do
    load_filing_remedy(ctx, ~s(target_role = "review:#{@private_value}"))

    log =
      capture_log(fn ->
        assert {:ok, [{:remedy, %{name: "fixture-effect"}, _, _}]} =
                 DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, filing_transition()))
      end)

    assert log =~ "remedy role resolution refused: unknown_role"
    refute log =~ @private_value
  end

  test "an unconvertible scope binding leaves the filing effect eligible without a recipient",
       ctx do
    load_filing_remedy(ctx, ~s(target_session = "{session_key}"))
    transition = put_in(filing_transition().bindings[:sessionKey], %{input: @private_value})

    log =
      capture_log(fn ->
        assert {:ok, [{:remedy, %{name: "fixture-effect"}, _, _}]} =
                 DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transition))
      end)

    assert log =~
             "rule scope binding interpolation failed: Protocol.UndefinedError: message may contain input"

    refute log =~ @private_value
  end

  test "a failed subject read keeps a notice outside its scope and omits query details", ctx do
    load_kungfu_rule(ctx, """
    edges = ["row-commit"]
    effect = "notice"
    deny_when = [{ fact = "work_item.state", op = "eq", value = "open" }]

    [rule.notice]
    target_session = "{holder_key}"
    prompt = "Review the work item"
    """)

    transition = seed_work_item_transition(ctx.db)
    seed_kungfu_session(ctx.db)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE work_items SET deliveryOwnerSessionKey = 'analyst' WHERE id = ?1",
               [@private_value]
             )

    assert {:ok, [{:notice, %{name: "fixture.scoped-rule"}, _, _}]} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transition))

    log =
      capture_log(fn ->
        assert {:ok, []} =
                 DB.transaction(ctx.db, fn txn ->
                   observed =
                     DB.Txn.observe_queries(txn, fn
                       {:sql_query, "SELECT createdBySession,deliveryOwnerSessionKey" <> _,
                        [@private_value]} ->
                         raise DB.Error, message: "database is locked: #{@private_value}"

                       _ ->
                         :ok
                     end)

                   Rules.row_commit_effects_in_txn(observed, transition)
                 end)
      end)

    assert log =~ "rule scope subject lookup failed: Tightbeam.DB.Error: database is locked"
    refute log =~ @private_value
    refute log =~ "SELECT createdBySession"
  end

  test "malformed roles on a refused rule leave its verb closed for the kungfu", ctx do
    Application.put_env(:tightbeam, :subtree_rules, true)
    seed_kungfu_session(ctx.db)
    log = capture_log(fn -> load_kungfu_rule(ctx, "roles = \"#{@private_value}\"") end)

    assert {:deny, %{code: "rule_unavailable"}} =
             Rules.evaluate(ctx.db, %{
               call("work-item-reopen", %{})
               | principal: {:session, "analyst"}
             })

    assert :ok = Rules.evaluate(ctx.db, call("work-item-reopen", %{}))
    assert_safe_loader_warning(log, "refused rule role scope parsing failed", ctx.dir)
  end

  test "conflicting provenance leaves the verb closed for all participants", ctx do
    for owner <- ["fixture", @private_value] do
      write_receipt(ctx.dir, owner, ["rules/effect.toml"])
    end

    log = capture_log(fn -> load_effect_rule(ctx, "work-item-reopen", "") end)

    assert {:deny, %{code: "rule_unavailable"}} =
             Rules.evaluate(ctx.db, call("work-item-reopen", %{}))

    assert_safe_loader_warning(log, "refused rule scope provenance lookup failed", ctx.dir)
  end

  test "an exception evaluating refused-rule scope leaves the verb closed", ctx do
    load_log =
      capture_log(fn ->
        load_kungfu_rule(ctx, """
        deny_when = [{ fact = "no.such.fact", op = "eq", value = "open" }]
        """)
      end)

    assert load_log =~ "rule entry validation unavailable: ArgumentError: invalid argument"
    assert %{unavailable_verbs: [%{verb: "work-item-reopen", reason: reason}]} = Rules.status()
    assert reason =~ ~s(has unknown fact: "no.such.fact")
    refute load_log =~ "no.such.fact"
    refute reason =~ "ArgumentError"

    assert :ok = Rules.evaluate(ctx.db, call("work-item-reopen", %{}))

    log =
      capture_log(fn ->
        assert {:deny, %{code: "rule_unavailable"}} =
                 Rules.evaluate(ctx.db, call("work-item-reopen", @private_value))
      end)

    assert log =~ "refused rule scope evaluation failed: BadMapError: expected a map"
    refute log =~ @private_value
    refute log =~ ctx.dir
  end

  for {step, condition, detail} <- [
        {"entry", ~s(fact = "target.archetype", op = "in", value = ["#{@private_value}"]),
         "archetype comparison"},
        {"graph", ~s(fact = "assignment.verdicts", op = "not_in", value = ["#{@private_value}"]),
         "F1 unsatisfied verdict gate"}
      ] do
    test "a refused #{step} keeps private condition values in the record and out of the warning",
         ctx do
      seed_kungfu_session(ctx.db)

      log =
        capture_log(fn ->
          assert [] = load_kungfu_rule(ctx, "deny_when = [{ #{unquote(condition)} }]")
        end)

      assert log =~
               "rule #{unquote(step)} validation unavailable: ArgumentError: invalid argument"

      refute log =~ @private_value
      refute log =~ ctx.dir

      assert %{unavailable_verbs: [%{verb: "work-item-reopen", reason: reason}]} = Rules.status()
      assert reason =~ unquote(detail)
      assert reason =~ @private_value
      assert reason =~ ctx.dir

      assert {:deny, %{code: "rule_unavailable"}} =
               Rules.evaluate(ctx.db, %{
                 call("work-item-reopen", %{})
                 | principal: {:session, "analyst"}
               })

      assert :ok = Rules.evaluate(ctx.db, call("work-item-reopen", %{}))
    end
  end

  test "a rule file read failure keeps the refusal and logs the cause once", ctx do
    path = Path.join(ctx.dir, "identity/rules/#{@private_value}.toml")
    File.mkdir!(path)

    log =
      capture_log(fn ->
        assert [] = Rules.load!(ctx.dir, ["post"])
      end)

    assert log =~ "rule file load unavailable: File.Error: eisdir"
    refute log =~ "rule file scope readback failed"
    refute log =~ @private_value
    refute log =~ ctx.dir

    assert %{unavailable_verbs: [%{verb: "post", reason: reason}]} = Rules.status()
    assert reason =~ path
    assert {:deny, %{code: "rule_unavailable"}} = Rules.evaluate(ctx.db, call("post", %{}))
  end

  test "a failed caller candidate query keeps the original queued-turn caller", ctx do
    transition = seed_queue_transition(ctx.db)

    load_notice(
      ctx,
      "post",
      "turn.caller_queued_count",
      "gte",
      1,
      "{session_key}"
    )

    assert {:ok, [{:notice, _, %{origin: "user:fixture-flood-sender"}, _}]} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transition))

    assert_read_fallback(ctx.db, "SELECT origin FROM turns", "rule caller candidate", fn txn ->
      assert [{:notice, _, %{origin: "user:owner"}, [{"turn.caller_queued_count", 1}]}] =
               Rules.row_commit_effects_in_txn(txn, transition)
    end)
  end

  test "a failed queue snapshot leaves the backlog fact unavailable", ctx do
    transition = seed_queue_transition(ctx.db)
    load_notice(ctx, "post", "turn.backlogged", "eq", true, "{session_key}")

    assert {:ok, [{:notice, _, _, [{"turn.backlogged", true}]}]} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transition))

    assert_read_fallback(
      ctx.db,
      "SELECT COUNT(*),MIN(createdAt) FROM turns",
      "rule queued turn snapshot",
      fn txn -> assert [] = Rules.row_commit_effects_in_txn(txn, transition) end
    )
  end

  test "failed owner and active session reads leave the notice recipient unresolved", ctx do
    transition = seed_work_item_transition(ctx.db)
    seed_kungfu_session(ctx.db, @private_value)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE work_items SET deliveryOwnerSessionKey = ?1 WHERE id = ?1",
               [@private_value]
             )

    load_notice(
      ctx,
      "work-item-reopen",
      "work_item.state",
      "eq",
      "open",
      "{assignment_opener_or_coordinator_session}"
    )

    assert {:ok, [{:notice, rule, call, _}]} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transition))

    assert {:ok, {:ok, %{bound_session: @private_value}}} =
             DB.transaction(ctx.db, &Rules.resolve_notice_in_txn(&1, rule, call))

    for {query, step} <- [
          {"SELECT ownerUserId FROM work_items", "rule work item owner"},
          {"SELECT 1 FROM sessions", "rule active notice session"}
        ] do
      assert_read_fallback(ctx.db, query, step, fn txn ->
        assert {:error, "assignment_opener_or_coordinator_session"} =
                 Rules.resolve_notice_in_txn(txn, rule, call)
      end)
    end
  end

  test "a failed triggering attest read leaves the review count unavailable", ctx do
    seed_work_item_transition(ctx.db)
    seed_kungfu_session(ctx.db)

    assert :ok =
             DB.execute(ctx.db, """
             INSERT INTO assignments (id,subject,holderKey,openedByUser,openedAt)
               VALUES ('producer','Producer','analyst','owner',1);
             INSERT INTO assignments
               (id,subject,holderKey,openedByUser,openedAt,reviewsAssignmentId)
               VALUES ('review','Review','analyst','owner',1,'producer');
             """)

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE assignments SET workItemId=?1 WHERE id='review'", [
               @private_value
             ])

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO attests (id,assignmentId,kind,verdictKind,bySession,ts)
                 VALUES (?1,'review','verdict','changes-requested','analyst',1)
               """,
               [@private_value]
             )

    transition = %{
      verb: "attest",
      domain: "attest",
      row_id: @private_value,
      owner_user_id: "owner",
      principal: "user:owner",
      bindings: %{assignmentId: "review", workItemId: @private_value}
    }

    load_notice(ctx, "attest", "work_item.changes_requested_count", "eq", 1, "analyst")

    assert {:ok, [{:notice, _, _, [{"work_item.changes_requested_count", 1}]}]} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transition))

    assert_read_fallback(
      ctx.db,
      "SELECT assignmentId,kind,verdictKind FROM attests",
      "rule attest",
      fn txn -> assert [] = Rules.row_commit_effects_in_txn(txn, transition) end
    )

    log =
      capture_log(fn ->
        missing = %{transition | row_id: "absent-attest"}
        assert {:ok, []} = DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, missing))
      end)

    refute log =~ "rule attest lookup failed"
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

  defp load_filing_remedy(ctx, target) do
    load_effect_rule(ctx, "condition", """
    effect = "remedy"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "wake"
    #{target}
    [rule.remedy.params]
    prompt = "Review the request"
    """)
  end

  defp load_notice(ctx, verb, fact, op, value, target) do
    assert [%{name: "fixture-effect"}] =
             load_effect_rule(ctx, verb, """
             effect = "notice"
             deny_when = [{ fact = "#{fact}", op = "#{op}", value = #{inspect(value)} }]

             [rule.notice]
             target_session = "#{target}"
             prompt = "Fixture notice"
             """)
  end

  defp assert_read_fallback(db, prefix, step, check) do
    log =
      capture_log(fn ->
        assert {:ok, _} =
                 DB.transaction(db, fn txn ->
                   observed =
                     DB.Txn.observe_queries(txn, fn
                       {:sql_query, sql, [@private_value]} ->
                         if String.starts_with?(sql, prefix) do
                           raise DB.Error, message: "database is locked: #{@private_value}"
                         end

                       _ ->
                         :ok
                     end)

                   check.(observed)
                 end)
      end)

    assert log =~ "#{step} lookup failed: Tightbeam.DB.Error: database is locked"
    refute log =~ @private_value
    refute log =~ prefix
  end

  defp load_effect_rule(ctx, verb, body) do
    File.write!(Path.join(ctx.dir, "identity/rules/effect.toml"), """
    [[rule]]
    name = "fixture-effect"
    verb = "#{verb}"
    edges = ["row-commit"]
    text = "fixture effect"
    archetypes = ["*"]
    #{body}
    """)

    Rules.load!(ctx.dir, [verb, "wake"])
  end

  defp load_kungfu_rule(ctx, body) do
    path = "kungfu/fixture/rules/scoped.toml"
    write_receipt(ctx.dir, "fixture", [path, "kungfu/fixture/archetypes/analyst.toml"])
    path = Path.join(ctx.dir, "identity/#{path}")
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    [[rule]]
    name = "scoped-rule"
    verb = "work-item-reopen"
    text = "fixture effect"
    archetypes = ["fixture.analyst"]
    #{body}
    """)

    Rules.load!(ctx.dir, ["work-item-reopen"])
  end

  defp write_receipt(dir, name, paths) do
    path = Path.join(dir, "identity/kungfu/#{name}/installed.toml")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "name = #{inspect(name)}\npaths = #{inspect(paths)}\n")
  end

  defp seed_kungfu_session(db, key \\ "analyst") do
    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO sessions
                 (sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,createdAt,updatedAt)
               VALUES (?1,'Analyst','owner','user:owner','fixture.analyst','claude','anthropic','fixture-model',1,1)
               """,
               [key]
             )
  end

  defp seed_queue_transition(db) do
    seed_kungfu_session(db, @private_value)
    oldest = System.system_time(:millisecond) - 7_200_000

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO turns (sessionKey,messageId,origin,prompt,createdAt)
                 VALUES (?1,'first','user:owner','Fixture',?2),
                        (?1,'second','user:fixture-flood-sender','Fixture',?2),
                        (?1,'third','user:fixture-flood-sender','Fixture',?2),
                        (?1,'fourth','user:fixture-flood-sender','Fixture',?2)
               """,
               [@private_value, oldest]
             )

    %{
      verb: "post",
      domain: "queued_turn",
      row_id: "first",
      owner_user_id: "owner",
      principal: "user:owner",
      bindings: %{sessionKey: @private_value, callerOrigin: "user:owner"}
    }
  end

  defp seed_work_item_transition(db) do
    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO work_items (id,title,ownerUserId,state,createdByUser,createdAt)
               VALUES (?1,'Fixture','owner','open','owner',1)
               """,
               [@private_value]
             )

    %{
      verb: "work-item-reopen",
      domain: "work_item",
      row_id: @private_value,
      owner_user_id: "owner",
      principal: "user:owner",
      bindings: %{workItemId: @private_value}
    }
  end

  defp filing_transition do
    %{
      verb: "condition",
      domain: "condition_fact",
      row_id: "fixture-request",
      owner_user_id: "owner",
      principal: "user:owner",
      bindings: %{conditionKind: "decision-request-filed", decisionRequestId: "fixture-request"}
    }
  end

  defp assert_safe_loader_warning(log, phase, dir) do
    warning = Enum.find(String.split(log, "\n"), &String.contains?(&1, phase))
    assert warning =~ "#{phase}: ArgumentError: invalid argument"
    refute warning =~ @private_value
    refute warning =~ dir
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
