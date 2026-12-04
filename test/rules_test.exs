defmodule Tightbeam.RulesTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  alias Tightbeam.{
    Artifacts,
    Assignments,
    DB,
    Devices,
    Dispatch,
    Escalation,
    EventLog,
    Gateway,
    Ledger,
    Org,
    RailRemedy,
    Roles,
    Rules,
    Toplines,
    Wakes
  }

  setup do
    db = :"rules_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)

    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-rules-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(base_dir, "identity/rules"))

    on_exit(fn ->
      File.rm_rf!(base_dir)
      Rules.load!(System.tmp_dir!() <> "/missing-rules-reset", [])
    end)

    handlers = Gateway.handlers(%{db: db, wake_tick_ms: 1_000})
    :ok = Tightbeam.FilingRemedy.install_handlers(db, handlers)
    Rules.load!(Path.join(base_dir, "missing-rules"), Map.keys(handlers))

    %{
      db: db,
      base_dir: base_dir,
      handlers: handlers
    }
  end

  test "missing and empty directories load zero rules and an empty load clears prior rules",
       ctx do
    assert Rules.load!(ctx.base_dir, ["post"]) == []
    put_rule(ctx, rule("one", "post", "caller.origin_class", "eq", "user"))
    assert [_] = Rules.load!(ctx.base_dir, ["post"])

    File.rm_rf!(Path.join(ctx.base_dir, "identity/rules"))
    assert Rules.load!(ctx.base_dir, ["post"]) == []
    assert :ok = Rules.evaluate(ctx.db, call())
  end

  test "scope errors deny only after conditions match", ctx do
    put_rule(ctx, rule("lazy-scope", "attest", "attest.kind", "eq", "completion"))
    Rules.load!(ctx.base_dir, ["attest"])

    assert :ok =
             Rules.evaluate(
               :missing_db,
               p3_call("attest", {:session, "scope-holder"}, %{kind: "progress"})
             )

    assert {:deny, %{code: "rule_error", reason: "scope_unavailable", fact: "rail.scope"}} =
             Rules.evaluate(
               :missing_db,
               p3_call("attest", {:session, "scope-holder"}, %{kind: "completion"})
             )
  end

  test "Dispatch without a prior load uses the persistent-term default", ctx do
    :persistent_term.erase(Rules)

    assert {:ok, %{ok: true}} =
             Dispatch.dispatch(ctx.db, %{"post" => fn _ -> %{ok: true} end}, call())
  end

  test "retired wait effort-relief policy is skipped without disabling sibling rules", ctx do
    shipped =
      File.read!(
        Path.expand(
          "support/fixtures/kungfu/agentic-engineering/rules/verification.toml",
          __DIR__
        )
      )

    put_raw(ctx, shipped)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        loaded = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
        assert Enum.any?(loaded, &(&1.name == "completion-requires-verification"))
        refute Enum.any?(loaded, &(&1.name == "justified-unresolved-dependency"))

        assert {:ok, :none} =
                 DB.transaction(
                   ctx.db,
                   &Rules.select_policy_in_txn(&1, "wait-effort-relief", %{wait_facts: %{}})
                 )
      end)

    assert log =~
             "policy \"justified-unresolved-dependency\" skipped: purpose wait-effort-relief is retired"

    assert Rules.evaluate(ctx.db, call()) == :ok
  end

  test "retired verification policies skip validation without making commands unavailable", ctx do
    valid = """
    [[policy]]
    name = "verifier"
    purpose = "wait-verification-admission"
    when = [{ fact = "verifier.open", op = "eq", value = true }]
    verification = { trigger = "registration", terminal = "bound-verdict-or-obligation-terminal", fallback = "wake-due-at" }
    """

    for contents <- [
          String.replace(valid, ~r/^verification.*$/m, ""),
          String.replace(valid, "registration", "never"),
          String.replace(valid, "verifier.open", "verifier.unknown"),
          String.replace(valid, "value = true", "value = 1"),
          String.replace(valid, ~r/when = .*\n/, "when = []\n"),
          valid <> "effect = \"deny\"\n",
          valid <> "\n" <> valid
        ] do
      path = put_raw(ctx, contents)

      log =
        ExUnit.CaptureLog.capture_log(fn -> Rules.load!(ctx.base_dir, Map.keys(ctx.handlers)) end)

      assert log =~ path
      assert log =~ "purpose wait-verification-admission is retired"
      assert Rules.evaluate(ctx.db, call()) == :ok
    end
  end

  test "unsupported purpose skips only its policy while sibling policy and verbs continue", ctx do
    path =
      put_raw(
        ctx,
        rule("deny-post", "post", "caller.origin_class", "eq", "user") <>
          rule("deny-wake", "wake", "caller.origin_class", "eq", "user") <>
          """
          [[policy]]
          name = "supported-evidence"
          purpose = "attest-operational-evidence"
          when = [{ fact = "assignment.effect_kind", op = "eq", value = "evidence" }]

          [[policy]]
          name = "unknown-purpose"
          purpose = "wait-unknown-x"
          when = [{ fact = "unknown.fact", op = "eq", value = true }]
          """
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        loaded = Rules.load!(ctx.base_dir, ["post", "wake", "status"])
        assert Enum.map(loaded, & &1.name) == ["deny-post", "deny-wake"]
        assert Enum.map(Rules.effective_snapshot().policies, & &1.name) == ["supported-evidence"]
      end)

    assert log =~ "#{path}: policy \"unknown-purpose\": unsupported purpose: \"wait-unknown-x\""
    assert {:deny, %{code: "rule_denied"}} = Rules.evaluate(ctx.db, call())
    assert {:deny, %{code: "rule_denied"}} = Rules.evaluate(ctx.db, %{call() | verb: "wake"})
    assert :ok = Rules.evaluate(ctx.db, %{call() | verb: "status"})
  end

  test "a file with only an unsupported-purpose policy leaves verbs available", ctx do
    path =
      put_raw(ctx, "[[policy]]\nname = 'unknown-purpose'\npurpose = 'wait-unknown-x'\n")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert [] = Rules.load!(ctx.base_dir, ["post"])
      end)

    assert log =~ "#{path}: policy \"unknown-purpose\": unsupported purpose: \"wait-unknown-x\""
    assert :ok = Rules.evaluate(ctx.db, call())
  end

  test "non-string and missing purposes skip only their policies", ctx do
    path =
      put_raw(
        ctx,
        rule("deny-post", "post", "caller.origin_class", "eq", "user") <>
          rule("deny-wake", "wake", "caller.origin_class", "eq", "user") <>
          """
          [[policy]]
          name = "supported-evidence"
          purpose = "attest-operational-evidence"
          when = [{ fact = "assignment.effect_kind", op = "eq", value = "evidence" }]

          [[policy]]
          name = "numeric-purpose"
          purpose = 17
          when = [{ fact = "unknown.fact", op = "eq", value = true }]

          [[policy]]
          name = "missing-purpose"
          when = [{ fact = "unknown.fact", op = "eq", value = true }]
          """
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        loaded = Rules.load!(ctx.base_dir, ["post", "wake", "status"])
        assert Enum.map(loaded, & &1.name) == ["deny-post", "deny-wake"]
        assert Enum.map(Rules.effective_snapshot().policies, & &1.name) == ["supported-evidence"]
      end)

    assert log =~ "#{path}: policy \"numeric-purpose\": unsupported purpose: 17"
    assert log =~ "#{path}: policy \"missing-purpose\": unsupported purpose: nil"
    assert {:deny, %{code: "rule_denied"}} = Rules.evaluate(ctx.db, call())
    assert {:deny, %{code: "rule_denied"}} = Rules.evaluate(ctx.db, %{call() | verb: "wake"})
    assert :ok = Rules.evaluate(ctx.db, %{call() | verb: "status"})
  end

  test "a malformed rule leaves a healthy sibling rule active", ctx do
    put_raw(
      ctx,
      "[[rule]]\nname='broken'\nverb='post'\n" <>
        rule("healthy-sibling", "wake", "caller.origin_class", "eq", "user")
    )

    assert ExUnit.CaptureLog.capture_log(fn ->
             assert [%{name: "healthy-sibling"}] =
                      Rules.load!(ctx.base_dir, ["post", "wake", "status"])
           end) =~ "rule entry validation unavailable"

    assert %{unavailable_verbs: [%{name: "broken"}]} = Rules.status()

    assert {:deny, %{code: "rule_unavailable"}} = Rules.evaluate(ctx.db, call())
    assert {:deny, %{code: "rule_denied"}} = Rules.evaluate(ctx.db, %{call() | verb: "wake"})
    assert :ok = Rules.evaluate(ctx.db, %{call() | verb: "status"})
  end

  for {description, contents} <- [
        {"empty", ""},
        {"comments-only", "# no rules here\n\t # another comment"},
        {"whitespace-only", " \t\r\n\n "}
      ] do
    test "a #{description} rule file warns and leaves sibling rules in force", ctx do
      path = put_raw(ctx, unquote(contents), "blank.toml")
      put_rule(ctx, rule("deny-post", "post", "caller.origin_class", "eq", "user"))

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          assert [%{name: "deny-post"}] = Rules.load!(ctx.base_dir, ["post", "status"])
        end)

      assert log =~ "rule file #{path} contains no rules, policies, or reactions; skipping"
      assert {:deny, %{code: "rule_denied"}} = Rules.evaluate(ctx.db, call())
      assert :ok = Rules.evaluate(ctx.db, %{call() | verb: "status"})
    end
  end

  test "malformed TOML still makes all verbs unavailable", ctx do
    path = put_raw(ctx, "[[rule]\n", "broken.toml")
    put_rule(ctx, rule("deny-post", "post", "caller.origin_class", "eq", "user"))
    error = assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, ["post", "status"]) end)

    assert error.log =~ "rule file load unavailable: Toml.Error: invalid TOML"
    refute error.log =~ "rule file scope readback decode failed"
    refute error.log =~ path

    assert %{unavailable_verbs: [_, _] = unavailable} = Rules.status()
    assert Enum.all?(unavailable, &(&1.reason =~ "#{path}: invalid TOML"))
    assert {:deny, %{code: "rule_unavailable"}} = Rules.evaluate(ctx.db, call())

    assert {:deny, %{code: "rule_unavailable"}} =
             Rules.evaluate(ctx.db, %{call() | verb: "status"})
  end

  test "file-level validation names only the file", ctx do
    cases = [
      {"answer = 42\n", "unknown root keys"},
      {"title = \"only metadata\"\n", "unknown root keys"}
    ]

    for {contents, reason} <- cases do
      path = put_raw(ctx, contents)
      error = assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, ["post"]) end)
      assert error.log =~ "rule file load unavailable: ArgumentError: invalid argument"
      refute error.log =~ path
      assert %{unavailable_verbs: [%{name: "<file>", reason: stored_reason}]} = Rules.status()
      assert stored_reason =~ path
      assert stored_reason =~ reason
      refute stored_reason =~ "rule #"
    end
  end

  test "all rule and condition validation failures name file plus rule or ordinal", ctx do
    valid = rule("valid", "post", "caller.origin_class", "eq", "user")

    cases = [
      {String.replace(valid, "text = \"denied\"", "extra = true\ntext = \"denied\""),
       "unknown keys"},
      {String.replace(valid, "name = \"valid\"\n", ""), "rule #1"},
      {String.replace(valid, "name = \"valid\"", "name = \"Bad Name\""), "rule #1"},
      {String.replace(valid, "verb = \"post\"\n", ""), "missing or blank verb"},
      {String.replace(valid, "verb = \"post\"", "verb = \"wake\""), "unknown verb"},
      {String.replace(valid, "text = \"denied\"\n", ""), "missing or blank text"},
      {String.replace(valid, "text = \"denied\"", "text = \"   \""), "missing or blank text"},
      {String.replace(
         valid,
         ~s(deny_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]),
         ""
       ), "deny_when"},
      {String.replace(
         valid,
         ~s(deny_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]),
         "deny_when = []"
       ), "deny_when"},
      {String.replace(
         valid,
         ~s(deny_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]),
         "deny_when = [1]"
       ), "deny_when"},
      {String.replace(valid, "value = \"user\"", "value = \"user\", extra = 1"), "unknown keys"},
      {String.replace(valid, "fact = \"caller.origin_class\", ", ""), "missing fact"},
      {String.replace(valid, "op = \"eq\", ", ""), "missing op"},
      {String.replace(valid, ", value = \"user\"", ""), "missing value"},
      {String.replace(valid, "caller.origin_class", "caller.unknown"), "unknown fact"},
      {String.replace(valid, "op = \"eq\"", "op = \"matches\""), "unknown op"},
      {String.replace(valid, "op = \"eq\"", "op = \"gt\""), "invalid for string"},
      {String.replace(valid, "value = \"user\"", "value = [\"user\"]"), "does not match string"},
      {rule("float", "post", "caller.verb_count_24h", "gte", "3.0", raw: true),
       "must be an integer"},
      {rule("nested", "post", "caller.origin_class", "in", "[[\"user\"]]", raw: true),
       "non-empty flat list"},
      {rule("mixed", "post", "caller.origin_class", "in", "[\"user\", 1]", raw: true),
       "non-empty flat list"},
      {rule("empty", "post", "caller.origin_class", "in", "[]", raw: true),
       "non-empty flat list"},
      {rule("roles-eq", "post", "caller.roles", "eq", "[\"admin\"]", raw: true),
       "invalid for a list fact"},
      {rule("roles-type", "post", "caller.roles", "in", "[1]", raw: true), "non-empty flat list"},
      {rule(
         "verdicts-not-in-type",
         "post",
         "assignment.verdicts",
         "not_in",
         "[1]",
         raw: true
       ), "non-empty flat list"}
    ]

    for {contents, reason} <- cases do
      path = put_raw(ctx, contents)
      error = assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, ["post"]) end)
      assert error.message =~ path
      assert error.message =~ reason
      assert error.message =~ "rule"
    end
  end

  test "subagent facts are refused by the observability-only registration boundary", ctx do
    path = put_raw(ctx, rule("no-child-obligation", "post", "subagent_stop", "eq", "child"))

    error = assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, ["post"]) end)

    assert error.message =~ path
    assert error.message =~ "observability-only"
    refute error.message =~ "unknown fact"
  end

  test "duplicate names across tables and files identify file and rule", ctx do
    put_raw(ctx, rule("same", "post", "caller.origin_class", "eq", "user"), "a.toml")
    path = put_raw(ctx, rule("same", "post", "caller.origin_class", "eq", "agent"), "b.toml")

    error = assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, ["post"]) end)
    assert error.log =~ "same"
    assert error.log =~ "rule"
    assert error.log =~ Path.dirname(path)

    File.rm_rf!(Path.join(ctx.base_dir, "identity/rules"))

    same_file =
      put_raw(
        ctx,
        rule("same-table", "post", "caller.origin_class", "eq", "user") <>
          "\n" <> rule("same-table", "post", "caller.origin_class", "eq", "agent")
      )

    error = assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, ["post"]) end)
    assert error.log =~ same_file
    assert error.log =~ "same-table"
  end

  test "scalar and ordered operators cover positive negative and boundaries", ctx do
    scalar_cases = [
      {"eq", "user", true},
      {"eq", "agent", false},
      {"ne", "agent", true},
      {"ne", "user", false},
      {"in", ["agent", "user"], true},
      {"in", ["agent"], false},
      {"not_in", ["agent"], true},
      {"not_in", ["user"], false}
    ]

    for {op, value, fires?} <- scalar_cases do
      put_rule(ctx, rule("scalar", "post", "caller.origin_class", op, value))
      Rules.load!(ctx.base_dir, ["post"])
      assert match_result(Rules.evaluate(ctx.db, call())) == fires?
    end

    :ok = EventLog.append_event(ctx.db, "verb", "post", "user:carla")

    for {op, value, fires?} <- [
          {"gt", 0, true},
          {"gt", 1, false},
          {"gte", 1, true},
          {"gte", 2, false},
          {"lt", 2, true},
          {"lt", 1, false},
          {"lte", 1, true},
          {"lte", 0, false}
        ] do
      put_rule(ctx, rule("ordered", "post", "caller.verb_count_24h", op, value))
      Rules.load!(ctx.base_dir, ["post"])
      assert match_result(Rules.evaluate(ctx.db, call())) == fires?
    end
  end

  test "nil never fires for every operator, including ne and not_in", ctx do
    cases = [
      {"caller.origin_class", "eq", "user"},
      {"caller.origin_class", "ne", "user"},
      {"caller.origin_class", "in", ["user"]},
      {"caller.origin_class", "not_in", ["user"]},
      {"caller.verb_count_24h", "gt", 0},
      {"caller.verb_count_24h", "gte", 0},
      {"caller.verb_count_24h", "lt", 1},
      {"caller.verb_count_24h", "lte", 1}
    ]

    for {fact, op, value} <- cases do
      put_rule(ctx, rule("nil", "post", fact, op, value))
      Rules.load!(ctx.base_dir, ["post"])
      assert :ok = Rules.evaluate(ctx.db, %{call() | origin: "malformed"})
    end

    put_rule(ctx, rule("malformed-no-read", "post", "caller.verb_count_24h", "gte", 0))
    Rules.load!(ctx.base_dir, ["post"])
    assert :ok = Rules.evaluate(:missing_db, call("user:"))
  end

  test "an empty roles list is present and not_in fires", ctx do
    put_rule(ctx, rule("no-admin-role", "post", "caller.roles", "not_in", ["admin"]))
    Rules.load!(ctx.base_dir, ["post"])

    assert {:deny, %{code: "rule_denied", rule: "no-admin-role"}} =
             Rules.evaluate(ctx.db, call())
  end

  test "AND short-circuits, nonmatching verbs compute no facts, and deciding rules stop later facts",
       ctx do
    dead_db = :rules_db_that_does_not_exist

    put_raw(ctx, """
    [[rule]]
    name = "and-short-circuit"
    verb = "post"
    text = "no"
    deny_when = [
      { fact = "caller.origin_class", op = "eq", value = "agent" },
      { fact = "caller.is_admin", op = "eq", value = true }
    ]
    """)

    Rules.load!(ctx.base_dir, ["post", "wake"])
    assert :ok = Rules.evaluate(dead_db, call())

    put_rule(ctx, rule("other-verb", "wake", "caller.is_admin", "eq", true))
    Rules.load!(ctx.base_dir, ["post", "wake"])
    assert :ok = Rules.evaluate(dead_db, call())

    put_raw(
      ctx,
      rule("first", "post", "caller.origin_class", "eq", "user") <>
        "\n" <>
        rule("later", "post", "caller.is_admin", "eq", true)
    )

    Rules.load!(ctx.base_dir, ["post"])
    assert {:deny, %{rule: "first"}} = Rules.evaluate(dead_db, call())
  end

  test "rules retain filename-then-table order and stop at the first match", ctx do
    put_raw(ctx, rule("file-b", "post", "caller.origin_class", "eq", "user"), "b.toml")

    put_raw(
      ctx,
      rule("table-one", "post", "caller.origin_class", "eq", "agent") <>
        "\n" <>
        rule("table-two", "post", "caller.origin_class", "eq", "user"),
      "a.toml"
    )

    Rules.load!(ctx.base_dir, ["post"])
    assert {:deny, %{rule: "table-two"}} = Rules.evaluate(ctx.db, call())
  end

  test "fact escapes are total and dispatch denies even when the audit sink is unavailable",
       ctx do
    put_rule(ctx, rule("admin-read", "post", "caller.is_admin", "eq", true))
    Rules.load!(ctx.base_dir, ["post"])

    assert {:deny, %{code: "rule_error", rule: "admin-read", fact: "caller.is_admin"}} =
             Rules.evaluate(:missing_db, call())

    assert {:error, %{code: "rule_error"}} =
             Dispatch.dispatch(:missing_db, %{"post" => fn _ -> flunk("handler ran") end}, call())
  end

  test "caller facts cover origin, admin, multi-role, unbound, retired, and malformed cases",
       ctx do
    {:paired, _} =
      Devices.pair(ctx.db, %{device_id: "d1", claimed_name: "Carla", platform: nil, model: nil})

    {:pending, _} =
      Devices.pair(ctx.db, %{device_id: "d2", claimed_name: "Nora", platform: nil, model: nil})

    active = session(ctx.db, "active", "carla")
    retired = session(ctx.db, "retired", "nora")
    Org.retire(ctx.db, retired.session_key, "user:nora", 1_000)
    Roles.create!(ctx.db, "alpha", "carla", active.session_key)
    Roles.create!(ctx.db, "beta", "carla", active.session_key)
    Roles.create!(ctx.db, "vacant", "nora", nil)
    Roles.create!(ctx.db, "old", "nora", nil)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE roles SET boundSessionKey = ?2 WHERE name = ?1", [
        "old",
        retired.session_key
      ])

    assertions = [
      {call("user:carla"), "caller.origin_class", "eq", "user", true},
      {call("agent:alpha"), "caller.origin_class", "eq", "agent", true},
      {call("process:cron"), "caller.origin_class", "eq", "process", true},
      {call("agent:alpha"), "caller.user", "eq", "carla", true},
      {call("agent:vacant"), "caller.user", "eq", "nora", false},
      {call("agent:old"), "caller.user", "eq", "nora", true},
      {call("process:cron"), "caller.user", "eq", "carla", false},
      {call("user:carla"), "caller.is_admin", "eq", true, true},
      {call("user:nora"), "caller.is_admin", "eq", false, true},
      {call("user:unknown"), "caller.is_admin", "eq", false, false},
      {call("agent:alpha"), "caller.roles", "in", ["alpha", "beta"], true},
      {call("agent:vacant"), "caller.roles", "not_in", ["alpha"], true},
      {call("agent:old"), "caller.roles", "not_in", ["old"], true},
      {call("broken"), "caller.roles", "not_in", ["alpha"], false}
    ]

    for {dispatch_call, fact, op, value, fires?} <- assertions do
      put_rule(ctx, rule("matrix", "post", fact, op, value))
      Rules.load!(ctx.base_dir, ["post"])
      assert match_result(Rules.evaluate(ctx.db, dispatch_call)) == fires?
    end

    put_rule(
      ctx,
      rule("live-count", "post", "org.live_sessions_owned_by_caller", "eq", 1)
    )

    Rules.load!(ctx.base_dir, ["post"])
    assert {:deny, %{rule: "live-count"}} = Rules.evaluate(ctx.db, call("user:carla"))
    assert :ok = Rules.evaluate(ctx.db, call("process:cron"))
    assert :ok = Rules.evaluate(ctx.db, call("broken"))
  end

  test "live session counts include rows with malformed overrides", ctx do
    session(ctx.db, "malformed-overrides", "carla")
    session(ctx.db, "healthy-overrides", "carla")
    session(ctx.db, "other-owner", "nora")
    retired = session(ctx.db, "retired-count", "carla")
    Org.retire(ctx.db, retired.session_key, "user:carla", 1_000)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE sessions SET overrides='{' WHERE sessionKey='malformed-overrides'")

    put_rule(ctx, rule("session-limit", "post", "org.live_sessions_owned_by_caller", "gte", 2))
    Rules.load!(ctx.base_dir, ["post"])
    assert {:deny, %{rule: "session-limit"}} = Rules.evaluate(ctx.db, call("user:carla"))
    assert :ok = Rules.evaluate(ctx.db, call("user:nora"))
  end

  test "a remedy gated by a rule without a remedy remains available", ctx do
    put_raw(ctx, """
    [[rule]]
    name = "needs-remedy"
    verb = "post"
    effect = "remedy"
    deny_when = [{ fact = "assignment.verdicts", op = "not_in", value = ["tests-passed"] }]
    text = "remedy required"
    [rule.remedy]
    action = "wake"
    produces = "tests-passed"
    target_session = "{holder_key}"
    [rule.remedy.params]
    prompt = "review"

    [[rule]]
    name = "conditional-wake-gate"
    verb = "wake"
    deny_when = [{ fact = "caller.is_admin", op = "eq", value = false }]
    text = "admin required"
    """)

    assert [%{name: "needs-remedy"}, %{name: "conditional-wake-gate"}] =
             Rules.load!(ctx.base_dir, ["post", "wake"])

    holder = session(ctx.db, "remedy-gate-holder", "carla")
    assigned = assignment(ctx, holder.session_key, {:user, "carla"})
    dispatch_call = p3_call("post", {:session, holder.session_key}, %{assignment_id: assigned.id})

    assert {:deny, %{code: "rule_denied", rule: "needs-remedy"}} =
             Rules.evaluate(ctx.db, dispatch_call)

    verdict(ctx, holder.session_key, assigned.id, "tests-passed")
    assert :ok = Rules.evaluate(ctx.db, dispatch_call)
  end

  test "work_item.has_topline distinguishes unknown, invisible, inactive, and active membership",
       ctx do
    :ok = Toplines.ensure_schema(ctx.db)

    :ok =
      DB.execute(
        ctx.db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('fact_carla',0,1),('fact_kay',0,1),('fact_root',1,1)"
      )

    for {id, owner} <- [
          {"wi_fact_none", "fact_carla"},
          {"wi_fact_linked", "fact_carla"},
          {"wi_fact_foreign", "fact_kay"}
        ] do
      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO work_items
            (id, title, ownerUserId, state, createdByUser, createdContextKnown, createdAt)
          VALUES (?1, ?1, ?2, 'open', ?2, 1, 1)
          """,
          [id, owner]
        )
    end

    fact_call = fn origin, work_item_id ->
      call(origin) |> put_in([:params, :work_item_id], work_item_id)
    end

    put_rule(ctx, rule("known-none", "post", "work_item.has_topline", "eq", false))
    Rules.load!(ctx.base_dir, ["post"])

    assert {:deny, %{rule: "known-none"}} =
             Rules.evaluate(ctx.db, fact_call.("user:fact_carla", "wi_fact_none"))

    assert {:deny, %{rule: "known-none"}} =
             Rules.evaluate(ctx.db, fact_call.("user:fact_root", "wi_fact_foreign"))

    assert :ok = Rules.evaluate(ctx.db, fact_call.("user:fact_carla", "wi_missing"))
    assert :ok = Rules.evaluate(ctx.db, fact_call.("user:fact_carla", "wi_fact_foreign"))
    assert :ok = Rules.evaluate(ctx.db, call("process:tightbeam"))
    assert :ok = Rules.evaluate(ctx.db, fact_call.("process:tightbeam", "wi_fact_none"))

    topline =
      Toplines.create(ctx.db, %{
        principal: {:user, "fact_carla"},
        params: %{title: "Fact proof", idempotency_key: "fact-create"},
        now: 10
      }).topline

    linked =
      Toplines.link_work(ctx.db, %{
        principal: {:user, "fact_carla"},
        params: %{
          topline_id: topline.id,
          work_item_id: "wi_fact_linked",
          reason: "explicit membership",
          idempotency_key: "fact-link"
        },
        now: 11
      }).membership

    put_rule(ctx, rule("known-active", "post", "work_item.has_topline", "eq", true))
    Rules.load!(ctx.base_dir, ["post"])

    assert {:deny, %{rule: "known-active"}} =
             Rules.evaluate(ctx.db, fact_call.("user:fact_carla", "wi_fact_linked"))

    assert {:deny, %{rule: "known-active"}} =
             Rules.evaluate(ctx.db, fact_call.("user:fact_root", "wi_fact_linked"))

    Toplines.unlink_work(ctx.db, %{
      principal: {:user, "fact_carla"},
      params: %{
        membership_id: linked.id,
        reason: "episode ended",
        idempotency_key: "fact-unlink"
      },
      now: 12
    })

    assert :ok = Rules.evaluate(ctx.db, fact_call.("user:fact_carla", "wi_fact_linked"))

    put_rule(ctx, rule("known-ended", "post", "work_item.has_topline", "eq", false))
    Rules.load!(ctx.base_dir, ["post"])

    assert {:deny, %{rule: "known-ended"}} =
             Rules.evaluate(ctx.db, fact_call.("user:fact_carla", "wi_fact_linked"))
  end

  test "target facts cover active retired missing ghost dm and main sessions", ctx do
    active = session(ctx.db, Org.personal_session_key("carla"), "carla", kind: "main")
    dm = session(ctx.db, "dm", "nora", kind: "dm")
    custom = session(ctx.db, "custom", "nora")
    retired = session(ctx.db, "retired", "carla")
    Org.retire(ctx.db, retired.session_key, "user:carla", 1_000)

    assertions = [
      {active.session_key, "target.owner", "carla", true},
      {active.session_key, "target.archetype", "default", true},
      {active.session_key, "target.host", "testhost", true},
      {active.session_key, "target.kind", "main", true},
      {active.session_key, "target.state", "active", true},
      {dm.session_key, "target.kind", "dm", true},
      {custom.session_key, "target.kind", "custom", true},
      {retired.session_key, "target.state", "retired", true},
      {"missing", "target.kind", "main", false},
      {"ghost-key", "target.state", "retired", false},
      {nil, "target.kind", "main", false}
    ]

    for {key, fact, value, fires?} <- assertions do
      put_rule(ctx, rule("target", "post", fact, "eq", value))
      Rules.load!(ctx.base_dir, ["post"])
      assert match_result(Rules.evaluate(ctx.db, %{call() | session_key: key})) == fires?
    end
  end

  test "quota counts exact verb attempts strictly inside 24h and excludes denied rows", ctx do
    now = System.system_time(:millisecond)

    for {ts, kind, verb, origin} <- [
          {now - 1, "verb", "post", "user:carla"},
          {now - 86_400_000, "verb", "post", "user:carla"},
          {now - 2, "denied", "post", "user:carla"},
          {now - 2, "verb", "wake", "user:carla"},
          {now - 2, "verb", "post", "user:nora"}
        ] do
      {:ok, _} =
        DB.query(ctx.db, "INSERT INTO events (ts, kind, verb, origin) VALUES (?1, ?2, ?3, ?4)", [
          ts,
          kind,
          verb,
          origin
        ])
    end

    assert EventLog.verb_count(ctx.db, "user:carla", "post", now - 86_400_000) == 1

    put_rule(ctx, rule("quota", "post", "caller.verb_count_24h", "gte", 1))
    Rules.load!(ctx.base_dir, ["post"])
    assert {:deny, %{rule: "quota"}} = Rules.evaluate(ctx.db, call())
    assert :ok = Rules.evaluate(ctx.db, call("malformed"))
  end

  test "rule denial is before the handler and records exactly one denied row", ctx do
    put_rule(ctx, rule("stop", "post", "caller.origin_class", "eq", "user"))
    Rules.load!(ctx.base_dir, ["post"])

    assert {:error, %{code: "rule_denied", message: "stop: denied"}} =
             Dispatch.dispatch(ctx.db, %{"post" => fn _ -> flunk("handler ran") end}, call())

    assert [%{kind: "denied", verb: "post"}] = EventLog.events_after(ctx.db, 0, 10)
    {:ok, [[payload]]} = DB.query(ctx.db, "SELECT payload FROM events")
    assert payload =~ "rule_denied"
    assert payload =~ "stop"
  end

  test "zero rules preserves success, handler denial, mutation, and event behavior", ctx do
    Rules.load!(ctx.base_dir, ["post"])
    {:ok, _} = DB.query(ctx.db, "CREATE TABLE domain (value INTEGER NOT NULL)")

    success = fn _ ->
      {:ok, _} = DB.query(ctx.db, "INSERT INTO domain VALUES (1)")
      %{ok: true}
    end

    assert {:ok, %{ok: true}} = Dispatch.dispatch(ctx.db, %{"post" => success}, call())

    assert {:error, %{code: "constitutional"}} =
             Dispatch.dispatch(ctx.db, %{"post" => fn _ -> %{code: "constitutional"} end}, call())

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM domain")
    assert Enum.map(EventLog.events_after(ctx.db, 0, 10), & &1.kind) == ["verb", "denied"]
  end

  test "zero rules still check code completion evidence and record each missing fact as an FYI",
       ctx do
    :ok = DB.execute(ctx.db, "INSERT INTO users (userId,createdAt) VALUES ('carla',1)")
    holder = session(ctx.db, "zero-rule-holder", "carla", archetype: "coder")
    assignment = assignment(ctx, holder.session_key, {:user, "carla"})
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    completion =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: assignment.id,
        kind: "completion"
      })

    expected_fyi = [
      fyi_line("this code assignment has no verified verdict from its holder"),
      fyi_line("this code assignment has no review conclusion")
    ]

    assert {:ok, %{attest: %{kind: "completion", id: attest_id} = attest, fyi: ^expected_fyi}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion)

    assert attest.fyi == expected_fyi

    assert {:ok, [["closed", ^attest_id]]} =
             DB.query(
               ctx.db,
               "SELECT state,closingAttestId FROM assignments WHERE id=?1",
               [assignment.id]
             )

    assert [%{id: ^attest_id, kind: "completion", fyi: ^expected_fyi}] =
             Assignments.list_attests(ctx.db, assignment.id)

    refute Enum.any?(EventLog.events_after(ctx.db, 0, 10), &(&1.kind == "denied"))
  end

  test "a declared denial precedes required owner data without changing domain state", ctx do
    Tightbeam.Archetypes.load!(ctx.base_dir)

    config = %{
      db: ctx.db,
      base_dir: ctx.base_dir,
      default_harness: :claude,
      default_model: Model.new("fable"),
      max_live_sessions_per_user: 5
    }

    handler = Gateway.handlers(config)["spawn"]

    process_call =
      Map.merge(call("process:cron"), %{verb: "spawn", principal: {:process, "cron"}})

    Rules.load!(ctx.base_dir, ["spawn"])

    assert {:error, %{code: "owner_required"}} =
             Dispatch.dispatch(ctx.db, %{"spawn" => handler}, process_call)

    put_rule(ctx, rule("statute", "spawn", "caller.origin_class", "eq", "process"))
    Rules.load!(ctx.base_dir, ["spawn"])

    assert {:error, %{code: "rule_denied"}} =
             Dispatch.dispatch(ctx.db, %{"spawn" => handler}, process_call)

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")
  end

  test "P3 fact registry has exact names and load-time types", ctx do
    list_facts = [
      "assignment.independent_verdict_kinds",
      "assignment.qualifying_review_verdict_kinds",
      "assignment.artifact_kinds"
    ]

    for fact <- list_facts do
      put_rule(ctx, rule("valid-list", "attest", fact, "in", ["reviewed-clean"]))
      assert [_] = Rules.load!(ctx.base_dir, ["attest"])

      put_rule(ctx, rule("bad-list-op", "attest", fact, "eq", ["reviewed-clean"]))

      assert_unavailable(ctx, ~r/invalid for a list fact/, fn ->
        Rules.load!(ctx.base_dir, ["attest"])
      end)

      put_rule(ctx, rule("bad-list-value", "attest", fact, "not_in", []))

      assert_unavailable(ctx, ~r/non-empty flat list/, fn ->
        Rules.load!(ctx.base_dir, ["attest"])
      end)
    end

    for removed <- [
          "assignment.cross_harness_verdict_kinds",
          "assignment.cross_provider_verdict_kinds"
        ] do
      put_rule(ctx, rule("removed-review-fact", "attest", removed, "in", ["reviewed-clean"]))

      assert_unavailable(ctx, ~r/unknown fact/, fn -> Rules.load!(ctx.base_dir, ["attest"]) end)
    end

    put_rule(
      ctx,
      rule("overlap", "assign", "assign.declared_files_overlap_open", "eq", true)
    )

    assert [_] = Rules.load!(ctx.base_dir, ["assign"])

    put_rule(
      ctx,
      rule("overlap-ne", "assign", "assign.declared_files_overlap_open", "ne", false)
    )

    assert [_] = Rules.load!(ctx.base_dir, ["assign"])

    put_rule(
      ctx,
      rule("bad-overlap", "assign", "assign.declared_files_overlap_open", "eq", "true")
    )

    assert_unavailable(ctx, ~r/does not match bool/, fn ->
      Rules.load!(ctx.base_dir, ["assign"])
    end)

    put_rule(
      ctx,
      rule("producing", "attest", "assignment.is_producing_card", "eq", true)
    )

    assert [_] = Rules.load!(ctx.base_dir, ["attest"])

    put_rule(
      ctx,
      rule("bad-producing", "attest", "assignment.is_producing_card", "eq", "true")
    )

    assert_unavailable(ctx, ~r/does not match bool/, fn ->
      Rules.load!(ctx.base_dir, ["attest"])
    end)

    put_rule(ctx, rule("removed", "attest", "assignment.verdict_kinds_any", "in", ["x"]))

    assert_unavailable(ctx, ~r/unknown fact/, fn -> Rules.load!(ctx.base_dir, ["attest"]) end)

    # Migration proof (verification-papertrail-v1): an org rule still gating the
    # deleted producer fact fails loud at boot, naming file and rule.
    put_rule(
      ctx,
      rule("dead-produced", "attest", "assignment.produced_verdict_kinds", "not_in", [
        "tests-passed"
      ])
    )

    error =
      assert_unavailable(ctx, fn -> Rules.load!(ctx.base_dir, ["attest"]) end)

    assert error.message =~ "unknown fact"
    assert error.message =~ "dead-produced"
    assert error.message =~ "rule.toml"

    put_rule(
      ctx,
      rule(
        "bad-list-member",
        "attest",
        "assignment.qualifying_review_verdict_kinds",
        "in",
        [1]
      )
    )

    assert_unavailable(ctx, ~r/non-empty flat list/, fn ->
      Rules.load!(ctx.base_dir, ["attest"])
    end)
  end

  test "P3 fact nil, empty-list, and overlap presence matrix", ctx do
    holder = session(ctx.db, "p3-holder", "carla", archetype: "coder")
    assignment = assignment(ctx, holder.session_key, {:user, "carla"})
    review = assignment(ctx, holder.session_key, {:user, "carla"}, reviews: assignment.id)

    list_facts = [
      "assignment.qualifying_review_verdict_kinds",
      "assignment.artifact_kinds"
    ]

    for fact <- list_facts do
      put_rule(ctx, rule("missing", "attest", fact, "not_in", ["required"]))
      Rules.load!(ctx.base_dir, ["attest"])

      assert :ok = Rules.evaluate(ctx.db, p3_call("attest", nil, %{kind: "completion"}))

      assert :ok =
               Rules.evaluate(
                 ctx.db,
                 p3_call("attest", nil, %{assignment_id: 123, kind: "completion"})
               )

      assert :ok =
               Rules.evaluate(
                 ctx.db,
                 p3_call("attest", nil, %{assignment_id: "unknown", kind: "completion"})
               )

      assert {:deny, %{rule: "missing"}} =
               Rules.evaluate(
                 ctx.db,
                 p3_call("attest", nil, %{assignment_id: assignment.id, kind: "completion"})
               )

      assert {:deny, %{code: "rule_error", fact: ^fact}} =
               Rules.evaluate(
                 :missing_db,
                 p3_call("attest", nil, %{assignment_id: assignment.id, kind: "completion"})
               )
    end

    put_rule(
      ctx,
      rule("producing", "attest", "assignment.is_producing_card", "eq", true)
    )

    Rules.load!(ctx.base_dir, ["attest"])

    for params <- [
          %{kind: "completion"},
          %{assignment_id: 123, kind: "completion"},
          %{assignment_id: "unknown", kind: "completion"}
        ] do
      assert :ok = Rules.evaluate(ctx.db, p3_call("attest", nil, params))
    end

    assert {:deny, %{rule: "producing"}} =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: assignment.id, kind: "completion"})
             )

    assert :ok =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: review.id, kind: "completion"})
             )

    assert {:deny, %{code: "rule_error", fact: "assignment.is_producing_card"}} =
             Rules.evaluate(
               :missing_db,
               p3_call("attest", nil, %{assignment_id: assignment.id, kind: "completion"})
             )

    _existing = assignment(ctx, holder.session_key, {:user, "carla"}, files: ["lib/a.ex"])

    overlap_cases = [
      {%{}, true, false},
      {%{files: []}, true, false},
      {%{files: "lib/a.ex"}, true, false},
      {%{files: ["ok", " "]}, true, false},
      {%{files: [String.duplicate("x", 2_001)]}, true, false},
      {%{files: [String.duplicate("é", 2_000)]}, false, true},
      {%{files: [" " <> String.duplicate("x", 2_000) <> " "]}, false, true},
      {%{files: ["lib/other.ex"]}, false, true},
      {%{files: ["lib/a.ex", "lib/a.ex"]}, true, true}
    ]

    for {params, expected, fires?} <- overlap_cases do
      put_rule(
        ctx,
        rule("overlap", "assign", "assign.declared_files_overlap_open", "eq", expected)
      )

      Rules.load!(ctx.base_dir, ["assign"])
      result = Rules.evaluate(ctx.db, p3_call("assign", {:user, "carla"}, params))
      assert match_result(result) == fires?
    end

    put_rule(
      ctx,
      rule("wrong-verb", "attest", "assign.declared_files_overlap_open", "eq", true)
    )

    Rules.load!(ctx.base_dir, ["attest"])
    assert :ok = Rules.evaluate(ctx.db, p3_call("attest", nil, %{files: ["lib/a.ex"]}))

    put_rule(
      ctx,
      rule("overlap-error", "assign", "assign.declared_files_overlap_open", "eq", true)
    )

    Rules.load!(ctx.base_dir, ["assign"])

    assert {:deny, %{code: "rule_error", fact: "assign.declared_files_overlap_open"}} =
             Rules.evaluate(
               :missing_db,
               p3_call("assign", {:user, "carla"}, %{files: ["lib/a.ex"]})
             )
  end

  test "check-tier assignment facts are nil for every unresolved assignment shape", ctx do
    holder = session(ctx.db, "check-tier-holder", "carla", archetype: "coder")
    assignment = assignment(ctx, holder.session_key, {:user, "carla"})

    unresolved_params = [
      %{kind: "completion"},
      %{assignment_id: 123, kind: "completion"},
      %{assignment_id: "unknown", kind: "completion"}
    ]

    for params <- unresolved_params do
      for {fact, op, value} <- [
            {"assignment.verdicts", "not_in", ["required"]},
            {"assignment.holder_archetype", "eq", "coder"},
            {"assignment.caller_is_holder", "eq", true},
            {"assignment.caller_is_holder", "eq", false}
          ] do
        put_rule(ctx, rule("unresolved", "attest", fact, op, value))
        Rules.load!(ctx.base_dir, ["attest"])

        assert :ok =
                 Rules.evaluate(
                   ctx.db,
                   p3_call("attest", {:session, holder.session_key}, params)
                 )
      end
    end

    put_rule(
      ctx,
      rule("resolved", "attest", "assignment.caller_is_holder", "eq", true)
    )

    Rules.load!(ctx.base_dir, ["attest"])

    assert {:deny, %{rule: "resolved"}} =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", {:session, holder.session_key}, %{
                 assignment_id: assignment.id,
                 kind: "completion"
               })
             )
  end

  test "two required verdict statutes deny under each missing kind's own name", ctx do
    holder = session(ctx.db, "two-kind-holder", "carla", archetype: "coder")
    assignment = assignment(ctx, holder.session_key, {:user, "carla"})

    put_raw(ctx, """
    [[rule]]
    name = "needs-tests"
    verb = "attest"
    text = "tests required"
    external_producer = true
    deny_when = [
      { fact = "attest.kind", op = "eq", value = "completion" },
      { fact = "assignment.verdicts", op = "not_in", value = ["tests-passed"] }
    ]

    [[rule]]
    name = "needs-review"
    verb = "attest"
    text = "review required"
    external_producer = true
    deny_when = [
      { fact = "attest.kind", op = "eq", value = "completion" },
      { fact = "assignment.verdicts", op = "not_in", value = ["reviewed-clean"] }
    ]
    """)

    Rules.load!(ctx.base_dir, ["attest"])

    completion =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: assignment.id,
        kind: "completion"
      })

    assert {:deny, %{rule: "needs-tests"}} = Rules.evaluate(ctx.db, completion)
    verdict(ctx, holder.session_key, assignment.id, "tests-passed")
    assert {:deny, %{rule: "needs-review"}} = Rules.evaluate(ctx.db, completion)
  end

  test "completion gate loader exception preserves unrelated remedy-link validation",
       ctx do
    shipped =
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")

    put_raw(ctx, shipped)
    loaded_rules = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assert Enum.map(loaded_rules, & &1.name) == [
             "completion-requires-review",
             "implementation-requires-posture",
             "implementation-dispatch-requires-posture"
           ]

    # The rest of this test edits the completion rule alone.
    shipped = shipped |> String.split("\n# Posture gate") |> hd()
    put_raw(ctx, shipped)
    assert [loaded] = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    assert loaded.name == "completion-requires-review"
    assert loaded.external_producer
    assert loaded.remedy.action == "wake"
    assert loaded.remedy.produces == "reviewed-clean"
    assert loaded.remedy.accountable_notice
    refute Map.has_key?(loaded.remedy.params, :reviews)

    # The exception is the rule's own declaration, never its name: the same rule
    # without the declaration needs the linked-review binding, and the same
    # declaration under another name keeps the exception.
    put_raw(ctx, String.replace(shipped, "accountable_notice = true\n", ""))

    assert_unavailable(ctx, ~r/linked-review-fact remedy requires reviews/, fn ->
      Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    end)

    put_raw(ctx, String.replace(shipped, "completion-requires-review", "unrelated-review-rule"))
    assert [renamed] = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    assert renamed.remedy.accountable_notice

    put_raw(
      ctx,
      String.replace(shipped, "accountable_notice = true", "accountable_notice = \"yes\"")
    )

    assert_unavailable(ctx, ~r/accountable_notice must be a boolean/, fn ->
      Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    end)

    for extra <- [~s(reviews = "{assignment_id}"), ~s(arbitrary = "value")] do
      put_raw(ctx, shipped <> "\n" <> extra <> "\n")

      assert_unavailable(ctx, ~r/remedy wake has invalid params/, fn ->
        Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
      end)
    end

    put_raw(ctx, String.replace(shipped, "external_producer = true", "external_producer = false"))

    %{log: log} =
      assert_unavailable(ctx, ~r/F1 unsatisfied verdict gate/, fn ->
        Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
      end)

    assert log =~ "rule graph validation unavailable: ArgumentError: invalid argument"

    assert %{unavailable_verbs: [%{name: "completion-requires-review", reason: graph_reason}]} =
             Rules.status()

    assert graph_reason =~ "F1 unsatisfied verdict gate"
    refute graph_reason =~ "ArgumentError"

    assigned =
      shipped
      |> String.replace(~s(action = "wake"), ~s(action = "assign"))
      |> String.replace("accountable_notice = true\n", "")
      |> String.replace(~s(target_session = "{holder_key}"), ~s(target_role = "reviewer-code"))
      |> String.replace(~r/^prompt = .*$/m, ~s(subject = "review {assignment_id}"))

    put_raw(ctx, assigned)

    assert_unavailable(ctx, ~r/linked-review-fact remedy requires reviews/, fn ->
      Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    end)

    put_raw(ctx, assigned <> ~s(\nreviews = "{holder_key}"\n))

    assert_unavailable(ctx, ~r/linked-review-fact remedy requires reviews/, fn ->
      Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    end)

    put_raw(ctx, assigned <> ~s(\nreviews = "{assignment_id}"\n))
    assert [linked] = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    assert linked.remedy.params.reviews == "{assignment_id}"
    assert linked.conditions == loaded.conditions
  end

  test "restored independent verdict fact accepts the prior linked-review shape", ctx do
    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1)")

    holder = session(ctx.db, "producer", "carla", archetype: "coder")
    reviewer = session(ctx.db, "reviewer", "other", harness: "claude", provider: "anthropic")
    producer = assignment(ctx, holder.session_key, {:user, "carla"})
    review = assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: producer.id)

    verdict(ctx, reviewer.session_key, review.id, "reviewed-clean")

    put_rule(
      ctx,
      rule(
        "independent",
        "attest",
        "assignment.independent_verdict_kinds",
        "in",
        ["reviewed-clean"]
      )
    )

    Rules.load!(ctx.base_dir, ["attest"])

    assert {:deny, %{rule: "independent"}} =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: producer.id, kind: "completion"})
             )
  end

  test "qualifying review ignores harness/provider", ctx do
    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1)")

    holder = session(ctx.db, "producer", "carla", archetype: "coder")
    reviewer = session(ctx.db, "reviewer", "other", harness: "claude", provider: "anthropic")
    third = session(ctx.db, "third", "other", harness: "codex", provider: "openai")
    producer = assignment(ctx, holder.session_key, {:user, "carla"}, effect_kind: "policy")

    verdict(ctx, reviewer.session_key, producer.id, "direct")

    valid_review =
      assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: producer.id)

    verdict(ctx, third.session_key, valid_review.id, "third-session")
    user_verdict(ctx, "carla", valid_review.id, "user-on-review")

    put_rule(
      ctx,
      rule(
        "qualified",
        "attest",
        "assignment.qualifying_review_verdict_kinds",
        "in",
        ["reviewed-clean"]
      )
    )

    Rules.load!(ctx.base_dir, ["attest"])

    assert :ok =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: producer.id, kind: "completion"})
             )

    verdict(ctx, reviewer.session_key, valid_review.id, "changes-requested")

    assert :ok =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: producer.id, kind: "completion"})
             )

    verdict(ctx, reviewer.session_key, valid_review.id, "reviewed-clean")

    assert {:deny, %{rule: "qualified"}} =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: producer.id, kind: "completion"})
             )
  end

  test "uncovered producer commits are named in the completion FYI", ctx do
    :ok =
      DB.execute(ctx.db, "INSERT INTO users (userId,createdAt) VALUES ('carla',1),('other',1)")

    stub_commit_ref_validation()
    holder = session(ctx.db, "coverage-producer", "carla", archetype: "coder")
    reviewer = session(ctx.db, "coverage-reviewer", "other", archetype: "reviewer")

    producer = assignment(ctx, holder.session_key, {:user, "carla"}, effect_kind: "code")

    review =
      assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: producer.id)

    producer_refs = fixture_commit_refs()
    missing_commit = hd(producer_refs)["commit"]

    review_refs = [
      %{
        "repo" => hd(producer_refs)["repo"],
        "commit" => String.duplicate("b", 40)
      }
    ]

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             commit_ref_verdict(
               ctx,
               reviewer.session_key,
               review.id,
               "reviewed-clean",
               review_refs
             )

    assert %{attest: %{verdictKind: "verified"}} =
             commit_ref_verdict(ctx, holder.session_key, producer.id, "verified", producer_refs)

    put_raw(
      ctx,
      File.read!(
        Path.expand("support/fixtures/kungfu/agentic-engineering/rules/engineering.toml", __DIR__)
      )
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    completion =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: producer.id,
        kind: "completion"
      })

    assert :ok = Rules.evaluate(ctx.db, completion)

    expected_fyi = [
      fyi_line(
        "the latest independent clean review does not list verified commit #{missing_commit}"
      )
    ]

    assert {:ok, %{attest: %{id: attest_id, fyi: ^expected_fyi}, fyi: ^expected_fyi}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion)

    assert {:ok, [["closed", ^attest_id]]} =
             DB.query(ctx.db, "SELECT state,closingAttestId FROM assignments WHERE id=?1", [
               producer.id
             ])

    assert [%{fyi: ^expected_fyi}] =
             Enum.filter(Assignments.list_attests(ctx.db, producer.id), &(&1.id == attest_id))
  end

  test "artifact kinds fact resolves holder-recorded kinds only (A6)", ctx do
    holder = session(ctx.db, "artifact-holder", "carla", archetype: "coder")
    other = session(ctx.db, "artifact-other", "other")
    assignment = assignment(ctx, holder.session_key, {:user, "carla"})
    attach_work_item(ctx, assignment.id, "wi_artifact_fact")

    # Empty list for a holder who recorded nothing: `not_in` fires.
    put_rule(
      ctx,
      rule("no-report", "attest", "assignment.artifact_kinds", "not_in", ["report"])
    )

    Rules.load!(ctx.base_dir, ["attest"])

    assert {:deny, %{rule: "no-report"}} =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: assignment.id, kind: "completion"})
             )

    # Another session's report and the holder's kinds on OTHER items do not count.
    record_artifact(ctx, "wi_artifact_fact", other.session_key, "report", "in-workspace")

    other_assignment = assignment(ctx, holder.session_key, {:user, "carla"})
    attach_work_item(ctx, other_assignment.id, "wi_artifact_elsewhere")
    record_artifact(ctx, "wi_artifact_elsewhere", holder.session_key, "report", "in-workspace")

    assert {:deny, %{rule: "no-report"}} =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: assignment.id, kind: "completion"})
             )

    # The holder's own recording on the assignment's work item resolves, in every
    # state — a released row counts exactly as an in-workspace one.
    record_artifact(ctx, "wi_artifact_fact", holder.session_key, "report", "released")

    assert :ok =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: assignment.id, kind: "completion"})
             )

    # Nil for an unresolvable assignment: the statute never matches.
    assert :ok =
             Rules.evaluate(
               ctx.db,
               p3_call("attest", nil, %{assignment_id: "asg_missing", kind: "completion"})
             )
  end

  test "P3 review and artifact statutes deny before attest and allow after proof", ctx do
    :ok =
      DB.execute(ctx.db, "INSERT INTO users (userId,createdAt) VALUES ('carla',1),('other',1)")

    holder = session(ctx.db, "gate-holder", "carla", archetype: "coder")
    reviewer = session(ctx.db, "gate-reviewer", "other", archetype: "reviewer")
    assignment = assignment(ctx, holder.session_key, {:user, "carla"}, effect_kind: "policy")
    parent = self()
    actual_attest = ctx.handlers["attest"]

    handlers =
      Map.put(ctx.handlers, "attest", fn call ->
        send(parent, :attest_handler_invoked)
        actual_attest.(call)
      end)

    put_raw(ctx, review_gate_rule())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    completion =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: assignment.id,
        kind: "completion"
      })

    assert {:error, %{code: "rule_denied", rule: "needs-independent-review"}} =
             Dispatch.dispatch(ctx.db, handlers, completion)

    refute_received :attest_handler_invoked
    assert Assignments.attest_count(ctx.db, assignment.id) == 0
    assert Assignments.open_count(ctx.db, holder.session_key) == 1
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT count(*) FROM events WHERE kind = 'denied'")

    review = assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: assignment.id)
    verdict(ctx, reviewer.session_key, review.id, "reviewed-clean")

    assert {:ok, %{assignment: %{state: "closed"}}} =
             Dispatch.dispatch(ctx.db, handlers, completion)

    assert_received :attest_handler_invoked

    review_completion =
      p3_call("attest", {:session, reviewer.session_key}, %{
        assignment_id: review.id,
        kind: "completion"
      })

    assert {:ok, %{assignment: %{state: "closed", effectKind: "review"}}} =
             Dispatch.dispatch(ctx.db, handlers, review_completion)

    evidence_assignment =
      assignment(ctx, holder.session_key, {:user, "carla"}, effect_kind: "evidence")

    evidence_completion =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: evidence_assignment.id,
        kind: "completion"
      })

    assert {:ok, %{assignment: %{state: "closed", effectKind: "evidence"}}} =
             Dispatch.dispatch(ctx.db, handlers, evidence_completion)

    artifact_assignment =
      assignment(ctx, holder.session_key, {:user, "carla"}, effect_kind: "policy")

    attach_work_item(ctx, artifact_assignment.id, "wi_artifact_gate")
    put_raw(ctx, artifact_gate_rule())
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    artifact_completion =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: artifact_assignment.id,
        kind: "completion"
      })

    # A spec artifact by the holder and a report by ANOTHER session do not
    # satisfy the gate: the papertrail must be the holder's own report.
    record_artifact(ctx, "wi_artifact_gate", holder.session_key, "spec", "in-workspace")
    record_artifact(ctx, "wi_artifact_gate", "gate-reviewer", "report", "in-workspace")

    assert {:error, %{code: "rule_denied", rule: "needs-results-artifact"}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, artifact_completion)

    # A holder-recorded report satisfies it — state-blind, an archived row counts.
    record_artifact(ctx, "wi_artifact_gate", holder.session_key, "report", "archived")

    assert {:ok, %{assignment: %{state: "closed"}}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, artifact_completion)
  end

  test "shipped code review opens before any holder test receipt", ctx do
    holder = session(ctx.db, "receipt-holder", "carla", archetype: "coder")
    other = session(ctx.db, "receipt-other", "other", archetype: "coder")
    reviewer = session(ctx.db, "receipt-reviewer", "reviewer", archetype: "reviewer")
    producer = assignment(ctx, holder.session_key, {:user, "carla"})

    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1)")

    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    review_call =
      p3_call("assign", {:user, "reviewer"}, %{
        subject: "review receipt producer",
        reviews_assignment_id: producer.id,
        idempotency_key: nil,
        files: nil
      })
      |> Map.put(:session_key, reviewer.session_key)

    assert {:ok, early} = Dispatch.dispatch(ctx.db, ctx.handlers, review_call)
    producer_id = producer.id
    assert early.reviewsAssignmentId == producer_id
    assert early.effectKind == "review"
    assert early.holderKey != holder.session_key
    assert review_count(ctx.db, producer.id) == 1

    user_verdict(ctx, "carla", producer.id, "tests-passed", "user claim")
    verdict(ctx, other.session_key, producer.id, "tests-passed", "other session claim")
    verdict(ctx, holder.session_key, producer.id, "tests-passed")

    assert review_count(ctx.db, producer.id) == 1

    verdict(
      ctx,
      holder.session_key,
      producer.id,
      "tests-passed",
      "node-a:/repo abc123; mix test test/rules_test.exs; passed: 1 test"
    )

    assert {:ok, %{reviewsAssignmentId: ^producer_id, effectKind: "review"}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, review_call)

    assert review_count(ctx.db, producer.id) == 2
  end

  test "early review admission is independent of producer effect and holder label", ctx do
    reviewer = session(ctx.db, "effect-reviewer", "reviewer", archetype: "reviewer")

    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1)")

    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    cases = [
      {"code held by coder", "coder", "code", true},
      {"code held by product owner", "product-owner", "code", true},
      {"policy held by product owner", "product-owner", "policy", false},
      {"policy held by coder", "coder", "policy", false},
      {"documentation classified as policy", "coder", "policy", false}
    ]

    for {label, holder_archetype, effect_kind, needs_receipt?} <- cases do
      holder =
        session(ctx.db, "effect-holder-#{label}", "carla", archetype: holder_archetype)

      producer =
        assignment(ctx, holder.session_key, {:user, "carla"},
          effect_kind: effect_kind,
          subject: label
        )

      review_call =
        p3_call("assign", {:user, "reviewer"}, %{
          subject: "review #{label}",
          reviews_assignment_id: producer.id,
          idempotency_key: nil,
          files: nil
        })
        |> Map.put(:session_key, reviewer.session_key)

      if needs_receipt? do
        assert {:ok, early} = Dispatch.dispatch(ctx.db, ctx.handlers, review_call)

        assert early.reviewsAssignmentId == producer.id
        assert early.effectKind == "review"
        assert early.holderKey != holder.session_key
        assert review_count(ctx.db, producer.id) == 1

        verdict(
          ctx,
          holder.session_key,
          producer.id,
          "tests-passed",
          "node-a:/repo effect123; mix test test/rules_test.exs; passed: #{label}"
        )
      end

      assert {:ok, %{reviewsAssignmentId: producer_id, effectKind: "review"}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, review_call)

      assert producer_id == producer.id
      assert review_count(ctx.db, producer.id) == if(needs_receipt?, do: 2, else: 1)
    end
  end

  test "shipped completion is recorded while a same-source independent review is pending", ctx do
    holder = engineering_session(ctx.db, "receipt-remedy-holder", "carla", archetype: "coder")

    reviewer =
      engineering_session(ctx.db, "receipt-remedy-reviewer", "carla", archetype: "reviewer-code")

    owner =
      engineering_session(ctx.db, Org.personal_session_key("carla"), "carla",
        archetype: "orchestrator"
      )

    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1)")

    Roles.create!(ctx.db, "reviewer-code", "carla", reviewer.session_key)
    producer = assignment(ctx, holder.session_key, {:user, "carla"})
    attach_work_item(ctx, producer.id, "review-notice")

    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    stub_commit_ref_validation()
    refs = fixture_commit_refs()

    assert %{attest: %{verdictKind: "verified"}} =
             commit_ref_verdict(ctx, holder.session_key, producer.id, "verified", refs)

    completion =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: producer.id,
        kind: "completion",
        commit_refs: refs
      })

    assert {:ok,
            %{
              assignment: %{id: producer_id, state: "open"},
              attest: %{kind: "completion"} = completion_attest
            }} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion)

    assert producer_id == producer.id
    assert completion_attest.bySession == holder.session_key
    assert completion_attest.commitRefs == refs
    assert review_count(ctx.db, producer.id) == 0

    # The gate's notice is one ordinary stored notice to the accountable owner; it
    # starts no review-remedy episode and staffs no reviewer.
    assert RailRemedy.episode(ctx.db, "completion-requires-review", producer.id) == nil

    assert [notice] = review_gate_notices(ctx.db, producer.id)
    assert notice.session_key == owner.session_key
    assert notice.owner_user_id == "carla"
    assert notice.consumer == "prompt"
    assert notice.summon == 1
    assert notice.creator_session_key == nil

    assert notice.prompt ==
             "Coordinate independent review of assignment #{producer.id}; preserve current evidence and direct staffing through its accountable owner."

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE workItemId=?1", [
               "review-notice"
             ])

    assert {:ok, review} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               p3_call("assign", {:user, "carla"}, %{
                 subject: "owner-directed independent review",
                 reviews_assignment_id: producer.id,
                 idempotency_key: nil,
                 files: nil
               })
               |> Map.put(:session_key, reviewer.session_key)
             )

    assert review.holderKey != holder.session_key

    reviewer_refs =
      Enum.map(refs, fn ref ->
        Map.put(ref, "repo", "#{Tightbeam.Placement.local_host_name()}:/tmp/reviewer-result")
      end)

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             commit_ref_verdict(
               ctx,
               reviewer.session_key,
               review.id,
               "reviewed-clean",
               reviewer_refs,
               "reviewed exact result"
             )

    assert {:ok, [["closed", "completed", closing_attest_id]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closingAttestId FROM assignments WHERE id=?1",
               [producer.id]
             )

    assert closing_attest_id == completion_attest.id
    assert review_count(ctx.db, producer.id) == 1
  end

  test "shipped completion records pending release and live-mutation work", ctx do
    holder =
      engineering_session(ctx.db, "non-code-completion-holder", "carla", archetype: "coder")

    owner =
      engineering_session(ctx.db, Org.personal_session_key("carla"), "carla",
        archetype: "orchestrator"
      )

    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1)")

    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    for effect_kind <- ["release", "live_mutation"] do
      producer = assignment(ctx, holder.session_key, {:user, "carla"}, effect_kind: effect_kind)

      assert {:ok, %{assignment: %{state: "open"}, attest: %{kind: "completion"}}} =
               Dispatch.dispatch(
                 ctx.db,
                 ctx.handlers,
                 p3_call("attest", {:session, holder.session_key}, %{
                   assignment_id: producer.id,
                   kind: "completion"
                 })
               )

      assert review_count(ctx.db, producer.id) == 0

      assert [%{session_key: session_key}] = review_gate_notices(ctx.db, producer.id)
      assert session_key == owner.session_key
    end
  end

  test "changes-requested wakes and reopens the author card, then fresh completion and clean review close it",
       ctx do
    holder = engineering_session(ctx.db, "review-change-author", "carla", archetype: "coder")

    reviewer =
      engineering_session(ctx.db, "review-change-judge", "reviewer", archetype: "reviewer-code")

    _owner =
      engineering_session(ctx.db, Org.personal_session_key("carla"), "carla",
        archetype: "orchestrator"
      )

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1),('reviewer', 0, 1)"
      )

    producer = assignment(ctx, holder.session_key, {:user, "carla"})
    attach_work_item(ctx, producer.id, "review-change-reopen")

    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    stub_commit_ref_validation()
    refs = fixture_commit_refs()

    assert %{attest: %{verdictKind: "verified"}} =
             commit_ref_verdict(ctx, holder.session_key, producer.id, "verified", refs)

    completion_call =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: producer.id,
        kind: "completion",
        commit_refs: refs
      })

    assert {:ok, %{assignment: %{state: "open"}, attest: completion_attest}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call)

    first_review =
      assignment(ctx, reviewer.session_key, {:user, "reviewer"}, reviews: producer.id)

    assert %{attest: %{verdictKind: "changes-requested"}} =
             commit_ref_verdict(
               ctx,
               reviewer.session_key,
               first_review.id,
               "changes-requested",
               refs
             )

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [producer.id])

    assert Enum.any?(Wakes.list_pending(ctx.db), fn wake ->
             wake.session_key == holder.session_key and wake.assignment_id == producer.id and
               wake.prompt =~ "requested changes"
           end)

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             commit_ref_verdict(
               ctx,
               reviewer.session_key,
               first_review.id,
               "reviewed-clean",
               refs
             )

    assert {:ok, [["closed", "completed", closing_attest_id]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closingAttestId FROM assignments WHERE id=?1",
               [producer.id]
             )

    assert closing_attest_id == completion_attest.id

    assert %{assignment: %{state: "closed"}} =
             Assignments.__handle__(
               ctx.db,
               "attest",
               p3_call("attest", {:session, reviewer.session_key}, %{
                 assignment_id: first_review.id,
                 kind: "completion"
               })
             )

    second_review =
      assignment(ctx, reviewer.session_key, {:user, "reviewer"}, reviews: producer.id)

    assert %{attest: %{verdictKind: "changes-requested"}} =
             commit_ref_verdict(
               ctx,
               reviewer.session_key,
               second_review.id,
               "changes-requested",
               refs
             )

    assert {:ok, [["open", nil, nil]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closingAttestId FROM assignments WHERE id=?1",
               [producer.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM assignment_reopenings WHERE assignmentId=?1",
               [producer.id]
             )

    assert Enum.any?(Wakes.list_pending(ctx.db), fn wake ->
             wake.session_key == holder.session_key and wake.assignment_id == producer.id and
               wake.prompt =~ "requested changes"
           end)

    # Reopening invalidates the earlier completion. Record the repaired work
    # before a clean review can close this new round.
    assert %{attest: %{verdictKind: "verified"}} =
             commit_ref_verdict(ctx, holder.session_key, producer.id, "verified", refs)

    assert {:ok, %{assignment: %{state: "open"}, attest: fresh_completion}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, completion_call)

    assert fresh_completion.id != completion_attest.id

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             commit_ref_verdict(
               ctx,
               reviewer.session_key,
               second_review.id,
               "reviewed-clean",
               refs
             )

    assert {:ok, [["closed", "completed", closing_attest_id]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closingAttestId FROM assignments WHERE id=?1",
               [producer.id]
             )

    assert closing_attest_id == fresh_completion.id
  end

  test "completion accepts a closed linked review of the exact integrated heads", ctx do
    holder = session(ctx.db, "integrated-subject-author", "carla", archetype: "coder")

    reviewer =
      session(ctx.db, "integrated-subject-reviewer", "reviewer", archetype: "reviewer-code")

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1),('reviewer', 0, 1)"
      )

    producer = assignment(ctx, holder.session_key, {:user, "carla"})
    review = assignment(ctx, reviewer.session_key, {:user, "reviewer"}, reviews: producer.id)

    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    stub_commit_ref_validation()
    refs = integrated_commit_refs()

    assert %{attest: %{verdictKind: "reviewed-clean", commitRefs: ^refs}} =
             commit_ref_verdict(
               ctx,
               reviewer.session_key,
               review.id,
               "reviewed-clean",
               refs
             )

    assert %{assignment: %{state: "closed"}} =
             Assignments.__handle__(
               ctx.db,
               "attest",
               p3_call("attest", {:session, reviewer.session_key}, %{
                 assignment_id: review.id,
                 kind: "completion"
               })
             )

    assert %{attest: %{verdictKind: "verified", commitRefs: ^refs}} =
             commit_ref_verdict(ctx, holder.session_key, producer.id, "verified", refs)

    assert {:ok, %{assignment: %{id: producer_id, state: "closed"}, attest: %{commitRefs: ^refs}}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               p3_call("attest", {:session, holder.session_key}, %{
                 assignment_id: producer.id,
                 kind: "completion",
                 commit_refs: refs
               })
             )

    assert producer_id == producer.id
    assert review_count(ctx.db, producer.id) == 1
  end

  test "shipped completion accepts same source commits across checkouts",
       ctx do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)

    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    holder = session(ctx.db, "same-source-completion-holder", "carla", archetype: "coder")

    reviewer =
      session(ctx.db, "same-source-completion-reviewer", "carla", archetype: "reviewer-code")

    commit = String.duplicate("a", 40)

    producer_refs = [%{"repo" => "testhost:/tmp/producer-checkout", "commit" => commit}]
    reviewer_refs = [%{"repo" => "testhost:/tmp/reviewer-checkout", "commit" => commit}]

    producer =
      assignment(ctx, holder.session_key, {:user, "carla"}, effect_kind: "code")

    review =
      assignment(ctx, reviewer.session_key, {:user, "carla"},
        reviews: producer.id,
        effect_kind: "review"
      )

    assert %{attest: %{verdictKind: "reviewed-clean"}} =
             Assignments.__handle__(
               ctx.db,
               "attest",
               p3_call("attest", {:session, reviewer.session_key}, %{
                 assignment_id: review.id,
                 kind: "verdict",
                 verdict_kind: "reviewed-clean",
                 commit_refs: reviewer_refs
               })
             )

    assert %{attest: %{verdictKind: "verified"}} =
             Assignments.__handle__(
               ctx.db,
               "attest",
               p3_call("attest", {:session, holder.session_key}, %{
                 assignment_id: producer.id,
                 kind: "verdict",
                 verdict_kind: "verified",
                 commit_refs: producer_refs
               })
             )

    assert Assignments.qualifying_verification_verdict_kinds(
             ctx.db,
             producer.id,
             holder.session_key,
             reviewer_refs
           ) == ["verified"]

    completion =
      p3_call("attest", {:session, holder.session_key}, %{
        assignment_id: producer.id,
        kind: "completion",
        commit_refs: producer_refs
      })

    assert :ok = Rules.evaluate(ctx.db, completion)
  end

  test "typed completion keeps code reviewed while receipt exemptions stay narrow", ctx do
    :ok =
      DB.execute(ctx.db, "INSERT INTO users (userId,createdAt) VALUES ('carla',1),('reviewer',1)")

    coder = engineering_session(ctx.db, "receipt-closed", "carla", archetype: "coder")

    noncoder =
      engineering_session(ctx.db, "receipt-orchestrator", "carla", archetype: "orchestrator")

    reviewer =
      engineering_session(ctx.db, "receipt-exempt-reviewer", "reviewer",
        archetype: "reviewer-code"
      )

    closed = assignment(ctx, coder.session_key, {:user, "carla"}, effect_kind: "coordination")
    open_coder = assignment(ctx, coder.session_key, {:user, "carla"})

    policy =
      assignment(ctx, noncoder.session_key, {:user, "carla"}, effect_kind: "policy")

    orchestration =
      assignment(ctx, noncoder.session_key, {:user, "carla"}, effect_kind: "evidence")

    assert %{assignment: %{state: "closed"}} =
             Assignments.__handle__(
               ctx.db,
               "attest",
               p3_call("attest", {:session, coder.session_key}, %{
                 assignment_id: closed.id,
                 kind: "completion"
               })
             )

    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/engineering.toml")
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    coder_completion =
      p3_call("attest", {:session, coder.session_key}, %{
        assignment_id: open_coder.id,
        kind: "completion"
      })

    evidence_completion =
      p3_call("attest", {:session, noncoder.session_key}, %{
        assignment_id: orchestration.id,
        kind: "completion"
      })

    assert {:deny, %{rule: "completion-requires-review"}} =
             Rules.evaluate(ctx.db, coder_completion)

    assert orchestration.reviewsAssignmentId == nil
    assert orchestration.effectKind == "evidence"

    assert {:ok, %{assignment: %{id: orchestration_id, state: "closed"}}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, evidence_completion)

    assert orchestration_id == orchestration.id

    ordinary =
      p3_call("assign", {:user, "reviewer"}, %{
        subject: "ordinary assignment",
        idempotency_key: nil,
        files: nil
      })
      |> Map.put(:session_key, reviewer.session_key)

    assert {:ok, %{reviewsAssignmentId: nil}} =
             Dispatch.dispatch(ctx.db, ctx.handlers, ordinary)

    for producer <- [policy, closed] do
      call =
        p3_call("assign", {:user, "reviewer"}, %{
          subject: "exempt review",
          reviews_assignment_id: producer.id,
          idempotency_key: nil,
          files: nil
        })
        |> Map.put(:session_key, reviewer.session_key)

      assert {:ok, %{reviewsAssignmentId: reviewed}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, call)

      assert reviewed == producer.id
    end
  end

  test "row-commit and verb notices summon without bypassing a later deny", ctx do
    holder = session(ctx.db, "notice-holder", "carla", archetype: "coder")

    put_raw(ctx, """
    [[rule]]
    name = "assignment-opened"
    verb = "assign"
    edges = ["row-commit"]
    effect = "notice"
    text = "record assignment opening"
    deny_when = [{ fact = "assignment.state", op = "eq", value = "open" }]

    [rule.notice]
    target_session = "notice-holder"
    prompt = "assignment {assignment_id} opened"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    opened = assignment(ctx, holder.session_key, {:user, "carla"})

    assert [wake] = Wakes.list_pending(ctx.db)
    assert wake.session_key == holder.session_key
    assert wake.prompt == "assignment #{opened.id} opened"
    assert wake.origin == "remedy:assignment-opened"

    assert %{detail: detail} =
             ctx.db
             |> EventLog.lifecycle_events()
             |> Enum.find(&(&1.kind == "rule_notice" and &1.subject == wake.wake_id))

    assert detail =~ ~s("rule":"assignment-opened")
    assert detail =~ ~s("edge":"row-commit")
    assert detail =~ ~s("row_id":"#{opened.id}")
    assert detail =~ ~s("principal":"user:carla")

    put_raw(ctx, """
    [[rule]]
    name = "observe-post"
    verb = "post"
    effect = "notice"
    text = "observe the attempt"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]

    [rule.notice]
    target_session = "notice-holder"
    prompt = "post observed"

    [[rule]]
    name = "deny-post"
    verb = "post"
    text = "deny after observation"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assert {:error, %{code: "rule_denied", rule: "deny-post"}} =
             Dispatch.dispatch(
               ctx.db,
               %{"post" => fn _ -> flunk("handler ran") end},
               p3_call("post", {:user, "carla"}, %{})
             )

    assert Enum.any?(Wakes.list_pending(ctx.db), &(&1.prompt == "post observed"))
  end

  for enabled <- [false, true] do
    @generic_notice_subtree_rules enabled

    test "generic notices preserve verb, turn-end and row-commit elections with subtree rules #{enabled}",
         ctx do
      set_notice_test_flag(:subtree_rules, @generic_notice_subtree_rules)
      holder = engineering_session(ctx.db, "generic-notice-holder", "carla", archetype: "coder")
      recipient = engineering_session(ctx.db, "generic-notice-recipient", "carla")
      opened = assignment(ctx, holder.session_key, {:user, "carla"})

      assert %{name: "notice-recipient"} =
               Roles.create!(ctx.db, "notice-recipient", "carla", recipient.session_key)

      put_raw(ctx, """
      [[rule]]
      name = "generic-attest-observation"
      verb = "attest"
      edges = ["verb", "turn-end", "row-commit"]
      effect = "notice"
      text = "Observe a progress report"
      deny_when = [{ fact = "assignment.review_verdict_count", op = "eq", value = 0 }]

      [rule.notice]
      target_session = "#{recipient.session_key}"
      prompt = "Observed {assignment_id}."

      [[rule]]
      name = "generic-keyed-attest"
      verb = "attest"
      edges = ["verb", "turn-end", "row-commit"]
      effect = "notice"
      text = "Observe a progress report once per recipient"
      deny_when = [{ fact = "assignment.review_verdict_count", op = "eq", value = 0 }]

      [rule.notice]
      target_role = "notice-recipient"
      prompt = "Keyed {assignment_id}."
      idempotency_key = "progress:{assignment_id}"
      """)

      Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
      :ok = Wakes.activate_wait_recognition(ctx.db)

      call =
        p3_call("attest", {:session, holder.session_key}, %{
          assignment_id: opened.id,
          kind: "progress",
          note: "The same report"
        })

      before = System.system_time(:millisecond)
      assert {:ok, %{attest: %{id: first}}} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
      assert {:ok, %{attest: %{id: second}}} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
      assert first != second

      deny = """
      [[rule]]
      name = "refuse-generic-attest"
      verb = "attest"
      edges = ["verb", "turn-end"]
      text = "Refuse this report"
      deny_when = [{ fact = "attest.kind", op = "eq", value = "progress" }]
      """

      put_raw(ctx, deny, "zz-refusal.toml")
      Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

      assert {:error, %{code: "rule_denied", edge: "verb"}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, call)

      assert {:error, %{code: "rule_denied", edge: "turn-end"}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, Map.put(call, :edge, :turn_end))

      after_dispatch = System.system_time(:millisecond)

      assert {:ok, [[2]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM attests WHERE assignmentId=?1", [
                 opened.id
               ])

      unkeyed =
        for wake <- Wakes.list_pending(ctx.db),
            wake.origin == "remedy:generic-attest-observation",
            do: wake

      assert length(unkeyed) == 6
      assert length(Enum.uniq_by(unkeyed, & &1.wake_id)) == 6

      for wake <- unkeyed do
        assert_notice_wake_contract(
          wake,
          recipient.session_key,
          opened.id,
          nil,
          before,
          after_dispatch
        )

        assert wake.prompt == "Observed #{opened.id}."
      end

      unkeyed_ids = MapSet.new(unkeyed, & &1.wake_id)

      edges =
        for event <- EventLog.lifecycle_events(ctx.db),
            event.kind == "rule_notice",
            MapSet.member?(unkeyed_ids, event.subject),
            do: JSON.decode!(event.detail)["edge"]

      assert edges == ["verb", "row-commit", "verb", "row-commit", "verb", "turn-end"]

      keyed_id =
        historical_review_wake_id(
          "generic-keyed-attest",
          recipient.session_key,
          "progress:#{opened.id}"
        )

      assert notice_count(ctx.db, "remedy:generic-keyed-attest") == 1
      keyed = Wakes.get(ctx.db, keyed_id)

      assert_notice_wake_contract(
        keyed,
        recipient.session_key,
        opened.id,
        nil,
        before,
        after_dispatch
      )

      assert keyed.target_role == "notice-recipient"
      assert keyed.prompt == "Keyed #{opened.id}."

      assert :ok = Roles.bind(ctx.db, "notice-recipient", holder.session_key)

      assert {:error, %{code: "rule_denied", edge: "verb"}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, call)

      rebound_id =
        historical_review_wake_id(
          "generic-keyed-attest",
          holder.session_key,
          "progress:#{opened.id}"
        )

      assert %{session_key: target, target_role: "notice-recipient"} =
               Wakes.get(ctx.db, rebound_id)

      assert target == holder.session_key
      assert Wakes.get(ctx.db, keyed_id) == keyed
      assert notice_count(ctx.db, "remedy:generic-keyed-attest") == 2
    end
  end

  test "a generic row-commit observation can emit for multiple sender candidates", ctx do
    set_notice_test_flag(:follow_up_data_rows, true)
    holder = engineering_session(ctx.db, "candidate-holder", "carla", archetype: "coder")

    senders =
      for key <- ["candidate-first", "candidate-second"],
          do: engineering_session(ctx.db, key, "carla", archetype: "coder")

    enqueue = fn origin, id ->
      assert {:ok, seq} =
               Ledger.enqueue(ctx.db, %{
                 session_key: holder.session_key,
                 origin: origin,
                 message_id: id,
                 prompt: "Queued work"
               })

      seq
    end

    for sender <- senders, index <- 1..3 do
      enqueue.("session:#{sender.session_key}", "#{sender.session_key}-#{index}")
    end

    for index <- 1..13, do: enqueue.("process:seed", "candidate-seed-#{index}")

    put_raw(ctx, """
    [[rule]]
    name = "queue-candidate-notice"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "Observe a sender with queued work"
    deny_when = [
      { fact = "turn.backlogged", op = "eq", value = true },
      { fact = "turn.caller_queued_count", op = "gte", value = 3 },
    ]

    [rule.notice]
    target_session = "{caller_session_key}"
    prompt = "Queued by {caller_origin}."
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    :ok = Wakes.activate_wait_recognition(ctx.db)

    {trigger, stored} =
      commit_operational_notice(ctx.db, :retry, fn ->
        enqueue.("process:seed", "candidate-crossing")
      end)

    assert notice_count(ctx.db, "remedy:queue-candidate-notice") == 0
    finish_operational_follow_up(ctx.db, stored, "queued_turn", trigger, nil, "queued")
    origin = "remedy:queue-candidate-notice"
    assert notice_count(ctx.db, origin) == 2

    first_wakes =
      Map.new(senders, fn sender ->
        key = sender.session_key
        prompt = "Queued by session:#{key}."

        assert [wake] =
                 Enum.filter(
                   Wakes.list_pending(ctx.db),
                   &(&1.origin == origin and &1.session_key == key)
                 )

        assert wake.prompt == prompt
        assert wake.creator_session_key == key
        {key, wake}
      end)

    enqueue.("process:seed", "candidate-same-episode")
    assert notice_count(ctx.db, origin) == 4

    for {key, first} <- first_wakes do
      assert Wakes.get(ctx.db, first.wake_id) == first

      assert [second] =
               Enum.filter(Wakes.list_pending(ctx.db), fn wake ->
                 wake.origin == origin and wake.session_key == key and
                   wake.wake_id != first.wake_id
               end)

      assert second.prompt == first.prompt
      assert second.creator_session_key == key
      assert second.due_at >= first.due_at
    end
  end

  test "stored generic keyed follow-up preserves a predecessor wake before and after delivery",
       ctx do
    set_notice_test_flag(:follow_up_data_rows, true)
    holder = engineering_session(ctx.db, "predecessor-queue", "carla", archetype: "coder")
    recipient = engineering_session(ctx.db, "predecessor-recipient", "carla")
    name = "predecessor-queue-observation"
    origin = "remedy:#{name}"

    put_raw(ctx, """
    [[rule]]
    name = "#{name}"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "Observe the first queued turn"
    deny_when = [{ fact = "turn.queued_count", op = "eq", value = 1 }]

    [rule.notice]
    target_session = "#{recipient.session_key}"
    prompt = "Current wording."
    idempotency_key = "first:{session_key}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    :ok = Wakes.activate_wait_recognition(ctx.db)

    {{:ok, seq}, stored} =
      commit_operational_notice(ctx.db, :retry, fn ->
        Ledger.enqueue(ctx.db, %{
          session_key: holder.session_key,
          origin: "process:seed",
          message_id: "predecessor-source",
          prompt: "First queued turn"
        })
      end)

    assert notice_count(ctx.db, origin) == 0

    id = historical_review_wake_id(name, recipient.session_key, "first:#{holder.session_key}")
    due = System.system_time(:millisecond) - 60_000

    Wakes.schedule(ctx.db, %{
      wake_id: id,
      session_key: recipient.session_key,
      origin: origin,
      prompt: "Predecessor wording.",
      due_at: due,
      summon: true
    })

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM row_reaction_actions")
    assert %{wake_id: ^id, due_at: ^due, state: "pending"} = prior = Wakes.get(ctx.db, id)

    finish_operational_follow_up(ctx.db, stored, "queued_turn", seq, nil, "queued")
    assert Wakes.get(ctx.db, id) == prior

    scheduler = start_rule_notice_scheduler(ctx.db)
    assert :ok = Wakes.fire_due(scheduler)
    _ = Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 60_000)
    assert_single_rule_notice_delivery(ctx.db, prior)

    replay_operational_notice(ctx.db, stored, nil)
    assert :ok = Wakes.fire_due(scheduler)
    assert_single_rule_notice_delivery(ctx.db, prior)

    refute Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "rule_notice_failed" and event.subject == name
           end)
  end

  test "generic row-commit wake and accepted action commit together after interruption", ctx do
    set_notice_test_flag(:follow_up_data_rows, true)
    holder = engineering_session(ctx.db, "atomic-notice-holder", "carla", archetype: "coder")
    name = "observe-atomic-queue"

    put_raw(ctx, """
    [[rule]]
    name = "#{name}"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "Observe the queued turn"
    deny_when = [{ fact = "turn.queued_count", op = "eq", value = 1 }]

    [rule.notice]
    target_session = "#{holder.session_key}"
    prompt = "Queued turn observed."
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    :ok = Wakes.activate_wait_recognition(ctx.db)

    {{:ok, seq}, {pending_id, payload} = pending} =
      commit_operational_notice(ctx.db, :retry, fn ->
        Ledger.enqueue(ctx.db, %{
          session_key: holder.session_key,
          origin: "process:seed",
          message_id: "atomic-notice-source",
          prompt: "Queued work"
        })
      end)

    assert notice_count(ctx.db, "remedy:#{name}") == 0
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM row_reaction_actions")

    finish_operational_follow_up(ctx.db, pending, "queued_turn", seq, nil, "queued")
    assert [%{wake_id: wake_id, due_at: due_at} = wake] = Wakes.list_pending(ctx.db)

    query = """
    SELECT a.status,a.plan,a.result,e.event
    FROM row_reaction_actions a JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
    """

    assert {:ok, [["accepted", plan, result, event]]} = recorded = DB.query(ctx.db, query)

    assert %{
             "rule" => ^name,
             "kind" => "schedule_notice",
             "provenance" => %{"source" => %{"source" => "identity", "name" => ^name}}
           } = JSON.decode!(plan)

    assert %{"scheduled_wake_id" => ^wake_id, "due_at" => ^due_at} = JSON.decode!(result)

    assert %{
             "kind" => "generic_rule_notice",
             "occurrence" => ["recognition", ^pending_id, nil, 1, 0],
             "source" => %{"kind" => "queued_turn", "id" => ^seq}
           } = JSON.decode!(event)

    replay_operational_notice(ctx.db, pending, nil)
    assert DB.query(ctx.db, query) == recorded
    assert Wakes.list_pending(ctx.db) == [wake]

    # The saved occurrence already has its full emission set. A newly
    # matching family does not get to elect another notice from that source.
    recipient = engineering_session(ctx.db, "later-notice-recipient", "carla")
    original = File.read!(Path.join([ctx.base_dir, "identity", "rules", "rule.toml"]))

    later =
      original
      |> String.replace(name, "observe-later-queue")
      |> String.replace(holder.session_key, recipient.session_key)

    put_raw(ctx, later, "later.toml")
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    transitions =
      payload
      |> JSON.decode!()
      |> get_in(["facts", "transitions"])
      |> Tightbeam.Recognition.TransitionCodec.decode!()

    assert {:ok, effects} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transitions))

    assert Enum.sort(for {:notice, rule, _, _} <- effects, do: rule.name) ==
             Enum.sort([name, "observe-later-queue"])

    replay_operational_notice(ctx.db, pending, nil)
    assert DB.query(ctx.db, query) == recorded
    assert Wakes.list_pending(ctx.db) == [wake]

    refute Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "rule_notice_failed" and
               event.subject in [name, "observe-later-queue"]
           end)
  end

  test "a filing fact selects its addressed principal and routes an exact request notice", ctx do
    assert {:ok, _} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    raiser = session(ctx.db, "filing-raiser", "carla")
    recipient = session(ctx.db, "briefing-recipient", "carla")

    put_raw(ctx, """
    [[rule]]
    name = "filing-notice"
    verb = "condition"
    edges = ["row-commit"]
    effect = "notice"
    text = "route an addressed decision request"
    deny_when = [
      { fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" },
      { fact = "decision_request.addressed_principal", op = "eq", value = "user:carla" },
      { fact = "condition_fact.matches", op = "eq", value = true }
    ]

    [rule.notice]
    target_session = "briefing-recipient"
    prompt = "Investigate decision {decision_request_id}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    earliest_due = System.system_time(:millisecond)

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{question: "Choose a route?"})
      )

    # Besides the routed notice, main's deadline-lapse reminder waits for Main.
    {[deadline], [wake]} =
      Wakes.list_pending(ctx.db)
      |> Enum.split_with(
        &String.starts_with?(&1.prompt, "Operator decision #{request.id} passed")
      )

    assert deadline.due_at == request.deadline_at
    assert wake.session_key == recipient.session_key
    assert wake.prompt == "Investigate decision #{request.id}"
    assert wake.origin == "remedy:filing-notice"
    assert wake.summon
    assert wake.due_at in earliest_due..System.system_time(:millisecond)

    digest =
      :crypto.hash(:sha256, "filing-notice\0" <> request.id)
      |> Base.encode16(case: :lower)

    assert wake.wake_id == "w_rule_" <> digest

    assert {:ok, [[fact_id]]} =
             DB.query(ctx.db, "SELECT id FROM condition_facts WHERE scope=?1", [request.id])

    transition = %{
      verb: "condition",
      domain: "condition_fact",
      row_id: fact_id,
      owner_user_id: "carla",
      principal: "agent:filing-raiser",
      cause: "operator-ask",
      bindings: %{
        conditionKind: "decision-request-filed",
        conditionScope: request.id,
        conditionAfterId: fact_id - 1,
        conditionFactId: fact_id,
        decisionRequestId: request.id
      },
      field: %{name: "id", old: nil, new: fact_id}
    }

    assert {:ok, :ok} = DB.transaction(ctx.db, &Wakes.row_commit_in_txn(&1, [transition]))

    assert [same_wake] =
             Enum.reject(
               Wakes.list_pending(ctx.db),
               &String.starts_with?(&1.prompt, "Operator decision ")
             )

    assert same_wake.wake_id == wake.wake_id

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               ready_key = {Wakes, :wait_recognition_ready, txn.conn}
               previous = Process.get(ready_key)
               Process.put(ready_key, false)

               try do
                 assert_raise Wakes.RuleEvaluationUnavailable, fn ->
                   Wakes.row_commit_in_txn(txn, [transition])
                 end
               after
                 Process.put(ready_key, previous)
               end

               :ok
             end)

    assert {:ok, _} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('other',0,1)")

    other_raiser = session(ctx.db, "other-filing-raiser", "other")

    other_request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, other_raiser.session_key, %{question: "Choose another route?"})
      )

    assert {:ok, [["decision-request-filed"]]} =
             DB.query(ctx.db, "SELECT kind FROM condition_facts WHERE scope=?1", [
               other_request.id
             ])

    assert [same_wake] =
             Enum.reject(
               Wakes.list_pending(ctx.db),
               &String.starts_with?(&1.prompt, "Operator decision ")
             )

    assert same_wake.wake_id == wake.wake_id

    scheduler = start_rule_notice_scheduler(ctx.db)
    assert :ok = Wakes.fire_due(scheduler)
    _ = Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 60_000)
    assert {:ok, :ok} = DB.transaction(ctx.db, &Wakes.row_commit_in_txn(&1, [transition]))
    assert :ok = Wakes.fire_due(scheduler)
    assert_single_rule_notice_delivery(ctx.db, wake)
  end

  test "an older pending filing notice delivers once under its original identity", ctx do
    owner = "example-owner"

    assert {:ok, []} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES (?1,0,1)", [
               owner
             ])

    raiser = session(ctx.db, "filing-source", owner)
    recipient = session(ctx.db, "filing-target", owner)

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{question: "Original request?"})
      )

    assert {:ok, [[fact_id]]} =
             DB.query(ctx.db, "SELECT id FROM condition_facts WHERE scope=?1", [request.id])

    digest =
      :crypto.hash(:sha256, "filing-brief\0" <> request.id)
      |> Base.encode16(case: :lower)

    wake_id = "w_rule_" <> digest
    target = recipient.session_key
    prompt = "Brief #{request.id}"

    Wakes.schedule(ctx.db, %{
      wake_id: wake_id,
      session_key: target,
      origin: "remedy:filing-brief",
      due_at: System.system_time(:millisecond) - 60_000,
      prompt: prompt,
      summon: true
    })

    assert %{state: "pending", due_at: original_due} = wake = Wakes.get(ctx.db, wake_id)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               """
               SELECT COUNT(*) FROM row_reaction_actions
               WHERE json_extract(result,'$.wake_id')=?1
                  OR json_extract(result,'$.scheduled_wake_id')=?1
               """,
               [wake_id]
             )

    put_raw(ctx, """
    [[rule]]
    name = "filing-brief"
    verb = "condition"
    edges = ["row-commit"]
    effect = "notice"
    text = "brief a decision request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.notice]
    target_session = "#{target}"
    prompt = "Brief {decision_request_id}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    transition = %{
      verb: "condition",
      domain: "condition_fact",
      row_id: fact_id,
      owner_user_id: owner,
      principal: "session:#{raiser.session_key}",
      bindings: %{
        conditionKind: "decision-request-filed",
        conditionScope: request.id,
        conditionFactId: fact_id,
        decisionRequestId: request.id
      },
      field: %{name: "id", old: nil, new: fact_id}
    }

    assert {:ok, :ok} = DB.transaction(ctx.db, &Wakes.row_commit_in_txn(&1, [transition]))

    assert %{
             wake_id: ^wake_id,
             state: "pending",
             session_key: ^target,
             prompt: ^prompt,
             due_at: ^original_due
           } = Wakes.get(ctx.db, wake_id)

    scheduler = start_rule_notice_scheduler(ctx.db)
    assert :ok = Wakes.fire_due(scheduler)
    _ = Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 60_000)
    assert_single_rule_notice_delivery(ctx.db, wake)

    assert {:ok, :ok} = DB.transaction(ctx.db, &Wakes.row_commit_in_txn(&1, [transition]))
    assert :ok = Wakes.fire_due(scheduler)
    assert_single_rule_notice_delivery(ctx.db, wake)
  end

  defp start_rule_notice_scheduler(db) do
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    start_supervised!(
      {Wakes,
       db: db,
       name: :filing_rule_notice_scheduler,
       tick_ms: 60_000,
       deliver: fn wake ->
         {:ok, result} =
           DB.transaction(db, fn txn ->
             Gateway.deliver_prompt_in_txn(txn, wake.session_key, wake.origin, wake.prompt,
               wake_id: wake.wake_id,
               sender: wake.origin,
               target_gate: wake,
               fire_wake_in_txn: true
             )
           end)

         case result do
           {:staged, _} -> result
           other -> Gateway.complete_delivery(db, other)
         end
       end}
    )
  end

  defp assert_single_rule_notice_delivery(db, wake) do
    %{wake_id: id, session_key: target, prompt: prompt, due_at: due_at} = wake

    assert {:ok, [[^id, ^target, ^prompt, ^due_at, "fired", seq]]} =
             DB.query(
               db,
               """
               SELECT wakeId, sessionKey, prompt, dueAt, state, deliveredTurnSeq
               FROM wakes WHERE origin=?1
               """,
               [wake.origin]
             )

    assert is_integer(seq)

    assert {:ok, [[^seq, ^target]]} =
             DB.query(
               db,
               """
               SELECT seq, sessionKey FROM turns
               WHERE wakeId=?1 OR wakeId IN (
                 SELECT b.deliveryWakeId FROM notice_batch_members m
                 JOIN notice_batches b ON b.batchId=m.batchId
                 WHERE m.sourceWakeId=?1 AND b.state='delivered'
               )
               """,
               [id]
             )
  end

  test "a new role-addressed filing notice records a completed scheduling action", ctx do
    owner = "example-owner"

    assert {:ok, []} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES (?1,0,1)", [
               owner
             ])

    raiser = session(ctx.db, "filing-source", owner)
    recipient = session(ctx.db, "filing-target", owner)

    role = "filing-briefing"
    Roles.create!(ctx.db, role, owner, recipient.session_key)
    rule_name = "filing-brief"

    put_raw(ctx, """
    [[rule]]
    name = "#{rule_name}"
    verb = "condition"
    edges = ["row-commit"]
    effect = "notice"
    text = "brief a decision request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.notice]
    target_role = "#{role}"
    prompt = "Brief {decision_request_id}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{question: "New request?"})
      )

    assert {:ok, [[^rule_name, wake_id, due_at]]} =
             DB.query(
               ctx.db,
               """
               SELECT json_extract(a.plan,'$.rule'),
                      json_extract(a.result,'$.scheduled_wake_id'),
                      json_extract(a.result,'$.due_at')
               FROM row_reaction_actions a
               JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
               WHERE e.org=?1 AND json_extract(e.event,'$.decisionRequestId')=?2
                 AND json_extract(a.plan,'$.kind')='schedule_notice' AND a.status='accepted'
               """,
               [owner, request.id]
             )

    assert %{
             state: "pending",
             due_at: ^due_at,
             session_key: session_key,
             target_role: ^role,
             summon: true,
             prompt: prompt
           } = Wakes.get(ctx.db, wake_id)

    assert session_key == recipient.session_key
    assert prompt == "Brief #{request.id}"
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert Wakes.get(ctx.db, wake_id).state == "pending"
  end

  test "refused operator ask does not publish a fabricated supersession", ctx do
    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1)"
             )

    raiser = session(ctx.db, "ask-raiser", "carla")
    closed_assignment = assignment(ctx, raiser.session_key, {:user, "carla"})

    assert %{state: "closed", outcome: "revoked"} =
             Assignments.__handle__(
               ctx.db,
               "revoke-assignment",
               p3_call("revoke-assignment", {:user, "carla"}, %{
                 assignment_id: closed_assignment.id,
                 reason: "closed assignment refusal fixture"
               })
             )

    old =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{question: "original decision?"})
      )

    put_raw(ctx, """
    [[rule]]
    name = "observe-supersession"
    verb = "operator-ask"
    edges = ["row-commit"]
    effect = "notice"
    text = "record decision supersession"
    deny_when = [{ fact = "decision_request.status", op = "eq", value = "open" }]

    [rule.notice]
    target_session = "ask-raiser"
    prompt = "decision superseded"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    before_wake_ids = MapSet.new(Wakes.list_pending(ctx.db), & &1.wake_id)

    # A linked assignment that does not exist still refuses the ask.
    assert %{code: "not_found"} =
             Escalation.operator_ask(
               ctx.db,
               operator_ask_call(ctx.db, raiser.session_key, %{
                 question: "refused replacement?",
                 supersedes: old.id,
                 assignment: closed_assignment.id <> "-missing"
               })
             )

    assert Escalation.get(
             ctx.db,
             %{origin: "user:carla", principal: {:user, "carla"}, params: %{}},
             old.id
           ).status == "open"

    pending = Wakes.list_pending(ctx.db)
    assert MapSet.new(pending, & &1.wake_id) == before_wake_ids
    refute Enum.any?(pending, &(&1.prompt == "decision superseded"))
  end

  test "row-commit caller facts use the acting session principal", ctx do
    actor = session(ctx.db, "row-actor", "carla", archetype: "coder")
    target = session(ctx.db, "row-caller-target", "carla", archetype: "coder")

    put_raw(ctx, """
    [[rule]]
    name = "agent-opened-assignment"
    verb = "assign"
    edges = ["row-commit"]
    effect = "notice"
    text = "record agent assignment opening"
    deny_when = [
      { fact = "assignment.state", op = "eq", value = "open" },
      { fact = "caller.origin_class", op = "eq", value = "agent" },
      { fact = "caller.user", op = "eq", value = "carla" }
    ]

    [rule.notice]
    target_session = "row-caller-target"
    prompt = "agent assignment opened"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    _opened = assignment(ctx, target.session_key, {:session, actor.session_key})

    assert Enum.any?(Wakes.list_pending(ctx.db), fn wake ->
             wake.prompt == "agent assignment opened" and
               wake.creator_session_key == actor.session_key
           end)
  end

  test "row-commit caller facts and notices preserve a remedy principal", ctx do
    target = session(ctx.db, "row-remedy-target", "carla", archetype: "coder")

    put_raw(ctx, """
    [[rule]]
    name = "remedy-opened-assignment"
    verb = "assign"
    edges = ["row-commit"]
    effect = "notice"
    text = "record remedy assignment opening"
    deny_when = [
      { fact = "assignment.state", op = "eq", value = "open" },
      { fact = "caller.origin_class", op = "eq", value = "remedy" },
      { fact = "caller.user", op = "eq", value = "carla" }
    ]

    [rule.notice]
    target_session = "row-remedy-target"
    prompt = "remedy assignment opened"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    item =
      Tightbeam.WorkItems.__handle__(ctx.db, "work-item-create", %{
        principal: {:user, "carla"},
        origin: "user:carla",
        params: %{title: "Assignment remedy notice"}
      })

    assert %{deliveryOwnerSessionKey: owner} =
             Tightbeam.WorkItems.__handle__(ctx.db, "work-item-update", %{
               principal: {:user, "carla"},
               origin: "user:carla",
               params: %{work_item_id: item.id, delivery_owner_session_key: target.session_key}
             })

    assert owner == target.session_key

    principal = {:remedy, %{statute: "assignment-remedy", action: "assign", owner: "carla"}}

    call =
      p3_call("assign", {:user, "carla"}, %{
        subject: "remedy-created assignment",
        work_item_id: item.id,
        idempotency_key: nil,
        reviews_assignment_id: nil,
        effect_kind: nil,
        files: nil
      })
      |> Map.merge(%{
        origin: "remedy:assignment-remedy",
        principal: principal,
        session_key: target.session_key
      })

    assert %{id: _assignment_id} = Assignments.__handle__(ctx.db, "assign", call)

    assert [wake] =
             ctx.db
             |> Wakes.list_pending()
             |> Enum.filter(&(&1.prompt == "remedy assignment opened"))

    assert %{detail: detail} =
             ctx.db
             |> EventLog.lifecycle_events()
             |> Enum.find(&(&1.kind == "rule_notice" and &1.subject == wake.wake_id))

    assert detail =~ ~s("principal":"remedy:assignment-remedy")

    # A remedy assignment that names no work item is opened with an FYI.
    assert %{workItemId: nil, fyi: [line]} =
             Assignments.__handle__(
               ctx.db,
               "assign",
               update_in(call.params, &Map.delete(&1, :work_item_id))
             )

    assert line ==
             "FYI: this production staffing names no work item; " <>
               "decide for yourself whether that is acceptable"
  end

  test "row-commit queue facts are scoped to the queued session and caller", ctx do
    session(ctx.db, "queue-spammer", "rules-test-owner", archetype: "default")
    target = session(ctx.db, "queue-fact-target", "carla", archetype: "coder")
    other = session(ctx.db, "queue-fact-other", "carla", archetype: "coder")

    {:ok, oldest_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: target.session_key,
        message_id: "queue-fact-oldest",
        origin: "agent:queue-spammer",
        prompt: "oldest queued message"
      })

    {:ok, newer_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: target.session_key,
        message_id: "queue-fact-newer",
        origin: "agent:queue-spammer",
        prompt: "newer queued message"
      })

    {:ok, newest_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: target.session_key,
        message_id: "queue-fact-other-caller",
        origin: "user:carla",
        prompt: "different caller"
      })

    {:ok, _other_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: other.session_key,
        message_id: "queue-fact-other-session",
        origin: "agent:queue-spammer",
        prompt: "different session"
      })

    now = System.system_time(:millisecond)

    for {seq, age_ms} <- [{oldest_seq, 120_000}, {newer_seq, 60_000}, {newest_seq, 10_000}] do
      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE turns SET createdAt=?1 WHERE seq=?2", [now - age_ms, seq])
    end

    put_raw(ctx, """
    [[rule]]
    name = "queue-snapshot"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe queued-turn facts"
    deny_when = [
      { fact = "turn.queued_count", op = "eq", value = 3 },
      { fact = "turn.oldest_age_ms", op = "gte", value = 90000 },
      { fact = "turn.caller_queued_count", op = "eq", value = 2 }
    ]

    [rule.notice]
    target_session = "{session_key}"
    prompt = "queued by {caller_origin}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    transition = %{
      verb: "post",
      domain: "queued_turn",
      owner_user_id: "carla",
      principal: "session:queue-spammer",
      row_id: "queue-fact-oldest",
      bindings: %{
        sessionKey: target.session_key,
        callerOrigin: "agent:queue-spammer"
      }
    }

    assert {:ok, [{:notice, rule, call, facts}]} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transition))

    assert {"turn.queued_count", 3} in facts
    assert {"turn.caller_queued_count", 2} in facts
    assert {"turn.oldest_age_ms", age_ms} = List.keyfind(facts, "turn.oldest_age_ms", 0)
    assert age_ms >= 120_000

    assert {:ok, {:ok, resolved}} =
             DB.transaction(ctx.db, &Rules.resolve_notice_in_txn(&1, rule, call))

    assert resolved.bound_session == target.session_key
    assert resolved.params.prompt == "queued by agent:queue-spammer"
  end

  test "row-commit notice bindings resolve the assignment opener session", ctx do
    opener = session(ctx.db, Org.personal_session_key("carla"), "carla", kind: "main")
    holder = session(ctx.db, "opener-binding-holder", "carla", archetype: "coder")
    opened = assignment(ctx, holder.session_key, {:user, "carla"})

    put_raw(ctx, """
    [[rule]]
    name = "assignment-opener-binding"
    verb = "assign"
    edges = ["row-commit"]
    effect = "notice"
    text = "route the notice to the assignment opener"
    deny_when = [{ fact = "assignment.state", op = "eq", value = "open" }]

    [rule.notice]
    target_session = "{assignment_opener_session}"
    prompt = "assignment {assignment_id} opened for {holder_key}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    transition = %{
      verb: "assign",
      domain: "assignment",
      owner_user_id: "carla",
      principal: "user:carla",
      bindings: %{assignmentId: opened.id}
    }

    assert {:ok, [{:notice, rule, call, _facts}]} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transition))

    assert {:ok, {:ok, resolved}} =
             DB.transaction(ctx.db, &Rules.resolve_notice_in_txn(&1, rule, call))

    assert resolved.bound_session == opener.session_key

    assert resolved.params.prompt ==
             "assignment #{opened.id} opened for #{holder.session_key}"
  end

  test "row-commit review-round and completed-fix facts use the subject work item", ctx do
    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1)")

    work_item_id = "wi_row_commit_rounds"
    prior_holder = session(ctx.db, "round-prior-holder", "carla", archetype: "coder")
    current_holder = session(ctx.db, "round-current-holder", "carla", archetype: "coder")
    reviewer = session(ctx.db, "round-reviewer", "carla", archetype: "reviewer-code")

    prior_fix =
      assignment(ctx, prior_holder.session_key, {:user, "carla"}, effect_kind: "coordination")

    attach_work_item(ctx, prior_fix.id, work_item_id)

    assert %{assignment: %{state: "closed"}} =
             Assignments.__handle__(
               ctx.db,
               "attest",
               p3_call("attest", {:session, prior_holder.session_key}, %{
                 assignment_id: prior_fix.id,
                 kind: "completion"
               })
             )

    current_fix = assignment(ctx, current_holder.session_key, {:user, "carla"})

    {:ok, _} =
      DB.query(ctx.db, "UPDATE assignments SET workItemId = ?2 WHERE id = ?1", [
        current_fix.id,
        work_item_id
      ])

    review = assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: current_fix.id)
    verdict(ctx, reviewer.session_key, review.id, "changes-requested", "first round")
    verdict(ctx, reviewer.session_key, review.id, "changes-requested", "second round")

    put_raw(ctx, """
    [[rule]]
    name = "review-round-count"
    verb = "attest"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe repeated review rounds"
    deny_when = [{ fact = "assignment.review_verdict_count", op = "eq", value = 2 }]

    [rule.notice]
    target_session = "round-reviewer"
    prompt = "review rounds observed"

    [[rule]]
    name = "completed-fix-count"
    verb = "assign"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe prior completed fixes"
    deny_when = [{ fact = "assignment.prior_completed_fix_count", op = "eq", value = 1 }]

    [rule.notice]
    target_session = "round-reviewer"
    prompt = "completed fixes observed"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    transitions = [
      %{
        verb: "attest",
        domain: "attest",
        owner_user_id: "carla",
        principal: "session:round-reviewer",
        bindings: %{assignmentId: review.id, workItemId: work_item_id}
      },
      %{
        verb: "assign",
        domain: "assignment",
        owner_user_id: "carla",
        principal: "user:carla",
        bindings: %{assignmentId: current_fix.id, workItemId: work_item_id}
      }
    ]

    assert {:ok, effects} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transitions))

    assert MapSet.new(effects, fn {:notice, rule, _call, _facts} -> rule.name end) ==
             MapSet.new(["review-round-count", "completed-fix-count"])

    assert Enum.any?(effects, fn {:notice, rule, _call, facts} ->
             rule.name == "review-round-count" and {"assignment.review_verdict_count", 2} in facts
           end)

    assert Enum.any?(effects, fn {:notice, rule, _call, facts} ->
             rule.name == "completed-fix-count" and
               {"assignment.prior_completed_fix_count", 1} in facts
           end)
  end

  test "working-without-assignment is evaluated only for a running-turn commit", ctx do
    unassigned = session(ctx.db, "running-unassigned", "carla", archetype: "coder")
    assigned = session(ctx.db, "running-assigned", "carla", archetype: "coder")
    _open = assignment(ctx, assigned.session_key, {:user, "carla"})

    put_raw(ctx, """
    [[rule]]
    name = "working-without-assignment"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe working session without assignment"
    deny_when = [{ fact = "session.working_without_open_assignment", op = "eq", value = true }]

    [rule.notice]
    target_session = "running-unassigned"
    prompt = "unassigned work observed"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    transitions = [
      %{
        verb: "post",
        domain: "running_turn",
        owner_user_id: "carla",
        principal: "session:running-unassigned",
        bindings: %{
          sessionKey: unassigned.session_key,
          callerOrigin: "session:#{unassigned.session_key}"
        }
      },
      %{
        verb: "post",
        domain: "running_turn",
        owner_user_id: "carla",
        principal: "session:running-assigned",
        bindings: %{
          sessionKey: assigned.session_key,
          callerOrigin: "session:#{assigned.session_key}"
        }
      },
      %{
        verb: "post",
        domain: "queued_turn",
        owner_user_id: "carla",
        principal: "session:running-unassigned",
        bindings: %{
          sessionKey: unassigned.session_key,
          callerOrigin: "session:#{unassigned.session_key}"
        }
      }
    ]

    assert {:ok, [{:notice, rule, _call, facts}]} =
             DB.transaction(ctx.db, &Rules.row_commit_effects_in_txn(&1, transitions))

    assert rule.name == "working-without-assignment"
    assert {"session.working_without_open_assignment", true} in facts
  end

  test "Ledger queue and claim commits reach AC6a row-commit rules", ctx do
    holder = session(ctx.db, "ac6a-ledger-event-holder", "carla", archetype: "coder")

    put_raw(ctx, """
    [[rule]]
    name = "ac6a-queued-depth-one"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe one queued turn"
    deny_when = [{ fact = "turn.queued_count", op = "eq", value = 1 }]

    [rule.notice]
    target_session = "ac6a-ledger-event-holder"
    prompt = "one queued turn observed"

    [[rule]]
    name = "ac6a-queued-depth-two"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe two queued turns"
    deny_when = [{ fact = "turn.queued_count", op = "eq", value = 2 }]

    [rule.notice]
    target_session = "ac6a-ledger-event-holder"
    prompt = "two queued turns observed"

    [[rule]]
    name = "ac6a-unassigned-running"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe unassigned running work"
    deny_when = [
      { fact = "session.working_without_open_assignment", op = "eq", value = true }
    ]

    [rule.notice]
    target_session = "ac6a-ledger-event-holder"
    prompt = "unassigned running turn observed"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    assert {:ok, _seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-ledger-event-one",
               origin: "session:#{holder.session_key}",
               prompt: "one queued turn"
             })

    assert {:ok, _seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-ledger-event-two",
               origin: "user:carla",
               prompt: "second queued turn"
             })

    assert {:ok, %{seq: _seq}} = Ledger.claim_next(ctx.db, holder.session_key, "ac6a-claim")

    assert {:ok, [[3]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE origin LIKE 'remedy:ac6a-%' AND state='pending'"
             )
  end

  test "row-commit rejects effects that cannot run after the governed write", ctx do
    put_raw(ctx, """
    [[rule]]
    name = "late-denial"
    verb = "assign"
    edges = ["row-commit"]
    text = "cannot deny a committed assignment"
    deny_when = [{ fact = "assignment.state", op = "eq", value = "open" }]
    """)

    assert_unavailable(ctx, ~r/edge "row-commit" requires effect = "notice"/, fn ->
      Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    end)
  end

  test "filing remedy wake keeps one producer and episode across replay", ctx do
    assert {:ok, _} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    raiser = session(ctx.db, "filing-remedy-raiser", "carla")
    recipient = session(ctx.db, "filing-remedy-recipient", "carla")
    bound = operator_assignment(ctx, raiser.session_key, "carla")

    put_raw(ctx, """
    [[rule]]
    name = "filing-remedy-wake"
    verb = "condition"
    edges = ["row-commit"]
    effect = "remedy"
    text = "wake for filed request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "wake"
    target_session = "filing-remedy-recipient"
    [rule.remedy.params]
    prompt = "Review decision {decision_request_id}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{
          question: "Review the filing?",
          assignment: bound.id
        })
      )

    assert is_binary(request.id)

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    ctx.db,
                    "SELECT status,producerKey,occurrence FROM rail_remedy_episodes WHERE statute='filing-remedy-wake' AND subject=?1",
                    [request.id]
                  ) do
               {:ok, [["live", key, 1]]} when is_binary(key) ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[wake_id]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId FROM wakes WHERE origin='remedy:filing-remedy-wake' AND prompt=?1",
               ["Review decision #{request.id}"]
             )

    assert {:ok, [["live", ^wake_id, 1]]} =
             DB.query(
               ctx.db,
               "SELECT status,producerKey,occurrence FROM rail_remedy_episodes WHERE statute='filing-remedy-wake' AND subject=?1",
               [request.id]
             )

    assert {:ok, [[fact_id]]} =
             DB.query(ctx.db, "SELECT id FROM condition_facts WHERE scope=?1", [request.id])

    transition = %{
      verb: "condition",
      domain: "condition_fact",
      row_id: fact_id,
      owner_user_id: "carla",
      principal: "agent:#{raiser.session_key}",
      cause: "operator-ask",
      bindings: %{
        conditionKind: "decision-request-filed",
        conditionScope: request.id,
        conditionAfterId: fact_id - 1,
        conditionFactId: fact_id,
        decisionRequestId: request.id,
        assignmentId: bound.id
      },
      field: %{name: "id", old: nil, new: fact_id}
    }

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn -> Wakes.row_commit_in_txn(txn, [transition]) end)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE origin='remedy:filing-remedy-wake'"
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM pending_recognition WHERE id LIKE 'filing-remedy:%'"
             )

    assert recipient.session_key != raiser.session_key
  end

  test "filing remedy assign creates an ordinary bound obligation", ctx do
    assert {:ok, _} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    raiser = session(ctx.db, "filing-assign-raiser", "carla")
    recipient = session(ctx.db, "filing-assign-recipient", "carla")
    Roles.create!(ctx.db, "filing-reviewer", "carla", recipient.session_key)
    bound = assignment(ctx, raiser.session_key, {:user, "carla"})
    attach_work_item(ctx, bound.id, "wi_filing_assign")
    set_work_item_owner(ctx, "wi_filing_assign", raiser.session_key)

    put_raw(ctx, """
    [[rule]]
    name = "filing-remedy-assign"
    verb = "condition"
    edges = ["row-commit"]
    effect = "remedy"
    text = "assign review for a filed request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "assign"
    target_role = "filing-reviewer"
    [rule.remedy.params]
    subject = "Review filing {decision_request_id}"
    work_item = "{work_item_id}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{
          question: "Assign a reviewer?",
          assignment: bound.id
        })
      )

    assigned? =
      Enum.any?(1..100, fn _ ->
        case DB.query(
               ctx.db,
               "SELECT status,producerKey FROM rail_remedy_episodes WHERE statute='filing-remedy-assign' AND subject=?1",
               [request.id]
             ) do
          {:ok, [["live", key]]} when is_binary(key) ->
            true

          _ ->
            Process.sleep(20)
            false
        end
      end)

    assert assigned?,
           inspect(
             DB.query(
               ctx.db,
               "SELECT detail FROM lifecycle_events WHERE kind='rail_remedy' AND subject='filing-remedy-assign' ORDER BY rowid DESC LIMIT 3"
             )
           )

    assert {:ok, [[producer_id]]} =
             DB.query(
               ctx.db,
               "SELECT producerKey FROM rail_remedy_episodes WHERE statute='filing-remedy-assign' AND subject=?1",
               [request.id]
             )

    recipient_key = recipient.session_key

    assert {:ok, [[^recipient_key, "open", subject]]} =
             DB.query(ctx.db, "SELECT holderKey,state,subject FROM assignments WHERE id=?1", [
               producer_id
             ])

    assert subject == "Review filing #{request.id}"
    assert producer_id != bound.id
  end

  test "filing remedy spawn creates one named producer session", ctx do
    assert {:ok, _} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    raiser = session(ctx.db, "filing-spawn-raiser", "carla")
    bound = operator_assignment(ctx, raiser.session_key, "carla")

    for bin <- ["claude-agent-acp"] do
      adapter = Path.join([ctx.base_dir, "adapters", "node_modules", ".bin", bin])
      File.mkdir_p!(Path.dirname(adapter))
      File.write!(adapter, "#!/bin/sh\nexit 0\n")
      File.chmod!(adapter, 0o755)
    end

    manifest =
      Path.join([
        ctx.base_dir,
        "adapters",
        "node_modules",
        Tightbeam.Harness.Claude.install_package(),
        "package.json"
      ])

    File.mkdir_p!(Path.dirname(manifest))

    File.write!(
      manifest,
      JSON.encode!(%{"version" => Tightbeam.Harness.Claude.adapter_version()})
    )

    auth_dir = Tightbeam.Homes.home_path(ctx.base_dir, "testhost", :claude)
    File.mkdir_p!(auth_dir)

    File.write!(
      Path.join(auth_dir, ".credentials.json"),
      ~s({"claudeAiOauth":{"accessToken":"test-token"}})
    )

    Tightbeam.Archetypes.load!(ctx.base_dir)

    spawn_handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.base_dir,
        default_harness: :claude,
        default_model: Model.new("claude-fable-5"),
        credential_status: fn _ -> :onboarded end,
        credential_kind: fn _ -> :subscription end,
        patch_adapter: fn _, _ -> :ok end
      })

    :ok = Tightbeam.FilingRemedy.install_handlers(ctx.db, spawn_handlers)

    put_raw(ctx, """
    [[rule]]
    name = "filing-remedy-spawn"
    verb = "condition"
    edges = ["row-commit"]
    effect = "remedy"
    text = "spawn a producer for a filed request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "spawn"
    name = "filing-worker"
    harness = "claude"
    model = "claude-fable-5"
    [rule.remedy.params]
    display = "Filing worker"
    """)

    Rules.load!(ctx.base_dir, Map.keys(spawn_handlers))

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{
          question: "Start a producer?",
          assignment: bound.id
        })
      )

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    ctx.db,
                    "SELECT attempts FROM pending_recognition WHERE id LIKE 'filing-remedy:%' LIMIT 1"
                  ) do
               {:ok, [[attempts]]} when attempts >= 1 ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    # The producer was committed before its first completion receipt. Expire the
    # existing lease and let the ordinary retry reconcile the same operation key.
    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Tightbeam.DB.Txn.q(
                 txn,
                 "UPDATE rail_remedy_episodes SET openedAt=0 WHERE statute='filing-remedy-spawn' AND subject=?1",
                 [request.id]
               )

               Tightbeam.DB.Txn.q(
                 txn,
                 "UPDATE pending_recognition SET nextAt=?1 WHERE id LIKE 'filing-remedy:%'",
                 [System.system_time(:millisecond)]
               )

               Tightbeam.Recognition.nudge_in_txn(txn)
               :ok
             end)

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    ctx.db,
                    "SELECT status,producerKey FROM rail_remedy_episodes WHERE statute='filing-remedy-spawn' AND subject=?1",
                    [request.id]
                  ) do
               {:ok, [["live", key]]} when is_binary(key) ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[producer_key]]} =
             DB.query(
               ctx.db,
               "SELECT producerKey FROM rail_remedy_episodes WHERE statute='filing-remedy-spawn' AND subject=?1",
               [request.id]
             )

    assert {:ok, [["filing-worker", "Filing worker"]]} =
             DB.query(ctx.db, "SELECT handle,displayName FROM sessions WHERE sessionKey=?1", [
               producer_key
             ])

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM sessions WHERE handle='filing-worker'"
             )
  end

  test "filing remedy without assignment remains an attributable failed effect", ctx do
    assert {:ok, _} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    raiser = session(ctx.db, "filing-unbound-raiser", "carla")
    session(ctx.db, "filing-unbound-recipient", "carla")

    put_raw(ctx, """
    [[rule]]
    name = "filing-remedy-unbound"
    verb = "condition"
    edges = ["row-commit"]
    effect = "remedy"
    text = "wake for a filed request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "wake"
    target_session = "filing-unbound-recipient"
    [rule.remedy.params]
    prompt = "Review {decision_request_id}"
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{question: "Unbound review?"})
      )

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    ctx.db,
                    "SELECT detail FROM lifecycle_events WHERE kind='rail_remedy' AND subject='filing-remedy-unbound' ORDER BY rowid DESC LIMIT 1"
                  ) do
               {:ok, [[detail]]} ->
                 JSON.decode!(detail)["outcome"] == "unbound"

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM condition_facts WHERE kind='decision-request-filed' AND scope=?1",
               [request.id]
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE origin='remedy:filing-remedy-unbound'"
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM pending_recognition WHERE id LIKE 'filing-remedy:%'"
             )
  end

  test "a later ruling resumes the same held filing remedy wake", ctx do
    assert {:ok, _} =
             DB.query(ctx.db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    raiser = session(ctx.db, "filing-held-raiser", "carla")
    recipient = session(ctx.db, "filing-held-recipient", "carla")
    bound = operator_assignment(ctx, raiser.session_key, "carla")

    put_raw(ctx, """
    [[rule]]
    name = "filing-held-remedy"
    verb = "condition"
    edges = ["row-commit"]
    effect = "remedy"
    text = "wake for a filed request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "wake"
    target_session = "filing-held-recipient"
    [rule.remedy.params]
    prompt = "Review {decision_request_id}"

    [[rule]]
    name = "held-remedy-needs-ruling"
    verb = "wake"
    effect = "escalate"
    text = "a remedy wake requires a ruling"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "remedy" }]
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{
          question: "Wake after ruling?",
          assignment: bound.id
        })
      )

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    ctx.db,
                    "SELECT w.scope FROM pending_recognition_waits w WHERE w.kind='escalation-ruled'"
                  ) do
               {:ok, [[scope]]} when is_binary(scope) ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[held_id]]} =
             DB.query(
               ctx.db,
               "SELECT scope FROM pending_recognition_waits WHERE kind='escalation-ruled'"
             )

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT status FROM decision_requests WHERE id=?1", [held_id])

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE origin='remedy:filing-held-remedy'"
             )

    assert %{status: "ruled"} =
             Escalation.rule(
               ctx.db,
               %{
                 origin: "user:carla",
                 principal: {:user, "carla"},
                 params: %{request_id: held_id, decision: "allow"}
               },
               authorized: true
             )

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    ctx.db,
                    "SELECT status FROM rail_remedy_episodes WHERE statute='filing-held-remedy' AND subject=?1",
                    [request.id]
                  ) do
               {:ok, [["live"]]} ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE origin='remedy:filing-held-remedy' AND sessionKey=?1",
               [recipient.session_key]
             )

    assert {:ok, [["consumed"]]} =
             DB.query(ctx.db, "SELECT status FROM decision_requests WHERE id=?1", [held_id])

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM condition_facts WHERE kind='decision-request-filed' AND scope=?1",
               [request.id]
             )
  end

  test "a denied ruling leaves the filed remedy without a producer", ctx do
    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('fixture-owner',0,1)"
             )

    raiser = session(ctx.db, "filing-denied-raiser", "fixture-owner")
    session(ctx.db, "filing-denied-recipient", "fixture-owner")
    bound = operator_assignment(ctx, raiser.session_key, "fixture-owner")

    put_raw(ctx, """
    [[rule]]
    name = "filing-denied-remedy"
    verb = "condition"
    edges = ["row-commit"]
    effect = "remedy"
    text = "wake for a filed request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "wake"
    target_session = "filing-denied-recipient"
    [rule.remedy.params]
    prompt = "Review {decision_request_id}"

    [[rule]]
    name = "filing-denied-hold"
    verb = "wake"
    effect = "escalate"
    text = "the producer wake needs a ruling"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "remedy" }]
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    request =
      Escalation.operator_ask(
        ctx.db,
        operator_ask_call(ctx.db, raiser.session_key, %{
          question: "Deny the producer wake?",
          assignment: bound.id
        })
      )

    assert Enum.any?(1..100, fn _ ->
             case DB.query(ctx.db, "SELECT scope FROM pending_recognition_waits") do
               {:ok, [[_]]} ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[held_id]]} = DB.query(ctx.db, "SELECT scope FROM pending_recognition_waits")

    assert %{status: "ruled"} =
             Escalation.rule(
               ctx.db,
               %{
                 origin: "user:fixture-owner",
                 principal: {:user, "fixture-owner"},
                 params: %{request_id: held_id, decision: "deny"}
               },
               authorized: true
             )

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    ctx.db,
                    "SELECT COUNT(*) FROM lifecycle_events WHERE kind='rail_remedy' AND subject='filing-denied-remedy'"
                  ) do
               {:ok, [[count]]} when count >= 2 ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE origin='remedy:filing-denied-remedy'"
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM condition_facts WHERE kind='decision-request-filed' AND scope=?1",
               [request.id]
             )
  end

  test "a held filing remedy survives database restart until its ruling", ctx do
    db = :"filing_restart_#{System.unique_integer([:positive])}"

    %{base: base, payload: payload} =
      Tightbeam.GuardRuntimeFixture.prepare!(ctx.base_dir, "escalation_delivery_runtime.exs")

    path = Path.join(base, "state.db")
    {:ok, _} = DB.start_link(path: path, name: db, guard_inputs: [], payload_root: payload)
    :ok = Tightbeam.Schema.ensure_all(db)
    # Gateway boot activates recognition after the schema pass (main 95404352).
    :ok = Tightbeam.Recognition.activate(db)
    :ok = Wakes.activate_wait_recognition(db)
    :ok = Tightbeam.FilingRemedy.install_handlers(db, Gateway.handlers(%{db: db}))

    assert {:ok, _} =
             DB.query(db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    raiser = session(db, "filing-restart-raiser", "carla")
    recipient = session(db, "filing-restart-recipient", "carla")
    bound = operator_assignment(%{ctx | db: db}, raiser.session_key, "carla")

    put_raw(ctx, """
    [[rule]]
    name = "filing-restart-remedy"
    verb = "condition"
    edges = ["row-commit"]
    effect = "remedy"
    text = "wake after ruling"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "wake"
    target_session = "filing-restart-recipient"
    [rule.remedy.params]
    prompt = "Review {decision_request_id}"

    [[rule]]
    name = "filing-restart-hold"
    verb = "wake"
    effect = "escalate"
    text = "hold the producer wake"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "remedy" }]
    """)

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    request =
      Escalation.operator_ask(
        db,
        operator_ask_call(ctx.db, raiser.session_key, %{
          question: "Resume after restart?",
          assignment: bound.id
        })
      )

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    db,
                    "SELECT scope FROM pending_recognition_waits WHERE kind='escalation-ruled'"
                  ) do
               {:ok, [[_]]} ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[held_id]]} =
             DB.query(
               db,
               "SELECT scope FROM pending_recognition_waits WHERE kind='escalation-ruled'"
             )

    GenServer.stop(db)

    {:ok, _} = DB.start_link(path: path, name: db, guard_inputs: [], payload_root: payload)
    :ok = Tightbeam.Schema.ensure_all(db)
    # Gateway boot activates recognition after the schema pass (main 95404352).
    :ok = Tightbeam.Recognition.activate(db)
    :ok = Wakes.activate_wait_recognition(db)
    :ok = Tightbeam.FilingRemedy.install_handlers(db, Gateway.handlers(%{db: db}))

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM pending_recognition_waits WHERE kind='escalation-ruled' AND scope=?1",
               [held_id]
             )

    assert %{status: "ruled"} =
             Escalation.rule(
               db,
               %{
                 origin: "user:carla",
                 principal: {:user, "carla"},
                 params: %{request_id: held_id, decision: "allow"}
               },
               authorized: true
             )

    assert Enum.any?(1..100, fn _ ->
             case DB.query(
                    db,
                    "SELECT status FROM rail_remedy_episodes WHERE statute='filing-restart-remedy' AND subject=?1",
                    [request.id]
                  ) do
               {:ok, [["live"]]} ->
                 true

               _ ->
                 Process.sleep(20)
                 false
             end
           end)

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE origin='remedy:filing-restart-remedy' AND sessionKey=?1",
               [recipient.session_key]
             )

    assert {:ok, [["consumed"]]} =
             DB.query(db, "SELECT status FROM decision_requests WHERE id=?1", [held_id])

    GenServer.stop(db)
  end

  for enabled <- [false, true], delivery <- [:inline, :retry] do
    @subtree_rules_enabled enabled
    @notice_delivery delivery

    test "AC6a queue findings retain their wake contracts with subtree rules #{enabled} via #{delivery}",
         ctx do
      set_notice_test_flag(:subtree_rules, @subtree_rules_enabled)
      set_notice_test_flag(:follow_up_data_rows, @notice_delivery == :retry)
      holder = engineering_session(ctx.db, "queue-holder", "carla", archetype: "coder")
      sender = engineering_session(ctx.db, "queue-sender", "carla", archetype: "coder")
      opened = assignment(ctx, holder.session_key, {:user, "carla"})
      item = "wi_queue_notice_contract"
      attach_work_item(ctx, opened.id, item)
      load_ac6a_rules(ctx)

      enqueue = fn attrs ->
        Ledger.enqueue(
          ctx.db,
          Map.merge(
            %{
              session_key: holder.session_key,
              assignment_id: opened.id,
              prompt: "Queued work"
            },
            attrs
          )
        )
      end

      sender_origin = "session:#{sender.session_key}"

      sender_rows =
        for index <- 1..3 do
          assert {:ok, seq} = enqueue.(%{message_id: "sender-#{index}", origin: sender_origin})
          seq
        end

      # Coalesce the sender enqueues into a single crossing millisecond
      # before backlog makes them eligible for a flood notice.
      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 "UPDATE turns SET createdAt=(SELECT createdAt FROM turns WHERE seq=?1) WHERE origin=?2",
                 [hd(sender_rows), sender_origin]
               )

      for index <- 1..16 do
        assert {:ok, _} = enqueue.(%{message_id: "seed-#{index}", origin: "process:seed"})
      end

      backlog = "ac6a-queue-backlog"
      flood = "ac6a-sender-flood"
      assert notice_count(ctx.db, "remedy:#{backlog}") == 0
      assert notice_count(ctx.db, "remedy:#{flood}") == 0

      # The enqueue that makes the queue backlogged is protected traffic. The
      # backlog falls back to the holder and the flood identifies a prior sender.
      before = System.system_time(:millisecond)

      {result, pending} =
        commit_operational_notice(ctx.db, @notice_delivery, fn ->
          enqueue.(%{
            message_id: "protected-trigger",
            wake_id: "protected-source",
            request_ref: "decision:protected",
            origin: "process:protected"
          })
        end)

      assert {:ok, trigger} = result

      if pending do
        assert notice_count(ctx.db, "remedy:#{backlog}") == 0
        assert notice_count(ctx.db, "remedy:#{flood}") == 0
        finish_operational_follow_up(ctx.db, pending, "queued_turn", trigger, nil, "queued")
      end

      after_enqueue = System.system_time(:millisecond)

      assert {:ok, [[crossed_at, "queued", "decision:protected"]]} =
               DB.query(ctx.db, "SELECT createdAt,status,requestRef FROM turns WHERE seq=?1", [
                 trigger
               ])

      episode = "queue:#{holder.session_key}:#{crossed_at}"
      backlog_id = historical_review_wake_id(backlog, holder.session_key, "backlog:#{episode}")

      flood_id =
        historical_review_wake_id(
          flood,
          sender.session_key,
          "flood:#{episode}:#{hd(sender_rows)}"
        )

      backlog_wake = Wakes.get(ctx.db, backlog_id)
      flood_wake = Wakes.get(ctx.db, flood_id)

      assert_notice_wake_contract(
        backlog_wake,
        holder.session_key,
        opened.id,
        item,
        before,
        after_enqueue
      )

      assert_notice_wake_contract(
        flood_wake,
        sender.session_key,
        opened.id,
        item,
        before,
        after_enqueue
      )

      assert %{origin: "remedy:#{backlog}", creator_session_key: nil} ==
               Map.take(backlog_wake, [:origin, :creator_session_key])

      assert %{origin: "remedy:#{flood}", creator_session_key: sender.session_key} ==
               Map.take(flood_wake, [:origin, :creator_session_key])

      transition =
        operational_notice_transition(
          "queued_turn",
          trigger,
          holder.session_key,
          "process:protected",
          "process:protected",
          opened.id,
          item
        )

      replay_operational_notice(ctx.db, pending, transition)
      assert Wakes.get(ctx.db, backlog_id) == backlog_wake
      assert Wakes.get(ctx.db, flood_id) == flood_wake

      # The holder's notice waits behind the work that made it backlogged.
      for _ <- 1..20 do
        assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "drain-queue")
        finish_claim(ctx.db, claimed)
      end

      scheduler = start_rule_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      _ = Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 60_000)
      replay_operational_notice(ctx.db, pending, transition)
      assert :ok = Wakes.fire_due(scheduler)
      assert_single_rule_notice_delivery(ctx.db, backlog_wake)
      assert_single_rule_notice_delivery(ctx.db, flood_wake)
    end

    test "AC6a unassigned stretches retain their routing and decision with subtree rules #{enabled} via #{delivery}",
         ctx do
      set_notice_test_flag(:subtree_rules, @subtree_rules_enabled)
      set_notice_test_flag(:follow_up_data_rows, @notice_delivery == :retry)
      assert %{user_id: "carla"} = Devices.add_user(ctx.db, "carla", false)
      holder = engineering_session(ctx.db, "stretch-holder", "carla", archetype: "coder")
      unowned = engineering_session(ctx.db, "stretch-unowned", "carla", archetype: "coder")

      opener =
        engineering_session(ctx.db, Org.personal_session_key("carla"), "carla", kind: "main")

      item = "wi_stretch_notice_contract"
      create_work_item(ctx, item)

      opened =
        assignment(ctx, holder.session_key, {:session, opener.session_key}, work_item_id: item)

      assert %{outcome: "revoked"} =
               Assignments.__handle__(
                 ctx.db,
                 "revoke-assignment",
                 p3_call("revoke-assignment", {:user, "carla"}, %{
                   assignment_id: opened.id,
                   reason: "Start an unassigned stretch"
                 })
               )

      assert {:ok, [[closed_at]]} =
               DB.query(ctx.db, "SELECT closedAt FROM assignments WHERE id=?1", [opened.id])

      load_ac6a_rules(ctx)

      claim = fn session, assignment_id ->
        before = System.system_time(:millisecond)

        assert {:ok, seq} =
                 Ledger.enqueue(ctx.db, %{
                   session_key: session.session_key,
                   origin: "session:#{session.session_key}",
                   assignment_id: assignment_id,
                   message_id: "start-#{session.session_key}",
                   wake_id: "source-#{session.session_key}",
                   prompt: "Work started by the agent"
                 })

        {result, pending} =
          commit_operational_notice(ctx.db, @notice_delivery, fn ->
            Ledger.claim_next(ctx.db, session.session_key, "claim-stretch")
          end)

        assert {:ok, %{seq: ^seq}} = result
        {seq, before, pending}
      end

      rule = "ac6a-unassigned-agent-turn"
      {routed_seq, before, routed_pending} = claim.(holder, opened.id)

      if routed_pending do
        assert notice_count(ctx.db, "remedy:#{rule}") == 0

        finish_operational_follow_up(
          ctx.db,
          routed_pending,
          "running_turn",
          routed_seq,
          "queued",
          "running"
        )
      end

      after_claim = System.system_time(:millisecond)
      key = "unassigned:after-assignment:#{opened.id}:#{closed_at}"
      id = historical_review_wake_id(rule, opener.session_key, key)
      wake = Wakes.get(ctx.db, id)
      assert_notice_wake_contract(wake, opener.session_key, opened.id, item, before, after_claim)

      assert %{origin: "remedy:#{rule}", creator_session_key: nil} ==
               Map.take(wake, [:origin, :creator_session_key])

      routed_transition =
        operational_notice_transition(
          "running_turn",
          routed_seq,
          holder.session_key,
          "session:#{holder.session_key}",
          "process:tightbeam",
          opened.id,
          item
        )

      replay_operational_notice(ctx.db, routed_pending, routed_transition)

      assert Wakes.get(ctx.db, id) == wake
      assert notice_count(ctx.db, wake.origin) == 1

      {unowned_seq, before, pending} = claim.(unowned, nil)

      if pending do
        assert {:ok, []} =
                 DB.query(ctx.db, "SELECT id FROM decision_requests WHERE kind='operator'")

        finish_operational_follow_up(
          ctx.db,
          pending,
          "running_turn",
          unowned_seq,
          "queued",
          "running"
        )
      end

      after_claim = System.system_time(:millisecond)
      raiser = "session:#{unowned.session_key}"

      action_key =
        :crypto.hash(:sha256, [
          rule,
          <<0>>,
          unowned.session_key,
          <<0>>,
          "initial:#{unowned.session_key}"
        ])
        |> Base.encode16(case: :lower)

      query = """
      SELECT id,status,raiserId,raiserSessionKey,actionKey,raisedAt,deadlineAt
      FROM decision_requests WHERE kind='operator'
      """

      assert {:ok, [[request_id, "open", ^raiser, unowned_key, ^action_key, raised_at, deadline]]} =
               decision = DB.query(ctx.db, query)

      assert unowned_key == unowned.session_key
      assert raised_at in before..after_claim

      assert deadline - raised_at ==
               Application.get_env(:tightbeam, :escalation_decision_deadline_ms, 86_400_000)

      deadline_query =
        "SELECT wakeId, sessionKey, dueAt, targetGate FROM wakes WHERE prompt LIKE ?1"

      deadline_args = ["%#{request_id}%"]

      assert {:ok, [[deadline_id, target, ^deadline, 0]]} =
               DB.query(ctx.db, deadline_query, deadline_args)

      assert target == opener.session_key
      deadline_wake = Wakes.get(ctx.db, deadline_id)

      replay_operational_notice(
        ctx.db,
        pending,
        operational_notice_transition(
          "running_turn",
          unowned_seq,
          unowned.session_key,
          raiser,
          "process:tightbeam",
          nil,
          nil
        )
      )

      assert DB.query(ctx.db, query) == decision
      assert Wakes.get(ctx.db, deadline_id) == deadline_wake

      assert {:ok, [[^deadline_id, ^target, ^deadline, 0]]} =
               DB.query(ctx.db, deadline_query, deadline_args)

      assert notice_count(ctx.db, wake.origin) == 1

      scheduler = start_rule_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      _ = Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 60_000)
      replay_operational_notice(ctx.db, routed_pending, routed_transition)
      assert :ok = Wakes.fire_due(scheduler)
      assert_single_rule_notice_delivery(ctx.db, wake)
    end
  end

  defp set_notice_test_flag(flag, enabled) do
    previous = Application.fetch_env(:tightbeam, flag)
    Application.put_env(:tightbeam, flag, enabled)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, flag, value)
        :error -> Application.delete_env(:tightbeam, flag)
      end
    end)
  end

  defp commit_operational_notice(_db, :inline, commit), do: {commit.(), nil}

  defp commit_operational_notice(db, :retry, commit) do
    result = interrupt_notice_follow_up(db, commit)

    assert {:ok, [[id, 2, payload]]} =
             DB.query(db, "SELECT id,version,payload FROM pending_recognition")

    {result, {id, payload}}
  end

  defp finish_operational_follow_up(db, {_id, payload}, domain, seq, old, new) do
    assert %{
             "kind" => "row-commit-effects",
             "kindVersion" => 1,
             "facts" => %{
               "transitions" => transitions
             }
           } = JSON.decode!(payload)

    assert Enum.any?(transitions, fn transition ->
             match?(
               %{
                 "domain" => ^domain,
                 "row_id" => ^seq,
                 "field" => %{"name" => "status", "old" => ^old, "new" => ^new}
               },
               transition
             )
           end)

    retry_review_follow_up(db)
  end

  defp replay_operational_notice(db, nil, transition) do
    assert {:ok, :ok} = DB.transaction(db, &Wakes.row_commit_in_txn(&1, [transition]))
  end

  defp replay_operational_notice(db, {id, payload}, _transition) do
    # A second recovery gets the same bytes and must preserve the first result.
    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,2,?2,0)",
               [id, {:blob, payload}]
             )

    retry_review_follow_up(db)
  end

  defp assert_notice_wake_contract(wake, target, assignment, item, before, after_trigger) do
    assert %{
             state: "pending",
             session_key: ^target,
             assignment_id: ^assignment,
             work_item_id: ^item,
             due_at: due_at,
             summon: true
           } = wake

    assert due_at in before..after_trigger
  end

  defp operational_notice_transition(domain, seq, session, caller, principal, assignment, item) do
    %{
      verb: "wake",
      domain: domain,
      row_id: seq,
      owner_user_id: "carla",
      principal: principal,
      field:
        if(domain == "queued_turn",
          do: %{name: "status", old: nil, new: "queued"},
          else: %{name: "status", old: "queued", new: "running"}
        ),
      bindings: %{
        sessionKey: session,
        callerOrigin: caller,
        assignmentId: assignment,
        workItemId: item
      }
    }
  end

  for enabled <- [false, true] do
    @operational_reaction_subtree_rules enabled

    test "AC6a operational findings use the elected producer with subtree rules #{enabled}",
         ctx do
      set_notice_test_flag(:subtree_rules, @operational_reaction_subtree_rules)
      assert %{user_id: "carla"} = Devices.add_user(ctx.db, "carla", false)
      {holder, opened} = ac6a_backlog_fixture(ctx, "reaction-producer")
      sender = engineering_session(ctx.db, "reaction-sender", "carla", archetype: "coder")
      routed = engineering_session(ctx.db, "reaction-routed", "carla", archetype: "coder")
      unowned = engineering_session(ctx.db, "reaction-unowned", "carla", archetype: "coder")
      opener_key = Org.personal_session_key("carla")
      closed = assignment(ctx, routed.session_key, {:session, opener_key})

      assert %{outcome: "revoked"} =
               Assignments.__handle__(
                 ctx.db,
                 "revoke-assignment",
                 p3_call("revoke-assignment", {:user, "carla"}, %{
                   assignment_id: closed.id,
                   reason: "Start an unassigned stretch"
                 })
               )

      db_pid = Process.whereis(ctx.db)

      compatibility_producer =
        {Tightbeam.RowReactions.Notice, :schedule_compatibility_rule_in_txn, 6}

      assert 1 == :erlang.trace_pattern(compatibility_producer, true, [:local])
      assert 1 == :erlang.trace(db_pid, true, [:call, {:tracer, self()}])

      try do
        for index <- 1..3 do
          assert {:ok, _} =
                   Ledger.enqueue(ctx.db, %{
                     session_key: holder.session_key,
                     origin: "session:#{sender.session_key}",
                     message_id: "reaction-sender-#{index}",
                     assignment_id: opened.id,
                     prompt: "Queued work"
                   })
        end

        for index <- 1..17, do: ac6a_enqueue(ctx, holder, opened, "reaction-seed-#{index}")

        for {session, assignment_id} <- [{routed, closed.id}, {unowned, nil}] do
          assert {:ok, seq} =
                   Ledger.enqueue(ctx.db, %{
                     session_key: session.session_key,
                     origin: "session:#{session.session_key}",
                     message_id: "reaction-start-#{session.session_key}",
                     assignment_id: assignment_id,
                     prompt: "Start a turn without an assignment"
                   })

          assert {:ok, %{seq: ^seq}} = Ledger.claim_next(ctx.db, session.session_key, "reaction")
        end

        ref = :erlang.trace_delivered(db_pid)
        assert_receive {:trace_delivered, ^db_pid, ^ref}

        refute_received {:trace, ^db_pid, :call,
                         {Tightbeam.RowReactions.Notice, :schedule_compatibility_rule_in_txn, _}}
      after
        :erlang.trace(db_pid, false, [:call])
        :erlang.trace_pattern(compatibility_producer, false, [:local])
      end

      assert {:ok, [[^opener_key, 1], [sender_key, 1], [^opener_key, 1]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT w.sessionKey, COUNT(*)
                 FROM row_reaction_actions a
                 JOIN row_reaction_events e ON e.org=a.org AND e.eventId=a.eventId
                 JOIN wakes w ON w.wakeId=json_extract(a.result,'$.scheduled_wake_id')
                 WHERE json_extract(e.event,'$.kind') = 'operational_rule_notice' AND a.status='accepted'
                   AND a.family='row-commit:' || substr(w.origin, 8)
                 GROUP BY a.family,w.sessionKey ORDER BY a.family
                 """
               )

      assert sender_key == sender.session_key

      assert {:ok, [[unowned_key, decision_id, deadline, recorded_deadline]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT d.raiserSessionKey, d.id, d.deadlineAt,
                        json_extract(a.result,'$.deadline_at')
                 FROM row_reaction_actions a
                 JOIN decision_requests d ON d.id=json_extract(a.result,'$.decision_request_id')
                 WHERE a.family='row-commit:ac6a-unassigned-agent-turn'
                   AND a.status='accepted' AND json_extract(a.plan,'$.kind')='request_operator_decision'
                 """
               )

      assert unowned_key == unowned.session_key
      assert is_binary(decision_id)
      assert is_integer(deadline)
      assert recorded_deadline == deadline
    end
  end

  test "AC6a backlog crosses at 20, preserves protected traffic, and replays without a notice loop",
       ctx do
    holder = engineering_session(ctx.db, "ac6a-backlog-self-holder", "carla", archetype: "coder")
    caller = engineering_session(ctx.db, "ac6a-backlog-caller", "carla", archetype: "coder")
    opened = assignment(ctx, holder.session_key, {:user, "carla"})
    work_item_id = "wi_ac6a_backlog_replay"
    attach_work_item(ctx, opened.id, work_item_id)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE assignments SET openedByUser=NULL,openedBySession=?2 WHERE id=?1",
               [opened.id, holder.session_key]
             )

    rules = load_ac6a_rules(ctx)
    assert Enum.count(rules, &String.starts_with?(&1.name, "ac6a-")) == 5

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-protected-request",
               origin: "process:protected-traffic",
               request_ref: "decision:ac6a-protected",
               assignment_id: opened.id,
               prompt: "protected decision traffic"
             })

    for index <- 1..18 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: holder.session_key,
                 message_id: "ac6a-backlog-before-#{index}",
                 origin: "session:#{caller.session_key}",
                 assignment_id: opened.id,
                 prompt: "queue below threshold"
               })
    end

    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 0

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-backlog-threshold",
               wake_id: "ac6a-backlog-threshold-wake",
               origin: "session:#{caller.session_key}",
               assignment_id: opened.id,
               prompt: "cross the 20 queued-turn threshold"
             })

    assert {:ok, [[trigger_seq]]} =
             DB.query(ctx.db, "SELECT seq FROM turns WHERE wakeId='ac6a-backlog-threshold-wake'")

    assert {:ok, [[backlog_target, backlog_origin, backlog_assignment, backlog_work_item]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,origin,assignmentId,work_item_id FROM wakes WHERE origin='remedy:ac6a-queue-backlog'"
             )

    assert [backlog_target, backlog_origin, backlog_assignment, backlog_work_item] ==
             [holder.session_key, "remedy:ac6a-queue-backlog", opened.id, work_item_id]

    replay = %{
      verb: "wake",
      domain: "queued_turn",
      row_id: trigger_seq,
      owner_user_id: "carla",
      principal: "session:#{caller.session_key}",
      bindings: %{
        sessionKey: holder.session_key,
        callerOrigin: "session:#{caller.session_key}",
        assignmentId: opened.id,
        workItemId: work_item_id
      }
    }

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.row_commit_in_txn(txn, replay)
               :ok
             end)

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-backlog-still-over-threshold",
               origin: "session:#{caller.session_key}",
               assignment_id: opened.id,
               prompt: "remain above the threshold"
             })

    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1

    assert {:ok, [["queued", "decision:ac6a-protected"]]} =
             DB.query(
               ctx.db,
               "SELECT status,requestRef FROM turns WHERE messageId='ac6a-protected-request'"
             )

    assert {:ok,
            [
              [
                notice_wake_id,
                delivered_target,
                delivered_origin,
                delivered_assignment,
                delivered_work_item
              ]
            ]} =
             DB.query(
               ctx.db,
               "SELECT wakeId,sessionKey,origin,assignmentId,work_item_id FROM wakes WHERE origin='remedy:ac6a-queue-backlog'"
             )

    assert [delivered_target, delivered_origin, delivered_assignment, delivered_work_item] ==
             [holder.session_key, "remedy:ac6a-queue-backlog", opened.id, work_item_id]

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-delivered-notice",
               wake_id: notice_wake_id,
               origin: "remedy:ac6a-queue-backlog",
               assignment_id: opened.id,
               prompt: "the persisted backlog notice was delivered"
             })

    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1
  end

  test "AC6a depth backlog survives claims and rearms after an observed recovery", ctx do
    {holder, opened} = ac6a_backlog_fixture(ctx, "depth-episode")

    for index <- 1..21, do: ac6a_enqueue(ctx, holder, opened, "initial-#{index}")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1

    assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "depth-first")
    assert queued_depth(ctx.db, holder.session_key) == 20
    # Re-loading rules must not discard the episode: it is derived from durable rows.
    load_ac6a_rules(ctx)
    ac6a_enqueue(ctx, holder, opened, "after-first-claim")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1
    finish_claim(ctx.db, claimed)

    for index <- 1..3 do
      assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "drain-#{index}")
      finish_claim(ctx.db, claimed)
    end

    assert queued_depth(ctx.db, holder.session_key) == 18
    # A positive-duration gap distinguishes recovery from same-millisecond churn.
    Process.sleep(2)
    ac6a_enqueue(ctx, holder, opened, "below-again")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1
    ac6a_enqueue(ctx, holder, opened, "recross")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 2
    ac6a_enqueue(ctx, holder, opened, "after-recross")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 2
  end

  test "AC6a age backlog survives oldest turnover and a handoff to depth backlog", ctx do
    {holder, opened} = ac6a_backlog_fixture(ctx, "age-episode")
    first = ac6a_enqueue(ctx, holder, opened, "oldest")
    second = ac6a_enqueue(ctx, holder, opened, "next-oldest")
    now = System.system_time(:millisecond)

    for {seq, age} <- [{first, 3_601_000}, {second, 3_600_500}] do
      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE turns SET createdAt=?1 WHERE seq=?2", [now - age, seq])
    end

    ac6a_enqueue(ctx, holder, opened, "age-trigger")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1

    assert {:ok, %{seq: ^first} = claimed} =
             Ledger.claim_next(ctx.db, holder.session_key, "age-first")

    ac6a_enqueue(ctx, holder, opened, "after-aged-claim")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1
    finish_claim(ctx.db, claimed)

    for index <- 1..19, do: ac6a_enqueue(ctx, holder, opened, "depth-handoff-#{index}")

    assert {:ok, %{seq: ^second} = claimed} =
             Ledger.claim_next(ctx.db, holder.session_key, "age-second")

    ac6a_enqueue(ctx, holder, opened, "after-last-aged-claim")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1
    finish_claim(ctx.db, claimed)

    for index <- 1..4 do
      assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "age-drain-#{index}")
      finish_claim(ctx.db, claimed)
    end

    assert queued_depth(ctx.db, holder.session_key) == 18
    Process.sleep(2)
    ac6a_enqueue(ctx, holder, opened, "age-recovery-below")
    ac6a_enqueue(ctx, holder, opened, "age-recovery-recross")
    ac6a_enqueue(ctx, holder, opened, "age-recovery-repeat")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 2
  end

  test "AC6a coalesces indistinguishable same-millisecond recovery and re-cross", ctx do
    {holder, opened} = ac6a_backlog_fixture(ctx, "tied-episode")
    for index <- 1..20, do: ac6a_enqueue(ctx, holder, opened, "tied-initial-#{index}")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1
    Process.sleep(2)
    assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "tied-claim")
    assert queued_depth(ctx.db, holder.session_key) == 19

    assert {:ok, [[claimed_at]]} =
             DB.query(ctx.db, "SELECT startedAt FROM turns WHERE seq=?1", [claimed.seq])

    # Use the real enqueue/drain path, fixing only the clock resolution so the
    # ambiguous claim/enqueue boundary is deterministic on every test host.
    assert {:ok, :ok} =
             DB.transaction_then(
               ctx.db,
               fn txn ->
                 assert {:ok, seq} =
                          Ledger.enqueue_in_txn(txn, %{
                            session_key: holder.session_key,
                            message_id: "tied-recross",
                            origin: "process:seed",
                            assignment_id: opened.id,
                            prompt: "same millisecond as claim"
                          })

                 assert {:ok, _} =
                          DB.query(txn, "UPDATE turns SET createdAt=?1 WHERE seq=?2", [
                            claimed_at,
                            seq
                          ])

                 :ok
               end,
               fn txn, :ok -> Wakes.row_commit_in_txn(txn, []) end
             )

    assert queued_depth(ctx.db, holder.session_key) == 20
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1
    finish_claim(ctx.db, claimed)
    Process.sleep(2)
    assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "untied-claim")
    finish_claim(ctx.db, claimed)
    Process.sleep(2)
    ac6a_enqueue(ctx, holder, opened, "untied-recross")
    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 2
  end

  test "AC6a sender flood stays deduped across claims and resets after either recovery", ctx do
    {holder, opened} = ac6a_backlog_fixture(ctx, "flood-claim-regression")
    sender = engineering_session(ctx.db, "ac6a-flood-claim-sender", "carla", archetype: "coder")
    flood_origin = "remedy:ac6a-sender-flood"

    send_turn = fn id ->
      assert {:ok, seq} =
               Ledger.enqueue(ctx.db, %{
                 session_key: holder.session_key,
                 message_id: id,
                 origin: "session:#{sender.session_key}",
                 assignment_id: opened.id,
                 prompt: "sender flood episode regression"
               })

      seq
    end

    sender_seqs = for index <- 1..5, do: send_turn.("flood-sender-#{index}")
    for index <- 1..20, do: ac6a_enqueue(ctx, holder, opened, "flood-seed-#{index}")
    assert notice_count(ctx.db, flood_origin) == 1

    for index <- 0..1 do
      assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "flood-claim")
      assert claimed.seq == Enum.at(sender_seqs, index)
      ac6a_enqueue(ctx, holder, opened, "flood-other-sender-#{index}")
      assert notice_count(ctx.db, flood_origin) == 1
      finish_claim(ctx.db, claimed)
    end

    # The sender stops flooding while the target remains backlogged, then
    # unambiguously crosses three again. That is a new finding, exactly once.
    assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "flood-claim")
    assert claimed.seq == Enum.at(sender_seqs, 2)
    finish_claim(ctx.db, claimed)
    Process.sleep(2)
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    send_turn.("flood-sender-recross")
    assert notice_count(ctx.db, flood_origin) == 2
    send_turn.("flood-sender-still-over")
    assert notice_count(ctx.db, flood_origin) == 2

    # Keep at least three sender turns at the tail while the target recovers
    # below twenty, then crosses depth again without a sender-count recovery.
    for index <- 1..3, do: send_turn.("flood-tail-#{index}")

    for _ <- 1..(queued_depth(ctx.db, holder.session_key) - 19) do
      assert {:ok, claimed} = Ledger.claim_next(ctx.db, holder.session_key, "flood-claim")
      finish_claim(ctx.db, claimed)
    end

    assert queued_depth(ctx.db, holder.session_key) == 19
    assert notice_count(ctx.db, flood_origin) == 2
    Process.sleep(2)
    ac6a_enqueue(ctx, holder, opened, "flood-backlog-recross")
    assert notice_count(ctx.db, flood_origin) == 3
    ac6a_enqueue(ctx, holder, opened, "flood-backlog-still-over")
    assert notice_count(ctx.db, flood_origin) == 3

    assert {:ok, [[3]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE origin=?1 AND sessionKey=?2", [
               flood_origin,
               sender.session_key
             ])
  end

  test "AC6a age and sender-flood thresholds fire on crossing, then dedupe", ctx do
    holder = engineering_session(ctx.db, "ac6a-age-holder", "carla", archetype: "coder")
    sender = engineering_session(ctx.db, "ac6a-flood-sender", "carla", archetype: "coder")
    opener = engineering_session(ctx.db, Org.personal_session_key("carla"), "carla", kind: "main")
    opened = assignment(ctx, holder.session_key, {:user, "carla"})
    work_item_id = "wi_ac6a_age_threshold"
    attach_work_item(ctx, opened.id, work_item_id)
    _rules = load_ac6a_rules(ctx)

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-age-oldest",
               origin: "process:seed",
               assignment_id: opened.id,
               prompt: "old queued turn"
             })

    # The 30-minute margin exceeds the unchanged test timeout; a slow runner
    # cannot age this below-threshold fixture across the 60-minute boundary.
    now = System.system_time(:millisecond)

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE turns SET createdAt=?1 WHERE messageId='ac6a-age-oldest'", [
               now - 30 * 60 * 1_000
             ])

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-age-below",
               origin: "process:seed",
               assignment_id: opened.id,
               prompt: "still below 60 minutes"
             })

    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 0

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE turns SET createdAt=?1 WHERE messageId='ac6a-age-oldest'", [
               System.system_time(:millisecond) - 3_600_001
             ])

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-age-crossing",
               origin: "process:seed",
               assignment_id: opened.id,
               prompt: "cross 60 minutes"
             })

    assert {:ok, [[age_notice_target]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey FROM wakes WHERE origin='remedy:ac6a-queue-backlog'"
             )

    assert age_notice_target == opener.session_key

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "ac6a-age-still-over",
               origin: "process:seed",
               assignment_id: opened.id,
               prompt: "remain age-backlogged"
             })

    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1

    for index <- 1..16 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: holder.session_key,
                 message_id: "ac6a-age-depth-crossing-#{index}",
                 origin: "process:seed",
                 assignment_id: opened.id,
                 prompt: "the same oldest queued turn remains the backlog episode"
               })
    end

    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 1

    flood_holder = engineering_session(ctx.db, "ac6a-flood-holder", "carla", archetype: "coder")
    sender_role = "ac6a-flood-sender-role"
    assert %{name: ^sender_role} = Roles.create!(ctx.db, sender_role, "carla", sender.session_key)
    flood_assignment = assignment(ctx, flood_holder.session_key, {:user, "carla"})
    flood_work_item = "wi_ac6a_flood_threshold"
    attach_work_item(ctx, flood_assignment.id, flood_work_item)

    for index <- 1..3 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: flood_holder.session_key,
                 message_id: "ac6a-flood-before-backlog-#{index}",
                 origin: "agent:#{sender_role}",
                 assignment_id: flood_assignment.id,
                 prompt: "sender threshold before the recipient is backlogged"
               })
    end

    assert notice_count(ctx.db, "remedy:ac6a-sender-flood") == 0

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: flood_holder.session_key,
                 message_id: "ac6a-flood-backlog-seed-#{index}",
                 origin: "process:seed",
                 assignment_id: flood_assignment.id,
                 prompt: "establish the recipient backlog"
               })
    end

    assert notice_count(ctx.db, "remedy:ac6a-queue-backlog") == 2

    assert {:ok, [[backlog_crossing_flood_target]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey FROM wakes WHERE origin='remedy:ac6a-sender-flood' " <>
                 "AND assignmentId=?1",
               [flood_assignment.id]
             )

    assert backlog_crossing_flood_target == sender.session_key

    assert {:ok, [[flood_creator]]} =
             DB.query(
               ctx.db,
               "SELECT creatorSessionKey FROM wakes WHERE origin='remedy:ac6a-sender-flood' " <>
                 "AND assignmentId=?1 ORDER BY createdAt LIMIT 1",
               [flood_assignment.id]
             )

    assert flood_creator == sender.session_key

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: flood_holder.session_key,
               message_id: "ac6a-flood-after-backlog",
               origin: "agent:#{sender_role}",
               assignment_id: flood_assignment.id,
               prompt: "fourth sender message after backlog threshold"
             })

    assert {:ok, [[flood_notice_target]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey FROM wakes WHERE origin='remedy:ac6a-sender-flood'"
             )

    assert flood_notice_target == sender.session_key

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: flood_holder.session_key,
               message_id: "ac6a-flood-after-duplicate",
               origin: "agent:#{sender_role}",
               assignment_id: flood_assignment.id,
               prompt: "fifth sender message"
             })

    assert notice_count(ctx.db, "remedy:ac6a-sender-flood") == 1

    threshold_holder =
      engineering_session(ctx.db, "ac6a-flood-threshold-holder", "carla", archetype: "coder")

    threshold_assignment = assignment(ctx, threshold_holder.session_key, {:user, "carla"})
    attach_work_item(ctx, threshold_assignment.id, "wi_ac6a_flood_exact_threshold")

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: threshold_holder.session_key,
                 message_id: "ac6a-exact-flood-backlog-#{index}",
                 origin: "process:seed",
                 assignment_id: threshold_assignment.id,
                 prompt: "already-backlogged before sender threshold"
               })
    end

    for index <- 1..2 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: threshold_holder.session_key,
                 message_id: "ac6a-exact-flood-before-#{index}",
                 origin: "agent:#{sender_role}",
                 assignment_id: threshold_assignment.id,
                 prompt: "two of three sender turns"
               })
    end

    assert notice_count(ctx.db, "remedy:ac6a-sender-flood") == 1

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: threshold_holder.session_key,
               message_id: "ac6a-exact-flood-threshold",
               origin: "agent:#{sender_role}",
               assignment_id: threshold_assignment.id,
               prompt: "third sender turn while already backlogged"
             })

    assert {:ok, [[exact_threshold_target]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey FROM wakes WHERE origin='remedy:ac6a-sender-flood' " <>
                 "ORDER BY createdAt DESC LIMIT 1"
             )

    assert exact_threshold_target == sender.session_key
    assert notice_count(ctx.db, "remedy:ac6a-sender-flood") == 2

    user_holder =
      engineering_session(ctx.db, "ac6a-flood-user-holder", "carla", archetype: "coder")

    user_assignment = assignment(ctx, user_holder.session_key, {:user, "carla"})
    attach_work_item(ctx, user_assignment.id, "wi_ac6a_user_flood")

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: user_holder.session_key,
                 message_id: "ac6a-user-flood-backlog-#{index}",
                 origin: "process:seed",
                 assignment_id: user_assignment.id,
                 prompt: "backlog for user sender attribution"
               })
    end

    for index <- 1..3 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: user_holder.session_key,
                 message_id: "ac6a-user-flood-sender-#{index}",
                 origin: "user:carla",
                 assignment_id: user_assignment.id,
                 prompt: "human sender contributes to a backlogged agent queue"
               })
    end

    assert {:ok, [[user_notice_target]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey FROM wakes WHERE origin='remedy:ac6a-sender-flood' AND assignmentId=?1",
               [user_assignment.id]
             )

    assert user_notice_target == opener.session_key
    assert notice_count(ctx.db, "remedy:ac6a-sender-flood") == 3
  end

  test "AC6a legacy review verdict count spans fresh reviewers and all verdict kinds", ctx do
    review_opener = session(ctx.db, "ac6a-rejection-review-opener", "carla")

    producer_rounds =
      for index <- 1..4 do
        opener = session(ctx.db, "ac6a-rejection-producer-opener-#{index}", "carla")
        holder = session(ctx.db, "ac6a-rejection-producer-#{index}", "carla", archetype: "coder")
        {opener, holder}
      end

    reviewers =
      for index <- 1..4 do
        session(ctx.db, "ac6a-rejection-reviewer-#{index}", "carla", archetype: "reviewer-code")
      end

    work_item_id = "wi_ac6a_third_review_rejection"
    create_work_item(ctx, work_item_id)
    set_work_item_owner(ctx, work_item_id, review_opener.session_key)
    _rules = load_ac6a_rules(ctx)

    put_raw(
      ctx,
      """
      [[rule]]
      name = "compat-work-item-review-verdict-count"
      verb = "attest"
      edges = ["row-commit"]
      effect = "notice"
      text = "observe the preserved work-item review count"
      deny_when = [{ fact = "work_item.review_verdict_count", op = "eq", value = 3 }]

      [rule.notice]
      target_session = "{assignment_opener_session}"
      prompt = "preserved work-item review count observed"
      idempotency_key = "compat-review-count:{work_item_id}:3"

      [[rule]]
      name = "changes-requested-review-count"
      verb = "attest"
      edges = ["row-commit"]
      effect = "notice"
      text = "observe changes-requested review count"
      deny_when = [{ fact = "work_item.changes_requested_count", op = "eq", value = 2 }]

      [rule.notice]
      target_session = "{assignment_opener_session}"
      prompt = "changes-requested review count observed"
      idempotency_key = "changes-requested-count:{work_item_id}:2"
      """,
      "compat-review-count.toml"
    )

    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))

    compat_producer_opener = session(ctx.db, "ac6a-compat-producer-opener", "carla")

    compat_producer_holder =
      session(ctx.db, "ac6a-compat-producer-holder", "carla", archetype: "coder")

    compat_reviewer = session(ctx.db, "ac6a-compat-reviewer", "carla", archetype: "reviewer-code")

    # Distinct producer openers remain authorized participants under the public
    # direct-owner model, without changing which opener receives the notice.
    for producer_opener <- [compat_producer_opener | Enum.map(producer_rounds, &elem(&1, 0))] do
      assert %{id: _} =
               assignment(ctx, producer_opener.session_key, {:user, "carla"},
                 work_item_id: work_item_id,
                 effect_kind: "coordination"
               )
    end

    compat_producer =
      assignment(
        ctx,
        compat_producer_holder.session_key,
        {:session, compat_producer_opener.session_key},
        work_item_id: work_item_id
      )

    compat_review =
      assignment(ctx, compat_reviewer.session_key, {:session, review_opener.session_key},
        reviews: compat_producer.id
      )

    verdict(
      ctx,
      compat_reviewer.session_key,
      compat_review.id,
      "reviewed-clean",
      "compat baseline"
    )

    assert notice_count(ctx.db, "remedy:compat-work-item-review-verdict-count") == 0
    assert notice_count(ctx.db, "remedy:changes-requested-review-count") == 0

    for {reviewer, index} <- Enum.with_index(Enum.take(reviewers, 3), 1) do
      {producer_opener, producer_holder} = Enum.at(producer_rounds, index - 1)

      producer_assignment =
        assignment(ctx, producer_holder.session_key, {:session, producer_opener.session_key},
          work_item_id: work_item_id
        )

      review_assignment =
        assignment(ctx, reviewer.session_key, {:session, review_opener.session_key},
          reviews: producer_assignment.id
        )

      verdict(
        ctx,
        reviewer.session_key,
        review_assignment.id,
        "changes-requested",
        "fresh reviewer #{index}"
      )

      assert notice_count(ctx.db, "remedy:compat-work-item-review-verdict-count") ==
               if(index >= 2, do: 1, else: 0)

      assert notice_count(ctx.db, "remedy:changes-requested-review-count") ==
               if(index >= 2, do: 1, else: 0)

      {producer_assignment, review_assignment}
    end

    assert {:ok, [[compat_target, compat_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,prompt FROM wakes " <>
                 "WHERE origin='remedy:compat-work-item-review-verdict-count'"
             )

    assert [compat_target, compat_prompt] ==
             [review_opener.session_key, "preserved work-item review count observed"]

    {fourth_opener, fourth_holder} = Enum.at(producer_rounds, 3)

    fourth_producer_assignment =
      assignment(ctx, fourth_holder.session_key, {:session, fourth_opener.session_key},
        work_item_id: work_item_id
      )

    fourth_review =
      assignment(ctx, Enum.at(reviewers, 3).session_key, {:session, review_opener.session_key},
        reviews: fourth_producer_assignment.id
      )

    verdict(
      ctx,
      Enum.at(reviewers, 3).session_key,
      fourth_review.id,
      "changes-requested",
      "fourth"
    )

    assert notice_count(ctx.db, "remedy:compat-work-item-review-verdict-count") == 1
    assert notice_count(ctx.db, "remedy:changes-requested-review-count") == 1
  end

  test "AC6a third review rejection spans fresh reviewers and fires once at equality", ctx do
    review_opener = engineering_session(ctx.db, "ac6a-rejection-review-opener", "carla")

    producer_rounds =
      for index <- 1..4 do
        opener = engineering_session(ctx.db, "ac6a-rejection-producer-opener-#{index}", "carla")

        holder =
          engineering_session(ctx.db, "ac6a-rejection-producer-#{index}", "carla",
            archetype: "coder"
          )

        {opener, holder}
      end

    reviewers =
      for index <- 1..4 do
        engineering_session(ctx.db, "ac6a-rejection-reviewer-#{index}", "carla",
          archetype: "reviewer-code"
        )
      end

    work_item_id = "wi_ac6a_third_review_rejection"
    create_work_item(ctx, work_item_id)
    set_work_item_owner(ctx, work_item_id, review_opener.session_key)

    for {producer_opener, _producer_holder} <- producer_rounds do
      assignment(ctx, producer_opener.session_key, {:session, review_opener.session_key},
        work_item_id: work_item_id
      )
    end

    _rules = load_ac6a_rules(ctx)

    review_rounds =
      for {reviewer, index} <- Enum.with_index(Enum.take(reviewers, 3), 1) do
        {producer_opener, producer_holder} = Enum.at(producer_rounds, index - 1)

        producer_assignment =
          assignment(ctx, producer_holder.session_key, {:session, producer_opener.session_key},
            work_item_id: work_item_id
          )

        review_assignment =
          assignment(ctx, reviewer.session_key, {:session, review_opener.session_key},
            reviews: producer_assignment.id
          )

        verdict(
          ctx,
          reviewer.session_key,
          review_assignment.id,
          "changes-requested",
          "fresh reviewer #{index}"
        )

        assert notice_count(ctx.db, "remedy:ac6a-third-review-rejection") ==
                 if(index == 3, do: 1, else: 0)

        {producer_assignment, review_assignment}
      end

    {_third_producer_assignment, third_review} = Enum.at(review_rounds, 2)
    {third_opener, _third_holder} = Enum.at(producer_rounds, 2)

    assert {:ok, [[third_attest_id]]} =
             DB.query(
               ctx.db,
               "SELECT id FROM attests WHERE assignmentId=?1 AND verdictKind='changes-requested'",
               [third_review.id]
             )

    replayed_rejection = %{
      verb: "attest",
      domain: "attest",
      row_id: third_attest_id,
      owner_user_id: "carla",
      principal: "session:#{Enum.at(reviewers, 2).session_key}",
      bindings: %{assignmentId: third_review.id, workItemId: nil},
      fields: %{
        kind: %{old: nil, new: "verdict"},
        verdictKind: %{old: nil, new: "changes-requested"}
      }
    }

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.row_commit_in_txn(txn, replayed_rejection)
               :ok
             end)

    prompt =
      "This item has 3 review rejections. If the producer's own judgment is the cause, " <>
        "move the seat up a model row (e.g. Luna max to Astra high, tune when idle); " <>
        "if the cause is scope, routing or test hosts, fix that instead."

    assert {:ok, [[target, notice_assignment, notice_work_item, notice_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,assignmentId,work_item_id,prompt FROM wakes " <>
                 "WHERE origin='remedy:ac6a-third-review-rejection'"
             )

    assert [target, notice_assignment, notice_work_item, notice_prompt] ==
             [third_opener.session_key, third_review.id, work_item_id, prompt]

    {fourth_opener, fourth_holder} = Enum.at(producer_rounds, 3)

    fourth_producer_assignment =
      assignment(ctx, fourth_holder.session_key, {:session, fourth_opener.session_key},
        work_item_id: work_item_id
      )

    fourth_review =
      assignment(ctx, Enum.at(reviewers, 3).session_key, {:session, review_opener.session_key},
        reviews: fourth_producer_assignment.id
      )

    verdict(
      ctx,
      Enum.at(reviewers, 3).session_key,
      fourth_review.id,
      "changes-requested",
      "fourth"
    )

    assert notice_count(ctx.db, "remedy:ac6a-third-review-rejection") == 1
  end

  test "AC6a fourth review and fix rounds route through real assignment and attest commits",
       ctx do
    assert %{user_id: "carla"} = Devices.add_user(ctx.db, "carla", false)
    opener = engineering_session(ctx.db, Org.personal_session_key("carla"), "carla", kind: "main")
    fix_holder = engineering_session(ctx.db, "ac6a-round-fix-holder", "carla", archetype: "coder")

    reviewer =
      engineering_session(ctx.db, "ac6a-round-reviewer", "carla", archetype: "reviewer-code")

    review_item = "wi_ac6a_review_round"
    create_work_item(ctx, review_item)
    set_work_item_owner(ctx, review_item, opener.session_key)
    _rules = load_ac6a_rules(ctx)

    for round <- 1..3 do
      review_subject =
        assignment(ctx, fix_holder.session_key, {:user, "carla"}, work_item_id: review_item)

      review_assignment =
        assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: review_subject.id)

      verdict(
        ctx,
        reviewer.session_key,
        review_assignment.id,
        "changes-requested",
        "round #{round}"
      )
    end

    churn_origin = "remedy:ac6a-fourth-review-or-fix-round"
    assert notice_count(ctx.db, churn_origin) == 0

    fourth_subject =
      assignment(ctx, fix_holder.session_key, {:user, "carla"}, work_item_id: review_item)

    fourth_review =
      assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: fourth_subject.id)

    verdict(ctx, reviewer.session_key, fourth_review.id, "changes-requested", "fourth round")

    assert {:ok, [[review_target, review_notice_assignment, review_work_item, review_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,assignmentId,work_item_id,prompt FROM wakes WHERE origin=?1",
               [churn_origin]
             )

    assert [review_target, review_notice_assignment, review_work_item] ==
             [opener.session_key, fourth_review.id, review_item]

    assert review_prompt =~ "fourth review round"

    assert {:ok, [[fourth_attest_id]]} =
             DB.query(
               ctx.db,
               "SELECT id FROM attests WHERE assignmentId=?1 AND note='fourth round'",
               [fourth_review.id]
             )

    replayed_review = %{
      verb: "attest",
      domain: "attest",
      row_id: fourth_attest_id,
      owner_user_id: "carla",
      principal: "session:#{reviewer.session_key}",
      bindings: %{assignmentId: fourth_review.id, workItemId: nil},
      fields: %{
        kind: %{old: nil, new: "verdict"},
        verdictKind: %{old: nil, new: "changes-requested"}
      }
    }

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.row_commit_in_txn(txn, replayed_review)
               :ok
             end)

    assert notice_count(ctx.db, churn_origin) == 1

    fifth_subject =
      assignment(ctx, fix_holder.session_key, {:user, "carla"}, work_item_id: review_item)

    fifth_review =
      assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: fifth_subject.id)

    verdict(ctx, reviewer.session_key, fifth_review.id, "changes-requested", "fifth round")
    assert notice_count(ctx.db, churn_origin) == 1

    fix_item = "wi_ac6a_fourth_fix_round"
    create_work_item(ctx, fix_item)
    set_work_item_owner(ctx, fix_item, opener.session_key)

    for round <- 1..3 do
      prior =
        assignment(ctx, fix_holder.session_key, {:user, "carla"},
          work_item_id: fix_item,
          effect_kind: "code"
        )

      refs = verified_code_refs(ctx, prior, fix_holder, reviewer)

      assert %{assignment: %{state: "closed", outcome: "completed"}} =
               Assignments.__handle__(
                 ctx.db,
                 "attest",
                 p3_call("attest", {:session, fix_holder.session_key}, %{
                   assignment_id: prior.id,
                   kind: "completion",
                   commit_refs: refs
                 })
               )
    end

    assert notice_count(ctx.db, churn_origin) == 1

    fourth =
      assignment(ctx, fix_holder.session_key, {:user, "carla"},
        work_item_id: fix_item,
        effect_kind: "code"
      )

    assert {:ok, [[fix_target, fix_assignment, fix_work_item, fix_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,assignmentId,work_item_id,prompt FROM wakes " <>
                 "WHERE origin=?1 AND prompt LIKE '%fourth fix round%'",
               [churn_origin]
             )

    assert [fix_target, fix_assignment, fix_work_item] ==
             [opener.session_key, fourth.id, fix_item]

    assert fix_prompt =~ "fourth fix round"

    fifth =
      assignment(ctx, fix_holder.session_key, {:user, "carla"},
        work_item_id: fix_item,
        effect_kind: "code"
      )

    assert fourth.id != fifth.id
    assert notice_count(ctx.db, churn_origin) == 2
  end

  for {kind, rule, key} <- [
        {:rejection, "ac6a-third-review-rejection", "changes-requested:wi_review_replay:3"},
        {:review, "ac6a-fourth-review-or-fix-round", "fourth-round:wi_review_replay:review"},
        {:fix, "ac6a-fourth-review-or-fix-round", "fourth-round:wi_review_replay:fix"}
      ] do
    @replay_kind kind
    @replay_rule rule
    @replay_notice_key key

    test "stored follow-up delivers the #{kind} notice once after upgrade", ctx do
      owner = "review-replay-owner"
      assert %{user_id: ^owner} = Devices.add_user(ctx.db, owner, false)
      item = "wi_review_replay"
      opener = engineering_session(ctx.db, Org.personal_session_key(owner), owner, kind: "main")
      holder = engineering_session(ctx.db, "producer", owner, archetype: "coder")
      reviewer = engineering_session(ctx.db, "reviewer", owner, archetype: "reviewer-code")
      create_work_item(ctx, item, owner)
      set_work_item_owner(ctx, item, opener.session_key)

      transition = review_notice_source(ctx, @replay_kind, owner, item, opener, holder, reviewer)
      _rules = load_ac6a_rules(ctx)
      rule = @replay_rule
      origin = "remedy:#{rule}"

      # The predecessor persisted the transition before running its effects.
      assert notice_count(ctx.db, origin) == 0
      replay_stored_review_transition(ctx.db, transition)

      expected_id = historical_review_wake_id(rule, opener.session_key, @replay_notice_key)

      assert %{state: "pending", summon: true} = wake = Wakes.get(ctx.db, expected_id)
      assert wake.session_key == opener.session_key
      assert wake.work_item_id == item

      assert {:ok, [[^expected_id]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT json_extract(result,'$.scheduled_wake_id') FROM row_reaction_actions
                 WHERE family=?1 AND status='accepted'
                 """,
                 ["row-commit:#{rule}"]
               )

      replay_stored_review_transition(ctx.db, transition)
      assert Wakes.get(ctx.db, expected_id) == wake

      scheduler = start_rule_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      _ = Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 60_000)
      assert_single_rule_notice_delivery(ctx.db, wake)

      replay_stored_review_transition(ctx.db, transition)
      assert :ok = Wakes.fire_due(scheduler)
      assert_single_rule_notice_delivery(ctx.db, wake)
    end

    test "version-1 #{kind} follow-up preserves a ledgerless historical wake", ctx do
      owner = "review-replay-owner"
      assert %{user_id: ^owner} = Devices.add_user(ctx.db, owner, false)
      item = "wi_review_replay"
      opener = engineering_session(ctx.db, Org.personal_session_key(owner), owner, kind: "main")
      holder = engineering_session(ctx.db, "producer", owner, archetype: "coder")
      reviewer = engineering_session(ctx.db, "reviewer", owner, archetype: "reviewer-code")
      create_work_item(ctx, item, owner)
      set_work_item_owner(ctx, item, opener.session_key)

      # The historical row is the closure writer's, whatever the current
      # writer setting; replay below runs under the current one.
      transition =
        with_follow_up_data_rows(false, fn ->
          review_notice_source(
            Map.put(ctx, :retain_v1, true),
            @replay_kind,
            owner,
            item,
            opener,
            holder,
            reviewer
          )
        end)

      assert {:ok, [[row_id, 1, payload]]} =
               DB.query(ctx.db, "SELECT id,version,payload FROM pending_recognition")

      assert {Assignments, _, callback, _, _, false} = :erlang.binary_to_term(payload)
      assert is_function(callback, 2)

      rule = @replay_rule
      origin = "remedy:#{rule}"
      expected_id = historical_review_wake_id(rule, opener.session_key, @replay_notice_key)
      assert notice_count(ctx.db, origin) == 0

      Wakes.schedule(ctx.db, %{
        wake_id: expected_id,
        session_key: opener.session_key,
        origin: origin,
        prompt: "Previously scheduled review notice",
        due_at: System.system_time(:millisecond) - 60_000,
        assignment_id: transition["bindings"]["assignmentId"],
        work_item_id: item,
        summon: true
      })

      assert %{state: "pending"} = wake = Wakes.get(ctx.db, expected_id)
      _rules = load_ac6a_rules(ctx)
      retry_review_follow_up(ctx.db)
      assert Wakes.get(ctx.db, expected_id) == wake

      scheduler = start_rule_notice_scheduler(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      _ = Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 60_000)
      assert_single_rule_notice_delivery(ctx.db, wake)

      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,1,?2,0)",
                 [row_id, {:blob, payload}]
               )

      retry_review_follow_up(ctx.db)
      assert :ok = Wakes.fire_due(scheduler)
      assert_single_rule_notice_delivery(ctx.db, wake)

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM row_reaction_actions WHERE family=?1",
                 ["row-commit:#{rule}"]
               )

      refute Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
               event.kind == "rule_notice_failed" and event.subject == rule
             end)
    end
  end

  defp with_follow_up_data_rows(setting, fun) do
    previous = Application.fetch_env(:tightbeam, :follow_up_data_rows)
    Application.put_env(:tightbeam, :follow_up_data_rows, setting)

    try do
      fun.()
    after
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :follow_up_data_rows, value)
        :error -> Application.delete_env(:tightbeam, :follow_up_data_rows)
      end
    end
  end

  defp review_notice_source(ctx, :fix, owner, item, _opener, holder, reviewer) do
    for _ <- 1..3 do
      prior =
        assignment(ctx, holder.session_key, {:user, owner},
          work_item_id: item,
          effect_kind: "code"
        )

      refs = verified_code_refs(ctx, prior, holder, reviewer)

      assert %{assignment: %{state: "closed", outcome: "completed"}} =
               Assignments.__handle__(
                 ctx.db,
                 "attest",
                 p3_call("attest", {:session, holder.session_key}, %{
                   assignment_id: prior.id,
                   kind: "completion",
                   commit_refs: refs
                 })
               )
    end

    current =
      commit_review_notice_source(ctx, fn ->
        assignment(ctx, holder.session_key, {:user, owner},
          work_item_id: item,
          effect_kind: "code"
        )
      end)

    %{
      "verb" => "assign",
      "domain" => "assignment",
      "row_id" => current.id,
      "owner_user_id" => owner,
      "principal" => "user:#{owner}",
      "bindings" => %{"assignmentId" => current.id, "workItemId" => item},
      "fields" => %{"state" => %{"old" => nil, "new" => "open"}}
    }
  end

  defp review_notice_source(ctx, kind, owner, item, opener, holder, reviewer) do
    threshold = if kind == :rejection, do: 3, else: 4

    [[attest_id, review_id] | _] =
      for round <- 1..threshold, reduce: [] do
        ids ->
          producer =
            assignment(ctx, holder.session_key, {:session, opener.session_key},
              work_item_id: item
            )

          review =
            assignment(ctx, reviewer.session_key, {:session, opener.session_key},
              reviews: producer.id
            )

          commit = fn ->
            verdict(ctx, reviewer.session_key, review.id, "changes-requested", "Round #{round}")
          end

          assert %{attest: %{id: id}} =
                   if(round == threshold,
                     do: commit_review_notice_source(ctx, commit),
                     else: commit.()
                   )

          [[id, review.id] | ids]
      end

    %{
      "verb" => "attest",
      "domain" => "attest",
      "row_id" => attest_id,
      "owner_user_id" => owner,
      "principal" => "session:#{reviewer.session_key}",
      "bindings" => %{"assignmentId" => review_id, "workItemId" => nil},
      "fields" => %{
        "kind" => %{"old" => nil, "new" => "verdict"},
        "verdictKind" => %{"old" => nil, "new" => "changes-requested"}
      }
    }
  end

  defp commit_review_notice_source(%{retain_v1: true, db: db}, commit),
    do: interrupt_notice_follow_up(db, commit)

  defp commit_review_notice_source(_ctx, commit), do: commit.()

  defp interrupt_notice_follow_up(db, commit) do
    retry = :sys.get_state(db).retry
    :ok = :sys.suspend(retry)

    try do
      assert :ok =
               DB.execute(db, """
               CREATE TEMP TRIGGER refuse_notice_follow_up
               BEFORE DELETE ON pending_recognition
               BEGIN SELECT RAISE(ABORT, 'test interrupted follow-up'); END
               """)

      result = commit.()
      assert :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=9999999999999")
      assert :ok = DB.execute(db, "DROP TRIGGER refuse_notice_follow_up")
      result
    after
      :ok = :sys.resume(retry)
    end
  end

  defp historical_review_wake_id(rule, session, key) do
    digest = :crypto.hash(:sha256, Enum.intersperse([rule, session, key], <<0>>))
    "w_rule_" <> Base.encode16(digest, case: :lower)
  end

  defp replay_stored_review_transition(db, transition) do
    payload =
      JSON.encode!(%{
        "kind" => "row-commit-effects",
        "kindVersion" => 1,
        "source" => "#{transition["domain"]}:#{transition["row_id"]}",
        "facts" => %{"transitions" => [transition]}
      })

    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES('old-review-row',2,?1,0)",
               [{:blob, payload}]
             )

    retry_review_follow_up(db)
  end

  defp retry_review_follow_up(db) do
    assert :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=0")
    retry = :sys.get_state(db).retry
    send(retry, :retry)
    :sys.get_state(retry)
    assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
  end

  test "learned AC6a unowned stretch files an operator decision under its qualified name", ctx do
    Devices.add_user(ctx.db, "scope-test-owner", false)
    agent = engineering_session(ctx.db, "learned-unowned", "scope-test-owner", archetype: "coder")
    assert :initialized = Tightbeam.Identity.init!(ctx.base_dir)
    assert {:ok, _} = Tightbeam.Identity.learn!(ctx.base_dir, "agentic-engineering", "test")
    Tightbeam.Archetypes.load!(ctx.base_dir)
    rules = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    name = "agentic-engineering.ac6a-unassigned-agent-turn"
    assert Enum.any?(rules, &(&1.name == name and &1.owner == {:kungfu, "agentic-engineering"}))
    :ok = Wakes.activate_wait_recognition(ctx.db)

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: agent.session_key,
               message_id: "learned-unowned-turn",
               origin: "session:" <> agent.session_key,
               prompt: "work without an assignment"
             })

    assert {:ok, %{seq: seq, owner_lease: lease}} =
             Ledger.claim_next(ctx.db, agent.session_key, "learned-unowned-claim")

    assert {:ok, [["open", "scope-test-owner"]]} =
             DB.query(
               ctx.db,
               "SELECT status,ownerUserId FROM decision_requests WHERE kind='operator'"
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='rule_notice_failed' AND subject=?1",
               [name]
             )

    assert :ok = Ledger.finish(ctx.db, seq, "delivered", nil, owner_lease: lease)
  end

  test "a below-threshold queued turn does not resolve notice recipients or read their history",
       ctx do
    Devices.add_user(ctx.db, "scope-test-owner", false)
    agent = engineering_session(ctx.db, "below-backlog", "scope-test-owner", archetype: "coder")
    load_ac6a_rules(ctx)
    db_pid = Process.whereis(ctx.db)
    assert 1 == :erlang.trace_pattern({Rules, :notice_bindings, 3}, true, [:local])
    assert 1 == :erlang.trace(db_pid, true, [:call, {:tracer, self()}])

    try do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: agent.session_key,
                 message_id: "below-backlog-turn",
                 origin: "session:" <> agent.session_key,
                 prompt: "one queued turn"
               })

      ref = :erlang.trace_delivered(db_pid)
      assert_receive {:trace_delivered, ^db_pid, ^ref}
      refute_received {:trace, ^db_pid, :call, {Rules, :notice_bindings, _}}
    after
      :erlang.trace(db_pid, false, [:call])
      :erlang.trace_pattern({Rules, :notice_bindings, 3}, false, [:local])
    end
  end

  test "AC6a routes unassigned agent stretches to the item coordinator once and excludes human starts",
       ctx do
    assert %{user_id: "carla"} = Devices.add_user(ctx.db, "carla", false)
    agent = engineering_session(ctx.db, "ac6a-unassigned-agent", "carla", archetype: "coder")

    foreign_sender =
      engineering_session(ctx.db, "ac6a-foreign-agent", "carla", archetype: "coder")

    human_started = engineering_session(ctx.db, "ac6a-human-started", "carla", archetype: "coder")
    agent_role = "ac6a-unassigned-agent-role"
    assert %{name: ^agent_role} = Roles.create!(ctx.db, agent_role, "carla", agent.session_key)

    work_item_id = "wi_ac6a_unassigned_stretch"
    create_work_item(ctx, work_item_id)
    coordinator = setup_work_item_coordinator(ctx, work_item_id)

    stale_assignment =
      assignment(ctx, agent.session_key, {:user, "carla"}, work_item_id: work_item_id)

    assert %{state: "closed", outcome: "revoked"} =
             Assignments.__handle__(
               ctx.db,
               "revoke-assignment",
               p3_call("revoke-assignment", {:user, "carla"}, %{
                 assignment_id: stale_assignment.id,
                 reason: "end the earlier assignment before the unassigned stretch"
               })
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE assignments SET openedByUser=NULL,openedBySession='missing-opener' WHERE id=?1",
               [stale_assignment.id]
             )

    _rules = load_ac6a_rules(ctx)

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: agent.session_key,
               message_id: "ac6a-agent-turn-one",
               assignment_id: stale_assignment.id,
               origin: "agent:#{agent_role}",
               prompt: "agent started without an open assignment"
             })

    assert {:ok, %{seq: first_seq, owner_lease: first_lease}} =
             Ledger.claim_next(ctx.db, agent.session_key, "ac6a-agent-claim-one")

    assert {:ok, [[first_target, first_assignment, first_work_item]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,assignmentId,work_item_id FROM wakes " <>
                 "WHERE origin='remedy:ac6a-unassigned-agent-turn'"
             )

    assert [first_target, first_assignment, first_work_item] ==
             [coordinator.session_key, stale_assignment.id, work_item_id]

    assert :ok = Ledger.finish(ctx.db, first_seq, "delivered", nil, owner_lease: first_lease)

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: agent.session_key,
               message_id: "ac6a-agent-turn-two",
               assignment_id: stale_assignment.id,
               origin: "session:#{agent.session_key}",
               prompt: "same unassigned stretch"
             })

    assert {:ok, %{seq: second_seq, owner_lease: second_lease}} =
             Ledger.claim_next(ctx.db, agent.session_key, "ac6a-agent-claim-two")

    assert notice_count(ctx.db, "remedy:ac6a-unassigned-agent-turn") == 1
    assert :ok = Ledger.finish(ctx.db, second_seq, "delivered", nil, owner_lease: second_lease)

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: agent.session_key,
               message_id: "ac6a-foreign-started-turn",
               assignment_id: stale_assignment.id,
               origin: "session:#{foreign_sender.session_key}",
               prompt: "another agent started this turn"
             })

    assert {:ok, %{seq: foreign_seq, owner_lease: foreign_lease}} =
             Ledger.claim_next(ctx.db, agent.session_key, "ac6a-foreign-claim")

    assert :ok = Ledger.finish(ctx.db, foreign_seq, "delivered", nil, owner_lease: foreign_lease)
    assert notice_count(ctx.db, "remedy:ac6a-unassigned-agent-turn") == 1

    opened =
      assignment(ctx, agent.session_key, {:user, "carla"},
        work_item_id: work_item_id,
        effect_kind: "code"
      )

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: agent.session_key,
               message_id: "ac6a-assigned-agent-turn",
               assignment_id: opened.id,
               origin: "session:#{agent.session_key}",
               prompt: "an open assignment suppresses the finding"
             })

    assert {:ok, %{seq: assigned_seq, owner_lease: assigned_lease}} =
             Ledger.claim_next(ctx.db, agent.session_key, "ac6a-assigned-claim")

    assert notice_count(ctx.db, "remedy:ac6a-unassigned-agent-turn") == 1

    assert :ok =
             Ledger.finish(ctx.db, assigned_seq, "delivered", nil, owner_lease: assigned_lease)

    reviewer =
      engineering_session(ctx.db, "ac6a-unassigned-reviewer", "carla", archetype: "reviewer-code")

    refs = verified_code_refs(ctx, opened, agent, reviewer)

    assert %{assignment: %{state: "closed", outcome: "completed"}} =
             Assignments.__handle__(
               ctx.db,
               "attest",
               p3_call("attest", {:session, agent.session_key}, %{
                 assignment_id: opened.id,
                 kind: "completion",
                 commit_refs: refs
               })
             )

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: agent.session_key,
               message_id: "ac6a-agent-turn-after-assignment",
               assignment_id: opened.id,
               origin: "session:#{agent.session_key}",
               prompt: "a new unassigned stretch starts after the assignment closes"
             })

    assert {:ok, %{seq: after_assignment_seq, owner_lease: after_assignment_lease}} =
             Ledger.claim_next(ctx.db, agent.session_key, "ac6a-after-assignment-claim")

    assert notice_count(ctx.db, "remedy:ac6a-unassigned-agent-turn") == 2

    assert :ok =
             Ledger.finish(ctx.db, after_assignment_seq, "delivered", nil,
               owner_lease: after_assignment_lease
             )

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: agent.session_key,
               message_id: "ac6a-agent-turn-after-assignment-two",
               assignment_id: opened.id,
               origin: "session:#{agent.session_key}",
               prompt: "same later stretch"
             })

    assert {:ok, %{seq: _later_seq}} =
             Ledger.claim_next(ctx.db, agent.session_key, "ac6a-after-assignment-claim-two")

    assert notice_count(ctx.db, "remedy:ac6a-unassigned-agent-turn") == 2

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: human_started.session_key,
               message_id: "ac6a-human-started-turn",
               origin: "user:carla",
               prompt: "human-started work does not count"
             })

    assert {:ok, %{seq: _human_seq}} =
             Ledger.claim_next(ctx.db, human_started.session_key, "ac6a-human-claim")

    assert notice_count(ctx.db, "remedy:ac6a-unassigned-agent-turn") == 2

    no_context =
      engineering_session(ctx.db, "ac6a-unassigned-no-context", "carla", archetype: "coder")

    no_context_role = "ac6a-unassigned-no-context-role"

    assert %{name: ^no_context_role} =
             Roles.create!(ctx.db, no_context_role, "carla", no_context.session_key)

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: no_context.session_key,
               message_id: "ac6a-unassigned-no-context",
               origin: "agent:#{no_context_role}",
               prompt: "no assignment or work item context"
             })

    assert {:ok, %{seq: no_context_seq, owner_lease: no_context_lease}} =
             Ledger.claim_next(ctx.db, no_context.session_key, "ac6a-unassigned-no-context-claim")

    assert notice_count(ctx.db, "remedy:ac6a-unassigned-agent-turn") == 2

    assert {:ok, [[request_id, "open", "carla", raiser_id, raiser_session, question, context]]} =
             DB.query(
               ctx.db,
               "SELECT id,status,ownerUserId,raiserId,raiserSessionKey,question,context " <>
                 "FROM decision_requests WHERE kind='operator'"
             )

    assert raiser_id == "agent:#{no_context_role}"
    assert raiser_session == no_context.session_key
    assert question =~ "has no assignment or work-item owner"
    assert question =~ "Session: #{no_context.session_key}"
    assert context =~ "stretch=initial:#{no_context.session_key}"

    assert {:ok, [[deadline_session, deadline_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,prompt FROM wakes WHERE origin='process:tightbeam' " <>
                 "AND prompt LIKE ?1 ORDER BY dueAt,wakeId",
               ["%#{request_id}%"]
             )

    assert deadline_session == Org.personal_session_key("carla")
    assert deadline_prompt =~ question
    assert deadline_prompt =~ raiser_id

    assert {:ok, [["decision-request-filed", payload]]} =
             DB.query(ctx.db, "SELECT kind,payload FROM condition_facts WHERE scope=?1", [
               request_id
             ])

    assert %{"requestId" => ^request_id, "addressedPrincipal" => "user:carla"} =
             JSON.decode!(payload)

    assert {:ok, [["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [no_context_seq])

    assert :ok =
             Ledger.finish(ctx.db, no_context_seq, "delivered", nil,
               owner_lease: no_context_lease
             )

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: no_context.session_key,
               message_id: "ac6a-unassigned-no-context-replay",
               origin: "session:#{no_context.session_key}",
               prompt: "same unowned stretch after the first request"
             })

    assert {:ok, %{seq: replay_seq, owner_lease: replay_lease}} =
             Ledger.claim_next(
               ctx.db,
               no_context.session_key,
               "ac6a-unassigned-no-context-replay-claim"
             )

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_requests WHERE kind='operator'")

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE origin='process:tightbeam' AND prompt LIKE ?1",
               ["%#{request_id}%"]
             )

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM condition_facts WHERE scope=?1", [
               request_id
             ])

    assert :ok =
             Ledger.finish(ctx.db, replay_seq, "delivered", nil, owner_lease: replay_lease)

    assert %{id: ^request_id, status: "ruled"} =
             Escalation.operator_rule(ctx.db, %{
               verb: "operator-rule",
               origin: "user:carla",
               principal: {:user, "carla"},
               transport_session_key: no_context.session_key,
               params: %{request: request_id, decision: "accept"}
             })

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: no_context.session_key,
               message_id: "ac6a-unassigned-no-context-after-ruling",
               origin: "agent:#{no_context_role}",
               prompt: "the ruling does not reopen the same stretch request"
             })

    assert {:ok, %{seq: ruled_replay_seq, owner_lease: ruled_replay_lease}} =
             Ledger.claim_next(
               ctx.db,
               no_context.session_key,
               "ac6a-unassigned-no-context-after-ruling-claim"
             )

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_requests WHERE kind='operator'")

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='rule_notice_failed' " <>
                 "AND subject='ac6a-unassigned-agent-turn'"
             )

    assert :ok =
             Ledger.finish(ctx.db, ruled_replay_seq, "delivered", nil,
               owner_lease: ruled_replay_lease
             )

    between_stretches_assignment =
      assignment(ctx, no_context.session_key, {:user, "carla"})

    assert %{state: "closed", outcome: "revoked"} =
             Assignments.__handle__(
               ctx.db,
               "revoke-assignment",
               p3_call("revoke-assignment", {:user, "carla"}, %{
                 assignment_id: between_stretches_assignment.id,
                 reason: "start a distinct unowned session stretch"
               })
             )

    assert {:ok, _} =
             Ledger.enqueue(ctx.db, %{
               session_key: no_context.session_key,
               message_id: "ac6a-unassigned-new-stretch",
               origin: "agent:#{no_context_role}",
               prompt: "new stretch after the assignment closes"
             })

    assert {:ok, %{seq: new_stretch_seq, owner_lease: new_stretch_lease}} =
             Ledger.claim_next(
               ctx.db,
               no_context.session_key,
               "ac6a-unassigned-new-stretch-claim"
             )

    assert {:ok, [[new_status, new_raiser, new_context]]} =
             DB.query(
               ctx.db,
               "SELECT status,raiserId,context FROM decision_requests " <>
                 "WHERE kind='operator' AND id != ?1",
               [request_id]
             )

    assert new_status == "open"
    assert new_raiser == "agent:#{no_context_role}"
    assert new_context =~ "after-assignment:#{between_stretches_assignment.id}:"

    assert {:ok, [[2]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM decision_requests WHERE kind='operator'")

    assert :ok =
             Ledger.finish(ctx.db, new_stretch_seq, "delivered", nil,
               owner_lease: new_stretch_lease
             )
  end

  test "AC6a absent or invalid opener falls back and asks once per unowned stretch",
       ctx do
    holder = engineering_session(ctx.db, "ac6a-fallback-holder", "carla", archetype: "coder")
    opened = assignment(ctx, holder.session_key, {:user, "carla"})
    work_item_id = "wi_ac6a_invalid_opener_fallback"
    attach_work_item(ctx, opened.id, work_item_id)
    coordinator = setup_work_item_coordinator(ctx, work_item_id)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE assignments SET openedByUser=NULL,openedBySession='missing-opener' WHERE id=?1",
               [opened.id]
             )

    _rules = load_ac6a_rules(ctx)

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: holder.session_key,
                 message_id: "ac6a-fallback-#{index}",
                 origin: "process:seed",
                 assignment_id: opened.id,
                 prompt: "cross the coordinator fallback threshold"
               })
    end

    assert {:ok, [[fallback_target, fallback_assignment, fallback_work_item]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,assignmentId,work_item_id FROM wakes WHERE origin='remedy:ac6a-queue-backlog'"
             )

    assert [fallback_target, fallback_assignment, fallback_work_item] ==
             [coordinator.session_key, opened.id, work_item_id]

    absent_holder =
      engineering_session(ctx.db, "ac6a-absent-opener-holder", "carla", archetype: "coder")

    absent_opener_assignment =
      assignment(ctx, absent_holder.session_key, {:user, "carla"}, work_item_id: work_item_id)

    # A user opener without a Main session has no reachable notice recipient.
    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM sessions WHERE sessionKey=?1", [
               Org.personal_session_key("carla")
             ])

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: absent_holder.session_key,
                 message_id: "ac6a-absent-opener-#{index}",
                 origin: "process:seed",
                 assignment_id: absent_opener_assignment.id,
                 prompt: "cross the threshold with no opener"
               })
    end

    assert {:ok, [[absent_fallback_target, absent_fallback_assignment, absent_fallback_item]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,assignmentId,work_item_id FROM wakes WHERE origin='remedy:ac6a-queue-backlog' AND assignmentId=?1",
               [absent_opener_assignment.id]
             )

    assert [absent_fallback_target, absent_fallback_assignment, absent_fallback_item] ==
             [coordinator.session_key, absent_opener_assignment.id, work_item_id]

    no_context =
      engineering_session(ctx.db, "ac6a-missing-owner-context", "carla", archetype: "coder")

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: no_context.session_key,
                 message_id: "ac6a-no-context-#{index}",
                 origin: "process:seed",
                 prompt: "no opener or work item context"
               })
    end

    assert {:ok, [[20]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND status='queued'",
               [no_context.session_key]
             )

    assert {:ok, [[no_context_target]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey FROM wakes WHERE origin='remedy:ac6a-queue-backlog' AND sessionKey=?1",
               [no_context.session_key]
             )

    assert no_context_target == no_context.session_key

    main = engineering_session(ctx.db, Org.personal_session_key("carla"), "carla", kind: "main")
    other_no_context = engineering_session(ctx.db, "ac6a-owner-main-fallback-holder", "carla")

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: other_no_context.session_key,
                 message_id: "ac6a-owner-main-fallback-#{index}",
                 origin: "process:seed",
                 prompt: "no assignment or work item, with an owner Main"
               })
    end

    assert {:ok, [[main_target]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey FROM wakes WHERE origin='remedy:ac6a-queue-backlog' AND sessionKey=?1",
               [main.session_key]
             )

    assert main_target == main.session_key

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='rule_notice_failed' AND subject='ac6a-queue-backlog'"
             )
  end

  test "AC6a backlog skips substrate Main and reaches the engineering holder", ctx do
    main =
      session(ctx.db, Org.personal_session_key("scope-owner"), "scope-owner",
        kind: "main",
        archetype: "default"
      )

    holder =
      engineering_session(ctx.db, "scoped-backlog-holder", "scope-owner", archetype: "coder")

    load_ac6a_rules(ctx)

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: holder.session_key,
                 message_id: "scoped-backlog-#{index}",
                 origin: "process:seed",
                 prompt: "backlog without assignment context"
               })
    end

    assert {:ok, [[recipient]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey FROM wakes WHERE origin='remedy:ac6a-queue-backlog'"
             )

    assert recipient == holder.session_key
    refute recipient == main.session_key

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='rule_notice_failed'"
             )
  end

  test "AC6a backlog skips a substrate current opener and reaches the engineering holder", ctx do
    main =
      session(ctx.db, Org.personal_session_key("scope-owner"), "scope-owner",
        kind: "main",
        archetype: "default"
      )

    holder =
      engineering_session(ctx.db, "scoped-opener-holder", "scope-owner", archetype: "coder")

    opened = assignment(ctx, holder.session_key, {:session, main.session_key})
    load_ac6a_rules(ctx)

    for index <- 1..20 do
      assert {:ok, _} =
               Ledger.enqueue(ctx.db, %{
                 session_key: holder.session_key,
                 assignment_id: opened.id,
                 message_id: "scoped-opener-#{index}",
                 origin: "process:seed",
                 prompt: "backlog with an out-of-scope current opener"
               })
    end

    assert {:ok, [[recipient, assignment_id]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,assignmentId FROM wakes WHERE origin='remedy:ac6a-queue-backlog'"
             )

    assert recipient == holder.session_key
    assert assignment_id == opened.id
    refute recipient == main.session_key
  end

  test "AC6a backlog without an eligible active recipient uses the existing unavailable result",
       ctx do
    session(ctx.db, Org.personal_session_key("scope-owner"), "scope-owner",
      kind: "main",
      archetype: "default"
    )

    holder = engineering_session(ctx.db, "unavailable-backlog-holder", "scope-owner")
    [rule | _] = Enum.filter(load_ac6a_rules(ctx), &(&1.name == "ac6a-queue-backlog"))

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               holder.session_key
             ])

    assert {:ok, {:error, "queue_backlog_recipient_session"}} =
             DB.transaction(ctx.db, fn txn ->
               Rules.resolve_notice_in_txn(txn, rule, %{
                 verb: "post",
                 origin: "process:seed",
                 edge: :row_commit,
                 principal: {:process, "seed"},
                 params: %{session_key: holder.session_key}
               })
             end)
  end

  test "ad hoc predicates accept other owners' rows, refuse unknown rows and make nil fail every operator",
       ctx do
    own = session(ctx.db, "predicate-own", "carla")
    foreign = session(ctx.db, "predicate-foreign", "kay")
    own_assignment = assignment(ctx, own.session_key, {:user, "carla"})
    foreign_assignment = assignment(ctx, foreign.session_key, {:user, "kay"})

    valid_predicate = %{
      owner_user_id: "carla",
      conditions: [%{fact: "assignment.state", op: "eq", value: "open"}],
      bindings: %{assignment_id: own_assignment.id}
    }

    assert {:error, %{code: "invalid_predicate", message: dropped_message}} =
             Rules.evaluate_predicate(ctx.db, Map.delete(valid_predicate, :conditions))

    assert dropped_message =~ "predicate conditions must be a non-empty list"

    assert {:ok, %{matched: true, facts: [{"assignment.state", "open"}]}} =
             Rules.evaluate_predicate(ctx.db, valid_predicate)

    for op <- ~w(ne not_in) do
      value = if op == "ne", do: "completed", else: ["completed"]

      assert {:ok, %{matched: false, facts: [{"assignment.outcome", nil}]}} =
               Rules.evaluate_predicate(ctx.db, %{
                 owner_user_id: "carla",
                 conditions: [%{fact: "assignment.outcome", op: op, value: value}],
                 bindings: %{assignment_id: own_assignment.id}
               })
    end

    assert {:ok, %{matched: true, facts: [{"assignment.state", "open"}]}} =
             Rules.evaluate_predicate(ctx.db, %{
               owner_user_id: "carla",
               conditions: [%{fact: "assignment.state", op: "eq", value: "open"}],
               bindings: %{assignment_id: foreign_assignment.id}
             })

    assert {:error, %{code: "invalid_predicate", message: unknown_error}} =
             Rules.evaluate_predicate(ctx.db, %{
               owner_user_id: "carla",
               conditions: [%{fact: "assignment.state", op: "eq", value: "open"}],
               bindings: %{assignment_id: "asg_does_not_exist"}
             })

    assert unknown_error == "unknown assignment binding"

    for condition <- [
          %{fact: "assignment.unknown", op: "eq", value: "open"},
          %{fact: "assignment.state", op: "matches", value: "open"},
          %{fact: "assignment.state", op: "eq", value: 1}
        ] do
      assert {:error, %{code: "invalid_predicate"}} =
               Rules.evaluate_predicate(ctx.db, %{
                 owner_user_id: "carla",
                 conditions: [condition],
                 bindings: %{assignment_id: own_assignment.id}
               })
    end
  end

  test "producer verification binds its own artifact revision and states each binding difference as an FYI",
       ctx do
    holder = session(ctx.db, "artifact-producer", "carla", archetype: "coder")
    other = session(ctx.db, "artifact-other", "carla", archetype: "coder")
    hash = String.duplicate("a", 64)
    other_hash = String.duplicate("b", 64)

    for files <- [nil, ["lib/example.ex"]] do
      producer = assignment(ctx, holder.session_key, {:user, "carla"}, files: files)
      item = "producer-revision-#{System.unique_integer([:positive])}"
      attach_work_item(ctx, producer.id, item)
      artifact = record_revision_artifact(ctx, holder.session_key, producer.id, item, hash)
      artifact_id = artifact.artifact_id

      call =
        p3_call("attest", {:session, holder.session_key}, %{
          assignment_id: producer.id,
          kind: "verdict",
          verdict_kind: "verified",
          artifact_id: artifact_id,
          content_sha256: hash,
          commit_refs: fixture_commit_refs()
        })

      # A half pair and an unknown artifact still refuse and record nothing.
      assert {:error, %{code: "invalid_revision_binding", message: half_pair}} =
               Dispatch.dispatch(ctx.db, ctx.handlers, put_in(call.params.content_sha256, nil))

      assert half_pair =~ "artifact and sha256 must be supplied together"

      assert {:error, %{code: "invalid_revision_binding"}} =
               Dispatch.dispatch(
                 ctx.db,
                 ctx.handlers,
                 put_in(call.params.artifact_id, "art_missing")
               )

      assert {:ok, [[0]]} =
               DB.query(ctx.db, "SELECT count(*) FROM attests WHERE assignmentId=?1", [
                 producer.id
               ])

      # Each well-formed binding difference is recorded with an FYI naming both sides.
      differences = [
        {put_in(call.params.commit_refs, nil),
         [fyi_line("this verified verdict carries no commit refs")]},
        {put_in(call.params.content_sha256, other_hash),
         [
           fyi_line(
             "artifact #{artifact_id} is recorded with sha256 #{hash}; " <>
               "this verdict cites sha256 #{other_hash}"
           )
         ]},
        {%{call | principal: {:session, other.session_key}},
         [
           fyi_line(
             "artifact #{artifact_id} was produced by this assignment; this verdict is filed by " <>
               "#{other.session_key}, not its holder #{holder.session_key}"
           )
         ]},
        {call
         |> put_in([:params, :verdict_kind], "reviewed-clean")
         |> put_in([:params, :commit_refs], nil),
         [
           fyi_line(
             "artifact #{artifact_id} was produced by this assignment; it is bound here to a " <>
               "reviewed-clean verdict, not a holder verified verdict"
           )
         ]}
      ]

      recorded =
        Map.new(differences, fn {candidate, expected_fyi} ->
          assert {:ok, %{attest: %{id: id, fyi: ^expected_fyi}, fyi: ^expected_fyi}} =
                   Dispatch.dispatch(ctx.db, ctx.handlers, candidate)

          {id, expected_fyi}
        end)

      unrelated = assignment(ctx, holder.session_key, {:user, "carla"}, work_item_id: item)

      unrelated_fyi = [
        fyi_line(
          "artifact #{artifact_id} was produced by assignment #{producer.id}, " <>
            "not by this assignment or the assignment this card reviews"
        )
      ]

      assert {:ok, %{attest: %{id: unrelated_attest_id}, fyi: ^unrelated_fyi}} =
               Dispatch.dispatch(
                 ctx.db,
                 ctx.handlers,
                 put_in(call.params.assignment_id, unrelated.id)
               )

      assert [%{id: ^unrelated_attest_id, fyi: ^unrelated_fyi}] =
               Assignments.list_attests(ctx.db, unrelated.id)

      assert {:ok, %{attest: verified} = result} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
      assert verified.artifactId == artifact_id
      assert verified.contentSha256 == hash
      assert verified.commitRefs == fixture_commit_refs()
      refute Map.has_key?(result, :fyi)
      refute Map.has_key?(verified, :fyi)

      assert Map.new(
               Assignments.list_attests(ctx.db, producer.id),
               &{&1.id, Map.get(&1, :fyi)}
             ) == Map.put(recorded, verified.id, nil)
    end
  end

  test "artifact revisions bind their producer, review verdict, and predicate candidate, stating mismatches as FYIs",
       ctx do
    producer_holder = session(ctx.db, "revision-producer", "carla", archetype: "coder")
    reviewer = session(ctx.db, "revision-reviewer", "carla", archetype: "reviewer")
    foreign_holder = session(ctx.db, "revision-foreign", "kay", archetype: "coder")
    producer = assignment(ctx, producer_holder.session_key, {:user, "carla"})
    attach_work_item(ctx, producer.id, "wi_revision_binding")

    review = assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: producer.id)

    foreign = assignment(ctx, foreign_holder.session_key, {:user, "kay"})

    {:ok, _} =
      DB.query(ctx.db, "UPDATE assignments SET workItemId=?2 WHERE id=?1", [
        foreign.id,
        "wi_revision_binding"
      ])

    hash = String.duplicate("a", 64)

    assert %{code: "invalid_producer"} =
             record_revision_artifact(
               ctx,
               foreign_holder.session_key,
               foreign.id,
               "wi_revision_binding",
               hash
             )

    artifact =
      record_revision_artifact(
        ctx,
        producer_holder.session_key,
        producer.id,
        "wi_revision_binding",
        hash
      )

    assert artifact.produced_by_assignment_id == producer.id
    assert artifact.content_sha256 == hash

    legacy = verdict(ctx, reviewer.session_key, review.id, "reviewed-clean")
    assert legacy.attest.artifactId == nil
    assert legacy.attest.contentSha256 == nil

    predicate = %{
      owner_user_id: "carla",
      conditions: [
        %{fact: "artifact.present", op: "eq", value: true},
        %{fact: "artifact.content_sha256", op: "eq", value: hash},
        %{
          fact: "review.qualifying_verdict_kinds",
          op: "in",
          value: ["reviewed-clean"]
        }
      ],
      bindings: %{artifact: %{artifact_id: artifact.artifact_id, content_sha256: hash}}
    }

    assert {:ok, %{matched: false}} = Rules.evaluate_predicate(ctx.db, predicate)

    assert %{code: "invalid_revision_binding"} =
             revision_verdict(ctx, reviewer.session_key, review.id, artifact.artifact_id, nil)

    # A card held under another owner user cannot bind this owner's artifact.
    assert %{code: "invalid_revision_binding"} =
             revision_verdict(
               ctx,
               foreign_holder.session_key,
               foreign.id,
               artifact.artifact_id,
               hash,
               "verified"
             )

    assert Assignments.list_attests(ctx.db, foreign.id) == []

    other_hash = String.duplicate("b", 64)

    missing_refs_fyi = fyi_line("this code review verdict carries no commit refs")

    hash_fyi = [
      missing_refs_fyi,
      fyi_line(
        "artifact #{artifact.artifact_id} is recorded with sha256 #{hash}; " <>
          "this verdict cites sha256 #{other_hash}"
      )
    ]

    assert %{attest: %{id: mismatched_id, contentSha256: ^other_hash}, fyi: ^hash_fyi} =
             revision_verdict(
               ctx,
               reviewer.session_key,
               review.id,
               artifact.artifact_id,
               other_hash
             )

    assert [%{fyi: ^hash_fyi}] =
             Enum.filter(Assignments.list_attests(ctx.db, review.id), &(&1.id == mismatched_id))

    # The review citing another hash does not satisfy the revision predicate.
    assert {:ok, %{matched: false}} = Rules.evaluate_predicate(ctx.db, predicate)

    unrelated = assignment(ctx, producer_holder.session_key, {:user, "carla"})
    wrong_review = assignment(ctx, reviewer.session_key, {:user, "carla"}, reviews: unrelated.id)

    producer_fyi = [
      missing_refs_fyi,
      fyi_line(
        "artifact #{artifact.artifact_id} was produced by assignment #{producer.id}, " <>
          "not by this assignment or the assignment this card reviews"
      )
    ]

    assert %{attest: %{id: wrong_review_attest_id}, fyi: ^producer_fyi} =
             revision_verdict(
               ctx,
               reviewer.session_key,
               wrong_review.id,
               artifact.artifact_id,
               hash
             )

    assert [%{id: ^wrong_review_attest_id, fyi: ^producer_fyi}] =
             Assignments.list_attests(ctx.db, wrong_review.id)

    # A review of another assignment does not satisfy the producer's predicate.
    assert {:ok, %{matched: false}} = Rules.evaluate_predicate(ctx.db, predicate)

    valid =
      revision_verdict(
        ctx,
        reviewer.session_key,
        review.id,
        artifact.artifact_id,
        hash,
        "reviewed-clean"
      )

    assert valid.attest.artifactId == artifact.artifact_id
    assert valid.attest.contentSha256 == hash
    assert valid.fyi == [missing_refs_fyi]
    assert {:ok, %{matched: true}} = Rules.evaluate_predicate(ctx.db, predicate)

    revision_verdict(
      ctx,
      reviewer.session_key,
      review.id,
      artifact.artifact_id,
      hash,
      "changes-requested"
    )

    assert {:ok, %{matched: false}} = Rules.evaluate_predicate(ctx.db, predicate)
  end

  test "artifact presence is one boolean for a fixed producer and hash selector", ctx do
    producer_holder = session(ctx.db, "presence-producer", "carla", archetype: "coder")
    producer = assignment(ctx, producer_holder.session_key, {:user, "carla"})
    attach_work_item(ctx, producer.id, "wi_presence_selector")

    old_hash = String.duplicate("0", 64)
    wanted_hash = String.duplicate("1", 64)
    missing_hash = String.duplicate("2", 64)

    record_revision_artifact(
      ctx,
      producer_holder.session_key,
      producer.id,
      "wi_presence_selector",
      old_hash
    )

    record_revision_artifact(
      ctx,
      producer_holder.session_key,
      producer.id,
      "wi_presence_selector",
      wanted_hash
    )

    predicate = fn hash, present ->
      %{
        owner_user_id: "carla",
        conditions: [%{fact: "artifact.present", op: "eq", value: present}],
        bindings: %{
          artifact: %{produced_by_assignment_id: producer.id, content_sha256: hash}
        }
      }
    end

    assert {:ok, %{matched: false}} =
             Rules.evaluate_predicate(ctx.db, predicate.(wanted_hash, false))

    assert {:ok, %{matched: true}} =
             Rules.evaluate_predicate(ctx.db, predicate.(wanted_hash, true))

    assert {:ok, %{matched: true}} =
             Rules.evaluate_predicate(ctx.db, predicate.(missing_hash, false))
  end

  defp call(origin \\ "user:carla") do
    %{verb: "post", origin: origin, session_key: nil, params: %{}}
  end

  defp fyi_line(fact), do: "FYI: " <> fact <> "; decide for yourself whether that is acceptable"

  defp p3_call(verb, principal, params) do
    origin =
      case principal do
        {:session, key} -> "agent:#{key}"
        {:user, user} -> "user:#{user}"
        nil -> "process:test"
      end

    %{
      verb: verb,
      origin: origin,
      principal: principal,
      session_key: nil,
      params: params,
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000
    }
  end

  defp operator_ask_call(db, session_key, params) do
    %{
      verb: "operator-ask",
      origin: "agent:#{session_key}",
      principal: {:session, session_key},
      transport_session_key: session_key,
      params: Tightbeam.TestSupport.OperatorAskFixture.link(db, session_key, params)
    }
  end

  defp operator_assignment(ctx, holder_key, owner) do
    Tightbeam.TestSupport.OperatorAskFixture.ensure_work_item!(ctx.db, owner)

    work_item_id = Tightbeam.TestSupport.OperatorAskFixture.work_item(owner)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE work_items SET deliveryOwnerSessionKey=?1 WHERE id=?2", [
        holder_key,
        work_item_id
      ])

    assignment(ctx, holder_key, {:user, owner}, work_item_id: work_item_id)
  end

  defp assignment(ctx, holder_key, opener, opts \\ []) do
    call =
      p3_call("assign", opener, %{
        subject: opts[:subject] || "P3 assignment #{System.unique_integer([:positive])}",
        idempotency_key: nil,
        work_item_id: opts[:work_item_id],
        reviews_assignment_id: opts[:reviews],
        effect_kind: opts[:effect_kind],
        files: opts[:files]
      })

    Assignments.__handle__(ctx.db, "assign", %{call | session_key: holder_key})
  end

  defp verdict(ctx, session_key, assignment_id, verdict_kind, note \\ nil) do
    Assignments.__handle__(
      ctx.db,
      "attest",
      p3_call("attest", {:session, session_key}, %{
        assignment_id: assignment_id,
        kind: "verdict",
        verdict_kind: verdict_kind,
        note: note
      })
    )
  end

  defp commit_ref_verdict(ctx, session_key, assignment_id, verdict_kind, refs, note \\ nil) do
    Assignments.__handle__(
      ctx.db,
      "attest",
      p3_call("attest", {:session, session_key}, %{
        assignment_id: assignment_id,
        kind: "verdict",
        verdict_kind: verdict_kind,
        note: note,
        commit_refs: refs
      })
    )
  end

  defp stub_commit_ref_validation do
    previous_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      if previous_runner,
        do: Application.put_env(:tightbeam, :commit_ref_command, previous_runner),
        else: Application.delete_env(:tightbeam, :commit_ref_command)
    end)

    Application.put_env(:tightbeam, :commit_ref_command, fn _executable, _args, _opts ->
      {"", 0}
    end)
  end

  defp fixture_commit_refs do
    host = Tightbeam.Placement.local_host_name()

    [
      %{
        "repo" => "#{host}:/tmp/review-result-service",
        "commit" => String.duplicate("a", 40)
      }
    ]
  end

  defp integrated_commit_refs do
    host = Tightbeam.Placement.local_host_name()

    [
      %{
        "repo" => "#{host}:/tmp/lachesis",
        "commit" => "5a4c3ed6ad1527f17069208bcb476aeff7ea27aa"
      },
      %{
        "repo" => "#{host}:/tmp/lachesis-omarchy",
        "commit" => "3f318f86d8922b8c8c9f4ce4bdaa174dea421b95"
      }
    ]
  end

  defp gooarchy_commit_refs do
    [
      %{
        "repo" => "#{Tightbeam.Placement.local_host_name()}:/tmp/gooarchy",
        "commit" => "6e3fc667ccf47013b3c5fb2d434ab5bd28559e0b"
      }
    ]
  end

  defp user_verdict(ctx, user, assignment_id, verdict_kind, note \\ nil) do
    Assignments.__handle__(
      ctx.db,
      "attest",
      p3_call("attest", {:user, user}, %{
        assignment_id: assignment_id,
        kind: "verdict",
        verdict_kind: verdict_kind,
        note: note
      })
    )
  end

  defp revision_verdict(
         ctx,
         session_key,
         assignment_id,
         artifact_id,
         hash,
         verdict_kind \\ "reviewed-clean"
       ) do
    Assignments.__handle__(
      ctx.db,
      "attest",
      p3_call("attest", {:session, session_key}, %{
        assignment_id: assignment_id,
        kind: "verdict",
        verdict_kind: verdict_kind,
        artifact_id: artifact_id,
        content_sha256: hash
      })
    )
  end

  defp record_revision_artifact(ctx, session_key, producer_id, work_item_id, hash) do
    Artifacts.record(ctx.db, %{
      principal: {:session, session_key},
      session_key: session_key,
      params: %{
        kind: "report",
        title: "candidate revision",
        origin_path: "/tmp/candidate-revision",
        work_item_id: work_item_id,
        content_sha256: hash,
        produced_by_assignment_id: producer_id
      }
    })
  end

  defp review_gate_notices(db, producer_id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT sessionKey,ownerUserId,prompt,consumer,creatorSessionKey,summon
        FROM wakes
        WHERE assignmentId=?1 AND origin='remedy:completion-requires-review'
        ORDER BY createdAt,wakeId
        """,
        [producer_id]
      )

    Enum.map(rows, fn [session_key, owner_user_id, prompt, consumer, creator_session_key, summon] ->
      %{
        session_key: session_key,
        owner_user_id: owner_user_id,
        prompt: prompt,
        consumer: consumer,
        creator_session_key: creator_session_key,
        summon: summon
      }
    end)
  end

  defp review_count(db, producer_id) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT count(*) FROM assignments WHERE reviewsAssignmentId = ?1", [
        producer_id
      ])

    count
  end

  defp attach_work_item(ctx, assignment_id, work_item_id) do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO work_items (id, title, ownerUserId, state, createdByUser, createdAt) VALUES (?1, 'artifact gate item', 'carla', 'open', 'carla', 1)",
        [work_item_id]
      )

    {:ok, _} =
      DB.query(ctx.db, "UPDATE assignments SET workItemId = ?2 WHERE id = ?1", [
        assignment_id,
        work_item_id
      ])
  end

  defp create_work_item(ctx, work_item_id, owner \\ "carla") do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO work_items (id, title, ownerUserId, state, createdByUser, createdAt) " <>
          "VALUES (?1, 'AC6a row test', ?2, 'open', ?2, 1)",
        [work_item_id, owner]
      )
  end

  defp load_ac6a_rules(ctx) do
    put_raw(
      ctx,
      File.read!("test/support/fixtures/kungfu/agentic-engineering/rules/ac6a.toml"),
      "ac6a.toml"
    )

    rules = Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
    # Gateway startup activates row-commit recognition after loading rules.
    :ok = Wakes.activate_wait_recognition(ctx.db)
    rules
  end

  defp ac6a_backlog_fixture(ctx, name) do
    holder = engineering_session(ctx.db, "ac6a-#{name}", "carla", archetype: "coder")
    engineering_session(ctx.db, Org.personal_session_key("carla"), "carla", kind: "main")
    opened = assignment(ctx, holder.session_key, {:user, "carla"})
    attach_work_item(ctx, opened.id, "wi_ac6a_#{name}")
    load_ac6a_rules(ctx)
    {holder, opened}
  end

  defp ac6a_enqueue(ctx, holder, opened, message_id) do
    assert {:ok, seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: message_id,
               origin: "process:seed",
               assignment_id: opened.id,
               prompt: "backlog episode regression"
             })

    seq
  end

  defp queued_depth(db, session_key) do
    assert {:ok, [[count]]} =
             DB.query(db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND status='queued'", [
               session_key
             ])

    count
  end

  defp finish_claim(db, claimed) do
    assert :ok =
             Ledger.finish(db, claimed.seq, "delivered", nil, owner_lease: claimed.owner_lease)
  end

  defp verified_code_refs(ctx, producer, holder, reviewer) do
    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"])

    refs = [
      %{
        "repo" => "#{Tightbeam.Placement.local_host_name()}:#{File.cwd!()}",
        "commit" => String.trim(sha)
      }
    ]

    review =
      assignment(ctx, reviewer.session_key, {:user, holder.owner_user_id}, reviews: producer.id)

    for {session_key, assignment_id, kind} <- [
          {holder.session_key, producer.id, "verified"},
          {reviewer.session_key, review.id, "reviewed-clean"}
        ] do
      assert %{attest: %{verdictKind: ^kind}} =
               Assignments.__handle__(
                 ctx.db,
                 "attest",
                 p3_call("attest", {:session, session_key}, %{
                   assignment_id: assignment_id,
                   kind: "verdict",
                   verdict_kind: kind,
                   commit_refs: refs
                 })
               )
    end

    refs
  end

  defp notice_count(db, origin) do
    {:ok, [[count]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE origin=?1", [origin])
    count
  end

  defp setup_work_item_coordinator(ctx, work_item_id) do
    coordinator =
      engineering_session(ctx.db, "ac6a-work-item-coordinator", "carla", archetype: "pdo")

    set_work_item_owner(ctx, work_item_id, coordinator.session_key)
    coordinator
  end

  defp set_work_item_owner(ctx, work_item_id, session_key) do
    assert %{deliveryOwnerSessionKey: ^session_key} =
             Tightbeam.WorkItems.__handle__(ctx.db, "work-item-update", %{
               origin: "user:carla",
               principal: {:user, "carla"},
               params: %{
                 work_item_id: work_item_id,
                 delivery_owner_session_key: session_key
               }
             })
  end

  defp record_artifact(ctx, work_item_id, session_key, kind, state) do
    home = if state == "archived", do: "/tmp/archive/#{System.unique_integer([:positive])}"
    message_id = "msg_#{System.unique_integer([:positive])}"

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO messages (id, sessionKey, role, content, timestamp, llmVisibleMessageId) VALUES (?1, ?2, 'assistant', 'recorded', 1, ?1)",
        [message_id, session_key]
      )

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO artifacts
          (artifactId, kind, title, createdBySession, workItemId, originPath,
           recordedMessageId, state, home, createdAt, updatedAt)
        VALUES (?1, ?2, 'results', ?3, ?4, '/tmp/results.txt', ?5, ?6, ?7, 1, 1)
        """,
        [
          "art_#{System.unique_integer([:positive])}",
          kind,
          session_key,
          work_item_id,
          message_id,
          state,
          home
        ]
      )
  end

  defp review_gate_rule do
    """
    [[rule]]
    name = "needs-independent-review"
    verb = "attest"
    text = "producing completion requires exactly one independent linked review"
    external_producer = true
    deny_when = [
      { fact = "attest.kind", op = "eq", value = "completion" },
      { fact = "assignment.effect_kind", op = "in", value = ["code", "policy", "release", "live_mutation"] },
      { fact = "assignment.qualifying_review_verdict_kinds", op = "not_in", value = ["reviewed-clean"] }
    ]
    """
  end

  defp artifact_gate_rule do
    """
    [[rule]]
    name = "needs-results-artifact"
    verb = "attest"
    text = "completion requires a holder-recorded results artifact"
    deny_when = [
      { fact = "attest.kind", op = "eq", value = "completion" },
      { fact = "assignment.holder_archetype", op = "eq", value = "coder" },
      { fact = "assignment.artifact_kinds", op = "not_in", value = ["report"] }
    ]
    """
  end

  defp match_result({:deny, %{code: "rule_denied"}}), do: true
  defp match_result(:ok), do: false

  defp put_rule(ctx, contents), do: put_raw(ctx, contents)

  defp put_raw(ctx, contents, filename \\ "rule.toml") do
    dir = Path.join(ctx.base_dir, "identity/rules")
    File.mkdir_p!(dir)
    path = Path.join(dir, filename)

    # Rules in this module are substrate fixtures intended to apply across
    # archetypes. Make that scope explicit when the fixture leaves it implicit.
    contents =
      if String.contains?(contents, "archetypes =") do
        contents
      else
        contents
        |> String.replace("[[rule]]", "[[rule]]\narchetypes = [\"*\"]")
        |> String.replace("[[policy]]", "[[policy]]\narchetypes = [\"*\"]")
      end

    File.write!(path, contents)
    path
  end

  defp rule(name, verb, fact, op, value, opts \\ []) do
    encoded = if opts[:raw], do: value, else: toml(value)

    external =
      if op == "not_in" and
           fact in [
             "assignment.verdicts",
             "assignment.qualifying_review_verdict_kinds"
           ] do
        "external_producer = true"
      else
        ""
      end

    """
    [[rule]]
    name = #{toml(name)}
    verb = #{toml(verb)}
    #{external}
    deny_when = [{ fact = #{toml(fact)}, op = #{toml(op)}, value = #{encoded} }]
    text = "denied"
    """
  end

  defp toml(value) when is_binary(value), do: inspect(value)
  defp toml(value) when is_boolean(value) or is_integer(value), do: to_string(value)
  defp toml(value) when is_list(value), do: "[" <> Enum.map_join(value, ", ", &toml/1) <> "]"

  # Shipped engineering rails require every participant, including recipients,
  # to use a qualified archetype from their declared scope (R3, C2 and C6).
  defp engineering_session(db, key, owner, opts \\ []) do
    archetype = Keyword.get(opts, :archetype, "orchestrator")
    session(db, key, owner, Keyword.put(opts, :archetype, "agentic-engineering." <> archetype))
  end

  defp session(db, key, owner, opts \\ []) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      kind:
        Keyword.get(
          opts,
          :kind,
          if(key == Org.personal_session_key(owner), do: "main", else: "custom")
        ),
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: Keyword.get(opts, :archetype, "default"),
      host: "testhost",
      harness: Keyword.get(opts, :harness, "claude"),
      provider: Keyword.get(opts, :provider, "anthropic"),
      model: Model.new("fable")
    })
  end

  defp assert_unavailable(ctx, expected \\ nil, load) do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        result = load.()
        assert is_list(result)
      end)
      |> String.trim()

    assert log =~ "unavailable"
    unavailable = :persistent_term.get({Rules, :unavailable_verbs})
    assert map_size(unavailable) > 0

    for {verb, _source} <- unavailable do
      assert {:deny, %{code: "rule_unavailable"}} =
               Rules.evaluate(ctx.db, %{call() | verb: verb})
    end

    message = Enum.map_join(Rules.status().unavailable_verbs, "\n", & &1.reason)
    if is_struct(expected, Regex), do: assert(message =~ expected)
    if is_binary(expected), do: assert(message =~ expected)
    %{message: message, log: log}
  end
end
