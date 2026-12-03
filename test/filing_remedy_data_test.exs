defmodule Tightbeam.FilingRemedyDataTest do
  # A filing remedy is owed as a data row (kind `filing-remedy`) and finds its
  # statute in the installed law each time it runs. These tests park remedies
  # on both parking paths, change the code and the law under them, and check
  # what fires and how often.
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Tightbeam.{
    Assignments,
    DB,
    Escalation,
    FilingRemedy,
    FilingRemedy.Data,
    Gateway,
    Model,
    Org,
    Rules,
    SchedulerMisses
  }

  @owner "filing-data-owner"

  setup ctx do
    if ctx[:data_rows], do: enable(:follow_up_data_rows)
    db = :"filing_remedy_data_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-filing-data-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(base_dir, "identity/rules"))

    on_exit(fn ->
      File.rm_rf!(base_dir)
      Rules.load!(System.tmp_dir!() <> "/missing-rules-reset", [])
    end)

    handlers = Gateway.handlers(%{db: db, wake_tick_ms: 1_000})
    :ok = FilingRemedy.install_handlers(db, handlers)

    {:ok, _} =
      DB.query(db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES (?1,0,1)", [@owner])

    raiser = session(db, "filing-data-raiser")
    recipient = session(db, "filing-data-recipient")

    ctx = %{
      db: db,
      base_dir: base_dir,
      handlers: handlers,
      retry: :sys.get_state(db).retry,
      data_rows: ctx[:data_rows] == true
    }

    Map.merge(ctx, %{
      raiser: raiser,
      recipient: recipient,
      bound: operator_assignment(ctx, raiser.session_key)
    })
  end

  for data_rows <- [false, true] do
    @tag data_rows: data_rows
    test "a remedy waiting on a ruling resumes and fires once per episode (data rows: #{data_rows})",
         ctx do
      load_law(
        ctx,
        remedy_rule("data-held-remedy", "Review {decision_request_id}") <> needs_ruling()
      )

      request = file_request(ctx, "Wake after a ruling?")
      drain(ctx)

      # Parked under the dedupe id on the ruling the remedy waits for.
      id = occurrence_id("data-held-remedy", request.id)
      assert [[version, _next_at, 0, 0]] = pending(ctx, id)
      payload = payload(ctx, id)

      if ctx.data_rows do
        assert version == 2
        source = "decision_request:#{request.id}"

        assert %{
                 "kind" => "filing-remedy",
                 "kindVersion" => 1,
                 "source" => ^source,
                 "facts" => %{
                   "statute" => %{
                     "source" => "identity",
                     "owner" => "substrate",
                     "name" => "data-held-remedy"
                   },
                   "requestId" => request_id
                 }
               } = JSON.decode!(payload)

        assert request_id == request.id
        refute payload =~ "Elixir."
      else
        # Flag off: the closure row earlier builds wrote, with the same contents.
        assert version == 1
        assert_closure_row(payload, "data-held-remedy", request.id)
      end

      assert {:ok, [[held_id]]} =
               DB.query(
                 ctx.db,
                 "SELECT scope FROM pending_recognition_waits WHERE recognitionId=?1 AND kind='escalation-ruled'",
                 [id]
               )

      assert remedy_wakes(ctx, "data-held-remedy") == []

      # Later build: the data handler is recompiled with a new checksum. A data
      # row does not depend on it; a closure row belongs to the unchanged
      # closure module, which keeps its checksum.
      closure_md5 = FilingRemedy.module_info(:md5)
      before = Data.module_info(:md5)
      rebuild_data_handler!()
      assert Data.module_info(:md5) != before
      assert FilingRemedy.module_info(:md5) == closure_md5

      rule_allow(ctx, held_id)
      drain(ctx)

      assert [[ctx.recipient.session_key, "Review #{request.id}"]] ==
               remedy_wakes(ctx, "data-held-remedy")

      assert episode(ctx, "data-held-remedy", request.id) |> Enum.take(2) == ["live", 1]
      assert pending(ctx, id) == []

      # The same filing evaluated again and further retries add nothing.
      replay_filing(ctx, request.id)
      drain(ctx)
      assert length(remedy_wakes(ctx, "data-held-remedy")) == 1
      assert pending(ctx, id) == []
      assert lifecycle_count(ctx, "filing_remedy_statute_changed") == 0
    end

    @tag data_rows: data_rows
    test "a remedy inside another runner's lease waits for the lease, then fires once (data rows: #{data_rows})",
         ctx do
      load_law(ctx, remedy_rule("data-lease-remedy", "Lease {decision_request_id}"))

      # Hold the worker so the episode can be claimed before the remedy runs.
      request =
        while_held(ctx, fn ->
          request = file_request(ctx, "Wake after the lease?")
          opened_at = System.system_time(:millisecond)

          {:ok, _} =
            DB.query(
              ctx.db,
              """
              INSERT INTO rail_remedy_episodes
                (statute,subject,status,occurrence,rewakeCount,claimToken,openedAt)
              VALUES ('data-lease-remedy',?1,'claimed',1,0,'other-runner',?2)
              """,
              [request.id, opened_at]
            )

          Map.put(request, :opened_at, opened_at)
        end)

      drain(ctx)

      id = occurrence_id("data-lease-remedy", request.id)
      expected_version = if ctx.data_rows, do: 2, else: 1
      expected_next_at = request.opened_at + 60_001
      assert [[^expected_version, ^expected_next_at, 0, 0]] = pending(ctx, id)

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM pending_recognition_waits WHERE recognitionId=?1",
                 [id]
               )

      assert remedy_wakes(ctx, "data-lease-remedy") == []

      # The other runner's lease lapses; the parked remedy takes the episode over.
      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE rail_remedy_episodes SET openedAt=?2 WHERE statute='data-lease-remedy' AND subject=?1",
          [request.id, System.system_time(:millisecond) - 61_000]
        )

      due_now(ctx, id)
      drain(ctx)

      assert [[ctx.recipient.session_key, "Lease #{request.id}"]] ==
               remedy_wakes(ctx, "data-lease-remedy")

      assert ["live", 1, token] = episode(ctx, "data-lease-remedy", request.id)
      assert token != "other-runner"
      assert pending(ctx, id) == []
    end
  end

  @tag data_rows: true
  test "a remedy whose statute is removed is kept and reported, then fires under the changed statute",
       ctx do
    load_law(ctx, remedy_rule("data-statute-remedy", "Review {decision_request_id}"))

    # Hold the worker so the law can change before the owed remedy runs.
    request =
      while_held(ctx, fn ->
        request = file_request(ctx, "Wake for a statute that changes?")
        load_law(ctx, "")
        request
      end)

    id = occurrence_id("data-statute-remedy", request.id)
    misses = SchedulerMisses.health().by_loop.recognition

    capture_log(fn -> drain(ctx) end)

    # Kept: no attempt spent, not flagged, checked again in an hour.
    assert [[2, next_at, 0, 0]] = pending(ctx, id)
    assert next_at >= System.system_time(:millisecond) + 59 * 60_000
    assert lifecycle_count(ctx, "filing_remedy_statute_missing") == 1
    assert SchedulerMisses.health().by_loop.recognition == misses + 1
    assert remedy_wakes(ctx, "data-statute-remedy") == []

    # Nothing is due, so nothing runs again until the recheck.
    drain(ctx)
    assert lifecycle_count(ctx, "filing_remedy_statute_missing") == 1

    # The statute comes back changed: it fires under the installed text, once.
    load_law(ctx, remedy_rule("data-statute-remedy", "Changed review {decision_request_id}"))
    due_now(ctx, id)
    drain(ctx)

    assert [[ctx.recipient.session_key, "Changed review #{request.id}"]] ==
             remedy_wakes(ctx, "data-statute-remedy")

    assert lifecycle_count(ctx, "filing_remedy_statute_changed") == 1
    assert episode(ctx, "data-statute-remedy", request.id) |> Enum.take(2) == ["live", 1]
    assert pending(ctx, id) == []
  end

  test "rows of both formats pending across flag switches each fire once", ctx do
    load_law(
      ctx,
      remedy_rule("data-switch-remedy", "Switch {decision_request_id}") <> needs_ruling()
    )

    # Owed with the flag off, then on, then parked while it is off again.
    closure_request = file_request(ctx, "Owed as a closure?")
    drain(ctx)
    enable(:follow_up_data_rows)
    data_request = file_request(ctx, "Owed as data?")
    drain(ctx)
    Application.put_env(:tightbeam, :follow_up_data_rows, false)

    closure_id = occurrence_id("data-switch-remedy", closure_request.id)
    data_id = occurrence_id("data-switch-remedy", data_request.id)
    assert [[1, _, 0, 0]] = pending(ctx, closure_id)
    assert [[2, _, 0, 0]] = pending(ctx, data_id)

    for id <- [closure_id, data_id] do
      {:ok, [[held_id]]} =
        DB.query(
          ctx.db,
          "SELECT scope FROM pending_recognition_waits WHERE recognitionId=?1",
          [id]
        )

      rule_allow(ctx, held_id)
    end

    drain(ctx)

    assert remedy_wakes(ctx, "data-switch-remedy") |> Enum.map(&List.last/1) |> Enum.sort() ==
             Enum.sort(["Switch #{closure_request.id}", "Switch #{data_request.id}"])

    assert pending(ctx, closure_id) == []
    assert pending(ctx, data_id) == []
  end

  @tag data_rows: true
  test "a fired remedy whose row cannot be deleted backs off and does not fire again", ctx do
    load_law(ctx, remedy_rule("data-settle-remedy", "Settle {decision_request_id}"))

    :ok =
      DB.execute(
        ctx.db,
        refuse("DELETE ON pending_recognition WHEN OLD.id LIKE 'filing-remedy:%'")
      )

    request = while_held(ctx, fn -> file_request(ctx, "Fire with a stuck row?") end)
    id = occurrence_id("data-settle-remedy", request.id)
    started = System.system_time(:millisecond)

    capture_log(fn -> drain(ctx) end)

    # Fired once; the refused delete spends an attempt and waits its backoff.
    [[2, next_at, 1, 0]] = while_held(ctx, fn -> pending(ctx, id) end)
    assert next_at >= started + 1_000
    assert length(remedy_wakes(ctx, "data-settle-remedy")) == 1

    while_held(ctx, fn -> :ok = DB.execute(ctx.db, "DROP TRIGGER refuse_write") end)
    due_now(ctx, id)
    drain(ctx)

    assert pending(ctx, id) == []
    assert length(remedy_wakes(ctx, "data-settle-remedy")) == 1
  end

  @tag data_rows: true
  test "a changed statute whose event cannot be recorded does not fire until it is", ctx do
    load_law(ctx, remedy_rule("data-audit-remedy", "Review {decision_request_id}"))

    request =
      while_held(ctx, fn ->
        request = file_request(ctx, "Fire after recording the change?")
        load_law(ctx, remedy_rule("data-audit-remedy", "Changed {decision_request_id}"))

        :ok =
          DB.execute(
            ctx.db,
            refuse("INSERT ON lifecycle_events WHEN NEW.kind='filing_remedy_statute_changed'")
          )

        request
      end)

    id = occurrence_id("data-audit-remedy", request.id)
    capture_log(fn -> drain(ctx) end)

    assert [[2, _next_at, 1, 0]] = while_held(ctx, fn -> pending(ctx, id) end)
    assert remedy_wakes(ctx, "data-audit-remedy") == []
    assert lifecycle_count(ctx, "filing_remedy_statute_changed") == 0

    while_held(ctx, fn -> :ok = DB.execute(ctx.db, "DROP TRIGGER refuse_write") end)
    due_now(ctx, id)
    drain(ctx)

    assert lifecycle_count(ctx, "filing_remedy_statute_changed") == 1

    assert [[ctx.recipient.session_key, "Changed #{request.id}"]] ==
             remedy_wakes(ctx, "data-audit-remedy")

    assert pending(ctx, id) == []
  end

  @tag data_rows: true
  test "a missing statute whose event is refused stays kept without spending an attempt", ctx do
    load_law(ctx, remedy_rule("data-unrecorded-remedy", "Review {decision_request_id}"))

    tap_log()

    # Everything is in place before the worker first sees the row.
    {request, id} =
      while_held(ctx, fn ->
        request = file_request(ctx, "Keep a missing statute without its event?")
        id = occurrence_id("data-unrecorded-remedy", request.id)
        load_law(ctx, "")

        :ok =
          DB.execute(
            ctx.db,
            refuse("INSERT ON lifecycle_events WHEN NEW.kind='filing_remedy_statute_missing'")
          )

        # One more counted failure would flag it.
        {:ok, _} =
          DB.query(ctx.db, "UPDATE pending_recognition SET attempts=4 WHERE id=?1", [id])

        {request, id}
      end)

    drain(ctx)

    # Kept for the hourly recheck: no attempt spent, not flagged.
    assert [[2, next_at, 4, 0]] = while_held(ctx, fn -> pending(ctx, id) end)
    assert next_at >= System.system_time(:millisecond) + 59 * 60_000
    assert lifecycle_count(ctx, "filing_remedy_statute_missing") == 0
    assert remedy_wakes(ctx, "data-unrecorded-remedy") == []

    assert logged() =~
             "filing remedy missing-statute event not recorded; row=#{id} " <>
               "class=MatchError message=unrecognised"

    # The statute and the event writer both return before the recheck: the
    # remedy fires once.
    while_held(ctx, fn ->
      :ok = DB.execute(ctx.db, "DROP TRIGGER refuse_write")
      load_law(ctx, remedy_rule("data-unrecorded-remedy", "Review {decision_request_id}"))
    end)

    due_now(ctx, id)
    drain(ctx)

    assert [[ctx.recipient.session_key, "Review #{request.id}"]] ==
             remedy_wakes(ctx, "data-unrecorded-remedy")

    assert pending(ctx, id) == []
    drain(ctx)
    assert length(remedy_wakes(ctx, "data-unrecorded-remedy")) == 1
  end

  @tag data_rows: true
  test "a failed remedy whose failure event is refused still fails with its own error", ctx do
    load_law(ctx, remedy_rule("data-failed-remedy", "Review {decision_request_id}"))
    tap_log()

    # Run the owed remedy directly, with the worker held throughout, to see
    # which error it raises.
    while_held(ctx, fn ->
      request = file_request(ctx, "Fail without recording the failure?")
      id = occurrence_id("data-failed-remedy", request.id)

      # A settled episode without producer identity cannot be resumed.
      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO rail_remedy_episodes(statute,subject,status,producerKey,occurrence,rewakeCount,claimToken,openedAt) VALUES(?1,?2,'live',NULL,1,0,'test',1)",
          ["data-failed-remedy", request.id]
        )

      :ok =
        DB.execute(
          ctx.db,
          refuse("INSERT ON lifecycle_events WHEN NEW.kind='filing_remedy_failed'")
        )

      {:ok, [[payload]]} =
        DB.query(ctx.db, "SELECT payload FROM pending_recognition WHERE id=?1", [id])

      %{"kindVersion" => 1, "facts" => facts} = JSON.decode!(payload)

      # The remedy's own failure, not the refused event's, is what is raised.
      assert_raise RuntimeError, ~r/settled episode without producer identity/, fn ->
        Data.run(ctx.db, id, 1, facts)
      end

      assert lifecycle_count(ctx, "filing_remedy_failed") == 0

      assert logged() =~
               "filing remedy failure event not recorded; request=#{request.id} " <>
                 "class=MatchError message=unrecognised"

      id
    end)
    |> then(fn id ->
      # The worker then runs the still-pending row: the remedy's failure is
      # counted once, the row is not flagged, and both failures are logged.
      drain(ctx)

      assert [[2, _next_at, 1, 0]] = while_held(ctx, fn -> pending(ctx, id) end)
      assert lifecycle_count(ctx, "filing_remedy_failed") == 0
      log = logged()
      assert log =~ "filing remedy failure event not recorded; "
      assert log =~ "pending recognition failed"
    end)
  end

  describe "saved statutes" do
    setup ctx do
      enable(:subtree_rules)
      load_law(ctx, "")

      # owner ── alpha-lead (team:alpha) ── beta-lead (team:beta) ── raiser
      alpha = session(ctx.db, "filing-data-alpha-lead")
      beta = session(ctx.db, "filing-data-beta-lead")
      spawned_by(ctx, beta.session_key, alpha.session_key)
      spawned_by(ctx, ctx.raiser.session_key, beta.session_key)

      %{name: "team:alpha"} =
        Tightbeam.Roles.create!(ctx.db, "team:alpha", @owner, alpha.session_key)

      %{name: "team:beta"} =
        Tightbeam.Roles.create!(ctx.db, "team:beta", @owner, beta.session_key)

      for {role, holder, prompt} <- [
            {"team:alpha", alpha.session_key, "Alpha {decision_request_id}"},
            {"team:beta", beta.session_key, "Beta {decision_request_id}"}
          ] do
        assert %{rules: [%{name: "filing-review"}]} =
                 saved_command(ctx, "rule-set", holder, %{
                   role: role,
                   toml: remedy_rule("filing-review", prompt)
                 })
      end

      %{alpha: alpha.session_key}
    end

    @tag data_rows: true
    test "two roles with a statute of the same name each resume under their own", ctx do
      request = while_held(ctx, fn -> file_request(ctx, "Wake both roles?") end)

      assert ["team:alpha", "team:beta"] == ctx |> saved_rows(request.id) |> Map.keys()

      drain(ctx)

      assert remedy_prompts(ctx) == ["Alpha #{request.id}", "Beta #{request.id}"]
      assert saved_rows(ctx, request.id) == %{}
    end

    @tag data_rows: true
    test "a withdrawn saved statute stays parked while same-named statutes elsewhere remain",
         ctx do
      # An installed statute of the same name, from another source.
      load_law(ctx, remedy_rule("filing-review", "Org {decision_request_id}"))

      request =
        while_held(ctx, fn ->
          request = file_request(ctx, "Wake after a withdrawal?")

          assert %{withdrawn_revision: _} =
                   saved_command(ctx, "rule-withdraw", ctx.alpha, %{
                     role: "team:alpha",
                     name: "filing-review"
                   })

          request
        end)

      capture_log(fn -> drain(ctx) end)

      # Beta and the installed statute fire under their own; alpha's is kept.
      assert remedy_prompts(ctx) == ["Beta #{request.id}", "Org #{request.id}"]
      assert %{"team:alpha" => [2, 0, 0]} = saved_rows(ctx, request.id)
      assert lifecycle_count(ctx, "filing_remedy_statute_missing") == 1
    end

    @tag data_rows: true
    test "a first resume after a revision change fires under the installed revision", ctx do
      request =
        while_held(ctx, fn ->
          request = file_request(ctx, "Wake after a revision?")
          revise_alpha(ctx, "Alpha revised {decision_request_id}")
          request
        end)

      capture_log(fn -> drain(ctx) end)

      assert remedy_prompts(ctx) == ["Alpha revised #{request.id}", "Beta #{request.id}"]
      assert [statute] = alpha_episodes(ctx, request.id)
      assert statute == alpha_statute(ctx)
      assert lifecycle_count(ctx, "filing_remedy_statute_changed") == 1
      assert saved_rows(ctx, request.id) == %{}
    end

    @tag data_rows: true
    test "a claimed occurrence keeps its episode across a revision change", ctx do
      first = alpha_statute(ctx)

      request =
        while_held(ctx, fn ->
          request = file_request(ctx, "Wake after a claimed revision?")

          {:ok, _} =
            DB.query(
              ctx.db,
              """
              INSERT INTO rail_remedy_episodes
                (statute,subject,status,occurrence,rewakeCount,claimToken,openedAt)
              VALUES (?1,?2,'claimed',1,0,'other-runner',?3)
              """,
              [first, request.id, System.system_time(:millisecond)]
            )

          revise_alpha(ctx, "Alpha revised {decision_request_id}")
          request
        end)

      capture_log(fn -> drain(ctx) end)

      # The claim made under the first revision still holds the occurrence.
      assert remedy_prompts(ctx) == ["Beta #{request.id}"]
      assert %{"team:alpha" => [2, 0, 0]} = saved_rows(ctx, request.id)
      assert alpha_episodes(ctx, request.id) == [first]

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE rail_remedy_episodes SET openedAt=?3 WHERE statute=?1 AND subject=?2",
          [first, request.id, System.system_time(:millisecond) - 61_000]
        )

      due_now(ctx, occurrence_id(first, request.id))
      capture_log(fn -> drain(ctx) end)

      assert remedy_prompts(ctx) == ["Alpha revised #{request.id}", "Beta #{request.id}"]
      assert alpha_episodes(ctx, request.id) == [first]
      assert ["live", 1, token] = episode(ctx, first, request.id)
      assert token != "other-runner"
      assert saved_rows(ctx, request.id) == %{}
    end

    @tag data_rows: true
    test "a settled occurrence retried across a revision change does not fire again", ctx do
      first = alpha_statute(ctx)
      request = while_held(ctx, fn -> file_request(ctx, "Wake once across a revision?") end)
      id = occurrence_id(first, request.id)
      owed = payload(ctx, id)
      drain(ctx)

      assert remedy_prompts(ctx) == ["Alpha #{request.id}", "Beta #{request.id}"]
      assert pending(ctx, id) == []

      # A crash after the remedy fired and before its row settled leaves the
      # row pending; the statute is revised before the retry.
      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,2,?2,0)",
          [id, {:blob, owed}]
        )

      revise_alpha(ctx, "Alpha revised {decision_request_id}")
      capture_log(fn -> drain(ctx) end)

      assert remedy_prompts(ctx) == ["Alpha #{request.id}", "Beta #{request.id}"]
      assert alpha_episodes(ctx, request.id) == [first]
      assert pending(ctx, id) == []
    end
  end

  defp remedy_rule(name, prompt) do
    """
    [[rule]]
    archetypes = ["*"]
    name = "#{name}"
    verb = "condition"
    edges = ["row-commit"]
    effect = "remedy"
    text = "wake for a filed request"
    deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

    [rule.remedy]
    action = "wake"
    target_session = "filing-data-recipient"
    [rule.remedy.params]
    prompt = "#{prompt}"
    """
  end

  defp needs_ruling do
    """

    [[rule]]
    archetypes = ["*"]
    name = "data-remedy-needs-ruling"
    verb = "wake"
    effect = "escalate"
    text = "a remedy wake requires a ruling"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "remedy" }]
    """
  end

  defp load_law(ctx, contents) do
    File.write!(Path.join(ctx.base_dir, "identity/rules/rule.toml"), contents)
    Rules.load!(ctx.base_dir, Map.keys(ctx.handlers))
  end

  defp file_request(ctx, question) do
    request =
      Escalation.operator_ask(ctx.db, %{
        verb: "operator-ask",
        origin: "agent:#{ctx.raiser.session_key}",
        principal: {:session, ctx.raiser.session_key},
        transport_session_key: ctx.raiser.session_key,
        params:
          Tightbeam.TestSupport.OperatorAskFixture.link(ctx.db, ctx.raiser.session_key, %{
            question: question,
            assignment: ctx.bound.id
          })
      })

    assert is_binary(request.id)
    request
  end

  defp rule_allow(ctx, request_id) do
    assert %{status: "ruled"} =
             Escalation.rule(
               ctx.db,
               %{
                 origin: "user:#{@owner}",
                 principal: {:user, @owner},
                 params: %{request_id: request_id, decision: "allow"}
               },
               authorized: true
             )
  end

  # The committed filing, as row-commit evaluation sees it.
  defp filing_transition(ctx, request_id) do
    {:ok, [[fact_id]]} =
      DB.query(
        ctx.db,
        "SELECT id FROM condition_facts WHERE kind='decision-request-filed' AND scope=?1",
        [request_id]
      )

    %{
      verb: "condition",
      domain: "condition_fact",
      row_id: fact_id,
      owner_user_id: @owner,
      principal: "agent:#{ctx.raiser.session_key}",
      cause: "operator-ask",
      bindings: %{
        conditionKind: "decision-request-filed",
        conditionScope: request_id,
        conditionAfterId: fact_id - 1,
        conditionFactId: fact_id,
        decisionRequestId: request_id,
        assignmentId: ctx.bound.id
      },
      field: %{name: "id", old: nil, new: fact_id}
    }
  end

  defp replay_filing(ctx, request_id) do
    transition = filing_transition(ctx, request_id)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, &Tightbeam.Wakes.row_commit_in_txn(&1, [transition]))
  end

  # Run every due row now, in the worker, and wait for the pass to finish.
  defp drain(ctx) do
    send(ctx.retry, :retry)
    :sys.get_state(ctx.retry, 30_000)
    :ok
  end

  defp due_now(ctx, id) do
    {:ok, _} = DB.query(ctx.db, "UPDATE pending_recognition SET nextAt=0 WHERE id=?1", [id])
  end

  defp pending(ctx, id) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT version,nextAt,attempts,flagged FROM pending_recognition WHERE id=?1",
        [id]
      )

    rows
  end

  defp remedy_wakes(ctx, statute) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT sessionKey,prompt FROM wakes WHERE origin=?1 ORDER BY rowid",
        ["remedy:" <> statute]
      )

    rows
  end

  defp episode(ctx, statute, subject) do
    {:ok, [row]} =
      DB.query(
        ctx.db,
        "SELECT status,occurrence,claimToken FROM rail_remedy_episodes WHERE statute=?1 AND subject=?2",
        [statute, subject]
      )

    row
  end

  defp lifecycle_count(ctx, kind) do
    {:ok, [[count]]} =
      DB.query(ctx.db, "SELECT COUNT(*) FROM lifecycle_events WHERE kind=?1", [kind])

    count
  end

  # The dedupe id filing remedies are written under.
  defp occurrence_id(statute, request_id) do
    "filing-remedy:" <>
      Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary({statute, request_id})),
        case: :lower
      )
  end

  defp rebuild_data_handler! do
    module = Data
    {^module, beam, file} = :code.get_object_code(module)

    on_exit(fn ->
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, file, beam)
    end)

    source = File.read!(Path.expand("../lib/tightbeam/filing_remedy/data.ex", __DIR__))
    later = String.replace(source, ~r/\nend\s*\z/, "\n\n  def later_build?, do: true\nend\n")
    assert later != source
    capture_io(:stderr, fn -> Code.compile_string(later, "filing_remedy_data_later.ex") end)
  end

  defmodule LogTap do
    @moduledoc false
    # A logger handler runs in the process that logs, so a line the retry
    # worker logs has reached the test before the worker's pass ends.
    def log(%{msg: msg}, %{config: %{pid: pid}}), do: send(pid, {:logged, text(msg)})

    defp text({:string, chardata}), do: IO.chardata_to_string(chardata)
    defp text({:report, report}), do: inspect(report)
    defp text({format, args}), do: :io_lib.format(format, args) |> IO.chardata_to_string()
  end

  defp tap_log do
    handler = :"filing_remedy_data_tap_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(handler, LogTap, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(handler) end)
  end

  defp logged(acc \\ []) do
    receive do
      {:logged, text} -> logged([text | acc])
    after
      0 -> acc |> Enum.reverse() |> Enum.join("\n")
    end
  end

  defp refuse(event),
    do:
      "CREATE TEMP TRIGGER refuse_write BEFORE #{event} BEGIN SELECT RAISE(ABORT, 'refused'); END"

  # Run `fun` while the retry worker is held, so nothing owed runs before the
  # test has changed what it needs to.
  defp while_held(ctx, fun) do
    :ok = :sys.suspend(ctx.retry)

    try do
      fun.()
    after
      :sys.resume(ctx.retry)
    end
  end

  defp enable(key) do
    previous = Application.fetch_env(:tightbeam, key)
    Application.put_env(:tightbeam, key, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, key, value)
        :error -> Application.delete_env(:tightbeam, key)
      end
    end)
  end

  defp payload(ctx, id) do
    {:ok, [[payload]]} =
      DB.query(ctx.db, "SELECT payload FROM pending_recognition WHERE id=?1", [id])

    payload
  end

  defp assert_closure_row(payload, statute, request_id) do
    assert {FilingRemedy, md5, callback, :ok, [], false} = :erlang.binary_to_term(payload)
    assert md5 == FilingRemedy.module_info(:md5)
    assert {:arity, 3} = :erlang.fun_info(callback, :arity)
    assert {:module, FilingRemedy} = :erlang.fun_info(callback, :module)
    {:env, env} = :erlang.fun_info(callback, :env)
    assert Enum.any?(env, &match?(%{name: ^statute, effect: "remedy"}, &1))
    assert request_id in env

    assert Enum.any?(
             env,
             &match?(%{edge: :row_commit, params: %{decision_request_id: ^request_id}}, &1)
           )
  end

  defp revise_alpha(ctx, prompt) do
    assert %{rules: [%{name: "filing-review"}]} =
             saved_command(ctx, "rule-set", "filing-data-alpha-lead", %{
               role: "team:alpha",
               toml: remedy_rule("filing-review", prompt)
             })
  end

  # The compiled name of alpha's current saved statute.
  defp alpha_statute(ctx) do
    {:ok, [[revision]]} =
      DB.query(
        ctx.db,
        "SELECT revision FROM saved_rules WHERE role='team:alpha' AND name='filing-review' AND endedAt IS NULL"
      )

    "saved:team:alpha/filing-review@#{revision}"
  end

  defp alpha_episodes(ctx, request_id) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT statute FROM rail_remedy_episodes WHERE subject=?1 AND statute LIKE 'saved:team:alpha/%' ORDER BY statute",
        [request_id]
      )

    List.flatten(rows)
  end

  defp spawned_by(ctx, key, parent) do
    {:ok, _} =
      DB.query(ctx.db, "UPDATE sessions SET spawnedBy=?2 WHERE sessionKey=?1", [key, parent])
  end

  defp saved_command(ctx, verb, session, params) do
    Tightbeam.SavedRules.command(ctx.db, verb, %{principal: {:session, session}, params: params})
  end

  # Pending saved-statute remedies for a request, by the role their selector names.
  defp saved_rows(ctx, request_id) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT payload,attempts,flagged FROM pending_recognition WHERE version=2"
      )

    for [payload, attempts, flagged] <- rows,
        %{"facts" => %{"requestId" => ^request_id, "statute" => %{"source" => "saved"} = statute}} <-
          [JSON.decode!(payload)],
        into: %{},
        do: {statute["role"], [2, attempts, flagged]}
  end

  defp remedy_prompts(ctx) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT prompt FROM wakes WHERE origin LIKE 'remedy:%' AND sessionKey=?1 ORDER BY prompt",
        [ctx.recipient.session_key]
      )

    List.flatten(rows)
  end

  defp session(db, key) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      kind: "custom",
      owner_user_id: @owner,
      origin: "user:#{@owner}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end

  defp operator_assignment(ctx, holder_key) do
    Tightbeam.TestSupport.OperatorAskFixture.ensure_work_item!(ctx.db, @owner)
    work_item_id = Tightbeam.TestSupport.OperatorAskFixture.work_item(@owner)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE work_items SET deliveryOwnerSessionKey=?1 WHERE id=?2", [
        holder_key,
        work_item_id
      ])

    Assignments.__handle__(ctx.db, "assign", %{
      verb: "assign",
      origin: "user:#{@owner}",
      principal: {:user, @owner},
      session_key: holder_key,
      params: %{
        subject: "filing data assignment",
        idempotency_key: nil,
        work_item_id: work_item_id,
        reviews_assignment_id: nil,
        effect_kind: nil,
        files: nil
      },
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000
    })
  end
end
