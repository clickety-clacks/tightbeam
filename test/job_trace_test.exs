defmodule Tightbeam.JobTraceTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  alias Tightbeam.{
    Assignments,
    CronWake,
    DB,
    Org,
    Wakes,
    WorkItems
  }

  setup do
    db = :"job_trace_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)

    :ok =
      DB.execute(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('owner',0,1),('admin',1,1),('other',0,1)"
      )

    session(db, "holder", "owner")
    session(db, "reviewer", "other")
    session(db, "owner-session", "owner")
    session(db, "admin-session", "admin")
    session(db, "other-session", "other")

    :ok =
      DB.execute(db, """
      INSERT INTO work_items
        (id, title, ownerUserId, state, createdByUser, createdAt)
      VALUES ('wi_trace', 'Trace me', 'owner', 'open', 'owner', 1);

      INSERT INTO assignments
        (id, subject, holderKey, openedByUser, openedAt, state, workItemId)
      VALUES
        ('asg_direct', 'direct', 'holder', 'owner', 2, 'open', 'wi_trace'),
        ('asg_bad', 'invalid ref', 'holder', 'owner', 3, 'open', 'wi_trace');

      INSERT INTO assignment_effects (assignmentId, effectKind)
      VALUES ('asg_direct', 'policy'), ('asg_bad', 'policy');

      INSERT INTO assignments
        (id, subject, holderKey, openedBySession, openedAt, state, reviewsAssignmentId)
      VALUES ('asg_review', 'review', 'reviewer', 'reviewer', 4, 'open', 'asg_direct');

      INSERT INTO assignment_files (assignmentId, path)
      VALUES ('asg_direct', 'z.ex'), ('asg_direct', 'a.ex');

      INSERT INTO turns
        (sessionKey, messageId, origin, prompt, assignmentId, jobRef, model, thinkingLevel,
         modelContext, harness, status, createdAt, endedAt)
      VALUES
        ('holder', 'm_direct', 'process:tightbeam', 'brief', 'asg_direct', 'wi_trace',
         'gpt-5.6-sol', 'high', '1m', 'codex', 'delivered', 100, 100),
        ('owner-session', 'm_nag', 'process:tightbeam', 'nag', NULL, 'wi_trace',
         NULL, NULL, NULL, NULL, 'queued', 100, NULL);

      INSERT INTO condition_facts (id, ts, kind, scope, origin)
      VALUES (1, 90, 'quota-recovered', 'asg_direct', 'user:owner');

      INSERT INTO wakes
        (wakeId, sessionKey, origin, prompt, dueAt, state, createdAt, firedAt,
         conditionKind, conditionScope, conditionAfterId, firedBy, assignmentId)
      VALUES
        ('w_condition', 'holder', 'user:owner', 'condition', 500, 'fired', 100, 100,
         'quota-recovered', 'asg_direct', 0, 'condition', 'asg_direct');

      INSERT INTO wakes
        (wakeId, sessionKey, origin, prompt, dueAt, state, createdAt, firedAt,
         firedBy, work_item_id)
      VALUES
        ('w_timed', 'owner-session', 'process:tightbeam', 'timed', 101, 'fired',
         101, 101, NULL, 'wi_trace');

      INSERT INTO decision_requests
        (id, kind, raiserId, ownerUserId, assignmentId, raisedAt, deadlineAt,
         statuteName, actionKey, question, context, status, decision)
      VALUES
        ('dr_trace', 'statute', 'user:owner', 'owner', 'asg_direct', 100, 500,
         'trace-rule', 'trace-action', 'Choose', '{}', 'ruled', 'allow');
      """)

    %{db: db}
  end

  test "trace reports claimed recurring deadlines for inline and compact roots", %{db: db} do
    at = 1_700_000_000_000
    placeholder = Wakes.no_deadline()

    :ok =
      DB.execute(db, """
      INSERT INTO wakes
        (wakeId,sessionKey,origin,consumer,prompt,dueAt,createdAt,assignmentId,work_item_id)
      VALUES
        ('cron-inline','holder','process:clock','cron','Scheduled work',#{at},1,'asg_direct',NULL),
        ('cron-linked','holder','process:clock','cron','Scheduled work',#{placeholder},1,'asg_direct',NULL),
        ('cron-item','holder','process:clock','cron','Scheduled work',#{placeholder},1,NULL,'wi_trace');

      INSERT INTO cron_wake_schedules (wakeId,schedule) VALUES ('cron-inline','*/30 * * * *');
      INSERT INTO cron_wake_jobs (wakeId,schedule,nextDueAt)
      VALUES ('cron-linked','*/30 * * * *',#{at}), ('cron-item','*/30 * * * *',#{at});
      """)

    assert :ok = CronWake.fire_due(db, at)
    next = CronWake.next_at("*/30 * * * *", at)

    expected = %{
      "cron-inline" => "asg_direct",
      "cron-linked" => "asg_direct",
      "cron-item" => nil
    }

    timeline = trace(db, {:user, "owner"}, "wi_trace").timeline

    schedules =
      for %{type: "wake_scheduled", id: id} = entry <- timeline,
          Map.has_key?(expected, id),
          into: %{},
          do: {id, {entry.assignmentId, entry.dueAt}}

    assert schedules == Map.new(expected, fn {id, assignment} -> {id, {assignment, next}} end)

    for id <- Map.keys(expected) do
      assert Enum.any?(timeline, &match?(%{type: "wake_fired", id: ^id, at: ^at}, &1))
    end
  end

  test "proofs 3-5: exact trace schema, review join, wake fact, authorization, and commit refs",
       %{db: db} do
    law_root =
      Path.join(System.tmp_dir!(), "job-trace-terminal-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(law_root) end)
    handlers = Tightbeam.Gateway.handlers(%{db: db})
    law = Tightbeam.TerminalReactionFixture.load!(law_root, Map.keys(handlers))

    Tightbeam.Rules.load!(law, Map.keys(handlers))

    repo = init_repo()
    on_exit(fn -> File.rm_rf!(repo) end)
    commit = git_output!(repo, ["rev-parse", "HEAD"])

    commit_refs = [
      %{"repo" => "#{Tightbeam.Placement.local_host_name()}:#{repo}", "commit" => commit}
    ]

    assert %{attest: %{commitRefs: ^commit_refs} = completion} =
             attest(db, {:session, "holder"}, "asg_direct", "completion", %{
               commit_refs: commit_refs
             })

    assert %{attest: %{verdictKind: "reviewed-clean", commitRefs: ^commit_refs}} =
             attest(db, {:session, "reviewer"}, "asg_review", "verdict", %{
               verdict_kind: "reviewed-clean",
               commit_refs: commit_refs
             })

    # Refs on attests the completion checks do not read are recorded with an
    # FYI naming who does read them.
    verdict_refs_fyi = [
      fyi_line(
        "commit refs are recorded on this reviewed-clean verdict attest; Tightbeam's completion " <>
          "and review-coverage checks do not read them, and the work item's commit refs include them"
      )
    ]

    assert %{
             attest:
               %{verdictKind: "reviewed-clean", commitRefs: ^commit_refs, fyi: ^verdict_refs_fyi} =
                 misplaced_verdict,
             fyi: ^verdict_refs_fyi
           } =
             attest(db, {:session, "holder"}, "asg_bad", "verdict", %{
               verdict_kind: "reviewed-clean",
               commit_refs: commit_refs
             })

    assert %{attest: %{verdictKind: "changes-requested"}} =
             attest(db, {:session, "reviewer"}, "asg_review", "verdict", %{
               verdict_kind: "changes-requested"
             })

    completion_refs_fyi = [
      fyi_line(
        "commit refs are recorded on this completion attest; Tightbeam's completion and " <>
          "review-coverage checks do not read them, and the work item's commit refs and this " <>
          "assignment's closing commit refs include them"
      )
    ]

    assert %{
             attest: %{kind: "completion", commitRefs: ^commit_refs} = review_completion,
             fyi: ^completion_refs_fyi
           } =
             attest(db, {:session, "reviewer"}, "asg_review", "completion", %{
               commit_refs: commit_refs
             })

    :ok = DB.execute(db, "UPDATE attests SET ts = 100")

    :ok =
      DB.execute(
        db,
        "UPDATE assignment_effects SET effectKind='code' WHERE assignmentId='asg_bad'"
      )

    unavailable_refs = [
      %{
        "repo" => "#{Tightbeam.Placement.local_host_name()}:#{repo}",
        "commit" => String.duplicate("0", 40)
      }
    ]

    # A code completion without holder verification or review is recorded with
    # one FYI per missing fact.
    code_completion_fyi = [
      fyi_line("this code assignment has no verified verdict from its holder"),
      fyi_line("this code assignment has no review conclusion")
    ]

    assert %{attest: %{kind: "completion"} = bad_completion, fyi: ^code_completion_fyi} =
             attest(db, {:session, "holder"}, "asg_bad", "completion", %{
               commit_refs: unavailable_refs
             })

    assert Map.new(Assignments.list_attests(db, "asg_bad"), &{&1.id, Map.get(&1, :fyi)}) == %{
             misplaced_verdict.id => verdict_refs_fyi,
             bad_completion.id => code_completion_fyi
           }

    # Completion stores an event report even when its personal recipient is absent.
    notice_id = terminal_notice_id(completion.id)
    # The FYI-recorded code completion closes asg_bad and stores its own report.
    bad_notice_id = terminal_notice_id(bad_completion.id)

    personal = Org.personal_session_key("owner")

    assert %{
             state: "canceled",
             session_key: ^personal,
             fired_at: nil,
             due_at: due_at,
             canceled_at: due_at
           } = Tightbeam.Wakes.get(db, notice_id)

    assert {:ok,
            [
              [
                "process",
                "tightbeam:wake-scheduler",
                "target_unresolvable",
                "scheduler_delivery",
                ^notice_id,
                "no_replacement"
              ]
            ]} =
             DB.query(
               db,
               "SELECT requesterKind,requesterId,reasonKind,causalSourceKind,causalSourceId,outcomeKind FROM wake_cancellations WHERE wakeId=?1",
               [notice_id]
             )

    assert Enum.count(Tightbeam.EventLog.lifecycle_events(db), fn event ->
             event.kind == "wake_undeliverable" and event.subject == notice_id
           end) == 1

    assert {:ok, [["pending", "undelivered"]]} =
             DB.query(
               db,
               "SELECT status,json_extract(result,'$.delivery') FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
               [notice_id]
             )

    source_cancellations =
      trace(db, {:user, "owner"}, "wi_trace").timeline
      |> Enum.filter(&(&1.type == "wake_canceled" and &1.id not in [notice_id, bad_notice_id]))

    assert source_cancellations == []

    assert [] =
             Tightbeam.NoticeBatcher.recover(db, System.system_time(:millisecond), [], personal)

    trace = trace(db, {:user, "owner"}, "wi_trace")
    assert trace == trace(db, {:session, "owner-session"}, "wi_trace")
    assert trace == trace(db, {:user, "admin"}, "wi_trace")
    assert trace == trace(db, {:session, "admin-session"}, "wi_trace")

    assert %{code: "not_found"} = trace(db, {:user, "other"}, "wi_trace")
    assert %{code: "not_found"} = trace(db, {:session, "other-session"}, "wi_trace")
    assert trace(db, {:process, "cron"}, "wi_trace") == trace
    assert %{code: "not_found"} = trace(db, {:user, "owner"}, "wi_missing")

    assert_keys(trace, ~w(assignments timeline workItem)a)
    assert_keys(trace.workItem, ~w(failReason id mementos ownerUserId state title)a)

    assert Enum.map(trace.assignments, & &1.id) == ["asg_bad", "asg_direct", "asg_review"]
    assert trace.workItem.state == "open"
    assert %{state: "closed"} = Enum.find(trace.assignments, &(&1.id == "asg_bad"))
    assert %{state: "closed"} = Enum.find(trace.assignments, &(&1.id == "asg_review"))

    Enum.each(trace.assignments, fn assignment ->
      assert_keys(
        assignment,
        ~w(commitRefCorrections currentCoordinationParentRef files holderKey id mementos openerRef reviewsAssignmentId state)a
      )
    end)

    direct = Enum.find(trace.assignments, &(&1.id == "asg_direct"))
    review = Enum.find(trace.assignments, &(&1.id == "asg_review"))
    assert direct.files == ["a.ex", "z.ex"]
    assert direct.openerRef == "user:owner"
    assert direct.currentCoordinationParentRef == nil
    assert review.openerRef == "session:reviewer"
    assert review.reviewsAssignmentId == "asg_direct"

    Enum.each(trace.timeline, &assert_entry_schema/1)

    # The stamp must arrive as FIELDS with their real values. Asserting only
    # that the keys exist stays green if a consumer hardcodes or drops them.
    stamped = Enum.find(trace.timeline, &(&1.type == "turn_start" and &1.id == 1))
    assert {stamped.model, stamped.context, stamped.effort} == {"gpt-5.6-sol", "1m", "high"}
    assert stamped.harness == "codex"

    assert Enum.any?(trace.timeline, fn
             %{type: "attest", assignmentId: "asg_review", verdict: "changes-requested"} -> true
             _ -> false
           end)

    assert Enum.any?(trace.timeline, fn
             %{type: "attest", assignmentId: "asg_direct", commitRefs: ^commit_refs} -> true
             _ -> false
           end)

    assert Enum.any?(trace.timeline, fn
             %{
               type: "attest",
               assignmentId: "asg_review",
               verdict: "reviewed-clean",
               commitRefs: ^commit_refs
             } ->
               true

             _ ->
               false
           end)

    # Attests recorded with FYIs appear in the trace with their commit refs.
    assert Enum.any?(trace.timeline, fn
             %{
               type: "attest",
               id: id,
               assignmentId: "asg_bad",
               verdict: "reviewed-clean",
               commitRefs: ^commit_refs
             } ->
               id == misplaced_verdict.id

             _ ->
               false
           end)

    assert Enum.any?(trace.timeline, fn
             %{type: "attest", id: id, assignmentId: "asg_review", commitRefs: ^commit_refs} ->
               id == review_completion.id

             _ ->
               false
           end)

    assert Enum.any?(trace.timeline, fn
             %{type: "attest", id: id, assignmentId: "asg_bad", commitRefs: ^unavailable_refs} ->
               id == bad_completion.id

             _ ->
               false
           end)

    assert Enum.any?(trace.timeline, fn
             %{type: "wake_fired", id: "w_condition", matchedFactAt: 90} -> true
             _ -> false
           end)

    assert Enum.any?(trace.timeline, fn
             %{type: "wake_fired", id: "w_timed", firedBy: nil, matchedFactAt: nil} -> true
             _ -> false
           end)

    # The unavailable recipient is recorded by the real delivery attempt.
    # The trace keeps the exact immutable completion notice identity.
    expected_cancellation = fn assignment_id, id, closing ->
      assert {:ok, [[canceled_at, wake_rowid]]} =
               DB.query(
                 db,
                 "SELECT canceledAt, rowid FROM wakes WHERE wakeId=?1 AND assignmentId=?2 AND state='canceled'",
                 [id, assignment_id]
               )

      assert is_integer(canceled_at) and canceled_at >= closing.ts

      %{
        assignmentId: assignment_id,
        at: canceled_at,
        id: id,
        reason: nil,
        seqTiebreak: wake_rowid,
        type: "wake_canceled",
        provenanceStatus: "proven",
        schedulingOrigin: "process:tightbeam",
        requesterKind: "process",
        requesterId: "tightbeam:wake-scheduler",
        reasonKind: "target_unresolvable",
        causalSourceKind: "scheduler_delivery",
        causalSourceId: id,
        outcomeKind: "no_replacement",
        replacementWakeId: nil,
        dispositionKind: nil,
        dispositionId: nil,
        primaryWorkKind: nil,
        primaryWorkId: nil,
        workImpactKind: "no_linked_work",
        livenessTriggerKind: nil,
        livenessTriggerId: nil,
        actionNeeded: false
      }
    end

    # Exact equality also excludes private prompt, attest and transcript fields.
    expected_cancellations =
      (source_cancellations ++
         [
           expected_cancellation.("asg_direct", notice_id, completion),
           expected_cancellation.("asg_bad", bad_notice_id, bad_completion)
         ])
      |> Enum.sort_by(&{&1.at, &1.seqTiebreak})

    assert Enum.filter(trace.timeline, &(&1.type == "wake_canceled")) ==
             expected_cancellations

    refute Enum.any?(trace.timeline, &(&1.type in ["marker", "disposition"]))

    at_100_types =
      trace.timeline
      |> Enum.filter(&(&1.at == 100))
      |> Enum.map(& &1.type)

    assert at_100_types == [
             "turn_start",
             "turn_start",
             "wake_scheduled",
             "wake_fired",
             "decision_request",
             "attest",
             "attest",
             "attest",
             "attest",
             "attest",
             "turn_end"
           ]
  end

  test "review verdict accepts commit refs for an unreadable reviewer checkout", %{db: db} do
    parent = self()
    old_runner = Application.get_env(:tightbeam, :commit_ref_command)

    on_exit(fn ->
      restore_env(:commit_ref_command, old_runner)
    end)

    # Hosts are rows in the handler's DB now; :base_dir still names the dir the
    # gateway's own registry entry is built from, so the test pins it.
    base_dir = Path.join(System.tmp_dir!(), "tb-job-trace-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base_dir)
    Application.put_env(:tightbeam, :base_dir, base_dir)
    on_exit(fn -> File.rm_rf!(base_dir) end)

    register_hosts(db, %{
      "remote-test" => %{ssh: "git@remote-test", base_dir: "/srv/tightbeam", cli_bin: nil}
    })

    Application.put_env(:tightbeam, :commit_ref_command, fn executable, args, opts ->
      send(parent, {:commit_ref_command, executable, args, opts})
      {"missing commit", 1}
    end)

    remote_refs = [
      %{
        "repo" => "remote-test:/srv/repo",
        "commit" => "0123456789abcdef0123456789abcdef01234567"
      }
    ]

    assert %{attest: %{verdictKind: "reviewed-clean", commitRefs: ^remote_refs}} =
             attest(db, {:session, "reviewer"}, "asg_review", "verdict", %{
               verdict_kind: "reviewed-clean",
               commit_refs: remote_refs
             })

    refute_received {:commit_ref_command, _, _, _}
  end

  test "equal-time numeric turn ids sort numerically", %{db: db} do
    for suffix <- 3..10 do
      assert {:ok, []} =
               DB.query(
                 db,
                 """
                 INSERT INTO turns
                   (sessionKey, messageId, origin, prompt, jobRef, status, createdAt)
                 VALUES ('holder', ?1, 'process:tightbeam', 'same time', 'wi_trace', 'queued', 100)
                 """,
                 ["m_#{suffix}"]
               )
    end

    starts =
      db
      |> trace({:user, "owner"}, "wi_trace")
      |> Map.fetch!(:timeline)
      |> Enum.filter(&(&1.type == "turn_start" and &1.at == 100))
      |> Enum.map(& &1.id)

    assert starts == Enum.to_list(1..10)
  end

  defp assert_entry_schema(%{type: type} = entry) do
    keys =
      case type do
        type when type in ["turn_start", "turn_end"] ->
          ~w(assignmentId at context effort harness id jobRef model status type)a

        "attest" ->
          ~w(assignmentId at commitRefs id kind mementos type verdict)a

        "wake_scheduled" ->
          ~w(assignmentId at dueAt id type)a

        "wake_fired" ->
          ~w(assignmentId at firedBy id matchedFactAt type)a

        "decision_request" ->
          ~w(assignmentId at id ruling state type)a

        "commit_ref_correction" ->
          ~w(assignmentId at actorKind actorRef cause commitRefs evidenceArtifactId id type verifiedAt)a

        # job-forensics-v2 §3 — pinned EXACTLY: every key always present,
        # nullable where the spec marks it, so a consumer never has to
        # distinguish absent from null.
        "causal_event" ->
          ~w(assignmentId at detail id jobRef kind seqTiebreak sessionKey type)a

        "wake_canceled" ->
          ~w(assignmentId at id reason seqTiebreak type provenanceStatus schedulingOrigin
             requesterKind requesterId reasonKind causalSourceKind causalSourceId outcomeKind
             replacementWakeId dispositionKind dispositionId primaryWorkKind primaryWorkId
             workImpactKind livenessTriggerKind livenessTriggerId actionNeeded)a
      end

    assert_keys(entry, keys)

    if type == "wake_canceled", do: assert_cancellation_values(entry)
  end

  defp assert_cancellation_values(entry) do
    assert entry.reason == nil
    assert is_binary(entry.schedulingOrigin)

    case entry.provenanceStatus do
      "not_proven" ->
        for key <-
              ~w(requesterKind requesterId reasonKind causalSourceKind causalSourceId
                      outcomeKind replacementWakeId dispositionKind dispositionId primaryWorkKind
                      primaryWorkId workImpactKind livenessTriggerKind livenessTriggerId actionNeeded)a do
          assert Map.fetch!(entry, key) == nil
        end

      "proven" ->
        for key <-
              ~w(requesterKind requesterId reasonKind causalSourceKind causalSourceId outcomeKind workImpactKind)a do
          assert is_binary(Map.fetch!(entry, key))
        end

        case entry.outcomeKind do
          "replacement" ->
            assert is_binary(entry.replacementWakeId)
            assert {entry.dispositionKind, entry.dispositionId} == {nil, nil}

          "disposition" ->
            assert entry.replacementWakeId == nil
            assert is_binary(entry.dispositionKind) and is_binary(entry.dispositionId)

          "no_replacement" ->
            assert {entry.replacementWakeId, entry.dispositionKind, entry.dispositionId} ==
                     {nil, nil, nil}
        end

        if entry.workImpactKind == "no_linked_work" do
          assert {entry.primaryWorkKind, entry.primaryWorkId} == {nil, nil}
        else
          assert entry.workImpactKind in ["linked_work_open", "linked_work_not_open"]
          assert entry.primaryWorkKind in ["assignment", "work_item"]
          assert is_binary(entry.primaryWorkId)
        end

        assert is_boolean(entry.actionNeeded)

        if entry.actionNeeded do
          assert entry.workImpactKind == "linked_work_open"
          assert entry.outcomeKind in ["disposition", "no_replacement"]

          assert entry.livenessTriggerKind in ~w(supervision_entitlement supervision_transfer pending_wake routing_bracket)

          assert is_binary(entry.livenessTriggerId)
        else
          assert {entry.livenessTriggerKind, entry.livenessTriggerId} == {nil, nil}
        end
    end
  end

  defp assert_keys(map, keys), do: assert(Map.keys(map) |> Enum.sort() == Enum.sort(keys))

  defp trace(db, principal, id) do
    WorkItems.__handle__(db, "work-item-trace", %{
      verb: "work-item-trace",
      principal: principal,
      origin: origin(principal),
      session_key: nil,
      params: %{work_item_id: id}
    })
  end

  defp attest(db, principal, assignment_id, kind, extra) do
    Assignments.__handle__(
      db,
      "attest",
      %{
        verb: "attest",
        principal: principal,
        origin: origin(principal),
        session_key: nil,
        params: Map.merge(%{assignment_id: assignment_id, kind: kind}, extra)
      }
    )
  end

  defp session(db, key, owner) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable"),
      host: Tightbeam.Placement.local_host_name()
    })
  end

  defp init_repo do
    path =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-commit-ref-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    git!(path, ["init"])
    git!(path, ["config", "user.email", "test@example.invalid"])
    git!(path, ["config", "user.name", "Test"])
    File.write!(Path.join(path, "tracked.txt"), "trace\n")
    git!(path, ["add", "tracked.txt"])
    git!(path, ["commit", "-m", "trace"])
    path
  end

  defp git!(path, args) do
    {_output, 0} = System.cmd("git", ["-C", path | args], stderr_to_stdout: true)
    :ok
  end

  defp git_output!(path, args) do
    {output, 0} = System.cmd("git", ["-C", path | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp terminal_notice_id(attest_id) do
    digest =
      :crypto.hash(
        :sha256,
        JSON.encode!(["terminal-child-owner-notification", "attest", attest_id])
      )
      |> Base.encode16(case: :lower)

    "w_terminal_" <> digest
  end

  defp fyi_line(fact), do: "FYI: " <> fact <> "; decide for yourself whether that is acceptable"

  defp origin({:user, user}), do: "user:#{user}"
  defp origin({:session, session}), do: "agent:#{session}"
  defp origin({:process, process}), do: "process:#{process}"

  defp restore_env(key, nil), do: Application.delete_env(:tightbeam, key)
  defp restore_env(key, value), do: Application.put_env(:tightbeam, key, value)
end
