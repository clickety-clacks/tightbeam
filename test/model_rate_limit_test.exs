defmodule Tightbeam.HarnessHealth.ModelRateLimitTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{ConditionFacts, DB, HarnessHealth, HarnessProcess, Ledger, Model, Org, ProviderAccounts}
  alias Tightbeam.Harness.FailureEvidence
  alias Tightbeam.HarnessHealth.ModelRateLimit

  # The shape the Claude adapter reports: the same typed kind carries both a
  # model's request-rate 429 and an account's plan limit.
  @model_429 %{
    "code" => -32_603,
    "data" => %{"errorKind" => "rate_limit"},
    "message" =>
      "Internal error: API error: 429 This request would exceed your account's rate limit. " <>
        "Please try again later · model not changed"
  }
  @weekly_limit %{
    "code" => -32_603,
    "data" => %{"errorKind" => "rate_limit"},
    "message" => "Internal error: You've hit your weekly limit · resets Aug 15, 12am (UTC)"
  }
  @adapter_key {:claude, "shared", "testhost"}

  setup do
    db = :"model_rate_limit_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    main = Org.personal_session_key("carla")
    session(db, main, "codex", "gpt-5", "main")

    sessions =
      for {name, model} <- [
            fable_1: "claude-fable-5-2",
            fable_2: "claude-fable-5-2",
            sonnet: "claude-sonnet-5-5",
            opus: "claude-opus-5-5"
          ],
          into: %{} do
        key = "agent:model-limit:#{name}"
        session(db, key, "claude", model)
        {name, key}
      end

    %{db: db, sessions: sessions}
  end

  test "a model-scoped 429 from two sessions inside the window does not fence other models",
       ctx do
    first = fail_turn!(ctx.db, ctx.sessions.fable_1, @model_429)
    second = fail_turn!(ctx.db, ctx.sessions.fable_2, @model_429)

    assert open_incidents(ctx.db) == []
    refute HarnessProcess.parked?(ctx.db, @adapter_key)
    refute ConditionFacts.harness_unavailable?(ctx.db, "claude", "testhost")

    assert [
             %{model: "claude-fable-5-2", turn_seq: ^first, released_at: nil},
             %{model: "claude-fable-5-2", turn_seq: ^second, released_at: nil}
           ] = ModelRateLimit.held(ctx.db, "claude", "testhost")

    # Another model answering neither releases Fable's records nor sends
    # Fable's failed prompts back into the same limit.
    succeed_turn!(ctx.db, ctx.sessions.sonnet)
    assert length(ModelRateLimit.held(ctx.db, "claude", "testhost")) == 2
    assert queued(ctx.db, ctx.sessions.fable_1) == 0
    assert queued(ctx.db, ctx.sessions.fable_2) == 0

    # Fable answering again releases them, and the held prompts are redelivered.
    fable_turn = succeed_turn!(ctx.db, ctx.sessions.fable_1)
    assert ModelRateLimit.held(ctx.db, "claude", "testhost") == []

    assert %{release_cause: "normal-turn", release_turn_seq: ^fable_turn} =
             ModelRateLimit.for_turn(ctx.db, first)

    assert queued(ctx.db, ctx.sessions.fable_2) == 1
  end

  test "retuning the source preserves its original model and limits replay to that source", ctx do
    original = ctx.sessions.fable_1
    failed_seq = fail_turn!(ctx.db, original, @model_429)
    saved = ModelRateLimit.for_turn(ctx.db, failed_seq)
    assert saved.model == "claude-fable-5-2"
    assert saved.cause =~ @model_429["message"]

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET model='claude-sonnet-5-5' WHERE sessionKey=?1",
               [
                 original
               ]
             )

    succeed_turn!(ctx.db, ctx.sessions.sonnet)
    assert ModelRateLimit.for_turn(ctx.db, failed_seq) == saved
    assert queued(ctx.db, original) == 0

    succeed_turn!(ctx.db, original)
    assert ModelRateLimit.for_turn(ctx.db, failed_seq) == saved
    assert queued(ctx.db, original) == 1
  end

  test "an account-wide limit from two sessions still fences the harness", ctx do
    failure = fn model ->
      put_in(@weekly_limit["data"]["model"], model)
    end

    fail_turn!(ctx.db, ctx.sessions.fable_1, failure.("claude-fable-5-2"))
    fail_turn!(ctx.db, ctx.sessions.sonnet, failure.("claude-sonnet-5-5"))

    assert [["rate-limit-dead"]] = open_incidents(ctx.db)
    assert HarnessProcess.parked?(ctx.db, @adapter_key)
    assert ModelRateLimit.held(ctx.db, "claude", "testhost") == []
  end

  test "the serving account scopes held intents and only a later success on that account releases its model",
       %{db: db, sessions: sessions} do
    :ok = Tightbeam.Schema.ensure_all(db, provider_accounts_enabled: true)
    first = account(db, "First")
    second = account(db, "Second")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("claude"), "on")

    {_seq, late} = claim!(db, sessions.fable_2, true)
    assert late.account_id == first
    failed = fail_turn!(db, sessions.fable_1, @model_429, true)
    %{observed_at: observed} = ModelRateLimit.for_turn(db, failed)

    assert %{"accountId" => ^first, "revision" => 1} =
             ProviderAccounts.serving(db, "claude", "testhost")

    assert open_incidents(db) == []
    refute HarnessProcess.parked?(db, @adapter_key)

    finish_success!(db, sessions.fable_2, late, observed - 1)
    assert %{released_at: nil} = ModelRateLimit.for_turn(db, failed)
    assert queued(db, sessions.fable_1) == 0

    assert {:ok, {:ok, 2}} = ProviderAccounts.use_account(db, second, 1)
    succeed_turn!(db, sessions.fable_2, true)
    assert %{released_at: nil} = ModelRateLimit.for_turn(db, failed)
    assert queued(db, sessions.fable_1) == 1

    assert {:ok, {:ok, 3}} = ProviderAccounts.use_account(db, first, 2)
    {seq, current} = claim!(db, sessions.fable_2, true)
    finish_success!(db, sessions.fable_2, current, observed + 1)
    assert %{release_turn_seq: ^seq} = ModelRateLimit.for_turn(db, failed)
  end

  test "compactor model evidence belongs to the captured account even when serving has changed",
       %{db: db} do
    :ok = Tightbeam.Schema.ensure_all(db, provider_accounts_enabled: true)
    first = account(db, "First")
    second = account(db, "Second")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, second, 0)
    model = "claude-haiku-5-5"
    reason = put_in(@model_429["message"], "Rate limit for #{model}")
    now = System.system_time(:millisecond)

    assert %{model_rate_limit: %{status: "recorded"}} =
             HarnessHealth.observe_compactor_failure(db, %{
               context_id: "fixture-compaction",
               harness: "claude",
               host: "testhost",
               model: model,
               account_id: first,
               reason: reason,
               observed_at: now
             })

    assert Tightbeam.ModelLimitReads.account_held?(db, "claude", "testhost", model, first)
    refute Tightbeam.ModelLimitReads.account_held?(db, "claude", "testhost", model, second)

    assert %{model: ^model} =
             HarnessHealth.compactor_observation(db, "claude", "testhost", now, first)

    assert HarnessHealth.compactor_observation(db, "claude", "testhost", now, second) == nil

    assert %{"accountId" => ^second, "revision" => 1} =
             ProviderAccounts.serving(db, "claude", "testhost")
  end

  test "explicit quotas on different models leave a third model running", ctx do
    fable = put_in(@model_429["message"], "You've hit your Fable weekly limit")

    sonnet =
      @model_429
      |> put_in(["message"], "Internal error")
      |> put_in(["data", "message"], "You've hit your Sonnet weekly limit")

    first = fail_turn!(ctx.db, ctx.sessions.fable_1, fable)
    second = fail_turn!(ctx.db, ctx.sessions.sonnet, sonnet)

    assert open_incidents(ctx.db) == []
    refute HarnessProcess.parked?(ctx.db, @adapter_key)
    refute ConditionFacts.harness_unavailable?(ctx.db, "claude", "testhost")
    succeed_turn!(ctx.db, ctx.sessions.opus)

    assert [
             %{model: "claude-fable-5-2", turn_seq: ^first, released_at: nil},
             %{model: "claude-sonnet-5-5", turn_seq: ^second, released_at: nil}
           ] = ModelRateLimit.held(ctx.db, "claude", "testhost")
  end

  test "scope separates request-rate limits from plan limits" do
    model = "claude-fable-5-2"
    assert {:model, ^model} = FailureEvidence.scope(@model_429["message"], model)
    assert {:model, ^model} = FailureEvidence.scope("HTTP 429 Too Many Requests", model)
    assert :account = FailureEvidence.scope(@weekly_limit["message"], model)
    assert :account = FailureEvidence.scope("You've hit your usage limit.", model)
    assert :account = FailureEvidence.scope("You've hit your 5-hour limit", model)
    assert :account = FailureEvidence.scope("Limit reached · resets 4:00pm UTC", model)
    assert :account = FailureEvidence.scope("rate limit · resets Oct 23, 5pm (UTC)", model)
    # A limit that names the turn's model family is that model's.
    assert {:model, "claude-opus-5-5"} =
             FailureEvidence.scope("You've hit your Opus weekly limit", "claude-opus-5-5")

    assert :account = FailureEvidence.scope("You've hit your Opus weekly limit", model)
    # No known model keeps today's harness-wide behaviour.
    assert :account = FailureEvidence.scope(@model_429["message"], nil)
  end

  test "compactor model evidence requires an explicit model name and a replay-safe attempt key",
       ctx do
    model = "claude-haiku-5-5"
    identity = Model.new(model, context: "1m")
    assert FailureEvidence.model_named?("You've hit your Haiku weekly limit", identity)
    assert FailureEvidence.model_named?("Rate limit for claude-haiku-5-5.", identity)
    assert FailureEvidence.model_named?("Rate limit for claude-haiku-5-5[1m].", identity)
    refute FailureEvidence.model_named?("Rate limit for claude-haiku-5-5-preview", identity)
    refute FailureEvidence.model_named?("Rate limit for claude-haiku-5-5[2m]", identity)
    refute FailureEvidence.model_named?("You've hit your other-haiku weekly limit", identity)

    refute FailureEvidence.model_named?(
             "You've hit your weekly limit. Model was not changed.",
             identity
           )

    refute FailureEvidence.model_named?("HTTP 429 Too Many Requests", identity)

    input = %{
      harness: "claude",
      host: "testhost",
      model: model,
      compaction_attempt_key: "attempt-1",
      observed_at: System.system_time(:millisecond),
      cause: "compaction model limit",
      principal: "process:tightbeam"
    }

    assert %{status: "recorded", attempt_key: "attempt-1"} =
             ModelRateLimit.record_compactor_attempt(ctx.db, input)

    assert %{status: "duplicate", attempt_key: "attempt-1"} =
             ModelRateLimit.record_compactor_attempt(ctx.db, input)

    assert {:ok, [["claude", "testhost", ^model, nil, nil, "attempt-1"]]} =
             DB.query(
               ctx.db,
               """
               SELECT harness,host,model,sessionKey,turnSeq,compactionAttemptKey
               FROM harness_model_rate_limits WHERE compactionAttemptKey=?1
               """,
               ["attempt-1"]
             )

    assert_raise MatchError, fn ->
      ModelRateLimit.record_compactor_attempt(ctx.db, Map.delete(input, :host))
    end
  end

  test "a normal success releases a compactor hold recorded with a context variant", ctx do
    model = "claude-haiku-5-5"
    context = "1m"
    ref = Model.to_ref(Model.new(model, context: context))
    reason = put_in(@model_429["message"], "Rate limit for #{ref}")

    assert %{model_rate_limit: %{status: "recorded", attempt_key: attempt}} =
             HarnessHealth.observe_compactor_failure(ctx.db, %{
               context_id: "context-qualified-compaction",
               harness: "claude",
               host: "testhost",
               model: ref,
               reason: reason,
               observed_at: System.system_time(:millisecond)
             })

    assert {:ok, [[^model, ^context, nil]]} =
             DB.query(
               ctx.db,
               """
               SELECT model,modelContext,releasedAt FROM harness_model_rate_limits
               WHERE compactionAttemptKey=?1
               """,
               [attempt]
             )

    session_key = "agent:compactor-rate-limit-release"
    session(ctx.db, session_key, "claude", ref)
    release_turn = succeed_turn!(ctx.db, session_key)

    assert {:ok, [[^model, ^context]]} =
             DB.query(ctx.db, "SELECT model,modelContext FROM turns WHERE seq=?1", [release_turn])

    assert {:ok, [[^release_turn, "normal-turn"]]} =
             DB.query(
               ctx.db,
               """
               SELECT releaseTurnSeq,releaseCause FROM harness_model_rate_limits
               WHERE compactionAttemptKey=?1
               """,
               [attempt]
             )
  end

  test "the source-identity migration preserves existing turn records", ctx do
    :ok =
      DB.execute(ctx.db, """
      DROP TABLE IF EXISTS harness_model_rate_limit_accounts;
      DROP INDEX harness_model_rate_limits_held;
      DROP TABLE harness_model_rate_limits;
      CREATE TABLE harness_model_rate_limits (
        id TEXT PRIMARY KEY,
        harness TEXT NOT NULL,
        host TEXT NOT NULL,
        model TEXT NOT NULL,
        sessionKey TEXT NOT NULL,
        assignmentId TEXT,
        turnSeq INTEGER NOT NULL UNIQUE,
        observedAt INTEGER NOT NULL,
        cause TEXT NOT NULL,
        principal TEXT NOT NULL,
        releasedAt INTEGER,
        releaseCause TEXT CHECK(releaseCause IN ('normal-turn','escalated')),
        releaseTurnSeq INTEGER,
        CHECK((releasedAt IS NULL AND releaseCause IS NULL) OR
              (releasedAt IS NOT NULL AND releaseCause IS NOT NULL))
      );
      CREATE INDEX harness_model_rate_limits_held
        ON harness_model_rate_limits(harness,host,model,releasedAt);
      INSERT INTO harness_model_rate_limits
        (id,harness,host,model,sessionKey,assignmentId,turnSeq,observedAt,cause,principal)
      VALUES ('legacy-row','claude','testhost','claude-haiku-5-5','agent:model-limit:opus',NULL,
              901,10,'legacy limit','process:tightbeam');
      """)

    :ok = Tightbeam.Schema.ensure_all(ctx.db)

    assert {:ok, [["legacy-row", "agent:model-limit:opus", 901, nil]]} =
             DB.query(
               ctx.db,
               "SELECT id,sessionKey,turnSeq,compactionAttemptKey FROM harness_model_rate_limits WHERE id='legacy-row'"
             )
  end

  defp queued(db, key) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND status='queued'", [key])

    count
  end

  defp open_incidents(db) do
    {:ok, rows} =
      DB.query(db, "SELECT failureClass FROM harness_health_incidents WHERE state='open'")

    rows
  end

  defp fail_turn!(db, key, reason, accounts? \\ false) do
    {seq, turn} = claim!(db, key, accounts?)
    session = Org.get(db, key)

    {:ok, callback} =
      DB.transaction(db, fn txn ->
        assert Ledger.finish_in_txn(txn, seq, "failed", reason["message"],
                 owner_lease: turn.owner_lease
               )

        HarnessHealth.observe_turn_failure_in_txn(txn, session, turn, :prompt, reason,
          provider_accounts_enabled: accounts?
        )
      end)

    if is_function(callback, 0), do: callback.()
    seq
  end

  defp succeed_turn!(db, key, accounts? \\ false) do
    {seq, turn} = claim!(db, key, accounts?)
    finish_success!(db, key, turn, nil)
    seq
  end

  defp finish_success!(db, key, turn, started_at) do
    session = Org.get(db, key)

    {:ok, _} =
      DB.transaction(db, fn txn ->
        if started_at do
          DB.Txn.q(txn, "UPDATE turns SET startedAt=?2 WHERE seq=?1", [turn.seq, started_at])
        end

        assert Ledger.finish_in_txn(txn, turn.seq, "delivered", nil,
                 owner_lease: turn.owner_lease
               )

        HarnessHealth.resolve_normal_turn_in_txn(txn, session, turn,
          provider_accounts_enabled: is_binary(turn[:account_id])
        )
      end)
  end

  defp claim!(db, key, accounts? \\ false) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: key,
        message_id: "m-#{System.unique_integer([:positive])}",
        origin: "process:tightbeam",
        prompt: "work"
      })

    {:ok, turn} = Ledger.claim_next(db, key, "model-limit-test", accounts?)
    assert turn.seq == seq
    {seq, Map.put(turn, :session_key, key)}
  end

  defp account(db, label) do
    {:ok, %{"id" => id}} =
      ProviderAccounts.onboarding_target(db, "testhost", "anthropic", "claude", "new", label)

    {:ok, :ok} = ProviderAccounts.mark_signed_in(db, id, %{"identityReason" => "not_checked"})
    id
  end

  defp session(db, key, harness, model, kind \\ "custom") do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      kind: kind,
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: harness,
      provider: if(harness == "codex", do: "openai", else: "anthropic"),
      model: Model.parse_ref(model)
    })
  end
end
